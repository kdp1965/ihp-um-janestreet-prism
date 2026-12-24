// =======================================================
// PRISM audio DAC Chroma: 8-bit PWM on one pin from FIFO samples
//
// A pulse-width DAC with a 256-clock period (234 kHz at 60 MHz, far above
// audio; an RC low-pass on the pin recovers the sample): the output is high
// for `sample` clocks of every period, low for the rest, 0 = always low,
// 255 = low for one clock.  One sample is popped from the shard's FIFO per
// period (the host pushes them, or with the chroma in shard 1 the TX DMA
// streams them from PSRAM into the SRAM FIFO).  The period is timer 2's,
// PRELOAD2 = 256 k - 1: count3 is 8 bits wide and wraps, so the 256-clock
// carrier repeats k times per sample and the sample rate is 234.4 kS/s / k
// at 60 MHz (k = 1 234.4, k = 3 78.1, k = 5 46.9, k = 6 39.1 kS/s) at a
// constant carrier; a period that is not a multiple of 256 truncates the
// last carrier cycle and distorts the level.
//
// A real first-order sigma-delta (accumulate the sample, output the carry)
// is not buildable from the PRISM's primitives (no adder, counters step by
// one, no counter bit is an input) - see docs/notes/chroma_sigma_delta_notes.md
// for the analysis and the RTL that would add it.
//
// The timebase is timer 2 (PRELOAD2 = 255): its tick (input 28) ends a
// period and pops the next sample into comm; the LOAD clock loads count3's
// limit from comm (which also clears count3), then count3 steps once a
// clock in RUN and the pin shows count3 < limit (cond_out[0] = !count3_ge),
// so the high time is exactly the sample: count3 = 0 .. 254 in the 255 RUN
// clocks, and the LOAD clock is low by its own cond_out.  The pin follows
// the state by one clock (the PRISM registers its outputs).  When the FIFO runs dry at a
// tick the chroma loads comm with K0 (CONST[7:0], the host's idle level,
// 0x80 = mid-scale) and keeps the PWM running at that level, on the same
// 256-clock grid, until samples arrive again, raising the host interrupt
// once per underrun (it also starts at that level); the interrupt
// is also raised in LOAD whenever the FIFO is almost empty (input 21 with
// CFG1[27:26] = 3, level CFG1[19:16]) so the host refills in time: at
// 234 kS/s the 16-byte flop FIFO lasts 68 us, the 2 KB SRAM FIFO 8.7 ms.
//
//   PRISM_SIGNAL    TT Pin        Function
//   ============    ===========   ======================
//   cond_out[0]     uo_out[2]     PWM output (count3 < limit)
//
//   INIT:    comm <= K0 (the idle level)                        -> URLOAD
//   URLOAD:  limit <= comm                                       -> URUN
//   URUN:    count3 + 1; tick & !empty: pop -> LOAD; tick: -> URLOAD
//   LOAD:    limit <= comm; almost empty: host interrupt         -> RUN
//   RUN:     count3 + 1; tick & !empty: pop -> LOAD;
//            tick & empty: comm <= K0, host interrupt -> URLOAD (underrun)
//
// Host: PRELOAD2 = 256 k - 1 (the period); CFG1 = ae level in [19:16] and 3 in
// [27:26] (input 21 = almost empty); CONST K0 = the idle level; FIFO in TX
// mode (the chroma's CFG0 sets it), optionally CFG0 |= FIFO_SRAM; push the
// samples at +0x20 (or FIFO32 words with CFG3[11]), refill on the
// interrupt; the output pin's RC filter: 1 / (2 pi R C) ~ 20 kHz.
// =======================================================
module chroma_sddac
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
   localparam [2:0]  UO1_SRC  = PIN_OFF;
   localparam [2:0]  UO2_SRC  = PIN_COND0;      // the PWM output
   localparam [2:0]  UO3_SRC  = PIN_OFF;
   localparam [2:0]  UO4_SRC  = PIN_OFF;
   localparam [2:0]  UO5_SRC  = PIN_OFF;
   localparam [2:0]  UO6_SRC  = PIN_OFF;
   localparam [2:0]  UO7_SRC  = PIN_OFF;
   localparam [20:0] PINMUX    = {UO7_SRC, UO6_SRC, UO5_SRC, UO4_SRC, UO3_SRC, UO2_SRC, UO1_SRC};

   // CFG0: the FIFO in TX mode (bit 23: the host pushes, OUT_FIFO_WR_RD pops
   // into comm), count3_en (bit 12: pin_out[3] is count3's second command
   // bit) and comm_load_k (bit 30: OUT_COMM_LOAD takes K0 from CONST)
   localparam [31:0] CTRL      = 32'h4080_1000;

   // =======================================================
   // States
   // =======================================================
   localparam [2:0]  STATE_INIT         = 3'h0;
   localparam [2:0]  STATE_URLOAD       = 3'h1;
   localparam [2:0]  STATE_URUN         = 3'h2;
   localparam [2:0]  STATE_RUN          = 3'h3;   // below LOAD: LOAD's else leg must be a jump, not
   localparam [2:0]  STATE_LOAD         = 3'h4;   // the INC (a state entered by INC falls back, prism.v loop_si)

   reg   [2:0]    curr_state, next_state;

   // =======================================================
   // Inputs
   // =======================================================
   wire           fifo_empty;
   wire           fifo_ae;
   wire           tick;
   wire           count3_ge;

   assign fifo_empty           = in_data[20];    // own FIFO empty
   assign fifo_ae              = in_data[21];    // own FIFO almost empty (CFG1[27:26] = 3)
   assign tick                 = in_data[28];    // timer 2: the PWM period
   assign count3_ge            = in_data[29];    // slot default: count3 >= limit

   // =======================================================
   // Outputs
   // =======================================================
   reg            count3_hi;      // pin_out[3]: count3 command bit 1 (CFG0[12])
   reg            fifo_op;        // OUT_FIFO_WR_RD: pop the next sample into comm
   reg            count3_lo;      // OUT_COUNT3: count3 command bit 0
   reg            host_irq;       // OUT_HOST_INTERRUPT
   reg            comm_load;      // OUT_COMM_LOAD: comm <= K0

   assign out_data[3]          = count3_hi;
   assign out_data[5]          = fifo_op;
   assign out_data[11]         = count3_lo;
   assign out_data[14]         = host_irq;
   assign out_data[16]         = comm_load;
   // other out_data bits unused by this chroma

   // =======================================================
   // State register
   // =======================================================
   always @(posedge clk or negedge rst_n)
   begin
      if (~rst_n)
         curr_state <= 3'h0;
      else
         curr_state <= fsm_enable ? next_state : 3'h0;
   end

   // =======================================================
   // Next state and outputs
   // =======================================================
   always @*
   begin
      next_state     = curr_state;

      count3_hi      = 1'b0;
      fifo_op        = 1'b0;
      count3_lo      = 1'b0;
      host_irq       = 1'b0;
      comm_load      = 1'b0;
      cond_out[0]    = 1'b0;
      if (!count3_ge)
         cond_out[0] = 1'b1;           // uo_out[2] = count3 < limit, in every state
      cond_out[1]    = 1'b0;
      pinmux_reg     = PINMUX;
      ctrl_reg       = CTRL;

      case (curr_state)
      STATE_INIT:                      // start at the idle level
         begin
            comm_load  = 1'b1;
            next_state = STATE_URLOAD;
         end

      STATE_URLOAD:                    // limit <= comm (K0), count3 <= 0
         begin
            cond_out[0] = 1'b0;         // the load clock is low whatever count3 says
            count3_hi  = 1'b1;
            count3_lo  = 1'b1;
            next_state = STATE_URUN;
         end

      STATE_URUN:                      // an idle period: count the clocks
         begin
            count3_lo  = 1'b1;
            if (tick & !fifo_empty)
            begin
               fifo_op    = 1'b1;
               next_state = STATE_LOAD;
            end
            else if (tick)
               next_state = STATE_URLOAD;
         end

      STATE_LOAD:                      // limit <= comm (the sample), count3 <= 0
         begin
            cond_out[0] = 1'b0;         // the load clock is low whatever count3 says
            count3_hi  = 1'b1;
            count3_lo  = 1'b1;
            if (fifo_ae)
            begin
               host_irq   = 1'b1;
               next_state = STATE_RUN;
            end
            else
               next_state = STATE_RUN;
         end

      STATE_RUN:                       // a sample period: count the clocks, pop at the tick
         begin
            count3_lo  = 1'b1;
            if (tick & !fifo_empty)
            begin
               fifo_op    = 1'b1;
               next_state = STATE_LOAD;
            end
            else if (tick)
            begin
               comm_load  = 1'b1;      // underrun: the idle level, tell the host once
               host_irq   = 1'b1;
               next_state = STATE_URLOAD;
            end
         end

      default:
         next_state = STATE_INIT;
      endcase
   end

endmodule
