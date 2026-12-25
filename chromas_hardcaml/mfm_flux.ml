(* ==================================================================================
   PRISM MFM flux capture Chroma (2026-12-23: 5 states, one shard)

   A Greaseweazle-style raw flux recorder for a floppy drive's READ DATA
   line: one byte per flux transition, the time since the previous one in
   units of 2 clocks (33.3 ns at 60 MHz), pushed into the RX FIFO (the flop
   FIFO, the SRAM FIFO with CFG0[31], or on to PSRAM by the RX DMA).  The
   host, or a Python decoder, turns the intervals into MFM bits.

     PRISM_SIGNAL    TT Pin        Function
     ============    ===========   ======================
     prism_in[2]     ui_in[2]      READ DATA (open collector, a low pulse per flux transition)
     prism_in[3]     ui_in[3]      INDEX (open collector, low once per revolution)

   Timing.  count1 counts up and wraps at PRELOAD = 1: count1_term is a tick
   every second clock.  The CRC register in counter mode (CFG3[10]) counts
   the ticks (OUT_CRC_UPDATE) while it is below 255 (crc_ok = count >=
   CRC_EXPECTED = 255 stops it: the saturation value for a gap with no
   flux).  The sampler (CFG3: input 2, falling edge, no actions) sets its
   "edge pending" flag on every READ DATA pulse; WAIT jumps to EXP, which
   exports the count's low byte into comm (OUT_LOAD_CRC + OUT_CRC_UPDATE),
   consumes the flag (OUT_LATCH) and clears count1 so the tick phase
   restarts at the edge; PUSH pushes comm and presets the count.  Every
   byte is therefore floor(T / 2) - 1 for an interval of T clocks between
   two falling edges: deterministic, no tick-phase jitter.  HD (500 kb/s,
   2 us cells: T = 120 / 180 / 240) gives 59 / 89 / 119, DD (250 kb/s)
   119 / 179 / 239; 255 means "8.5 us or more".

   INDEX.  count3 (limit 1 from the host) is a one-bit flag holding the
   INDEX level last recorded; when the pin differs from it WAIT jumps to
   EXP as well, EXP finds no pending flux and goes to MARK, which pushes a
   marker byte: K0 = 0x00 when INDEX fell (the start of a revolution), K1 =
   0x01 when it rose, and updates the flag (count3 clear / + 1).  Intervals
   are never below 28, so 0 and 1 are free.  The flux interval straddling a
   marker loses the ticks of the EXP / MARK clocks (up to 1 unit).  A flux
   arriving during MARK is not lost (the pending flag is sticky), it is
   exported two clocks later.  The first two bytes after enable are a
   marker (the flag starts at 0, INDEX idles high) and the time since
   enable: the host drops them.

   Host set-up (test: MfmFluxTest): CFG3 = CNT_EN | SMP_EN | SMP_SRC(2) |
   SMP_FALL; CFG2 slot 17 = code 15 (edge pending); PRELOAD = 1;
   CRC_EXPECTED = 255; LIMIT3 = 1; CONST K0 = 0, K1 = 1; FIFO in RX mode
   (the chroma's CFG0), SRAM FIFO as wanted; RX DMA for a whole revolution.

   The Hardcaml rendering of chromas/chroma_mfm_flux.v (5 states).  MARK's
   bare `else` goes to the state declared next (MPUSH = MARK + 1), which
   yosys-prism compiles to the hardware's inc with its auto-loop; the port
   writes `inc` there so the table keeps that behaviour (MPUSH always
   leaves, so the loop return is never taken).
   ================================================================================== *)
open Hardcaml
open Prism_chroma
open Dsl

(* ==================================================================================
   States (the declaration order is the numbering, the same as the
   Verilog localparams ST_WAIT = 0 ... ST_MPUSH = 4)
   ================================================================================== *)
module States = struct
  type t =
    | Wait      (* ST_WAIT  0: count ticks; a flux or an INDEX change -> EXP *)
    | Exp       (* ST_EXP   1: flux: comm <= count[7:0], restart the tick; else MARK *)
    | Push      (* ST_PUSH  2: push the interval, preset the count *)
    | Mark      (* ST_MARK  3: comm <= 0 (INDEX fell) or 1 (rose), record the level *)
    | Mpush     (* ST_MPUSH 4: push the marker *)
  [@@deriving sexp_of, compare, enumerate]
end

let chroma =
  let open Signal in
  let open States in
  let i = Tinyqv.inputs () and o = Tinyqv.outputs in

  (* ==================================================================================
     Inputs
     ================================================================================== *)
  let index = i.pin_in.(3)            (* in_data[3]:  INDEX level (1 = idle) *)
  and tick = i.count1_term            (* in_data[10]: count1_term: every second clock *)
  and pending = i.slot.(1)            (* in_data[17]: slot: READ DATA fell (sampler edge not yet consumed) *)
  and saturated = i.crc_ok            (* in_data[22]: crc_ok: count >= 255 *)
  and idx_flag = i.slot_hi.(1) in     (* in_data[29]: count3 >= 1: the INDEX level last recorded *)

  (* ==================================================================================
     Outputs
     (cond_out[0] and cond_out[1] stay 0)
     ================================================================================== *)
  let count3_hi = o.pin_out.(3)       (* out_data[3]:  pin_out[3]: count3 command bit 1 (with bit 0: clear) *)
  and latch = o.latch                 (* out_data[4]:  OUT_LATCH: consume the pending flag *)
  and fifo_push = o.fifo_op           (* out_data[5]:  OUT_FIFO_WR_RD *)
  and count1_step = o.count1_step     (* out_data[6]:  OUT_COUNT1_INC_DEC: the tick generator runs in every state *)
  and count1_clear = o.count1_load    (* out_data[7]:  OUT_COUNT1_CLEAR_LOAD: restart the tick phase at the edge *)
  and count3_cmd = o.count3           (* out_data[11]: OUT_COUNT3: alone + 1 (flag := 1), with pin_out[3] clear *)
  and crc_clear = o.crc_clear         (* out_data[12]: OUT_CRC_CLEAR: preset the count to 0 *)
  and crc_update = o.crc_update       (* out_data[13]: OUT_CRC_UPDATE: count + 1 (with OUT_LOAD_CRC: export) *)
  and comm_load = o.comm_load         (* out_data[16]: OUT_COMM_LOAD: comm <= K[{k_sel1, k_sel0}] *)
  and load_crc = o.load_crc           (* out_data[17]: OUT_LOAD_CRC *)
  and k_sel0 = o.k_sel0 in            (* out_data[18]: OUT_K_SEL0 *)

  (* ==================================================================================
     CFG0 (ctrl_reg), one named field per bit group; the Verilog's
     localparams that are 0 stay at the record's defaults:
       FIFO_SRAM      0   0 = the flop FIFO; the host may OR CFG_FIFO_SRAM in
       FLAG_LATCH     0   OUT_LATCH only consumes the sampler's pending flag
       SHIFT_IN_COND 0, CRC_SRC_OUT 0, CRC_XOR_OUT 0
       CRC_INIT_ONES  0   the preset is 0
       SEMA_SET_WINS 0
       FIFO_DIR_TX    0   RX: the FSM pushes, the host (or the DMA) reads
       CRC_REFLECT 0
       CRC_MODE       0   off: the register is the counter (CFG3[10])
       IN_SYNC_SEL    0   2-flop sync
       COMM_LOAD_ONE 0, SHIFT_LOAD_ONE 0, COUNT32 0
       SHIFT_24_EN    0   the export loads comm
       SHIFT_DIR 0, SHIFT_EN 0, LATCH_IN_OUT 0, SHIFT_IN_SEL 0
     ================================================================================== *)
  let ctrl =
    Tinyqv.Cfg0.{ default with
                  clr_not_load = true             (* CLR_NOT_LOAD: OUT_COUNT1_CLEAR_LOAD clears count1 (the tick phase) *)
                ; count3_en = true                (* COUNT3_EN: pin_out[3] is count3's second command bit (the clear) *)
                ; latch_en = true                 (* LATCH2: OUT_LATCH enabled *)
                ; count_up = true                 (* COUNT_UP *)
                ; wrap_preload = true             (* WRAP_PRELOAD: count1 wraps at PRELOAD = 1: a tick every 2 clocks *)
                ; comm_load_k = true }            (* COMM_LOAD_K: OUT_COMM_LOAD loads constant K[{out20, out18}]: the markers *)
  in
  { name = "chroma_mfm_flux"
  ; states = (module States)
  ; ctrl_reg = Tinyqv.Cfg0.to_int ctrl
  ; pinmux_reg = Tinyqv.Pinmux.to_int []                            (* No pins driven: a recorder (every uo_out = PIN_OFF) *)
  ; default_next = Wait                                             (* default: next_state = ST_WAIT *)
  ; globals = [ set count1_step ]                                   (* the tick generator never stops *)

  (* Next state and outputs *)
  ; body = (function
      (* ==================================================================================
         WAIT: count ticks; a flux or an INDEX change -> EXP
         ================================================================================== *)
      | Wait ->
        if_ (pending |: (index ^: idx_flag))                            (* a flux, or INDEX changed *)
          [ next Exp ]
        @@ when_ (tick &: ~:saturated)                                  (* one more unit, up to 255 *)
             [ set crc_update ]

      (* ==================================================================================
         EXP: flux: comm <= count[7:0], restart the tick; else MARK
         ================================================================================== *)
      | Exp ->
        if_ pending
          [ set load_crc                                            (* comm <= count[7:0] *)
          ; set crc_update
          ; set latch                                               (* the flux is consumed *)
          ; set count1_clear                                        (* the tick phase restarts at the edge *)
          ; next Push ]
          [ next Mark ]                                                 (* INDEX changed *)

      (* ==================================================================================
         PUSH: push the interval, preset the count
         ================================================================================== *)
      | Push ->
        [ set fifo_push                                             (* the interval byte *)
        ; set crc_clear                                             (* count <= 0 *)
        ; next Wait ]

      (* ==================================================================================
         MARK: comm <= 0 (INDEX fell) or 1 (rose), record the level
         ================================================================================== *)
      | Mark ->
        if_ index
          [ set comm_load                                           (* comm <= K1 = 1: INDEX rose *)
          ; set k_sel0
          ; set count3_cmd                                          (* flag := 1 (count3 + 1) *)
          ; next Mpush ]
          [ set comm_load                                           (* comm <= K0 = 0: INDEX fell *)
          ; set count3_hi                                           (* flag := 0 (count3 clear: output 3 alone; with 11 it would load the limit) *)
          ; inc ]                                                       (* the Verilog's bare else to ST_MPUSH = MARK + 1: the hardware's inc *)

      (* ==================================================================================
         MPUSH: push the marker
         ================================================================================== *)
      | Mpush ->
        [ set fifo_push                                             (* the marker byte *)
        ; next Wait ])
  }

let () =
  let argv = Sys.argv in
  let cfg = if Array.length argv > 1 then argv.(1) else "tinyqv32.cfg" in
  let dir = if Array.length argv > 2 then argv.(2) else "." in
  Prism_chroma.run ~cfg ~dir ~source:"mfm_flux.ml" chroma
