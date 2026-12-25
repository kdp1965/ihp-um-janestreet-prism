(* ==================================================================================
   PRISM audio DAC Chroma: 8-bit PWM on one pin from FIFO samples

   A pulse-width DAC with a 256-clock period (234 kHz at 60 MHz, far above
   audio; an RC low-pass on the pin recovers the sample): the output is high
   for `sample` clocks of every period, low for the rest, 0 = always low,
   255 = low for one clock.  One sample is popped from the shard's FIFO per
   period (the host pushes them, or with the chroma in shard 1 the TX DMA
   streams them from PSRAM into the SRAM FIFO).  The period is timer 2's,
   PRELOAD2 = 256 k - 1: count3 is 8 bits wide and wraps, so the 256-clock
   carrier repeats k times per sample and the sample rate is 234.4 kS/s / k
   at 60 MHz (k = 1 234.4, k = 3 78.1, k = 5 46.9, k = 6 39.1 kS/s) at a
   constant carrier; a period that is not a multiple of 256 truncates the
   last carrier cycle and distorts the level.

   A real first-order sigma-delta (accumulate the sample, output the carry)
   is not buildable from the PRISM's primitives (no adder, counters step by
   one, no counter bit is an input) - see docs/notes/chroma_sigma_delta_notes.md
   for the analysis and the RTL that would add it.

   The timebase is timer 2 (PRELOAD2 = 255): its tick (input 28) ends a
   period and pops the next sample into comm; the LOAD clock loads count3's
   limit from comm (which also clears count3), then count3 steps once a
   clock in RUN and the pin shows count3 < limit (cond_out[0] = !count3_ge),
   so the high time is exactly the sample: count3 = 0 .. 254 in the 255 RUN
   clocks, and the LOAD clock is low by its own cond_out.  The pin follows
   the state by one clock (the PRISM registers its outputs).  When the FIFO runs dry at a
   tick the chroma loads comm with K0 (CONST[7:0], the host's idle level,
   0x80 = mid-scale) and keeps the PWM running at that level, on the same
   256-clock grid, until samples arrive again, raising the host interrupt
   once per underrun (it also starts at that level); the interrupt
   is also raised in LOAD whenever the FIFO is almost empty (input 21 with
   CFG1[27:26] = 3, level CFG1[19:16]) so the host refills in time: at
   234 kS/s the 16-byte flop FIFO lasts 68 us, the 2 KB SRAM FIFO 8.7 ms.

     PRISM_SIGNAL    TT Pin        Function
     ============    ===========   ======================
     cond_out[0]     uo_out[2]     PWM output (count3 < limit)

     INIT:    comm <= K0 (the idle level)                        -> URLOAD
     URLOAD:  limit <= comm                                       -> URUN
     URUN:    count3 + 1; tick & !empty: pop -> LOAD; tick: -> URLOAD
     LOAD:    limit <= comm; almost empty: host interrupt         -> RUN
     RUN:     count3 + 1; tick & !empty: pop -> LOAD;
              tick & empty: comm <= K0, host interrupt -> URLOAD (underrun)

   Host: PRELOAD2 = 256 k - 1 (the period); CFG1 = ae level in [19:16] and 3 in
   [27:26] (input 21 = almost empty); CONST K0 = the idle level; FIFO in TX
   mode (the chroma's CFG0 sets it), optionally CFG0 |= FIFO_SRAM; push the
   samples at +0x20 (or FIFO32 words with CFG3[11]), refill on the
   interrupt; the output pin's RC filter: 1 / (2 pi R C) ~ 20 kHz.

   The Hardcaml rendering of chromas/chroma_sddac.v (5 states).  The
   Verilog declares STATE_RUN = 3 and STATE_LOAD = 4 but lists LOAD before
   RUN in its case statement, and yosys-prism numbers the rows in case
   order: row 3 = LOAD, row 4 = RUN.  States.t below follows the case
   order so the table matches.  LOAD's bare else goes to RUN whose
   localparam (3) is not 4 + 1, so it is a plain jump, not the inc (a state
   entered by INC falls back, prism.v loop_si).  The LOAD clocks' "low
   whatever count3 says" is `clear pwm`, which overrides the global
   `pwm <-- ~:count3_ge` (last assignment wins, as in the Verilog).
   ================================================================================== *)
open Hardcaml
open Prism_chroma
open Dsl

(* ==================================================================================
   States: the case order = the row numbering, Init = 0 ... Run = 4.
   STATE_RUN = 3'h3 is declared below LOAD: LOAD's else leg must be a jump,
   not the INC (a state entered by INC falls back, prism.v loop_si).
   ================================================================================== *)
module States = struct
  type t =
    | Init      (* STATE_INIT   3'h0: start at the idle level *)
    | Urload    (* STATE_URLOAD 3'h1: limit <= comm (K0), count3 <= 0 *)
    | Urun      (* STATE_URUN   3'h2: an idle period: count the clocks *)
    | Load      (* STATE_LOAD   3'h4 (row 3, case order): limit <= comm (the sample), count3 <= 0 *)
    | Run       (* STATE_RUN    3'h3 (row 4, case order): a sample period: count the clocks, pop at the tick *)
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
  and tick = i.slot_hi.(0)            (* in_data[28]: timer 2: the PWM period *)
  and count3_ge = i.slot_hi.(1) in    (* in_data[29]: slot default: count3 >= limit *)

  (* ==================================================================================
     Outputs
     (the other out_data bits are unused by this chroma; cond_out[1] = 0)
     ================================================================================== *)
  let count3_hi = o.pin_out.(3)       (* out_data[3]:  pin_out[3]: count3 command bit 1 (CFG0[12]) *)
  and fifo_op = o.fifo_op             (* out_data[5]:  OUT_FIFO_WR_RD: pop the next sample into comm *)
  and count3_lo = o.count3            (* out_data[11]: OUT_COUNT3: count3 command bit 0 *)
  and host_irq = o.host_irq           (* out_data[14]: OUT_HOST_INTERRUPT *)
  and comm_load = o.comm_load         (* out_data[16]: OUT_COMM_LOAD: comm <= K0 *)
  and pwm = o.cond_out0 in            (* cond_out[0]: uo_out[2] = count3 < limit *)

  (* ==================================================================================
     CFG0 (CTRL = 32'h4080_1000): the FIFO in TX mode (bit 23: the host
     pushes, OUT_FIFO_WR_RD pops into comm), count3_en (bit 12: pin_out[3]
     is count3's second command bit) and comm_load_k (bit 30: OUT_COMM_LOAD
     takes K0 from CONST)
     ================================================================================== *)
  let ctrl =
    Tinyqv.Cfg0.{ default with
                  count3_en = true                (* bit 12: pin_out[3] is count3's second command bit *)
                ; fifo_dir = Tx                   (* bit 23: the host pushes, OUT_FIFO_WR_RD pops into comm *)
                ; comm_load_k = true }            (* bit 30: OUT_COMM_LOAD takes K0 from CONST *)
  in
  { name = "chroma_sddac"
  ; states = (module States)
  ; ctrl_reg = Tinyqv.Cfg0.to_int ctrl

  (* ==================================================================================
     uo_out[7:1] sources, 3 bits per pin: pin_out[k], cond_out[k], the
     shifter's output bit, or 7 = this chroma leaves the pin alone:
     UO1_SRC = PIN_OFF, UO2_SRC = PIN_COND0 (the PWM output), UO3_SRC ..
     UO7_SRC = PIN_OFF
     ================================================================================== *)
  ; pinmux_reg = Tinyqv.Pinmux.to_int [ 2, Cond_out 0 ]           (* UO2_SRC = PIN_COND0: the PWM output *)
  ; default_next = Init                                            (* default: next_state = STATE_INIT *)
  ; globals = [ pwm <-- ~:count3_ge ]                              (* if (!count3_ge) cond_out[0] = 1: uo_out[2] = count3 < limit, in every state *)
  ; body = (function
      (* ==================================================================================
         INIT: start at the idle level.
         ================================================================================== *)
      | Init ->
        [ set comm_load; next Urload ]

      (* ==================================================================================
         URLOAD: limit <= comm (K0), count3 <= 0
         ================================================================================== *)
      | Urload ->
        [ clear pwm                                                (* the load clock is low whatever count3 says *)
        ; set count3_hi
        ; set count3_lo
        ; next Urun ]

      (* ==================================================================================
         URUN: an idle period: count the clocks.
         ================================================================================== *)
      | Urun ->
        [ set count3_lo ]
        @ if_ (tick &: ~:fifo_empty) [ set fifo_op; next Load ]
        @@ when_ tick [ next Urload ]

      (* ==================================================================================
         LOAD: limit <= comm (the sample), count3 <= 0
         ================================================================================== *)
      | Load ->
        [ clear pwm                                                (* the load clock is low whatever count3 says *)
        ; set count3_hi
        ; set count3_lo ]
        @ if_ fifo_ae
            [ set host_irq                                       (* almost empty: the host refills *)
            ; next Run ]
            [ next Run ]                                           (* else next_state = STATE_RUN: a jump, not the inc (RUN = 3, not 4 + 1) *)

      (* ==================================================================================
         RUN: a sample period: count the clocks, pop at the tick.
         ================================================================================== *)
      | Run ->
        [ set count3_lo ]
        @ if_ (tick &: ~:fifo_empty) [ set fifo_op; next Load ]
        @@ when_ tick
             [ set comm_load                                     (* underrun: the idle level, tell the host once *)
             ; set host_irq
             ; next Urload ])
  }

let () =
  let argv = Sys.argv in
  let cfg = if Array.length argv > 1 then argv.(1) else "tinyqv32.cfg" in
  let dir = if Array.length argv > 2 then argv.(2) else "." in
  Prism_chroma.run ~cfg ~dir ~source:"sddac.ml" chroma
