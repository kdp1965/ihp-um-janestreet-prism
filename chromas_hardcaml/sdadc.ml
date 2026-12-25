(* ==================================================================================
   PRISM sigma-delta ADC Chroma (first order, external RC integrator)

   The microcontroller sigma-delta trick on one input and one output pin:

                  R1                 node
     Vin  o------/\/\/\-----+----------+--------> ui_in[2]  (comparator:
                            |          |           the pin's own input
                  R2        |         === C        threshold, or an
     uo_out[1] o--/\/\/\----+          |           external comparator
     (feedback = !comp)                #           against Vdd / 2)

   Every clock the FSM reads the comparator bit (comp = node above the
   threshold) and drives the feedback pin with its complement, so the loop
   holds the RC node at the threshold: the mean of the feedback is
   Vth - (Vin - Vth) R2 / R1, and with R1 = R2 and Vth = Vdd / 2 the
   fraction of clocks with comp = 1 is Vin / Vdd.  Each comp = 1 steps
   count1 (32 bits, counting up, natural wrap), a free-running total of
   the ones.  Timer 2 (PRELOAD2 = N - 1) ticks every N clocks and marks the
   conversion window: on the tick the FSM raises the host interrupt, and the
   host reads COUNT1 and differences it against the previous reading: the
   difference is the count of ones in the window, a linear measure of
   Vin with N - 1 as full scale (the tick clock itself is not counted).
   Sample rate = clk / N; resolution ~ log2(N) bits, so at 60 MHz N = 1024
   gives 58.6 kS/s at 10 bits and N = 65536 915 S/s at 16 bits.  The host's
   subtraction is modulo 2^32 (the total wraps after 2^32 ones, 71 s of a
   full-scale input), and a late read merges two windows without losing a
   count, which a counter that the FSM clears could not offer: there is no
   path from a counter into comm, so the result cannot be pushed into the
   FIFO (see docs/notes/chroma_sigma_delta_notes.md).

     PRISM_SIGNAL    TT Pin        Function
     ============    ===========   ======================
     prism_in[2]     ui_in[2]      comparator (RC node above threshold)
     cond_out[0]     uo_out[1]     feedback, the complement of the comparator

     SAMPLE:  cond_out[0] = !comp (in every state)
              if (tick) -> IRQ  else if (comp) count1 + 1
     IRQ:     host interrupt; if (comp) count1 + 1; -> SAMPLE

   Host: PRELOAD2 = N - 1 (the window, free-running); CFG0 as the chroma
   sets it (count1 32-bit, counting up, natural wrap); on each interrupt
   read COUNT1 (shard window +0x0C), result = (COUNT1 - previous) mod 2^32.

   The Hardcaml rendering of chromas/chroma_sdadc.v (2 states).  The
   feedback is simply `feedback <-- ~:comp` as a global: a conditional
   output is a LUT of the inputs, so the Verilog "default then if" idiom
   is not needed.
   ================================================================================== *)
open Hardcaml
open Prism_chroma
open Dsl

(* ==================================================================================
   States (the order is the state numbering, the Verilog localparams)
   ================================================================================== *)
module States = struct
  type t =
    | Sample    (* STATE_SAMPLE = 1'h0: count the ones until the window's tick *)
    | Irq       (* STATE_IRQ    = 1'h1: the host interrupt (this clock's one still counted) *)
  [@@deriving sexp_of, compare, enumerate]
end

let chroma =
  let open Signal in
  let open States in
  let i = Tinyqv.inputs () and o = Tinyqv.outputs in

  (* ==================================================================================
     Inputs (in_data[k] of the Verilog)
     ================================================================================== *)
  let comp = i.pin_in.(2)             (* in_data[2]:  the comparator *)
  and tick = i.slot_hi.(0) in         (* in_data[28]: timer 2: the window *)

  (* ==================================================================================
     Outputs (out_data[k] / cond_out[k] of the Verilog)
     (the other out_data bits are unused by this chroma; cond_out[1] stays 0)
     ================================================================================== *)
  let count1_inc = o.count1_step      (* out_data[6]:  OUT_COUNT1_INC_DEC: one more one *)
  and host_irq = o.host_irq           (* out_data[14]: OUT_HOST_INTERRUPT *)
  and feedback = o.cond_out0 in       (* cond_out[0]: uo_out[1] = the feedback, !comp, in every state *)

  (* ==================================================================================
     CFG0: count1 is a 32-bit counter (bit 11) counting up (bit 14) with the
     natural wrap (bit 15 clear); nothing else is used
     (CTRL = 32'h0000_4800)
     ================================================================================== *)
  let ctrl =
    Tinyqv.Cfg0.{ default with
                  count32 = true                            (* bit 11: count1 is the 32-bit counter *)
                ; count_up = true }                         (* bit 14: counting up; wrap_preload (bit 15) clear = the natural wrap *)
  in
  { name = "chroma_sdadc"
  ; states = (module States)
  ; ctrl_reg = Tinyqv.Cfg0.to_int ctrl

  (* ==================================================================================
     uo_out[7:1] sources, 3 bits per pin: pin_out[k], cond_out[k], the
     shifter's output bit, or 7 = this chroma leaves the pin alone
     ================================================================================== *)
  ; pinmux_reg = Tinyqv.Pinmux.to_int [ 1, Cond_out 0 ]    (* UO1_SRC = PIN_COND0: the feedback bit; UO2..UO7 = PIN_OFF *)
  ; default_next = Sample                                   (* default: next_state = STATE_SAMPLE *)

  (* ==================================================================================
     the defaults before the case: count1_inc = 0, host_irq = 0,
     cond_out[0] = !comp (uo_out[1] = the feedback, in every state),
     cond_out[1] = 0
     ================================================================================== *)
  ; globals = [ feedback <-- ~:comp ]

  (* Next state and outputs *)
  ; body = (function
      (* ==================================================================================
         SAMPLE: count the ones until the window's tick.
         ================================================================================== *)
      | Sample ->
        (* if (tick) -> STATE_IRQ *)
        if_ tick [ next Irq ]
        (* else if (comp) count1_inc = 1 *)
        @@ when_ comp [ set count1_inc ]

      (* ==================================================================================
         IRQ: the host interrupt (this clock's one still counted).
         ================================================================================== *)
      | Irq ->
        [ set host_irq ]
        @ if_ comp [ set count1_inc; next Sample ]                (* this clock's one is counted too *)
            [ next Sample ])
  }

let () =
  let argv = Sys.argv in
  let cfg = if Array.length argv > 1 then argv.(1) else "tinyqv32.cfg" in
  let dir = if Array.length argv > 2 then argv.(2) else "." in
  Prism_chroma.run ~cfg ~dir ~source:"sdadc.ml" chroma
