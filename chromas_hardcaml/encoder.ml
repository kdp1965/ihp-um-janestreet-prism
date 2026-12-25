(* ==================================================================================
   PRISM Encoder chroma

   This is a Chroma (personality) for the TinyQV PRISM
   peripheral. It implements a rotary encoder that increments
   or decrements the count in count2 depending on the direction
   and speed of rotation.

   FSM Deined pin assignments.
     PRISM_SIGNAL    TT Pin        Function
     ============    ===========   ======================
     prism_in[0]     ui_in[0]      Rotary input a
     prism_in[1]     ui_in[1]      Rotary input b

   This assumes:
     1. shift_in_sel  = 0 (Shift input data on ui_in[2])
     2. shift_24_le   = 0 (Enable 8-bit shift)
     3. shift_en      = 0 (Disalbe shift operation)
     4. shift_dir     = 0 (MSB first)
     5. pinmux_reg    routes pin_out[n] to uo_out[7:1]
     6. count32       = 0 (24-bit count1 / shift)
     7. latch_in_out  = 0 (Readback latched in data {shift_data, cond_out})
     8. cond_sel      = 0 (cond_out not used)

   We will use:

   Diagram of our "circuit" for SPI Slave

    +-----------------------------+
    |                             |      +------------+
    |            PRISM            |      |            |
    |                             |      |  Rotary    |
    |                             |      |  Encoder   |
    |  +-------------+    ui_in[0]|      |            |
    |  |   24-bit    |<-----------|------+ Output A   |
    |  |  debounce   |    ui_in[1]|      |            |
    |  |   counter   |<-----------|------+ Output B   |
    |  +------+------+            |      |            |
    |         |                   |      +------------+
    |         v                   |
    |  +----------------------+   |
    |  | 8-bit up/dn Counter  |   |
    |  | used to track pulses |   |
    |  | and rotation dir.    |   |
    |  +----------------------+   |
    |                             |
    |              host_interrupt +--------->
    +-----------------------------+

   The Hardcaml rendering of chromas/chroma_encoder.v (5 states).  The
   two bare "else next_state = <the next state>" legs (DEBOUNCE_RISING ->
   DEBOUNCE_RISING2, DECREMENT -> INCREMENT) are the hardware's inc, as
   yosys-prism compiles them: `inc` below.
   ================================================================================== *)
open Hardcaml
open Prism_chroma
open Dsl

(* ==================================================================================
   Local FSM states (the order is the state numbering, the same as the
   Verilog localparams: STATE_IDLE = 0 ... STATE_INCREMENT = 4)
   ================================================================================== *)
module States = struct
  type t =
    | Idle              (* STATE_IDLE             = 3'h0: detect an edge of input A *)
    | Debounce_rising   (* STATE_DEBOUNCE_RISING  = 3'h1: count the debounce time down *)
    | Debounce_rising2  (* STATE_DEBOUNCE_RISING2 = 3'h2: still debouncing: did input A go back? *)
    | Decrement         (* STATE_DECREMENT        = 3'h3: A == B: count2 - 1, else (inc) increment *)
    | Increment         (* STATE_INCREMENT        = 3'h4: count2 + 1 *)
  [@@deriving sexp_of, compare, enumerate]
end

let chroma =
  let open Signal in
  let open States in
  let i = Tinyqv.inputs () and o = Tinyqv.outputs in

  (* ==================================================================================
     Wires to map inputs

     Assign in_data bits to individual signals.

     This assignment is specific to the application in which
     the prism_fsm is being used.
       pin_in         = in_data[6:0]
       shift_in_data  = in_data[7]       (unused here)
       host_in        = in_data[9:8]     (unused here)
       count1_zero    = in_data[10]
       count2_equal   = in_data[11]      (unused here)
       pin_compare    = in_data[13:12]
       shift_zero     = in_data[14]      (unused here)
       count2_eq_comm = in_data[15]      (unused here)
     ================================================================================== *)
  let pin_a = i.pin_in.(0)            (* pin_in[0]  = in_data[0]:  Rotary input a (ui_in[0]) *)
  and pin_b = i.pin_in.(1)            (* pin_in[1]  = in_data[1]:  Rotary input b (ui_in[1]) *)
  and count1_zero = i.count1_term     (* in_data[10]: the debounce counter reached zero *)
  and pin0_in_prev = i.latched_in0 in (* chroma specific: in_data[12]: pin_in[0] as latched through cond_out[0] *)

  (* ==================================================================================
     Wires to map outputs based on PRISM RTL

     Assign out_data to array
     PRISM outputs (prism_periph.v OUT_* numbering)
       out_data[3:0]  = pin_out[3:0]    pin_out[3:0] -> OUT 0..3 (muxable to uo_out[7:1]); all 0 here
       out_data[4]    = latch_out       OUT_LATCH (input latch strobe)
       out_data[6]    = count1_dec      OUT_COUNT1_INC_DEC
       out_data[7]    = count1_load     OUT_COUNT1_CLEAR_LOAD
       out_data[8]    = shift_en        OUT_SHIFT              (never set here)
       out_data[9]    = count2_inc      OUT_COUNT2_INC
       out_data[10]   = count2_dec      OUT_COUNT2_DEC
       out_data[14]   = host_irq        OUT_HOST_INTERRUPT     (never set here)
       out_data[16]   = comm_load       OUT_COMM_LOAD          (never set here)
     out_data[5], [13:12], [15], [20:17] unused by this chroma (left unmapped)
     ================================================================================== *)
  let latch_out = o.latch             (* out_data[4]:  OUT_LATCH *)
  and count1_dec = o.count1_step      (* out_data[6]:  OUT_COUNT1_INC_DEC *)
  and count1_load = o.count1_load     (* out_data[7]:  OUT_COUNT1_CLEAR_LOAD *)
  and count2_inc = o.count2_inc       (* out_data[9]:  OUT_COUNT2_INC *)
  and count2_dec = o.count2_dec       (* out_data[10]: OUT_COUNT2_DEC *)
  and cond0 = o.cond_out0 in          (* cond_out[0]: reflects pin_in[0] so we can latch it *)

  (* ==================================================================================
     Control Register State (ctrl_reg = CFG0): the Verilog localparams
       SHIFT_IN_SEL   2'h0   Shift input data on ui_in[2]
       CLR_NOT_LOAD   1'b0   OUT_COUNT1_CLEAR_LOAD loads from preload
       LATCH_IN_OUT   1'b0   Readback latched in data {shift_data,cond_out[0]}
       SHIFT_EN       1'b0   Enable shift operation
       SHIFT_DIR      1'b0   MSB first
       SHIFT_24_EN    1'b0   Enable 24-bit shift
       COUNT32        1'b0   24-bit count1
       COUNT_UP       1'b0   count1 counts down
       WRAP_PRELOAD   1'b0
       SHIFT_LOAD_ONE 1'b0
       COMM_LOAD_ONE  1'b0
       IN_SYNC_SEL    2'd0   0 = 2-flop sync, 1 = 1 flop, 2 = raw pins
       CRC_MODE       2'd0   0 off, 1 = CRC8, 2 = CRC16, 3 = CRC32
       CRC_REFLECT    1'b0   1 = LSB-first LFSR (reflected polynomial)
       FIFO_DIR_TX    1'b0   0 = RX (FSM pushes, host reads), 1 = TX (host writes, FSM pops)
       SEMA_SET_WINS  1'b0   semaphore set beats clear in the same cycle
       CRC_INIT_ONES  1'b0   OUT_CRC_CLEAR presets all ones instead of zero
       CRC_XOR_OUT    1'b0   complement the CRC on OUT_LOAD_CRC
       CRC_SRC_OUT    1'b0   0 = CRC over the shifter input bit, 1 = over its output bit
       COUNT3_EN      1'b0   pin_out[3] is count3's second command bit (was the count2 decrement enable)
       LATCH2         1'b1   Use prism_out[2] as input latch enable
     ================================================================================== *)
  let ctrl =
    Tinyqv.Cfg0.{ default with
                  latch_en = true }               (* LATCH2 = 1: Use prism_out[2] as input latch enable *)
  in
  { name = "chroma_encoder"
  ; states = (module States)
  ; ctrl_reg = Tinyqv.Cfg0.to_int ctrl

  (* ==================================================================================
     uo_out[7:1] sources, 3 bits per pin: pin_out[k], cond_out[k], the
     shifter's output bit, or 7 = this chroma leaves the pin alone:
     UO1_SRC .. UO7_SRC = PIN_OFF (nothing is driven)
     ================================================================================== *)
  ; pinmux_reg = Tinyqv.Pinmux.to_int []
  ; default_next = Idle

  (* ==================================================================================
     Defaults outputs: every output 0, cond_out[1] = 0; then
     Use cond_out to reflect pin_in[0] so we can latch it and
     detect transitions
     ================================================================================== *)
  ; globals = [ cond0 <-- pin_a ]

  (* State machine logic: in tinyqv_periph, we have only 8 states...use them wisely *)
  ; body = (function
      (* ==================================================================================
         IDLE: detect an edge of input A: load the debounce count into count1,
         latch pin_in[0] (through cond_out) and wait for the count to expire.
         ================================================================================== *)
      | Idle ->
        (* Detect rising edge of input A *)
        when_ (pin_a ^: pin0_in_prev)
          [ set count1_load                                     (* Load the debounce count to count1 *)
          ; set latch_out                                       (* Latch pin_in[0] state (through cond_out) *)
          ; next Debounce_rising ]                              (* Go wait for debounce count to expire *)

      (* ==================================================================================
         DEBOUNCE_RISING: count the debounce time down (count1); at zero
         DECREMENT, else DEBOUNCE_RISING2 (the next declared state: inc).
         ================================================================================== *)
      | Debounce_rising ->
        [ set count1_dec ]                                      (* Decrement count1 debounce counter *)
        (* Test if count1 count is zero *)
        @ if_ count1_zero [ next Decrement ]
            [ inc ]                                             (* else next_state = STATE_DEBOUNCE_RISING2 *)

      (* ==================================================================================
         DEBOUNCE_RISING2: still debouncing (count1 decrementing): did input A
         go back?  Then latch it again and return to IDLE.
         ================================================================================== *)
      | Debounce_rising2 ->
        [ set count1_dec ]                                      (* Continue decrementing count1 debounce counter *)
        (* Test if input A went low again *)
        @ when_ (pin_a ^: pin0_in_prev)
            [ set latch_out                                     (* Latch pin_in[0] state (through cond_out) *)
            ; next Idle ]                                       (* Go check the shift_coun *)

      (* ==================================================================================
         DECREMENT: A == B: count2 - 1 and back to IDLE, else INCREMENT (the
         next declared state: inc).
         ================================================================================== *)
      | Decrement ->
        (* Test if we need to decrement count2 *)
        if_ (pin_a ==: pin_b)
          [ set count2_dec                                      (* Decrement count2 *)
          ; next Idle ]
          [ inc ]                                               (* else next_state = STATE_INCREMENT *)

      (* ==================================================================================
         INCREMENT: count2 + 1, back to IDLE.
         ================================================================================== *)
      | Increment ->
        [ set count2_inc                                        (* Increment count2 *)
        ; next Idle ])
  }

let () =
  let argv = Sys.argv in
  let cfg = if Array.length argv > 1 then argv.(1) else "tinyqv32.cfg" in
  let dir = if Array.length argv > 2 then argv.(2) else "." in
  Prism_chroma.run ~cfg ~dir ~source:"encoder.ml" chroma
