(* ==================================================================================
   PRISM GPIO-24 Chroma

   This is a Chroma (personality) for the TinyQV PRISM
   peripheral. It implements a WS2412 "NeoPixel" driver
   capable of driving a string of RGB addressable LEDs.

   FSM Deined pin assignments.
     PRISM_SIGNAL    TT Pin        Function
     ============    ===========   ======================
     prism_out[0]    uo_out[1]     Output data

   This assumes:
     1. shift_in_sel  = 2 (Shift input data on ui_in[2])
     2. shift_24_le   = 0 (Enable 8-bit shift)
     3. shift_en      = 1 (Enable shift operation)
     4. shift_dir     = 0 (MSB first)
     5. pinmux_reg    routes shift_data to uo_out[2]
     6. count32       = 0 (24-bit count1 / shift)
     7. latch_in_out  = 0 (Readback latched in data {shift_data, cond_out})
     8. cond_sel      = 0 (cond_out not used)

   We will use:

   Diagram of our "circuit" for SPI Slave

    +-----------------------------+
    |                             |
    |            PRISM            |
    |                             |      +------------+
    |                             |      |            |
    |  +-------------+            |      |  NeoPixel  |
    |  |   24-bit    |            |      |   LEDs     |
    |  |  shift Reg  |            |      |            |
    |  |       shift |  uo_out[0] |----->| Data       |
    |  +-------------+            |      |            |
    |                             |      |            |
    |  +---------------+          |      |            |
    |  | 8-bit Counter |          |      +------------+
    |  |    used as    |          |
    |  |   bit timer   |          |
    |  +---------------+          |
    |                             |
    |              host_interrupt +--------->
    +-----------------------------+

   The Hardcaml rendering of chromas/chroma_ws2812.v (8 states).  The
   Verilog's "assign out_data[3:0] = pin_out" is written one output per
   bit (only pin_out[0], PIN_DATA, is ever set).  The bare "else" of
   STATE_CHECK_BIT_VALUE (-> STATE_SEND_T1_HIGH) and STATE_CHECK_SHIFT_COUNT
   (-> STATE_GOTO_IDLE), each to the state declared next, are the
   dialect's inc, written `inc`.
   ================================================================================== *)
open Hardcaml
open Prism_chroma
open Dsl

(* ==================================================================================
   Local FSM states (the order is the state numbering = the Verilog
   localparams, STATE_IDLE = 0 ... STATE_GOTO_IDLE = 7)
   ================================================================================== *)
module States = struct
  type t =
    | Idle                  (* STATE_IDLE              = 0 *)
    | Send_t0_high          (* STATE_SEND_T0_HIGH      = 1 *)
    | Check_bit_value       (* STATE_CHECK_BIT_VALUE   = 2 *)
    | Send_t1_high          (* STATE_SEND_T1_HIGH      = 3 *)
    | Send_t0_low           (* STATE_SEND_T0_LOW       = 4 *)
    | Send_t1_low           (* STATE_SEND_T1_LOW       = 5 *)
    | Check_shift_count     (* STATE_CHECK_SHIFT_COUNT = 6 *)
    | Goto_idle             (* STATE_GOTO_IDLE         = 7 *)
  [@@deriving sexp_of, compare, enumerate]
end

let chroma =
  let open Signal in
  let open States in
  let i = Tinyqv.inputs () and o = Tinyqv.outputs in

  (* ==================================================================================
     Wires to map inputs.  Assign in_data bits to individual signals.

     This assignment is specific to the application in which
     the prism_fsm is being used.
     (the Verilog also names pin_in = in_data[6:0], host_in[1] = in_data[9],
     count1_zero = in_data[10] and pin_compare[1] = in_data[13]: unused)
     ================================================================================== *)
  let shift_in_data = i.shift_data    (* in_data[7]:  shift_in_data *)
  and host_in0 = i.host_in0           (* in_data[8]:  host_in[0] (host_in = in_data[9:8]) *)
  and count2_equal = i.count2_cmp     (* in_data[11]: count2_equal *)
  and shift_zero = i.shift_term       (* in_data[14]: shift_zero *)
  and count2_eq_comm = i.count2_eq_comm   (* in_data[15]: count2_eq_comm *)

  (* Chroma specific pin assignments *)
  and host_in_prev = i.latched_in0 in (* in_data[12]: host_in_prev (pin_compare = in_data[13:12]) *)

  (* ==================================================================================
     Wires to map outputs based on PRISM RTL
     PRISM outputs (prism_periph.v OUT_* numbering)
     (out_data[3:1] (pin_out[3:1]), [6] (OUT_COUNT1_INC_DEC, count1_dec) and
     [16] (OUT_COMM_LOAD, comm_load) are mapped in the Verilog but never set;
     out_data[5], [13:12], [15], [20:17] are unused by this chroma, left
     unmapped)
     ================================================================================== *)
  let pin_out0 = o.pin_out.(0)        (* out_data[0]:  pin_out[0] = PIN_DATA (muxable to uo_out[7:1]) *)
  and latch_out = o.latch             (* out_data[4]:  OUT_LATCH (input latch strobe) *)
  and count1_load = o.count1_load     (* out_data[7]:  OUT_COUNT1_CLEAR_LOAD *)
  and shift_en = o.shift              (* out_data[8]:  OUT_SHIFT *)
  and count2_inc = o.count2_inc       (* out_data[9]:  OUT_COUNT2_INC *)
  and count2_dec = o.count2_dec       (* out_data[10]: OUT_COUNT2_DEC *)
  and host_irq = o.host_irq           (* out_data[14]: OUT_HOST_INTERRUPT *)
  and cond_out0 = o.cond_out0 in      (* cond_out[0]: reflects host_in[0] (latched for edge detection) *)

  (* ==================================================================================
     Control Register State (CFG0); the Verilog's localparams that are 0
     keep the record's defaults:
       SHIFT_IN_SEL 0 (Shift input data on ui_in[2]), CLR_NOT_LOAD 0
       (OUT_COUNT1_CLEAR_LOAD loads from preload), LATCH_IN_OUT 0 (Readback
       latched in data {shift_data,cond_out[0]}), SHIFT_DIR 0 (MSB first),
       COUNT32 0 (24-bit count1), COUNT_UP 0 (count1 counts down),
       WRAP_PRELOAD 0, SHIFT_LOAD_ONE 0, COMM_LOAD_ONE 0, IN_SYNC_SEL 0 (0 =
       2-flop sync, 1 = 1 flop, 2 = raw pins), CRC_MODE 0 (0 off, 1 = CRC8,
       2 = CRC16, 3 = CRC32), CRC_REFLECT 0 (1 = LSB-first LFSR (reflected
       polynomial)), FIFO_DIR_TX 0 (0 = RX (FSM pushes, host reads), 1 = TX
       (host writes, FSM pops)), SEMA_SET_WINS 0 (semaphore set beats clear
       in the same cycle), CRC_INIT_ONES 0 (OUT_CRC_CLEAR presets all ones
       instead of zero), CRC_XOR_OUT 0 (complement the CRC on OUT_LOAD_CRC),
       CRC_SRC_OUT 0 (0 = CRC over the shifter input bit, 1 = over its
       output bit), COUNT3_EN 0 (pin_out[3] is count3's second command bit
       (was the count2 decrement enable)); the Verilog's CTRL has 4'h0 for
       bits 31:28
     ================================================================================== *)
  let ctrl =
    Tinyqv.Cfg0.{ default with
                  shift_en = true               (* SHIFT_EN: Enable shift operation *)
                ; shift_dir = Msb_first         (* SHIFT_DIR = 0: MSB first *)
                ; shift_wide = true             (* SHIFT_24_EN: Enable 24-bit shift *)
                ; latch_en = true }             (* LATCH2: Use prism_out[5] as input latch enable *)
  in
  { name = "chroma_ws2812"
  ; states = (module States)
  ; ctrl_reg = Tinyqv.Cfg0.to_int ctrl

  (* ==================================================================================
     uo_out[7:1] sources, 3 bits per pin: pin_out[k], cond_out[k], the
     shifter's output bit, or 7 = this chroma leaves the pin alone
     (UO2..UO7 = PIN_OFF)
     ================================================================================== *)
  ; pinmux_reg = Tinyqv.Pinmux.to_int [ 1, Pin_out 0 ]                (* UO1_SRC = PIN_OUT0 *)
  ; default_next = Idle                                               (* default: All others, go to IDLE state *)

  (* ==================================================================================
     Defaults outputs: pin_out = 4'h0, count1_dec 0, count1_load 0,
     count2_inc 0, shift_en 0, host_irq 0, latch_out 0, count2_dec 0,
     comm_load 0, cond_out[1] 0, cond_out[0] 0 ... then:
     Use cond_out to reflect host-in so we can latch it and
     detect transitions
     ================================================================================== *)
  ; globals = [ cond_out0 <-- host_in0 ]                              (* if (host_in[0]) cond_out[0] = 1 *)

  (* State machine logic: in tinyqv_periph, we have only 8 states...use them wisely *)
  ; body = (function
      (* ==================================================================================
         IDLE: detect new data to send
         ================================================================================== *)
      | Idle ->
        when_ (host_in0 ^: host_in_prev)                              (* host_in[0] != host_in_prev *)
          [ set latch_out                                             (* Save new state of host_in[0] *)
          ; set host_irq                                              (* Generate an interrupt to the host to tell it we are ready
                                                                         for more pixels of data: OUT_HOST_INTERRUPT *)
          ; set count1_load                                           (* Copy count1_preload into the count1 shift register *)
          ; next Send_t0_high ]                                       (* Go to wait for SCLK *)

      (* ==================================================================================
         SEND_T0_HIGH: the data line high while count2 runs to comm (the
         0.4 us T0H)
         ================================================================================== *)
      | Send_t0_high ->
        [ set pin_out0                                                (* Drive the data line HIGH for 0.4us *)
        ; set count2_inc ]                                            (* Start the count2 counter *)
        @ when_ count2_eq_comm                                        (* Test if count2 time expired. comm_data has 0.4us count *)
            [ next Check_bit_value ]

      (* ==================================================================================
         CHECK_BIT_VALUE: the line still high: a 0 bit goes low now
         (T0_LOW), a 1 stays high (T1_HIGH, the INC target)
         ================================================================================== *)
      | Check_bit_value ->
        [ set pin_out0                                                (* Continue Driving the data line HIGH *)
        ; set count2_inc ]                                            (* Keep counting *)
        @ if_ (shift_in_data ==: gnd)                                 (* Test if the bit is a '0' *)
            [ set count2_inc                                          (* Clear the count2 counter and go send T0_LOW *)
            ; set count2_dec                                          (* inc + dec = clear count2 *)
            ; next Send_t0_low ]                                      (* Go check the shift_coun *)
            [ inc ]                                                   (* No rising SCLK ... go check for end of transaction:
                                                                         else next_state = STATE_SEND_T1_HIGH, the next row, inc *)

      (* ==================================================================================
         SEND_T1_HIGH: the data line high until count2 reaches the compare
         (0.8 us), then T1_LOW
         ================================================================================== *)
      | Send_t1_high ->
        [ set pin_out0                                                (* Continue Driving the data line HIGH *)
        ; set count2_inc ]                                            (* Keep counting *)
        @ when_ count2_equal                                          (* Test if count2 time expired.  count2_compare has 0.8us count *)
            [ set count2_inc                                          (* Clear count2 counter *)
            ; set count2_dec                                          (* inc + dec = clear count2 *)
            ; next Send_t1_low ]                                      (* Go send T1LOW period *)

      (* ==================================================================================
         SEND_T0_LOW: the data line low until count2 reaches the compare
         (0.8 us), then shift the next bit
         ================================================================================== *)
      | Send_t0_low ->
        [ set count2_inc ]                                            (* Keep counting *)
        @ when_ count2_equal                                          (* Test when time expires.  count2_compare has .8us compare value *)
            [ set shift_en                                            (* Shift next bit *)
            ; set count2_inc                                          (* Clear the counter *)
            ; set count2_dec                                          (* inc + dec = clear count2 *)
            ; next Check_shift_count ]                                (* Go check the shift count *)

      (* ==================================================================================
         SEND_T1_LOW: the data line low until count2 reaches comm (0.4 us),
         then shift the next bit
         ================================================================================== *)
      | Send_t1_low ->
        [ set count2_inc ]                                            (* Keep counting *)
        @ when_ count2_eq_comm                                        (* Test if 0.4us have passed *)
            [ set shift_en                                            (* Shift next bit *)
            ; set count2_inc                                          (* Clear the counter *)
            ; set count2_dec                                          (* inc + dec = clear count2 *)
            ; next Check_shift_count ]                                (* Go check the shift count *)

      (* ==================================================================================
         CHECK_SHIFT_COUNT: check if the shift count is zero (byte
         received)
         ================================================================================== *)
      | Check_shift_count ->
        if_ ~:shift_zero
          [ next Send_t0_high ]                                       (* Not 8 bits yet, go wati for next SCLK *)
          [ inc ]                                                     (* Byte received, go generate interrupt to host:
                                                                         else next_state = STATE_GOTO_IDLE, the next row, inc *)

      (* ==================================================================================
         GOTO_IDLE: back to IDLE
         ================================================================================== *)
      | Goto_idle ->
        [ next Idle ])
  }

let () =
  let argv = Sys.argv in
  let cfg = if Array.length argv > 1 then argv.(1) else "tinyqv32.cfg" in
  let dir = if Array.length argv > 2 then argv.(2) else "." in
  Prism_chroma.run ~cfg ~dir ~source:"ws2812.ml" chroma
