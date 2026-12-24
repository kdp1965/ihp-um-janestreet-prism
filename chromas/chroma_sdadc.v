// =======================================================
// PRISM sigma-delta ADC Chroma (first order, external RC integrator)
//
// The microcontroller sigma-delta trick on one input and one output pin:
//
//                R1                 node
//   Vin  o------/\/\/\-----+----------+--------> ui_in[2]  (comparator:
//                          |          |           the pin's own input
//                R2        |         === C        threshold, or an
//   uo_out[1] o--/\/\/\----+          |           external comparator
//   (feedback = !comp)                #           against Vdd / 2)
//
// Every clock the FSM reads the comparator bit (comp = node above the
// threshold) and drives the feedback pin with its complement, so the loop
// holds the RC node at the threshold: the mean of the feedback is
// Vth - (Vin - Vth) R2 / R1, and with R1 = R2 and Vth = Vdd / 2 the
// fraction of clocks with comp = 1 is Vin / Vdd.  Each comp = 1 steps
// count1 (32 bits, counting up, natural wrap), a free-running total of
// the ones.  Timer 2 (PRELOAD2 = N - 1) ticks every N clocks and marks the
// conversion window: on the tick the FSM raises the host interrupt, and the
// host reads COUNT1 and differences it against the previous reading: the
// difference is the count of ones in the window, a linear measure of
// Vin with N - 1 as full scale (the tick clock itself is not counted).
// Sample rate = clk / N; resolution ~ log2(N) bits, so at 60 MHz N = 1024
// gives 58.6 kS/s at 10 bits and N = 65536 915 S/s at 16 bits.  The host's
// subtraction is modulo 2^32 (the total wraps after 2^32 ones, 71 s of a
// full-scale input), and a late read merges two windows without losing a
// count, which a counter that the FSM clears could not offer: there is no
// path from a counter into comm, so the result cannot be pushed into the
// FIFO (see docs/notes/chroma_sigma_delta_notes.md).
//
//   PRISM_SIGNAL    TT Pin        Function
//   ============    ===========   ======================
//   prism_in[2]     ui_in[2]      comparator (RC node above threshold)
//   cond_out[0]     uo_out[1]     feedback, the complement of the comparator
//
//   SAMPLE:  cond_out[0] = !comp (in every state)
//            if (tick) -> IRQ  else if (comp) count1 + 1
//   IRQ:     host interrupt; if (comp) count1 + 1; -> SAMPLE
//
// Host: PRELOAD2 = N - 1 (the window, free-running); CFG0 as the chroma
// sets it (count1 32-bit, counting up, natural wrap); on each interrupt
// read COUNT1 (shard window +0x0C), result = (COUNT1 - previous) mod 2^32.
// =======================================================
module chroma_sdadc
(
   input  wire          clk,
   input  wire          rst_n,
   input  wire          fsm_enable,
   input  wire [31:0]   in_data,       // Inputs to the PRISM
   output wire [20:0]   out_data,      // FSM outputs
   output reg  [1:0]    cond_out,      // Conditional outputs
   output reg  [31:0]   ctrl_reg,      // CFG0 for this chroma
   output reg  [20:0]   pinmux_reg     // uo_out[7:1] source selects
);

   // uo_out[7:1] sources, 3 bits per pin: pin_out[k], cond_out[k], the
   // shifter's output bit, or 7 = this chroma leaves the pin alone
   localparam [2:0]  PIN_OUT0  = 3'd0, PIN_OUT1 = 3'd1, PIN_OUT2 = 3'd2, PIN_OUT3 = 3'd3;
   localparam [2:0]  PIN_COND0 = 3'd4, PIN_COND1 = 3'd5, PIN_SHIFT = 3'd6, PIN_OFF = 3'd7;
   localparam [2:0]  UO1_SRC  = PIN_COND0;      // the feedback bit
   localparam [2:0]  UO2_SRC  = PIN_OFF;
   localparam [2:0]  UO3_SRC  = PIN_OFF;
   localparam [2:0]  UO4_SRC  = PIN_OFF;
   localparam [2:0]  UO5_SRC  = PIN_OFF;
   localparam [2:0]  UO6_SRC  = PIN_OFF;
   localparam [2:0]  UO7_SRC  = PIN_OFF;
   localparam [20:0] PINMUX    = {UO7_SRC, UO6_SRC, UO5_SRC, UO4_SRC, UO3_SRC, UO2_SRC, UO1_SRC};

   // CFG0: count1 is a 32-bit counter (bit 11) counting up (bit 14) with the
   // natural wrap (bit 15 clear); nothing else is used
   localparam [31:0] CTRL      = 32'h0000_4800;

   // =======================================================
   // States
   // =======================================================
   localparam [0:0]  STATE_SAMPLE       = 1'h0;
   localparam [0:0]  STATE_IRQ          = 1'h1;

   reg   [0:0]    curr_state, next_state;

   // =======================================================
   // Inputs
   // =======================================================
   wire           comp;
   wire           tick;

   assign comp                 = in_data[2];     // the comparator
   assign tick                 = in_data[28];    // timer 2: the window

   // =======================================================
   // Outputs
   // =======================================================
   reg            count1_inc;     // OUT_COUNT1_INC_DEC: one more one
   reg            host_irq;       // OUT_HOST_INTERRUPT

   assign out_data[6]          = count1_inc;
   assign out_data[14]         = host_irq;
   // other out_data bits unused by this chroma

   // =======================================================
   // State register
   // =======================================================
   always @(posedge clk or negedge rst_n)
   begin
      if (~rst_n)
         curr_state <= 1'h0;
      else
         curr_state <= fsm_enable ? next_state : 1'h0;
   end

   // =======================================================
   // Next state and outputs
   // =======================================================
   always @*
   begin
      next_state     = curr_state;

      count1_inc     = 1'b0;
      host_irq       = 1'b0;
      cond_out[0]    = 1'b0;
      if (!comp)
         cond_out[0] = 1'b1;           // uo_out[1] = the feedback, !comp, in every state
      cond_out[1]    = 1'b0;
      pinmux_reg     = PINMUX;
      ctrl_reg       = CTRL;

      case (curr_state)
      STATE_SAMPLE:
         begin
            if (tick)
               next_state = STATE_IRQ;
            else if (comp)
               count1_inc = 1'b1;
         end

      STATE_IRQ:
         begin
            host_irq   = 1'b1;
            if (comp)
            begin
               count1_inc = 1'b1;
               next_state = STATE_SAMPLE;
            end
            else
               next_state = STATE_SAMPLE;
         end

      default:
         next_state = STATE_SAMPLE;
      endcase
   end

endmodule
