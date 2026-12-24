// =======================================================
// PRISM sigma-delta ADC Chroma, v2: the window count into the FIFO
// (on the 2026-12-23 counter paths, section 4b.14)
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
// holds the RC node at the threshold and the fraction of clocks with
// comp = 1 is Vin / Vdd (R1 = R2, threshold Vdd / 2).  Each comp = 1 steps
// the CRC register's counter (CFG3[10], OUT_CRC_UPDATE).  Timer 2
// (PRELOAD2 = N - 1) ticks every N clocks and ends the window: the FSM
// exports the count's low byte into comm (OUT_LOAD_CRC with
// OUT_CRC_UPDATE), pushes it into the RX FIFO, exports the high byte,
// presets the count and pushes the high byte (the two pushes three clocks
// apart), then counts again.  Five clocks of every window are not counted
// (the tick clock, the two exports, the low push between them and the
// preset), so full scale is N - 5 and the host reads two bytes per window
// from the FIFO (+0x20, low byte first), or the RX DMA (4y) moves them
// into PSRAM; the host interrupt is raised when the FIFO is almost full
// (input 21 with CFG1[27:26] = 1, level CFG1[23:20]).  Sample rate = clk /
// N: at 60 MHz N = 1024 is 58.6 kS/s with counts 0 .. 1019 (10 bits),
// N = 65536 is 915 S/s at 16 bits.  N up to 65541 fits the two bytes.
//
//   PRISM_SIGNAL    TT Pin        Function
//   ============    ===========   ======================
//   prism_in[2]     ui_in[2]      comparator (RC node above threshold)
//   cond_out[0]     uo_out[1]     feedback, the complement of the comparator
//
//   SAMPLE:  cond_out[0] = !comp (in every state)
//            if (tick) -> EXP_LO  else if (comp) count + 1
//   EXP_LO:  comm <= count[7:0]; almost full: host interrupt -> PUSH_LO
//   PUSH_LO: push comm                                       -> EXP_HI
//   EXP_HI:  comm <= count[15:8]                             -> CLR
//   CLR:     count <= 0                                      -> PUSH_HI
//   PUSH_HI: push comm; if (comp) count + 1                  -> SAMPLE
//
// Host: CFG3 = CNT_EN (counter mode); PRELOAD2 = N - 1; CFG1 = af level
// in [23:20] and 1 in [27:26]; FIFO in RX mode (the chroma's CFG0); read
// two bytes per window at +0x20, count = lo | hi << 8 = Vin / Vdd * (N - 5).
// =======================================================
module chroma_sdadc2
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

   // CFG0: FIFO in RX mode (bit 23 clear: the FSM pushes comm), shift_wide
   // clear (the export then loads comm), nothing else
   localparam [31:0] CTRL      = 32'h0000_0000;

   // =======================================================
   // States
   // =======================================================
   localparam [2:0]  STATE_SAMPLE       = 3'h0;
   localparam [2:0]  STATE_EXP_LO       = 3'h1;
   localparam [2:0]  STATE_PUSH_LO      = 3'h2;
   localparam [2:0]  STATE_EXP_HI       = 3'h3;
   localparam [2:0]  STATE_CLR          = 3'h4;
   localparam [2:0]  STATE_PUSH_HI      = 3'h5;

   reg   [2:0]    curr_state, next_state;

   // =======================================================
   // Inputs
   // =======================================================
   wire           comp;
   wire           fifo_af;
   wire           tick;

   assign comp                 = in_data[2];     // the comparator
   assign fifo_af              = in_data[21];    // own FIFO almost full (CFG1[27:26] = 1)
   assign tick                 = in_data[28];    // timer 2: the window

   // =======================================================
   // Outputs
   // =======================================================
   reg            fifo_op;        // OUT_FIFO_WR_RD: push comm
   reg            crc_clear;      // OUT_CRC_CLEAR: preset the count
   reg            crc_update;     // OUT_CRC_UPDATE: count + 1 (with OUT_LOAD_CRC: export)
   reg            host_irq;       // OUT_HOST_INTERRUPT
   reg            load_crc;       // OUT_LOAD_CRC: with OUT_CRC_UPDATE comm <= count byte
   reg            k_sel0;         // OUT_K_SEL0: the byte exported

   assign out_data[5]          = fifo_op;
   assign out_data[12]         = crc_clear;
   assign out_data[13]         = crc_update;
   assign out_data[14]         = host_irq;
   assign out_data[17]         = load_crc;
   assign out_data[18]         = k_sel0;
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
      crc_clear      = 1'b0;
      crc_update     = 1'b0;
      host_irq       = 1'b0;
      load_crc       = 1'b0;
      k_sel0         = 1'b0;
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
               next_state = STATE_EXP_LO;
            else if (comp)
               crc_update = 1'b1;
         end

      STATE_EXP_LO:                    // comm <= count[7:0]
         begin
            load_crc   = 1'b1;
            crc_update = 1'b1;
            if (fifo_af)
            begin
               host_irq   = 1'b1;
               next_state = STATE_PUSH_LO;
            end
            else
               next_state = STATE_PUSH_LO;
         end

      STATE_PUSH_LO:                   // (no count: the two bytes must agree)
         begin
            fifo_op    = 1'b1;
            next_state = STATE_EXP_HI;
         end

      STATE_EXP_HI:                    // comm <= count[15:8]
         begin
            load_crc   = 1'b1;
            crc_update = 1'b1;
            k_sel0     = 1'b1;
            next_state = STATE_CLR;
         end

      STATE_CLR:                       // count <= 0 (comm keeps the high byte)
         begin
            crc_clear  = 1'b1;
            next_state = STATE_PUSH_HI;
         end

      STATE_PUSH_HI:                   // three clocks after the low push
         begin
            fifo_op    = 1'b1;
            if (comp)
            begin
               crc_update = 1'b1;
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
