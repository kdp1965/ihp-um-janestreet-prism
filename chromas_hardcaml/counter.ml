(* ==================================================================================
   PRISM up / down counter Chroma (test of the CRC register's counter mode)

   With CFG3[10] the shard's 32-bit CRC register is an up / down counter
   on the CRC strobes (OUT_CRC_CLEAR presets, OUT_CRC_UPDATE + 1,
   OUT_LOAD_CRC - 1) and input 22 (crc_ok) is "count >= CRC_EXPECTED".
   This chroma steps the counter once per ui_in[2] transition, up when
   host_in[1] is 0 and down when it is 1, presets it on every host_in[0]
   toggle, and counts in count2 the steps that end at or above the compare
   value.  uo_out[1] shows the compare (cond_out[0] = input 22) all the time.
   The edge detection is the chroma_edge scheme: in_prev[0] (input 16)
   follows ui_in[2] and in_prev[1] (input 17) follows host_in[0], both
   set up by the host in CFG1 (sources 2 and 8), captured when the
   decision that reads the source fires.

     WAIT:   if (pin ^ in_prev0)        -> STEP    (captures in_prev0)
             else if (host0 ^ in_prev1) -> ZERO    (captures in_prev1)
     STEP:   if (host1) -> DOWN else -> UP
     UP:     OUT_CRC_UPDATE             -> CHECK
     DOWN:   OUT_LOAD_CRC               -> CHECK
     CHECK:  if (count >= compare)      -> HIT else -> WAIT
     HIT:    count2 += 1                -> WAIT
     ZERO:   OUT_CRC_CLEAR              -> WAIT

   The Hardcaml rendering of chromas/chroma_counter.v (7 states).  STEP's
   bare "else -> UP" is the next declared state, so it is the hardware's
   inc (as yosys-prism compiles it): `inc` in the DSL.
   ================================================================================== *)
open Hardcaml
open Prism_chroma
open Dsl

(* ==================================================================================
   States (the order is the state numbering, the Verilog localparams)
   ================================================================================== *)
module States = struct
  type t =
    | Wait      (* STATE_WAIT  = 3'h0: a pin transition, or a host_in[0] toggle *)
    | Step      (* STATE_STEP  = 3'h1: the direction from host_in[1] *)
    | Up        (* STATE_UP    = 3'h2: OUT_CRC_UPDATE, counter + 1 *)
    | Down      (* STATE_DOWN  = 3'h3: OUT_LOAD_CRC, counter - 1 *)
    | Check     (* STATE_CHECK = 3'h4: count >= compare? *)
    | Hit       (* STATE_HIT   = 3'h5: count2 += 1 *)
    | Zero      (* STATE_ZERO  = 3'h6: OUT_CRC_CLEAR, counter preset *)
  [@@deriving sexp_of, compare, enumerate]
end

let chroma =
  let open Signal in
  let open States in
  let i = Tinyqv.inputs () and o = Tinyqv.outputs in

  (* ==================================================================================
     Inputs (in_data[k] of the Verilog)
     ================================================================================== *)
  let pin = i.pin_in.(2)              (* in_data[2]:  ui_in[2] *)
  and host0 = i.host_in0              (* in_data[8]:  host_in[0] *)
  and host1 = i.host_in1              (* in_data[9]:  host_in[1] *)
  and in_prev0 = i.slot.(0)           (* in_data[16]: in_prev[0] <- ui_in[2] (CFG1 source 2) *)
  and in_prev1 = i.slot.(1)           (* in_data[17]: in_prev[1] <- host_in[0] (CFG1 source 8) *)
  and cnt_ge = i.crc_ok in            (* in_data[22]: crc_ok: count >= compare in counter mode *)

  (* ==================================================================================
     Outputs (out_data[k] / cond_out[k] of the Verilog)
     ================================================================================== *)
  let count2_inc = o.count2_inc       (* out_data[9]:  OUT_COUNT2_INC *)
  and crc_clear = o.crc_clear         (* out_data[12]: OUT_CRC_CLEAR:  counter preset *)
  and crc_update = o.crc_update       (* out_data[13]: OUT_CRC_UPDATE: counter + 1 *)
  and load_crc = o.load_crc           (* out_data[17]: OUT_LOAD_CRC:   counter - 1 *)
  and cmp_out = o.cond_out0 in        (* cond_out[0]: uo_out[1] = count >= compare, in every state *)

  (* other out_data bits unused by this chroma; cond_out[1] stays 0 *)
  { name = "chroma_counter"
  ; states = (module States)
  ; ctrl_reg = Tinyqv.Cfg0.(to_int default)                 (* ctrl_reg = 32'h0; crc_mode 0: the register is free for the counter *)

  (* ==================================================================================
     uo_out[7:1] sources, 3 bits per pin: pin_out[k], cond_out[k], the
     shifter's output bit, or 7 = this chroma leaves the pin alone
     ================================================================================== *)
  ; pinmux_reg = Tinyqv.Pinmux.to_int [ 1, Cond_out 0 ]    (* UO1_SRC = PIN_COND0: count >= compare; UO2..UO7 = PIN_OFF *)
  ; default_next = Wait                                     (* default: next_state = STATE_WAIT *)

  (* ==================================================================================
     the defaults before the case: count2_inc = 0, crc_clear = 0,
     crc_update = 0, load_crc = 0, cond_out[0] = cnt_ge (uo_out[1] =
     count >= compare, in every state), cond_out[1] = 0
     ================================================================================== *)
  ; globals = [ cmp_out <-- cnt_ge ]

  (* Next state and outputs *)
  ; body = (function
      (* ==================================================================================
         WAIT: a pin transition, or a host_in[0] toggle.  pin ^ in_prev0 is a
         step (STEP, captures in_prev0); else host0 ^ in_prev1 is the preset
         (ZERO, captures in_prev1).
         ================================================================================== *)
      | Wait ->
        (* if (pin ^ in_prev0) -> STATE_STEP (captures in_prev0) *)
        if_ (pin ^: in_prev0) [ next Step ]
        (* else if (host0 ^ in_prev1) -> STATE_ZERO (captures in_prev1) *)
        @@ when_ (host0 ^: in_prev1) [ next Zero ]

      (* ==================================================================================
         STEP: the direction from host_in[1]: DOWN, else UP (the next declared
         state: inc).
         ================================================================================== *)
      | Step ->
        (* if (host1) -> STATE_DOWN else -> STATE_UP (the next state: inc) *)
        if_ host1 [ next Down ] [ inc ]

      (* ==================================================================================
         UP: OUT_CRC_UPDATE, counter + 1.
         ================================================================================== *)
      | Up ->
        [ set crc_update; next Check ]

      (* ==================================================================================
         DOWN: OUT_LOAD_CRC, counter - 1.
         ================================================================================== *)
      | Down ->
        [ set load_crc; next Check ]

      (* ==================================================================================
         CHECK: count >= compare?  HIT, else back to WAIT.
         ================================================================================== *)
      | Check ->
        (* if (cnt_ge) -> STATE_HIT else -> STATE_WAIT *)
        if_ cnt_ge [ next Hit ] [ next Wait ]

      (* ==================================================================================
         HIT: count2 += 1.
         ================================================================================== *)
      | Hit ->
        [ set count2_inc; next Wait ]

      (* ==================================================================================
         ZERO: OUT_CRC_CLEAR, counter preset.
         ================================================================================== *)
      | Zero ->
        [ set crc_clear; next Wait ])
  }

let () =
  let argv = Sys.argv in
  let cfg = if Array.length argv > 1 then argv.(1) else "tinyqv32.cfg" in
  let dir = if Array.length argv > 2 then argv.(2) else "." in
  Prism_chroma.run ~cfg ~dir ~source:"counter.ml" chroma
