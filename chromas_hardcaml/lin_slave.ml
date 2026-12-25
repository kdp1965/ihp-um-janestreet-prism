(* ==================================================================================
   PRISM LIN 2.x slave node Chroma (2026-12-23: 31 states)

   A LIN slave on one bus wire: break detection, sync and protected
   identifier, one subscribe frame (the data into FIFO A with the checksum
   verified) and one publish frame (the data from FIFO B with the checksum
   appended), classic or enhanced checksum by the identifier, a wake-up
   pulse on request.  The bus is a pulled-up wire behind a transceiver (or
   an open-drain buffer): one output means "pull the bus dominant", the
   wire's level comes back on an input.

     PRISM_SIGNAL    TT Pin        Function
     ============    ===========   ======================
     prism_in[0]     ui_in[0]      LIN RX: the bus level (1 = recessive), also the shifter input
     cond_out[0]     uo_out[1]     LIN TX pull-low (1 = drive dominant; a transceiver's TXD is its inverse)

   Timing.  Receive: count1 counts up and wraps at PRELOAD (= bit - 1), so
   count1_term is a tick once per bit; the sampler (CFG3: input 0, falling
   edge, timer action, preset k = 1) sets count1 to PRELOAD >> 1 on every
   falling edge, which puts the ticks half a bit after each 1 -> 0 edge:
   the start bit and every data bit are sampled at their middle and the
   FSM never reloads count1 for timing (the UART receiver's bit clock).
   Transmit: timer 2 (PRELOAD2 = bit - 1, restart on entry into TXS) is
   the bit clock, because our own falling edges would move count1.  count1
   is also the checksum addend (CFG0[4]: OUT_COUNT1_CLEAR_LOAD loads it
   from comm) - a load between two bytes is harmless, the next start edge
   presets it again.  PRELOAD must be >= 255 for that (a loaded byte must
   sit below the wrap value), i.e. a bit of 256 clocks or more.

   Break: a byte is received as usual; at the stop-bit sample (9.5 bits)
   the bus still dominant means a break candidate, and count3, which
   counted the byte's ticks (8 data + the stop sample = 9), goes on
   counting dominant ticks until it reaches LIMIT3 (10: dominant at the
   10.5-bit tick = a run of at least 10.5 bits; LIN asks for >= 11 nominal,
   a 0x00 byte is 9.5).  A recessive tick before that is a corrupted byte
   (back to IDLE).  The delimiter needs no state: the sync byte's own start
   edge is the next event (SYNC_WAIT).

   Checksum (the CRC register in counter mode with acc8, CFG0[5]): the
   LIN checksum is the inverted modulo-256 sum with end-around carry.  Per
   byte: count1 <= comm, count += count1, and if the add carried, count +
   1 (ACC1 / ACC2 / ACC3).  The inversion at the end is 0xFF - sum: export
   the low byte into comm, count1 <= comm, preset the register to all ones
   (CFG0[25]) and count -= count1 (TXCEXP / TXCLD / TXCSUB), then export
   again and send the byte.  A received frame is good when the sum of all
   its bytes including the checksum is 0xFF: a final + 1 then carries, and
   crc_ok (FLAGS[10]) is that carry for the host to read.

   The sync byte is checked by the same arithmetic: before it the register
   is set to 0xAA (preset 0xFF, += K1 = 0xAB via count1, the clock after
   the load: count1 is the free-running bit clock), so 0x55 and only 0x55 makes
   it 0xFF, detected by + 1 -> carry (SYNCV).  0xFF or 0x00 (after that
   + 1) are both zero in ones' complement, so the frame's sum is unaffected.

   Identifiers: the PID byte is compared whole (parity bits included, so a
   wrong parity matches nothing): comm == K3 is the subscribe PID, count2 ==
   comm the publish PID (the host writes count2 once; the FSM never counts
   it).  Classic checksum (the PID not summed) when ID[5:3] = 111 (IDs 56-63:
   the diagnostic frames 60 / 61), read from comm bits 5:3 on input slots.

   Phase, in two FSM flags (OUT_LATCH + FLAG_LATCH: flag2 from output 19,
   F1 from cond_out[1]; cond_out[0] is the bus pin and is 0 in every state
   that latches, so F0 is always 0):
     flag2 F1
       0   0  IGNORE  (after a frame, a foreign PID, a bad sync: wait for a break)
       0   1  HEADER  (break seen: the sync byte, then the PID)
       1   1  DATA    (subscribe: every byte is pushed and summed until the bus
                       is quiet for LIMIT3 ticks, then + 1 and the interrupt)
       1   0  TX      (publish: data bytes from FIFO B; back to IGNORE as the
                       checksum byte goes out, which is how TXNEXT knows it was last)

   In the HEADER phase every byte is summed and then tested with + 1: a
   carry means the register was 0xFF, i.e. the sync byte landed on the 0xAA
   preset (the register is now 0x00: the enhanced sum starts); no carry
   means the byte was the PID (0x00 + PID + 1): - 1 restores the sum and
   the PID is matched.  A classic-checksum PID (ID 56-63, comm[5:3] = 111)
   is not added in ACC2: the register is preset to 0xFF instead, which is
   0 in ones' complement, and SYNCV sends such a byte to the PID match
   whatever the carry.

   Subscribe: FIFO A gets PID, data bytes and the checksum byte (the frame
   length is not known to the slave: the end is LIMIT3 ticks of silence);
   then the host interrupt with FLAGS[10] = 1 for a good checksum.
   Publish: the PID's sum loaded count1 with the PID (ACC1), so the bit
   clock is restarted from 0 (comm <= K0, ACC1 again) right after the
   match, about 10 clocks after the 9.5-bit stop sample: the next tick is
   one bit later, at 10.5 bits (response space half a bit), and the bytes
   in FIFO B go out until it is empty, then the checksum, then the
   interrupt.  The same count1 load shifts the receive ticks of the
   silence timeout by up to a bit (it counts 10 ticks from the last byte's
   value, not from its edge): the frame ends 9 to 10 bit times after the
   last byte's start edge.  Wake-up: host_in[1] high in IDLE pulls
   the bus dominant for LIMIT3 ticks (10 bits) and interrupts; the host
   clears host_in[1] before the pulse ends.

   Host set-up (see lin_tests.py): PRELOAD = bit - 1 (>= 255); PRELOAD2 =
   (bit - 1) | reload | state TXS; CFG3 = CNT_EN | SMP_EN | SMP_SRC(0) |
   SMP_FALL | SMP_TIMER | SMP_PRESET(1); CFG2: slot 0 (in 16) = comm == K3,
   slot 1 (in 17) = sampler pending, slots 2 / 3 (in 18 / 19) = comm[5] /
   comm[4], in 30 = comm[3], in 31 = flag2; CONST K3 = subscribe PID, K1 =
   0xAB, K0 = 0; LIMIT3 = 10; after enabling: COUNT2 = publish PID; shard 1
   CFG0 = FIFO TX (FIFO B holds the publish response).

   Not done: a break arriving less than LIMIT3 ticks after a subscribe
   response (the frame's end interrupt is skipped, the bytes stay in FIFO
   A), bit-error detection while transmitting, auto-baud from the sync byte
   (the FSM cannot write PRELOAD), event-triggered frames, go-to-sleep in
   hardware (subscribe to PID 0x3C and let the host decide).  Accepted
   though non-standard: a classic PID (0x3C, 0x7D, 0xFE, 0xBF) right after
   the break with no sync byte.

   The Hardcaml rendering of chromas/chroma_lin_slave.v (31 states).  The
   Verilog's bare "else next_state = <the next state>" legs (DISP -> ACC1,
   ACC2 -> ACC3, ACC3 -> ACC4, ACC4 -> DISP2, DISP2 -> SYNCV, SYNCV -> PIDM,
   PIDM -> IGNS, TXNEXT -> TXPOP) are yosys-prism's inc with its auto-loop:
   they are written `inc` here so the port keeps the hardware's behaviour.
   ================================================================================== *)
open Hardcaml
open Prism_chroma
open Dsl

(* ==================================================================================
   States (INC legs: DISP -> ACC1, ACC4 -> DISP2, DISP2 -> SYNCV, SYNCV -> PIDM,
   PIDM -> IGNS, TXNEXT -> TXPOP; their targets always exit.  A state has
   two jump targets besides itself / INC: a three-way branch costs a stub state)

   The declaration order is the state numbering, the same as the Verilog's
   case order and its localparam values (ST_IDLE = 0 ... ST_WAKE = 30).
   ================================================================================== *)
module States = struct
  type t =
    | Idle         (* ST_IDLE      = 0:  a falling edge starts a byte; host_in[1] a wake-up pulse *)
    | Start        (* ST_START     = 1:  mid start bit: still dominant? *)
    | Data         (* ST_DATA      = 2:  eight data bits at the ticks *)
    | Stop         (* ST_STOP      = 3:  mid stop bit: a byte, or a break candidate *)
    | Brk          (* ST_BRK       = 4:  dominant ticks until LIMIT3 *)
    | Brkc         (* ST_BRKC      = 5:  long enough? *)
    | Synca        (* ST_SYNCA     = 6:  sum += count1 (0xAB): 0xAA, the clock after the load *)
    | Sync_wait    (* ST_SYNC_WAIT = 7:  the sync byte's start edge *)
    | Wait         (* ST_WAIT      = 8:  in a frame: the next byte's start edge, or silence *)
    | Waitc        (* ST_WAITC     = 9:  LIMIT3 ticks of silence? *)
    | Endx         (* ST_ENDX      = 10: frame end: + 1 (good = carry), interrupt *)
    | Disp         (* ST_DISP      = 11: a byte arrived: by phase *)
    | Acc1         (* ST_ACC1      = 12: count1 <= comm *)
    | Acc2         (* ST_ACC2      = 13: sum += count1 (a classic PID: sum <= 0xFF) *)
    | Acc3         (* ST_ACC3      = 14: carry: sum += 1 *)
    | Acc4         (* ST_ACC4      = 15: publish: send it (first pass: TXWAIT); else DISP2 *)
    | Disp2        (* ST_DISP2     = 16: after the sum: data -> WAIT, header -> SYNCV *)
    | Syncv        (* ST_SYNCV     = 17: carry: it was the sync; else the PID (- 1) *)
    | Pidm         (* ST_PIDM      = 18: subscribe / publish / foreign *)
    | Igns         (* ST_IGNS      = 19: phase <= IGNORE *)
    | Txwait       (* ST_TXWAIT    = 20: the response space: the tick one bit after the PID's sum *)
    | Txs          (* ST_TXS       = 21: start bit (timer 2 restarts on entry) *)
    | Txd          (* ST_TXD       = 22: eight data bits *)
    | Txstop       (* ST_TXSTOP    = 23: stop bit *)
    | Txnext       (* ST_TXNEXT    = 24: another byte, the checksum, or done *)
    | Txpop        (* ST_TXPOP     = 25: pop FIFO B into comm *)
    | Txcexp       (* ST_TXCEXP    = 26: comm <= sum *)
    | Txcld        (* ST_TXCLD     = 27: count1 <= comm, sum <= 0xFF *)
    | Txcsub       (* ST_TXCSUB    = 28: sum -= count1: the inverted sum *)
    | Txcexp2      (* ST_TXCEXP2   = 29: comm <= checksum, phase <= IGNORE *)
    | Wake         (* ST_WAKE      = 30: dominant for LIMIT3 ticks *)
  [@@deriving sexp_of, compare, enumerate]
end

let chroma =
  let open Signal in
  let open States in
  let i = Tinyqv.inputs () and o = Tinyqv.outputs in

  (* ==================================================================================
     Inputs
     ================================================================================== *)
  let rxd = i.pin_in.(0)              (* in_data[0]:  the bus (1 = recessive) *)
  and shift_data = i.shift_data       (* in_data[7]:  comm[0]: the data bit to send *)
  and host1 = i.host_in1              (* in_data[9]:  host_in[1]: send a wake-up pulse *)
  and tick = i.count1_term            (* in_data[10]: count1_term: the receive bit clock (mid-bit) *)
  and f1 = i.latched_in1              (* in_data[13]: phase bit F1 (cond_out[1] latched) *)
  and shift_term = i.shift_term       (* in_data[14]: comm_count == 0: seven shifts since the load *)
  and pub_match = i.count2_eq_comm    (* in_data[15]: count2 == comm: the publish PID *)
  and sub_match = i.slot.(0)          (* in_data[16]: slot: comm == K3: the subscribe PID *)
  and pending = i.slot.(1)            (* in_data[17]: slot: a falling edge not yet consumed *)
  and c5 = i.slot.(2)                 (* in_data[18]: slot: comm[5] *)
  and c4 = i.slot.(3)                 (* in_data[19]: slot: comm[4] *)
  and carry = i.crc_ok                (* in_data[22]: crc_ok: the carry of the last add *)
  and fifob_empty = i.fifo_b_e        (* in_data[26]: FIFO B empty (shard 0 unfractured) *)
  and tick2 = i.slot_hi.(0)           (* in_data[28]: timer 2: the transmit bit clock *)
  and c3ge = i.slot_hi.(1)            (* in_data[29]: count3 >= LIMIT3 *)
  and c3 = i.slot_hi.(2)              (* in_data[30]: slot: comm[3] *)
  and flag2 = i.slot_hi.(3) in        (* in_data[31]: slot: phase bit flag2 (output 19 latched) *)

  (* ==================================================================================
     Outputs
     (out_data[2:0] and [10:9] are unused by this chroma)
     ================================================================================== *)
  let count3_hi = o.pin_out.(3)       (* out_data[3]:  pin_out[3]: count3 command bit 1 (10 = clear) *)
  and latch = o.latch                 (* out_data[4]:  OUT_LATCH: phase <= {out19, cond_out[1]} *)
  and fifo_op = o.fifo_op             (* out_data[5]:  OUT_FIFO_WR_RD: push comm into A / pop B into comm *)
  and count1_step = o.count1_step     (* out_data[6]:  OUT_COUNT1_INC_DEC: the receive bit clock runs always *)
  and count1_load = o.count1_load     (* out_data[7]:  OUT_COUNT1_CLEAR_LOAD: count1 <= comm *)
  and shift = o.shift                 (* out_data[8]:  OUT_SHIFT (also consumes the sampler's pending edge) *)
  and count3_lo = o.count3            (* out_data[11]: OUT_COUNT3: command bit 0 (01 = + 1) *)
  and crc_clear = o.crc_clear         (* out_data[12]: OUT_CRC_CLEAR *)
  and crc_update = o.crc_update       (* out_data[13]: OUT_CRC_UPDATE *)
  and host_irq = o.host_irq           (* out_data[14]: OUT_HOST_INTERRUPT *)
  and push_pop = o.sema_clear         (* out_data[15]: OUT_FIFO_PUSH_POP: 1 = FIFO B *)
  and comm_load = o.comm_load         (* out_data[16]: OUT_COMM_LOAD: comm <= K[{ksel1, ksel0}] *)
  and load_crc = o.load_crc           (* out_data[17]: OUT_LOAD_CRC *)
  and ksel0 = o.k_sel0                (* out_data[18]: OUT_K_SEL0 *)
  and flag2_out = o.sema_set          (* out_data[19]: OUT_FLAG2: the value a latch stores in flag2 *)
  and _ksel1 = o.k_sel1               (* out_data[20]: OUT_K_SEL1 (declared by the Verilog, never driven high: K1 / K0 only) *)
  and tx_low = o.cond_out0            (* cond_out[0]: LIN TX pull-low (1 = drive dominant); 0 = the bus released *)
  and cond1 = o.cond_out1 in          (* cond_out[1]: phase bit F1 when latched *)

  (* ==================================================================================
     Configuration (CFG0 bit numbers, docs/prism_interface.md section 3):
     the Verilog's CFG0 = (32'h1 << 4) | (32'h1 << 5) | ... mapped onto the
     Cfg0 record's fields, one per bit
     ================================================================================== *)
  let ctrl =
    Tinyqv.Cfg0.{ default with
                  count1_comm = true            (* bit 4  count1_comm: OUT_COUNT1_CLEAR_LOAD loads count1 from comm *)
                ; cnt_acc8 = true               (* bit 5  acc8: 8-bit adds, crc_ok = the carry of the last add *)
                ; shift_en = true               (* bit 8  shift_en *)
                ; shift_dir = Lsb_first         (* bit 9  shift_dir: LSB first (the newest bit enters at comm[7], comm[0] leaves) *)
                ; count3_en = true              (* bit 12 count3_en: pin_out[3] is count3's second command bit *)
                ; latch_en = true               (* bit 13 latch_en: OUT_LATCH enabled *)
                ; count_up = true               (* bit 14 count_up: count1 counts up ... *)
                ; wrap_preload = true           (* bit 15 wrap_preload: ... and wraps at PRELOAD: a tick per bit *)
                ; comm_load_one = true          (* bit 17 comm_load_one: a comm load / pop sets its count to 1 (shift_term after 7 shifts) *)
                ; crc_init_ones = true          (* bit 25 crc_init_ones: the preset is all ones (0xFF in acc8) *)
                ; flag_latch = true             (* bit 29 flag_latch: OUT_LATCH stores {cond_out[1:0]} and output 19 (the phase) *)
                ; comm_load_k = true }          (* bit 30 comm_load_k: OUT_COMM_LOAD takes K[{out20, out18}] *)
    (* shift_in_sel = 0 (ui_in[0]), crc_mode = 0 (counter mode), FIFO A in RX mode, 2-flop input sync *)
  in
  { name = "chroma_lin_slave"
  ; states = (module States)
  ; ctrl_reg = Tinyqv.Cfg0.to_int ctrl

  (* ==================================================================================
     uo_out[7:1] sources, 3 bits per pin: pin_out[k], cond_out[k], the
     shifter's output bit, or 7 = this chroma leaves the pin alone (UO2_SRC
     .. UO7_SRC = PIN_OFF)
     ================================================================================== *)
  ; pinmux_reg = Tinyqv.Pinmux.to_int [ 1, Cond_out 0 ]           (* UO1_SRC = PIN_COND0: LIN TX pull-low *)
  ; default_next = Idle                                           (* default: next_state = ST_IDLE *)

  (* ==================================================================================
     the defaults before the case: count1_step = 1 (the receive bit clock
     runs always), every other output 0, cond_out[0] = 0 (the bus released),
     cond_out[1] = 0
     ================================================================================== *)
  ; globals = [ set count1_step ]

  (* Next state and outputs.  The CRC strobe codes {crc_clear, crc_update, load_crc}: 001 - 1, 010 + 1, 011 export to comm, 100 preset (0xFF), 101 -= count1, 110 += count1. *)
  ; body = (function
      (* ==================================================================================
         IDLE: a falling edge: a start bit (count1 already re-centred). The first of
         the receive-a-byte states (IDLE, START, DATA, STOP).
         ================================================================================== *)
      | Idle ->
        if_ pending [ next Start ]
        @@ when_ host1                                                (* the host wants a wake-up pulse *)
             [ set count3_hi                                      (* count3 <= 0 *)
             ; next Wake ]

      (* ==================================================================================
         START: mid start bit
         ================================================================================== *)
      | Start ->
        if_ (tick &: ~:rxd)
          [ set comm_load                                         (* comm <= K0 = 0, its count 1 *)
          ; set shift                                             (* the edge is consumed (the load wins over the shift) *)
          ; set count3_hi                                         (* count3 <= 0: it counts this byte's ticks *)
          ; next Data ]
        @@ when_ (tick &: rxd)                                        (* a glitch *)
             [ set shift; next Idle ]

      (* ==================================================================================
         DATA: mid data bit: take it (LSB first)
         ================================================================================== *)
      | Data ->
        if_ (tick &: ~:shift_term)
          [ set shift; set count3_lo; next Data ]
        @@ when_ (tick &: shift_term)                                 (* the eighth bit *)
             [ set shift; set count3_lo; next Stop ]

      (* ==================================================================================
         STOP: mid stop bit
         ================================================================================== *)
      | Stop ->
        if_ (tick &: rxd) [ next Disp ]
        @@ when_ (tick &: ~:rxd)                                      (* still dominant: a break, if it lasts *)
             [ set count3_lo; next Brk ]

      (* ==================================================================================
         BRK: dominant ticks. The first of the break states (BRK, BRKC, SYNCA,
         SYNC_WAIT).
         ================================================================================== *)
      | Brk ->
        if_ (tick &: rxd)                                             (* recessive before the limit: not a break *)
          [ next Idle ]
        @@ when_ (tick &: ~:rxd)
             [ set count3_lo
             ; set comm_load                                      (* comm <= K1 = 0xAB (for the sync check's preset) *)
             ; set ksel0
             ; next Brkc ]

      (* ==================================================================================
         BRKC: long enough?
         ================================================================================== *)
      | Brkc ->
        [ set cond1 ]                                             (* phase HEADER = {0, 1} *)
        @ if_ c3ge
            [ set count1_load                                     (* count1 <= comm = 0xAB *)
            ; set crc_clear                                       (* sum <= 0xFF *)
            ; set latch                                           (* phase <= HEADER *)
            ; next Synca ]
            [ next Brk ]

      (* ==================================================================================
         SYNCA: the clock after the load, before count1 steps on
         ================================================================================== *)
      | Synca ->
        [ set crc_clear                                           (* sum += count1: 0xFF + 0xAB = 0xAA (the carry is ignored) *)
        ; set crc_update
        ; next Sync_wait ]

      (* ==================================================================================
         SYNC_WAIT: the delimiter, then the sync byte's start edge
         ================================================================================== *)
      | Sync_wait ->
        when_ pending [ next Start ]

      (* ==================================================================================
         WAIT: the next byte, or LIMIT3 ticks of silence. The first of the states
         between the bytes of a frame (WAIT, WAITC, ENDX).
         ================================================================================== *)
      | Wait ->
        if_ pending [ next Start ]
        @@ when_ tick [ set count3_lo; next Waitc ]

      (* ==================================================================================
         WAITC: LIMIT3 ticks of silence?
         ================================================================================== *)
      | Waitc ->
        if_ c3ge [ next Endx ] [ next Wait ]

      (* ==================================================================================
         ENDX: the frame ended (phase <= IGNORE)
         ================================================================================== *)
      | Endx ->
        [ set latch ]
        @ if_ flag2                                                   (* DATA: sum + 1 carries when the checksum was right *)
            [ set crc_update; set host_irq; next Idle ]
            [ next Idle ]                                             (* HEADER: no PID came *)

      (* ==================================================================================
         DISP: a byte arrived; by phase: DATA -> push and sum, HEADER -> sum, IGNORE
         -> drop (a state has two jump targets: the third leg is the INC to ACC1)
         ================================================================================== *)
      | Disp ->
        if_ (flag2 &: f1)                                             (* DATA *)
          [ set fifo_op                                           (* push comm into FIFO A *)
          ; next Acc1 ]
        @@ elif ~:f1 [ next Idle ]                                    (* IGNORE: not in a frame *)
        @@ [ inc ]                                                    (* HEADER: next_state = ST_ACC1, INC *)

      (* ==================================================================================
         ACC1: count1 <= comm: the first step of the ones' complement sum of comm
         (ACC1 to ACC4)
         ================================================================================== *)
      | Acc1 ->
        [ set count1_load                                         (* count1 <= comm *)
        ; next Acc2 ]

      (* ==================================================================================
         ACC2: sum += count1, except a header byte with comm[5:3] = 111 (a
         classic-checksum PID): sum <= 0xFF, which is 0
         ================================================================================== *)
      | Acc2 ->
        if_ (flag2 |: ~:c5 |: ~:c4)
          [ set crc_clear; set crc_update; next Acc3 ]
        @@ elif c3
             [ set crc_clear                                      (* preset: 0xFF, the carry cleared *)
             ; next Acc3 ]
        @@ [ set crc_clear; set crc_update; inc ]                     (* the bare else to ACC3: INC *)

      (* ==================================================================================
         ACC3: the end-around carry
         ================================================================================== *)
      | Acc3 ->
        if_ carry
          [ set crc_update                                        (* sum += 1 *)
          ; next Acc4 ]
          [ inc ]                                                     (* the bare else to ACC4: INC *)

      (* ==================================================================================
         ACC4: TX: a data byte is summed, send it; the PID pass (count3 still 8)
         waits for the response space first
         ================================================================================== *)
      | Acc4 ->
        if_ (flag2 &: ~:f1 &: c3ge) [ next Txs ]
        @@ elif (flag2 &: ~:f1) [ next Txwait ]
        @@ [ inc ]                                                    (* next_state = ST_DISP2, INC *)

      (* ==================================================================================
         DISP2: DATA -> WAIT; HEADER: + 1 tests for the sync byte
         ================================================================================== *)
      | Disp2 ->
        if_ flag2
          [ set count3_hi                                         (* count3 <= 0: the silence counter *)
          ; next Wait ]
          [ set crc_update                                        (* sum + 1: carries from 0xFF only *)
          ; inc ]                                                     (* next_state = ST_SYNCV, INC *)

      (* ==================================================================================
         SYNCV: the sync byte (sum was 0xFF, now 0x00) or the PID (carry and not
         a classic PID, as two three-input trees)
         ================================================================================== *)
      | Syncv ->
        if_ (carry &: ~:(c5 &: c4))
          [ set count3_hi                                         (* the sync: wait for the PID *)
          ; next Wait ]
        @@ elif (carry &: ~:c3)
             [ set count3_hi; next Wait ]
        @@ [ set load_crc                                             (* the PID (or a classic PID: sum 0xFF -> 0x00 by the test, - 1 -> 0xFF) *)
           ; inc ]                                                    (* sum - 1: the PID's sum restored; next_state = ST_PIDM, INC *)

      (* ==================================================================================
         PIDM: the protected identifier: subscribe / publish / foreign
         ================================================================================== *)
      | Pidm ->
        [ cond1 <-- sub_match ]                                   (* phase DATA = {1, 1}, or TX = {1, 0}, when latched *)
        @ if_ sub_match                                               (* subscribe: the PID into FIFO A, the data follows *)
            [ set fifo_op; set latch; set flag2_out; set count3_hi; next Wait ]
        @@ elif pub_match                                             (* publish: comm <= K0 = 0, so that ACC1 restarts the bit *)
             [ set latch                                          (* clock from 0 (the PID's sum had loaded it): the 10.5-bit *)
             ; set flag2_out                                      (* tick is then exactly one bit after this; += 0 is harmless *)
             ; set comm_load
             ; next Acc1 ]
        @@ [ inc ]                                                    (* foreign: next_state = ST_IGNS, INC *)

      (* ==================================================================================
         IGNS: phase <= IGNORE (cond_out[1] = 0, output 19 = 0)
         ================================================================================== *)
      | Igns ->
        [ set latch; next Idle ]

      (* ==================================================================================
         TXWAIT: the tick one bit after the PID's sum: 10.5 bits. The first of the
         publish states (TXWAIT to TXCEXP2).
         ================================================================================== *)
      | Txwait ->
        when_ tick
          [ set count3_lo                                         (* count3 9, TXPOP makes it 10: ACC4 sends from now on *)
          ; next Txpop ]

      (* ==================================================================================
         TXS: start bit: timer 2 restarts on entry, one period
         ================================================================================== *)
      | Txs ->
        [ set tx_low ]                                            (* dominant *)
        @ when_ tick2 [ next Txd ]

      (* ==================================================================================
         TXD: data bits: the pin is the complement of comm[0]
         ================================================================================== *)
      | Txd ->
        [ tx_low <-- ~:shift_data ]                                   (* cond_out[0] = 1, then 0 if shift_data *)
        @ if_ (tick2 &: ~:shift_term) [ set shift; next Txd ]
        @@ when_ (tick2 &: shift_term)                                (* the eighth bit has been on the pin for a period *)
             [ next Txstop ]

      (* ==================================================================================
         TXSTOP: stop bit (released)
         ================================================================================== *)
      | Txstop ->
        when_ tick2 [ next Txnext ]

      (* ==================================================================================
         TXNEXT: after a byte
         ================================================================================== *)
      | Txnext ->
        if_ ~:flag2                                                   (* IGNORE already: that was the checksum *)
          [ set shift                                             (* consume our own last falling edge *)
          ; set host_irq
          ; next Idle ]
        @@ elif fifob_empty [ next Txcexp ]                           (* no more data: the checksum *)
        @@ [ inc ]                                                    (* next_state = ST_TXPOP, INC *)

      (* ==================================================================================
         TXPOP: the next data byte
         ================================================================================== *)
      | Txpop ->
        [ set fifo_op                                             (* pop FIFO B into comm *)
        ; set push_pop
        ; set count3_lo
        ; next Acc1 ]

      (* ==================================================================================
         TXCEXP: comm <= sum (byte 0)
         ================================================================================== *)
      | Txcexp ->
        [ set load_crc; set crc_update; next Txcld ]

      (* ==================================================================================
         TXCLD: count1 <= sum; sum <= 0xFF
         ================================================================================== *)
      | Txcld ->
        [ set count1_load; set crc_clear; next Txcsub ]

      (* ==================================================================================
         TXCSUB: sum <= 0xFF - sum: the checksum
         ================================================================================== *)
      | Txcsub ->
        [ set crc_clear; set load_crc; next Txcexp2 ]

      (* ==================================================================================
         TXCEXP2: comm <= checksum, phase <= IGNORE
         ================================================================================== *)
      | Txcexp2 ->
        [ set load_crc; set crc_update; set latch; next Txs ]

      (* ==================================================================================
         WAKE: the wake-up pulse: dominant for LIMIT3 ticks
         ================================================================================== *)
      | Wake ->
        [ set tx_low ]
        @ if_ (tick &: ~:c3ge) [ set count3_lo; next Wake ]
        @@ when_ (tick &: c3ge)
             [ set host_irq
             ; set shift                                          (* consume our own falling edge *)
             ; next Idle ])
  }

let () =
  let argv = Sys.argv in
  let cfg = if Array.length argv > 1 then argv.(1) else "tinyqv32.cfg" in
  let dir = if Array.length argv > 2 then argv.(2) else "." in
  Prism_chroma.run ~cfg ~dir ~source:"lin_slave.ml" chroma
