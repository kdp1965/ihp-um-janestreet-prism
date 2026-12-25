(* ==================================================================================
   PRISM PIO-style multi-bit shift Chroma

   Exercises the multi-bit comm shift (CFG0[2], section 4r): every
   OUT_SHIFT moves {OUT_K_SEL1, OUT_K_SEL0} + 1 bits through comm.  Both
   modes start on a trigger edge of ui_in[0] (channel 0, e.g. a SPI chip
   select), rising with host_in[0] = 0 or falling with host_in[0] = 1,
   detected by the in_prev[0] edge capture; host_in[1] picks the mode.

     host_in[1] = 0: 4-channel logic analyser.  The edge-clocked sampler
       (host-configured: input 4 = the sample clock, shift + count2) takes
       ui_in[3:0] four bits at a time, MSB first, so two samples make a
       byte; after two edges (COMPARE = 2) the FSM pushes comm into FIFO A.
       The capture runs from the trigger until FIFO A is full (16 bytes,
       or 2 KB with the SRAM FIFO), raises the host interrupt and re-arms.
     host_in[1] = 1: 2-lane waveform generator.  From the trigger, each
       byte popped from FIFO B is played as four bit pairs, one per count1
       period: uo_out[1] and uo_out[2] show comm[7] and comm[6] through
       COMM_PINS, and a 2-bit shift brings the next pair up.  comm_load_one
       makes the pop count as the first pair, so shift_term marks the last
       one.  When FIFO B is empty the FSM interrupts and re-arms.

     PRISM_SIGNAL    TT Pin        Function
     ============    ===========   ======================
     prism_in[0]     ui_in[0]      trigger (and logic analyser channel 0)
     prism_in[3:0]   ui_in[3:0]    logic analyser channels
     prism_in[4]     ui_in[4]      sample clock (sampler source)
     shift lane      uo_out[1]     waveform lane 1 (comm[7])
     shift lane      uo_out[2]     waveform lane 0 (comm[6])

   Host: CFG3 = sampler on input 4, rising, shift + count2; COMPARE = 2;
   COMM_PINS = uo_out[1] <- bit 7, uo_out[2] <- bit 6; PRELOAD = the pair
   period - 1; FIFO B (shard 1's window) TX; host_in = {mode, falling}.

   The Hardcaml rendering of chromas/chroma_pio.v (5 states).  TRIG's
   second leg is spelled `else if (!host1)` in the Verilog so that it is
   not compiled to INC (LA_WAIT would loop back to TRIG); here `if_ host1
   [...] [...]` has two explicit legs, which fit the two trees, so the
   compiler does not reach for inc either.  WG_POP's bare else goes to
   IDLE, not to the next declared state: a plain move.
   ================================================================================== *)
open Hardcaml
open Prism_chroma
open Dsl

(* ==================================================================================
   States (the declaration order is the numbering, the same as the
   Verilog localparams STATE_IDLE = 0 ... STATE_WG_OUT = 4)
   ================================================================================== *)
module States = struct
  type t =
    | Idle      (* STATE_IDLE    0: track ui_in[0]; the selected edge triggers *)
    | Trig      (* STATE_TRIG    1: triggered: analyser or generator *)
    | La_wait   (* STATE_LA_WAIT 2: sampler shifts 4 bits per edge; 2 edges -> push *)
    | Wg_pop    (* STATE_WG_POP  3: next byte from FIFO B *)
    | Wg_out    (* STATE_WG_OUT  4: a pair per count1 period, 2-bit shifts *)
  [@@deriving sexp_of, compare, enumerate]
end

let chroma =
  let open Signal in
  let open States in
  let i = Tinyqv.inputs () and o = Tinyqv.outputs in

  (* ==================================================================================
     Inputs
     ================================================================================== *)
  let trig = i.pin_in.(0)             (* in_data[0]:  trigger input (channel 0) *)
  and host0 = i.host_in0              (* in_data[8]:  trigger edge: 0 = rising, 1 = falling *)
  and host1 = i.host_in1              (* in_data[9]:  0 = logic analyser, 1 = waveform generator *)
  and count1_zero = i.count1_term     (* in_data[10] *)
  and count2_cmp = i.count2_cmp       (* in_data[11]: 2 sample edges *)
  and shift_zero = i.shift_term       (* in_data[14]: shift count back at 0: the last pair *)
  and in_prev0 = i.slot.(0)           (* in_data[16]: ui_in[0] as last captured *)
  and fifo_a_full = i.fifo_f          (* in_data[21]: capture buffer full *)
  and fifo_b_empty = i.fifo_b_e in    (* in_data[26] *)

  (* ==================================================================================
     Outputs
     (the other out_data bits are unused by this chroma; cond_out[1:0] stay 0)
     ================================================================================== *)
  let fifo_op = o.fifo_op             (* out_data[5]:  OUT_FIFO_WR_RD *)
  and count1_dec = o.count1_step      (* out_data[6] *)
  and count1_load = o.count1_load     (* out_data[7] *)
  and shift_en = o.shift              (* out_data[8] *)
  and count2_inc = o.count2_inc       (* out_data[9]:  OUT_COUNT2_INC *)
  and count2_dec = o.count2_dec       (* out_data[10]: OUT_COUNT2_DEC (with inc: clear count2) *)
  and host_irq = o.host_irq           (* out_data[14] *)
  and push_pop = o.sema_clear         (* out_data[15]: OUT_FIFO_PUSH_POP: 1 = FIFO B *)
  and ksel0 = o.k_sel0                (* out_data[18]: OUT_K_SEL0 / bits per shift - 1, bit 0 *)
  and ksel1 = o.k_sel1 in             (* out_data[20]: OUT_K_SEL1 / bits per shift - 1, bit 1 *)

  (* ==================================================================================
     Configuration (CFG0); the Verilog localparams that are 0 stay at the
     record's defaults:
       SHIFT_IN_SEL  0   pins 0..3 are the four shift inputs
       CLR_NOT_LOAD 0, LATCH_IN_OUT 0
       SHIFT_DIR     0   MSB first
       SHIFT_24_EN 0, COUNT32 0
       COUNT3_EN     0   pin_out[3] is count3's second command bit (was the count2 decrement enable)
       LATCH2 0, COUNT_UP 0, WRAP_PRELOAD 0, SHIFT_LOAD_ONE 0, IN_SYNC_SEL 0,
       CRC_MODE 0, CRC_REFLECT 0
       FIFO_DIR_TX   0   FIFO A is RX (the samples)
       SEMA_SET_WINS 0, CRC_INIT_ONES 0, CRC_XOR_OUT 0, CRC_SRC_OUT 0,
       SHIFT_IN_COND 0, FLAG_LATCH 0, COMM_LOAD_K 0, FIFO_SRAM 0
     ================================================================================== *)
  let ctrl =
    Tinyqv.Cfg0.{ default with
                  mshift_en = true                (* MSHIFT_EN: multi-bit comm shift *)
                ; shift_en = true                 (* SHIFT_EN *)
                ; comm_load_one = true }          (* COMM_LOAD_ONE: a pop counts as the first pair *)
  in
  { name = "chroma_pio"
  ; states = (module States)
  ; ctrl_reg = Tinyqv.Cfg0.to_int ctrl
  ; pinmux_reg = Tinyqv.Pinmux.to_int [ 1, Shift_bit                (* UO1_SRC = PIN_SHIFT: lane: comm bit per COMM_PINS *)
                                      ; 2, Shift_bit ]              (* UO2_SRC = PIN_SHIFT; UO3..UO7 = PIN_OFF *)
  ; default_next = Idle                                             (* default: next_state = STATE_IDLE *)
  ; globals = []                                                    (* every output 0 before the case *)

  (* Next state and outputs *)
  ; body = (function
      (* ==================================================================================
         IDLE (armed): ui_in[0] tracked through in_prev0; the edge in the
         direction host_in[0] names (0 rising, 1 falling) triggers.
         ================================================================================== *)
      | Idle ->
        if_ ((trig ^: in_prev0) &: (trig ^: host0)) [ next Trig ]
        @@ when_ (trig ^: in_prev0) [ next Idle ]                       (* re-capture in_prev0 *)

      (* ==================================================================================
         TRIG: triggered: analyser or generator.
         ================================================================================== *)
      | Trig ->
        if_ host1 [ next Wg_pop ]
          [ set count2_inc                                          (* else if (!host1): explicit: an `else` to the next state would compile *)
          ; set count2_dec                                          (* to INC and make LA_WAIT loop back here; samples counted from here, *)
          ; next La_wait ]                                          (* inc + dec = clear count2 *)

      (* ==================================================================================
         LA_WAIT: the logic analyser: the sampler shifts 4 bits per sample edge;
         2 edges -> push, until the capture FIFO is full.
         ================================================================================== *)
      | La_wait ->
        [ set ksel0                                                 (* 4 bits per shift *)
        ; set ksel1 ]
        @ if_ fifo_a_full
            [ set host_irq                                          (* capture complete; re-arm *)
            ; next Idle ]
        @@ when_ count2_cmp
             [ set fifo_op                                          (* two samples: push the byte *)
             ; set count2_inc
             ; set count2_dec                                       (* inc + dec = clear count2 *)
             ; next La_wait ]

      (* ==================================================================================
         WG_POP: the waveform generator: next byte from FIFO B (2 bits per pair,
         until FIFO B is empty).
         ================================================================================== *)
      | Wg_pop ->
        [ set ksel0 ]                                               (* the pop counts one pair *)
        @ if_ ~:fifo_b_empty
            [ set fifo_op; set push_pop; set count1_load; next Wg_out ]
            [ set host_irq                                          (* played out; re-arm *)
            ; next Idle ]

      (* ==================================================================================
         WG_OUT: a pair per count1 period, 2-bit shifts.
         ================================================================================== *)
      | Wg_out ->
        [ set ksel0; set count1_dec ]
        @ if_ (count1_zero &: shift_zero)                               (* the last pair has been shown *)
            [ next Wg_pop ]
        @@ when_ count1_zero
             [ set shift_en                                         (* next pair *)
             ; set count1_load
             ; next Wg_out ])
  }

let () =
  let argv = Sys.argv in
  let cfg = if Array.length argv > 1 then argv.(1) else "tinyqv32.cfg" in
  let dir = if Array.length argv > 2 then argv.(2) else "." in
  Prism_chroma.run ~cfg ~dir ~source:"pio.ml" chroma
