(* ==================================================================================
   PRISM GPIO-24 Chroma

   This is a Chroma (personality) for the TinyQV PRISM
   peripheral. It implements a 24-input / 24-output
   I/O expander assuming you have connected 3 74165
   input shift registers and 3 74595 output shift register
   chips externally.

   FSM Deined pin assignments.
     PRISM_SIGNAL    TT Pin        Function
     ============    ===========   ======================
     prism_in[0]     ui_in[0]      CSB
     prism_in[1]     ui_in[1]      SCLK In
     prism_in[2]     ui_in[2]      MOSI In
     cond_out[0]     uo_out[2]     MISO Out

   This assumes:
     1. shift_in_sel  = 2 (Shift input data on ui_in[2])
     2. shift_24_le   = 0 (Enable 8-bit shift)
     3. shift_en      = 1 (Enable shift operation)
     4. shift_dir     = 0 (MSB first)
     5. pinmux_reg    routes shift_data to uo_out[2]
     6. count32       = 0 (24-bit count1 / shift)
     7. latch_in_out  = 0 (Readback latched out data [6:1])
     8. cond_sel      = 0 (cond_out not used)

   We will use:

   Diagram of our "circuit" for SPI Slave

    +---------------------------+
    |                           |      +------------+
    |          PRISM            |      |            |
    |                           |      |     SPI    |
    |                           |      |    Master  |
    |   +----------+            |      |            |
    |   |          |      in[0] |<-----+ CSB        |
    |   |   host   |            |      |            |
    |   |          |      in[1] |<-----+ SCLK       |
    |   +-------+--+            |      |            |
    |      ^    |         in[2] |<-----+ MOSI       |
    |      |    v               |      |            |
    |  +---+----------+  out[2] +----->|            |
    |  |  comm_data   |         |      |            |
    |  +--------------+         |      +------------+
    |                           |
    |                           |
    |            host_interrupt +--------->
    +---------------------------+

         ___                                                   ___
   CSB      |_________________________________________________|
               __    __    __    __    __    __    __    __
   SCLK  _____|  |__|  |__|  |__|  |__|  |__|  |__|  |__|  |__
               ___________             _____             _____
   MOSI  _____|           |___________|     |___________|     |___
                     ___________                   _____
   MISO  ___________|           |_________________|     |_________

   (The header above is the Verilog's, GPIO-24 title included: the file
   is chroma_spislave.v, an SPI slave, mode 0, MSB first, one byte per
   host interrupt.)

   The Hardcaml rendering of chromas/chroma_spislave.v (7 states).  The
   bare "else next_state = STATE_GEN_INTERRUPT" of STATE_CHECK_COUNT is
   the hardware's inc (the target is the next state, value + 1), as
   yosys-prism compiles it: `inc` below.
   ================================================================================== *)
open Hardcaml
open Prism_chroma
open Dsl

(* ==================================================================================
   Local FSM states (the order is the state numbering, the same as the
   Verilog localparams: STATE_IDLE = 0 ... STATE_GEN_INTERRUPT = 6)
   ================================================================================== *)
module States = struct
  type t =
    | Idle                (* STATE_IDLE               = 3'h0: detect falling CSB *)
    | First_sclk          (* STATE_FIRST_SCLK         = 3'h1: wait for first SCLK of a byte, load TX byte *)
    | Latch_first         (* STATE_LATCH_FIRST        = 3'h2: latch MSB of the freshly loaded TX byte *)
    | Check_sclk2         (* STATE_CHECK_SCLK2        = 3'h3: wait for rising SCLK (bits 2..8) *)
    | Await_sclk_falling  (* STATE_AWAIT_SCLK_FALLING = 3'h4: wait for falling SCLK: shift *)
    | Check_count         (* STATE_CHECK_COUNT        = 3'h5: byte received? else (inc) the next bit *)
    | Gen_interrupt       (* STATE_GEN_INTERRUPT      = 3'h6: push the byte, interrupt the host *)
  [@@deriving sexp_of, compare, enumerate]
end

let chroma =
  let open Signal in
  let open States in
  let i = Tinyqv.inputs () and o = Tinyqv.outputs in

  (* ==================================================================================
     Wires to map inputs

     Assign in_data bits to individual signals.

     This assignment is specific to the application in which
     the prism_fsm is being used.
       pin_in         = in_data[6:0]     (pin_in[2] = MOSI: the shifter reads it, not the FSM)
       shift_in_data  = in_data[7]       (unused here)
       host_in        = in_data[9:8]     (unused here)
       count1_zero    = in_data[10]      (unused here)
       count2_equal   = in_data[11]      (unused here)
       pin_compare    = in_data[13:12]
       shift_zero     = in_data[14]
       count2_eq_comm = in_data[15]      (unused here)
     ================================================================================== *)
  let csb = i.pin_in.(0)              (* pin_in[PIN_CSB = 0]  = in_data[0]: CSB (ui_in[0]) *)
  and sclk = i.pin_in.(1)             (* pin_in[PIN_SCLK = 1] = in_data[1]: SCLK In (ui_in[1]) *)
  and shift_zero = i.shift_term       (* shift_zero = in_data[14]: 8 shifts since the comm load *)
  and shift_out_reg = i.latched_in1 in (* chroma specific: shift_out_reg = in_data[13]: pin_compare[1], the shifter's MSB as latched by OUT_LATCH *)

  (* ==================================================================================
     Wires to map outputs based on PRISM RTL

     Assign out_data to array
     PRISM outputs (prism_periph.v OUT_* numbering)
       out_data[3:0]  = pin_out[3:0]    pin_out[3:0] -> OUT 0..3 (muxable to uo_out[7:1]); all 0 here
       out_data[4]    = latch_out       OUT_LATCH (input latch strobe)
       out_data[5]    = fifo_wr         OUT_FIFO_WR_RD
       out_data[6]    = count1_dec      OUT_COUNT1_INC_DEC         (never set here)
       out_data[7]    = count1_load     OUT_COUNT1_CLEAR_LOAD      (never set here)
       out_data[8]    = shift_en        OUT_SHIFT
       out_data[9]    = count2_inc      OUT_COUNT2_INC             (never set here)
       out_data[10]   = count2_dec      OUT_COUNT2_DEC             (never set here)
       out_data[13]   = crc_update      OUT_CRC_UPDATE
       out_data[14]   = host_irq        OUT_HOST_INTERRUPT
       out_data[16]   = comm_load       OUT_COMM_LOAD
     out_data[5], [13:12], [15], [20:17] unused by this chroma (left unmapped)
     ================================================================================== *)
  let latch_out = o.latch             (* out_data[4]:  OUT_LATCH *)
  and fifo_wr = o.fifo_op             (* out_data[5]:  OUT_FIFO_WR_RD (RX: push comm) *)
  and shift_en = o.shift              (* out_data[8]:  OUT_SHIFT *)
  and crc_update = o.crc_update       (* out_data[13]: OUT_CRC_UPDATE *)
  and host_irq = o.host_irq           (* out_data[14]: OUT_HOST_INTERRUPT *)
  and comm_load = o.comm_load         (* out_data[16]: OUT_COMM_LOAD *)
  and miso = o.cond_out0 in           (* cond_out[0]: MISO Out (uo_out[2]) *)

  (* ==================================================================================
     Control Register State (ctrl_reg = CFG0): the Verilog localparams
       SHIFT_IN_SEL   2'h2   Shift input data on ui_in[2]
       CLR_NOT_LOAD   1'b0   OUT_COUNT1_CLEAR_LOAD loads from preload
       LATCH_IN_OUT   1'b0   Readback latched in data {shift_data,ui_in[0]}
       SHIFT_EN       1'b1   Enable shift operation
       SHIFT_DIR      1'b0   MSB first
       SHIFT_24_EN    1'b0   Enable 24-bit shift
       COUNT32        1'b0   24-bit count1
       COUNT_UP       1'b0   count1 counts down
       WRAP_PRELOAD   1'b0
       SHIFT_LOAD_ONE 1'b0
       COMM_LOAD_ONE  1'b0
       IN_SYNC_SEL    2'd0   0 = 2-flop sync, 1 = 1 flop, 2 = raw pins
       CRC_MODE       2'd1   CRC8 over the received bits  // 0 off, 1 = CRC8, 2 = CRC16, 3 = CRC32
       CRC_REFLECT    1'b0   1 = LSB-first LFSR (reflected polynomial)
       FIFO_DIR_TX    1'b0   0 = RX (FSM pushes, host reads), 1 = TX (host writes, FSM pops)
       SEMA_SET_WINS  1'b0   semaphore set beats clear in the same cycle
       CRC_INIT_ONES  1'b0   OUT_CRC_CLEAR presets all ones instead of zero
       CRC_XOR_OUT    1'b0   complement the CRC on OUT_LOAD_CRC
       CRC_SRC_OUT    1'b0   0 = CRC over the shifter input bit, 1 = over its output bit
       COUNT3_EN      1'b0   pin_out[3] is count3's second command bit (was the count2 decrement enable)
       LATCH2         1'b1   Use prism_out[2] as input latch enable
     ================================================================================== *)
  let ctrl =
    Tinyqv.Cfg0.{ default with
                  shift_in_sel = 2                (* SHIFT_IN_SEL = 2: Shift input data on ui_in[2] (MOSI) *)
                ; shift_en = true                 (* SHIFT_EN = 1: Enable shift operation *)
                ; shift_dir = Msb_first           (* SHIFT_DIR = 0: MSB first *)
                ; latch_en = true                 (* LATCH2 = 1: Use prism_out[2] as input latch enable *)
                ; crc_mode = Crc8                 (* CRC_MODE = 1: CRC8 over the received bits *)
                ; fifo_dir = Rx                   (* FIFO_DIR_TX = 0: RX (FSM pushes, host reads) *)
                ; crc_src = Shifter_input }       (* CRC_SRC_OUT = 0: CRC over the shifter input bit *)
  in
  { name = "chroma_spislave"
  ; states = (module States)
  ; ctrl_reg = Tinyqv.Cfg0.to_int ctrl

  (* ==================================================================================
     uo_out[7:1] sources, 3 bits per pin: pin_out[k], cond_out[k], the
     shifter's output bit, or 7 = this chroma leaves the pin alone
     ================================================================================== *)
  ; pinmux_reg = Tinyqv.Pinmux.to_int [ 2, Cond_out 0 ]           (* UO2_SRC = PIN_COND0: MISO; UO1, UO3..UO7 = PIN_OFF *)
  ; default_next = Idle                                         (* default: All others, go to IDLE state *)

  (* ==================================================================================
     Defaults outputs: every output 0, cond_out[1] = 0; then
     Send registered shift_out data to cond_out so it says steady during
     shift operation at falling SCLK edge.
     ================================================================================== *)
  ; globals = [ miso <-- shift_out_reg ]

  (* State machine logic: 7 states (dual compare folds the CSB-deassert checks into the SCLK wait states) *)
  ; body = (function
      (* ==================================================================================
         IDLE: Detect falling CSB.
         ================================================================================== *)
      | Idle ->
        when_ ~:csb [ next First_sclk ]

      (* ==================================================================================
         FIRST_SCLK: First rising SCLK of a byte: load the TX byte staged
         by the host in preload[7:0] into comm.  Dual compare: the second
         condition watches for CSB deasserting between bytes.
         ================================================================================== *)
      | First_sclk ->
        if_ sclk
          [ set comm_load
          ; next Latch_first ]
        @@ when_ csb [ next Idle ]

      (* ==================================================================================
         LATCH_FIRST: comm was loaded on the previous clock; register its
         MSB on MISO (cond_out[0]) so it stays stable through the shift.
         ================================================================================== *)
      | Latch_first ->
        [ set latch_out
        ; next Await_sclk_falling ]

      (* ==================================================================================
         CHECK_SCLK2: Wait for rising SCLK (bits 2..8).
         ================================================================================== *)
      | Check_sclk2 ->
        if_ sclk
          [ set latch_out                                       (* Register the output shift_data so it remains stable during
                                                                   the shift operation at the falling SCLK edge. *)
          ; next Await_sclk_falling ]
        @@ when_ csb
             [ next Idle ]                                      (* CSB deasserted mid-byte: abort *)

      (* ==================================================================================
         AWAIT_SCLK_FALLING: Wait for falling SCLK: shift.
         ================================================================================== *)
      | Await_sclk_falling ->
        if_ ~:sclk
          [ set shift_en                                        (* Shift MOSI into comm (and the next MSB out); the CRC sees
                                                                   the same input bit *)
          ; set crc_update
          ; next Check_count ]
        @@ when_ csb [ next Idle ]

      (* ==================================================================================
         CHECK_COUNT: Check if the shift count is zero (byte received);
         else (inc) the next bit.
         ================================================================================== *)
      | Check_count ->
        if_ ~:shift_zero
          [ next Check_sclk2 ]                                        (* Not 8 bits yet, go wait for next SCLK *)
          [ inc ]                                                     (* Byte received, go generate interrupt to host:
                                                                         else next_state = STATE_GEN_INTERRUPT *)

      (* ==================================================================================
         GEN_INTERRUPT: Byte received: push it into the RX FIFO and
         interrupt the host, which stages the next TX byte in preload before
         the next byte starts.
         ================================================================================== *)
      | Gen_interrupt ->
        [ set fifo_wr                                           (* OUT_FIFO_WR_RD (RX push) *)
        ; set host_irq                                          (* OUT_HOST_INTERRUPT *)
        ; next First_sclk ])
  }

let () =
  let argv = Sys.argv in
  let cfg = if Array.length argv > 1 then argv.(1) else "tinyqv32.cfg" in
  let dir = if Array.length argv > 2 then argv.(2) else "." in
  Prism_chroma.run ~cfg ~dir ~source:"spislave.ml" chroma
