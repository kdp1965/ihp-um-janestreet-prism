// =======================================================
// PRISM I2S microphone receiver Chroma (2026-12-27)
//
// An I2S master for one MEMS microphone (MSM261S4030H0, INMP441, SPH0645
// and the like: 24-bit data in a 32-bit slot, standard I2S timing).  The
// chroma generates the bit clock CK and the word select WS = CK / 64,
// holds the microphone's L/R pin low (left channel = the WS-low half),
// shifts the 24 data bits of the left half into comm MSB first on CK's
// rising edges and pushes each complete byte into the RX FIFO: three
// bytes per sample, most significant byte first, two's complement.  The
// right half of the frame (WS high, the microphone tri-stated) is clocked
// but not shifted.
//
// The bit clock comes from count1 counting up and wrapping at PRELOAD:
// count1_term ticks every PRELOAD + 1 clocks and every tick toggles CK,
// so CK = clk / (2 * (PRELOAD + 1)) and the sample rate is CK / 64.  At
// 60 MHz PRELOAD = 9 gives CK = 3.0 MHz and 46.875 kS/s (the data sheet's
// nominal 3.072 MHz / 48 kHz); PRELOAD 11 gives 2.5 MHz / 39.06 kS/s.
// The microphone allows CK from 1.0 to 4.0 MHz (PRELOAD 29 .. 6).  The
// FSM leaves a wait state only on a tick and is back in one within three
// clocks, so PRELOAD must be at least 3.
//
// One frame = 64 CK periods, counted per half in count2 (COMPARE = 31:
// the 32nd falling edge of a half toggles WS and clears count2, so WS
// changes on a falling edge of CK as I2S requires).  The left half is
// period 0 (the I2S one-clock delay: the line is not sampled), periods
// 1 .. 24 (the 24 data bits, MSB first: a shift at the END of each CK high
// half, so the bit the microphone put out at the preceding falling edge
// has had a whole half period to settle) and periods 25 .. 31 (the slot's
// padding, not sampled).  count3 counts the bytes pushed in a half (limit
// 3) and tells the data loop when to stop shifting; it is cleared with
// count2 at the end of the left half.  Because exactly 24 bits are
// shifted per frame, the byte boundaries of comm (shift_term = eight
// shifts) stay aligned with the sample forever: the FIFO holds byte
// triples from the first push on.
//
//   PRISM_SIGNAL    TT Pin        Function
//   ============    ===========   ======================
//   pin_out[0]      uo_out[1]     CK  (bit clock to the microphone)
//   pin_out[1]      uo_out[2]     WS  (word select, low = left channel)
//   pin_out[2]      uo_out[3]     L/R (held low: left channel)
//   ui_in[1]        in_data[1]    DA  (serial data from the microphone)
//
//   R_LO:    CK 0 WS 1.  tick -> R_HI
//   R_HI:    CK 1 WS 1.  tick & count2 >= 31 -> L0_LO (count2 <= 0: WS falls)
//                        tick               -> R_LO  (count2 + 1)
//   L0_LO:   CK 0 WS 0.  tick -> L0_HI             (period 0: the delay bit)
//   L0_HI:   CK 1 WS 0.  tick -> LD_LO2 (count2 + 1, no shift)
//   LD_LO2:  CK 0.       tick & count3 < 3  -> LD_HI
//                        tick & count3 >= 3 -> LP_HI (three bytes done)
//   LD_HI:   CK 1.       tick -> LD_LO (shift DA in, count2 + 1)
//   LD_LO:   CK 0.       tick -> LD_HI; else shift_term -> LD_PUSH
//   LD_PUSH: push comm, count3 + 1, interrupt if the FIFO is almost full -> LD_LO2
//   LP_HI:   CK 1 WS 0.  tick & count2 >= 31 -> R_LO (count2 <= 0, count3 <= 0: WS rises)
//                        tick               -> LP_LO (count2 + 1)
//   LP_LO:   CK 0 WS 0.  tick -> LP_HI
//
// Host side:
//   - PRELOAD  = CK half period in clocks - 1 (9 for 3.0 MHz at 60 MHz)
//   - COMPARE  = 31 (CK periods per WS half - 1); LIMIT3 (+0x59) = 3 (bytes per sample)
//   - CFG1     = almost-full level in [23:20] and 1 in [27:26] (input 21 =
//                almost full) if the interrupt is wanted; CFG2 = CFG3 = 0
//   - FIFO     : RX mode (the chroma's CFG0); three bytes per sample, MSB
//                first, two's complement 24-bit.  The flop FIFO holds five
//                samples (107 us at 46.9 kS/s); CFG0[31] (host-set) puts the
//                shard's 2 KB SRAM FIFO under it: 682 samples, 14.5 ms.
//   - Sync     : the first push after enable is a sample's first byte and
//                exactly three bytes are pushed per sample, so the host
//                reads bytes in triples and must never flush the FIFO or
//                let it overflow while running (a dropped byte shifts the
//                framing); to resync disable PRISM, flush, enable.
//   - Start-up : a MEMS microphone needs some tens of ms of clocks before
//                its output is valid; discard the first samples.
//   - interrupt: once per byte pushed while the FIFO is almost full.
//
// Configuration (ctrl_reg): SHIFT_EN, SHIFT_IN_SEL = 1 (ui_in[1]), MSB
// first into comm, COUNT_UP + WRAP_PRELOAD (the tick), COUNT3_EN (pin_out[3]
// is count3's second command bit), RX FIFO, two-flop input synchroniser.
//
// Board (Arty A7, 2026-12-27, test/programs/i2s_mic, an MSM261S4030H0 at
// 3.3 V): 46,875 samples a second, 0 FIFO overflows with the SRAM FIFO
// and a register-only read loop (a loop that kept its statistics in
// PSRAM managed 40.4 kS/s and lost the framing), DC offset within +-25
// LSB, idle noise about 900 LSB RMS (-78 dBFS), spectrum of a quiet room.
// Details in docs/chroma_verification_log.md.
// =======================================================
module chroma_i2s_mic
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

   // =======================================================
   // Configuration (CFG0 bits, in bit order)
   // =======================================================
   localparam [1:0]  SHIFT_IN_SEL   = 2'd1;  // [1:0]  ui_in[1] feeds the shifter: DA
   localparam [0:0]  MSHIFT_EN      = 1'b0;  // [2]
   localparam [0:0]  COMM_ROM       = 1'b0;  // [3]
   localparam [0:0]  COUNT1_COMM    = 1'b0;  // [4]
   localparam [0:0]  CNT_ACC8       = 1'b0;  // [5]
   localparam [0:0]  CLR_NOT_LOAD   = 1'b0;  // [6]
   localparam [0:0]  LATCH_IN_OUT   = 1'b0;  // [7]
   localparam [0:0]  SHIFT_EN       = 1'b1;  // [8]    shifting enabled
   localparam [0:0]  SHIFT_DIR      = 1'b0;  // [9]    MSB first: the first bit ends in comm[7]
   localparam [0:0]  SHIFT_WIDE     = 1'b0;  // [10]   comm shifts
   localparam [0:0]  COUNT32        = 1'b0;  // [11]
   localparam [0:0]  COUNT3_EN      = 1'b1;  // [12]   pin_out[3] = count3 command bit 1 (clear)
   localparam [0:0]  LATCH_EN       = 1'b0;  // [13]
   localparam [0:0]  COUNT_UP       = 1'b1;  // [14]   count1 counts up ...
   localparam [0:0]  WRAP_PRELOAD   = 1'b1;  // [15]   ... and wraps at PRELOAD: the CK half-period tick
   localparam [0:0]  SHIFT_LOAD_ONE = 1'b0;  // [16]
   localparam [0:0]  COMM_LOAD_ONE  = 1'b0;  // [17]
   localparam [1:0]  IN_SYNC_SEL    = 2'd0;  // [19:18] two synchroniser flops on DA
   localparam [1:0]  CRC_MODE       = 2'd0;  // [21:20] no CRC
   localparam [0:0]  CRC_REFLECT    = 1'b0;  // [22]
   localparam [0:0]  FIFO_DIR_TX    = 1'b0;  // [23]   RX FIFO: the FSM pushes comm
   localparam [0:0]  SEMA_SET_WINS  = 1'b0;  // [24]
   localparam [0:0]  CRC_INIT_ONES  = 1'b0;  // [25]
   localparam [0:0]  CRC_XOR_OUT    = 1'b0;  // [26]
   localparam [0:0]  CRC_SRC_OUT    = 1'b0;  // [27]
   localparam [0:0]  SHIFT_IN_COND  = 1'b0;  // [28]
   localparam [0:0]  FLAG_LATCH     = 1'b0;  // [29]
   localparam [0:0]  COMM_LOAD_K    = 1'b0;  // [30]
   localparam [0:0]  FIFO_SRAM      = 1'b0;  // [31]   flop FIFO by default; the host may set it

   localparam [31:0] CTRL = {FIFO_SRAM, COMM_LOAD_K, FLAG_LATCH, SHIFT_IN_COND,
                             CRC_SRC_OUT, CRC_XOR_OUT, CRC_INIT_ONES, SEMA_SET_WINS, FIFO_DIR_TX,
                             CRC_REFLECT, CRC_MODE, IN_SYNC_SEL, COMM_LOAD_ONE, SHIFT_LOAD_ONE,
                             WRAP_PRELOAD, COUNT_UP, LATCH_EN, COUNT3_EN, COUNT32, SHIFT_WIDE,
                             SHIFT_DIR, SHIFT_EN, LATCH_IN_OUT, CLR_NOT_LOAD,
                             CNT_ACC8, COUNT1_COMM, COMM_ROM, MSHIFT_EN, SHIFT_IN_SEL};

   // uo_out[7:1] sources, 3 bits per pin
   localparam [2:0]  PIN_OUT0  = 3'd0, PIN_OUT1 = 3'd1, PIN_OUT2 = 3'd2, PIN_OUT3 = 3'd3;
   localparam [2:0]  PIN_COND0 = 3'd4, PIN_COND1 = 3'd5, PIN_SHIFT = 3'd6, PIN_OFF = 3'd7;
   localparam [2:0]  UO1_SRC = PIN_OUT0;      // CK
   localparam [2:0]  UO2_SRC = PIN_OUT1;      // WS
   localparam [2:0]  UO3_SRC = PIN_OUT2;      // L/R, held low
   localparam [2:0]  UO4_SRC = PIN_OFF;
   localparam [2:0]  UO5_SRC = PIN_OFF;
   localparam [2:0]  UO6_SRC = PIN_OFF;
   localparam [2:0]  UO7_SRC = PIN_OFF;
   localparam [20:0] PINMUX  = {UO7_SRC, UO6_SRC, UO5_SRC, UO4_SRC, UO3_SRC, UO2_SRC, UO1_SRC};

   // =======================================================
   // States (codes follow case order)
   // =======================================================
   localparam [3:0]  STATE_R_LO    = 4'd0;    // right half, CK low
   localparam [3:0]  STATE_R_HI    = 4'd1;    // right half, CK high
   localparam [3:0]  STATE_L0_LO   = 4'd2;    // left half period 0 (the delay bit), CK low
   localparam [3:0]  STATE_L0_HI   = 4'd3;    // ... CK high, no shift on the fall
   localparam [3:0]  STATE_LD_LO2  = 4'd4;    // data loop, CK low, after a push or period 0
   localparam [3:0]  STATE_LD_HI   = 4'd5;    // data loop, CK high: the fall shifts DA in
   localparam [3:0]  STATE_LD_LO   = 4'd6;    // data loop, CK low: byte complete?
   localparam [3:0]  STATE_LD_PUSH = 4'd7;    // push the byte
   localparam [3:0]  STATE_LP_HI   = 4'd8;    // padding periods, CK high
   localparam [3:0]  STATE_LP_LO   = 4'd9;    // padding periods, CK low

   reg [3:0] curr_state, next_state;

   // =======================================================
   // Inputs
   // =======================================================
   wire        tick;
   wire        half_end;
   wire        shift_term;
   wire        fifo_af;
   wire        bytes_done;

   assign tick        = in_data[10];    // count1_term: every PRELOAD + 1 clocks (count1 wraps)
   assign half_end    = in_data[11];    // count2 >= COMPARE (31): the last CK period of a WS half
   assign shift_term  = in_data[14];    // comm's shift count is 0: a byte is complete
   assign fifo_af     = in_data[21];    // own FIFO almost full (CFG1[27:26] = 1)
   assign bytes_done  = in_data[29];    // count3 >= limit (3): the sample's bytes are in

   // =======================================================
   // Outputs
   // =======================================================
   reg [3:0]   pin_out;        // 0 CK, 1 WS, 2 L/R, 3 count3 command bit 1
   reg         fifo_op;        // 5  OUT_FIFO_WR_RD: push comm
   reg         count1_step;    // 6  OUT_COUNT1_INC_DEC: the bit clock runs in every state
   reg         shift_en;       // 8  OUT_SHIFT: DA into comm
   reg         count2_inc;     // 9  count2 + 1 (with 10: clear)
   reg         count2_dec;     // 10
   reg         count3_cmd;     // 11 OUT_COUNT3: with pin_out[3] 0 -> count3 + 1
   reg         host_irq;       // 14 OUT_HOST_INTERRUPT

   assign out_data[3:0] = pin_out;
   assign out_data[5]   = fifo_op;
   assign out_data[6]   = count1_step;
   assign out_data[8]   = shift_en;
   assign out_data[9]   = count2_inc;
   assign out_data[10]  = count2_dec;
   assign out_data[11]  = count3_cmd;
   assign out_data[14]  = host_irq;
   // other out_data bits unused by this chroma

   // =======================================================
   // State register
   // =======================================================
   always @(posedge clk or negedge rst_n)
   begin
      if (~rst_n)
         curr_state <= 4'h0;
      else
         curr_state <= fsm_enable ? next_state : 4'h0;
   end

   // =======================================================
   // Next state and outputs
   // =======================================================
   always @*
   begin
      next_state  = curr_state;

      pin_out     = 4'b0000;                   // CK low, WS low, L/R low
      fifo_op     = 1'b0;
      count1_step = 1'b1;                      // the half-period tick runs always
      shift_en    = 1'b0;
      count2_inc  = 1'b0;
      count2_dec  = 1'b0;
      count3_cmd  = 1'b0;
      host_irq    = 1'b0;
      cond_out[0] = 1'b0;
      cond_out[1] = 1'b0;
      pinmux_reg  = PINMUX;
      ctrl_reg    = CTRL;

      case (curr_state)
      STATE_R_LO:                              // right half (WS high): clocked, not sampled
         begin
            pin_out[1] = 1'b1;
            if (tick)
               next_state = STATE_R_HI;
         end

      STATE_R_HI:
         begin
            pin_out[0] = 1'b1;
            pin_out[1] = 1'b1;
            if (tick && half_end)             // the 32nd falling edge: WS falls with CK
            begin
               count2_inc = 1'b1;
               count2_dec = 1'b1;              // count2 <= 0
               next_state = STATE_L0_LO;
            end
            else if (tick && !half_end)
            begin
               count2_inc = 1'b1;
               next_state = STATE_R_LO;
            end
         end

      STATE_L0_LO:                             // left half, period 0: the one-clock delay
         begin
            if (tick)
               next_state = STATE_L0_HI;
         end

      STATE_L0_HI:
         begin
            pin_out[0] = 1'b1;
            if (tick)                          // the fall: count only
            begin
               count2_inc = 1'b1;
               next_state = STATE_LD_LO2;
            end
         end

      STATE_LD_LO2:                            // CK low after period 0 or a push
         begin
            if (tick && !bytes_done)
               next_state = STATE_LD_HI;
            else if (tick && bytes_done)
               next_state = STATE_LP_HI;
         end

      STATE_LD_HI:                             // a data bit: sample DA at the end of the high half
         begin
            pin_out[0] = 1'b1;
            if (tick)
            begin
               shift_en   = 1'b1;
               count2_inc = 1'b1;
               next_state = STATE_LD_LO;
            end
         end

      STATE_LD_LO:                             // comm's count is 0 after the eighth shift
         begin
            if (tick)
               next_state = STATE_LD_HI;
            else if (!tick && shift_term)
               next_state = STATE_LD_PUSH;
         end

      STATE_LD_PUSH:                           // one byte of the sample into the FIFO
         begin
            fifo_op    = 1'b1;
            count3_cmd = 1'b1;                 // count3 + 1
            if (fifo_af)
            begin
               host_irq   = 1'b1;
               next_state = STATE_LD_LO2;
            end
            else
               next_state = STATE_LD_LO2;
         end

      STATE_LP_HI:                             // padding periods 25 .. 31: clocked, not sampled
         begin
            pin_out[0] = 1'b1;
            if (tick && half_end)             // the 32nd falling edge: WS rises with CK
            begin
               count2_inc = 1'b1;
               count2_dec = 1'b1;              // count2 <= 0
               pin_out[3] = 1'b1;              // count3 <= 0 (command 10)
               next_state = STATE_R_LO;
            end
            else if (tick && !half_end)
            begin
               count2_inc = 1'b1;
               next_state = STATE_LP_LO;
            end
         end

      STATE_LP_LO:
         begin
            if (tick)
               next_state = STATE_LP_HI;
         end

      default:
         next_state = STATE_R_LO;
      endcase
   end

endmodule
