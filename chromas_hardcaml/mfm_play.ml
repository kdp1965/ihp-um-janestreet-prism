(* ==================================================================================
   PRISM MFM flux playback Chroma (2026-12-23: 10 states, one shard)

   The write side of the floppy pair, and the loopback source for the
   capture chroma: it pops interval bytes from the TX FIFO (the SRAM FIFO
   fed by the TX DMA from PSRAM, or the host) and pulses WRITE DATA once
   per byte, 2 * byte + 2 clocks after the previous pulse, so a stream
   recorded by chroma_mfm_flux (byte = floor(T / 2) - 1) plays back with
   the original timing to within one clock.  WRITE GATE is held for the
   whole stream and dropped when the FIFO runs dry: the end of the data,
   or an underrun, both reported by the host interrupt.

     PRISM_SIGNAL    TT Pin        Function
     ============    ===========   ======================
     pin_out[0]      uo_out[1]     WRITE DATA pull-low (1 = pull the open-collector line low)
     pin_out[1]      uo_out[2]     WRITE GATE pull-low (1 = writing)
     prism_in[3]     ui_in[3]      INDEX (the sampler's falling edge starts a track write)

   Timing.  Timer 2 (PRELOAD2 = 1, restart on entry into PULSE) ticks every
   second clock from the start of each pulse; count1 holds the next interval
   (loaded from comm by CFG0[4] as the pulse starts) and counts down one
   per tick in PULSE / WAIT; count1_term (count1 == 0) starts the next
   pulse.  count2 counts the pulse width: WRITE DATA is low for COMPARE + 2
   clocks (COMPARE = 16: 18 clocks = 300 ns; keep COMPARE even so the pop
   clock never falls on a tick).  The FIFO is read one byte ahead: comm
   holds the interval after the one count1 is counting, so a pop that finds
   the FIFO empty still lets the last interval play (WAITL / PULSEL) before
   the gate drops.

   Start: a toggle of host_in[0] arms it; the stream starts at the next
   INDEX falling edge (the sampler on input 3), or at once when host_in[1]
   is set (a sector write, or the loopback).  Marker bytes (0 / 1) of a
   capture must be stripped by the host before playing.

   Host set-up (test: MfmLoopTest): CFG1 in_prev0 <- host_in[0] (8); CFG2
   slot 17 = code 15 (edge pending); CFG3 = SMP_EN | SMP_SRC(3) | SMP_FALL;
   PRELOAD2 = 1 | T2_RELOAD | T2_STATE(ST_PULSE); COMPARE = 16; FIFO in TX
   mode (the chroma's CFG0), SRAM FIFO as wanted; push the bytes; toggle.

   The Hardcaml rendering of chromas/chroma_mfm_play.v (10 states).  POP0's
   bare `else` goes to the state declared next (LOAD0 = POP0 + 1), which
   yosys-prism compiles to the hardware's inc with its auto-loop; the port
   writes `inc` there (LOAD0 always leaves, so the loop return is never
   taken).  POP's bare else goes to WAIT, not to POP + 1 = PULSE: a plain
   move (the Verilog placed WAIT before POP for exactly that reason).
   ================================================================================== *)
open Hardcaml
open Prism_chroma
open Dsl

(* ==================================================================================
   States (the declaration order is the numbering, the same as the
   Verilog localparams ST_IDLE = 0 ... ST_DONE = 9)
   ================================================================================== *)
module States = struct
  type t =
    | Idle      (* ST_IDLE   0: wait for the host's toggle *)
    | Arm       (* ST_ARM    1: wait for INDEX (or host_in[1]) *)
    | Pop0      (* ST_POP0   2: the first interval: pop (empty: nothing to play) *)
    | Load0     (* ST_LOAD0  3: count1 <= comm, then the first pulse *)
    | Wait      (* ST_WAIT   4: count1 down on the ticks; 0 -> PULSE (not POP + 1: its else must be a jump) *)
    | Pop       (* ST_POP    5: the next interval into comm (empty: the last one plays) *)
    | Pulse     (* ST_PULSE  6: WRITE DATA low for COMPARE + 1 clocks, count1 <= comm on entry *)
    | Waitl     (* ST_WAITL  7: the last interval *)
    | Pulsel    (* ST_PULSEL 8: the last pulse *)
    | Done      (* ST_DONE   9: gate off, interrupt *)
  [@@deriving sexp_of, compare, enumerate]
end

let chroma =
  let open Signal in
  let open States in
  let i = Tinyqv.inputs () and o = Tinyqv.outputs in

  (* ==================================================================================
     Inputs
     ================================================================================== *)
  let host0 = i.host_in0              (* in_data[8]:  toggles: start *)
  and host1 = i.host_in1              (* in_data[9]:  1 = do not wait for INDEX *)
  and count1_term = i.count1_term     (* in_data[10]: count1 == 0: the interval is over *)
  and count2_cmp = i.count2_cmp       (* in_data[11]: count2 >= COMPARE: the pulse is over *)
  and in_prev0 = i.slot.(0)           (* in_data[16]: host_in[0] at the last start *)
  and pending = i.slot.(1)            (* in_data[17]: slot: INDEX fell *)
  and fifo_empty = i.fifo_e           (* in_data[20] *)
  and tick = i.slot_hi.(0) in         (* in_data[28]: timer 2: every second clock from the pulse start *)

  (* ==================================================================================
     Outputs
     (cond_out[0] and cond_out[1] stay 0)
     ================================================================================== *)
  let wdata_low = o.pin_out.(0)       (* out_data[0]:  pin_out[0] *)
  and wgate_low = o.pin_out.(1)       (* out_data[1]:  pin_out[1] *)
  and latch = o.latch                 (* out_data[4]:  OUT_LATCH: consume the INDEX edge *)
  and fifo_pop = o.fifo_op            (* out_data[5]:  OUT_FIFO_WR_RD (TX: pop into comm) *)
  and count1_dec = o.count1_step      (* out_data[6]:  OUT_COUNT1_INC_DEC *)
  and count1_load = o.count1_load     (* out_data[7]:  OUT_COUNT1_CLEAR_LOAD: count1 <= comm *)
  and count2_inc = o.count2_inc       (* out_data[9]:  OUT_COUNT2_INC *)
  and count2_dec = o.count2_dec       (* out_data[10]: OUT_COUNT2_DEC (with inc: clear) *)
  and host_irq = o.host_irq in        (* out_data[14]: OUT_HOST_INTERRUPT *)

  (* ==================================================================================
     CFG0 (ctrl_reg), one named field per bit group; the Verilog's
     localparams that are 0 stay at the record's defaults:
       FIFO_SRAM      0   0 = the flop FIFO; the host may OR CFG_FIFO_SRAM in
       COMM_LOAD_K 0, FLAG_LATCH 0, SHIFT_IN_COND 0, CRC_SRC_OUT 0, CRC_XOR_OUT 0,
       CRC_INIT_ONES 0, SEMA_SET_WINS 0, CRC_REFLECT 0, CRC_MODE 0, IN_SYNC_SEL 0,
       COMM_LOAD_ONE 0, SHIFT_LOAD_ONE 0, WRAP_PRELOAD 0
       COUNT_UP       0   count1 counts down to 0
       COUNT3_EN 0, COUNT32 0, SHIFT_24_EN 0, SHIFT_DIR 0, SHIFT_EN 0, LATCH_IN_OUT 0
       CLR_NOT_LOAD   0   OUT_COUNT1_CLEAR_LOAD loads ...
       SHIFT_IN_SEL 0
     ================================================================================== *)
  let ctrl =
    Tinyqv.Cfg0.{ default with
                  count1_comm = true              (* COUNT1_COMM: ... count1 from comm (CFG0[4]) *)
                ; latch_en = true                 (* LATCH2: OUT_LATCH enabled: it consumes the INDEX edge *)
                ; fifo_dir = Tx }                 (* FIFO_DIR_TX: TX: the host (or the TX DMA) pushes, the FSM pops *)
  in
  { name = "chroma_mfm_play"
  ; states = (module States)
  ; ctrl_reg = Tinyqv.Cfg0.to_int ctrl
  ; pinmux_reg = Tinyqv.Pinmux.to_int [ 1, Pin_out 0                 (* UO1_SRC = PIN_OUT0: WRITE DATA pull-low *)
                                      ; 2, Pin_out 1 ]               (* UO2_SRC = PIN_OUT1: WRITE GATE pull-low; uo_out[7:3] = PIN_OFF *)
  ; default_next = Idle                                              (* default: next_state = ST_IDLE *)
  ; globals = []                                                     (* every output 0 before the case *)

  (* Next state and outputs *)
  ; body = (function
      (* ==================================================================================
         IDLE: wait for the host's toggle
         ================================================================================== *)
      | Idle ->
        when_ (host0 ^: in_prev0) [ next Arm ]

      (* ==================================================================================
         ARM: wait for INDEX (or host_in[1])
         ================================================================================== *)
      | Arm ->
        when_ (pending |: host1)                                        (* INDEX fell, or no index wait *)
          [ set latch; next Pop0 ]

      (* ==================================================================================
         POP0: the first interval: pop (empty: nothing to play)
         ================================================================================== *)
      | Pop0 ->
        [ set wgate_low ]
        @ if_ fifo_empty [ next Done ]
            [ set fifo_pop                                          (* comm <= interval 1 *)
            ; inc ]                                                     (* the Verilog's bare else to ST_LOAD0 = POP0 + 1: the hardware's inc *)

      (* ==================================================================================
         LOAD0: count1 <= comm, then the first pulse
         ================================================================================== *)
      | Load0 ->
        [ set wgate_low
        ; set count1_load                                           (* count1 <= interval 1 *)
        ; set count2_inc
        ; set count2_dec                                            (* count2 cleared for the first pulse *)
        ; next Pulse ]                                              (* the stream starts with a pulse: byte k is the gap
                                                                       between pulses k and k + 1, as it was captured *)

      (* ==================================================================================
         WAIT: count1 down on the ticks; 0 -> PULSE (not POP + 1: its else must
         be a jump)
         ================================================================================== *)
      | Wait ->
        [ set wgate_low ]
        @ if_ count1_term
            [ set count1_load                                       (* count1 <= comm: the next interval starts now *)
            ; set count2_inc
            ; set count2_dec                                        (* inc + dec = clear count2 *)
            ; next Pulse ]
        @@ when_ tick [ set count1_dec ]

      (* ==================================================================================
         POP: WRITE DATA still low: the pulse's last clock
         ================================================================================== *)
      | Pop ->
        [ set wgate_low
        ; set wdata_low
        ; set count1_dec ]                                          (* one tick's worth off the count: the pipeline (the registered
                                                                       inputs) adds two clocks per interval, this takes them back *)
        @ if_ fifo_empty [ next Waitl ]
            [ set fifo_pop                                          (* comm <= the interval after this one *)
            ; next Wait ]

      (* ==================================================================================
         PULSE: timer 2 restarts on entry
         ================================================================================== *)
      | Pulse ->
        [ set wgate_low; set wdata_low; set count2_inc ]
        @ if_ count2_cmp [ next Pop ]
        @@ when_ tick [ set count1_dec ]

      (* ==================================================================================
         WAITL: the last interval: comm is stale
         ================================================================================== *)
      | Waitl ->
        [ set wgate_low ]
        @ if_ count1_term [ set count2_inc; set count2_dec; next Pulsel ]
        @@ when_ tick [ set count1_dec ]

      (* ==================================================================================
         PULSEL: the last pulse
         ================================================================================== *)
      | Pulsel ->
        [ set wgate_low; set wdata_low; set count2_inc ]
        @ when_ count2_cmp [ next Done ]

      (* ==================================================================================
         DONE: gate off, interrupt
         ================================================================================== *)
      | Done ->
        [ set host_irq                                              (* gate off (default outputs) *)
        ; next Idle ])
  }

let () =
  let argv = Sys.argv in
  let cfg = if Array.length argv > 1 then argv.(1) else "tinyqv32.cfg" in
  let dir = if Array.length argv > 2 then argv.(2) else "." in
  Prism_chroma.run ~cfg ~dir ~source:"mfm_play.ml" chroma
