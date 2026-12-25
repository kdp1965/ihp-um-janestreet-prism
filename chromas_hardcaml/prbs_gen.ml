(* ==================================================================================
   PRISM PRBS-7 generator Chroma (2026-12-23: 6 states)

   The pattern half of a bit-error-rate tester: a PRBS-7 (ITU-T O.150,
   x^7 + x^6 + 1, period 127) bit stream at a bit clock set by PRELOAD,
   with a lab BERT's "inject one error" button.  Its partner is
   chroma_prbs_chk, the error detector; the two fit one fractured PRISM
   (generator in shard 0, checker in shard 1) or run alone.

     PRISM_SIGNAL    TT Pin        Function
     ============    ===========   ======================
     cond_out[1]     uo_out[1]     TX: the PRBS bit stream (idle high)

   The LFSR is the 8-bit comm shifter in Fibonacci form.  comm shifts LSB
   first (the newest bit enters at comm[7], the oldest leaves comm[0]), so
   stage k of the LFSR (k = 1 newest .. 7 oldest) is comm[8 - k] and comm[0]
   is an eighth stage, a copy of the output one bit later.  The feedback
   x^7 + x^6 + 1 is stage 7 xor stage 6 = comm[1] ^ comm[2], computed as
   cond_out[0] (a LUT2 of input slots 16 = comm[1] and 17 = comm[2]) and
   shifted in with CFG0[28] (the shifter takes cond_out[0] instead of a
   pin).  The bit on the pin is comm[0] (shift_data), through cond_out[1]
   so that INJ can show its complement for exactly one bit.

   The CRC unit cannot be the LFSR: it is a Galois LFSR of 8 / 16 / 32
   bits (PRBS-7 / 15 / 31 are 7 / 15 / 31 wide), and nothing but crc_ok
   (value == expected) reads its state; OUT_LOAD_CRC into comm destroys
   it (an 8-bit CRC is zero after the load).  Hence the shifter + LUT.

   Bit clock: count1 counts up and wraps at PRELOAD (= bit period - 1), a
   free-running tick the FSM never reloads; the register shifts once per
   tick, in the clock after it (RUN, ADV, RUN: a period of 2 clocks is the
   minimum, 30 Mb/s at 60 MHz).  The shift is a state of its own because a
   state that waits for the tick, tests the injection request, computes
   the feedback (two inputs) and drives the pin from comm[0] needs six
   mux inputs in an arrangement the compiler's wire mapper does not find.

     IDLE:     TX high; host_in[0] = 1 starts the pattern (count2 cleared)
     RUN:      TX = comm[0]; the tick leads to ADV, or with an error
               injection pending (count2 >= COMPARE = 1: the edge sampler
               adds every toggle of host_in[1] to count2) to INJ_ADV
     ADV:      shift the feedback in, back to RUN
     INJ_ADV:  the same shift, then INJ
     INJ:      TX = !comm[0] until the tick
     INJ_END:  shift, TX still inverted for this last clock, clear count2,
               back to RUN.  The LFSR state is untouched, so the stream has
               exactly one wrong bit and the checker counts exactly one

   Host side: PRELOAD = bit period - 1; COMM = the seed (any value with
   comm[7:1] != 0, e.g. 0x7F); COMPARE = 1; CFG2 = 6 | (7 << 4) (slot 16 =
   comm[1], slot 17 = comm[2]); CFG3 = SMP_EN | SMP_SRC(9) | SMP_ANY |
   SMP_CNT2 (count2 + 1 on every edge of host_in[1]); HOST = 1 to run,
   flip host_in[1] (write HOST = 1 ^ 2 ...) to inject one error.  The
   pattern stops when the PRISM is disabled (RUN does not watch host_in[0]:
   its six input muxes are full).

   The Hardcaml rendering of chromas/chroma_prbs_gen.v (6 states).  The
   Verilog's "default then if" idiom for the conditional outputs
   (`cond_out[1] = 0; if (shift_data) cond_out[1] = 1`) is a plain
   expression here: `tx <-- shift_data`, `fb <-- comm1 ^: comm2`.
   ================================================================================== *)
open Hardcaml
open Prism_chroma
open Dsl

(* ==================================================================================
   States (the declaration order is the numbering, the same as the
   Verilog localparams STATE_IDLE = 0 ... STATE_INJ_END = 5)
   ================================================================================== *)
module States = struct
  type t =
    | Idle      (* STATE_IDLE    0: TX high until the host starts the pattern *)
    | Run       (* STATE_RUN     1: wait for the tick *)
    | Adv       (* STATE_ADV     2: shift the feedback in *)
    | Inj_adv   (* STATE_INJ_ADV 3: the same, then the inverted bit *)
    | Inj       (* STATE_INJ     4: this bit inverted on the pin *)
    | Inj_end   (* STATE_INJ_END 5: its shift, still inverted *)
  [@@deriving sexp_of, compare, enumerate]
end

let chroma =
  let open Signal in
  let open States in
  let i = Tinyqv.inputs () and o = Tinyqv.outputs in

  (* ==================================================================================
     Inputs
     ================================================================================== *)
  let shift_data = i.shift_data       (* in_data[7]:  comm[0]: the bit on the pin *)
  and host0 = i.host_in0              (* in_data[8]:  run *)
  and tick = i.count1_term            (* in_data[10]: count1_term: the bit clock *)
  and inject = i.count2_cmp           (* in_data[11]: count2 >= COMPARE (1): a host_in[1] toggle was counted *)
  and comm1 = i.slot.(0)              (* in_data[16]: slot: comm[1], LFSR stage 7 *)
  and comm2 = i.slot.(1) in           (* in_data[17]: slot: comm[2], LFSR stage 6 *)

  (* ==================================================================================
     Outputs
     (the other out_data bits are unused by this chroma)
     ================================================================================== *)
  let count1_step = o.count1_step     (* out_data[6]:  OUT_COUNT1_INC_DEC: the bit clock runs in every state *)
  and shift_en = o.shift              (* out_data[8]:  OUT_SHIFT: the feedback bit enters the LFSR *)
  and count2_inc = o.count2_inc       (* out_data[9]:  with the decrement: clear count2 (the injection is done) *)
  and count2_dec = o.count2_dec       (* out_data[10] *)
  and fb = o.cond_out0                (* cond_out[0]: the feedback bit, comm[1] ^ comm[2] *)
  and tx = o.cond_out1 in             (* cond_out[1]: TX *)

  (* ==================================================================================
     Configuration (CFG0); the Verilog localparams that are 0 stay at the
     record's defaults: SHIFT_IN_SEL 0, MSHIFT_EN 0, CLR_NOT_LOAD 0,
     LATCH_IN_OUT 0, SHIFT_24_EN 0 (the 8-bit comm shifter is the LFSR),
     COUNT32 0, COUNT3_EN 0, LATCH2 0, SHIFT_LOAD_ONE 0, COMM_LOAD_ONE 0,
     IN_SYNC_SEL 0, CRC_MODE 0 (no CRC), CRC_REFLECT 0, FIFO_DIR_TX 0,
     SEMA_SET_WINS 0, CRC_INIT_ONES 0, CRC_XOR_OUT 0, CRC_SRC_OUT 0,
     FLAG_LATCH 0, COMM_LOAD_K 0, FIFO_SRAM 0
     ================================================================================== *)
  let ctrl =
    Tinyqv.Cfg0.{ default with
                  shift_en = true                 (* SHIFT_EN *)
                ; shift_dir = Lsb_first           (* SHIFT_DIR = 1: LSB first: the new bit enters at comm[7], shift_data = comm[0] *)
                ; count_up = true                 (* COUNT_UP: count1 counts up ... *)
                ; wrap_preload = true             (* WRAP_PRELOAD: ... and wraps at PRELOAD: the bit clock *)
                ; shift_in_cond = true }          (* SHIFT_IN_COND: the shifter takes cond_out[0]: the LFSR feedback *)
  in
  { name = "chroma_prbs_gen"
  ; states = (module States)
  ; ctrl_reg = Tinyqv.Cfg0.to_int ctrl
  ; pinmux_reg = Tinyqv.Pinmux.to_int [ 1, Cond_out 1 ]           (* UO1_SRC = PIN_COND1: TX; uo_out[7:2] = PIN_OFF *)
  ; default_next = Idle                                           (* default: next_state = STATE_IDLE *)
  ; globals = [ set count1_step                                   (* count1_step = 1: the bit clock runs in every state *)
              ; set tx ]                                          (* cond_out[1] = 1: TX; cond_out[0] = 0: the feedback bit, comm[1] ^ comm[2] *)

  (* Next state and outputs *)
  ; body = (function
      (* ==================================================================================
         IDLE: TX idles high; the host seeds comm and starts.
         ================================================================================== *)
      | Idle ->
        [ set tx ]
        @ when_ host0
            [ set count2_inc
            ; set count2_dec                                      (* no injection pending *)
            ; next Run ]

      (* ==================================================================================
         RUN: TX = comm[0]; wait for the tick.
         ================================================================================== *)
      | Run ->
        [ tx <-- shift_data ]
        @ if_ (tick &: inject) [ next Inj_adv ]
        @@ when_ tick [ next Adv ]

      (* ==================================================================================
         ADV: the feedback bit enters the LFSR.
         ================================================================================== *)
      | Adv ->
        [ fb <-- (comm1 ^: comm2)                                 (* cond_out[0] = (comm1 != comm2) *)
        ; tx <-- shift_data
        ; set shift_en
        ; next Run ]

      (* ==================================================================================
         INJ_ADV: the same shift; the new bit goes out inverted.
         ================================================================================== *)
      | Inj_adv ->
        [ fb <-- (comm1 ^: comm2)
        ; tx <-- shift_data
        ; set shift_en
        ; next Inj ]

      (* ==================================================================================
         INJ: TX = !comm[0] until the tick.
         ================================================================================== *)
      | Inj ->
        [ tx <-- ~:shift_data ]
        @ when_ tick [ next Inj_end ]

      (* ==================================================================================
         INJ_END: the shift of this boundary, the pin still inverted.
         ================================================================================== *)
      | Inj_end ->
        [ fb <-- (comm1 ^: comm2)
        ; tx <-- ~:shift_data
        ; set shift_en
        ; set count2_inc
        ; set count2_dec                                          (* the injection is done *)
        ; next Run ])
  }

let () =
  let argv = Sys.argv in
  let cfg = if Array.length argv > 1 then argv.(1) else "tinyqv32.cfg" in
  let dir = if Array.length argv > 2 then argv.(2) else "." in
  Prism_chroma.run ~cfg ~dir ~source:"prbs_gen.ml" chroma
