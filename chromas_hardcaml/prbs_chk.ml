(* ==================================================================================
   PRISM PRBS-7 checker Chroma (2026-12-23: 7 states)

   The error-detector half of a bit-error-rate tester for the stream of
   chroma_prbs_gen (PRBS-7, x^7 + x^6 + 1): it recovers the bit clock from
   the data edges, seeds its own LFSR from the received bits, then runs
   free and compares every received bit with its prediction.  Errors are
   counted in the 32-bit counter (the CRC register in counter mode), a
   window of bits with too many errors is a loss of synchronisation: the
   host interrupt, a re-seed, and the SYNC pin low meanwhile.

     PRISM_SIGNAL    TT Pin        Function
     ============    ===========   ======================
     prism_in[2]     ui_in[2]      RX: the bit stream (2-flop synchronised)
     pin_out[0]      uo_out[2]     SYNC: high while the checker is locked
     pin_out[1]      uo_out[3]     ERR: one clock high per bit error

   Bit clock: count1 counts up and wraps at PRELOAD (= bit period - 1); the
   edge sampler (CFG3: input 2, either edge, timer action, preset k = 1)
   sets count1 to PRELOAD >> 1 on every edge of RX, so the tick lands past
   the middle of each bit and tracks the transmitter's clock (a PRBS has an
   edge every two bits on average).  The FSM never touches count1.

   The LFSR is the comm shifter as in the generator: LSB first, the newest
   bit at comm[7], stages 7 and 6 at comm[1] and comm[2], the feedback (the
   prediction of the next bit) f = comm[1] ^ comm[2] on cond_out[0], which
   is also the shifter's input (CFG0[28]).  Seeding shifts RX in instead:
   cond_out[0] = RX in SYNC.  Comparing RX with f at the tick would need
   four inputs in one decision tree (tick, RX, comm[1], comm[2]: a LUT3),
   so the prediction is parked beforehand: LAT, the clock after every
   shift, asserts OUT_LATCH while cond_out[0] = f, which stores f in
   latched_in[0] (input 12), and RUN compares RX with that at the tick.
   (A first version latched in the same clock as the shift and so parked
   the bit just compared: the latch sees the register before the shift.)

     START: SYNC low; wait for an edge on RX (the sampler's pending flag,
            input slot 18): the bit clock is centred from here on, and a
            dead line (no edges) never locks.  Then comm <= preload[7:0]
            (any value: 8 bits will replace it; the load starts the shift
            count at 1) and to SYNC
     SYNC:  at each tick shift RX in; after the eighth bit to LAT
     LAT:   latch f (the prediction of the next bit), to RUN
     RUN:   at the tick: RX != prediction to ERR, else to OK
     OK:    shift f in, count3 + 1 (the window), to LAT; at the window's
            end (count3 >= LIMIT3) to WEND instead
     ERR:   the same, plus count2 + 1 (errors in the window) and the error
            counter + 1 (OUT_CRC_UPDATE in counter mode), ERR pin high
     WEND:  latch f; count2 >= COMPARE: loss of sync, interrupt, back to
            START (an edge, the load, the seed); else clear both counts,
            back to RUN

   RUN, OK (or ERR), LAT (or WEND), RUN is three clocks per bit, so the bit
   period may be as short as 3 clocks (20 Mb/s at 60 MHz); the sampler's
   preset is the limit there too (at 3 clocks the tick is the bit's last
   clock).  A single bit error counts exactly once: the
   LFSR runs on its own predictions, not on the received bits, so there is
   no error multiplication.  After a slip the window shows ~50 % errors,
   WEND declares the loss and the checker is locked again 8 bits after
   the re-seed; the errors counted meanwhile stay in the counter (as a
   BERT's "errored seconds" do).  The host computes the BER from the error
   count and the bits elapsed (clocks / bit period from its own timer).
   A line without edges never locks (START waits for one), so a dead line
   shows SYNC low rather than a false lock on all zeros, the weakness of a
   PRBS checker that seeds blindly; a line that dies while locked gives
   one loss-of-sync interrupt and SYNC low until it comes back.  One edge
   followed by all zeros still seeds zeros and locks (every PRBS checker
   without a zeros detector does), and a checker enabled while the line
   idles high at the generator's IDLE level locks on that and counts
   errors until the pattern arrives: zero the error counter (write CRC)
   and the interrupt once SYNC is up, as a BERT operator resets the
   counters after sync.

   Host side: PRELOAD = bit period - 1; CFG2 = 6 | (7 << 4) | (15 << 8)
   (slot 16 = comm[1], slot 17 = comm[2], slot 18 = the sampler's pending
   flag); CFG3 = SMP_EN | SMP_SRC(2) | SMP_ANY |
   SMP_TIMER | SMP_PRESET(1) | CNT_EN; LIMIT3 = window - 1 bits (0-255);
   COMPARE = errors per window that mean a loss of sync (e.g. LIMIT3 = 31,
   COMPARE = 8); CRC = 0 presets the error counter, read it at CRC.

   The Hardcaml rendering of chromas/chroma_prbs_chk.v (7 states).  The
   Verilog's "cond_out[0] = 0; if (c) cond_out[0] = 1" idiom is simply
   `cond0 <-- c`: a conditional output is a LUT of the inputs.  No state
   has a bare "else" to its successor, so there is no inc.
   ================================================================================== *)
open Hardcaml
open Prism_chroma
open Dsl

(* ==================================================================================
   States (the order is the state numbering, the same as the Verilog
   localparams: STATE_START = 0 ... STATE_WEND = 6)
   ================================================================================== *)
module States = struct
  type t =
    | Start     (* STATE_START = 3'd0: wait for an edge, load comm: the seed's shift count starts here *)
    | Sync      (* STATE_SYNC  = 3'd1: eight received bits into the LFSR *)
    | Lat       (* STATE_LAT   = 3'd2: park the prediction of the next bit *)
    | Run       (* STATE_RUN   = 3'd3: wait for the tick: compare *)
    | Ok        (* STATE_OK    = 3'd4: the bit was right: advance *)
    | Err       (* STATE_ERR   = 3'd5: the bit was wrong: advance and count *)
    | Wend      (* STATE_WEND  = 3'd6: end of a window: still in sync? *)
  [@@deriving sexp_of, compare, enumerate]
end

let chroma =
  let open Signal in
  let open States in
  let i = Tinyqv.inputs () and o = Tinyqv.outputs in

  (* ==================================================================================
     Inputs
     ================================================================================== *)
  let rx = i.pin_in.(2)               (* rx         = in_data[2]:  ui_in[2] through the synchroniser *)
  and tick = i.count1_term            (* tick       = in_data[10]: count1_term: the bit clock, mid-bit *)
  and too_many = i.count2_cmp         (* too_many   = in_data[11]: count2 >= COMPARE: errors in this window *)
  and predicted = i.latched_in0       (* predicted  = in_data[12]: latched_in[0]: f stored by OUT_LATCH *)
  and shift_term = i.shift_term       (* shift_term = in_data[14]: the eighth seed bit is due *)
  and comm1 = i.slot.(0)              (* comm1      = in_data[16]: slot: comm[1], LFSR stage 7 *)
  and comm2 = i.slot.(1)              (* comm2      = in_data[17]: slot: comm[2], LFSR stage 6 *)
  and edge_seen = i.slot.(2)          (* edge_seen  = in_data[18]: slot: the sampler's pending flag, an edge on RX *)
  and win_end = i.slot_hi.(1) in      (* win_end    = in_data[29]: count3 >= LIMIT3 *)

  (* ==================================================================================
     Outputs
     (the other out_data bits are unused by this chroma; cond_out[1] = 0)
     ================================================================================== *)
  let sync_pin = o.pin_out.(0)        (* out_data[0]:  pin_out[0]: locked *)
  and err_pin = o.pin_out.(1)         (* out_data[1]:  pin_out[1]: a bit error *)
  and count3_clr = o.pin_out.(3)      (* out_data[3]:  pin_out[3]: count3 command bit 1 (alone: clear) *)
  and latch = o.latch                 (* out_data[4]:  OUT_LATCH: latched_in[0] <= cond_out[0] (the prediction) *)
  and count1_step = o.count1_step     (* out_data[6]:  OUT_COUNT1_INC_DEC: the bit clock runs in every state *)
  and shift_en = o.shift              (* out_data[8]:  OUT_SHIFT *)
  and count2_inc = o.count2_inc       (* out_data[9]:  an error in the window; with the decrement: clear *)
  and count2_dec = o.count2_dec       (* out_data[10] *)
  and count3_inc = o.count3           (* out_data[11]: OUT_COUNT3 (alone: + 1): a bit of the window *)
  and err_count = o.crc_update        (* out_data[13]: OUT_CRC_UPDATE: the 32-bit error counter + 1 *)
  and host_irq = o.host_irq           (* out_data[14]: OUT_HOST_INTERRUPT: loss of sync *)
  and comm_load = o.comm_load         (* out_data[16]: OUT_COMM_LOAD: comm <= preload[7:0], shift count 1 *)
  and cond0 = o.cond_out0 in          (* cond_out[0]: the shifter's input: RX while seeding, the feedback f after *)

  (* ==================================================================================
     Configuration (ctrl_reg = CFG0): the Verilog localparams
       SHIFT_IN_SEL   2'd0
       MSHIFT_EN      1'b0
       CLR_NOT_LOAD   1'b0
       LATCH_IN_OUT   1'b0   latched_in = {shift_data, cond_out[0]}
       SHIFT_EN       1'b1
       SHIFT_DIR      1'b1   LSB first: the new bit enters at comm[7]
       SHIFT_24_EN    1'b0   the 8-bit comm shifter is the LFSR
       COUNT32        1'b0
       COUNT3_EN      1'b1   pin_out[3] is count3's second command bit (clear)
       LATCH2         1'b1   OUT_LATCH enabled: it stores the prediction
       COUNT_UP       1'b1   count1 counts up ...
       WRAP_PRELOAD   1'b1   ... and wraps at PRELOAD: the bit clock
       SHIFT_LOAD_ONE 1'b0
       COMM_LOAD_ONE  1'b1   the seed load counts one: shift_term on the eighth bit
       IN_SYNC_SEL    2'd0   two flops on RX
       CRC_MODE       2'd0   no CRC: the register is the error counter (CFG3[10])
       CRC_REFLECT    1'b0
       FIFO_DIR_TX    1'b0
       SEMA_SET_WINS  1'b0
       CRC_INIT_ONES  1'b0   OUT_CRC_CLEAR would preset the counter to 0 (unused)
       CRC_XOR_OUT    1'b0
       CRC_SRC_OUT    1'b0
       SHIFT_IN_COND  1'b1   the shifter takes cond_out[0]: RX while seeding, f after
       FLAG_LATCH     1'b0
       COMM_LOAD_K    1'b0   the seed load takes preload[7:0] (don't care)
       FIFO_SRAM      1'b0
     ================================================================================== *)
  let ctrl =
    Tinyqv.Cfg0.{ default with
                  shift_en = true                 (* SHIFT_EN *)
                ; shift_dir = Lsb_first           (* SHIFT_DIR = 1: LSB first: the new bit enters at comm[7] *)
                ; count3_en = true                (* COUNT3_EN: pin_out[3] is count3's second command bit (clear) *)
                ; latch_en = true                 (* LATCH2: OUT_LATCH enabled: it stores the prediction *)
                ; count_up = true                 (* COUNT_UP: count1 counts up ... *)
                ; wrap_preload = true             (* WRAP_PRELOAD: ... and wraps at PRELOAD: the bit clock *)
                ; comm_load_one = true            (* COMM_LOAD_ONE: the seed load counts one: shift_term on the eighth bit *)
                ; in_sync = Two_flops             (* IN_SYNC_SEL = 0: two flops on RX *)
                ; crc_mode = Crc_off              (* CRC_MODE = 0: no CRC: the register is the error counter (CFG3[10]) *)
                ; shift_in_cond = true }          (* SHIFT_IN_COND: the shifter takes cond_out[0]: RX while seeding, f after *)
  in
  { name = "chroma_prbs_chk"
  ; states = (module States)
  ; ctrl_reg = Tinyqv.Cfg0.to_int ctrl

  (* ==================================================================================
     PINMUX = {PIN_OFF, PIN_OFF, PIN_OFF, PIN_OFF, UO3_SRC, UO2_SRC, PIN_OFF}
     ================================================================================== *)
  ; pinmux_reg = Tinyqv.Pinmux.to_int [ 2, Pin_out 0                  (* UO2_SRC = PIN_OUT0: SYNC *)
                                      ; 3, Pin_out 1 ]                (* UO3_SRC = PIN_OUT1: ERR *)
  ; default_next = Start                                        (* default: next_state = STATE_START *)

  (* ==================================================================================
     the defaults before the case: count1_step = 1 (the bit clock runs
     in every state), every other output 0, cond_out[0] = 0 (the
     shifter's input: RX while seeding, the feedback f after),
     cond_out[1] = 0
     ================================================================================== *)
  ; globals = [ set count1_step ]

  (* Next state and outputs *)
  ; body = (function
      (* ==================================================================================
         START: an edge centres the bit clock; the seed's shift count starts at the
         load.
         ================================================================================== *)
      | Start ->
        when_ edge_seen
          [ set comm_load
          ; next Sync ]

      (* ==================================================================================
         SYNC: eight received bits.
         ================================================================================== *)
      | Sync ->
        [ cond0 <-- rx ]                                              (* cond_out[0] = 0; if (rx) cond_out[0] = 1 *)
        @ if_ (tick &: shift_term)
            [ set shift_en                                        (* the eighth *)
            ; next Lat ]
        @@ when_ tick
             [ set shift_en
             ; next Sync ]

      (* ==================================================================================
         LAT: the prediction of the next bit into latched_in[0].
         ================================================================================== *)
      | Lat ->
        [ set sync_pin
        ; cond0 <-- (comm1 ^: comm2)                                  (* cond_out[0] = 0; if (comm1 != comm2) cond_out[0] = 1 *)
        ; set latch
        ; next Run ]

      (* ==================================================================================
         RUN: at the tick: does RX match the prediction?
         ================================================================================== *)
      | Run ->
        [ set sync_pin ]
        @ if_ (tick &: (rx ^: predicted))
            [ next Err ]
        @@ when_ tick
             [ next Ok ]

      (* ==================================================================================
         OK: advance the LFSR.
         ================================================================================== *)
      | Ok ->
        [ set sync_pin
        ; cond0 <-- (comm1 ^: comm2)                                  (* cond_out[0] = 0; if (comm1 != comm2) cond_out[0] = 1 *)
        ; set shift_en
        ; set count3_inc ]
        @ if_ win_end [ next Wend ] [ next Lat ]

      (* ==================================================================================
         ERR: the same, and count the error.
         ================================================================================== *)
      | Err ->
        [ set sync_pin
        ; set err_pin
        ; cond0 <-- (comm1 ^: comm2)                                  (* cond_out[0] = 0; if (comm1 != comm2) cond_out[0] = 1 *)
        ; set shift_en
        ; set count3_inc
        ; set count2_inc
        ; set err_count ]
        @ if_ win_end [ next Wend ] [ next Lat ]

      (* ==================================================================================
         WEND: the window is over: too many errors is a loss of sync.
         ================================================================================== *)
      | Wend ->
        [ set sync_pin
        ; cond0 <-- (comm1 ^: comm2)                                  (* cond_out[0] = 0; if (comm1 != comm2) cond_out[0] = 1 *)
        ; set latch ]                                                 (* as LAT does *)
        @ if_ too_many
            [ set host_irq                                        (* re-seed from the next edge *)
            ; set count2_inc
            ; set count2_dec
            ; set count3_clr
            ; next Start ]
            [ set count2_inc
            ; set count2_dec
            ; set count3_clr
            ; next Run ])
  }

let () =
  let argv = Sys.argv in
  let cfg = if Array.length argv > 1 then argv.(1) else "tinyqv32.cfg" in
  let dir = if Array.length argv > 2 then argv.(2) else "." in
  Prism_chroma.run ~cfg ~dir ~source:"prbs_chk.ml" chroma
