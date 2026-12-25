(* ==================================================================================
   PRISM audio DAC Chroma, v2: a first-order sigma-delta (PDM) modulator
   on one pin from FIFO samples (on the 2026-12-23 counter paths, 4b.14)

   The classic first-order modulator: acc <= acc + sample every clock, the
   carry out of the 8-bit add is the output bit.  Over any 256 consecutive
   clocks the accumulator returns to where it started, so the number of
   ones is exactly the sample: the mean of the pin is sample / 256 with no
   carrier line, only shaped noise that rises towards the clock rate (an RC
   on the pin recovers the audio).  PDM rate = one bit per clock = 60 MHz
   (oversampling ratio 1500 for a 20 kHz band: the modulator's own noise is
   about 98 dB down, far below the 8-bit samples' 50 dB; the DAC is as good
   as its samples).

   Mechanism: the shard's CRC register is the accumulator in counter mode
   (CFG3[10]) with acc8 (CFG0[5]: the add wraps at 8 bits and input 22 is
   the carry of the last add); OUT_CRC_CLEAR with OUT_CRC_UPDATE adds
   count1 to it, and count1 holds the sample (CFG0[4]: OUT_COUNT1_CLEAR_LOAD
   loads count1 from comm, where the FIFO pop put the sample).  The pin is
   cond_out[0] = input 22 in every state; the add runs in every state too
   (the pop and load clocks included), so the stream never pauses.  Timer 2
   (PRELOAD2 = P - 1) is the sample period: its tick pops the next sample
   into comm, the LOAD clock moves it into count1 and the next add uses it.
   Any period works (a period that is a multiple of 256 makes every
   period's mean exactly sample / 256; otherwise one bit at most); 60 MHz
   / P: P = 256 is 234.4 kS/s, P = 7500 is 8 kS/s, P = 1361 is 44.1 kS/s
   (PRELOAD2 is 24 bits).  When the FIFO runs dry at a tick the chroma
   loads comm with K0 (CONST[7:0], the host's idle level, 0x80 = mid-scale)
   and keeps modulating that until samples arrive, raising the host
   interrupt once per underrun (it starts at that level too); the interrupt
   is also raised in LOAD whenever the FIFO is almost empty (input 21 with
   CFG1[27:26] = 3, level CFG1[19:16]) so the host refills in time.  In
   shard 1 (fractured) the FIFO is FIFO B, which the TX DMA streams from
   PSRAM; the SRAM FIFO holds 2 KB of samples.

     PRISM_SIGNAL    TT Pin        Function
     ============    ===========   ======================
     cond_out[0]     uo_out[2]     PDM output (the carry of the last add)

     INIT:    comm <= K0 (the idle level)                        -> ULOAD
     ULOAD:   count1 <= comm                                     -> URUN
     URUN:    acc += count1; tick & !empty: pop -> LOAD
     LOAD:    count1 <= comm; acc += count1; almost empty: irq   -> RUN
     RUN:     acc += count1; tick & !empty: pop -> LOAD;
              tick & empty: comm <= K0, host interrupt -> ULOAD (underrun)

   Host: CFG3 = CNT_EN; PRELOAD2 = P - 1; CFG1 = ae level in [19:16] and 3
   in [27:26]; CONST K0 = the idle level; FIFO in TX mode (the chroma's
   CFG0, which also sets count1_comm, acc8 and comm_load_k; shift_wide must
   stay clear); push samples at +0x20 (or FIFO32 words with CFG3[11]) and
   refill on the interrupt; RC on the pin: 1 / (2 pi R C) ~ 20 kHz.

   The Hardcaml rendering of chromas/chroma_sddac2.v (5 states).  The
   Verilog declares STATE_RUN = 3 and STATE_LOAD = 4 but lists LOAD before
   RUN in its case statement, and yosys-prism numbers the rows in case
   order: row 3 = LOAD, row 4 = RUN.  States.t below follows the case
   order so the table matches.  LOAD's bare else goes to RUN whose
   localparam (3) is not 4 + 1, so it is a plain jump, not the inc (a state
   entered by INC falls back, prism.v loop_si).
   ================================================================================== *)
open Hardcaml
open Prism_chroma
open Dsl

(* ==================================================================================
   States (RUN below LOAD: LOAD's else leg must be a jump, not the INC,
   since a state entered by INC falls back, prism.v loop_si).  The order
   here is the case order = the row numbering: Init = 0 ... Run = 4.
   ================================================================================== *)
module States = struct
  type t =
    | Init      (* STATE_INIT  3'h0: start at the idle level *)
    | Uload     (* STATE_ULOAD 3'h1: count1 <= comm (K0) *)
    | Urun      (* STATE_URUN  3'h2: idle: modulate K0 until a sample comes *)
    | Load      (* STATE_LOAD  3'h4 (row 3, case order): count1 <= comm (the sample) *)
    | Run       (* STATE_RUN   3'h3 (row 4, case order): a sample period: pop the next at the tick *)
  [@@deriving sexp_of, compare, enumerate]
end

let chroma =
  let open Signal in
  let open States in
  let i = Tinyqv.inputs () and o = Tinyqv.outputs in

  (* ==================================================================================
     Inputs
     ================================================================================== *)
  let fifo_empty = i.fifo_e           (* in_data[20]: own FIFO empty *)
  and fifo_ae = i.fifo_f              (* in_data[21]: own FIFO almost empty (CFG1[27:26] = 3) *)
  and carry = i.crc_ok                (* in_data[22]: crc_ok: the carry of the last add (acc8) *)
  and tick = i.slot_hi.(0) in         (* in_data[28]: timer 2: the sample period *)

  (* ==================================================================================
     Outputs
     (the other out_data bits are unused by this chroma; cond_out[1] = 0)
     ================================================================================== *)
  let fifo_op = o.fifo_op             (* out_data[5]:  OUT_FIFO_WR_RD: pop the next sample into comm *)
  and count1_load = o.count1_load     (* out_data[7]:  OUT_COUNT1_CLEAR_LOAD: count1 <= comm *)
  and crc_clear = o.crc_clear         (* out_data[12]: OUT_CRC_CLEAR with OUT_CRC_UPDATE: acc += count1 *)
  and crc_update = o.crc_update       (* out_data[13]: OUT_CRC_UPDATE *)
  and host_irq = o.host_irq           (* out_data[14]: OUT_HOST_INTERRUPT *)
  and comm_load = o.comm_load         (* out_data[16]: OUT_COMM_LOAD: comm <= K0 *)
  and pdm = o.cond_out0 in            (* cond_out[0]: uo_out[2] = the carry, in every state *)

  (* ==================================================================================
     CFG0 (CTRL = 32'h4080_0030): the FIFO in TX mode (bit 23: the host
     pushes, OUT_FIFO_WR_RD pops into comm), count1_comm (bit 4:
     OUT_COUNT1_CLEAR_LOAD takes comm), acc8 (bit 5: 8-bit adds, input 22 =
     the carry) and comm_load_k (bit 30: OUT_COMM_LOAD takes K0 from CONST);
     bit 6 clear (load, not clear)
     ================================================================================== *)
  let ctrl =
    Tinyqv.Cfg0.{ default with
                  count1_comm = true              (* bit 4: OUT_COUNT1_CLEAR_LOAD takes comm *)
                ; cnt_acc8 = true                 (* bit 5: 8-bit adds, input 22 = the carry *)
                ; clr_not_load = false            (* bit 6 clear: load, not clear *)
                ; fifo_dir = Tx                   (* bit 23: the host pushes, OUT_FIFO_WR_RD pops into comm *)
                ; comm_load_k = true }            (* bit 30: OUT_COMM_LOAD takes K0 from CONST *)
  in
  { name = "chroma_sddac2"
  ; states = (module States)
  ; ctrl_reg = Tinyqv.Cfg0.to_int ctrl

  (* ==================================================================================
     uo_out[7:1] sources, 3 bits per pin: pin_out[k], cond_out[k], the
     shifter's output bit, or 7 = this chroma leaves the pin alone:
     UO1_SRC = PIN_OFF, UO2_SRC = PIN_COND0 (the PDM output), UO3_SRC ..
     UO7_SRC = PIN_OFF
     ================================================================================== *)
  ; pinmux_reg = Tinyqv.Pinmux.to_int [ 2, Cond_out 0 ]           (* UO2_SRC = PIN_COND0: the PDM output *)
  ; default_next = Init                                            (* default: next_state = STATE_INIT *)
  ; globals =
      [ set crc_clear                                              (* acc += count1 in every state *)
      ; set crc_update
      ; pdm <-- carry ]                                            (* if (carry) cond_out[0] = 1: uo_out[2] = the carry, in every state *)
  ; body = (function
      (* ==================================================================================
         INIT: start at the idle level.
         ================================================================================== *)
      | Init ->
        [ set comm_load; next Uload ]

      (* ==================================================================================
         ULOAD: count1 <= comm (K0)
         ================================================================================== *)
      | Uload ->
        [ set count1_load; next Urun ]

      (* ==================================================================================
         URUN: idle: modulate K0 until a sample comes.
         ================================================================================== *)
      | Urun ->
        when_ (tick &: ~:fifo_empty) [ set fifo_op; next Load ]

      (* ==================================================================================
         LOAD: count1 <= comm (the sample)
         ================================================================================== *)
      | Load ->
        [ set count1_load ]
        @ if_ fifo_ae
            [ set host_irq                                       (* almost empty: the host refills *)
            ; next Run ]
            [ next Run ]                                           (* else next_state = STATE_RUN: a jump, not the inc (RUN = 3, not 4 + 1) *)

      (* ==================================================================================
         RUN: a sample period: pop the next at the tick.
         ================================================================================== *)
      | Run ->
        if_ (tick &: ~:fifo_empty) [ set fifo_op; next Load ]
        @@ when_ tick
             [ set comm_load                                     (* underrun: the idle level, tell the host once *)
             ; set host_irq
             ; next Uload ])
  }

let () =
  let argv = Sys.argv in
  let cfg = if Array.length argv > 1 then argv.(1) else "tinyqv32.cfg" in
  let dir = if Array.length argv > 2 then argv.(2) else "." in
  Prism_chroma.run ~cfg ~dir ~source:"sddac2.ml" chroma
