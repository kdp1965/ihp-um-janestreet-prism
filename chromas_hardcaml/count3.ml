(* ==================================================================================
   PRISM count2 / count3 command Chroma (test of the count2 command
   encoding and the per-shard count3, 2026-09-27)

   count2 takes its commands on two outputs: OUT_COUNT2_INC alone = + 1,
   OUT_COUNT2_DEC alone = - 1, both = clear.  count3 counts up only; its
   command is {pin_out[3] (with CFG0[12]), OUT_COUNT3}: 01 = + 1, 10 = clear,
   11 = limit <= comm, and input 29 (slot default) is count3 >= limit.

   The host queues command bytes in this shard's FIFO (TX mode); the FSM
   pops one at a time and decodes its low three bits through input slots
   16-18 (comm[0..2]: CFG2 = 0x765):
     0  count2 + 1
     1  count2 - 1
     2  count2 clear
     3  count3 + 1
     4  count3 clear
     5  count3 limit <= comm (the whole command byte is the limit)
     6  PRELOAD + 1 clocks that decrement count2 in every clock (a sampler
        count2 + 1 in the same clock cancels one of them)
     7  host interrupt
   uo_out[1] shows input 29 in every state; uo_out[2] shows pin_out[3],
   which is a plain pin again without CFG0[12].

     IDLE: if (!fifo_empty) pop            -> D
     D:    comm[2] ? D1 : D0
     D0:   comm[1] ? D01 : D00             D1:  comm[1] ? D11 : D10
     D00:  comm[0] ? count2 - 1 : + 1      D10: comm[0] ? count3 limit : clear
     D01:  comm[0] ? count3 + 1 : count2 clear
     D11:  comm[0] ? interrupt : load count1 -> WIN
     WIN:  count2 - 1 every clock until count1 reaches 0

   The Hardcaml rendering of chromas/chroma_count3.v (9 states).  The
   Verilog spells every decode as `if (opk) ... else if (!opk) ...` so that
   no bare else compiles to an INC transition; here that is `if_ opk [...]
   [...]`, two explicit legs, which the compiler lays out as two trees the
   same way.
   ================================================================================== *)
open Hardcaml
open Prism_chroma
open Dsl

(* ==================================================================================
   States (explicit `else if` everywhere: no INC transitions); the
   declaration order is the state numbering, the same as the Verilog
   localparams STATE_IDLE = 0 ... STATE_WIN = 8
   ================================================================================== *)
module States = struct
  type t =
    | Idle      (* STATE_IDLE 0: if (!fifo_empty) pop -> D *)
    | D         (* STATE_D    1: comm[2] ? D1 : D0 *)
    | D0        (* STATE_D0   2: comm[1] ? D01 : D00 *)
    | D00       (* STATE_D00  3: comm[0] ? count2 - 1 : + 1 *)
    | D01       (* STATE_D01  4: comm[0] ? count3 + 1 : count2 clear *)
    | D1        (* STATE_D1   5: comm[1] ? D11 : D10 *)
    | D10       (* STATE_D10  6: comm[0] ? count3 limit : clear *)
    | D11       (* STATE_D11  7: comm[0] ? interrupt : load count1 -> WIN *)
    | Win       (* STATE_WIN  8: count2 - 1 every clock until count1 reaches 0 *)
  [@@deriving sexp_of, compare, enumerate]
end

let chroma =
  let open Signal in
  let open States in
  let i = Tinyqv.inputs () and o = Tinyqv.outputs in

  (* ==================================================================================
     Inputs
     ================================================================================== *)
  let count1_zero = i.count1_term     (* in_data[10] *)
  and op0 = i.slot.(0)                (* in_data[16]: slot: comm[0] *)
  and op1 = i.slot.(1)                (* in_data[17]: slot: comm[1] *)
  and op2 = i.slot.(2)                (* in_data[18]: slot: comm[2] *)
  and fifo_empty = i.fifo_e           (* in_data[20] *)
  and count3_ge = i.slot_hi.(1) in    (* in_data[29]: slot default: count3 >= limit *)

  (* ==================================================================================
     Outputs
     (the other out_data bits are unused by this chroma; cond_out[1] stays 0)
     ================================================================================== *)
  let count3_hi = o.pin_out.(3)       (* out_data[3]:  pin_out[3]: count3 command bit 1 (CFG0[12]) *)
  and fifo_op = o.fifo_op             (* out_data[5]:  OUT_FIFO_WR_RD: pop the next command into comm *)
  and count1_dec = o.count1_step      (* out_data[6]:  OUT_COUNT1_INC_DEC *)
  and count1_load = o.count1_load     (* out_data[7]:  OUT_COUNT1_CLEAR_LOAD *)
  and count2_inc = o.count2_inc       (* out_data[9]:  OUT_COUNT2_INC (with dec: clear) *)
  and count2_dec = o.count2_dec       (* out_data[10]: OUT_COUNT2_DEC *)
  and count3_lo = o.count3            (* out_data[11]: OUT_COUNT3: count3 command bit 0 *)
  and host_irq = o.host_irq           (* out_data[14]: OUT_HOST_INTERRUPT *)
  and count3_ge_pin = o.cond_out0 in  (* cond_out[0]: uo_out[1] = count3 >= limit, in every state *)

  (* ==================================================================================
     CFG0: the FIFO in TX mode (bit 23: the host writes, OUT_FIFO_WR_RD pops
     into comm) and count3_en (bit 12: pin_out[3] is count3's command bit)
       CTRL = 32'h0080_1000
     ================================================================================== *)
  let ctrl =
    Tinyqv.Cfg0.{ default with
                  count3_en = true                (* bit 12: pin_out[3] is count3's command bit *)
                ; fifo_dir = Tx }                 (* bit 23: the host writes, OUT_FIFO_WR_RD pops into comm *)
  in
  { name = "chroma_count3"
  ; states = (module States)
  ; ctrl_reg = Tinyqv.Cfg0.to_int ctrl

  (* ==================================================================================
     uo_out[7:1] sources, 3 bits per pin: pin_out[k], cond_out[k], the
     shifter's output bit, or 7 = this chroma leaves the pin alone
     ================================================================================== *)
  ; pinmux_reg = Tinyqv.Pinmux.to_int [ 1, Cond_out 0                 (* UO1_SRC = PIN_COND0: count3 >= limit *)
                                      ; 2, Pin_out 3 ]                (* UO2_SRC = PIN_OUT3: count3's command bit (a pin without CFG0[12]) *)
                                                                      (* UO3..UO7 = PIN_OFF *)
  ; default_next = Idle                                               (* default: next_state = STATE_IDLE *)

  (* ==================================================================================
     the defaults before the case: every output 0, except that
     cond_out[0] follows count3_ge: uo_out[1] = count3 >= limit, in every state
     ================================================================================== *)
  ; globals = [ count3_ge_pin <-- count3_ge ]

  (* Next state and outputs *)
  ; body = (function
      (* ==================================================================================
         IDLE: if (!fifo_empty) pop the next command into comm -> D.
         ================================================================================== *)
      | Idle ->
        when_ ~:fifo_empty [ set fifo_op; next D ]

      (* ==================================================================================
         D: comm[2] ? D1 : D0.
         ================================================================================== *)
      | D ->
        if_ op2 [ next D1 ]
          [ next D0 ]                                                 (* else if (!op2) *)

      (* ==================================================================================
         D0: comm[1] ? D01 : D00.
         ================================================================================== *)
      | D0 ->
        if_ op1 [ next D01 ]
          [ next D00 ]                                                (* else if (!op1) *)

      (* ==================================================================================
         D00: 0: count2 + 1, 1: count2 - 1
         ================================================================================== *)
      | D00 ->
        if_ op0 [ set count2_dec; next Idle ]
          [ set count2_inc; next Idle ]                               (* else if (!op0) *)

      (* ==================================================================================
         D01: 2: count2 clear, 3: count3 + 1
         ================================================================================== *)
      | D01 ->
        if_ op0 [ set count3_lo; next Idle ]
          [ set count2_inc; set count2_dec; next Idle ]               (* else if (!op0) *)

      (* ==================================================================================
         D1: comm[1] ? D11 : D10.
         ================================================================================== *)
      | D1 ->
        if_ op1 [ next D11 ]
          [ next D10 ]                                                (* else if (!op1) *)

      (* ==================================================================================
         D10: 4: count3 clear, 5: count3 limit <= comm
         ================================================================================== *)
      | D10 ->
        if_ op0 [ set count3_hi; set count3_lo; next Idle ]
          [ set count3_hi; next Idle ]                                (* else if (!op0) *)

      (* ==================================================================================
         D11: 6: the count2 window, 7: interrupt
         ================================================================================== *)
      | D11 ->
        if_ op0 [ set host_irq; next Idle ]
          [ set count1_load; next Win ]                               (* else if (!op0) *)

      (* ==================================================================================
         WIN: PRELOAD + 1 clocks, count2 - 1 in each
         ================================================================================== *)
      | Win ->
        [ set count2_dec; set count1_dec ]
        @ when_ count1_zero [ next Idle ])
  }

let () =
  let argv = Sys.argv in
  let cfg = if Array.length argv > 1 then argv.(1) else "tinyqv32.cfg" in
  let dir = if Array.length argv > 2 then argv.(2) else "." in
  Prism_chroma.run ~cfg ~dir ~source:"count3.ml" chroma
