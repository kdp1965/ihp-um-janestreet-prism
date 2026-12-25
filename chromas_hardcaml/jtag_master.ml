(* ==================================================================================
   PRISM JTAG master Chroma (2026-09-29: 14 states)

   A JTAG (IEEE 1149.1) controller: it makes TCK, walks the target's TAP
   with TMS and shifts IR / DR bits out on TDI while the bits on TDO come
   back.  Unfractured (shard 0 owns both FIFOs), built like the SPI master.

     PRISM_SIGNAL    TT Pin        Function
     ============    ===========   ======================
     pin_out[0]      uo_out[1]     TCK (idle low)
     cond_out[0]     uo_out[2]     TMS
     shift_data      uo_out[3]     TDI (comm bit 0: LSB first)
     prism_in[2]     ui_in[2]      TDO

   One operation is N bits, 1 .. 256: the host writes LIMIT3 = N - 1, the
   bytes to shift out into FIFO B (LSB first, ceil(N / 8) of them), picks the
   mode on host_in[1] and toggles host_in[0].  The bits sampled on TDO come
   back in FIFO A, one byte per byte sent, and the host interrupt marks the
   end.  The modes:

     host_in[1] = 1  WALK: the bytes are a TMS pattern, TDI follows it (the
                     TAP ignores TDI outside its shift states).  Five ones =
                     Test-Logic-Reset; 0 = Run-Test/Idle; from there 1,0,0 =
                     Shift-DR and 1,1,0,0 = Shift-IR; from Exit1 1,0 =
                     Update and back to Run-Test/Idle
     host_in[1] = 0  SCAN: the bytes are TDI; TMS is 0 and, with COMPARE = 0,
                     1 on the last bit, which leaves the shift state for
                     Exit1.  COMPARE != 0 keeps TMS at 0 on the last bit too:
                     the TAP stays in its shift state and the next operation
                     continues the scan (registers longer than 256 bits,
                     or than the FIFOs hold)

   Timing: TDI and TMS change when TCK falls and the target takes them when
   it rises, half a period later.  TDO is sampled at the end of the TCK-high
   half, through the input synchroniser: with its two flops the half period
   must be three clocks or more (PRELOAD >= 2: 10 MHz at 60 MHz), with one
   flop or none (CFG0[19:18] = 1 / 2) two clocks (15 MHz), for a target that
   answers within a clock.  Between two bytes TCK stays low for two more
   clocks (the push and the pop).  Every waiting state has two legs at most:
   the last bit of an operation has a TCK-high state of its own, chosen in
   the TCK-low state (a third leg would become an INC state that alternates
   with the first and sees the terminal count on every other clock only).

   A last byte of k < 8 bits comes back in the top of its FIFO A byte: the
   host shifts it right by 8 - k.  FIFO B running dry ends the operation
   early (the interrupt comes, COUNT3 holds the bits done).

   Host side: CFG1 in_prev0 <- host_in[0] (8); shard 1's CFG0 = FIFO_DIR_TX
   (FIFO B sends); PRELOAD = half TCK period - 1; LIMIT3 = N - 1; COMPARE =
   0 (exit on the last bit) or 1 (stay).

   The Hardcaml rendering of chromas/chroma_jtag_master.v (14 states in
   the Verilog, 15 rows).  STATE_NEXT has FOUR conditional legs, which no
   row holds: yosys-prism SPILLS legs 3-4 into an extra row right after
   it, reached by inc, and that row returns to STATE_NEXT when nothing
   matches (a two-clock poll); every later state's row is its localparam
   + 1.  The port reproduces that by hand: Next_byte holds legs 1-2 and
   `inc`, Next_spill legs 3-4 with no else.  The Verilog's STATE_NEXT is
   Next_byte here (Next is the DSL's own constructor).
   ================================================================================== *)
open Hardcaml
open Prism_chroma
open Dsl

(* ==================================================================================
   States (the order is the state numbering; from Next_spill on the row
   is the Verilog localparam + 1, as in yosys-prism's table)
   ================================================================================== *)
module States = struct
  type t =
    | Idle        (* STATE_IDLE     = 4'd0,  row 0 *)
    | Next_byte   (* STATE_NEXT     = 4'd1,  row 1:  byte boundary: pop the next byte, by mode (legs 1-2) *)
    | Next_spill  (* yosys-prism's spilled row 2: STATE_NEXT's legs 3-4; no match returns to Next_byte *)
    | Scan_l      (* STATE_SCAN_L   = 4'd2,  row 3:  scan, TCK low: TMS 1 on the last bit *)
    | Scan_h      (* STATE_SCAN_H   = 4'd3,  row 4:  scan, TCK high; the shift at its end *)
    | Scan_hl     (* STATE_SCAN_HL  = 4'd4,  row 5:  scan, TCK high of the last bit *)
    | Stay_l      (* STATE_STAY_L   = 4'd5,  row 6:  scan that stays in the shift state: TMS 0 throughout *)
    | Stay_h      (* STATE_STAY_H   = 4'd6,  row 7 *)
    | Stay_hl     (* STATE_STAY_HL  = 4'd7,  row 8 *)
    | Walk_l      (* STATE_WALK_L   = 4'd8,  row 9:  walk: TMS is the bit itself *)
    | Walk_h      (* STATE_WALK_H   = 4'd9,  row 10 *)
    | Walk_hl     (* STATE_WALK_HL  = 4'd10, row 11 *)
    | Byte_end    (* STATE_BYTE_END = 4'd11, row 12: push the byte received, more to come *)
    | Last_end    (* STATE_LAST_END = 4'd12, row 13: push the last byte *)
    | Done        (* STATE_DONE     = 4'd13, row 14: host interrupt *)
  [@@deriving sexp_of, compare, enumerate]
end

let chroma =
  let open Signal in
  let open States in
  let i = Tinyqv.inputs () and o = Tinyqv.outputs in

  (* ==================================================================================
     Inputs (in_data[k] of the Verilog)
     ================================================================================== *)
  let shift_data = i.shift_data       (* in_data[7]:  the bit on TDI *)
  and host0 = i.host_in0              (* in_data[8]:  toggles: start *)
  and host1 = i.host_in1              (* in_data[9]:  1 = walk, 0 = scan *)
  and count1_zero = i.count1_term     (* in_data[10]: half period done *)
  and leave = i.count2_cmp            (* in_data[11]: count2 (0) >= COMPARE: COMPARE = 0, the last bit leaves the shift state *)
  and shift_term = i.shift_term       (* in_data[14]: the eighth bit of the byte *)
  and in_prev0 = i.slot.(0)           (* in_data[16]: host_in[0] at the last start *)
  and fifo_b_empty = i.fifo_b_e       (* in_data[26]: fifo_b_empty *)
  and last = i.slot_hi.(1) in         (* in_data[29]: count3 >= LIMIT3: the last bit of the operation *)

  (* ==================================================================================
     Outputs (out_data[k] / cond_out[k] of the Verilog)
     (the other out_data bits are unused by this chroma; cond_out[1] = 0)
     ================================================================================== *)
  let tck = o.pin_out.(0)             (* out_data[0]:  pin_out[0]: TCK *)
  and count3_hi = o.pin_out.(3)       (* out_data[3]:  pin_out[3]: count3 command bit 1 (10 = clear) *)
  and fifo_op = o.fifo_op             (* out_data[5]:  OUT_FIFO_WR_RD *)
  and count1_dec = o.count1_step      (* out_data[6]:  count1_dec *)
  and count1_load = o.count1_load     (* out_data[7]:  count1_load *)
  and shift_en = o.shift              (* out_data[8]:  shift_en *)
  and count2_inc = o.count2_inc       (* out_data[9]:  count2_inc *)
  and count2_dec = o.count2_dec       (* out_data[10]: with inc: clear count2 *)
  and count3_lo = o.count3            (* out_data[11]: OUT_COUNT3: command bit 0 (01 = +1) *)
  and host_irq = o.host_irq           (* out_data[14]: host_irq *)
  and push_pop = o.sema_clear         (* out_data[15]: OUT_FIFO_PUSH_POP: 1 = FIFO B (pop), 0 = FIFO A (push) *)
  and tms = o.cond_out0 in            (* cond_out[0]: TMS (default 0) *)

  (* ==================================================================================
     Configuration (CFG0): the fields the Verilog localparams set,
     everything else at its default (0):
       MSHIFT_EN 0, CLR_NOT_LOAD 0, LATCH_IN_OUT 0, SHIFT_24_EN 0, COUNT32
       0, LATCH2 0, COUNT_UP 0, WRAP_PRELOAD 0, SHIFT_LOAD_ONE 0,
       IN_SYNC_SEL 0 (two flops), CRC_MODE 0, CRC_REFLECT 0, FIFO_DIR_TX 0
       (FIFO A is RX: the TDO bytes), SEMA_SET_WINS 0, CRC_INIT_ONES 0,
       CRC_XOR_OUT 0, CRC_SRC_OUT 0, SHIFT_IN_COND 0, FLAG_LATCH 0,
       COMM_LOAD_K 0, FIFO_SRAM 0
     ================================================================================== *)
  let ctrl =
    Tinyqv.Cfg0.{ default with
                  shift_in_sel = 2              (* SHIFT_IN_SEL = 2: TDO on ui_in[2] *)
                ; shift_en = true               (* SHIFT_EN *)
                ; shift_dir = Lsb_first         (* SHIFT_DIR = 1: LSB first *)
                ; count3_en = true              (* COUNT3_EN: pin_out[3] is count3's second command bit *)
                ; comm_load_one = true          (* COMM_LOAD_ONE: a pop counts the first bit: shift_term on the eighth *)
                ; in_sync = Two_flops           (* IN_SYNC_SEL = 0: two flops *)
                ; fifo_dir = Rx }               (* FIFO_DIR_TX = 0: FIFO A is RX: the TDO bytes *)
  in
  { name = "chroma_jtag_master"
  ; states = (module States)
  ; ctrl_reg = Tinyqv.Cfg0.to_int ctrl

  (* ==================================================================================
     PINMUX = {PIN_OFF, PIN_OFF, PIN_OFF, PIN_OFF, UO3_SRC, UO2_SRC, UO1_SRC}
     ================================================================================== *)
  ; pinmux_reg = Tinyqv.Pinmux.to_int [ 1, Pin_out 0                  (* UO1_SRC = PIN_OUT0:  TCK *)
                                      ; 2, Cond_out 0                 (* UO2_SRC = PIN_COND0: TMS *)
                                      ; 3, Shift_bit ]                (* UO3_SRC = PIN_SHIFT: TDI *)
  ; default_next = Idle                                               (* default: next_state = STATE_IDLE *)

  (* ==================================================================================
     the defaults before the case: every output 0, cond_out[0] = 0 (TMS),
     cond_out[1] = 0
     ================================================================================== *)
  ; globals = []

  (* Next state and outputs *)
  ; body = (function
      (* ==================================================================================
         IDLE: row 0: a toggle of host_in[0] starts an operation (the bit count and
         the mode flag from zero).
         ================================================================================== *)
      | Idle ->
        when_ (host0 ^: in_prev0)                                     (* start: the bit count and the mode flag from zero *)
          [ set count3_hi                                             (* count3 <= 0 *)
          ; set count2_inc
          ; set count2_dec                                            (* count2 <= 0 *)
          ; next Next_byte ]

      (* ==================================================================================
         NEXT (Next_byte): the next byte, by mode: a byte boundary, pop the next
         byte.  Legs 1-2 here; legs 3-4 are in the spilled row.
         ================================================================================== *)
      | Next_byte ->
        if_ fifo_b_empty                                              (* nothing to send: the operation ends here *)
          [ next Done ]
        @@ elif host1
             [ set fifo_op; set push_pop; set count1_load; next Walk_l ]
        @@ [ inc ]                                                    (* legs 3-4 are in the spilled row: inc, and it returns here *)

      (* ==================================================================================
         NEXT_SPILL: yosys-prism's spilled row 2: STATE_NEXT's legs 3-4; no match
         returns to Next_byte.
         ================================================================================== *)
      | Next_spill ->
        if_ (~:host1 &: leave)
          [ set fifo_op; set push_pop; set count1_load; next Scan_l ]
        @@ when_ (~:host1 &: ~:leave)
             [ set fifo_op; set push_pop; set count1_load; next Stay_l ]
        (* no else: no match -> the auto-loop returns to Next_byte *)

      (* ==================================================================================
         SCAN_L: TCK low; the last bit takes its own high state (scan: TDI from the
         byte, TMS 1 on the last bit).
         ================================================================================== *)
      | Scan_l ->
        [ tms <-- last                                                (* TMS: 1 on the last bit *)
        ; set count1_dec ]
        @ if_ (count1_zero &: last)
            [ set count1_load; next Scan_hl ]
        @@ when_ count1_zero
             [ set count1_load; next Scan_h ]

      (* ==================================================================================
         SCAN_H: TCK high; TDO is taken at its end (the shift at its end).
         ================================================================================== *)
      | Scan_h ->
        [ set tck; set count1_dec ]
        @ if_ (count1_zero &: shift_term)                             (* the eighth bit of a byte *)
            [ set shift_en; set count3_lo; next Byte_end ]
        @@ when_ count1_zero
             [ set shift_en; set count3_lo; set count1_load; next Scan_l ]

      (* ==================================================================================
         SCAN_HL: TCK high of the last bit.
         ================================================================================== *)
      | Scan_hl ->
        [ set tms                                                     (* TMS 1: the last bit leaves the shift state *)
        ; set tck
        ; set count1_dec ]
        @ when_ count1_zero
            [ set shift_en; next Last_end ]

      (* ==================================================================================
         STAY_L: TCK low; the last bit takes its own high state (a scan that stays
         in the shift state: TMS 0 on the last bit too, the next operation
         continues).
         ================================================================================== *)
      | Stay_l ->
        [ set count1_dec ]
        @ if_ (count1_zero &: last)
            [ set count1_load; next Stay_hl ]
        @@ when_ count1_zero
             [ set count1_load; next Stay_h ]

      (* ==================================================================================
         STAY_H: TCK high; TDO is taken at its end.
         ================================================================================== *)
      | Stay_h ->
        [ set tck; set count1_dec ]
        @ if_ (count1_zero &: shift_term)                             (* the eighth bit of a byte *)
            [ set shift_en; set count3_lo; next Byte_end ]
        @@ when_ count1_zero
             [ set shift_en; set count3_lo; set count1_load; next Stay_l ]

      (* ==================================================================================
         STAY_HL: TCK high of the last bit.
         ================================================================================== *)
      | Stay_hl ->
        [ set tck; set count1_dec ]
        @ when_ count1_zero
            [ set shift_en; next Last_end ]

      (* ==================================================================================
         WALK_L: TCK low; the last bit takes its own high state (walk: TMS is the
         bit itself).
         ================================================================================== *)
      | Walk_l ->
        [ tms <-- shift_data                                          (* TMS = the pattern bit *)
        ; set count1_dec ]
        @ if_ (count1_zero &: last)
            [ set count1_load; next Walk_hl ]
        @@ when_ count1_zero
             [ set count1_load; next Walk_h ]

      (* ==================================================================================
         WALK_H: TCK high; TDO is taken at its end.
         ================================================================================== *)
      | Walk_h ->
        [ tms <-- shift_data                                          (* TMS = the pattern bit *)
        ; set tck
        ; set count1_dec ]
        @ if_ (count1_zero &: shift_term)                             (* the eighth bit of a byte *)
            [ set shift_en; set count3_lo; next Byte_end ]
        @@ when_ count1_zero
             [ set shift_en; set count3_lo; set count1_load; next Walk_l ]

      (* ==================================================================================
         WALK_HL: TCK high of the last bit.
         ================================================================================== *)
      | Walk_hl ->
        [ tms <-- shift_data                                          (* TMS = the pattern bit *)
        ; set tck
        ; set count1_dec ]
        @ when_ count1_zero
            [ set shift_en; next Last_end ]

      (* ==================================================================================
         BYTE_END: a byte boundary: push the byte received to FIFO A, more to come.
         ================================================================================== *)
      | Byte_end ->
        [ set fifo_op; next Next_byte ]

      (* ==================================================================================
         LAST_END: push the last byte.
         ================================================================================== *)
      | Last_end ->
        [ set fifo_op; next Done ]

      (* ==================================================================================
         DONE: host interrupt.
         ================================================================================== *)
      | Done ->
        [ set host_irq; next Idle ])
  }

let () =
  let argv = Sys.argv in
  let cfg = if Array.length argv > 1 then argv.(1) else "tinyqv32.cfg" in
  let dir = if Array.length argv > 2 then argv.(2) else "." in
  Prism_chroma.run ~cfg ~dir ~source:"jtag_master.ml" chroma
