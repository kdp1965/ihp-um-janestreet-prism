(* ==================================================================================
   PRISM SpaceWire test stub: "an FCT arrived" (3 states)

   Stands in for the receiving shard in the transmitter's fractured test:
   a toggle of host_in[0] sets the semaphore towards the other shard
   COUNT2 times, two clocks apart (the fastest a semaphore can repeat), as
   a receiver does for every FCT it decodes, and holds pin_out[1] up, the
   receiver's "a link is coming in".  No pins.

   Host side: CFG1 in_prev0 <- host_in[0] (8); COMPARE = 1; COUNT2 = the
   number of semaphores, then the toggle.

   The Hardcaml rendering of chromas/chroma_spw_fct_stub.v (3 states).
   ================================================================================== *)
open Hardcaml
open Prism_chroma
open Dsl

(* ==================================================================================
   States (the order is the state numbering, the Verilog localparams)
   ================================================================================== *)
module States = struct
  type t =
    | Idle      (* STATE_IDLE = 2'd0: wait for the host_in[0] toggle *)
    | Set       (* STATE_SET  = 2'd1: one semaphore set per count2 step, or back to Idle *)
    | Gap       (* STATE_GAP  = 2'd2: the clock between two semaphore sets *)
  [@@deriving sexp_of, compare, enumerate]
end

let chroma =
  let open Signal in
  let open States in
  let i = Tinyqv.inputs () and o = Tinyqv.outputs in

  (* ==================================================================================
     Inputs (in_data[k] of the Verilog)
     ================================================================================== *)
  let host0 = i.host_in0              (* in_data[8]:  host_in[0] *)
  and more = i.count2_cmp             (* in_data[11]: count2 >= COMPARE (1) *)
  and in_prev0 = i.slot.(0) in        (* in_data[16]: in_prev0 <- host_in[0] (CFG1 source 8) *)

  (* ==================================================================================
     Outputs (out_data[k] of the Verilog)
     ================================================================================== *)
  let link = o.pin_out.(1)            (* out_data[1]:  pin_out[1]: the transmitter's input 26 *)
  and count2_dec = o.count2_dec       (* out_data[10]: OUT_COUNT2_DEC *)
  and sema_set = o.sema_set in        (* out_data[19]: OUT_SEMA_SET *)

  (* other out_data bits unused by this chroma; cond_out[0] and cond_out[1]
     stay 0 *)
  { name = "chroma_spw_fct_stub"
  ; states = (module States)
  ; ctrl_reg = Tinyqv.Cfg0.(to_int default)                 (* ctrl_reg = 32'h0: every CFG0 field at its default *)

  (* ==================================================================================
     PINMUX = {7{PIN_OFF}}: this chroma leaves every uo_out pin alone
     ================================================================================== *)
  ; pinmux_reg = Tinyqv.Pinmux.to_int []
  ; default_next = Idle                                     (* no default arm: the undefined rows go to Idle *)

  (* ==================================================================================
     the defaults before the case: link = 1'b1 (held up in every state),
     count2_dec = 0, sema_set = 0, cond_out[1:0] = 0
     ================================================================================== *)
  ; globals = [ set link ]
  ; body = (function
      (* ==================================================================================
         IDLE: wait for the host_in[0] toggle.
         ================================================================================== *)
      | Idle ->
        (* if (host0 != in_prev0) -> STATE_SET *)
        when_ (host0 ^: in_prev0) [ next Set ]

      (* ==================================================================================
         SET: one semaphore set per count2 step, or back to Idle.
         ================================================================================== *)
      | Set ->
        (* if (more): one semaphore set, one count2 step, then the gap *)
        if_ more [ set sema_set; set count2_dec; next Gap ]
        (* else if (!more) -> STATE_IDLE *)
        @@ when_ ~:more [ next Idle ]

      (* ==================================================================================
         GAP: the clock between two semaphore sets.
         ================================================================================== *)
      | Gap ->
        (* next_state = STATE_SET *)
        [ next Set ])
  }

let () =
  let argv = Sys.argv in
  let cfg = if Array.length argv > 1 then argv.(1) else "tinyqv32.cfg" in
  let dir = if Array.length argv > 2 then argv.(2) else "." in
  Prism_chroma.run ~cfg ~dir ~source:"spw_fct_stub.ml" chroma
