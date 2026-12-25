(* ==================================================================================
   PRISM SpaceWire transmitter Chroma (2026-09-29: 15 states)

   The transmit half of a SpaceWire link (ECSS-E-ST-50-12C) on one shard:
   Data-Strobe encoding, the characters with their parity, NULLs while
   there is nothing to send, FCTs on request, data characters from the
   FIFO under flow-control credit, EOP / EEP on request.

     PRISM_SIGNAL    TT Pin        Function
     ============    ===========   ======================
     cond_out0       uo_out[1]     D
     cond_out1       uo_out[2]     S

   Bit clock: count1 counts up and wraps at PRELOAD (= bit period - 1), a
   periodic tick the FSM never touches; every bit lasts exactly one period
   (PRELOAD = 5: 10 Mb/s at 60 MHz, the rate a link starts at).  The
   period cannot be shorter than 6 clocks: the next character is chosen
   inside the last bit of the current one (Do, S1 .. S4, then the wait).

   Data-Strobe: S = D xor C with C toggling every bit, so exactly one of
   the two lines changes per bit.  Every character has an even number of
   bits, so C is a property of the state: S = !D on a character's even
   bits (the parity bit is bit 0), S = D on its odd ones.  D = S = 0 before
   the first bit, whose parity bit 0 moves S.

   Characters, all from the 8-bit shifter (LSB first):
     control  P 1 c0 c1          K3 = 0x03 FCT, K1 = 0x1F ESC, K2 = 0x0B EOP
                                 (0x07 = EEP); NULL = ESC then FCT.  Bit 4
                                 of K1 is not sent: it is the mark "an FCT
                                 follows" that C2 reads as comm[2]
     data     P 0 d0 .. d7       K0 = 0x00 for P and the flag, then the byte
                                 popped from the FIFO
   Bit 0 of a constant holds a copy of the flag and is sent as the parity
   bit P = crc_ok xor flag: the CRC unit in CRC-8 mode with the polynomial
   0x80 is a parity accumulator (its register is 0x00 or 0x80), cleared
   after the parity bit and fed every bit after the flag, so crc_ok (CRC =
   CRC_EXPECTED = 0) says the bits of the last character were even.

   The link (the passive end of it): fractured, input 26 is the receiving
   shard's pin_out[1], "a link is coming in".  The transmitter is silent
   (D = S = 0) until it is set and then starts, its credit from zero, with
   a NULL and one FCT (flag2, set at the start and cleared with that FCT):
   what the other end waits for after its first NULL, within 12.8 us and
   with nothing for the host to do in time.  When the input drops (the
   receiver found an error, or the line went quiet) the transmitter stops
   after the FCT of a NULL, where both lines are low already, and waits for
   the next link.  The other end sees the silence and restarts too.
   Unfractured input 26 is FIFO B's "empty": set.

   What is sent next, in this order:
     1. after an ESC its FCT: a NULL
     2. the FCT of a link's start, then any the host asks for with a toggle
        of host_in[1] (each is credit for eight characters to come in)
     3. with credit and a byte in the FIFO: that byte
     4. with credit, the FIFO empty and a toggle of host_in[0]: EOP (K2),
        with the host interrupt
     5. a NULL

   Flow control: an FCT received is credit for eight data / EOP / EEP
   characters.  count2 holds the FCTs not used up (credit = count2 >=
   COMPARE = 1), count3 the characters sent on the current one (LIMIT3 = 7:
   the eighth takes the FCT).  Fractured, the receiving shard sets the
   semaphore for every FCT it sees and the sampler adds it to count2 in
   hardware (CFG3: clock input 24 = the semaphore, rising edge, count2 + 1);
   the FSM only clears the semaphore, in every clock, so FCTs two clocks
   apart are all counted and a decrement in the same clock cancels against
   the increment.  Unfractured the host writes COUNT2 while no credit is
   left.  This shard never sets the semaphore the other way.

   Host side: PRELOAD = 5; CONST = 0x030B1F00; CRC_POLY = 0x80, CRC_EXPECTED
   = 0; COMPARE = 1; LIMIT3 = 7; CFG1 in_prev0 / 1 <- host_in[0] / [1] (8, 9);
   CFG2 slots 18 = comm[2] (code 7), 19 = flag2 (code 14); CFG3 = SMP_EN |
   SMP_SRC(24) | SMP_RISE | SMP_CNT2 when fractured; the FIFO in TX mode
   (this chroma's CFG0).  The receiving shard does not read the semaphore
   flag2's output also sets.

   The Hardcaml rendering of chromas/chroma_spw_tx.v.
   ================================================================================== *)
open Hardcaml
open Prism_chroma
open Dsl

(* ==================================================================================
   States (the declaration order is the state numbering)
   ================================================================================== *)
module States = struct
  type t =
    | Start     (* 0: D = S = 0 until a link comes in, then the first ESC *)
    | P         (* 1: bit 0: the parity bit *)
    | F         (* 2: bit 1: the flag *)
    | C2        (* 3: control character, bit 2 *)
    | De        (* 4: data bits 0, 2, 4, 6 *)
    | Do        (* 5: data bits 1, 3, 5 (and the way out at 7) *)
    | S1        (* 6: last bit of a character: what is next? *)
    | S2        (* 7 *)
    | S3        (* 8 *)
    | S4        (* 9 *)
    | Wf        (* 10: last bit, then an FCT *)
    | Wfn       (* 11: last bit of an ESC, then the FCT of the NULL *)
    | Wn        (* 12: last bit, then an ESC (a NULL) *)
    | Wd        (* 13: last bit, then a data character *)
    | We        (* 14: last bit, then an EOP *)
  [@@deriving sexp_of, compare, enumerate]
end

let chroma =
  let open Signal in
  let open States in
  let i = Tinyqv.inputs () and o = Tinyqv.outputs in

  (* ==================================================================================
     Inputs
     ================================================================================== *)
  let shift_data = i.shift_data       (* in_data[7]: the bit to send *)
  and host0 = i.host_in0              (* in_data[8]: toggles: send an EOP *)
  and host1 = i.host_in1              (* in_data[9]: toggles: send an FCT *)
  and tick = i.count1_term            (* in_data[10]: count1_term: the bit clock *)
  and credit = i.count2_cmp           (* in_data[11]: count2 >= COMPARE (1): an FCT's credit is left *)
  and shift_term = i.shift_term       (* in_data[14]: the eighth bit of the byte is out *)
  and in_prev0 = i.slot.(0)           (* in_data[16]: host_in[0] at the last EOP *)
  and in_prev1 = i.slot.(1)           (* in_data[17]: host_in[1] at the last FCT *)
  and esc_mark = i.slot.(2)           (* in_data[18]: slot comm[2]: at bit 2, bit 4 of the constant (K1's mark) *)
  and first_fct = i.slot.(3)          (* in_data[19]: slot flag2: the FCT of the link's start is still to go *)
  and fifo_empty = i.fifo_e           (* in_data[20] *)
  and parity_even = i.crc_ok          (* in_data[22]: crc_ok: the last character's bits were even *)
  and link_in = i.fifo_b_e            (* in_data[26]: fractured: the receiving shard's pin_out[1]
                                         (unfractured: FIFO B's "empty", set) *)
  and fct_used = i.slot_hi.(1) in     (* in_data[29]: count3 >= LIMIT3 (7): the eighth character on this FCT *)

  (* ==================================================================================
     Outputs
     (two are aliased below; the others are used under their Tinyqv names:
       o.latch        out_data[4]  OUT_LATCH: store flag2
       o.fifo_op      out_data[5]  OUT_FIFO_WR_RD: the pop
       o.count1_step  out_data[6]  OUT_COUNT1_INC_DEC: the bit clock runs in every state
       o.shift        out_data[8]  OUT_SHIFT
       o.count2_inc   out_data[9]  with the decrement: clear count2
       o.count2_dec   out_data[10] an FCT used up
       o.count3       out_data[11] OUT_COUNT3 (alone: + 1)
       o.crc_clear    out_data[12] OUT_CRC_CLEAR: parity from zero
       o.crc_update   out_data[13] OUT_CRC_UPDATE: the bit on the wire into the parity
       o.host_irq     out_data[14] OUT_HOST_INTERRUPT
       o.sema_clear   out_data[15] OUT_SEMA_CLEAR in every clock (unfractured: the FIFO select, 0 at the pop)
       o.comm_load    out_data[16] OUT_COMM_LOAD: comm <= K
       o.k_sel0       out_data[18] OUT_K_SEL0
       o.k_sel1       out_data[20] OUT_K_SEL1
       o.cond_out0    cond_out[0]  D
       o.cond_out1    cond_out[1]  S
     the other out_data bits are unused by this chroma)
     ================================================================================== *)
  let count3_clr = o.pin_out.(3)      (* out_data[3], pin_out[3]: count3 command bit 1 (alone: clear) *)
  and flag2_val = o.sema_set in       (* out_data[19], OUT_FLAG2: the value OUT_LATCH stores *)

  (* ==================================================================================
     Configuration (CFG0)
     ================================================================================== *)
  let ctrl =
    Tinyqv.Cfg0.{ default with
                  shift_en = true;                 (* SHIFT_EN *)
                  shift_dir = Lsb_first;           (* SHIFT_DIR = 1: LSB first *)
                  count3_en = true;                (* COUNT3_EN: pin_out[3] is count3's second command bit *)
                  latch_en = true;                 (* LATCH2: OUT_LATCH enabled: it stores flag2 *)
                  count_up = true;                 (* COUNT_UP: count1 counts up ... *)
                  wrap_preload = true;             (* WRAP_PRELOAD: ... and wraps at PRELOAD: the bit clock *)
                  comm_load_one = true;            (* COMM_LOAD_ONE: a pop counts the first bit: shift_term on the eighth *)
                  crc_mode = Crc8;                 (* CRC_MODE = 1: CRC8: with the polynomial 0x80, the parity *)
                  fifo_dir = Tx;                   (* FIFO_DIR_TX: the FSM pops *)
                  sema_set_wins = true;            (* SEMA_SET_WINS: a set in the clock of a clear shows for one clock: an edge *)
                  crc_src = Shifter_output;        (* CRC_SRC_OUT: the parity is over the bits sent *)
                  flag_latch = true;               (* FLAG_LATCH: OUT_LATCH stores output 19 in flag2 *)
                  comm_load_k = true }             (* COMM_LOAD_K: OUT_COMM_LOAD takes K[{out20, out18}] *)

    (* left at their defaults, as the Verilog's 0 localparams: SHIFT_IN_SEL = 0,
       MSHIFT_EN, CLR_NOT_LOAD, LATCH_IN_OUT, SHIFT_24_EN (shift_wide), COUNT32,
       SHIFT_LOAD_ONE, IN_SYNC_SEL = 0 (two flops), CRC_REFLECT, CRC_INIT_ONES,
       CRC_XOR_OUT, SHIFT_IN_COND, FIFO_SRAM *)
  in

  (* The two lines for a bit whose value is shift_data.  Every state that
     has a bit on the wire writes "cond_out = 0 / x; if (shift_data) both
     flip" in the Verilog; here it is one of these two lists, prepended to
     the state's legs.  D = shift_data on both; S = !D on a character's
     even bits (P, C2, De: C has toggled an odd number of times since the
     character began), S = D on its odd ones (F, Do, S1..S4 and the W*
     states, which all sit on the last bit of a character). *)
  let even_bit = [ o.cond_out0 <-- shift_data; o.cond_out1 <-- ~:shift_data ]    (* S = !D *)
  and odd_bit = [ o.cond_out0 <-- shift_data; o.cond_out1 <-- shift_data ] in     (* S = D *)
  { name = "chroma_spw_tx"
  ; states = (module States)
  ; ctrl_reg = Tinyqv.Cfg0.to_int ctrl

  (* ==================================================================================
     PINMUX: UO1_SRC = PIN_COND0 (D), UO2_SRC = PIN_COND1 (S), the rest PIN_OFF
     ================================================================================== *)
  ; pinmux_reg = Tinyqv.Pinmux.to_int [ 1, Cond_out 0; 2, Cond_out 1 ]
  ; default_next = Start                                           (* the default: arm *)

  (* ==================================================================================
     the defaults before the case: every output 0 except count1_step = 1 and
     sema_clear = 1; cond_out[0] (D) = cond_out[1] (S) = 0
     ================================================================================== *)
  ; globals = [ set o.count1_step;                             (* the bit clock runs in every state *)
                set o.sema_clear ]                             (* OUT_SEMA_CLEAR in every clock (unfractured: the FIFO select) *)
  ; body = (function
      (* ==================================================================================
         START: both lines low until a link comes in; then a NULL.
         ================================================================================== *)
      | Start ->
        when_ (tick &: link_in)
          [ set o.comm_load; set o.k_sel0;                 (* K1: ESC *)
            set o.crc_clear;                                   (* nothing before it: even *)
            set o.count2_inc; set o.count2_dec;            (* no credit from the link before *)
            set count3_clr;
            set o.latch; set flag2_val;                    (* one FCT after this NULL *)
            next P ]

      (* ==================================================================================
         P: bit 0, the first of the two bits every character starts with:
         P = even xor flag (the flag's copy is in comm).
         ================================================================================== *)
      | P ->
        let p = parity_even ^: shift_data in                       (* D = 0, S = 1 (S = !D); both flip if parity_even != shift_data *)
        [ o.cond_out0 <-- p; o.cond_out1 <-- ~:p ]                 (* S = !D *)
        @ when_ tick [ set o.shift;
                       set o.crc_clear;                        (* the parity of this character starts here *)
                       next F ]

      (* ==================================================================================
         F: bit 1: the flag.
         ================================================================================== *)
      | F ->
        odd_bit                                                    (* S = D *)
        @ if_ (tick &: shift_data)                                 (* control: two more bits *)
             [ set o.shift; next C2 ]
        @@ when_ (tick &: ~:shift_data)                            (* data: the byte *)
             [ set o.fifo_op;
               clear o.sema_clear;                               (* unfractured this output picks the FIFO: its own *)
               next De ]

      (* ==================================================================================
         C2: control character, bit 2; bit 3 is its last.
         ================================================================================== *)
      | C2 ->
        even_bit                                                   (* S = !D *)
        @ if_ (tick &: esc_mark)                                   (* an ESC: its FCT is next, whatever else waits *)
             [ set o.shift; set o.crc_update; next Wfn ]
        @@ when_ (tick &: ~:esc_mark)
             [ set o.shift; set o.crc_update; next S1 ]

      (* ==================================================================================
         DE: data bits 0, 2, 4, 6.
         ================================================================================== *)
      | De ->
        even_bit                                                   (* S = !D *)
        @ when_ tick [ set o.shift; set o.crc_update; next Do ]

      (* ==================================================================================
         DO: bits 1, 3, 5; bit 7 is the last: straight on.
         ================================================================================== *)
      | Do ->
        odd_bit                                                    (* S = D *)
        @ if_ shift_term [ next S1 ]
        @@ when_ tick [ set o.shift; set o.crc_update; next De ]

      (* ==================================================================================
         S1: the last bit of a character is on the lines: choose the next one.
         ================================================================================== *)
      | S1 ->
        odd_bit                                                    (* S = D *)
        @ if_ first_fct [ next Wf ]                                (* the FCT a new link starts with *)
        @@ elif (host1 ^: in_prev1) [ next Wf ]                    (* host1 != in_prev1: an FCT the host asked for *)
        @@ [ next S2 ]

      (* ==================================================================================
         S2: no credit: nothing else may go, a NULL (WN); with credit on to S3.
         ================================================================================== *)
      | S2 ->
        odd_bit                                                    (* S = D *)
        @ if_ ~:credit [ next Wn ]                                 (* nothing else may go *)
            [ next S3 ]                                            (* else (credit) *)

      (* ==================================================================================
         S3: a byte in the FIFO: a data character (WD); the FIFO empty: on to S4.
         ================================================================================== *)
      | S3 ->
        odd_bit                                                    (* S = D *)
        @ if_ ~:fifo_empty [ next Wd ]                             (* a byte to send *)
            [ next S4 ]                                            (* else (fifo_empty) *)

      (* ==================================================================================
         S4: host0 toggled: the end of the packet (WE); otherwise a NULL (WN).
         ================================================================================== *)
      | S4 ->
        odd_bit                                                    (* S = D *)
        @ if_ (host0 ^: in_prev0) [ next We ]                      (* host0 != in_prev0: the end of the packet *)
            [ next Wn ]                                            (* else (host0 == in_prev0) *)

      (* ==================================================================================
         WF: last bit, then an FCT.  The first of the W* states, which wait for
         the bit to end; its value goes into the parity.
         ================================================================================== *)
      | Wf ->
        odd_bit                                                    (* S = D *)
        @ when_ tick
            [ set o.crc_update; set o.comm_load;
              set o.k_sel0; set o.k_sel1;                  (* K3: FCT *)
              set o.latch;                                     (* flag2 <= 0: the link's first FCT is on its way *)
              next P ]

      (* ==================================================================================
         WFN: last bit of an ESC, then the FCT: the second half of a NULL.
         ================================================================================== *)
      | Wfn ->
        odd_bit                                                    (* S = D *)
        @ when_ tick
            [ set o.crc_update; set o.comm_load;
              set o.k_sel0; set o.k_sel1;                  (* K3: FCT *)
              next P ]

      (* ==================================================================================
         WN: last bit, then an ESC (a NULL).
         ================================================================================== *)
      | Wn ->
        odd_bit                                                    (* S = D *)
        @ if_ tick
            [ set o.crc_update; set o.comm_load;
              set o.k_sel0;                                    (* K1: ESC *)
              next P ]
        @@ when_ (~:link_in &: ~:shift_data)                       (* the link is gone, and both lines are low: stop here *)
             [ next Start ]

      (* ==================================================================================
         WD: last bit, then a data character.
         ================================================================================== *)
      | Wd ->
        odd_bit                                                    (* S = D *)
        @ if_ (tick &: fct_used)                                   (* the eighth character on this FCT *)
            [ set o.crc_update;
              set o.comm_load;                                 (* K0: P and the flag of a data character *)
              set o.count2_dec; set count3_clr;            (* the FCT is used up: count2 - 1, count3 from zero *)
              next P ]
        @@ when_ (tick &: ~:fct_used)
             [ set o.crc_update; set o.comm_load;
               set o.count3;                                   (* one more character on this FCT *)
               next P ]

      (* ==================================================================================
         WE: last bit, then an EOP.
         ================================================================================== *)
      | We ->
        odd_bit                                                    (* S = D *)
        @ if_ (tick &: fct_used)                                   (* the eighth character on this FCT *)
            [ set o.crc_update; set o.comm_load;
              set o.k_sel1;                                    (* K2: EOP (or EEP) *)
              set o.count2_dec; set count3_clr;            (* the FCT is used up *)
              set o.host_irq;                                  (* the end of the packet: the host interrupt *)
              next P ]
        @@ when_ (tick &: ~:fct_used)
             [ set o.crc_update; set o.comm_load;
               set o.k_sel1;                                   (* K2: EOP (or EEP) *)
               set o.count3; set o.host_irq;
               next P ])
  }

let () =
  let argv = Sys.argv in
  let cfg = if Array.length argv > 1 then argv.(1) else "tinyqv32.cfg" in
  let dir = if Array.length argv > 2 then argv.(2) else "." in
  Prism_chroma.run ~cfg ~dir ~source:"spw_tx.ml" chroma
