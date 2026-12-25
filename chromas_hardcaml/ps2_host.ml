(* ==================================================================================
   PRISM PS/2 host Chroma (2026-09-29: 16 states, one shard)

   The host side of a PS/2 port, what a keyboard or a mouse plugs into:
   it receives the device's bytes and sends it commands.  Both lines are
   open collector with a pull-up and the device makes the clock, always.
   An output means "pull the line low" (1 = the external buffer drives it
   low, 0 = released); the two line levels come back on ui_in pins.

     PRISM_SIGNAL    TT Pin        Function
     ============    ===========   ======================
     pin_out.(0)     uo_out[1]     CLK pull-low
     cond_out0       uo_out[2]     DATA pull-low
     pin_in.(2)      ui_in[2]      CLK level (the sampler's clock: falling edges)
     pin_in.(3)      ui_in[3]      DATA level (the shifter's input)
                                   Not ui_in[1]: TinyQV samples it at reset.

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
   request and the time-out inside a frame.  Timer 2 (restarted as Wait1
   is entered, one tick) is the longer time the device may take to make
   its first clock after a request (15 ms).
   Parity received: the CRC unit with the polynomial 0x80 is a parity
   accumulator (chroma_spw_tx.v / spw_tx.ml), CRC_EXPECTED = 0x80 for odd.

   Host side: CFG1 in_prev0 <- host_in[0] (8); CFG2 slot 17 = edge pending
   (code 15); CFG3 = SMP_EN | SMP_SRC(2) | SMP_FALL | SMP_TIMER; CRC_POLY =
   0x80, CRC_EXPECTED = 0x80; PRELOAD = the time-out - 1; PRELOAD2 = the
   first-clock time | T2_RELOAD | T2_STATE(Wait1, the state that drives
   pin_out.(2)) | T2_ONESHOT; per command CONST = parity << 8 | byte.

   The Hardcaml rendering of chromas/chroma_ps2_host.v.
   ================================================================================== *)
open Hardcaml
open Prism_chroma
open Dsl

(* ==================================================================================
   States (the declaration order is the state numbering)
   ================================================================================== *)
module States = struct
  type t =
    | Idle      (* 0 *)
    | Start     (* 1: from the device: is it a start bit? *)
    | Bit       (* 2: a data bit *)
    | Bits      (* 3: eight? *)
    | Parity    (* 4: the parity bit *)
    | Stop      (* 5: the stop bit *)
    | Check     (* 6: stop 1, parity odd: the byte *)
    | Error     (* 7 *)
    | Hold      (* 8: to the device: CLK low *)
    | Request   (* 9: DATA low as well *)
    | Wait1     (* 10: CLK released: the device's first clock *)
    | Send      (* 11: a bit on DATA *)
    | Sent      (* 12: eight? *)
    | Sparity   (* 13: the parity bit on DATA *)
    | Sstop     (* 14: DATA released: the stop bit *)
    | Ack       (* 15: DATA low is the device's acknowledge *)
  [@@deriving sexp_of, compare, enumerate]
end

let chroma =
  let open Signal in
  let open States in
  let i = Tinyqv.inputs () and o = Tinyqv.outputs in

  (* ==================================================================================
     Inputs
     ================================================================================== *)
  let data = i.pin_in.(3)             (* in_data[3]: the DATA line *)
  and shift_data = i.shift_data       (* in_data[7]: the bit to send *)
  and host0 = i.host_in0              (* in_data[8]: toggles: send K0 *)
  and timeout = i.count1_term         (* in_data[10]: count1_term: no clock for PRELOAD + 1 clocks *)
  and shift_term = i.shift_term       (* in_data[14]: eight bits since the comm load *)
  and in_prev0 = i.slot.(0)           (* in_data[16]: host_in[0] at the last command *)
  and pending = i.slot.(1)            (* in_data[17]: slot: CLK fell *)
  and parity_odd = i.crc_ok           (* in_data[22]: crc_ok (CRC_EXPECTED = 0x80) *)
  and first_late = i.slot_hi.(0) in   (* in_data[28]: timer 2: the device made no clock after the request *)

  (* ==================================================================================
     Outputs
     (clk_low and waiting below; the other outputs are used under their Tinyqv
     names:
       o.latch        out_data[4]  OUT_LATCH: clears "edge pending"
       o.fifo_op      out_data[5]  OUT_FIFO_WR_RD: the push
       o.count1_step  out_data[6]  OUT_COUNT1_INC_DEC: the time-out counts in every state
       o.count1_load  out_data[7]  OUT_COUNT1_CLEAR_LOAD (a clear: CLR_NOT_LOAD)
       o.shift        out_data[8]  OUT_SHIFT (it clears "edge pending" too)
       o.count3       out_data[11] OUT_COUNT3: one more error
       o.crc_clear    out_data[12] OUT_CRC_CLEAR
       o.crc_update   out_data[13] OUT_CRC_UPDATE: the bit on DATA into the parity
       o.host_irq     out_data[14] OUT_HOST_INTERRUPT
       o.comm_load    out_data[16] OUT_COMM_LOAD: comm <= K
       o.k_sel0       out_data[18] OUT_K_SEL0: K1, the parity to send
       o.cond_out0    cond_out[0]  DATA pull-low (0 in every state unless set)
     cond_out[1] and the other out_data bits are unused by this chroma)
     ================================================================================== *)
  let clk_low = o.pin_out.(0)         (* out_data[0], pin_out[0]: pull CLK low *)
  and waiting = o.pin_out.(2) in      (* out_data[2], pin_out[2]: marks Wait1 (timer 2 restarts as it is entered) *)

  (* ==================================================================================
     Configuration (CFG0)
     ================================================================================== *)
  let ctrl =
    Tinyqv.Cfg0.{ default with
                  shift_in_sel = 3;                (* SHIFT_IN_SEL = 3: DATA on ui_in[3] *)
                  clr_not_load = true;             (* CLR_NOT_LOAD: count1 is cleared, by the FSM and by the sampler *)
                  shift_en = true;                 (* SHIFT_EN *)
                  shift_dir = Lsb_first;           (* SHIFT_DIR = 1: LSB first *)
                  latch_en = true;                 (* LATCH2: OUT_LATCH enabled: it clears "edge pending" *)
                  count_up = true;                 (* COUNT_UP: count1 counts up ... *)
                  wrap_preload = true;             (* WRAP_PRELOAD: ... to PRELOAD: the time-out *)
                  crc_mode = Crc8;                 (* CRC_MODE = 1: CRC8: with the polynomial 0x80, the parity *)
                  fifo_dir = Rx;                   (* FIFO_DIR_TX = 0: the FSM pushes what the device sent *)
                  crc_src = Shifter_input;         (* CRC_SRC_OUT = 0: the parity is over the bits shifted in *)
                  comm_load_k = true }             (* COMM_LOAD_K: OUT_COMM_LOAD takes K[{out20, out18}] *)

    (* left at their defaults, as the Verilog's 0 localparams: MSHIFT_EN,
       LATCH_IN_OUT, SHIFT_24_EN (shift_wide), COUNT32, COUNT3_EN,
       SHIFT_LOAD_ONE, COMM_LOAD_ONE (a comm load sets its shift count to 0),
       IN_SYNC_SEL = 0 (two flops), CRC_REFLECT, SEMA_SET_WINS, CRC_INIT_ONES,
       CRC_XOR_OUT, SHIFT_IN_COND, FLAG_LATCH, FIFO_SRAM *)
  in
  { name = "chroma_ps2_host"
  ; states = (module States)
  ; ctrl_reg = Tinyqv.Cfg0.to_int ctrl

  (* ==================================================================================
     PINMUX: UO1_SRC = PIN_OUT0 (CLK pull-low), UO2_SRC = PIN_COND0 (DATA pull-low), the rest PIN_OFF
     ================================================================================== *)
  ; pinmux_reg = Tinyqv.Pinmux.to_int [ 1, Pin_out 0; 2, Cond_out 0 ]
  ; default_next = Idle                                            (* the default: arm *)

  (* ==================================================================================
     the defaults before the case: every output 0 except count1_step = 1,
     the time-out counts in every state; cond_out[0] (DATA pull-low) = 0
     ================================================================================== *)
  ; globals = [ set o.count1_step ]
  ; body = (function
      (* ==================================================================================
         IDLE: a frame from the device first, then the host's command.
         ================================================================================== *)
      | Idle ->
        if_ pending [ next Start ]
        @@ when_ (host0 ^: in_prev0)                               (* host0 != in_prev0: a command *)
             [ set o.count1_load;                              (* CLK low from here, for the time-out period *)
               next Hold ]

      (* ==================================================================================
         START: from the device: is it a start bit?
         ================================================================================== *)
      | Start ->
        if_ ~:data                                                 (* the start bit: parity and byte count from zero *)
          [ set o.latch; set o.crc_clear; set o.comm_load; next Bit ]
          [ set o.latch; next Idle ]                           (* else (data): not one: a glitch on CLK *)

      (* ==================================================================================
         BIT: a data bit.
         ================================================================================== *)
      | Bit ->
        if_ pending [ set o.shift; set o.crc_update; next Bits ]   (* CLK fell: the bit into the byte and the parity *)
        @@ when_ timeout [ next Error ]                            (* no clock inside the frame *)

      (* ==================================================================================
         BITS: eight?
         ================================================================================== *)
      | Bits ->
        if_ shift_term [ next Parity ]                             (* eight: the parity bit is next *)
          [ next Bit ]                                             (* else (!shift_term): another data bit *)

      (* ==================================================================================
         PARITY: into the parity, not into the byte.
         ================================================================================== *)
      | Parity ->
        if_ pending [ set o.latch; set o.crc_update; next Stop ]
        @@ when_ timeout [ next Error ]

      (* ==================================================================================
         STOP: the stop bit.
         ================================================================================== *)
      | Stop ->
        if_ pending [ next Check ]
        @@ when_ timeout [ next Error ]

      (* ==================================================================================
         CHECK: stop 1, parity odd: the byte.
         ================================================================================== *)
      | Check ->
        if_ (data &: parity_odd)                                   (* stop 1 and the parity odd: the byte *)
          [ set o.latch; set o.fifo_op; set o.host_irq; next Idle ]
          [ next Error ]                                           (* else (!data || !parity_odd) *)

      (* ==================================================================================
         ERROR: both lines released.
         ================================================================================== *)
      | Error ->
        [ set o.latch; set o.host_irq; set o.count3;   (* interrupt, count3 + 1, nothing in the FIFO *)
          next Idle ]

      (* ==================================================================================
         HOLD (to the device): CLK low: the device stops and listens.
         ================================================================================== *)
      | Hold ->
        [ set clk_low ]
        @ when_ timeout [ set o.comm_load;                     (* K0: the byte *)
                          next Request ]

      (* ==================================================================================
         REQUEST: DATA low before CLK goes; our own edge on CLK is not a bit.
         ================================================================================== *)
      | Request ->
        [ set clk_low; set o.cond_out0; set o.latch; next Wait1 ]

      (* ==================================================================================
         WAIT1: DATA low is the start bit; the device makes the clock.
         ================================================================================== *)
      | Wait1 ->
        [ set waiting; set o.cond_out0 ]
        @ if_ pending                                              (* CLK fell: the first data bit goes on DATA *)
             [ set waiting; set o.latch; next Send ]
        @@ when_ first_late [ next Error ]                         (* timer 2: no clock after the request *)

      (* ==================================================================================
         SEND: the device takes the bit as CLK rises.
         ================================================================================== *)
      | Send ->
        [ o.cond_out0 <-- ~:shift_data ]                           (* cond_out[0] = 1, 0 if shift_data: a 0 pulls DATA low *)
        @ if_ pending [ set o.shift; next Sent ]
        @@ when_ timeout [ next Error ]

      (* ==================================================================================
         SENT: eight?
         ================================================================================== *)
      | Sent ->
        [ o.cond_out0 <-- ~:shift_data ]                           (* the bit stays on DATA *)
        @ if_ shift_term                                           (* eight are out: the parity, from K1 *)
             [ set o.comm_load; set o.k_sel0; next Sparity ]
             [ next Send ]                                         (* else (!shift_term): the next bit *)

      (* ==================================================================================
         SPARITY: the parity bit on DATA.
         ================================================================================== *)
      | Sparity ->
        [ o.cond_out0 <-- ~:shift_data ]                           (* the parity bit on DATA *)
        @ if_ pending [ set o.latch; next Sstop ]
        @@ when_ timeout [ next Error ]

      (* ==================================================================================
         SSTOP: DATA released.
         ================================================================================== *)
      | Sstop ->
        if_ pending [ next Ack ]
        @@ when_ timeout [ next Error ]

      (* ==================================================================================
         ACK: DATA low is the device's acknowledge.
         ================================================================================== *)
      | Ack ->
        if_ ~:data                                                 (* the device has it *)
          [ set o.latch; set o.host_irq; next Idle ]
          [ next Error ])                                          (* else (data): no acknowledge *)
  }

let () =
  let argv = Sys.argv in
  let cfg = if Array.length argv > 1 then argv.(1) else "tinyqv32.cfg" in
  let dir = if Array.length argv > 2 then argv.(2) else "." in
  Prism_chroma.run ~cfg ~dir ~source:"ps2_host.ml" chroma
