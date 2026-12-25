(* ==================================================================================
   PRISM I2C slave (target) Chroma

   An I2C target behind an external open-drain buffer on SDA: one PRISM
   output means "pull SDA low" (1 = the buffer drives it low, 0 =
   released), the two line levels come back on ui_in pins.  The bit loop
   is the edge-clocked sampler's (CFG3, section 4p): on every SCL rising
   edge the hardware shifts SDA into comm and counts the edge in count2,
   and while the FSM's flag2 is set (a read in progress) the same sampler
   shifts on SCL falling edges instead, so the outgoing bit on SDA changes
   while SCL is low.  The FSM only acts at byte boundaries: 13 states
   against 25 for the master chroma.

     PRISM_SIGNAL    TT Pin        Function
     ============    ===========   ======================
     cond_out[0]     uo_out[2]     SDA pull-low (1 = drive SDA low)
     prism_in[0]     ui_in[0]      SDA level (the shifter's input)
     prism_in[2]     ui_in[2]      SCL level (the sampler's clock).  Not ui_in[1]: TinyQV
                                   samples ui_in[1] at reset and a pulled-up line there
                                   would select its debug output mode (uo_out[5:2])

   Host side (shard 0, unfractured: it owns both FIFOs):
     - CONST K3 = the 7-bit address (K3[6:0]; the compare is done after the
       seventh bit, before R/W arrives), K1 = 0xFF (sent when FIFO B is
       empty), K0 = 0x00 (clears comm); COMPARE = 7
     - CFG2: slot 1 = comm == K3 (code 13), slot 2 = flag2 (14), slot 3 =
       comm[0] (5): CFG2 = 0x5ED0; slot 0 stays in_prev[0] (SDA tracking)
     - CFG3 = sampler on input 2, rising, shift + count2, flag2 swaps the
       edge: PRISM_CFG3_SMP_EN | SRC(2) | RISE | SHIFT | CNT2 | INV
     - FIFO A (own, RX) receives the bytes the master writes; FIFO B
       (shard 1's, TX mode) holds the bytes the master reads
     - the host interrupt fires at a STOP and when the master NAKs a read
       byte (end of a read)

   Not handled: clock stretching (never needed: the FSM keeps up), a
   general call, FIFO A full (the push is dropped, the byte still ACKed).

   The Hardcaml rendering of chromas/chroma_i2c_slave.v (13 states).
   STATE_DATA_A's bare "else next_state = STATE_DATA_B" (DATA_B = DATA_A
   + 1) is the dialect's inc, written `inc`: when DATA_B then matches
   nothing the machine RETURNS to DATA_A (the auto-loop), which is how the
   two states alternate; a plain `next` would not be equivalent.
   ================================================================================== *)
open Hardcaml
open Prism_chroma
open Dsl

(* ==================================================================================
   States (the order is the state numbering = the Verilog localparams,
   STATE_IDLE = 0 ... STATE_MACK_ACK = 12)
   ================================================================================== *)
module States = struct
  type t =
    | Idle        (* STATE_IDLE      = 0:  track SDA; START = SDA falls while SCL high *)
    | Addr_wait   (* STATE_ADDR_WAIT = 1:  7 bits in: ours? *)
    | Addr_rw     (* STATE_ADDR_RW   = 2:  8th bit: R/W into flag2 *)
    | Ack1        (* STATE_ACK1      = 3:  wait SCL low *)
    | Ack2        (* STATE_ACK2      = 4:  SDA low, wait SCL high *)
    | Ack3        (* STATE_ACK3      = 5:  SDA low, wait SCL low; write: clear comm *)
    | Ack3r       (* STATE_ACK3R     = 6:  read: first byte from FIFO B (or 0xFF) *)
    | Data_a      (* STATE_DATA_A    = 7:  receive: START/STOP while SCL high, or 8 bits *)
    | Data_b      (* STATE_DATA_B    = 8:  receive: track SDA while SCL low *)
    | Resync      (* STATE_RESYNC    = 9:  SDA moved while SCL high: STOP or repeated START *)
    | Tx_wait     (* STATE_TX_WAIT   = 10: transmit: 8 bits out *)
    | Mack1       (* STATE_MACK1     = 11: the master's ACK / NAK at SCL high *)
    | Mack_ack    (* STATE_MACK_ACK  = 12: ACKed: next byte at SCL low *)
  [@@deriving sexp_of, compare, enumerate]
end

let chroma =
  let open Signal in
  let open States in
  let i = Tinyqv.inputs () and o = Tinyqv.outputs in

  (* ==================================================================================
     Inputs (in_data[k] of the Verilog)
     ================================================================================== *)
  let sda = i.pin_in.(0)              (* in_data[0]:  SDA level *)
  and shift_data = i.shift_data       (* in_data[7]:  comm MSB: the bit to send *)
  and scl = i.pin_in.(2)              (* in_data[2]:  SCL level (ui_in[2]) *)
  and count2_cmp = i.count2_cmp       (* in_data[11]: >= 7 SCL edges since the last clear *)
  and shift_zero = i.shift_term       (* in_data[14]: shift count at 0 (before the first or after the 8th) *)
  and in_prev0 = i.slot.(0)           (* in_data[16]: SDA as last captured (tree-fire capture) *)
  and addr_match = i.slot.(1)         (* in_data[17]: comm == K3 (slot code 13) *)
  and reading = i.slot.(2)            (* in_data[18]: flag2 (slot code 14): a read in progress *)
  and rw_bit = i.slot.(3)             (* in_data[19]: comm[0] (slot code 5) *)
  and fifo_b_empty = i.fifo_b_e in    (* in_data[26]: nothing to send *)

  (* ==================================================================================
     Outputs (out_data[k] / cond_out[k] of the Verilog)
     (the other out_data bits are unused by this chroma; cond_out[1] is unused and
     stays 0)
     ================================================================================== *)
  let latch_flag = o.latch            (* out_data[4]:  OUT_LATCH: flag2 <= flag2_val *)
  and fifo_op = o.fifo_op             (* out_data[5]:  OUT_FIFO_WR_RD: push comm into A / pop B into comm *)
  and count2_inc = o.count2_inc       (* out_data[9]:  OUT_COUNT2_INC *)
  and count2_dec = o.count2_dec       (* out_data[10]: OUT_COUNT2_DEC (with inc: clear count2) *)
  and host_irq = o.host_irq           (* out_data[14]: OUT_HOST_INTERRUPT *)
  and push_pop = o.sema_clear         (* out_data[15]: OUT_FIFO_PUSH_POP: 1 = FIFO B *)
  and comm_load = o.comm_load         (* out_data[16]: OUT_COMM_LOAD: comm <= K[ksel] *)
  and ksel0 = o.k_sel0                (* out_data[18]: OUT_K_SEL0: 1 = K1 (0xFF), 0 = K0 (0x00) *)
  and flag2_val = o.sema_set          (* out_data[19]: OUT_FLAG2 *)
  and sda_low = o.cond_out0 in        (* cond_out[0]: pull SDA low; its default 0 = SDA released *)

  (* ==================================================================================
     Configuration (CFG0): the fields the Verilog localparams set to 1,
     everything else at its default (0):
       SHIFT_IN_SEL 0 (SDA on ui_in[0] feeds the shifter), CLR_NOT_LOAD 0,
       LATCH_IN_OUT 0, SHIFT_DIR 0 (MSB first), SHIFT_24_EN 0, COUNT32 0,
       COUNT3_EN 0 (pin_out[3] is count3's second command bit (was the
       count2 decrement enable)), COUNT_UP 0, WRAP_PRELOAD 0,
       SHIFT_LOAD_ONE 0, COMM_LOAD_ONE 0, IN_SYNC_SEL 0, CRC_MODE 0,
       CRC_REFLECT 0, FIFO_DIR_TX 0 (FIFO A is RX: the bytes written to
       us), SEMA_SET_WINS 0, CRC_INIT_ONES 0, CRC_XOR_OUT 0, CRC_SRC_OUT 0,
       SHIFT_IN_COND 0, FIFO_SRAM 0
     ================================================================================== *)
  let ctrl =
    Tinyqv.Cfg0.{ default with
                  shift_in_sel = 0              (* SHIFT_IN_SEL = 0: SDA on ui_in[0] feeds the shifter *)
                ; shift_en = true               (* SHIFT_EN *)
                ; shift_dir = Msb_first         (* SHIFT_DIR = 0: MSB first *)
                ; latch_en = true               (* LATCH2: OUT_LATCH enabled (flag2 = read in progress) *)
                ; fifo_dir = Rx                 (* FIFO_DIR_TX = 0: FIFO A is RX: the bytes written to us *)
                ; flag_latch = true             (* FLAG_LATCH: OUT_LATCH stores output 19 in flag2 *)
                ; comm_load_k = true }          (* COMM_LOAD_K: OUT_COMM_LOAD takes K0 / K1 *)
  in
  { name = "chroma_i2c_slave"
  ; states = (module States)
  ; ctrl_reg = Tinyqv.Cfg0.to_int ctrl

  (* ==================================================================================
     uo_out[7:1] sources, 3 bits per pin: UO1_SRC = PIN_OFF, UO3..UO7 = PIN_OFF
     ================================================================================== *)
  ; pinmux_reg = Tinyqv.Pinmux.to_int [ 2, Cond_out 0 ]               (* UO2_SRC = PIN_COND0: SDA pull-low *)
  ; default_next = Idle                                               (* default: next_state = STATE_IDLE *)

  (* ==================================================================================
     the defaults before the case: every output 0, cond_out[0] = 0 (SDA
     released), cond_out[1] = 0
     ================================================================================== *)
  ; globals = []

  (* Next state and outputs *)
  ; body = (function
      (* ==================================================================================
         IDLE: track SDA (through in_prev0); START = SDA falls while SCL high.
         ================================================================================== *)
      | Idle ->
        if_ ((sda ^: in_prev0) &: scl &: ~:sda)
          [ set comm_load                                             (* comm <= K0 = 0, shift count 0 *)
          ; set count2_inc
          ; set count2_dec                                            (* inc + dec = clear count2 *)
          ; set latch_flag                                            (* flag2 <= 0: rising-edge sampling *)
          ; next Addr_wait ]
        @@ when_ (sda ^: in_prev0)
             [ next Idle ]                                            (* re-capture in_prev0 *)

      (* ==================================================================================
         ADDR_WAIT: 7 bits in: ours? The first of the address states (ADDR_WAIT,
         ADDR_RW): after 7 SCL edges comm = {0, a6..a0}; then the R/W bit.
         ================================================================================== *)
      | Addr_wait ->
        if_ (count2_cmp &: addr_match) [ next Addr_rw ]
        @@ when_ count2_cmp [ next Idle ]                             (* not for us *)

      (* ==================================================================================
         ADDR_RW: 8th bit: R/W into flag2.
         ================================================================================== *)
      | Addr_rw ->
        if_ (shift_zero &: rw_bit)
          [ set latch_flag                                            (* flag2 <= 1: a read, falling-edge sampling *)
          ; set flag2_val
          ; next Ack1 ]
        @@ when_ shift_zero
             [ set latch_flag                                         (* flag2 <= 0: a write *)
             ; next Ack1 ]

      (* ==================================================================================
         ACK1: wait SCL low. The first of our ACK states (ACK1, ACK2, ACK3, ACK3R):
         SDA low through the ninth clock.
         ================================================================================== *)
      | Ack1 ->
        when_ ~:scl [ next Ack2 ]

      (* ==================================================================================
         ACK2: SDA low, wait SCL high.
         ================================================================================== *)
      | Ack2 ->
        [ set sda_low ]
        @ when_ scl [ next Ack3 ]

      (* ==================================================================================
         ACK3: SDA low, wait SCL low; write: clear comm.
         ================================================================================== *)
      | Ack3 ->
        [ set sda_low ]
        @ if_ (~:scl &: reading) [ next Ack3r ]
        @@ when_ ~:scl
             [ set comm_load                                          (* write: comm <= 0, shift count 0 *)
             ; set count2_inc                                         (* and the edge count *)
             ; set count2_dec                                         (* inc + dec = clear count2 *)
             ; next Data_a ]

      (* ==================================================================================
         ACK3R: read: first byte from FIFO B (or 0xFF).
         ================================================================================== *)
      | Ack3r ->
        [ set sda_low ]
        @ if_ ~:fifo_b_empty
            [ set fifo_op                                             (* comm <= FIFO B *)
            ; set push_pop
            ; set count2_inc
            ; set count2_dec                                          (* inc + dec = clear count2 *)
            ; next Tx_wait ]
            [ set comm_load                                           (* comm <= K1 = 0xFF *)
            ; set ksel0
            ; set count2_inc
            ; set count2_dec                                          (* inc + dec = clear count2 *)
            ; next Tx_wait ]

      (* ==================================================================================
         DATA_A: receive: START/STOP while SCL high, or 8 bits. The sampler shifts on
         SCL rising edges; DATA_A and DATA_B alternate (A: SDA moved while SCL high /
         8 bits in; B: track SDA while SCL low).
         ================================================================================== *)
      | Data_a ->
        if_ ((sda ^: in_prev0) &: scl) [ next Resync ]
        @@ elif (count2_cmp &: shift_zero)                            (* 8 edges since the ACK, 8 shifts *)
             [ set fifo_op                                            (* push comm into FIFO A *)
             ; next Ack1 ]
        @@ [ inc ]                                                    (* else next_state = STATE_DATA_B: inc, B returns here *)

      (* ==================================================================================
         DATA_B: receive: track SDA while SCL low.
         ================================================================================== *)
      | Data_b ->
        when_ ((sda ^: in_prev0) &: ~:scl)
          [ next Data_a ]                                             (* re-capture in_prev0 *)

      (* ==================================================================================
         RESYNC: SDA moved while SCL high: STOP or repeated START.
         ================================================================================== *)
      | Resync ->
        if_ sda
          [ set host_irq                                              (* STOP *)
          ; next Idle ]
          [ set comm_load                                             (* repeated START *)
          ; set count2_inc
          ; set count2_dec                                            (* inc + dec = clear count2 *)
          ; set latch_flag
          ; next Addr_wait ]

      (* ==================================================================================
         TX_WAIT: transmit: 8 bits out. The first of the transmit states (TX_WAIT,
         MACK1, MACK_ACK): the sampler shifts on SCL falling edges (flag2 = 1).
         ================================================================================== *)
      | Tx_wait ->
        [ sda_low <-- ~:shift_data ]                                  (* bit 0: SDA low; bit 1: released *)
        @ when_ (count2_cmp &: shift_zero)                            (* 8 falling edges, 8 shifts *)
            [ next Mack1 ]

      (* ==================================================================================
         MACK1: the master's ACK / NAK at SCL high.
         ================================================================================== *)
      | Mack1 ->
        if_ (scl &: ~:sda)
          [ next Mack_ack ]                                           (* ACK: more *)
        @@ when_ (scl &: sda)
             [ set latch_flag                                         (* NAK: done, flag2 <= 0 *)
             ; set host_irq
             ; next Idle ]

      (* ==================================================================================
         MACK_ACK: ACKed: next byte at SCL low.
         ================================================================================== *)
      | Mack_ack ->
        if_ (~:scl &: ~:fifo_b_empty)
          [ set fifo_op
          ; set push_pop
          ; set count2_inc
          ; set count2_dec                                            (* inc + dec = clear count2 *)
          ; next Tx_wait ]
        @@ when_ ~:scl
             [ set comm_load
             ; set ksel0
             ; set count2_inc
             ; set count2_dec                                         (* inc + dec = clear count2 *)
             ; next Tx_wait ])
  }

let () =
  let argv = Sys.argv in
  let cfg = if Array.length argv > 1 then argv.(1) else "tinyqv32.cfg" in
  let dir = if Array.length argv > 2 then argv.(2) else "." in
  Prism_chroma.run ~cfg ~dir ~source:"i2c_slave.ml" chroma
