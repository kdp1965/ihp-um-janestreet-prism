(* ==================================================================================
   PRISM PS/2 host Chroma with CLK glitch rejection
   (2026-12-22: 24 states, unfractured; chroma_ps2_host is the 16-state
   one-shard version without it)

   The host side of a PS/2 port, what a keyboard or a mouse plugs into:
   it receives the device's bytes and sends it commands.  Both lines are
   open collector with a pull-up and the device makes the clock, always.
   An output means "pull the line low" (1 = the external buffer drives it
   low, 0 = released); the two line levels come back on ui_in pins.

     PRISM_SIGNAL    TT Pin        Function
     ============    ===========   ======================
     pin_out[0]      uo_out[1]     CLK pull-low
     cond_out[0]     uo_out[2]     DATA pull-low
     prism_in[2]     ui_in[2]      CLK level (the sampler's clock: falling edges)
     prism_in[3]     ui_in[3]      DATA level (the shifter's input)
                                   Not ui_in[1]: TinyQV samples it at reset.

   Why the extra states: on the test board a DATA transition couples a dip
   of a few hundred ns onto CLK (two high-impedance pulled-up lines side
   by side), and the sampler takes the dip for a clock edge; a byte 0xAA
   arrived as 0x5A or 0x56, one extra 1 where DATA went 1 -> 0, and every
   fourth frame failed its parity or stop check.  Here every falling edge
   the sampler reports is qualified before it is used: a Q state counts
   COMPARE clocks on count2 and then looks at the CLK level; still low, the
   edge was real and the bit is taken (or the next bit put out); high
   again, it was a glitch, the pending edge is cleared and the wait goes
   on.  COMPARE sets the qualifying time: longer than any dip, shorter
   than the time between the device's DATA change and its clock edge (the
   PS/2 minimum is 5 us; 120 clocks = 2 us at 60 MHz).  count2 is cleared
   in every other state, so it is free for this.

   From the device: start 0, eight bits LSB first, odd parity, stop 1, each
   valid as CLK falls.  The byte goes to the FIFO with the host interrupt
   when the parity is odd and the stop bit 1; anything else, or a frame
   that stops, is an error: interrupt, count3 + 1, nothing in the FIFO.

   To the device, on a toggle of host_in[0], the byte in K0 and its odd
   parity in bit 0 of K1 (the host makes it):
     CLK low for the time-out period (100 us or more): the device is held
     DATA low, CLK released: the request, which is the start bit
     on the device's falling edges: the eight bits, the parity, DATA
     released for the stop bit; on the next one DATA low is the device's
     acknowledge: host interrupt.  No acknowledge, or no clock: an error.
   A frame from the device that has begun is received first.

   Timers: count1 counts up, cleared by every falling edge of CLK, and
   wraps at PRELOAD: its terminal count is the time CLK is held low for a
   request and the time-out inside a frame.  Timer 2 (restarted as WAIT1
   is entered, one tick) is the longer time the device may take to make
   its first clock after a request (15 ms); a glitch while waiting returns
   to WAIT1 and restarts it.
   Parity received: the CRC unit with the polynomial 0x80 is a parity
   accumulator (chroma_spw_tx.v), CRC_EXPECTED = 0x80 for odd.

   Host side: CFG1 in_prev0 <- host_in[0] (8); CFG2 slot 17 = edge pending
   (code 15); CFG3 = SMP_EN | SMP_SRC(2) | SMP_FALL | SMP_TIMER; CRC_POLY =
   0x80, CRC_EXPECTED = 0x80; COMPARE = the qualifying time in clocks;
   PRELOAD = the time-out - 1; PRELOAD2 = the first-clock time | T2_RELOAD
   | T2_STATE(WAIT1, the state that drives pin_out[2]) | T2_ONESHOT; per
   command CONST = parity << 8 | byte.

   The Hardcaml rendering of chromas/chroma_ps2_host_deb.v (24 states;
   chromas/ps2_host.ml is the 16-state sibling).  The DATA bit in the
   sending states is `cond_out0 <-- ~:shift_data`: a conditional output
   is a LUT of the inputs, so the Verilog "1 then 0 if shift_data" idiom
   is one expression.
   ================================================================================== *)
open Hardcaml
open Prism_chroma
open Dsl

(* ==================================================================================
   States (a Q state qualifies the edge the state before it saw).  The
   declaration order is the state numbering and equals every localparam's
   value (STATE_IDLE = 0 ... STATE_ACK = 23).
   ================================================================================== *)
module States = struct
  type t =
    | Idle      (* STATE_IDLE     = 0 *)
    | Qstart    (* STATE_QSTART   = 1: from the device: an edge while idle *)
    | Start     (* STATE_START    = 2: is it a start bit? *)
    | Bit       (* STATE_BIT      = 3: a data bit *)
    | Qbit      (* STATE_QBIT     = 4 *)
    | Bits      (* STATE_BITS     = 5: eight? *)
    | Parity    (* STATE_PARITY   = 6: the parity bit *)
    | Qparity   (* STATE_QPARITY  = 7 *)
    | Stop      (* STATE_STOP     = 8: the stop bit *)
    | Qstop     (* STATE_QSTOP    = 9 *)
    | Check     (* STATE_CHECK    = 10: stop 1, parity odd: the byte *)
    | Error     (* STATE_ERROR    = 11 *)
    | Hold      (* STATE_HOLD     = 12: to the device: CLK low *)
    | Request   (* STATE_REQUEST  = 13: DATA low as well *)
    | Wait1     (* STATE_WAIT1    = 14: CLK released: the device's first clock *)
    | Qwait1    (* STATE_QWAIT1   = 15 *)
    | Send      (* STATE_SEND     = 16: a bit on DATA *)
    | Qsend     (* STATE_QSEND    = 17 *)
    | Sent      (* STATE_SENT     = 18: eight? *)
    | Sparity   (* STATE_SPARITY  = 19: the parity bit on DATA *)
    | Qsparity  (* STATE_QSPARITY = 20 *)
    | Sstop     (* STATE_SSTOP    = 21: DATA released: the stop bit *)
    | Qsstop    (* STATE_QSSTOP   = 22 *)
    | Ack       (* STATE_ACK      = 23: DATA low is the device's acknowledge *)
  [@@deriving sexp_of, compare, enumerate]
end

let chroma =
  let open Signal in
  let open States in
  let i = Tinyqv.inputs () and o = Tinyqv.outputs in

  (* ==================================================================================
     Inputs
     ================================================================================== *)
  let clk_level = i.pin_in.(2)        (* in_data[2]: the CLK line *)
  and data = i.pin_in.(3)             (* in_data[3]: the DATA line *)
  and shift_data = i.shift_data       (* in_data[7]: the bit to send *)
  and host0 = i.host_in0              (* in_data[8]: toggles: send K0 *)
  and timeout = i.count1_term         (* in_data[10]: count1_term: no clock for PRELOAD + 1 clocks *)
  and qualified = i.count2_cmp        (* in_data[11]: count2 >= COMPARE: the qualifying time is up *)
  and shift_term = i.shift_term       (* in_data[14]: eight bits since the comm load *)
  and in_prev0 = i.slot.(0)           (* in_data[16]: host_in[0] at the last command *)
  and pending = i.slot.(1)            (* in_data[17]: slot: CLK fell *)
  and parity_odd = i.crc_ok           (* in_data[22]: crc_ok (CRC_EXPECTED = 0x80) *)
  and first_late = i.slot_hi.(0) in   (* in_data[28]: timer 2: the device made no clock after the request *)

  (* ==================================================================================
     Outputs
     (the other out_data bits and cond_out[1] are unused by this chroma)
     ================================================================================== *)
  let clk_low = o.pin_out.(0)         (* out_data[0]:  pin_out[0]: pull CLK low *)
  and waiting = o.pin_out.(2)         (* out_data[2]:  pin_out[2]: marks WAIT1 (timer 2 restarts as it is entered) *)
  and latch = o.latch                 (* out_data[4]:  OUT_LATCH: clears "edge pending" *)
  and fifo_push = o.fifo_op           (* out_data[5]:  OUT_FIFO_WR_RD *)
  and count1_step = o.count1_step     (* out_data[6]:  OUT_COUNT1_INC_DEC: the time-out counts in every state *)
  and count1_clear = o.count1_load    (* out_data[7]:  OUT_COUNT1_CLEAR_LOAD *)
  and shift_en = o.shift              (* out_data[8]:  OUT_SHIFT (it clears "edge pending" too) *)
  and count2_inc = o.count2_inc       (* out_data[9]:  OUT_COUNT2_INC: the qualifying time counts in the Q states ... *)
  and count2_dec = o.count2_dec       (* out_data[10]: OUT_COUNT2_DEC: ... and both together clear count2 everywhere else *)
  and count3_inc = o.count3           (* out_data[11]: OUT_COUNT3: one more error *)
  and crc_clear = o.crc_clear         (* out_data[12]: OUT_CRC_CLEAR *)
  and crc_update = o.crc_update       (* out_data[13]: OUT_CRC_UPDATE: the bit on DATA into the parity *)
  and host_irq = o.host_irq           (* out_data[14]: OUT_HOST_INTERRUPT *)
  and comm_load = o.comm_load         (* out_data[16]: OUT_COMM_LOAD: comm <= K *)
  and ksel0 = o.k_sel0                (* out_data[18]: OUT_K_SEL0: K1, the parity to send *)
  and data_low = o.cond_out0 in       (* cond_out[0]: DATA pull-low (0 in every state unless set) *)

  (* ==================================================================================
     Configuration (as chroma_ps2_host)
     ================================================================================== *)
  let ctrl =
    Tinyqv.Cfg0.{ default with
                  shift_in_sel = 3;                (* SHIFT_IN_SEL = 3: DATA on ui_in[3] *)
                  mshift_en = false;               (* MSHIFT_EN = 0 *)
                  clr_not_load = true;             (* CLR_NOT_LOAD = 1: count1 is cleared, by the FSM and by the sampler *)
                  latch_in_out = false;            (* LATCH_IN_OUT = 0 *)
                  shift_en = true;                 (* SHIFT_EN = 1 *)
                  shift_dir = Lsb_first;           (* SHIFT_DIR = 1: LSB first *)
                  shift_wide = false;              (* SHIFT_24_EN = 0 *)
                  count32 = false;                 (* COUNT32 = 0 *)
                  count3_en = false;               (* COUNT3_EN = 0 *)
                  latch_en = true;                 (* LATCH2 = 1: OUT_LATCH enabled: it clears "edge pending" *)
                  count_up = true;                 (* COUNT_UP = 1: count1 counts up ... *)
                  wrap_preload = true;             (* WRAP_PRELOAD = 1: ... to PRELOAD: the time-out *)
                  shift_load_one = false;          (* SHIFT_LOAD_ONE = 0 *)
                  comm_load_one = false;           (* COMM_LOAD_ONE = 0: a comm load sets its shift count to 0 *)
                  in_sync = Two_flops;             (* IN_SYNC_SEL = 0 *)
                  crc_mode = Crc8;                 (* CRC_MODE = 1: CRC8: with the polynomial 0x80, the parity *)
                  crc_reflect = false;             (* CRC_REFLECT = 0 *)
                  fifo_dir = Rx;                   (* FIFO_DIR_TX = 0: the FSM pushes what the device sent *)
                  sema_set_wins = false;           (* SEMA_SET_WINS = 0 *)
                  crc_init_ones = false;           (* CRC_INIT_ONES = 0 *)
                  crc_xor_out = false;             (* CRC_XOR_OUT = 0 *)
                  crc_src = Shifter_input;         (* CRC_SRC_OUT = 0: the parity is over the bits shifted in *)
                  shift_in_cond = false;           (* SHIFT_IN_COND = 0 *)
                  flag_latch = false;              (* FLAG_LATCH = 0 *)
                  comm_load_k = true;              (* COMM_LOAD_K = 1: OUT_COMM_LOAD takes K[{out20, out18}] *)
                  fifo_sram = false }              (* FIFO_SRAM = 0 *)
  in
  { name = "chroma_ps2_host_deb"
  ; states = (module States)
  ; ctrl_reg = Tinyqv.Cfg0.to_int ctrl

  (* ==================================================================================
     PINMUX = {PIN_OFF x 5, UO2_SRC, UO1_SRC}: UO1_SRC = PIN_OUT0 (CLK
     pull-low), UO2_SRC = PIN_COND0 (DATA pull-low), uo_out[3..7] PIN_OFF
     ================================================================================== *)
  ; pinmux_reg = Tinyqv.Pinmux.to_int [ 1, Pin_out 0; 2, Cond_out 0 ]
  ; default_next = Idle                                            (* the default: arm *)

  (* ==================================================================================
     the defaults before the case: every output 0 except
       count1_step = 1  the time-out counts in every state
       count2_inc  = 1  with count2_dec: count2 cleared ...
       count2_dec  = 1  ... except in the Q states, which count
     cond_out[0] (DATA pull-low) = 0, cond_out[1] = 0
     ================================================================================== *)
  ; globals = [ set count1_step; set count2_inc; set count2_dec ]
  ; body = (function
      (* ==================================================================================
         IDLE: a frame from the device first, then the host's command.
         ================================================================================== *)
      | Idle ->
        if_ pending [ next Qstart ]
        @@ when_ (host0 ^: in_prev0)                               (* host0 != in_prev0 *)
             [ set count1_clear;                                   (* CLK low from here, for the time-out period *)
               next Hold ]

      (* ==================================================================================
         QSTART (from the device): CLK still low after the qualifying time: a
         real edge.
         ================================================================================== *)
      | Qstart ->
        [ clear count2_dec ]
        @ if_ (qualified &: ~:clk_level) [ next Start ]
        @@ when_ (qualified &: clk_level)                          (* a glitch *)
             [ set latch; next Idle ]

      (* ==================================================================================
         START: is it a start bit?
         ================================================================================== *)
      | Start ->
        if_ ~:data                                                 (* the start bit: parity and byte count from zero *)
          [ set latch; set crc_clear; set comm_load; next Bit ]
        @@ when_ data                                              (* not one: a clock with DATA high *)
             [ set latch; next Idle ]

      (* ==================================================================================
         BIT: a data bit.
         ================================================================================== *)
      | Bit ->
        if_ pending [ next Qbit ]
        @@ when_ timeout [ next Error ]

      (* ==================================================================================
         QBIT: qualifies the edge BIT saw: CLK still low after the qualifying time
         is the bit; high again, a glitch: back to BIT.
         ================================================================================== *)
      | Qbit ->
        [ clear count2_dec ]
        @ if_ (qualified &: ~:clk_level)                           (* the bit *)
            [ set shift_en; set crc_update; next Bits ]
        @@ when_ (qualified &: clk_level)                          (* a glitch *)
             [ set latch; next Bit ]

      (* ==================================================================================
         BITS: eight?
         ================================================================================== *)
      | Bits ->
        if_ shift_term [ next Parity ]
        @@ when_ ~:shift_term [ next Bit ]

      (* ==================================================================================
         PARITY: into the parity, not into the byte.
         ================================================================================== *)
      | Parity ->
        if_ pending [ next Qparity ]
        @@ when_ timeout [ next Error ]

      (* ==================================================================================
         QPARITY: qualifies the edge PARITY saw: CLK still low, the parity bit; high
         again, a glitch: back to PARITY.
         ================================================================================== *)
      | Qparity ->
        [ clear count2_dec ]
        @ if_ (qualified &: ~:clk_level)
            [ set latch; set crc_update; next Stop ]
        @@ when_ (qualified &: clk_level)
             [ set latch; next Parity ]

      (* ==================================================================================
         STOP: the stop bit.
         ================================================================================== *)
      | Stop ->
        if_ pending [ next Qstop ]
        @@ when_ timeout [ next Error ]

      (* ==================================================================================
         QSTOP: qualifies the edge STOP saw: CLK still low, to CHECK; high again, a
         glitch: back to STOP.
         ================================================================================== *)
      | Qstop ->
        [ clear count2_dec ]
        @ if_ (qualified &: ~:clk_level) [ next Check ]
        @@ when_ (qualified &: clk_level)
             [ set latch; next Stop ]

      (* ==================================================================================
         CHECK: stop 1, parity odd: the byte.
         ================================================================================== *)
      | Check ->
        if_ (data &: parity_odd)                                   (* the byte *)
          [ set latch; set fifo_push; set host_irq; next Idle ]
        @@ when_ (~:data |: ~:parity_odd) [ next Error ]

      (* ==================================================================================
         ERROR: both lines released.
         ================================================================================== *)
      | Error ->
        [ set latch; set host_irq; set count3_inc; next Idle ]

      (* ==================================================================================
         HOLD (to the device): CLK low: the device stops and listens.
         ================================================================================== *)
      | Hold ->
        [ set clk_low ]
        @ when_ timeout
            [ set comm_load;                                       (* K0: the byte *)
              next Request ]

      (* ==================================================================================
         REQUEST: DATA low before CLK goes; our own edge on CLK is not a bit.
         ================================================================================== *)
      | Request ->
        [ set clk_low; set data_low; set latch; next Wait1 ]

      (* ==================================================================================
         WAIT1: DATA low is the start bit; the device makes the clock.
         ================================================================================== *)
      | Wait1 ->
        [ set waiting; set data_low ]
        @ if_ pending [ next Qwait1 ]
        @@ when_ first_late [ next Error ]

      (* ==================================================================================
         QWAIT1: (a glitch re-enters WAIT1: timer 2 restarts)
         ================================================================================== *)
      | Qwait1 ->
        [ set data_low; clear count2_dec ]
        @ if_ (qualified &: ~:clk_level)                           (* CLK fell: the first data bit goes on DATA *)
            [ set latch; next Send ]
        @@ when_ (qualified &: clk_level)
             [ set latch; next Wait1 ]

      (* ==================================================================================
         SEND: the device takes the bit as CLK rises.
         ================================================================================== *)
      | Send ->
        [ data_low <-- ~:shift_data ]                              (* cond_out[0] = 1, 0 if shift_data: a 0 pulls DATA low *)
        @ if_ pending [ next Qsend ]
        @@ when_ timeout [ next Error ]

      (* ==================================================================================
         QSEND: qualifies the edge SEND saw: CLK still low, the bit was taken,
         shift; high again, a glitch: back to SEND.
         ================================================================================== *)
      | Qsend ->
        [ data_low <-- ~:shift_data; clear count2_dec ]
        @ if_ (qualified &: ~:clk_level)
            [ set shift_en; next Sent ]
        @@ when_ (qualified &: clk_level)
             [ set latch; next Send ]

      (* ==================================================================================
         SENT: eight?
         ================================================================================== *)
      | Sent ->
        [ data_low <-- ~:shift_data ]
        @ if_ shift_term                                           (* eight are out: the parity, from K1 *)
            [ set comm_load; set ksel0; next Sparity ]
        @@ when_ ~:shift_term [ next Send ]

      (* ==================================================================================
         SPARITY: the parity bit on DATA.
         ================================================================================== *)
      | Sparity ->
        [ data_low <-- ~:shift_data ]
        @ if_ pending [ next Qsparity ]
        @@ when_ timeout [ next Error ]

      (* ==================================================================================
         QSPARITY: qualifies the edge SPARITY saw: CLK still low, to SSTOP; high
         again, a glitch: back to SPARITY.
         ================================================================================== *)
      | Qsparity ->
        [ data_low <-- ~:shift_data; clear count2_dec ]
        @ if_ (qualified &: ~:clk_level)
            [ set latch; next Sstop ]
        @@ when_ (qualified &: clk_level)
             [ set latch; next Sparity ]

      (* ==================================================================================
         SSTOP: DATA released.
         ================================================================================== *)
      | Sstop ->
        if_ pending [ next Qsstop ]
        @@ when_ timeout [ next Error ]

      (* ==================================================================================
         QSSTOP: qualifies the edge SSTOP saw: CLK still low, to ACK; high again, a
         glitch: back to SSTOP.
         ================================================================================== *)
      | Qsstop ->
        [ clear count2_dec ]
        @ if_ (qualified &: ~:clk_level) [ next Ack ]
        @@ when_ (qualified &: clk_level)
             [ set latch; next Sstop ]

      (* ==================================================================================
         ACK: DATA low is the device's acknowledge.
         ================================================================================== *)
      | Ack ->
        if_ ~:data                                                 (* the device has it *)
          [ set latch; set host_irq; next Idle ]
        @@ when_ data [ next Error ])
  }

let () =
  let argv = Sys.argv in
  let cfg = if Array.length argv > 1 then argv.(1) else "tinyqv32.cfg" in
  let dir = if Array.length argv > 2 then argv.(2) else "." in
  Prism_chroma.run ~cfg ~dir ~source:"ps2_host_deb.ml" chroma
