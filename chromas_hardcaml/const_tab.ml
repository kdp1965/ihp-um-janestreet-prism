(* ==================================================================================
   PRISM constant-table Chroma

   Exercises CONST_TAB (+0x4C): the shard's 16x8 latch FIFO as addressable
   constants.  When host_in[0] goes high the FSM performs six comm loads,
   each with a different index mode in {OUT_K_SEL1, OUT_K_SEL0}, and pushes
   each loaded byte into its FIFO (the SRAM FIFO, RX: the host reads the
   bytes back; the latch FIFO is the table):

     L0: clear   L1: + 1   L1B: + 1   L2: + add_to_idx   L3: = / + idx_load   L1C: + 1

   then waits for host_in[0] to go low again.  count2 counts the pushes.
   Without CONST_TAB enabled the same loads take preload[7:0] or, with
   CFG0 comm_load_k, K[{OUT_K_SEL1, OUT_K_SEL0}].  No pins are driven.

   The Hardcaml rendering of chromas/chroma_const_tab.v (14 states).  The
   L / P pairs are unconditional moves (no legs), so none of them is an
   inc: every row is a plain jump to the next one.
   ================================================================================== *)
open Hardcaml
open Prism_chroma
open Dsl

(* ==================================================================================
   States (the order is the state numbering: Idle = 0 ... Wait = 13, the
   Verilog localparams STATE_IDLE 4'h0 .. STATE_WAIT 4'hD)
   ================================================================================== *)
module States = struct
  type t =
    | Idle      (* STATE_IDLE 4'h0: wait for host_in[0] *)
    | L0        (* STATE_L0   4'h1: clear the index *)
    | P0        (* STATE_P0   4'h2: push the loaded byte *)
    | L1        (* STATE_L1   4'h3: + 1 *)
    | P1        (* STATE_P1   4'h4: push *)
    | L1b       (* STATE_L1B  4'h5: + 1 *)
    | P1b       (* STATE_P1B  4'h6: push *)
    | L2        (* STATE_L2   4'h7: + add_to_idx *)
    | P2        (* STATE_P2   4'h8: push *)
    | L3        (* STATE_L3   4'h9: = idx_load (or + idx_load) *)
    | P3        (* STATE_P3   4'hA: push *)
    | L1c       (* STATE_L1C  4'hB: + 1 *)
    | P1c       (* STATE_P1C  4'hC: push *)
    | Wait      (* STATE_WAIT 4'hD: wait for host_in[0] to go low again *)
  [@@deriving sexp_of, compare, enumerate]
end

let chroma =
  let open Signal in
  let open States in
  let i = Tinyqv.inputs () and o = Tinyqv.outputs in

  (* ==================================================================================
     Inputs
     ================================================================================== *)
  let host0 = i.host_in0 in           (* in_data[8]: host_in[0] *)

  (* ==================================================================================
     Outputs
     (the other out_data bits are unused by this chroma; cond_out[1:0] = 0)
     ================================================================================== *)
  let fifo_op = o.fifo_op             (* out_data[5]:  OUT_FIFO_WR_RD *)
  and count2_inc = o.count2_inc       (* out_data[9]:  OUT_COUNT2_INC *)
  and comm_load = o.comm_load         (* out_data[16]: OUT_COMM_LOAD *)
  and ksel0 = o.k_sel0                (* out_data[18]: OUT_K_SEL0: index mode bit 0 *)
  and ksel1 = o.k_sel1 in             (* out_data[20]: OUT_K_SEL1: index mode bit 1 *)

  (* ==================================================================================
     CTRL = 32'h80000000: CFG_FIFO_SRAM (fifo_dir = RX)
     ================================================================================== *)
  let ctrl =
    Tinyqv.Cfg0.{ default with
                  fifo_sram = true                (* CFG_FIFO_SRAM: the SRAM FIFO is the chroma's FIFO *)
                ; fifo_dir = Rx }                 (* RX: the FSM pushes, the host reads the bytes back *)
  in
  { name = "chroma_const_tab"
  ; states = (module States)
  ; ctrl_reg = Tinyqv.Cfg0.to_int ctrl
  ; pinmux_reg = Tinyqv.Pinmux.to_int []                           (* PINMUX = {7 x PIN_OFF}: no pins are driven *)
  ; default_next = Idle                                            (* default: next_state = STATE_IDLE *)
  ; globals = []                                                   (* every output defaults to 0 *)
  ; body = (function
      (* ==================================================================================
         IDLE: wait for host_in[0].
         ================================================================================== *)
      | Idle ->
        when_ host0 [ next L0 ]

      (* ==================================================================================
         L0: clear the index
         ================================================================================== *)
      | L0 ->
        [ set comm_load; next P0 ]

      (* ==================================================================================
         P0: push the loaded byte.
         ================================================================================== *)
      | P0 ->
        [ set fifo_op; set count2_inc; next L1 ]

      (* ==================================================================================
         L1: + 1
         ================================================================================== *)
      | L1 ->
        [ set comm_load; set ksel0; next P1 ]

      (* ==================================================================================
         P1: push.
         ================================================================================== *)
      | P1 ->
        [ set fifo_op; set count2_inc; next L1b ]

      (* ==================================================================================
         L1B: + 1
         ================================================================================== *)
      | L1b ->
        [ set comm_load; set ksel0; next P1b ]

      (* ==================================================================================
         P1B: push.
         ================================================================================== *)
      | P1b ->
        [ set fifo_op; set count2_inc; next L2 ]

      (* ==================================================================================
         L2: + add_to_idx
         ================================================================================== *)
      | L2 ->
        [ set comm_load; set ksel1; next P2 ]

      (* ==================================================================================
         P2: push.
         ================================================================================== *)
      | P2 ->
        [ set fifo_op; set count2_inc; next L3 ]

      (* ==================================================================================
         L3: = idx_load (or + idx_load)
         ================================================================================== *)
      | L3 ->
        [ set comm_load; set ksel0; set ksel1; next P3 ]

      (* ==================================================================================
         P3: push.
         ================================================================================== *)
      | P3 ->
        [ set fifo_op; set count2_inc; next L1c ]

      (* ==================================================================================
         L1C: + 1
         ================================================================================== *)
      | L1c ->
        [ set comm_load; set ksel0; next P1c ]

      (* ==================================================================================
         P1C: push.
         ================================================================================== *)
      | P1c ->
        [ set fifo_op; set count2_inc; next Wait ]

      (* ==================================================================================
         WAIT: wait for host_in[0] to go low again.
         ================================================================================== *)
      | Wait ->
        when_ ~:host0 [ next Idle ])
  }

let () =
  let argv = Sys.argv in
  let cfg = if Array.length argv > 1 then argv.(1) else "tinyqv32.cfg" in
  let dir = if Array.length argv > 2 then argv.(2) else "." in
  Prism_chroma.run ~cfg ~dir ~source:"const_tab.ml" chroma
