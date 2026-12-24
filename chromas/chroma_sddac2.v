// =======================================================
// PRISM audio DAC Chroma, v2: a first-order sigma-delta (PDM) modulator
// on one pin from FIFO samples (on the 2026-12-23 counter paths, 4b.14)
//
// The classic first-order modulator: acc <= acc + sample every clock, the
// carry out of the 8-bit add is the output bit.  Over any 256 consecutive
// clocks the accumulator returns to where it started, so the number of
// ones is exactly the sample: the mean of the pin is sample / 256 with no
// carrier line, only shaped noise that rises towards the clock rate (an RC
// on the pin recovers the audio).  PDM rate = one bit per clock = 60 MHz
// (oversampling ratio 1500 for a 20 kHz band: the modulator's own noise is
// about 98 dB down, far below the 8-bit samples' 50 dB; the DAC is as good
// as its samples).
//
// Mechanism: the shard's CRC register is the accumulator in counter mode
// (CFG3[10]) with acc8 (CFG0[5]: the add wraps at 8 bits and input 22 is
// the carry of the last add); OUT_CRC_CLEAR with OUT_CRC_UPDATE adds
// count1 to it, and count1 holds the sample (CFG0[4]: OUT_COUNT1_CLEAR_LOAD
// loads count1 from comm, where the FIFO pop put the sample).  The pin is
// cond_out[0] = input 22 in every state; the add runs in every state too
// (the pop and load clocks included), so the stream never pauses.  Timer 2
// (PRELOAD2 = P - 1) is the sample period: its tick pops the next sample
// into comm, the LOAD clock moves it into count1 and the next add uses it.
// Any period works (a period that is a multiple of 256 makes every
// period's mean exactly sample / 256; otherwise one bit at most); 60 MHz
// / P: P = 256 is 234.4 kS/s, P = 7500 is 8 kS/s, P = 1361 is 44.1 kS/s
// (PRELOAD2 is 24 bits).  When the FIFO runs dry at a tick the chroma
// loads comm with K0 (CONST[7:0], the host's idle level, 0x80 = mid-scale)
// and keeps modulating that until samples arrive, raising the host
// interrupt once per underrun (it starts at that level too); the interrupt
// is also raised in LOAD whenever the FIFO is almost empty (input 21 with
// CFG1[27:26] = 3, level CFG1[19:16]) so the host refills in time.  In
// shard 1 (fractured) the FIFO is FIFO B, which the TX DMA streams from
// PSRAM; the SRAM FIFO holds 2 KB of samples.
//
//   PRISM_SIGNAL    TT Pin        Function
//   ============    ===========   ======================
//   cond_out[0]     uo_out[2]     PDM output (the carry of the last add)
//
//   INIT:    comm <= K0 (the idle level)                        -> ULOAD
//   ULOAD:   count1 <= comm                                     -> URUN
//   URUN:    acc += count1; tick & !empty: pop -> LOAD
//   LOAD:    count1 <= comm; acc += count1; almost empty: irq   -> RUN
//   RUN:     acc += count1; tick & !empty: pop -> LOAD;
//            tick & empty: comm <= K0, host interrupt -> ULOAD (underrun)
//
// Host: CFG3 = CNT_EN; PRELOAD2 = P - 1; CFG1 = ae level in [19:16] and 3
// in [27:26]; CONST K0 = the idle level; FIFO in TX mode (the chroma's
// CFG0, which also sets count1_comm, acc8 and comm_load_k; shift_wide must
// stay clear); push samples at +0x20 (or FIFO32 words with CFG3[11]) and
// refill on the interrupt; RC on the pin: 1 / (2 pi R C) ~ 20 kHz.
// =======================================================
module chroma_sddac2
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
   localparam [2:0]  UO2_SRC  = PIN_COND0;      // the PDM output
   localparam [2:0]  UO3_SRC  = PIN_OFF;
   localparam [2:0]  UO4_SRC  = PIN_OFF;
   localparam [2:0]  UO5_SRC  = PIN_OFF;
   localparam [2:0]  UO6_SRC  = PIN_OFF;
   localparam [2:0]  UO7_SRC  = PIN_OFF;
   localparam [20:0] PINMUX    = {UO7_SRC, UO6_SRC, UO5_SRC, UO4_SRC, UO3_SRC, UO2_SRC, UO1_SRC};

   // CFG0: the FIFO in TX mode (bit 23: the host pushes, OUT_FIFO_WR_RD pops
   // into comm), count1_comm (bit 4: OUT_COUNT1_CLEAR_LOAD takes comm), acc8
   // (bit 5: 8-bit adds, input 22 = the carry) and comm_load_k (bit 30:
   // OUT_COMM_LOAD takes K0 from CONST); bit 6 clear (load, not clear)
   localparam [31:0] CTRL      = 32'h4080_0030;

   // =======================================================
   // States (RUN below LOAD: LOAD's else leg must be a jump, not the INC,
   // since a state entered by INC falls back, prism.v loop_si)
   // =======================================================
   localparam [2:0]  STATE_INIT         = 3'h0;
   localparam [2:0]  STATE_ULOAD        = 3'h1;
   localparam [2:0]  STATE_URUN         = 3'h2;
   localparam [2:0]  STATE_RUN          = 3'h3;
   localparam [2:0]  STATE_LOAD         = 3'h4;

   reg   [2:0]    curr_state, next_state;

   // =======================================================
   // Inputs
   // =======================================================
   wire           fifo_empty;
   wire           fifo_ae;
   wire           carry;
   wire           tick;

   assign fifo_empty           = in_data[20];    // own FIFO empty
   assign fifo_ae              = in_data[21];    // own FIFO almost empty (CFG1[27:26] = 3)
   assign carry                = in_data[22];    // crc_ok: the carry of the last add (acc8)
   assign tick                 = in_data[28];    // timer 2: the sample period

   // =======================================================
   // Outputs
   // =======================================================
   reg            fifo_op;        // OUT_FIFO_WR_RD: pop the next sample into comm
   reg            count1_load;    // OUT_COUNT1_CLEAR_LOAD: count1 <= comm
   reg            crc_clear;      // OUT_CRC_CLEAR with OUT_CRC_UPDATE: acc += count1
   reg            crc_update;     // OUT_CRC_UPDATE
   reg            host_irq;       // OUT_HOST_INTERRUPT
   reg            comm_load;      // OUT_COMM_LOAD: comm <= K0

   assign out_data[5]          = fifo_op;
   assign out_data[7]          = count1_load;
   assign out_data[12]         = crc_clear;
   assign out_data[13]         = crc_update;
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

      fifo_op        = 1'b0;
      count1_load    = 1'b0;
      crc_clear      = 1'b1;           // acc += count1 in every state
      crc_update     = 1'b1;
      host_irq       = 1'b0;
      comm_load      = 1'b0;
      cond_out[0]    = 1'b0;
      if (carry)
         cond_out[0] = 1'b1;           // uo_out[2] = the carry, in every state
      cond_out[1]    = 1'b0;
      pinmux_reg     = PINMUX;
      ctrl_reg       = CTRL;

      case (curr_state)
      STATE_INIT:                      // start at the idle level
         begin
            comm_load  = 1'b1;
            next_state = STATE_ULOAD;
         end

      STATE_ULOAD:                     // count1 <= comm (K0)
         begin
            count1_load = 1'b1;
            next_state  = STATE_URUN;
         end

      STATE_URUN:                      // idle: modulate K0 until a sample comes
         begin
            if (tick & !fifo_empty)
            begin
               fifo_op    = 1'b1;
               next_state = STATE_LOAD;
            end
         end

      STATE_LOAD:                      // count1 <= comm (the sample)
         begin
            count1_load = 1'b1;
            if (fifo_ae)
            begin
               host_irq   = 1'b1;
               next_state = STATE_RUN;
            end
            else
               next_state = STATE_RUN;
         end

      STATE_RUN:                       // a sample period: pop the next at the tick
         begin
            if (tick & !fifo_empty)
            begin
               fifo_op    = 1'b1;
               next_state = STATE_LOAD;
            end
            else if (tick)
            begin
               comm_load  = 1'b1;      // underrun: the idle level, tell the host once
               host_irq   = 1'b1;
               next_state = STATE_ULOAD;
            end
         end

      default:
         next_state = STATE_INIT;
      endcase
   end

endmodule
