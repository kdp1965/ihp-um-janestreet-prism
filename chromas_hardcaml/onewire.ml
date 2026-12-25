(* ==================================================================================
   PRISM 1-Wire master Chroma

   A Dallas / Maxim 1-Wire controller through one external open-drain
   buffer: cond_out[0] = 1 pulls DQ low, the line level comes back on
   ui_in[0] (the shifter input).  Standard-speed timing from two timers:

     count1  = one unit u (PRELOAD + 1 clocks; 5.5 us = PRELOAD 329 at
               60 MHz), counted in count2 against COMPARE = 12 (66 us):
               write-0 low, the slot length and the presence sample
     timer 2 = the reset pulse: PRELOAD2 = 480 us with restart on entry
               into RESET_LOW (T2_RELOAD | T2_STATE(1), free-running), so
               its first tick ends the low and its second, 480 us after
               the release, ends the presence window

     slot   write 1: low 1u, released to 12u        (6 us / 66 us)
            write 0: low 12u, released 1u           (66 us + 6 us recovery)
            read:    low 1u, released, DQ sampled at 2u (11 us), to 12u
     reset  low 480 us, released; DQ sampled at 66 us: low = presence,
            latched into FLAGS[7] (latched_in[1]); interrupt at 960 us

   Bits go LSB first.  Host side (shard 0 unfractured, both FIFOs):
     - host_in[0] = 1 starts a session: reset + presence, then bytes from
       FIFO B (shard 1's window, TX) are written as they arrive; while
       host_in[1] = 1 and FIFO B is empty, bytes are read into FIFO A
       (own, RX) until host_in[1] drops - the host reads FIFO A's count
       and stops after the bytes it wants; host_in[0] = 0 ends the session
     - CONST K0 = 0 (the read shift register's seed)
     - PRELOAD, COMPARE = 12, PRELOAD2 as above

     PRISM_SIGNAL    TT Pin        Function
     ============    ===========   ======================
     cond_out[0]     uo_out[1]     DQ pull-low (1 = drive DQ low)
     prism_in[0]     ui_in[0]      DQ level

   The Hardcaml rendering of chromas/chroma_onewire.v (16 states).
   STATE_LOOP_A's bare "else next_state = STATE_LOOP_B" ("INC: B loops
   back here") is the dialect's inc, written `inc`: when LOOP_B then
   matches nothing (host0 still set) the machine RETURNS to LOOP_A through
   the auto-loop, which is how A and B alternate; a plain `next` would not
   be equivalent.
   ================================================================================== *)
open Hardcaml
open Prism_chroma
open Dsl

(* ==================================================================================
   States (the order is the state numbering = the Verilog localparams,
   STATE_IDLE = 0 ... STATE_RD_LAST = 15)
   ================================================================================== *)
module States = struct
  type t =
    | Idle        (* STATE_IDLE      = 0 *)
    | Reset_low   (* STATE_RESET_LOW = 1:  DQ low until timer 2 ticks (480 us); T2_STATE = 1 *)
    | Pres_wait   (* STATE_PRES_WAIT = 2:  released; sample presence at 12u *)
    | Pres_end    (* STATE_PRES_END  = 3:  wait for timer 2's second tick *)
    | Loop_a      (* STATE_LOOP_A    = 4:  write a byte, or read one; else ... *)
    | Loop_b      (* STATE_LOOP_B    = 5:  ... session over?  (alternates with A) *)
    | Bit_disp    (* STATE_BIT_DISP  = 6:  write: which slot for this bit *)
    | W1_low      (* STATE_W1_LOW    = 7:  write 1: low 1u *)
    | W0_low      (* STATE_W0_LOW    = 8:  write 0: low 12u *)
    | W_rec       (* STATE_W_REC     = 9:  write 0: released 1u *)
    | W_rest      (* STATE_W_REST    = 10: write 1: released to 12u *)
    | Bit_end     (* STATE_BIT_END   = 11: next bit or byte done *)
    | Rd_low      (* STATE_RD_LOW    = 12: read: low 1u *)
    | Rd_rel      (* STATE_RD_REL    = 13: read: released 1u, then sample (shift) *)
    | Rd_rest     (* STATE_RD_REST   = 14: read: to 12u, next bit *)
    | Rd_last     (* STATE_RD_LAST   = 15: read: to 12u, byte into FIFO A *)
  [@@deriving sexp_of, compare, enumerate]
end

let chroma =
  let open Signal in
  let open States in
  let i = Tinyqv.inputs () and o = Tinyqv.outputs in

  (* ==================================================================================
     Inputs (in_data[k] of the Verilog)
     ================================================================================== *)
  let dq = i.pin_in.(0)               (* in_data[0]:  DQ level *)
  and shift_data = i.shift_data       (* in_data[7]:  comm LSB: the bit to write *)
  and host0 = i.host_in0              (* in_data[8]:  session *)
  and host1 = i.host_in1              (* in_data[9]:  read while set *)
  and count1_zero = i.count1_term     (* in_data[10]: a unit elapsed *)
  and count2_cmp = i.count2_cmp       (* in_data[11]: 12 units *)
  and shift_zero = i.shift_term       (* in_data[14]: the last bit of the byte *)
  and fifo_b_empty = i.fifo_b_e       (* in_data[26]: fifo_b_empty *)
  and t2_tick = i.slot_hi.(0) in      (* in_data[28]: timer 2 (default slot value) *)

  (* ==================================================================================
     Outputs (out_data[k] / cond_out[k] of the Verilog)
     (the other out_data bits are unused by this chroma; 18, 20 = K select 0 -> K0)
     ================================================================================== *)
  let latch_flag = o.latch            (* out_data[4]:  OUT_LATCH: presence into latched_in[1] *)
  and fifo_op = o.fifo_op             (* out_data[5]:  fifo_op *)
  and count1_dec = o.count1_step      (* out_data[6]:  count1_dec *)
  and count1_load = o.count1_load     (* out_data[7]:  count1_load *)
  and shift_en = o.shift              (* out_data[8]:  shift_en *)
  and count2_inc = o.count2_inc       (* out_data[9]:  count2_inc *)
  and count2_dec = o.count2_dec       (* out_data[10]: OUT_COUNT2_DEC (with inc: clear count2) *)
  and host_irq = o.host_irq           (* out_data[14]: host_irq *)
  and push_pop = o.sema_clear         (* out_data[15]: push_pop *)
  and comm_load = o.comm_load         (* out_data[16]: OUT_COMM_LOAD: comm <= K0 *)
  and dq_low = o.cond_out0            (* cond_out[0]: DQ pull-low; its default 0 = DQ released *)
  and presence = o.cond_out1 in       (* cond_out[1]: presence = DQ low, latched into latched_in[1] *)

  (* ==================================================================================
     Configuration (CFG0): the fields the Verilog localparams set to 1,
     everything else at its default (0):
       SHIFT_IN_SEL 0 (DQ on ui_in[0]), MSHIFT_EN 0, CLR_NOT_LOAD 0,
       LATCH_IN_OUT 0, SHIFT_24_EN 0, COUNT32 0, COUNT3_EN 0 (pin_out[3] is
       count3's second command bit (was the count2 decrement enable)),
       COUNT_UP 0, WRAP_PRELOAD 0, SHIFT_LOAD_ONE 0, IN_SYNC_SEL 0,
       CRC_MODE 0, CRC_REFLECT 0, FIFO_DIR_TX 0 (FIFO A is RX: the bytes
       read), SEMA_SET_WINS 0, CRC_INIT_ONES 0, CRC_XOR_OUT 0, CRC_SRC_OUT
       0, SHIFT_IN_COND 0, FIFO_SRAM 0
     ================================================================================== *)
  let ctrl =
    Tinyqv.Cfg0.{ default with
                  shift_in_sel = 0              (* SHIFT_IN_SEL = 0: DQ on ui_in[0] *)
                ; shift_en = true               (* SHIFT_EN *)
                ; shift_dir = Lsb_first         (* SHIFT_DIR = 1: LSB first *)
                ; latch_en = true               (* LATCH2: OUT_LATCH enabled (presence into latched_in) *)
                ; comm_load_one = true          (* COMM_LOAD_ONE: a pop / K load counts the first bit *)
                ; fifo_dir = Rx                 (* FIFO_DIR_TX = 0: FIFO A is RX: the bytes read *)
                ; flag_latch = true             (* FLAG_LATCH: OUT_LATCH stores {cond_out[1], cond_out[0]} *)
                ; comm_load_k = true }          (* COMM_LOAD_K: reads seed comm from K0 *)
  in
  { name = "chroma_onewire"
  ; states = (module States)
  ; ctrl_reg = Tinyqv.Cfg0.to_int ctrl

  (* ==================================================================================
     uo_out[7:1] sources, 3 bits per pin: UO2..UO7 = PIN_OFF
     ================================================================================== *)
  ; pinmux_reg = Tinyqv.Pinmux.to_int [ 1, Cond_out 0 ]               (* UO1_SRC = PIN_COND0: DQ pull-low *)
  ; default_next = Idle                                               (* default: next_state = STATE_IDLE *)

  (* ==================================================================================
     the defaults before the case: every output 0, cond_out[0] = 0 (DQ
     released), cond_out[1] = 0
     ================================================================================== *)
  ; globals = []

  (* Next state and outputs *)
  ; body = (function
      (* ==================================================================================
         IDLE: host_in[0] = 1 starts a session: to RESET_LOW.
         ================================================================================== *)
      | Idle ->
        when_ host0 [ next Reset_low ]                                (* timer 2 restarts on this entry *)

      (* ==================================================================================
         RESET_LOW: DQ low until timer 2 ticks (480 us); T2_STATE = 1. The reset
         sequence: low until timer 2 ticks, release, sample presence at 12u.
         ================================================================================== *)
      | Reset_low ->
        [ set dq_low ]
        @ when_ t2_tick
            [ set count2_inc
            ; set count2_dec                                          (* inc + dec = clear count2 *)
            ; set count1_load
            ; next Pres_wait ]

      (* ==================================================================================
         PRES_WAIT: released; sample presence at 12u.
         ================================================================================== *)
      | Pres_wait ->
        [ presence <-- ~:dq                                           (* presence = DQ low ... (cond_out[1] = 0; if (!dq) cond_out[1] = 1) *)
        ; set count1_dec ]
        @ if_ (count1_zero &: count2_cmp)
            [ set latch_flag                                          (* ... latched here into latched_in[1] *)
            ; next Pres_end ]
        @@ when_ count1_zero
             [ set count2_inc; set count1_load; next Pres_wait ]

      (* ==================================================================================
         PRES_END: wait for timer 2's second tick.
         ================================================================================== *)
      | Pres_end ->
        when_ t2_tick                                                 (* 480 us after the release *)
          [ set host_irq; next Loop_a ]

      (* ==================================================================================
         LOOP_A: write a byte, or read one; else ... The session loop: A and B
         alternate (A falls through to B).
         ================================================================================== *)
      | Loop_a ->
        if_ ~:fifo_b_empty                                            (* a byte to write *)
          [ set fifo_op; set push_pop; next Bit_disp ]
        @@ elif host1                                                 (* a byte to read *)
             [ set comm_load                                          (* comm <= K0, first bit counted *)
             ; set count2_inc
             ; set count2_dec                                         (* inc + dec = clear count2 *)
             ; set count1_load
             ; next Rd_low ]
        @@ [ inc ]                                                    (* else next_state = STATE_LOOP_B: INC: B loops back here *)

      (* ==================================================================================
         LOOP_B: ... session over?  (alternates with A)
         ================================================================================== *)
      | Loop_b ->
        when_ ~:host0 [ next Idle ]                                   (* session over *)

      (* ==================================================================================
         BIT_DISP: write: which slot for this bit (the first of the write-slot
         states).
         ================================================================================== *)
      | Bit_disp ->
        if_ shift_data
          [ set count2_inc
          ; set count2_dec                                            (* inc + dec = clear count2 *)
          ; set count1_load
          ; next W1_low ]
        @@ when_ ~:shift_data
             [ set count2_inc
             ; set count2_dec                                         (* inc + dec = clear count2 *)
             ; set count1_load
             ; next W0_low ]

      (* ==================================================================================
         W1_LOW: 1: low for one unit.
         ================================================================================== *)
      | W1_low ->
        [ set dq_low; set count1_dec ]
        @ when_ count1_zero
            [ set count2_inc; set count1_load; next W_rest ]

      (* ==================================================================================
         W0_LOW: 0: low for 12 units.
         ================================================================================== *)
      | W0_low ->
        [ set dq_low; set count1_dec ]
        @ if_ (count1_zero &: count2_cmp)
            [ set count1_load; next W_rec ]
        @@ when_ count1_zero
             [ set count2_inc; set count1_load; next W0_low ]

      (* ==================================================================================
         W_REC: recovery: released one unit.
         ================================================================================== *)
      | W_rec ->
        [ set count1_dec ]
        @ when_ count1_zero [ next Bit_end ]

      (* ==================================================================================
         W_REST: released to the end of the slot.
         ================================================================================== *)
      | W_rest ->
        [ set count1_dec ]
        @ if_ (count1_zero &: count2_cmp) [ next Bit_end ]
        @@ when_ count1_zero
             [ set count2_inc; set count1_load; next W_rest ]

      (* ==================================================================================
         BIT_END: next bit or byte done.
         ================================================================================== *)
      | Bit_end ->
        if_ shift_zero                                                (* that was bit 7 *)
          [ next Loop_a ]
        @@ when_ ~:shift_zero
             [ set shift_en                                           (* next bit *)
             ; next Bit_disp ]

      (* ==================================================================================
         RD_LOW: read: low 1u. The read slots: low 1u, released, sample at 2u, to
         12u.
         ================================================================================== *)
      | Rd_low ->
        [ set dq_low; set count1_dec ]
        @ when_ count1_zero
            [ set count2_inc; set count1_load; next Rd_rel ]

      (* ==================================================================================
         RD_REL: read: released 1u, then sample (shift).
         ================================================================================== *)
      | Rd_rel ->
        [ set count1_dec ]
        @ if_ (count1_zero &: shift_zero)                             (* bit 7: the byte completes with this shift *)
            [ set shift_en; set count2_inc; set count1_load; next Rd_last ]
        @@ when_ count1_zero
             [ set shift_en                                           (* DQ into comm *)
             ; set count2_inc
             ; set count1_load
             ; next Rd_rest ]

      (* ==================================================================================
         RD_REST: read: to 12u, next bit.
         ================================================================================== *)
      | Rd_rest ->
        [ set count1_dec ]
        @ if_ (count1_zero &: count2_cmp)
            [ set count2_inc
            ; set count2_dec                                          (* inc + dec = clear count2 *)
            ; set count1_load
            ; next Rd_low ]
        @@ when_ count1_zero
             [ set count2_inc; set count1_load; next Rd_rest ]

      (* ==================================================================================
         RD_LAST: read: to 12u, byte into FIFO A.
         ================================================================================== *)
      | Rd_last ->
        [ set count1_dec ]
        @ if_ (count1_zero &: count2_cmp)
            [ set fifo_op                                             (* the byte into FIFO A *)
            ; next Loop_a ]
        @@ when_ count1_zero
             [ set count2_inc; set count1_load; next Rd_last ])
  }

let () =
  let argv = Sys.argv in
  let cfg = if Array.length argv > 1 then argv.(1) else "tinyqv32.cfg" in
  let dir = if Array.length argv > 2 then argv.(2) else "." in
  Prism_chroma.run ~cfg ~dir ~source:"onewire.ml" chroma
