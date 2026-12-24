// =======================================================
// PRISM PRBS-7 generator Chroma (2026-12-23: 6 states)
//
// The pattern half of a bit-error-rate tester: a PRBS-7 (ITU-T O.150,
// x^7 + x^6 + 1, period 127) bit stream at a bit clock set by PRELOAD,
// with a lab BERT's "inject one error" button.  Its partner is
// chroma_prbs_chk, the error detector; the two fit one fractured PRISM
// (generator in shard 0, checker in shard 1) or run alone.
//
//   PRISM_SIGNAL    TT Pin        Function
//   ============    ===========   ======================
//   cond_out[1]     uo_out[1]     TX: the PRBS bit stream (idle high)
//
// The LFSR is the 8-bit comm shifter in Fibonacci form.  comm shifts LSB
// first (the newest bit enters at comm[7], the oldest leaves comm[0]), so
// stage k of the LFSR (k = 1 newest .. 7 oldest) is comm[8 - k] and comm[0]
// is an eighth stage, a copy of the output one bit later.  The feedback
// x^7 + x^6 + 1 is stage 7 xor stage 6 = comm[1] ^ comm[2], computed as
// cond_out[0] (a LUT2 of input slots 16 = comm[1] and 17 = comm[2]) and
// shifted in with CFG0[28] (the shifter takes cond_out[0] instead of a
// pin).  The bit on the pin is comm[0] (shift_data), through cond_out[1]
// so that INJ can show its complement for exactly one bit.
//
// The CRC unit cannot be the LFSR: it is a Galois LFSR of 8 / 16 / 32
// bits (PRBS-7 / 15 / 31 are 7 / 15 / 31 wide), and nothing but crc_ok
// (value == expected) reads its state; OUT_LOAD_CRC into comm destroys
// it (an 8-bit CRC is zero after the load).  Hence the shifter + LUT.
//
// Bit clock: count1 counts up and wraps at PRELOAD (= bit period - 1), a
// free-running tick the FSM never reloads; the register shifts once per
// tick, in the clock after it (RUN, ADV, RUN: a period of 2 clocks is the
// minimum, 30 Mb/s at 60 MHz).  The shift is a state of its own because a
// state that waits for the tick, tests the injection request, computes
// the feedback (two inputs) and drives the pin from comm[0] needs six
// mux inputs in an arrangement the compiler's wire mapper does not find.
//
//   IDLE:     TX high; host_in[0] = 1 starts the pattern (count2 cleared)
//   RUN:      TX = comm[0]; the tick leads to ADV, or with an error
//             injection pending (count2 >= COMPARE = 1: the edge sampler
//             adds every toggle of host_in[1] to count2) to INJ_ADV
//   ADV:      shift the feedback in, back to RUN
//   INJ_ADV:  the same shift, then INJ
//   INJ:      TX = !comm[0] until the tick
//   INJ_END:  shift, TX still inverted for this last clock, clear count2,
//             back to RUN.  The LFSR state is untouched, so the stream has
//             exactly one wrong bit and the checker counts exactly one
//
// Host side: PRELOAD = bit period - 1; COMM = the seed (any value with
// comm[7:1] != 0, e.g. 0x7F); COMPARE = 1; CFG2 = 6 | (7 << 4) (slot 16 =
// comm[1], slot 17 = comm[2]); CFG3 = SMP_EN | SMP_SRC(9) | SMP_ANY |
// SMP_CNT2 (count2 + 1 on every edge of host_in[1]); HOST = 1 to run,
// flip host_in[1] (write HOST = 1 ^ 2 ...) to inject one error.  The
// pattern stops when the PRISM is disabled (RUN does not watch host_in[0]:
// its six input muxes are full).
// =======================================================
module chroma_prbs_gen
(
   input  wire          clk,
   input  wire          rst_n,
   input  wire          fsm_enable,
   input  wire [31:0]   in_data,       // Inputs to the PRISM
   output wire [20:0]   out_data,      // FSM outputs
   output reg  [1:0]    cond_out,      // Conditional outputs
   output reg  [31:0]   ctrl_reg,      // CFG0 for this chroma
   output reg  [20:0]   pinmux_reg     // uo_out[7:1] source selects (see prism_periph.v)
);

   // =======================================================
   // Configuration
   // =======================================================
   localparam [1:0]  SHIFT_IN_SEL       = 2'd0;
   localparam [0:0]  MSHIFT_EN          = 1'b0;
   localparam [0:0]  CLR_NOT_LOAD       = 1'b0;
   localparam [0:0]  LATCH_IN_OUT       = 1'b0;
   localparam [0:0]  SHIFT_EN           = 1'b1;
   localparam [0:0]  SHIFT_DIR          = 1'b1;   // LSB first: the new bit enters at comm[7], shift_data = comm[0]
   localparam [0:0]  SHIFT_24_EN        = 1'b0;   // the 8-bit comm shifter is the LFSR
   localparam [0:0]  COUNT32            = 1'b0;
   localparam [0:0]  COUNT3_EN          = 1'b0;
   localparam [0:0]  LATCH2             = 1'b0;
   localparam [0:0]  COUNT_UP           = 1'b1;   // count1 counts up ...
   localparam [0:0]  WRAP_PRELOAD       = 1'b1;   // ... and wraps at PRELOAD: the bit clock
   localparam [0:0]  SHIFT_LOAD_ONE     = 1'b0;
   localparam [0:0]  COMM_LOAD_ONE      = 1'b0;
   localparam [1:0]  IN_SYNC_SEL        = 2'd0;
   localparam [1:0]  CRC_MODE           = 2'd0;   // no CRC
   localparam [0:0]  CRC_REFLECT        = 1'b0;
   localparam [0:0]  FIFO_DIR_TX        = 1'b0;
   localparam [0:0]  SEMA_SET_WINS      = 1'b0;
   localparam [0:0]  CRC_INIT_ONES      = 1'b0;
   localparam [0:0]  CRC_XOR_OUT        = 1'b0;
   localparam [0:0]  CRC_SRC_OUT        = 1'b0;
   localparam [0:0]  SHIFT_IN_COND      = 1'b1;   // the shifter takes cond_out[0]: the LFSR feedback
   localparam [0:0]  FLAG_LATCH         = 1'b0;
   localparam [0:0]  COMM_LOAD_K        = 1'b0;
   localparam [0:0]  FIFO_SRAM          = 1'b0;
   localparam [2:0]  PIN_COND1 = 3'd5, PIN_OFF = 3'd7;
   localparam [2:0]  UO1_SRC  = PIN_COND1;         // TX
   localparam [20:0] PINMUX   = {PIN_OFF, PIN_OFF, PIN_OFF, PIN_OFF, PIN_OFF, PIN_OFF, UO1_SRC};

   // =======================================================
   // States
   // =======================================================
   localparam [2:0]  STATE_IDLE      = 3'd0;   // TX high until the host starts the pattern
   localparam [2:0]  STATE_RUN       = 3'd1;   // wait for the tick
   localparam [2:0]  STATE_ADV       = 3'd2;   // shift the feedback in
   localparam [2:0]  STATE_INJ_ADV   = 3'd3;   // the same, then the inverted bit
   localparam [2:0]  STATE_INJ       = 3'd4;   // this bit inverted on the pin
   localparam [2:0]  STATE_INJ_END   = 3'd5;   // its shift, still inverted

   reg   [2:0]    curr_state, next_state;

   // =======================================================
   // Inputs
   // =======================================================
   wire           shift_data;
   wire           host0;
   wire           tick;
   wire           inject;
   wire           comm1;
   wire           comm2;

   assign shift_data           = in_data[7];      // comm[0]: the bit on the pin
   assign host0                = in_data[8];      // run
   assign tick                 = in_data[10];     // count1_term: the bit clock
   assign inject               = in_data[11];     // count2 >= COMPARE (1): a host_in[1] toggle was counted
   assign comm1                = in_data[16];     // slot: comm[1], LFSR stage 7
   assign comm2                = in_data[17];     // slot: comm[2], LFSR stage 6

   // =======================================================
   // Outputs
   // =======================================================
   reg            count1_step;    // OUT_COUNT1_INC_DEC: the bit clock runs in every state
   reg            shift_en;       // OUT_SHIFT: the feedback bit enters the LFSR
   reg            count2_inc;     // with the decrement: clear count2 (the injection is done)
   reg            count2_dec;

   assign out_data[6]          = count1_step;
   assign out_data[8]          = shift_en;
   assign out_data[9]          = count2_inc;
   assign out_data[10]         = count2_dec;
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

      count1_step    = 1'b1;
      shift_en       = 1'b0;
      count2_inc     = 1'b0;
      count2_dec     = 1'b0;
      cond_out[0]    = 1'b0;      // the feedback bit, comm[1] ^ comm[2]
      cond_out[1]    = 1'b1;      // TX
      pinmux_reg     = PINMUX;
      ctrl_reg       = {FIFO_SRAM, COMM_LOAD_K, FLAG_LATCH, SHIFT_IN_COND,
                        CRC_SRC_OUT, CRC_XOR_OUT, CRC_INIT_ONES, SEMA_SET_WINS, FIFO_DIR_TX,
                        CRC_REFLECT, CRC_MODE, IN_SYNC_SEL, COMM_LOAD_ONE, SHIFT_LOAD_ONE,
                        WRAP_PRELOAD, COUNT_UP, LATCH2, COUNT3_EN,
                        COUNT32, SHIFT_24_EN, SHIFT_DIR, SHIFT_EN, LATCH_IN_OUT, CLR_NOT_LOAD,
                        3'h0, MSHIFT_EN, SHIFT_IN_SEL};

      case (curr_state)
      STATE_IDLE:                                  // TX idles high; the host seeds comm and starts
         begin
            cond_out[1] = 1'b1;
            if (host0)
            begin
               count2_inc  = 1'b1;
               count2_dec  = 1'b1;                 // no injection pending
               next_state  = STATE_RUN;
            end
         end

      STATE_RUN:                                   // TX = comm[0]; wait for the tick
         begin
            cond_out[1] = 1'b0;
            if (shift_data)
               cond_out[1] = 1'b1;
            if (tick && inject)
               next_state  = STATE_INJ_ADV;
            else if (tick)
               next_state  = STATE_ADV;
         end

      STATE_ADV:                                   // the feedback bit enters the LFSR
         begin
            cond_out[0] = 1'b0;
            if (comm1 != comm2)
               cond_out[0] = 1'b1;
            cond_out[1] = 1'b0;
            if (shift_data)
               cond_out[1] = 1'b1;
            shift_en    = 1'b1;
            next_state  = STATE_RUN;
         end

      STATE_INJ_ADV:                               // the same shift; the new bit goes out inverted
         begin
            cond_out[0] = 1'b0;
            if (comm1 != comm2)
               cond_out[0] = 1'b1;
            cond_out[1] = 1'b0;
            if (shift_data)
               cond_out[1] = 1'b1;
            shift_en    = 1'b1;
            next_state  = STATE_INJ;
         end

      STATE_INJ:                                   // TX = !comm[0] until the tick
         begin
            cond_out[1] = 1'b1;
            if (shift_data)
               cond_out[1] = 1'b0;
            if (tick)
               next_state  = STATE_INJ_END;
         end

      STATE_INJ_END:                               // the shift of this boundary, the pin still inverted
         begin
            cond_out[0] = 1'b0;
            if (comm1 != comm2)
               cond_out[0] = 1'b1;
            cond_out[1] = 1'b1;
            if (shift_data)
               cond_out[1] = 1'b0;
            shift_en    = 1'b1;
            count2_inc  = 1'b1;
            count2_dec  = 1'b1;                    // the injection is done
            next_state  = STATE_RUN;
         end

      default:
         next_state = STATE_IDLE;
      endcase
   end

endmodule
