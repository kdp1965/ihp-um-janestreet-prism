(* ==================================================================================
   PRISM MFM decoder Chroma (2026-12-23: 16 states, one shard; 500 kb/s
   HD disks with the hardware CRC, see "Intervals" for the DD limit)

   Turns a floppy drive's READ DATA pulses into the bytes of an IBM MFM
   track, in hardware: the A1 sync marks are found from the flux intervals,
   the data bits are separated from the clock bits by a phase the FSM
   carries in its state, every byte is pushed into the RX FIFO, and the
   CRC-16 (CCITT 0x1021, preset 0xFFFF at the first A1) runs in the CRC
   unit so crc_ok is 1 right after the two CRC bytes of a good ID or data
   field.  The host (or the RX DMA) reads A1 A1 A1 FE C H R N CRC CRC, the
   gap, 00s, A1 A1 A1 FB, 512 data bytes, CRC CRC, ... as a byte stream.

     PRISM_SIGNAL    TT Pin        Function
     ============    ===========   ======================
     prism_in[2]     ui_in[2]      READ DATA (open collector, a low pulse per flux transition)

   Intervals.  In MFM a flux transition sits 2, 3 or 4 half cells after
   the previous one (S / M / L: a data cell is 2 us at 500 kb/s, so the
   intervals are 2 / 3 / 4 us = 120 / 180 / 240 clocks; 4 us cells at
   250 kb/s).  Two timers measure each interval in clocks and are reset
   at every flux: count2 counts up (count2 >= COMPARE: at least T1
   clocks, the S / M boundary, 150 for HD), count1 counts down from
   PRELOAD and sticks at 0 (count1_term: at least T2 clocks, the M / L
   boundary, 210).  The thresholds are host registers, but count2 and
   COMPARE are 8 bits wide, so a DD disk's S / M boundary (300 clocks)
   does not fit: this decoder is HD only (a DD disk goes through
   chroma_mfm_flux and a software decode; a wider count2 or a 2-clock
   prescale on it is the RTL wish).  The sampler (input 2, falling edge)
   sets "edge pending" on every pulse; the FSM reads the two flags in the
   clock after it sees the flag and resets the timers then.

   Raw bits.  A flux is a raw 1 followed by 1 / 2 / 3 raw 0s.  Raw bits
   alternate clock / data; the FSM knows the phase of the next raw 1 (D
   states: a data bit, C states: a clock bit) and emits only the data bits
   into the shifter (cond_out[0] through shift_in_cond, MSB first) with a
   CRC update each:  D,S: 1          D,M: 1 0 (then C)     D,L: 1 0
                     C,S: 0          C,M: 0   (then D)     C,L: 0 0
   An M interval flips the phase, S and L keep it.  count3 counts the bits
   (limit 8): at the limit the W state pushes comm and reloads the limit,
   which clears the count; when the byte ends with the first bit of a
   two-bit interval, ED0 / EC0 push first and ED0P / EC0P emit the second
   bit a clock later (a third jump target costs a state: 16 in all).

   Sync.  The A1 mark with its missing clock (raw 0100 0100 1000 1001) is
   the only place in legal MFM where the sequence L M L occurs (a C2 index
   mark run gives it too): the hunter H0 / H1 / H2 looks for it; at the
   second L (raw bit 12 of the A1, a clock position) it presets the CRC,
   loads comm with the six data bits already passed (1 0 1 0 0 0 = K0 =
   0x28) and feeds them to the CRC in P1 .. P4 (P4 loops on count3 to the
   limit K2 = 2 for the three zeros, then reloads the limit to 2 so the
   two remaining bits of the A1 complete the first byte); H3 then wants
   the fourth interval to be an M (an A1: raw 15 = 1; C2 C2 and C2 FC
   read L M L S and send the hunter back), emits bit 13 = 0 and hands over
   to the engine at phase D.  The hunt starts at enable (state 0).  The engine
   decodes the following A1 marks as plain 0xA1 bytes (their missing
   clocks are L intervals at phase C, "0 0", exactly the bits 9 and 11),
   so one hunt serves ID and data fields written in one pass; a write
   splice between them can invert the phase, and the CRC is preset once
   per hunt, so the host re-arms the hunter per field (debugger new_si =
   0, or disable / enable), as an FDC's READ ID / READ DATA commands do.

   Host set-up (test: MfmDecTest): CFG2 slot 17 = code 15 (edge pending);
   CFG3 = SMP_EN | SMP_SRC(2) | SMP_FALL; COMPARE = 150; PRELOAD = 210;
   CONST K0 = 0x28, K2 = 2, K3 = 8; CRC_POLY = 0x1021, CRC_EXPECTED = 0;
   FIFO in RX mode (the chroma's CFG0); enable starts the hunt.

   The Hardcaml rendering of chromas/chroma_mfm_dec.v (16 states).  The
   bare "else next_state = <the next state>" legs of ED, ED0, EC and EC0
   are the hardware's inc (`inc` below), as yosys-prism lays them out:
   the state's default outputs, and the successor returns here when it
   matches nothing (ED0P / EC0P always move, so it never does).
   ================================================================================== *)
open Hardcaml
open Prism_chroma
open Dsl

(* ==================================================================================
   States (the engine's W / E states come in a D and a C flavour; the
   order is the state numbering = the Verilog case order = the localparam
   values ST_H0 = 0 ... ST_EC0P = 15)
   ================================================================================== *)
module States = struct
  type t =
    | H0          (* ST_H0   = 0:  hunt (from enable): an L *)
    | H1          (* ST_H1   = 1:  then an M *)
    | H2          (* ST_H2   = 2:  then an L: a mark's missing clock *)
    | P1          (* ST_P1   = 3:  CRC <- 1   (the A1's data bits already passed) *)
    | P2          (* ST_P2   = 4:  CRC <- 0 *)
    | P3          (* ST_P3   = 5:  CRC <- 1 *)
    | P4          (* ST_P4   = 6:  CRC <- 0 0 0 (count3 to the limit 2, then limit 2 again) *)
    | H3          (* ST_H3   = 7:  then an M: it is an A1 (a C2 index mark gives an S: hunt on) *)
    | Wd          (* ST_WD   = 8:  wait for a flux; the next raw 1 is a data bit *)
    | Wc          (* ST_WC   = 9:  ... a clock bit *)
    | Ed          (* ST_ED   = 10: D: emit 1; S -> WD, else -> ED0 *)
    | Ed0         (* ST_ED0  = 11: D: emit 0; M -> WC, L -> WD (byte done: push, then ED0P) *)
    | Ed0p        (* ST_ED0P = 12: D: the 0 after the push *)
    | Ec          (* ST_EC   = 13: C: emit 0; S -> WC, M -> WD, L -> EC0 *)
    | Ec0         (* ST_EC0  = 14: C: emit 0 -> WC (byte done: push, then EC0P) *)
    | Ec0p        (* ST_EC0P = 15: C: the 0 after the push *)
  [@@deriving sexp_of, compare, enumerate]
end

let chroma =
  let open Signal in
  let open States in
  let i = Tinyqv.inputs () and o = Tinyqv.outputs in

  (* ==================================================================================
     Inputs
     ================================================================================== *)
  let at_t2 = i.count1_term           (* in_data[10]: count1_term: the interval is at least T2 clocks (L) *)
  and at_t1 = i.count2_cmp            (* in_data[11]: count2_cmp: at least T1 clocks (M or L) *)
  and pending = i.slot.(1)            (* in_data[17]: slot: READ DATA fell *)
  and byte_done = i.slot_hi.(1) in    (* in_data[29]: count3 >= limit: 8 data bits (2 for the first A1) *)

  (* ==================================================================================
     Outputs
     (cond_out[1] = 0)
     ================================================================================== *)
  let limit_hi = o.pin_out.(3)        (* out_data[3]:  pin_out[3]: count3 command bit 1 (with bit 0: limit load, clears count3) *)
  and latch = o.latch                 (* out_data[4]:  OUT_LATCH: consume the pending flag *)
  and fifo_push = o.fifo_op           (* out_data[5]:  OUT_FIFO_WR_RD *)
  and count1_dec = o.count1_step      (* out_data[6]:  OUT_COUNT1_INC_DEC: the T2 timer runs in every state *)
  and count1_load = o.count1_load     (* out_data[7]:  OUT_COUNT1_CLEAR_LOAD: count1 <= PRELOAD at a flux *)
  and shift = o.shift                 (* out_data[8]:  OUT_SHIFT: comm <= {comm, cond_out[0]} *)
  and count2_inc = o.count2_inc       (* out_data[9]:  OUT_COUNT2_INC: the T1 timer runs in every state *)
  and count2_dec = o.count2_dec       (* out_data[10]: OUT_COUNT2_DEC: with inc, clear at a flux *)
  and count3_cmd = o.count3           (* out_data[11]: OUT_COUNT3: alone + 1 (a bit), with pin_out[3] the limit load *)
  and crc_clear = o.crc_clear         (* out_data[12]: OUT_CRC_CLEAR: preset 0xFFFF *)
  and crc_update = o.crc_update       (* out_data[13]: OUT_CRC_UPDATE: the bit on cond_out[0] *)
  and comm_load = o.comm_load         (* out_data[16]: OUT_COMM_LOAD: comm <= K[{k_sel1, k_sel0}] *)
  and k_sel0 = o.k_sel0               (* out_data[18]: OUT_K_SEL0 *)
  and k_sel1 = o.k_sel1               (* out_data[20]: OUT_K_SEL1 *)
  and bit = o.cond_out0 in            (* cond_out[0]: the bit emitted (shift_in_cond); 1 only in ED, P1, P3 *)

  (* ==================================================================================
     CFG0 (ctrl_reg), one named field per bit group
       FIFO_SRAM      0   0 = the flop FIFO; the host may OR CFG_FIFO_SRAM in
       COMM_LOAD_K    1   OUT_COMM_LOAD loads constant K[{out20, out18}]
       FLAG_LATCH     0   OUT_LATCH only consumes the sampler's pending flag
       SHIFT_IN_COND  1   the shifter (and the CRC) take cond_out[0]: the decoded bit
       CRC_SRC_OUT    0   CRC over the shifter input bit
       CRC_XOR_OUT    0
       CRC_INIT_ONES  1   CRC-CCITT preset 0xFFFF
       SEMA_SET_WINS  0
       FIFO_DIR_TX    0   RX: the FSM pushes, the host reads
       CRC_REFLECT    0   MSB first
       CRC_MODE       2   CRC-16
       IN_SYNC_SEL    0   2-flop sync
       COMM_LOAD_ONE  0
       SHIFT_LOAD_ONE 0
       WRAP_PRELOAD   0
       COUNT_UP       0   count1 counts down to 0 and stays: "at least T2 clocks"
       LATCH2         1   OUT_LATCH enabled
       COUNT3_EN      1   pin_out[3] is count3's second command bit (the limit load)
       COUNT32        0
       SHIFT_24_EN    0   comm shifts
       SHIFT_DIR      0   MSB first
       SHIFT_EN       1
       LATCH_IN_OUT   0
       CLR_NOT_LOAD   0   OUT_COUNT1_CLEAR_LOAD loads PRELOAD (T2)
       SHIFT_IN_SEL   0
     ================================================================================== *)
  let ctrl =
    Tinyqv.Cfg0.{ default with
                  shift_en = true                 (* SHIFT_EN *)
                ; shift_dir = Msb_first           (* SHIFT_DIR = 0: MSB first *)
                ; count3_en = true                (* COUNT3_EN: pin_out[3] is count3's second command bit (the limit load) *)
                ; latch_en = true                 (* LATCH2: OUT_LATCH enabled *)
                ; count_up = false                (* COUNT_UP = 0: count1 counts down to 0 and stays: "at least T2 clocks" *)
                ; in_sync = Two_flops             (* IN_SYNC_SEL = 0: 2-flop sync *)
                ; crc_mode = Crc16                (* CRC_MODE = 2: CRC-16 *)
                ; crc_reflect = false             (* CRC_REFLECT = 0: MSB first *)
                ; fifo_dir = Rx                   (* FIFO_DIR_TX = 0: RX: the FSM pushes, the host reads *)
                ; crc_init_ones = true            (* CRC_INIT_ONES: CRC-CCITT preset 0xFFFF *)
                ; crc_src = Shifter_input         (* CRC_SRC_OUT = 0: CRC over the shifter input bit *)
                ; shift_in_cond = true            (* SHIFT_IN_COND: the shifter (and the CRC) take cond_out[0]: the decoded bit *)
                ; comm_load_k = true }            (* COMM_LOAD_K: OUT_COMM_LOAD loads constant K[{out20, out18}] *)
  in
  { name = "chroma_mfm_dec"
  ; states = (module States)
  ; ctrl_reg = Tinyqv.Cfg0.to_int ctrl
  ; pinmux_reg = Tinyqv.Pinmux.to_int []                              (* PINMUX = {7{PIN_OFF}}: no pin driven *)
  ; default_next = H0                                                 (* default: next_state = ST_H0 *)
  ; globals = [ set count1_dec                                        (* both interval timers run in every state ... *)
              ; set count2_inc ]                                      (* ... and are reset in the clock after a flux (inc + dec = clear) *)

  (* ==================================================================================
     the other defaults: every output 0, cond_out[0] = 0 (the bit emitted
     (shift_in_cond); 1 only in ED, P1, P3), cond_out[1] = 0
     ================================================================================== *)
  (* Next state and outputs *)
  ; body = (function
      (* ==================================================================================
         H0: hunt (from enable): an L; the first of the hunter's states (L, M, L)
         ================================================================================== *)
      | H0 ->
        if_ (pending &: at_t2)                                        (* L *)
          [ set latch; set count1_load; set count2_dec; next H1 ]
        @@ when_ pending                                              (* S or M *)
             [ set latch; set count1_load; set count2_dec ]

      (* ==================================================================================
         H1: then an M
         ================================================================================== *)
      | H1 ->
        if_ (pending &: at_t1 &: ~:at_t2)                             (* M *)
          [ set latch; set count1_load; set count2_dec; next H2 ]
        @@ when_ pending
             [ set latch; set count1_load; set count2_dec; next H0 ]

      (* ==================================================================================
         H2: then an L: a mark's missing clock
         ================================================================================== *)
      | H2 ->
        if_ (pending &: at_t2)                                        (* L: an A1 mark, its raw bit 12 (a clock bit) *)
          [ set latch
          ; set count1_load
          ; set count2_dec
          ; set crc_clear                                         (* CRC <= 0xFFFF *)
          ; set comm_load                                         (* comm <= K0 = 0x28: the six data bits so far *)
          ; next P1 ]
        @@ when_ pending
             [ set latch; set count1_load; set count2_dec; next H0 ]

      (* ==================================================================================
         P1: CRC <- 1   (the A1's data bits already passed); the first of the
         states that feed the first A1's data bits 1 0 1 0 0 0 into the CRC
         ================================================================================== *)
      | P1 ->
        [ set bit
        ; set crc_update                                          (* 1 *)
        ; set count3_cmd                                          (* limit <= K2 = 2, count3 <= 0 (the P4 loop) *)
        ; set limit_hi
        ; set k_sel1
        ; next P2 ]

      (* ==================================================================================
         P2: CRC <- 0
         ================================================================================== *)
      | P2 ->
        [ set crc_update                                          (* 0 *)
        ; next P3 ]

      (* ==================================================================================
         P3: CRC <- 1
         ================================================================================== *)
      | P3 ->
        [ set bit
        ; set crc_update                                          (* 1 *)
        ; next P4 ]

      (* ==================================================================================
         P4: CRC <- 0 0 0 (count3 to the limit 2, then limit 2 again)
         ================================================================================== *)
      | P4 ->
        if_ byte_done                                                 (* the third 0: limit 2 again for bits 13 and 15 *)
          [ set crc_update; set count3_cmd; set limit_hi; set k_sel1; next H3 ]
          [ set crc_update                                        (* 0, counted *)
          ; set count3_cmd ]

      (* ==================================================================================
         H3: the raw 1 after the missing clock: bit 12 was a clock slot, so this
         is C,M for an A1 (raw 15 = 1)
         ================================================================================== *)
      | H3 ->
        if_ (pending &: at_t1 &: ~:at_t2)                             (* M: an A1.  Emit bit 13 = 0, the phase flips to D *)
          [ set shift
          ; set crc_update
          ; set count3_cmd
          ; set latch
          ; set count1_load
          ; set count2_dec
          ; next Wd ]
        @@ when_ pending                                              (* S: C2 C2 / C2 FC (the index mark) reads L M L S *)
             [ set latch; set count1_load; set count2_dec; next H0 ]

      (* ==================================================================================
         WD (the first state of the engine): wait for a flux; the next raw 1 is a
         data bit
         ================================================================================== *)
      | Wd ->
        if_ byte_done
          [ set fifo_push                                         (* the byte *)
          ; set count3_cmd                                        (* limit <= K3 = 8, count3 <= 0 *)
          ; set limit_hi
          ; set k_sel1
          ; set k_sel0 ]
        @@ when_ pending [ next Ed ]

      (* ==================================================================================
         WC: ... a clock bit
         ================================================================================== *)
      | Wc ->
        if_ byte_done
          [ set fifo_push; set count3_cmd; set limit_hi; set k_sel1; set k_sel0 ]
        @@ when_ pending [ next Ec ]

      (* ==================================================================================
         ED: the raw 1 is a data bit: emit 1
         ================================================================================== *)
      | Ed ->
        [ set bit ]
        @ if_ ~:at_t1                                                 (* S: the next raw 1 is a data bit again *)
            [ set shift
            ; set crc_update
            ; set count3_cmd
            ; set latch
            ; set count1_load
            ; set count2_dec
            ; next Wd ]
            [ set shift                                           (* M or L: a data 0 follows *)
            ; set crc_update
            ; set count3_cmd
            ; set latch
            ; inc ]                                                   (* else: next_state = ST_ED0 (the inc) *)

      (* ==================================================================================
         ED0: emit the 0
         ================================================================================== *)
      | Ed0 ->
        if_ (~:byte_done &: at_t2)                                    (* L: the phase stays D *)
          [ set shift
          ; set crc_update
          ; set count3_cmd
          ; set count1_load
          ; set count2_dec
          ; next Wd ]
        @@ elif ~:byte_done                                           (* M: the phase flips to C *)
             [ set shift
             ; set crc_update
             ; set count3_cmd
             ; set count1_load
             ; set count2_dec
             ; next Wc ]
        @@ [ set fifo_push                                            (* the byte ended with the 1: push it before this bit
                                                                         moves the shifter (INC: a third target needs a state) *)
           ; set count3_cmd                                       (* limit <= K3 = 8, count3 <= 0 *)
           ; set limit_hi
           ; set k_sel1
           ; set k_sel0
           ; inc ]                                                    (* else: next_state = ST_ED0P (the inc) *)

      (* ==================================================================================
         ED0P: the 0 after the push
         ================================================================================== *)
      | Ed0p ->
        if_ at_t2
          [ set shift
          ; set crc_update
          ; set count3_cmd
          ; set count1_load
          ; set count2_dec
          ; next Wd ]
          [ set shift
          ; set crc_update
          ; set count3_cmd
          ; set count1_load
          ; set count2_dec
          ; next Wc ]

      (* ==================================================================================
         EC: the raw 1 is a clock bit: the data bit after it is 0
         ================================================================================== *)
      | Ec ->
        if_ ~:at_t1                                                   (* S *)
          [ set shift
          ; set crc_update
          ; set count3_cmd
          ; set latch
          ; set count1_load
          ; set count2_dec
          ; next Wc ]
        @@ elif ~:at_t2                                               (* M: the phase flips to D *)
             [ set shift
             ; set crc_update
             ; set count3_cmd
             ; set latch
             ; set count1_load
             ; set count2_dec
             ; next Wd ]
        @@ [ set shift                                                (* L: a second data 0 (an A1's missing clock) *)
           ; set crc_update
           ; set count3_cmd
           ; set latch
           ; inc ]                                                    (* else: next_state = ST_EC0 (the inc) *)

      (* ==================================================================================
         EC0: C: emit 0 -> WC (byte done: push, then EC0P)
         ================================================================================== *)
      | Ec0 ->
        if_ ~:byte_done
          [ set shift
          ; set crc_update
          ; set count3_cmd
          ; set count1_load
          ; set count2_dec
          ; next Wc ]
          [ set fifo_push                                         (* as in ED0: the byte ended with EC's 0 *)
          ; set count3_cmd
          ; set limit_hi
          ; set k_sel1
          ; set k_sel0
          ; inc ]                                                     (* else: next_state = ST_EC0P (the inc) *)

      (* ==================================================================================
         EC0P: C: the 0 after the push
         ================================================================================== *)
      | Ec0p ->
        [ set shift
        ; set crc_update
        ; set count3_cmd
        ; set count1_load
        ; set count2_dec
        ; next Wc ])
  }

let () =
  let argv = Sys.argv in
  let cfg = if Array.length argv > 1 then argv.(1) else "tinyqv32.cfg" in
  let dir = if Array.length argv > 2 then argv.(2) else "." in
  Prism_chroma.run ~cfg ~dir ~source:"mfm_dec.ml" chroma
