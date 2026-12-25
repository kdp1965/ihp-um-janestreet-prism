(* ==================================================================================
   PRISM I2C master (controller) Chroma

   Drives an I2C bus through two external open-drain (tri-state) buffers:
   each of SCL and SDA has one PRISM output meaning "pull the line low"
   (1 = the buffer drives the line low, 0 = released, so the idle level of
   an unset output releases the bus), and the line levels come back on
   ui_in pins.  Standard-mode timing from count1: every SCL phase lasts
   PRELOAD + 1 clocks (SCL low = 2 phases, SDA changing mid-way; SCL high
   = 1 phase; at 60 MHz PRELOAD = 199 gives 100 kHz).  No clock
   stretching support, no arbitration.

     PRISM_SIGNAL    TT Pin        Function
     ============    ===========   ======================
     cond_out[0]     uo_out[1]     SDA pull-low (1 = drive SDA low)   [test board line A]
     pin_out[0]      uo_out[2]     SCL pull-low (1 = drive SCL low)   [line B]
     pin_in.(2)      ui_in[2]      SDA level (the shifter's input)    [line A's read-back]
     pin_in.(0)      ui_in[0]      SCL level (unused so far: no stretching) [line B's read-back]

   SDA on line A and SCL on line B (2026-12-24; before, the other way round):
   the test board's J_I2C header is GND / VPU / SDA / SCL and the common
   128 x 64 OLED modules are GND / VCC / SCL / SDA, so with the lines
   swapped in the chroma the module plugs straight in.  Not ui_in[1]:
   TinyQV samples ui_in[1] at reset and a pulled-up bus line there would
   select its debug output mode.

   Host side (shard 0, unfractured: it owns both FIFOs):
     - FIFO B (shard 1's, TX mode: the host writes) = the bytes to send,
       the first one the address with R/W = 0
     - CONST K0 = the address byte with R/W = 1 for a read; COMPARE = the
       number of bytes to read (0 = no read phase); CFG2[3:0] = 14 so that
       input 16 is flag2 (the "read phase" flag the FSM sets)
     - host_in[0] = 1 starts a transaction: START, the FIFO B bytes each
       followed by the slave's ACK; then, if COMPARE != 0, a repeated START
       (or the first START if FIFO B was empty), K0, and COMPARE bytes read
       into FIFO A (own, RX mode) with ACK, the last one NAK; STOP; host
       interrupt.  count2 = the bytes read.  A NAK from the slave aborts
       with a STOP: the unsent bytes stay in FIFO B (the host's error flag).
     - the FSM waits in DONE until host_in[0] is cleared.

   Configuration (ctrl_reg = CFG0): comm shifts MSB first with SDA
   (ui_in[2]) as the shifter input, count1 24-bit down counter, FIFO A RX,
   comm_load_k, flag_latch + latch_en (flag2 = read phase).

   The core holds the state register: reset (and fsm_enable = 0) puts it
   in state 0 = Idle; the state codes are the declaration order of
   States.t below, the same order as the Verilog localparams.

   The Hardcaml rendering of chromas/chroma_i2c_master.v (25 states).
   ================================================================================== *)
open Hardcaml
open Prism_chroma
open Dsl

(* ==================================================================================
   States (the order is the state numbering: Idle = 0 ... Done = 24)
   ================================================================================== *)
module States = struct
  type t =
    | Idle        (* 0: bus released *)
    | Start1      (* 1: SDA low while SCL high *)
    | Start2      (* 2: SCL low; fetch the first byte *)
    | Tx_low      (* 3: SCL low, bit on SDA *)
    | Tx_high     (* 4: SCL high, slave samples *)
    | Tx_fall     (* 5: SCL low again, bit held, then shift *)
    | Tx_check    (* 6: 8 bits sent? *)
    | Ack_low     (* 7: SDA released for the slave's ACK *)
    | Ack_high    (* 8: sample ACK at the end of SCL high *)
    | Ack_fall    (* 9: SCL low; read phase -> receive *)
    | Ack_next1   (* 10: more bytes to send? *)
    | Ack_next2   (* 11: read phase wanted, else STOP *)
    | Nak_fall    (* 12: slave NAK: SCL low, then STOP *)
    | Rs_low      (* 13: repeated START: SDA up while SCL low *)
    | Rs_high     (* 14: SCL up, then START1 *)
    | Rx_low      (* 15: SCL low, SDA released *)
    | Rx_high     (* 16: SCL high, sample SDA at the end (shift in) *)
    | Rx_check    (* 17: 8 bits in? push into FIFO A *)
    | Mack_low    (* 18: master ACK (NAK on the last byte) *)
    | Mack_high   (* 19: SCL high, the ACK / NAK held for the slave *)
    | Mack_fall   (* 20: SCL low, ACK held; next byte or STOP *)
    | Stop_low    (* 21: SDA low while SCL low *)
    | Stop_high   (* 22: SCL released *)
    | Stop_rel    (* 23: SDA released: STOP *)
    | Done        (* 24: interrupt raised; wait for host_in[0] = 0 *)
  [@@deriving sexp_of, compare, enumerate]
end

let chroma =
  let open Signal in
  let open States in
  let i = Tinyqv.inputs () and o = Tinyqv.outputs in

  (* ==================================================================================
     Inputs (in_data[k] of the Verilog, by their meaning in this chroma)
     ================================================================================== *)
  let sda_in = i.pin_in.(2)           (* in_data[2]:  SDA level (ui_in[2]) *)
  and shift_data = i.shift_data       (* in_data[7]:  comm MSB: the bit to send *)
  and host0 = i.host_in0              (* in_data[8]:  go *)
  and count1_zero = i.count1_term     (* in_data[10]: phase timer done *)
  and count2_cmp = i.count2_cmp       (* in_data[11]: bytes read >= COMPARE *)
  and shift_zero = i.shift_term       (* in_data[14]: 8 shifts done *)
  and read_phase = i.slot.(0)         (* in_data[16]: flag2 via CFG2 slot code 14 *)
  and fifo_b_empty = i.fifo_b_e in    (* in_data[26]: FIFO B empty (nothing more to send) *)

  (* ==================================================================================
     Outputs (out_data[k] / cond_out[k] of the Verilog, by their meaning)
     (the other out_data bits are unused by this chroma: 18, 20 = K select 0 ->
     K0; cond_out[1] is unused and stays 0)
     ================================================================================== *)
  let scl_low = o.pin_out.(0)         (* out_data[0]  pin_out[0]: pull SCL low *)
  and latch_flag = o.latch            (* out_data[4]  OUT_LATCH: store flag2_val in flag2 *)
  and fifo_op = o.fifo_op             (* out_data[5]  OUT_FIFO_WR_RD: pop B into comm / push comm into A *)
  and count1_dec = o.count1_step      (* out_data[6]  OUT_COUNT1_INC_DEC *)
  and count1_load = o.count1_load     (* out_data[7]  OUT_COUNT1_CLEAR_LOAD *)
  and shift_en = o.shift              (* out_data[8]  OUT_SHIFT *)
  and count2_inc = o.count2_inc       (* out_data[9]  OUT_COUNT2_INC *)
  and count2_dec = o.count2_dec       (* out_data[10] OUT_COUNT2_DEC (with inc: clear count2) *)
  and host_irq = o.host_irq           (* out_data[14] OUT_HOST_INTERRUPT *)
  and push_pop = o.sema_clear         (* out_data[15] OUT_FIFO_PUSH_POP: 1 = FIFO B (pop), 0 = FIFO A (push) *)
  and comm_load = o.comm_load         (* out_data[16] OUT_COMM_LOAD: comm <= K0 *)
  and flag2_val = o.sema_set          (* out_data[19] OUT_FLAG2: the value latched into flag2 *)
  and sda_low = o.cond_out0 in        (* cond_out[0]: pull SDA low; its default 0 = SDA released *)

  (* ==================================================================================
     Configuration (CFG0): the fields the Verilog localparams set to 1,
     everything else at its default (0)
       SHIFT_IN_SEL   2    SDA on ui_in[2] feeds the shifter
       CLR_NOT_LOAD   0    OUT_COUNT1_CLEAR_LOAD loads from preload
       SHIFT_EN       1
       SHIFT_DIR      0    MSB first
       SHIFT_24_EN    0    comm (8-bit) shifts
       COUNT32        0    count1 is the 24-bit down counter
       COUNT3_EN      0    pin_out[3] is count3's second command bit
                           (was the count2 decrement enable)
       LATCH2         1    OUT_LATCH enabled (stores the read-phase flag)
       COUNT_UP       0    count1 counts down
       FIFO_DIR_TX    0    FIFO A is RX: the FSM pushes the bytes read
       FLAG_LATCH     1    OUT_LATCH stores output 19 in flag2
       COMM_LOAD_K    1    OUT_COMM_LOAD takes K0 (the read address)
       IN_SYNC_SEL 0, CRC_MODE 0 (no CRC), COMM_LOAD_ONE 0, FIFO_SRAM 0
     ================================================================================== *)
  let ctrl =
    Tinyqv.Cfg0.{ default with
                  shift_in_sel = 2;             (* SHIFT_IN_SEL = 2: SDA on ui_in[2] feeds the shifter *)
                  shift_en = true;              (* SHIFT_EN: the comm shifter runs on OUT_SHIFT *)
                  shift_dir = Msb_first;        (* SHIFT_DIR = 0: MSB first (I2C sends the MSB first) *)
                  latch_en = true;              (* LATCH2: OUT_LATCH enabled (stores the read-phase flag) *)
                  fifo_dir = Rx;                (* FIFO_DIR_TX = 0: FIFO A is RX, the FSM pushes the bytes read *)
                  flag_latch = true;            (* FLAG_LATCH: OUT_LATCH stores output 19 (flag2_val) in flag2 *)
                  comm_load_k = true }          (* COMM_LOAD_K: OUT_COMM_LOAD takes K0 (the read address) *)
  in
  { name = "chroma_i2c_master"
  ; states = (module States)
  ; ctrl_reg = Tinyqv.Cfg0.to_int ctrl

  (* ==================================================================================
     uo_out[7:1] sources, 3 bits per pin: pin_out[k], cond_out[k], the
     shifter's output bit, or 7 = this chroma leaves the pin alone
     (UO3..UO7 = PIN_OFF)
     ================================================================================== *)
  ; pinmux_reg = Tinyqv.Pinmux.to_int [ 1, Cond_out 0;                (* UO1_SRC = PIN_COND0: SDA pull-low (line A) *)
                                        2, Pin_out 0 ]                (* UO2_SRC = PIN_OUT0:  SCL pull-low (line B) *)
  ; default_next = Idle                                               (* default: next_state = STATE_IDLE *)

  (* ==================================================================================
     the defaults before the case: every output 0, i.e. scl_low = 0 and
     cond_out[0] = 0 = SDA released (the bus idles released), no counter
     step, no load, no shift, no FIFO op, no interrupt; cond_out[1] = 0
     ================================================================================== *)
  ; globals = []

  (* Next state and outputs *)
  ; body = (function
      (* ==================================================================================
         IDLE: bus released.
         ================================================================================== *)
      | Idle ->
        when_ host0
          [ set count2_inc; set count2_dec;                   (* inc + dec = clear count2 *)
            set count1_load;
            set latch_flag;                                       (* read phase flag <= 0 (flag2_val stays 0) *)
            next Start1 ]

      (* ==================================================================================
         START1: SDA low while SCL high. The first of the START states (START1,
         START2): SDA falls while SCL is high, then SCL falls.
         ================================================================================== *)
      | Start1 ->
        [ set sda_low;                                            (* SDA low *)
          set count1_dec ]
        @ when_ count1_zero [ set count1_load; next Start2 ]

      (* ==================================================================================
         START2: SCL low; fetch the first byte.
         ================================================================================== *)
      | Start2 ->
        [ set sda_low; set scl_low; set count1_dec ]
        @ if_ (count1_zero &: ~:fifo_b_empty)                         (* the address (or next) byte from FIFO B *)
            [ set fifo_op; set push_pop;                      (* pop FIFO B into comm *)
              set count1_load; next Tx_low ]
        @@ when_ count1_zero                                          (* nothing to write: the read address from K0 *)
             [ set comm_load; set latch_flag;
               set flag2_val;                                     (* read phase flag <= 1 *)
               set count1_load; next Tx_low ]

      (* ==================================================================================
         TX_LOW: SCL low, bit on SDA. The first of the transmit states (TX_LOW,
         TX_HIGH, TX_FALL, TX_CHECK): one byte, MSB first, low (bit set) / high / low
         (bit held) per bit.
         ================================================================================== *)
      | Tx_low ->
        [ set scl_low;
          sda_low <-- ~:shift_data;                                   (* bit 0 = SDA low; bit 1 = SDA released *)
          set count1_dec ]
        @ when_ count1_zero [ set count1_load; next Tx_high ]

      (* ==================================================================================
         TX_HIGH: SCL high, slave samples.
         ================================================================================== *)
      | Tx_high ->
        [ sda_low <-- ~:shift_data;                                   (* the bit held while the slave samples *)
          set count1_dec ]
        @ when_ count1_zero [ set count1_load; next Tx_fall ]

      (* ==================================================================================
         TX_FALL: SCL low again, bit held, then shift.
         ================================================================================== *)
      | Tx_fall ->
        [ set scl_low; sda_low <-- ~:shift_data;                  (* the bit held through SCL's fall *)
          set count1_dec ]
        @ when_ count1_zero
            [ set shift_en;                                       (* next bit *)
              set count1_load; next Tx_check ]

      (* ==================================================================================
         TX_CHECK: 8 bits sent?
         ================================================================================== *)
      | Tx_check ->
        [ set scl_low; sda_low <-- ~:shift_data ]                 (* the new MSB already on SDA *)
        @ if_ shift_zero [ next Ack_low ]                             (* 8 bits sent *)
            [ next Tx_low ]

      (* ==================================================================================
         ACK_LOW: SDA released for the slave's ACK. The first of the slave-ACK states
         (ACK_LOW, ACK_HIGH, ACK_FALL, ACK_NEXT1, ACK_NEXT2, NAK_FALL): SDA released,
         sampled at the end of SCL high.
         ================================================================================== *)
      | Ack_low ->
        [ set scl_low; set count1_dec ]                       (* SDA released (sda_low default 0) *)
        @ when_ count1_zero [ set count1_load; next Ack_high ]

      (* ==================================================================================
         ACK_HIGH: sample ACK at the end of SCL high.
         ================================================================================== *)
      | Ack_high ->
        [ set count1_dec ]
        @ if_ (count1_zero &: ~:sda_in)                               (* ACK *)
            [ set count1_load; next Ack_fall ]
        @@ when_ count1_zero                                          (* NAK: abort with a STOP *)
             [ set count1_load; next Nak_fall ]

      (* ==================================================================================
         ACK_FALL: SCL low; read phase -> receive.
         ================================================================================== *)
      | Ack_fall ->
        [ set scl_low; set count1_dec ]
        @ if_ (count1_zero &: read_phase)                             (* the read address was ACKed: receive *)
            [ set count1_load; next Rx_low ]
        @@ when_ count1_zero [ next Ack_next1 ]

      (* ==================================================================================
         ACK_NEXT1: more bytes to send?
         ================================================================================== *)
      | Ack_next1 ->
        [ set scl_low ]
        @ if_ ~:fifo_b_empty                                          (* next byte to send *)
            [ set fifo_op; set push_pop;                      (* pop FIFO B into comm *)
              set count1_load; next Tx_low ]
            [ next Ack_next2 ]

      (* ==================================================================================
         ACK_NEXT2: read phase wanted, else STOP.
         ================================================================================== *)
      | Ack_next2 ->
        [ set scl_low; set count1_load ]
        @ if_ count2_cmp [ next Stop_low ]                            (* COMPARE = 0: no read phase *)
            [ next Rs_low ]                                           (* repeated START for the read *)

      (* ==================================================================================
         NAK_FALL: slave NAK: SCL low, then STOP.
         ================================================================================== *)
      | Nak_fall ->
        [ set scl_low; set count1_dec ]
        @ when_ count1_zero [ set count1_load; next Stop_low ]

      (* ==================================================================================
         RS_LOW: repeated START: SDA up while SCL low. The first of the repeated-START
         states (RS_LOW, RS_HIGH): SDA up while SCL low, SCL up, then START1.
         ================================================================================== *)
      | Rs_low ->
        [ set scl_low; set count1_dec ]
        @ when_ count1_zero [ set count1_load; next Rs_high ]

      (* ==================================================================================
         RS_HIGH: SCL up, then START1.
         ================================================================================== *)
      | Rs_high ->
        [ set count1_dec ]
        @ when_ count1_zero [ set count1_load; next Start1 ]

      (* ==================================================================================
         RX_LOW: SCL low, SDA released. The first of the receive states (RX_LOW,
         RX_HIGH, RX_CHECK): one byte, SDA released, sampled at the end of SCL high.
         ================================================================================== *)
      | Rx_low ->
        [ set scl_low; set count1_dec ]
        @ when_ count1_zero [ set count1_load; next Rx_high ]

      (* ==================================================================================
         RX_HIGH: SCL high, sample SDA at the end (shift in).
         ================================================================================== *)
      | Rx_high ->
        [ set count1_dec ]
        @ when_ count1_zero
            [ set shift_en;                                       (* shift SDA in *)
              set count1_load; next Rx_check ]

      (* ==================================================================================
         RX_CHECK: 8 bits in?  push into FIFO A.
         ================================================================================== *)
      | Rx_check ->
        [ set scl_low ]
        @ if_ shift_zero                                              (* a whole byte: into FIFO A *)
            [ set fifo_op;                                        (* push comm into FIFO A (push_pop = 0) *)
              set count2_inc;                                     (* count2 = the bytes read *)
              next Mack_low ]
            [ next Rx_low ]

      (* ==================================================================================
         MACK_LOW: master ACK (NAK on the last byte). The first of the master-ACK
         states (MACK_LOW, MACK_HIGH, MACK_FALL): ACK = SDA low, NAK = SDA released
         after the last byte.
         ================================================================================== *)
      | Mack_low ->
        [ set scl_low;
          sda_low <-- ~:count2_cmp;                                   (* ACK = SDA low; count2 >= COMPARE: NAK = released *)
          set count1_dec ]
        @ when_ count1_zero [ set count1_load; next Mack_high ]

      (* ==================================================================================
         MACK_HIGH: SCL high, the ACK / NAK held for the slave.
         ================================================================================== *)
      | Mack_high ->
        [ sda_low <-- ~:count2_cmp; set count1_dec ]
        @ when_ count1_zero [ set count1_load; next Mack_fall ]

      (* ==================================================================================
         MACK_FALL: SCL low, ACK held; next byte or STOP.
         ================================================================================== *)
      | Mack_fall ->
        [ set scl_low; sda_low <-- ~:count2_cmp; set count1_dec ]
        @ if_ (count1_zero &: count2_cmp)                             (* that was the last byte *)
            [ set count1_load; next Stop_low ]
        @@ when_ count1_zero [ set count1_load; next Rx_low ]

      (* ==================================================================================
         STOP_LOW: SDA low while SCL low. The first of the STOP states (STOP_LOW,
         STOP_HIGH, STOP_REL): SDA low, SCL up, SDA up.
         ================================================================================== *)
      | Stop_low ->
        [ set scl_low; set sda_low; set count1_dec ]
        @ when_ count1_zero [ set count1_load; next Stop_high ]

      (* ==================================================================================
         STOP_HIGH: SCL released.
         ================================================================================== *)
      | Stop_high ->
        [ set sda_low; set count1_dec ]
        @ when_ count1_zero [ set count1_load; next Stop_rel ]

      (* ==================================================================================
         STOP_REL: SDA released: STOP.
         ================================================================================== *)
      | Stop_rel ->
        [ set count1_dec ]                                        (* SDA released while SCL is high = STOP *)
        @ when_ count1_zero
            [ set host_irq;                                       (* transaction done *)
              next Done ]

      (* ==================================================================================
         DONE: interrupt raised; wait for host_in[0] = 0.
         ================================================================================== *)
      | Done ->
        when_ ~:host0 [ next Idle ])                                  (* wait for host_in[0] = 0 *)
  }

let () =
  let argv = Sys.argv in
  let cfg = if Array.length argv > 1 then argv.(1) else "tinyqv32.cfg" in
  let dir = if Array.length argv > 2 then argv.(2) else "." in
  Prism_chroma.run ~cfg ~dir ~source:"i2c_master.ml" chroma
