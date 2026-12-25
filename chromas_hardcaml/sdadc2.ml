(* ==================================================================================
   PRISM sigma-delta ADC Chroma, v2: the window count into the FIFO
   (on the 2026-12-23 counter paths, section 4b.14)

   The microcontroller sigma-delta trick on one input and one output pin:

                  R1                 node
     Vin  o------/\/\/\-----+----------+--------> ui_in[2]  (comparator:
                            |          |           the pin's own input
                  R2        |         === C        threshold, or an
     uo_out[1] o--/\/\/\----+          |           external comparator
     (feedback = !comp)                #           against Vdd / 2)

   Every clock the FSM reads the comparator bit (comp = node above the
   threshold) and drives the feedback pin with its complement, so the loop
   holds the RC node at the threshold and the fraction of clocks with
   comp = 1 is Vin / Vdd (R1 = R2, threshold Vdd / 2).  Each comp = 1 steps
   the CRC register's counter (CFG3[10], OUT_CRC_UPDATE).  Timer 2
   (PRELOAD2 = N - 1) ticks every N clocks and ends the window: the FSM
   exports the count's low byte into comm (OUT_LOAD_CRC with
   OUT_CRC_UPDATE), pushes it into the RX FIFO, exports the high byte,
   presets the count and pushes the high byte (the two pushes three clocks
   apart), then counts again.  Five clocks of every window are not counted
   (the tick clock, the two exports, the low push between them and the
   preset), so full scale is N - 5 and the host reads two bytes per window
   from the FIFO (+0x20, low byte first), or the RX DMA (4y) moves them
   into PSRAM; the host interrupt is raised when the FIFO is almost full
   (input 21 with CFG1[27:26] = 1, level CFG1[23:20]).  Sample rate = clk /
   N: at 60 MHz N = 1024 is 58.6 kS/s with counts 0 .. 1019 (10 bits),
   N = 65536 is 915 S/s at 16 bits.  N up to 65541 fits the two bytes.

     PRISM_SIGNAL    TT Pin        Function
     ============    ===========   ======================
     prism_in[2]     ui_in[2]      comparator (RC node above threshold)
     cond_out[0]     uo_out[1]     feedback, the complement of the comparator

     SAMPLE:  cond_out[0] = !comp (in every state)
              if (tick) -> EXP_LO  else if (comp) count + 1
     EXP_LO:  comm <= count[7:0]; almost full: host interrupt -> PUSH_LO
     PUSH_LO: push comm                                       -> EXP_HI
     EXP_HI:  comm <= count[15:8]                             -> CLR
     CLR:     count <= 0                                      -> PUSH_HI
     PUSH_HI: push comm; if (comp) count + 1                  -> SAMPLE

   Host: CFG3 = CNT_EN (counter mode); PRELOAD2 = N - 1; CFG1 = af level
   in [23:20] and 1 in [27:26]; FIFO in RX mode (the chroma's CFG0); read
   two bytes per window at +0x20, count = lo | hi << 8 = Vin / Vdd * (N - 5).

   The Hardcaml rendering of chromas/chroma_sdadc2.v (6 states).  EXP_LO's
   bare else goes to PUSH_LO, the state declared next (value + 1), so
   yosys-prism lays it on the inc bit: the port writes `inc` there.
   PUSH_HI's bare else goes back to SAMPLE (0 = not 5 + 1): a plain jump.
   ================================================================================== *)
open Hardcaml
open Prism_chroma
open Dsl

(* ==================================================================================
   States (the order is the state numbering: Sample = 0 ... Push_hi = 5,
   the Verilog localparams STATE_SAMPLE 3'h0 .. STATE_PUSH_HI 3'h5)
   ================================================================================== *)
module States = struct
  type t =
    | Sample    (* STATE_SAMPLE  3'h0: count the comparator, until the tick *)
    | Exp_lo    (* STATE_EXP_LO  3'h1: comm <= count[7:0] *)
    | Push_lo   (* STATE_PUSH_LO 3'h2: push comm (no count: the two bytes must agree) *)
    | Exp_hi    (* STATE_EXP_HI  3'h3: comm <= count[15:8] *)
    | Clr       (* STATE_CLR     3'h4: count <= 0 (comm keeps the high byte) *)
    | Push_hi   (* STATE_PUSH_HI 3'h5: push comm, three clocks after the low push *)
  [@@deriving sexp_of, compare, enumerate]
end

let chroma =
  let open Signal in
  let open States in
  let i = Tinyqv.inputs () and o = Tinyqv.outputs in

  (* ==================================================================================
     Inputs
     ================================================================================== *)
  let comp = i.pin_in.(2)             (* in_data[2]:  the comparator *)
  and fifo_af = i.fifo_f              (* in_data[21]: own FIFO almost full (CFG1[27:26] = 1) *)
  and tick = i.slot_hi.(0) in         (* in_data[28]: timer 2: the window *)

  (* ==================================================================================
     Outputs
     (the other out_data bits are unused by this chroma; cond_out[1] = 0)
     ================================================================================== *)
  let fifo_op = o.fifo_op             (* out_data[5]:  OUT_FIFO_WR_RD: push comm *)
  and crc_clear = o.crc_clear         (* out_data[12]: OUT_CRC_CLEAR: preset the count *)
  and crc_update = o.crc_update       (* out_data[13]: OUT_CRC_UPDATE: count + 1 (with OUT_LOAD_CRC: export) *)
  and host_irq = o.host_irq           (* out_data[14]: OUT_HOST_INTERRUPT *)
  and load_crc = o.load_crc           (* out_data[17]: OUT_LOAD_CRC: with OUT_CRC_UPDATE comm <= count byte *)
  and k_sel0 = o.k_sel0               (* out_data[18]: OUT_K_SEL0: the byte exported *)
  and feedback = o.cond_out0 in       (* cond_out[0]: uo_out[1] = the feedback, !comp *)

  (* ==================================================================================
     CFG0 (CTRL = 32'h0000_0000): FIFO in RX mode (bit 23 clear: the FSM
     pushes comm), shift_wide clear (the export then loads comm), nothing
     else
     ================================================================================== *)
  let ctrl =
    Tinyqv.Cfg0.{ default with
                  fifo_dir = Rx                   (* bit 23 clear: the FSM pushes comm, the host reads *)
                ; shift_wide = false }            (* bit 10 clear: the export loads comm, not count1 *)
  in
  { name = "chroma_sdadc2"
  ; states = (module States)
  ; ctrl_reg = Tinyqv.Cfg0.to_int ctrl

  (* ==================================================================================
     uo_out[7:1] sources, 3 bits per pin: pin_out[k], cond_out[k], the
     shifter's output bit, or 7 = this chroma leaves the pin alone:
     UO1_SRC = PIN_COND0 (the feedback bit), UO2_SRC .. UO7_SRC = PIN_OFF
     ================================================================================== *)
  ; pinmux_reg = Tinyqv.Pinmux.to_int [ 1, Cond_out 0 ]           (* UO1_SRC = PIN_COND0: the feedback bit *)
  ; default_next = Sample                                          (* default: next_state = STATE_SAMPLE *)
  ; globals = [ feedback <-- ~:comp ]                              (* if (!comp) cond_out[0] = 1: uo_out[1] = the feedback, !comp, in every state *)
  ; body = (function
      (* ==================================================================================
         SAMPLE: count the comparator, until the tick.
         ================================================================================== *)
      | Sample ->
        if_ tick [ next Exp_lo ]
        @@ when_ comp [ set crc_update ]                           (* comp = 1: count + 1 *)

      (* ==================================================================================
         EXP_LO: comm <= count[7:0]
         ================================================================================== *)
      | Exp_lo ->
        [ set load_crc; set crc_update ]
        @ if_ fifo_af
            [ set host_irq                                       (* almost full: the host reads the window counts *)
            ; next Push_lo ]
            [ inc ]                                                (* else next_state = STATE_PUSH_LO (the next row: the inc bit) *)

      (* ==================================================================================
         PUSH_LO: push comm (no count: the two bytes must agree)
         ================================================================================== *)
      | Push_lo ->
        [ set fifo_op; next Exp_hi ]

      (* ==================================================================================
         EXP_HI: comm <= count[15:8]
         ================================================================================== *)
      | Exp_hi ->
        [ set load_crc; set crc_update; set k_sel0; next Clr ]

      (* ==================================================================================
         CLR: count <= 0 (comm keeps the high byte)
         ================================================================================== *)
      | Clr ->
        [ set crc_clear; next Push_hi ]

      (* ==================================================================================
         PUSH_HI: push comm, three clocks after the low push.
         ================================================================================== *)
      | Push_hi ->
        [ set fifo_op ]
        @ if_ comp
            [ set crc_update                                     (* comp = 1: count + 1, the first of the new window *)
            ; next Sample ]
            [ next Sample ])
  }

let () =
  let argv = Sys.argv in
  let cfg = if Array.length argv > 1 then argv.(1) else "tinyqv32.cfg" in
  let dir = if Array.length argv > 2 then argv.(2) else "." in
  Prism_chroma.run ~cfg ~dir ~source:"sdadc2.ml" chroma
