(* ==================================================================================
   PRISM FIFO loopback Chroma

   Exercises the unfractured two-FIFO mode: shard 0 owns its own FIFO (A)
   and shard 1's (B).  With A configured RX (host reads) and B configured
   TX (host writes, through the shard 1 window), the FSM moves every byte
   the host pushes into B across to A, counting them in count2:

     IDLE:  wait for B not empty (input 26) and A not full (input 21)
     POP:   OUT_FIFO_WR_RD with OUT_FIFO_PUSH_POP = 1 -> pop B into comm
     PUSH:  OUT_FIFO_WR_RD with OUT_FIFO_PUSH_POP = 0 -> push comm into A

   Host side: write CFG0 of shard 1 (0x180) with fifo_dir = TX, push bytes
   at 0x1A0, read them back at 0x120; count2 (0x110) counts the bytes.
   No pins are driven.

   ctrl_reg = CFG0 for this chroma (all defaults: FIFO A is RX).

   The Hardcaml rendering of chromas/chroma_fifo_loop.v (3 states).
   ================================================================================== *)
open Hardcaml
open Prism_chroma
open Dsl

(* ==================================================================================
   States (the order is the state numbering, the Verilog localparams)
   ================================================================================== *)
module States = struct
  type t =
    | Idle      (* STATE_IDLE = 2'h0: wait for B not empty and A not full *)
    | Pop       (* STATE_POP  = 2'h1: pop B into comm *)
    | Push      (* STATE_PUSH = 2'h2: push comm into A *)
  [@@deriving sexp_of, compare, enumerate]
end

let chroma =
  let open Signal in
  let open States in
  let i = Tinyqv.inputs () and o = Tinyqv.outputs in

  (* ==================================================================================
     Inputs (in_data[k] of the Verilog)
     ================================================================================== *)
  let fifo_a_full = i.fifo_f          (* in_data[21]: own FIFO flag slot F (default full) *)
  and fifo_b_empty = i.fifo_b_e in    (* in_data[26]: FIFO B flag slot E (default empty) *)

  (* ==================================================================================
     Outputs (out_data[k] of the Verilog)
     ================================================================================== *)
  let fifo_op = o.fifo_op             (* out_data[5]:  OUT_FIFO_WR_RD *)
  and count2_inc = o.count2_inc       (* out_data[9]:  OUT_COUNT2_INC *)
  and push_pop = o.sema_clear in      (* out_data[15]: OUT_FIFO_PUSH_POP (unfractured: 1 = the TX FIFO) *)

  (* other out_data bits unused by this chroma; cond_out[0] and cond_out[1]
     stay 0 *)
  { name = "chroma_fifo_loop"
  ; states = (module States)
  ; ctrl_reg = Tinyqv.Cfg0.(to_int default)                 (* ctrl_reg = 32'h0: all defaults, FIFO A is RX *)

  (* ==================================================================================
     uo_out[7:1] sources, 3 bits per pin: pin_out[k], cond_out[k], the
     shifter's output bit, or 7 = this chroma leaves the pin alone:
     UO1_SRC .. UO7_SRC = PIN_OFF
     ================================================================================== *)
  ; pinmux_reg = Tinyqv.Pinmux.to_int []
  ; default_next = Idle                                     (* default: next_state = STATE_IDLE *)

  (* ==================================================================================
     the defaults before the case: fifo_op = 0, count2_inc = 0,
     push_pop = 0, cond_out[1:0] = 0
     ================================================================================== *)
  ; globals = []

  (* Next state and outputs *)
  ; body = (function
      (* ==================================================================================
         IDLE: wait for B not empty and A not full.
         ================================================================================== *)
      | Idle ->
        (* if (!fifo_b_empty && !fifo_a_full) -> STATE_POP *)
        when_ (~:fifo_b_empty &: ~:fifo_a_full) [ next Pop ]

      (* ==================================================================================
         POP: pop B into comm (OUT_FIFO_WR_RD with OUT_FIFO_PUSH_POP = 1).
         ================================================================================== *)
      | Pop ->
        [ set fifo_op                                         (* pop B into comm *)
        ; set push_pop
        ; next Push ]

      (* ==================================================================================
         PUSH: push comm into A (OUT_FIFO_WR_RD with OUT_FIFO_PUSH_POP = 0),
         counted in count2.
         ================================================================================== *)
      | Push ->
        [ set fifo_op                                         (* push comm into A *)
        ; set count2_inc
        ; next Idle ])
  }

let () =
  let argv = Sys.argv in
  let cfg = if Array.length argv > 1 then argv.(1) else "tinyqv32.cfg" in
  let dir = if Array.length argv > 2 then argv.(2) else "." in
  Prism_chroma.run ~cfg ~dir ~source:"fifo_loop.ml" chroma
