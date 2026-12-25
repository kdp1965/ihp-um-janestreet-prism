(* ==================================================================================
   PRISM edge-capture Chroma

   Exercises the in_prev edge-capture flops: in_prev[0] (input 16) follows
   ui_in[2] (input 2) and in_prev[1] (input 17) follows host_in[0] (input
   8), both configured by the host in CFG1 (source numbers 2 and 8).  A
   flop captures its source only when a decision tree that reads that
   source fires and the jump is executed, so "input != in_prev" is true
   exactly once per transition:

     WAIT:      if (pin ^ in_prev0)       -> CNT_PIN   (captures in_prev0)
                else if (host0 ^ in_prev1) -> CNT_HOST  (captures in_prev1)
     CNT_PIN:   count2 += 1                -> WAIT
     CNT_HOST:  count1 += 1                -> WAIT

   count2 ends up counting the pin transitions and count1 (counting up) the
   host_in[0] toggles.  No pins are driven.

   The Hardcaml rendering of chromas/chroma_edge.v (3 states).
   ================================================================================== *)
open Hardcaml
open Prism_chroma
open Dsl

(* ==================================================================================
   States (the order is the state numbering, the Verilog localparams)
   ================================================================================== *)
module States = struct
  type t =
    | Wait      (* STATE_WAIT     = 2'h0: a pin transition, or a host_in[0] toggle *)
    | Cnt_pin   (* STATE_CNT_PIN  = 2'h1: count2 += 1 *)
    | Cnt_host  (* STATE_CNT_HOST = 2'h2: count1 += 1 *)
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
  and in_prev0 = i.slot.(0)           (* in_data[16]: in_prev[0] <- ui_in[2] (CFG1 source 2) *)
  and in_prev1 = i.slot.(1) in        (* in_data[17]: in_prev[1] <- host_in[0] (CFG1 source 8) *)

  (* ==================================================================================
     Outputs (out_data[k] of the Verilog)
     ================================================================================== *)
  let count1_inc = o.count1_step      (* out_data[6]: OUT_COUNT1_INC_DEC *)
  and count2_inc = o.count2_inc in    (* out_data[9]: OUT_COUNT2_INC *)

  (* other out_data bits unused by this chroma; cond_out[0] and cond_out[1]
     stay 0 *)
  let ctrl =
    Tinyqv.Cfg0.{ default with
                  count_up = true }                         (* COUNT_UP = 1'b1 (bit 14): count1 counts up *)
  in
  { name = "chroma_edge"
  ; states = (module States)
  ; ctrl_reg = Tinyqv.Cfg0.to_int ctrl                      (* ctrl_reg = {17'h0, COUNT_UP, 14'h0} *)

  (* ==================================================================================
     uo_out[7:1] sources, 3 bits per pin: pin_out[k], cond_out[k], the
     shifter's output bit, or 7 = this chroma leaves the pin alone:
     UO1_SRC .. UO7_SRC = PIN_OFF
     ================================================================================== *)
  ; pinmux_reg = Tinyqv.Pinmux.to_int []
  ; default_next = Wait                                     (* default: next_state = STATE_WAIT *)

  (* ==================================================================================
     the defaults before the case: count1_inc = 0, count2_inc = 0,
     cond_out[1:0] = 0
     ================================================================================== *)
  ; globals = []

  (* Next state and outputs *)
  ; body = (function
      (* ==================================================================================
         WAIT: a pin transition, or a host_in[0] toggle.  pin ^ in_prev0 is
         counted in count2 (CNT_PIN, captures in_prev0); else host0 ^ in_prev1
         in count1 (CNT_HOST, captures in_prev1).
         ================================================================================== *)
      | Wait ->
        (* if (pin ^ in_prev0) -> STATE_CNT_PIN (captures in_prev0) *)
        if_ (pin ^: in_prev0) [ next Cnt_pin ]
        (* else if (host0 ^ in_prev1) -> STATE_CNT_HOST (captures in_prev1) *)
        @@ when_ (host0 ^: in_prev1) [ next Cnt_host ]

      (* ==================================================================================
         CNT_PIN: count2 += 1.
         ================================================================================== *)
      | Cnt_pin ->
        [ set count2_inc; next Wait ]

      (* ==================================================================================
         CNT_HOST: count1 += 1.
         ================================================================================== *)
      | Cnt_host ->
        [ set count1_inc; next Wait ])
  }

let () =
  let argv = Sys.argv in
  let cfg = if Array.length argv > 1 then argv.(1) else "tinyqv32.cfg" in
  let dir = if Array.length argv > 2 then argv.(2) else "." in
  Prism_chroma.run ~cfg ~dir ~source:"edge.ml" chroma
