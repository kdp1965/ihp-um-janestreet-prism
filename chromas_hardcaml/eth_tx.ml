(* ==================================================================================
   PRISM 10BASE-T transmitter Chroma (evaluation, v1)

   Sends Ethernet frames from the shard's TX FIFO (meant to be the 8 KB
   SRAM FIFO) with Manchester coding at 6 clocks per bit: count1 is the
   half-bit timer (preload = 2 -> a terminal count every 3 clocks) and the
   line is cond_out[0] = shift_data ^ first_half, i.e. the LUT of the
   shifter's output bit, so a bit costs two states and no decision.

     TXD   = uo_out[1] (cond_out[0]),  TX_EN = uo_out[2] (pin_out[0])

   Frame: 4 x 0x55 from constant K0, then 4 bytes from the FIFO (the host
   queues 55 55 55 D5 in front of the frame so the SFD comes with it),
   then the frame bytes until the FIFO is empty with the CRC32 running on
   every transmitted bit, then the four FCS bytes from the CRC unit
   (OUT_LOAD_CRC through comm, low byte first), then TP_IDL: two bit
   times high, release.  count2 counts bytes / half bits in each of those
   phases against compare = 3.  A toggle of host_in[0] starts a frame
   (in_prev edge), a toggle of host_in[1] or the free-running timer's tick
   (PRELOAD2, input 28) sends a link pulse (one bit high).
   The host interrupt is raised at the end of the frame.

   Not in v1 (findings): inter-frame gap timing, collision / carrier
   sense.  Receive is chroma_eth_rx.v; the link pulses are paced by
   PRELOAD2 (16 ms = 960000 - 1 at 60 MHz) when the host sets it.

   Host set-up: CFG1 in_prev0 <- input 8 (host_in[0]), in_prev1 <- 9;
   CONST K0 = 0x55; compare = 3; preload = 2; CFG0 |= FIFO_SRAM as wanted;
   CRC poly 0xEDB88320.

   The Hardcaml rendering of chromas/chroma_eth_tx.v (16 states).  The
   Verilog's "cond_out[0] = 1; if (shift_data) cond_out[0] = 0" idiom of
   the H1 states is `txd <-- ~:shift_data` here, and the H2 states'
   "0 then 1" is `txd <-- shift_data`: a conditional output is a LUT of
   the inputs.
   ================================================================================== *)
open Hardcaml
open Prism_chroma
open Dsl

(* ==================================================================================
   States (the order is the state numbering = the Verilog case order =
   the localparam values ST_IDLE = 0 ... ST_NLP_B = 15)
   ================================================================================== *)
module States = struct
  type t =
    | Idle        (* ST_IDLE  = 0 *)
    | A_h1        (* ST_A_H1  = 1:  preamble from K0 *)
    | A_h2        (* ST_A_H2  = 2 *)
    | A_h2l       (* ST_A_H2L = 3 *)
    | B_h1        (* ST_B_H1  = 4:  preamble / SFD from the FIFO *)
    | B_h2        (* ST_B_H2  = 5 *)
    | B_h2l       (* ST_B_H2L = 6 *)
    | D_h1        (* ST_D_H1  = 7:  frame bytes, CRC running *)
    | D_h2        (* ST_D_H2  = 8 *)
    | D_h2l       (* ST_D_H2L = 9 *)
    | F_h1        (* ST_F_H1  = 10: FCS bytes from the CRC *)
    | F_h2        (* ST_F_H2  = 11 *)
    | F_h2l       (* ST_F_H2L = 12 *)
    | Idl         (* ST_IDL   = 13: TP_IDL: high for two bit times *)
    | Nlp_a       (* ST_NLP_A = 14: link pulse: high for one bit time *)
    | Nlp_b       (* ST_NLP_B = 15 *)
  [@@deriving sexp_of, compare, enumerate]
end

let chroma =
  let open Signal in
  let open States in
  let i = Tinyqv.inputs () and o = Tinyqv.outputs in

  (* ==================================================================================
     Inputs
     ================================================================================== *)
  let shift_data = i.shift_data       (* in_data[7] *)
  and host0 = i.host_in0              (* in_data[8] *)
  and host1 = i.host_in1              (* in_data[9] *)
  and count1_zero = i.count1_term     (* in_data[10]: half-bit timer *)
  and count2_cmp = i.count2_cmp       (* in_data[11]: count2 >= 3 *)
  and shift_term = i.shift_term       (* in_data[14]: last bit of the byte *)
  and in_prev0 = i.slot.(0)           (* in_data[16]: host_in[0] at the last start *)
  and in_prev1 = i.slot.(1)           (* in_data[17]: host_in[1] at the last pulse *)
  and nlp_tick = i.slot_hi.(0)        (* in_data[28]: free-running timer (PRELOAD2): time for a link pulse *)
  and fifo_empty = i.fifo_e in        (* in_data[20] *)

  (* ==================================================================================
     Outputs
     (cond_out[1] = 0)
     ================================================================================== *)
  let tx_en = o.pin_out.(0)           (* out_data[0]:  pin_out[0] *)
  and fifo_pop = o.fifo_op            (* out_data[5]:  OUT_FIFO_WR_RD (TX: pop into comm) *)
  and count1_dec = o.count1_step      (* out_data[6]:  OUT_COUNT1_INC_DEC *)
  and count1_load = o.count1_load     (* out_data[7]:  OUT_COUNT1_CLEAR_LOAD *)
  and shift = o.shift                 (* out_data[8]:  OUT_SHIFT *)
  and count2_inc = o.count2_inc       (* out_data[9]:  OUT_COUNT2_INC *)
  and count2_dec = o.count2_dec       (* out_data[10]: OUT_COUNT2_DEC (with inc: clear count2) *)
  and crc_clear = o.crc_clear         (* out_data[12]: OUT_CRC_CLEAR *)
  and crc_update = o.crc_update       (* out_data[13]: OUT_CRC_UPDATE *)
  and host_irq = o.host_irq           (* out_data[14]: OUT_HOST_INTERRUPT *)
  and comm_load = o.comm_load         (* out_data[16]: OUT_COMM_LOAD (K0) *)
  and load_crc = o.load_crc           (* out_data[17]: OUT_LOAD_CRC *)
  and txd = o.cond_out0 in            (* cond_out[0]: TXD (only driven with TX_EN) *)

  (* ==================================================================================
     CFG0: shift_en, LSB first, comm_load_one, CRC32 reflected init ones
     xor out over the transmitted bit, TX FIFO, comm loads from CONST
     CFG0 (ctrl_reg), one named field per bit group
       FIFO_SRAM      0   0 = the flop FIFO; the host may OR CFG_FIFO_SRAM in for the SRAM FIFO
       COMM_LOAD_K    1   OUT_COMM_LOAD loads constant K[{out20, out18}] instead of preload[7:0]
       FLAG_LATCH     0   OUT_LATCH stores {cond_out[1:0]} in latched_in and out19 in flag2
       SHIFT_IN_COND  0   shifter input = cond_out[0] instead of a pin
       CRC_SRC_OUT    1   0 = CRC over the shifter input bit, 1 = over its output bit
       CRC_XOR_OUT    1   complement the CRC on OUT_LOAD_CRC
       CRC_INIT_ONES  1   OUT_CRC_CLEAR presets all ones instead of zero
       SEMA_SET_WINS  0   semaphore set beats clear in the same cycle
       FIFO_DIR_TX    1   0 = RX (FSM pushes, host reads), 1 = TX (host writes, FSM pops)
       CRC_REFLECT    1   1 = LSB-first LFSR (reflected polynomial)
       CRC_MODE       3   0 off, 1 = CRC8, 2 = CRC16, 3 = CRC32
       IN_SYNC_SEL    0   0 = 2-flop sync, 1 = 1 flop, 2 = raw pins
       COMM_LOAD_ONE  1   OUT_COMM_LOAD also loads a 1 into the shifter
       SHIFT_LOAD_ONE 0   OUT_SHIFT with preload loads a 1
       WRAP_PRELOAD   0   count1 wraps to preload
       COUNT_UP       0   count1 counts up (0 = down)
       LATCH2         0   use prism_out[2] as input latch enable
       COUNT3_EN      0   pin_out[3] is count3's second command bit (was the count2 decrement enable)
       COUNT32        0   32-bit count1 (0 = 24-bit)
       SHIFT_24_EN    0   wide shifter (count1) instead of comm
       SHIFT_DIR      1   1 = shift right (LSB first, newest bit at the top)
       SHIFT_EN       1   enable shift operation
       LATCH_IN_OUT   0   read back latched outputs instead of inputs
       CLR_NOT_LOAD   0   OUT_COUNT1_CLEAR_LOAD clears (1) or loads from preload (0)
       SHIFT_IN_SEL   0   shifter input pin ui_in[k]
     ================================================================================== *)
  let ctrl =
    Tinyqv.Cfg0.{ default with
                  shift_en = true                 (* SHIFT_EN: enable shift operation *)
                ; shift_dir = Lsb_first           (* SHIFT_DIR = 1: shift right (LSB first, newest bit at the top) *)
                ; comm_load_one = true            (* COMM_LOAD_ONE: OUT_COMM_LOAD also loads a 1 into the shifter *)
                ; crc_mode = Crc32                (* CRC_MODE = 3: CRC32 *)
                ; crc_reflect = true              (* CRC_REFLECT: LSB-first LFSR (reflected polynomial) *)
                ; fifo_dir = Tx                   (* FIFO_DIR_TX: TX (host writes, FSM pops) *)
                ; crc_init_ones = true            (* CRC_INIT_ONES: OUT_CRC_CLEAR presets all ones instead of zero *)
                ; crc_xor_out = true              (* CRC_XOR_OUT: complement the CRC on OUT_LOAD_CRC *)
                ; crc_src = Shifter_output        (* CRC_SRC_OUT: CRC over the shifter's output bit *)
                ; comm_load_k = true }            (* COMM_LOAD_K: OUT_COMM_LOAD loads constant K[{out20, out18}] *)
  in
  { name = "chroma_eth_tx"
  ; states = (module States)
  ; ctrl_reg = Tinyqv.Cfg0.to_int ctrl

  (* ==================================================================================
     uo_out[1] = cond_out[0] (TXD), uo_out[2] = pin_out[0] (TX_EN)
     uo_out[7:1] sources, 3 bits per pin: pin_out[k], cond_out[k], the
     shifter's output bit, or 7 = this chroma leaves the pin alone
     ================================================================================== *)
  ; pinmux_reg = Tinyqv.Pinmux.to_int [ 1, Cond_out 0                 (* UO1_SRC = PIN_COND0: TXD *)
                                      ; 2, Pin_out 0 ]                (* UO2_SRC = PIN_OUT0: TX_EN; UO3..UO7 = PIN_OFF *)
  ; default_next = Idle                                               (* default: next_state = ST_IDLE *)
  ; globals = [ set count1_dec ]                                      (* the half-bit timer runs in every state *)

  (* ==================================================================================
     the other defaults: every output 0, cond_out[0] = 0 (TXD only
     driven with TX_EN), cond_out[1] = 0
     ================================================================================== *)
  (* Next state and outputs *)
  ; body = (function
      (* ==================================================================================
         IDLE: a host_in[0] toggle starts a frame: the first preamble byte from
         K0, count2 cleared, the half-bit timer loaded (A_H1).  The free-running
         timer's tick or a host_in[1] toggle sends a link pulse (NLP_A).
         ================================================================================== *)
      | Idle ->
        if_ (host0 ^: in_prev0)                                       (* frame: first preamble byte from K0 *)
          [ set comm_load
          ; set count2_inc
          ; set count2_dec                                        (* inc + dec = clear count2 *)
          ; set count1_load
          ; next A_h1 ]
        @@ when_ (nlp_tick |: (host1 ^: in_prev1))                    (* link pulse: the timer, or the host *)
             [ set count1_load; next Nlp_a ]

      (* ==================================================================================
         A_H1: preamble from K0 (no CRC, four bytes counted by count2): the first
         half bit, the line is !bit; at the half-bit's end A_H2, or A_H2L on the
         byte's last bit.  The first state of the bit engine: an H1 state drives
         !bit for a half bit, the H2 state after it drives bit.
         ================================================================================== *)
      | A_h1 ->
        [ set tx_en; txd <-- ~:shift_data ]
        @ if_ (count1_zero &: ~:shift_term)
            [ set count1_load; next A_h2 ]
        @@ when_ (count1_zero &: shift_term)
             [ set count1_load; next A_h2l ]

      (* ==================================================================================
         A_H2: the second half bit, the line is the bit; at its end shift to the
         next bit.
         ================================================================================== *)
      | A_h2 ->
        [ set tx_en; txd <-- shift_data ]
        @ when_ count1_zero [ set count1_load; set shift; next A_h1 ]

      (* ==================================================================================
         A_H2L: last bit of a K0 byte.  Under four bytes: the next from K0,
         counted in count2; at the fourth: pop the first FIFO byte (preamble /
         SFD), clear count2 (B_H1).
         ================================================================================== *)
      | A_h2l ->
        [ set tx_en; txd <-- shift_data ]
        @ if_ (count1_zero &: ~:count2_cmp)
            [ set count1_load; set comm_load; set count2_inc; next A_h1 ]
        @@ when_ (count1_zero &: count2_cmp)
             [ set count1_load
             ; set fifo_pop                                       (* first FIFO byte (preamble / SFD) *)
             ; set count2_inc
             ; set count2_dec                                     (* inc + dec = clear count2 *)
             ; next B_h1 ]

      (* ==================================================================================
         B_H1: preamble / SFD from the FIFO (no CRC, four bytes): the first half
         bit, the line is !bit; at the half-bit's end B_H2, or B_H2L on the byte's
         last bit.
         ================================================================================== *)
      | B_h1 ->
        [ set tx_en; txd <-- ~:shift_data ]
        @ if_ (count1_zero &: ~:shift_term)
            [ set count1_load; next B_h2 ]
        @@ when_ (count1_zero &: shift_term)
             [ set count1_load; next B_h2l ]

      (* ==================================================================================
         B_H2: the second half bit, the line is the bit; at its end shift to the
         next bit.
         ================================================================================== *)
      | B_h2 ->
        [ set tx_en; txd <-- shift_data ]
        @ when_ count1_zero [ set count1_load; set shift; next B_h1 ]

      (* ==================================================================================
         B_H2L: the last bit of a FIFO preamble byte.  Under four bytes: pop the
         next, counted in count2; at the fourth: pop the first frame byte and
         preset the CRC (D_H1).
         ================================================================================== *)
      | B_h2l ->
        [ set tx_en; txd <-- shift_data ]
        @ if_ (count1_zero &: ~:count2_cmp)
            [ set count1_load; set fifo_pop; set count2_inc; next B_h1 ]
        @@ when_ (count1_zero &: count2_cmp)
             [ set count1_load
             ; set fifo_pop                                       (* first frame byte *)
             ; set crc_clear
             ; next D_h1 ]

      (* ==================================================================================
         D_H1: frame bytes (CRC over every transmitted bit): the first half bit,
         the line is !bit; at the half-bit's end D_H2, or D_H2L on the byte's last
         bit.  The CRC takes the bit mid-bit, so the FCS load at the byte end sees
         it.
         ================================================================================== *)
      | D_h1 ->
        [ set tx_en; txd <-- ~:shift_data ]
        @ if_ (count1_zero &: ~:shift_term)
            [ set count1_load; set crc_update; next D_h2 ]
        @@ when_ (count1_zero &: shift_term)
             [ set count1_load; set crc_update; next D_h2l ]

      (* ==================================================================================
         D_H2: the second half bit, the line is the bit; at its end shift to the
         next bit.
         ================================================================================== *)
      | D_h2 ->
        [ set tx_en; txd <-- shift_data ]
        @ when_ count1_zero [ set count1_load; set shift; next D_h1 ]

      (* ==================================================================================
         D_H2L: the last bit of a frame byte.  FIFO not empty: pop the next;
         empty: FCS byte 0 from the CRC (the CRC is complete), clear count2
         (F_H1).
         ================================================================================== *)
      | D_h2l ->
        [ set tx_en; txd <-- shift_data ]
        @ if_ (count1_zero &: ~:fifo_empty)
            [ set count1_load; set fifo_pop; next D_h1 ]
        @@ when_ (count1_zero &: fifo_empty)
             [ set count1_load
             ; set load_crc                                       (* FCS byte 0 (the CRC is complete) *)
             ; set count2_inc
             ; set count2_dec                                     (* inc + dec = clear count2 *)
             ; next F_h1 ]

      (* ==================================================================================
         F_H1: FCS bytes from the CRC (no update, four bytes counted by count2):
         the first half bit, the line is !bit; at the half-bit's end F_H2, or
         F_H2L on the byte's last bit.
         ================================================================================== *)
      | F_h1 ->
        [ set tx_en; txd <-- ~:shift_data ]
        @ if_ (count1_zero &: ~:shift_term)
            [ set count1_load; next F_h2 ]
        @@ when_ (count1_zero &: shift_term)
             [ set count1_load; next F_h2l ]

      (* ==================================================================================
         F_H2: the second half bit, the line is the bit; at its end shift to the
         next bit.
         ================================================================================== *)
      | F_h2 ->
        [ set tx_en; txd <-- shift_data ]
        @ when_ count1_zero [ set count1_load; set shift; next F_h1 ]

      (* ==================================================================================
         F_H2L: the last bit of an FCS byte.  Under four bytes: the next from the
         CRC, counted in count2; at the fourth: clear count2, TP_IDL (IDL).
         ================================================================================== *)
      | F_h2l ->
        [ set tx_en; txd <-- shift_data ]
        @ if_ (count1_zero &: ~:count2_cmp)
            [ set count1_load; set load_crc; set count2_inc; next F_h1 ]
        @@ when_ (count1_zero &: count2_cmp)
             [ set count1_load
             ; set count2_inc
             ; set count2_dec                                     (* inc + dec = clear count2 *)
             ; next Idl ]

      (* ==================================================================================
         IDL: TP_IDL: high for two bit times (four half bits counted in count2),
         then release the line and interrupt (IDLE).
         ================================================================================== *)
      | Idl ->
        [ set tx_en; set txd ]
        @ if_ (count1_zero &: ~:count2_cmp)
            [ set count1_load; set count2_inc; next Idl ]
        @@ when_ (count1_zero &: count2_cmp)
             [ set host_irq; next Idle ]

      (* ==================================================================================
         NLP_A: link pulse: high for one bit time, the first half.
         ================================================================================== *)
      | Nlp_a ->
        [ set tx_en; set txd ]
        @ when_ count1_zero [ set count1_load; next Nlp_b ]

      (* ==================================================================================
         NLP_B: the link pulse's second half; at its end IDLE.
         ================================================================================== *)
      | Nlp_b ->
        [ set tx_en; set txd ]
        @ when_ count1_zero [ next Idle ])
  }

let () =
  let argv = Sys.argv in
  let cfg = if Array.length argv > 1 then argv.(1) else "tinyqv32.cfg" in
  let dir = if Array.length argv > 2 then argv.(2) else "." in
  Prism_chroma.run ~cfg ~dir ~source:"eth_tx.ml" chroma
