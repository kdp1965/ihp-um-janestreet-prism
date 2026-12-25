(* ==================================================================================
   PRISM IMA ADPCM decoder Chroma on the counter paths (2026-12-23)

   A self-contained IMA ADPCM decoder: nibbles in from FIFO B (TX mode, the
   host or the TX DMA fills it), one 16-bit PCM sample per nibble in the
   CRC register (counter mode), the host interrupt per sample.  Per sample

     step  = ROM[index]                          (the step ROM at count2)
     diff  = (n & 4 ? step : 0) + (n & 2 ? step >> 1 : 0)
           + (n & 1 ? step >> 2 : 0) + step >> 3
     pred += n & 8 ? -diff : +diff, clamped to -32768 .. 32767
     index += {-1, -1, -1, -1, 2, 4, 6, 8}[n & 7], clamped to 0 .. 88

   Resources (the 2026-12-23 counter paths, no further RTL):
     predictor  the CRC register in counter mode (CFG3[10]), offset binary
                pred + 32768.  OUT_CRC_CLEAR with OUT_CRC_UPDATE adds count1,
                with OUT_LOAD_CRC subtracts it, in one clock.  CRC_EXPECTED =
                0x10000: input 22 rises when the sum ran past 65535 or wrapped
                below 0, one compare for both clamps; FIX then presets 0 or
                adds 0xFFFF (count1 built from K1 = 0xFF) to a preset 0.
     count1     the step: comm <= ROM high byte (CFG0[3], OUT_COMM_LOAD with
                OUT_K_SEL1 + OUT_K_SEL0), count1 <= comm (CFG0[4]) while comm
                <= ROM low byte, count1 <= {count1, comm} (OUT_K_SEL0): three
                clocks.  Halved by the wide shifter (OUT_SHIFT, LSB first,
                cond_out[0] = 0 in) between the terms: x 1, >> 1, >> 2, >> 3.
     count2     the step index 0 .. 88, moved as before: OUT_COUNT2_DEC once
                if count2 >= COMPARE (= 1), or + 1 in a chain of eight states
                entered at + 8 / + 6 / + 4 / + 2 that stops at count2 == comm,
                comm <= K0 = 88 (CFG0[30]; OUT_K_SEL1 = 0 keeps the ROM out).
     the nibble comm holds it for one clock after the pop; LATCH saves it in
                the FSM flags before the ROM reads overwrite comm: flag2 <=
                bit 3 (OUT_FLAG2 on the leg OUT_LATCH takes), latched_in[1:0]
                <= {bit 2, bit 1} (cond_out[1:0], CFG0[29]) and count3's limit
                <= bit 0 (the masked limit load, MASK3 = 0xFE), so input 29
                (count3 >= limit) reads !bit 0.

   Host set-up: CFG3 = CFG3_CNT_EN, CRC_EXPECTED = 0x10000, CONST K0 = 88,
   K1 = 0xFF, COMPARE = 1, MASK3 = 0xFE, CFG2 = 0x876E (input 16 = flag2,
   17-19 = comm[1..3]), shard 1's CFG0 = FIFO TX (optionally the SRAM FIFO),
   CRC = 32768 after the enable.  Then push nibbles (one per byte) into FIFO
   B; every interrupt marks a sample at CRC - 32768, the index at COUNT2.
   The export of the sample into comm / FIFO A is not available here: the
   export code loads count1 instead of comm while shift_wide is set, and
   the wide shifter is what halves the step.

     IDLE   !B empty: pop B                                   -> LATCH
     LATCH  latch flags, limit <= n & 1; sign: flag2 <= 1      -> ROMHI
     ROMHI  comm <= ROM hi                                     -> LDHI
     LDHI   count1 <= comm, comm <= ROM lo                     -> LDLO
     LDLO   count1 <= {count1, comm}                           -> T0
     T0     n2: pred +/- count1                                -> S1
     S1     ge -> FIX; else count1 >>= 1                       -> T1
     T1     n1: pred +/- count1                                -> S2
     S2     ge -> FIX; else count1 >>= 1                       -> T2
     T2     n0: pred +/- count1                                -> S3
     S3     ge -> FIX; else count1 >>= 1                       -> T3
     T3     pred +/- count1                                    -> CHK3
     CHK3   ge -> FIX; else                                    -> IDXD
     FIX    sign: preset 0 -> IDXD; else comm <= 0xFF          -> C1A
     C1A    count1 <= comm, preset 0                           -> C1B
     C1B    count1 <= {count1, comm} (0xFFFF)                  -> ADDFF
     ADDFF  pred += count1                                     -> IDXD
     IDXD   !n2 -> DEC1; !n1 -> IDXLO; else                    -> IDXHI
     IDXHI  comm <= 88; n0 -> INC8 else INC6
     IDXLO  comm <= 88; n0 -> INC4 else INC2
     DEC1   count2 >= 1: count2 - 1                            -> DONE
     INC8 .. INC1  count2 == comm -> DONE; else count2 + 1     -> next
     DONE   host interrupt                                     -> IDLE

   The Hardcaml rendering of chromas/chroma_adpcm.v (30 states).  Every
   `else next_state = <the next declared state>` of a state with a
   conditional leg (LATCH, T0 .. IDXD, FIX, INC8 .. INC1) is yosys-prism's
   INC bit and is written `inc` here, the else leg's outputs becoming the
   row's default output word; DEC1's else goes to DONE, not to the next
   state, so it is a plain `next Done`.
   ================================================================================== *)
open Hardcaml
open Prism_chroma
open Dsl

(* ==================================================================================
   States (INC successors numbered in sequence; IDLE is the only
   state that stays and it is entered by a jump).  The declaration order
   is the state numbering and equals every localparam's value
   (STATE_IDLE = 0 ... STATE_DONE = 29).
   ================================================================================== *)
module States = struct
  type t =
    | Idle      (* STATE_IDLE  = 0 *)
    | Latch     (* STATE_LATCH = 1 *)
    | Romhi     (* STATE_ROMHI = 2 *)
    | Ldhi      (* STATE_LDHI  = 3 *)
    | Ldlo      (* STATE_LDLO  = 4 *)
    | T0        (* STATE_T0    = 5 *)
    | S1        (* STATE_S1    = 6 *)
    | T1        (* STATE_T1    = 7 *)
    | S2        (* STATE_S2    = 8 *)
    | T2        (* STATE_T2    = 9 *)
    | S3        (* STATE_S3    = 10 *)
    | T3        (* STATE_T3    = 11 *)
    | Chk3      (* STATE_CHK3  = 12 *)
    | Idxd      (* STATE_IDXD  = 13 *)
    | Idxhi     (* STATE_IDXHI = 14 *)
    | Idxlo     (* STATE_IDXLO = 15 *)
    | Dec1      (* STATE_DEC1  = 16 *)
    | Fix       (* STATE_FIX   = 17 *)
    | C1a       (* STATE_C1A   = 18 *)
    | C1b       (* STATE_C1B   = 19 *)
    | Addff     (* STATE_ADDFF = 20 *)
    | Inc8      (* STATE_INC8  = 21 *)
    | Inc7      (* STATE_INC7  = 22 *)
    | Inc6      (* STATE_INC6  = 23 *)
    | Inc5      (* STATE_INC5  = 24 *)
    | Inc4      (* STATE_INC4  = 25 *)
    | Inc3      (* STATE_INC3  = 26 *)
    | Inc2      (* STATE_INC2  = 27 *)
    | Inc1      (* STATE_INC1  = 28 *)
    | Done      (* STATE_DONE  = 29 *)
  [@@deriving sexp_of, compare, enumerate]
end

let chroma =
  let open Signal in
  let open States in
  let i = Tinyqv.inputs () and o = Tinyqv.outputs in

  (* ==================================================================================
     Inputs
     ================================================================================== *)
  let count2_ge1 = i.count2_cmp       (* in_data[11]: count2 >= COMPARE (= 1) *)
  and n1 = i.latched_in0              (* in_data[12]: latched_in[0]: nibble bit 1 *)
  and n2 = i.latched_in1              (* in_data[13]: latched_in[1]: nibble bit 2 *)
  and count2_eq = i.count2_eq_comm    (* in_data[15]: count2 == comm (= 88) *)
  and sign = i.slot.(0)               (* in_data[16]: slot 16 = flag2: nibble bit 3 *)
  and raw_n1 = i.slot.(1)             (* in_data[17]: slot 17 = comm[1], valid in LATCH *)
  and raw_n2 = i.slot.(2)             (* in_data[18]: slot 18 = comm[2], valid in LATCH *)
  and raw_sign = i.slot.(3)           (* in_data[19]: slot 19 = comm[3], valid in LATCH *)
  and pred_ge = i.crc_ok              (* in_data[22]: crc_ok: predictor count >= 0x10000 (either clamp) *)
  and b_empty = i.fifo_b_e            (* in_data[26]: FIFO B empty *)
  and not_n0 = i.slot_hi.(1) in       (* in_data[29]: count3 >= limit: limit = nibble bit 0, count3 = 0 *)

  (* ==================================================================================
     Outputs
     (the other out_data bits are unused by this chroma)
     ================================================================================== *)
  let c3_hi = o.pin_out.(3)           (* out_data[3]:  pin_out[3]: count3 command bit 1 (CFG0[12]) *)
  and latch = o.latch                 (* out_data[4]:  OUT_LATCH: store the flags *)
  and fifo_op = o.fifo_op             (* out_data[5]:  OUT_FIFO_WR_RD *)
  and count1_load = o.count1_load     (* out_data[7]:  OUT_COUNT1_CLEAR_LOAD: count1 <= comm (OUT_K_SEL0: byte shift-in) *)
  and shift = o.shift                 (* out_data[8]:  OUT_SHIFT: count1 >>= 1 *)
  and count2_inc = o.count2_inc       (* out_data[9]:  OUT_COUNT2_INC *)
  and count2_dec = o.count2_dec       (* out_data[10]: OUT_COUNT2_DEC *)
  and c3_lo = o.count3                (* out_data[11]: OUT_COUNT3: count3 command bit 0 *)
  and crc_clear = o.crc_clear         (* out_data[12]: OUT_CRC_CLEAR: preset, or with UPDATE / LOAD_CRC the add / subtract *)
  and crc_update = o.crc_update       (* out_data[13]: OUT_CRC_UPDATE *)
  and host_irq = o.host_irq           (* out_data[14]: OUT_HOST_INTERRUPT *)
  and push_pop = o.sema_clear         (* out_data[15]: OUT_FIFO_PUSH_POP: 1 = FIFO B *)
  and comm_load = o.comm_load         (* out_data[16]: OUT_COMM_LOAD: comm <= K[OUT_K_SEL0], or the ROM with OUT_K_SEL1 *)
  and load_crc = o.load_crc           (* out_data[17]: OUT_LOAD_CRC *)
  and k_sel0 = o.k_sel0               (* out_data[18]: OUT_K_SEL0 *)
  and flag2 = o.sema_set              (* out_data[19]: OUT_FLAG2: the value OUT_LATCH stores in flag2 *)
  and k_sel1 = o.k_sel1               (* out_data[20]: OUT_K_SEL1 *)
  and cond_out0 = o.cond_out0         (* cond_out[0]: latched as latched_in[0] = nibble bit 1; also the wide shifter's input: zeros *)
  and cond_out1 = o.cond_out1 in      (* cond_out[1]: latched as latched_in[1] = nibble bit 2 *)

  (* ==================================================================================
     CFG0 = 32'h7000_3F18: comm_rom (3), count1_comm (4), shift_en (8), LSB
     first (9), the wide shifter = count1 (10), 32-bit count1 (11),
     count3_en (12), latch_en (13), shifter input = cond_out[0] (28),
     flag_latch (29), comm loads K[] (30).  FIFO A unused (RX by default).
     ================================================================================== *)
  let ctrl =
    Tinyqv.Cfg0.{ default with
                  comm_rom = true;                 (* CFG0[3]:  comm_rom: OUT_COMM_LOAD with K_SEL1 reads the step ROM at count2 *)
                  count1_comm = true;              (* CFG0[4]:  count1_comm: OUT_COUNT1_CLEAR_LOAD loads count1 from comm *)
                  shift_en = true;                 (* CFG0[8]:  shift_en *)
                  shift_dir = Lsb_first;           (* CFG0[9]:  LSB first: OUT_SHIFT halves *)
                  shift_wide = true;               (* CFG0[10]: the wide shifter = count1 *)
                  count32 = true;                  (* CFG0[11]: 32-bit count1 *)
                  count3_en = true;                (* CFG0[12]: count3_en: pin_out[3] is count3's command bit 1 *)
                  latch_en = true;                 (* CFG0[13]: latch_en *)
                  shift_in_cond = true;            (* CFG0[28]: shifter input = cond_out[0] (zeros) *)
                  flag_latch = true;               (* CFG0[29]: flag_latch: OUT_LATCH stores {cond_out[1:0]} *)
                  comm_load_k = true }             (* CFG0[30]: comm loads K[] *)
  in
  { name = "chroma_adpcm"
  ; states = (module States)
  ; ctrl_reg = Tinyqv.Cfg0.to_int ctrl

  (* ==================================================================================
     No pins are driven (pin_out[3] is count3's command bit, CFG0[12]):
     PINMUX = {PIN_OFF x 7}
     ================================================================================== *)
  ; pinmux_reg = Tinyqv.Pinmux.to_int []
  ; default_next = Idle                                            (* the default: arm *)

  (* ==================================================================================
     the defaults before the case: every output 0; cond_out[0] = 0 (also
     the wide shifter's input: zeros), cond_out[1] = 0
     ================================================================================== *)
  ; globals = []
  ; body = (function
      (* ==================================================================================
         IDLE: a nibble is waiting in FIFO B
         ================================================================================== *)
      | Idle ->
        when_ ~:b_empty [ set fifo_op; set push_pop; next Latch ]

      (* ==================================================================================
         LATCH: the nibble into the flags
         ================================================================================== *)
      | Latch ->
        [ set latch                                                (* latched_in <= {comm[2], comm[1]} *)
        ; cond_out1 <-- raw_n2                                     (* if (raw_n2) cond_out[1] = 1 *)
        ; cond_out0 <-- raw_n1                                     (* if (raw_n1) cond_out[0] = 1 *)
        ; set c3_hi                                                (* limit3 <= comm & ~MASK3 = bit 0 *)
        ; set c3_lo
        ; set k_sel0 ]
        @ if_ raw_sign
            [ set flag2                                            (* flag2 <= bit 3 *)
            ; next Romhi ]
            [ inc ]                                                (* else next_state = STATE_ROMHI *)

      (* ==================================================================================
         ROMHI: comm <= ROM[count2] high byte
         ================================================================================== *)
      | Romhi ->
        [ set comm_load; set k_sel1; set k_sel0; next Ldhi ]

      (* ==================================================================================
         LDHI: count1 <= comm; comm <= ROM low byte
         ================================================================================== *)
      | Ldhi ->
        [ set count1_load; set comm_load; set k_sel1; next Ldlo ]

      (* ==================================================================================
         LDLO: count1 <= {count1, comm} = step
         ================================================================================== *)
      | Ldlo ->
        [ set count1_load; set k_sel0; next T0 ]

      (* ==================================================================================
         T0: x 1 if bit 2.  The first of the four term states (T0 to T3), count1
         halved between them.
         ================================================================================== *)
      | T0 ->
        if_ (n2 &: sign)
          [ set crc_clear
          ; set load_crc                                           (* pred -= count1 *)
          ; next S1 ]
        @@ elif (n2 &: ~:sign)
             [ set crc_clear
             ; set crc_update                                      (* pred += count1 *)
             ; next S1 ]
        @@ [ inc ]                                                 (* else next_state = STATE_S1 *)

      (* ==================================================================================
         S1: pred_ge (the predictor ran past a clamp): FIX; else count1 >>= 1 for
         the next term (T1, the INC target).
         ================================================================================== *)
      | S1 ->
        if_ pred_ge [ next Fix ]
          [ set shift; inc ]                                       (* else: count1 >>= 1, next_state = STATE_T1 *)

      (* ==================================================================================
         T1: >> 1 if bit 1
         ================================================================================== *)
      | T1 ->
        if_ (n1 &: sign)
          [ set crc_clear; set load_crc; next S2 ]
        @@ elif (n1 &: ~:sign)
             [ set crc_clear; set crc_update; next S2 ]
        @@ [ inc ]                                                 (* else next_state = STATE_S2 *)

      (* ==================================================================================
         S2: pred_ge: FIX; else count1 >>= 1 (T2, the INC target).
         ================================================================================== *)
      | S2 ->
        if_ pred_ge [ next Fix ]
          [ set shift; inc ]                                       (* else: next_state = STATE_T2 *)

      (* ==================================================================================
         T2: >> 2 if bit 0
         ================================================================================== *)
      | T2 ->
        if_ (~:not_n0 &: sign)
          [ set crc_clear; set load_crc; next S3 ]
        @@ elif (~:not_n0 &: ~:sign)
             [ set crc_clear; set crc_update; next S3 ]
        @@ [ inc ]                                                 (* else next_state = STATE_S3 *)

      (* ==================================================================================
         S3: pred_ge: FIX; else count1 >>= 1 (T3, the INC target).
         ================================================================================== *)
      | S3 ->
        if_ pred_ge [ next Fix ]
          [ set shift; inc ]                                       (* else: next_state = STATE_T3 *)

      (* ==================================================================================
         T3: >> 3 always
         ================================================================================== *)
      | T3 ->
        if_ sign
          [ set crc_clear; set load_crc; next Chk3 ]
          [ set crc_clear; set crc_update; inc ]                   (* else next_state = STATE_CHK3 *)

      (* ==================================================================================
         CHK3: pred_ge: FIX; else the index update (IDXD, the INC target).
         ================================================================================== *)
      | Chk3 ->
        if_ pred_ge [ next Fix ]
          [ inc ]                                                  (* else next_state = STATE_IDXD *)

      (* ==================================================================================
         IDXD: !n2: DEC1 (- 1); !n1: IDXLO (+ 2 / + 4); else IDXHI (+ 6 / + 8, the
         INC target).  The first of the index update states.
         ================================================================================== *)
      | Idxd ->
        if_ ~:n2 [ next Dec1 ]
        @@ elif ~:n1 [ next Idxlo ]
        @@ [ inc ]                                                 (* else next_state = STATE_IDXHI *)

      (* ==================================================================================
         IDXHI: + 8 or + 6; comm <= 88 for the stop
         ================================================================================== *)
      | Idxhi ->
        if_ ~:not_n0
          [ set comm_load; next Inc8 ]
          [ set comm_load; next Inc6 ]

      (* ==================================================================================
         IDXLO: + 4 or + 2
         ================================================================================== *)
      | Idxlo ->
        if_ ~:not_n0
          [ set comm_load; next Inc4 ]
          [ set comm_load; next Inc2 ]

      (* ==================================================================================
         DEC1: - 1, not below 0
         ================================================================================== *)
      | Dec1 ->
        if_ count2_ge1
          [ set count2_dec; next Done ]
          [ next Done ]                                            (* DONE is not the next declared state: no INC *)

      (* ==================================================================================
         FIX: sign: preset 0 (= -32768), on to IDXD; else comm <= K1 = 0xFF for the
         +32767 clamp (C1A, the INC target).  The first of the clamp states.
         ================================================================================== *)
      | Fix ->
        if_ sign
          [ set crc_clear                                          (* preset 0 = -32768 *)
          ; next Idxd ]
          [ set comm_load                                          (* comm <= K1 = 0xFF *)
          ; set k_sel0
          ; inc ]                                                  (* else next_state = STATE_C1A *)

      (* ==================================================================================
         C1A: count1 <= comm (0xFF), the predictor preset to 0.
         ================================================================================== *)
      | C1a ->
        [ set count1_load                                          (* count1 <= 0xFF *)
        ; set crc_clear                                            (* preset 0 *)
        ; next C1b ]

      (* ==================================================================================
         C1B: count1 <= {count1, comm} = 0xFFFF.
         ================================================================================== *)
      | C1b ->
        [ set count1_load                                          (* count1 <= 0xFFFF *)
        ; set k_sel0
        ; next Addff ]

      (* ==================================================================================
         ADDFF: pred += count1: 0xFFFF = +32767.
         ================================================================================== *)
      | Addff ->
        [ set crc_clear                                            (* pred = 0xFFFF = +32767 *)
        ; set crc_update
        ; next Idxd ]

      (* ==================================================================================
         INC8: count2 == comm (88): DONE; else count2 + 1 (INC7, the INC target).
         ================================================================================== *)
      | Inc8 ->
        if_ count2_eq [ next Done ]
          [ set count2_inc; inc ]                                  (* else next_state = STATE_INC7 *)

      (* ==================================================================================
         INC7: count2 == comm (88): DONE; else count2 + 1 (INC6, the INC target).
         ================================================================================== *)
      | Inc7 ->
        if_ count2_eq [ next Done ]
          [ set count2_inc; inc ]                                  (* else next_state = STATE_INC6 *)

      (* ==================================================================================
         INC6: count2 == comm (88): DONE; else count2 + 1 (INC5, the INC target).
         ================================================================================== *)
      | Inc6 ->
        if_ count2_eq [ next Done ]
          [ set count2_inc; inc ]                                  (* else next_state = STATE_INC5 *)

      (* ==================================================================================
         INC5: count2 == comm (88): DONE; else count2 + 1 (INC4, the INC target).
         ================================================================================== *)
      | Inc5 ->
        if_ count2_eq [ next Done ]
          [ set count2_inc; inc ]                                  (* else next_state = STATE_INC4 *)

      (* ==================================================================================
         INC4: count2 == comm (88): DONE; else count2 + 1 (INC3, the INC target).
         ================================================================================== *)
      | Inc4 ->
        if_ count2_eq [ next Done ]
          [ set count2_inc; inc ]                                  (* else next_state = STATE_INC3 *)

      (* ==================================================================================
         INC3: count2 == comm (88): DONE; else count2 + 1 (INC2, the INC target).
         ================================================================================== *)
      | Inc3 ->
        if_ count2_eq [ next Done ]
          [ set count2_inc; inc ]                                  (* else next_state = STATE_INC2 *)

      (* ==================================================================================
         INC2: count2 == comm (88): DONE; else count2 + 1 (INC1, the INC target).
         ================================================================================== *)
      | Inc2 ->
        if_ count2_eq [ next Done ]
          [ set count2_inc; inc ]                                  (* else next_state = STATE_INC1 *)

      (* ==================================================================================
         INC1: count2 == comm (88): DONE; else count2 + 1 (DONE, the next declared
         state: the INC target).
         ================================================================================== *)
      | Inc1 ->
        if_ count2_eq [ next Done ]
          [ set count2_inc; inc ]                                  (* else next_state = STATE_DONE (the next declared state) *)

      (* ==================================================================================
         DONE: the sample is in the CRC register
         ================================================================================== *)
      | Done ->
        [ set host_irq; next Idle ])
  }

let () =
  let argv = Sys.argv in
  let cfg = if Array.length argv > 1 then argv.(1) else "tinyqv32.cfg" in
  let dir = if Array.length argv > 2 then argv.(2) else "." in
  Prism_chroma.run ~cfg ~dir ~source:"adpcm.ml" chroma
