(* ==================================================================================
   PRISM SPI master Chroma, single or quad lane (multi-bit shift)

   A mode-0 SPI controller for a board with external tri-state buffers on
   the four IO lanes: OE = 1 makes the buffers drive IO0..IO3 from the
   comm lanes, OE = 0 releases them for the slave, and the lane levels
   come back on ui_in.  The multi-bit comm shift (CFG0[2], section 4r)
   moves one bit (single lane) or four (quad) per SCLK; the width is a
   per-state constant on {OUT_K_SEL1, OUT_K_SEL0}, so there is one set
   of clock states per width and host_in[1] chooses between them for
   every byte.  Full duplex in single mode (every byte sent brings one
   back), half duplex in quad mode.

     PRISM_SIGNAL    TT Pin        Function
     ============    ===========   ======================
     pin_out[0]      uo_out[1]     SCLK (idle low, mode 0)
     cond_out[0]     uo_out[2]     CS_N (idle high)
     pin_out[1]      uo_out[3]     OE: 1 = drive IO0..IO3 from the lanes
     shift lanes     uo_out[7:4]   IO0..IO3 drive (comm bits per COMM_PINS)
     prism_in[4:1]   ui_in[4:1]    IO0..IO3 levels (IO1 = MISO in single mode)

   Host side (shard 0, unfractured: it owns both FIFOs):
     - FIFO B (shard 1's window, TX mode) = the bytes to send; FIFO A (own,
       RX) = the bytes received: all of them in single mode, the read
       phase in quad mode
     - COMPARE = bytes to read after FIFO B drains (0 = none); the byte
       sent meanwhile is K0 in single mode (0xFF for a flash), K3 in quad
       mode (the lanes are released, its value is moot); count2 counts them
     - host_in[0] = 1 asserts CS and runs: pop and send while FIFO B has
       bytes, then read COMPARE bytes, then wait; host_in[0] = 0 ends the
       frame (CS high, host interrupt).  host_in[1] = width of the next
       byte: 0 single, 1 quad - it may change between bytes of one frame
     - per width the host also sets CFG0 shift_in_sel (2 = MISO on ui_in[2]
       for single, 1 = IO0..IO3 on ui_in[4:1] for quad) and COMM_PINS
       (single: uo_out[4] <- comm[7]; quad: uo_out[4+k] <- comm[4+k])
     - PRELOAD = half SCLK period - 1 (0 = 30 MHz at 60 MHz)

   The pop / K load "counts one" (comm_load_one), so shift_term marks the
   last bit or nibble of a byte in both widths; the shift that ends it is
   taken on the transition into BYTE_END, where comm holds the byte read.

   The Hardcaml rendering of chromas/chroma_spi_master.v (17 states).
   ================================================================================== *)
open Hardcaml
open Prism_chroma
open Dsl

(* ==================================================================================
   States (the order is the state numbering = the Verilog case order,
   which is also the localparam order: STATE_NEXT3 is last in the case
   and keeps code 16)
   ================================================================================== *)
module States = struct
  type t =
    | Idle        (* STATE_IDLE      = 0:  CS high *)
    | Start       (* STATE_START     = 1:  CS low, setup *)
    | Next_a      (* STATE_NEXT_A    = 2:  anything to send? *)
    | Next_b      (* STATE_NEXT_B    = 3:  pop it, by width *)
    | Next2       (* STATE_NEXT2     = 4:  anything to read, or done? *)
    | Rx_d        (* STATE_RX_D      = 5:  dummy byte, by width *)
    | Tx_low_s    (* STATE_TX_LOW_S  = 6:  single lane, SCLK low *)
    | Tx_high_s   (* STATE_TX_HIGH_S = 7:  single lane, SCLK high; shift at the end *)
    | Tx_low_q    (* STATE_TX_LOW_Q  = 8:  quad, SCLK low *)
    | Tx_high_q   (* STATE_TX_HIGH_Q = 9:  quad, SCLK high *)
    | Rx_low_s    (* STATE_RX_LOW_S  = 10: read phases: lanes released *)
    | Rx_high_s   (* STATE_RX_HIGH_S = 11 *)
    | Rx_low_q    (* STATE_RX_LOW_Q  = 12 *)
    | Rx_high_q   (* STATE_RX_HIGH_Q = 13 *)
    | Byte_end    (* STATE_BYTE_END  = 14: push the byte received *)
    | End         (* STATE_END       = 15: CS hold, then high *)
    | Next3       (* STATE_NEXT3     = 16: the host's turn: end the frame, or round again *)
  [@@deriving sexp_of, compare, enumerate]
end

let chroma =
  let open Signal in
  let open States in
  let i = Tinyqv.inputs () and o = Tinyqv.outputs in

  (* ==================================================================================
     Inputs
     ================================================================================== *)
  let host0 = i.host_in0              (* in_data[8]:  frame: CS low while set *)
  and host1 = i.host_in1              (* in_data[9]:  width of the next byte: 0 single, 1 quad *)
  and count1_zero = i.count1_term     (* in_data[10]: half period done *)
  and count2_cmp = i.count2_cmp       (* in_data[11]: bytes read >= COMPARE *)
  and shift_zero = i.shift_term       (* in_data[14]: the last bit / nibble of the byte is out *)
  and fifo_b_empty = i.fifo_b_e in    (* in_data[26]: nothing more to send *)

  (* ==================================================================================
     Outputs
     (the other out_data bits are unused by this chroma; cond_out[1] = 0)
     ================================================================================== *)
  let sclk = o.pin_out.(0)            (* out_data[0]:  pin_out[0] SCLK *)
  and oe = o.pin_out.(1)              (* out_data[1]:  pin_out[1]: drive the lanes *)
  and fifo_op = o.fifo_op             (* out_data[5]:  OUT_FIFO_WR_RD *)
  and count1_dec = o.count1_step      (* out_data[6]:  OUT_COUNT1_INC_DEC *)
  and count1_load = o.count1_load     (* out_data[7]:  OUT_COUNT1_CLEAR_LOAD *)
  and shift_en = o.shift              (* out_data[8]:  OUT_SHIFT *)
  and count2_inc = o.count2_inc       (* out_data[9]:  OUT_COUNT2_INC *)
  and count2_dec = o.count2_dec       (* out_data[10]: OUT_COUNT2_DEC (with inc: clear count2) *)
  and host_irq = o.host_irq           (* out_data[14]: OUT_HOST_INTERRUPT *)
  and push_pop = o.sema_clear         (* out_data[15]: OUT_FIFO_PUSH_POP: 1 = FIFO B *)
  and comm_load = o.comm_load         (* out_data[16]: OUT_COMM_LOAD: the dummy byte *)
  and ksel0 = o.k_sel0                (* out_data[18]: OUT_K_SEL0: width - 1 bit 0 (and the K index) *)
  and ksel1 = o.k_sel1                (* out_data[20]: OUT_K_SEL1 *)
  and cs_n = o.cond_out0 in           (* cond_out[0]: CS_N low in every active state ... but high in IDLE *)

  (* ==================================================================================
     Configuration (ctrl_reg = CFG0), the Verilog localparams:
       SHIFT_IN_SEL   2    single: MISO = IO1 on ui_in[2]; the host sets 1 for quad
       MSHIFT_EN      1    multi-bit comm shift
       CLR_NOT_LOAD   0
       LATCH_IN_OUT   0
       SHIFT_EN       1
       SHIFT_DIR      0    MSB first
       SHIFT_24_EN    0
       COUNT32        0
       COUNT3_EN      0    pin_out[3] is count3's second command bit (was the count2 decrement enable)
       LATCH2         0
       COUNT_UP       0
       WRAP_PRELOAD   0
       SHIFT_LOAD_ONE 0
       COMM_LOAD_ONE  1    a pop / K load counts the first bit or nibble
       IN_SYNC_SEL    0
       CRC_MODE       0
       CRC_REFLECT    0
       FIFO_DIR_TX    0    FIFO A is RX: the bytes received
       SEMA_SET_WINS  0
       CRC_INIT_ONES  0
       CRC_XOR_OUT    0
       CRC_SRC_OUT    0
       SHIFT_IN_COND  0
       FLAG_LATCH     0
       COMM_LOAD_K    1    the read-phase dummy byte from K0 / K3
       FIFO_SRAM      0
     ================================================================================== *)
  let ctrl =
    Tinyqv.Cfg0.{ default with
                  shift_in_sel = 2                (* SHIFT_IN_SEL = 2: single: MISO = IO1 on ui_in[2]; the host sets 1 for quad *)
                ; mshift_en = true                (* MSHIFT_EN: multi-bit comm shift *)
                ; shift_en = true                 (* SHIFT_EN *)
                ; shift_dir = Msb_first           (* SHIFT_DIR = 0: MSB first *)
                ; comm_load_one = true            (* COMM_LOAD_ONE: a pop / K load counts the first bit or nibble *)
                ; fifo_dir = Rx                   (* FIFO_DIR_TX = 0: FIFO A is RX: the bytes received *)
                ; comm_load_k = true }            (* COMM_LOAD_K: the read-phase dummy byte from K0 / K3 *)
  in
  { name = "chroma_spi_master"
  ; states = (module States)
  ; ctrl_reg = Tinyqv.Cfg0.to_int ctrl
  ; pinmux_reg = Tinyqv.Pinmux.to_int [ 1, Pin_out 0                  (* UO1_SRC = PIN_OUT0:  SCLK *)
                                      ; 2, Cond_out 0                 (* UO2_SRC = PIN_COND0: CS_N *)
                                      ; 3, Pin_out 1                  (* UO3_SRC = PIN_OUT1:  OE *)
                                      ; 4, Shift_bit                  (* UO4_SRC = PIN_SHIFT: IO0 (comm bit per COMM_PINS) *)
                                      ; 5, Shift_bit                  (* UO5_SRC = PIN_SHIFT: IO1 *)
                                      ; 6, Shift_bit                  (* UO6_SRC = PIN_SHIFT: IO2 *)
                                      ; 7, Shift_bit ]                (* UO7_SRC = PIN_SHIFT: IO3 *)
  ; default_next = Idle                                               (* default: next_state = STATE_IDLE *)

  (* ==================================================================================
     the defaults before the case: every output 0, cond_out[0] = 0 =
     CS_N low in every active state ..., cond_out[1] = 0
     ================================================================================== *)
  ; globals = []

  (* Next state and outputs *)
  ; body = (function
      (* ==================================================================================
         IDLE: CS high.
         ================================================================================== *)
      | Idle ->
        [ set cs_n ]                                              (* ... but high here *)
        @ when_ host0
            [ set count2_inc
            ; set count2_dec                                      (* inc + dec = clear count2 *)
            ; set count1_load
            ; next Start ]

      (* ==================================================================================
         START: CS setup: half a period.
         ================================================================================== *)
      | Start ->
        [ set count1_dec ]
        @ when_ count1_zero [ next Next_a ]

      (* ==================================================================================
         NEXT_A: anything to send?  The first of the between-bytes states
         (send, read, or finish).
         ================================================================================== *)
      | Next_a ->
        if_ fifo_b_empty [ next Next2 ]
        @@ when_ ~:fifo_b_empty [ next Next_b ]

      (* ==================================================================================
         NEXT_B: pop, counting the first unit of the width.
         ================================================================================== *)
      | Next_b ->
        if_ host1
          [ set fifo_op
          ; set push_pop
          ; set ksel0                                             (* width 4 *)
          ; set ksel1
          ; set count1_load
          ; next Tx_low_q ]
        @@ when_ ~:host1
             [ set fifo_op
             ; set push_pop                                       (* width 1 *)
             ; set count1_load
             ; next Tx_low_s ]

      (* ==================================================================================
         NEXT2: anything to read, or done?
         A parked frame goes round NEXT_A -> NEXT2 -> NEXT3 -> NEXT_A every
         three clocks: NEXT_A watches FIFO B (more to send, at whatever width
         the host has set since), NEXT2 the read count, NEXT3 the host's frame
         bit.  The compiler gives a state two conditional legs, so the three-way
         decision takes two states; a frame can mix widths in any order (a QSPI
         flash's EBh / 32h: the command on one lane, the address or data on
         four).
         ================================================================================== *)
      | Next2 ->
        if_ ~:count2_cmp [ next Rx_d ]                                (* bytes still to read *)
        @@ when_ count2_cmp [ next Next3 ]

      (* ==================================================================================
         RX_D: the dummy byte: K3 (quad) / K0 (single).
         ================================================================================== *)
      | Rx_d ->
        if_ host1
          [ set comm_load
          ; set ksel0
          ; set ksel1
          ; set count1_load
          ; next Rx_low_q ]
        @@ when_ ~:host1
             [ set comm_load
             ; set count1_load
             ; next Rx_low_s ]

      (* ==================================================================================
         TX_LOW_S: single lane, sending (and receiving on MISO): SCLK low.
         ================================================================================== *)
      | Tx_low_s ->
        [ set oe; set count1_dec ]
        @ when_ count1_zero [ set count1_load; next Tx_high_s ]

      (* ==================================================================================
         TX_HIGH_S: single lane, SCLK high; shift at the end.
         ================================================================================== *)
      | Tx_high_s ->
        [ set oe; set sclk; set count1_dec ]
        @ if_ (count1_zero &: shift_zero)                             (* last bit: shift it in, the byte is complete *)
            [ set shift_en; set count1_load; next Byte_end ]
        @@ when_ count1_zero
             [ set shift_en; set count1_load; next Tx_low_s ]

      (* ==================================================================================
         TX_LOW_Q: quad, sending (half duplex: nothing to keep): SCLK low.
         ================================================================================== *)
      | Tx_low_q ->
        [ set oe; set ksel0; set ksel1; set count1_dec ]
        @ when_ count1_zero [ set count1_load; next Tx_high_q ]

      (* ==================================================================================
         TX_HIGH_Q: quad, SCLK high.
         ================================================================================== *)
      | Tx_high_q ->
        [ set oe; set sclk; set ksel0; set ksel1; set count1_dec ]
        @ if_ (count1_zero &: shift_zero)
            [ set shift_en; set count1_load; next Next_a ]
        @@ when_ count1_zero
             [ set shift_en; set count1_load; next Tx_low_q ]

      (* ==================================================================================
         RX_LOW_S: read phases: lanes released, sampled at the end of SCLK high.
         Single lane, SCLK low.
         ================================================================================== *)
      | Rx_low_s ->
        [ set count1_dec ]
        @ when_ count1_zero [ set count1_load; next Rx_high_s ]

      (* ==================================================================================
         RX_HIGH_S: single lane, SCLK high; the last shift of the byte
         counts one byte read.
         ================================================================================== *)
      | Rx_high_s ->
        [ set sclk; set count1_dec ]
        @ if_ (count1_zero &: shift_zero)
            [ set shift_en
            ; set count2_inc                                      (* one byte read *)
            ; set count1_load
            ; next Byte_end ]
        @@ when_ count1_zero
             [ set shift_en; set count1_load; next Rx_low_s ]

      (* ==================================================================================
         RX_LOW_Q: quad, SCLK low, lanes released.
         ================================================================================== *)
      | Rx_low_q ->
        [ set ksel0; set ksel1; set count1_dec ]
        @ when_ count1_zero [ set count1_load; next Rx_high_q ]

      (* ==================================================================================
         RX_HIGH_Q: quad, SCLK high; the last shift of the byte counts
         one byte read.
         ================================================================================== *)
      | Rx_high_q ->
        [ set sclk; set ksel0; set ksel1; set count1_dec ]
        @ if_ (count1_zero &: shift_zero)
            [ set shift_en; set count2_inc; set count1_load; next Byte_end ]
        @@ when_ count1_zero
             [ set shift_en; set count1_load; next Rx_low_q ]

      (* ==================================================================================
         BYTE_END: comm = the byte received.
         ================================================================================== *)
      | Byte_end ->
        [ set fifo_op                                             (* push into FIFO A *)
        ; next Next_a ]

      (* ==================================================================================
         END: CS hold, then release.
         ================================================================================== *)
      | End ->
        [ set count1_dec ]
        @ when_ count1_zero [ set host_irq; next Idle ]

      (* ==================================================================================
         NEXT3: the host's turn: end the frame, or round again.  (Last
         in the case: the compiler numbers the states in case order, so NEXT3
         keeps code 16 and the others their codes.)
         ================================================================================== *)
      | Next3 ->
        if_ ~:host0                                                   (* the host ends the frame *)
          [ set count1_load; next End ]
        @@ when_ host0 [ next Next_a ])
  }

let () =
  let argv = Sys.argv in
  let cfg = if Array.length argv > 1 then argv.(1) else "tinyqv32.cfg" in
  let dir = if Array.length argv > 2 then argv.(2) else "." in
  Prism_chroma.run ~cfg ~dir ~source:"spi_master.ml" chroma
