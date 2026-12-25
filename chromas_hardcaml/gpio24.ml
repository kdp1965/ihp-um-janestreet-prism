(* ==================================================================================
   PRISM GPIO-24 Chroma

   This is a Chroma (personality) for the TinyQV PRISM
   peripheral. It implements a 24-input / 24-output
   I/O expander assuming you have connected 3 74165
   input shift registers and 3 74595 output shift register
   chips externally.

   FSM Deined pin outputs.  This assumes:

   1. shift_in_sel  = 0 (Shift input data on ui_in[0])
   2. shift_24_le   = 1 (Enable 24-bit shift)
   3. shift_en      = 1 (Enable shift operation)
   4. shift_dir     = 0 (MSB first)
   5. shift_out_sel = 1 (Route shift_data to uo_out[4])
   6. count32       = 0 (24-bit count1 / shift)
   7. latch_in_out  = 1 (Readback latched out data [6:1])
   8. cond_sel      = 1 (Route cond_out to uo_out[2])

   We will use:
     PRISM_SIGNAL    TT Pin        Function
     ============    ===========   ======================
     prism_out[0]    (uo_out[1])   GPIO load_bar 75165
     cond_out[0]     (uo_out[2])   GPIO store for 74595
     shift_data      (uo_out[5])   Shift data out
     prism_out[6]    (uo_out[7])   Shift clock (shift_en)

     prism_in[0]  (ui_in[0]):   Shift data in

     host_in[0]:  Start shift operation
     host_io[1]:  Latch new outputs

   Diagram of our "circuit" for 24 inputs + 24 outputs

       +---------+          Parallel         Parallel          Parallel
       |  PRISM  |           Inputs          Inputs            Inputs
       |         |          |  |  |           |  |  |           |  |  |
       |         |          v  v  v           v  v  v           v  v  v
       |         |       +------------+    +------------+    +------------+
       |         |       |   74165    |    |   74165    |    |   74165    |
       |         |       |            |    |            |    |            |
       |uo_out[1]+------>|ld/shift    | -->|ld/shift    | -->|ld/shift    |
       |uo_out[7]+--*--->|clk         | -->|clk         | -->|clk         |
       |         |  | 0->|in  ser  out+--->|in  ser  out+--->|in  ser  out+--+
       |         |  |    +------------+    +------------+    +------------+  |
       | uo_in[0]|<-|--------------------------------------------------------+
       |         |  |
       |         |  |       Parallel          Parallel          Parallel
       |         |  |       outputs           outputs           outputs
       |         |  |       ^  ^  ^           ^  ^  ^           ^  ^  ^
       |         |  |       |  |  |           |  |  |           |  |  |
       |         |  |    +--+--+--+---+    +--+--+--+---+    +--+--+--+---+
       |         |  |    |   74595    |    |   74595    |    |   74595    |
       |         |  |    |            |    |            |    |            |
       |         |  +--->|clk         | -->|clk         | -->|clk         |
       |uo_out[2]+------>|ld/shift    | -->|ld/shift    | -->|ld/shift    |
       |uo_out[5]+------>|in  ser  out+--->|in  ser  out+--->|in  ser  out|
       |         |       +------------+    +------------+    +------------+
       |         |
       +---------+

   The Hardcaml rendering of chromas/chroma_gpio24.v (7 states).  The
   Verilog's case statement lists STATE_DELAY2 (localparam 6) before
   STATE_MAYBE_SAVE_OUTPUTS (4) and STATE_AWAIT_DEASSERT (5); the case
   order is what numbers the rows (yosys-prism does the same), so below
   Delay2 is state 4, Maybe_save_outputs 5 and Await_deassert 6.  For the
   same reason DELAY2's bare "else next_state = STATE_MAYBE_SAVE_OUTPUTS"
   is a tree, not the hardware's inc: the target's localparam is not
   DELAY2's value + 1.
   ================================================================================== *)
open Hardcaml
open Prism_chroma
open Dsl

(* ==================================================================================
   Local FSM states, in the Verilog's case order (= the row numbering)
   ================================================================================== *)
module States = struct
  type t =
    | Idle                (* STATE_IDLE               = 3'h0: State 0, detect I/O shift start *)
    | Latch_inputs        (* STATE_LATCH_INPUTS       = 3'h1: State 1, the 74165s load (load_bar back high) *)
    | Shift_bits          (* STATE_SHIFT_BITS         = 3'h2: State 2, shift a bit, raise the shift clock *)
    | Delay               (* STATE_DELAY              = 3'h3: State 3, a delay for the external 74xxx *)
    | Delay2              (* STATE_DELAY2             = 3'h6: State 6 by localparam, ROW 4 by case order: done shifting? *)
    | Maybe_save_outputs  (* STATE_MAYBE_SAVE_OUTPUTS = 3'h4: State 4 by localparam, ROW 5: store the 74595s if asked *)
    | Await_deassert      (* STATE_AWAIT_DEASSERT     = 3'h5: State 5 by localparam, ROW 6: wait for host_in[0] low *)
  [@@deriving sexp_of, compare, enumerate]
end

let chroma =
  let open Signal in
  let open States in
  let i = Tinyqv.inputs () and o = Tinyqv.outputs in

  (* ==================================================================================
     Wires to map inputs

     assign in_data from array

     These assignments represent the TinyQV PRISM peripheral
     hardware inputs.
       pin_in         = in_data[6:0]     (pin_in[0] = the shift data in: the shifter reads it, not the FSM)
       shift_out_data = in_data[7]       (unused here)
       host_in        = in_data[9:8]
       count1_zero    = in_data[10]      (unused here)
       count2_equal   = in_data[11]      (unused here)
       pin_compare    = in_data[13:12]
       shift_zero     = in_data[14]
       count2_eq_comm = in_data[15]      (unused here)
     ================================================================================== *)
  let host_start = i.host_in0         (* host_in[HOST_START = 0]        = in_data[8]: Start shift operation *)
  and host_save = i.host_in1          (* host_in[HOST_SAVE_OUTPUTS = 1] = in_data[9]: Latch new outputs *)
  and shift_zero = i.shift_term       (* shift_zero = in_data[14]: the 24 bits are shifted *)

  (* Assign Chroma specific defined pins *)
  and shift_clk_in = i.latched_in1 in (* shift_clk_in = in_data[13]: pin_compare[1], the shift clock as the hardware sees it *)

  (* ==================================================================================
     Wires to map outputs based on PRISM RTL

     Assign out_data to array
     PRISM outputs (prism_periph.v OUT_* numbering)
       out_data[3:0]  = pin_out[3:0]    pin_out[3:0] -> OUT 0..3 (muxable to uo_out[7:1])
       out_data[4]    = latch_out       OUT_LATCH (input latch strobe)   (never set here)
       out_data[6]    = count1_dec      OUT_COUNT1_INC_DEC               (never set here)
       out_data[7]    = count1_load     OUT_COUNT1_CLEAR_LOAD
       out_data[8]    = shift_en        OUT_SHIFT
       out_data[9]    = count2_inc      OUT_COUNT2_INC                   (never set here)
       out_data[10]   = count2_dec      OUT_COUNT2_DEC                   (never set here)
       out_data[14]   = host_irq        OUT_HOST_INTERRUPT               (never set here)
       out_data[16]   = comm_load       OUT_COMM_LOAD                    (never set here)
     out_data[5], [13:12], [15], [20:17] unused by this chroma (left unmapped)
       cond_out[GPIO_STORE = 0] = gpio_store
     ================================================================================== *)
  let gpio_load = o.pin_out.(0)       (* pin_out[GPIO_LOAD = 0] = out_data[0]: GPIO load_bar 75165 (uo_out[1]) *)
  and gpio_clk = o.pin_out.(1)        (* pin_out[GPIO_CLK = 1]  = out_data[1]: shift clock pin (was OUT_SHIFT itself) (uo_out[7]) *)
  and count1_load = o.count1_load     (* out_data[7]: OUT_COUNT1_CLEAR_LOAD *)
  and shift_en = o.shift              (* out_data[8]: OUT_SHIFT *)
  and gpio_store = o.cond_out0 in     (* cond_out[GPIO_STORE = 0]: GPIO store for 74595 (uo_out[2]) *)

  (* ==================================================================================
     Control Register State (ctrl_reg = CFG0): the Verilog localparams
       SHIFT_IN_SEL   2'h0   Shift input data on ui_in[0]
       CLR_NOT_LOAD   1'b0   OUT_COUNT1_CLEAR_LOAD loads from preload
       LATCH_IN_OUT   1'b1   Readback latched out data [6,1]
       SHIFT_EN       1'b1   Enable shift operation
       SHIFT_DIR      1'b0   MSB first
       SHIFT_24_EN    1'b1   Enable 24-bit shift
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
       LATCH2         1'b0   Use prism_out[2] as input latch enable
     ================================================================================== *)
  let ctrl =
    Tinyqv.Cfg0.{ default with
                  latch_in_out = true             (* LATCH_IN_OUT = 1: Readback latched out data [6,1] *)
                ; shift_en = true                 (* SHIFT_EN = 1: Enable shift operation *)
                ; shift_dir = Msb_first           (* SHIFT_DIR = 0: MSB first *)
                ; shift_wide = true }             (* SHIFT_24_EN = 1: Enable 24-bit shift *)
  in
  { name = "chroma_gpio24"
  ; states = (module States)
  ; ctrl_reg = Tinyqv.Cfg0.to_int ctrl

  (* ==================================================================================
     uo_out[7:1] sources, 3 bits per pin: pin_out[k], cond_out[k], the
     shifter's output bit, or 7 = this chroma leaves the pin alone
     ================================================================================== *)
  ; pinmux_reg = Tinyqv.Pinmux.to_int [ 1, Pin_out 0                  (* UO1_SRC = PIN_OUT0:  GPIO load_bar *)
                                      ; 2, Cond_out 0                 (* UO2_SRC = PIN_COND0: GPIO store *)
                                      ; 5, Shift_bit                  (* UO5_SRC = PIN_SHIFT: Shift data out *)
                                      ; 7, Pin_out 1 ]                (* UO7_SRC = PIN_OUT1:  Shift clock; UO3, UO4, UO6 = PIN_OFF *)
  ; default_next = Idle                                         (* default: All others, go to IDLE state *)

  (* ==================================================================================
     Defaults outputs:
       pin_out[0]   = 1'b1   Out[0] is active LOW so drive it high as default
       pin_out[3:1] = 3'h0
     everything else 0: count1_dec, count1_load, count2_inc, shift_en,
     host_irq, latch_out, count2_dec, comm_load, cond_out[1], gpio_store
     ================================================================================== *)
  ; globals = [ set gpio_load ]

  (* State machine logic: in tinyqv_periph, we have only 8 states...use them wisely *)
  ; body = (function
      (* ==================================================================================
         IDLE: State 0, detect I/O shift start.
         ================================================================================== *)
      | Idle ->
        (* Detect I/O shift start *)
        when_ host_start
          [ clear gpio_load                                     (* Load inputs *)
          ; set count1_load                                     (* Load 24-bit shift register from preload (our OUTPUTS) *)
          ; next Latch_inputs ]

      (* ==================================================================================
         LATCH_INPUTS: State 1, the 74165s load (load_bar back high).
         ================================================================================== *)
      | Latch_inputs ->
        [ next Shift_bits ]

      (* ==================================================================================
         SHIFT_BITS: State 2, shift a bit, raise the shift clock.
         ================================================================================== *)
      | Shift_bits ->
        (* Shift the next bit out (OUT_SHIFT) and raise the shift clock pin *)
        [ set shift_en
        ; set gpio_clk ]
        (* Detect the rising shift_en bit to go to next state *)
        @ when_ shift_clk_in
            [ next Delay
            ; clear shift_en
            ; clear gpio_clk ]

      (* ==================================================================================
         DELAY: State 3, a delay for the external 74xxx.
         ================================================================================== *)
      | Delay ->
        (* This is a delay state because external 74xxx don't run at 32MHz
           (and the PMOD inputs are two synchronizer flops away, so the
           shift loop must be at least four clocks long) *)
        [ next Delay2 ]

      (* ==================================================================================
         DELAY2: State 6 by localparam, row 4 by case order: done shifting?
         ================================================================================== *)
      | Delay2 ->
        (* Test if we are done shifting *)
        if_ ~:shift_zero [ next Shift_bits ]
          [ next Maybe_save_outputs ]                                 (* a tree: localparam 4 is not 6 + 1 *)

      (* ==================================================================================
         MAYBE_SAVE_OUTPUTS: State 4 by localparam, row 5: store the 74595s if
         asked.
         ================================================================================== *)
      | Maybe_save_outputs ->
        [ gpio_store <-- host_save                                    (* Test if we should save outputs *)
        ; next Await_deassert ]                                       (* Now go wait for host_in[0] to go low *)

      (* ==================================================================================
         AWAIT_DEASSERT: State 5 by localparam, row 6: wait for host_in[0] low.
         ================================================================================== *)
      | Await_deassert ->
        (* Wait for host to clear the 'start' signal *)
        when_ ~:host_start
          [ next Idle ])                                              (* Transaction complete ... go to IDLE *)
  }

let () =
  let argv = Sys.argv in
  let cfg = if Array.length argv > 1 then argv.(1) else "tinyqv32.cfg" in
  let dir = if Array.length argv > 2 then argv.(2) else "." in
  Prism_chroma.run ~cfg ~dir ~source:"gpio24.ml" chroma
