// =======================================================
// PRISM PRBS-7 checker Chroma (2026-12-23: 7 states)
//
// The error-detector half of a bit-error-rate tester for the stream of
// chroma_prbs_gen (PRBS-7, x^7 + x^6 + 1): it recovers the bit clock from
// the data edges, seeds its own LFSR from the received bits, then runs
// free and compares every received bit with its prediction.  Errors are
// counted in the 32-bit counter (the CRC register in counter mode), a
// window of bits with too many errors is a loss of synchronisation: the
// host interrupt, a re-seed, and the SYNC pin low meanwhile.
//
//   PRISM_SIGNAL    TT Pin        Function
//   ============    ===========   ======================
//   prism_in[2]     ui_in[2]      RX: the bit stream (2-flop synchronised)
//   pin_out[0]      uo_out[2]     SYNC: high while the checker is locked
//   pin_out[1]      uo_out[3]     ERR: one clock high per bit error
//
// Bit clock: count1 counts up and wraps at PRELOAD (= bit period - 1); the
// edge sampler (CFG3: input 2, either edge, timer action, preset k = 1)
// sets count1 to PRELOAD >> 1 on every edge of RX, so the tick lands past
// the middle of each bit and tracks the transmitter's clock (a PRBS has an
// edge every two bits on average).  The FSM never touches count1.
//
// The LFSR is the comm shifter as in the generator: LSB first, the newest
// bit at comm[7], stages 7 and 6 at comm[1] and comm[2], the feedback (the
// prediction of the next bit) f = comm[1] ^ comm[2] on cond_out[0], which
// is also the shifter's input (CFG0[28]).  Seeding shifts RX in instead:
// cond_out[0] = RX in SYNC.  Comparing RX with f at the tick would need
// four inputs in one decision tree (tick, RX, comm[1], comm[2]: a LUT3),
// so the prediction is parked beforehand: LAT, the clock after every
// shift, asserts OUT_LATCH while cond_out[0] = f, which stores f in
// latched_in[0] (input 12), and RUN compares RX with that at the tick.
// (A first version latched in the same clock as the shift and so parked
// the bit just compared: the latch sees the register before the shift.)
//
//   START: SYNC low; wait for an edge on RX (the sampler's pending flag,
//          input slot 18): the bit clock is centred from here on, and a
//          dead line (no edges) never locks.  Then comm <= preload[7:0]
//          (any value: 8 bits will replace it; the load starts the shift
//          count at 1) and to SYNC
//   SYNC:  at each tick shift RX in; after the eighth bit to LAT
//   LAT:   latch f (the prediction of the next bit), to RUN
//   RUN:   at the tick: RX != prediction to ERR, else to OK
//   OK:    shift f in, count3 + 1 (the window), to LAT; at the window's
//          end (count3 >= LIMIT3) to WEND instead
//   ERR:   the same, plus count2 + 1 (errors in the window) and the error
//          counter + 1 (OUT_CRC_UPDATE in counter mode), ERR pin high
//   WEND:  latch f; count2 >= COMPARE: loss of sync, interrupt, back to
//          START (an edge, the load, the seed); else clear both counts,
//          back to RUN
//
// RUN, OK (or ERR), LAT (or WEND), RUN is three clocks per bit, so the bit
// period may be as short as 3 clocks (20 Mb/s at 60 MHz); the sampler's
// preset is the limit there too (at 3 clocks the tick is the bit's last
// clock).  A single bit error counts exactly once: the
// LFSR runs on its own predictions, not on the received bits, so there is
// no error multiplication.  After a slip the window shows ~50 % errors,
// WEND declares the loss and the checker is locked again 8 bits after
// the re-seed; the errors counted meanwhile stay in the counter (as a
// BERT's "errored seconds" do).  The host computes the BER from the error
// count and the bits elapsed (clocks / bit period from its own timer).
// A line without edges never locks (START waits for one), so a dead line
// shows SYNC low rather than a false lock on all zeros, the weakness of a
// PRBS checker that seeds blindly; a line that dies while locked gives
// one loss-of-sync interrupt and SYNC low until it comes back.  One edge
// followed by all zeros still seeds zeros and locks (every PRBS checker
// without a zeros detector does), and a checker enabled while the line
// idles high at the generator's IDLE level locks on that and counts
// errors until the pattern arrives: zero the error counter (write CRC)
// and the interrupt once SYNC is up, as a BERT operator resets the
// counters after sync.
//
// Host side: PRELOAD = bit period - 1; CFG2 = 6 | (7 << 4) | (15 << 8)
// (slot 16 = comm[1], slot 17 = comm[2], slot 18 = the sampler's pending
// flag); CFG3 = SMP_EN | SMP_SRC(2) | SMP_ANY |
// SMP_TIMER | SMP_PRESET(1) | CNT_EN; LIMIT3 = window - 1 bits (0-255);
// COMPARE = errors per window that mean a loss of sync (e.g. LIMIT3 = 31,
// COMPARE = 8); CRC = 0 presets the error counter, read it at CRC.
// =======================================================
module chroma_prbs_chk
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
   localparam [0:0]  LATCH_IN_OUT       = 1'b0;   // latched_in = {shift_data, cond_out[0]}
   localparam [0:0]  SHIFT_EN           = 1'b1;
   localparam [0:0]  SHIFT_DIR          = 1'b1;   // LSB first: the new bit enters at comm[7]
   localparam [0:0]  SHIFT_24_EN        = 1'b0;   // the 8-bit comm shifter is the LFSR
   localparam [0:0]  COUNT32            = 1'b0;
   localparam [0:0]  COUNT3_EN          = 1'b1;   // pin_out[3] is count3's second command bit (clear)
   localparam [0:0]  LATCH2             = 1'b1;   // OUT_LATCH enabled: it stores the prediction
   localparam [0:0]  COUNT_UP           = 1'b1;   // count1 counts up ...
   localparam [0:0]  WRAP_PRELOAD       = 1'b1;   // ... and wraps at PRELOAD: the bit clock
   localparam [0:0]  SHIFT_LOAD_ONE     = 1'b0;
   localparam [0:0]  COMM_LOAD_ONE      = 1'b1;   // the seed load counts one: shift_term on the eighth bit
   localparam [1:0]  IN_SYNC_SEL        = 2'd0;   // two flops on RX
   localparam [1:0]  CRC_MODE           = 2'd0;   // no CRC: the register is the error counter (CFG3[10])
   localparam [0:0]  CRC_REFLECT        = 1'b0;
   localparam [0:0]  FIFO_DIR_TX        = 1'b0;
   localparam [0:0]  SEMA_SET_WINS      = 1'b0;
   localparam [0:0]  CRC_INIT_ONES      = 1'b0;   // OUT_CRC_CLEAR would preset the counter to 0 (unused)
   localparam [0:0]  CRC_XOR_OUT        = 1'b0;
   localparam [0:0]  CRC_SRC_OUT        = 1'b0;
   localparam [0:0]  SHIFT_IN_COND      = 1'b1;   // the shifter takes cond_out[0]: RX while seeding, f after
   localparam [0:0]  FLAG_LATCH         = 1'b0;
   localparam [0:0]  COMM_LOAD_K        = 1'b0;   // the seed load takes preload[7:0] (don't care)
   localparam [0:0]  FIFO_SRAM          = 1'b0;
   localparam [2:0]  PIN_OUT0 = 3'd0, PIN_OUT1 = 3'd1, PIN_OFF = 3'd7;
   localparam [2:0]  UO2_SRC  = PIN_OUT0;          // SYNC
   localparam [2:0]  UO3_SRC  = PIN_OUT1;          // ERR
   localparam [20:0] PINMUX   = {PIN_OFF, PIN_OFF, PIN_OFF, PIN_OFF, UO3_SRC, UO2_SRC, PIN_OFF};

   // =======================================================
   // States
   // =======================================================
   localparam [2:0]  STATE_START     = 3'd0;   // wait for an edge, load comm: the seed's shift count starts here
   localparam [2:0]  STATE_SYNC      = 3'd1;   // eight received bits into the LFSR
   localparam [2:0]  STATE_LAT       = 3'd2;   // park the prediction of the next bit
   localparam [2:0]  STATE_RUN       = 3'd3;   // wait for the tick: compare
   localparam [2:0]  STATE_OK        = 3'd4;   // the bit was right: advance
   localparam [2:0]  STATE_ERR       = 3'd5;   // the bit was wrong: advance and count
   localparam [2:0]  STATE_WEND      = 3'd6;   // end of a window: still in sync?

   reg   [2:0]    curr_state, next_state;

   // =======================================================
   // Inputs
   // =======================================================
   wire           rx;
   wire           tick;
   wire           too_many;
   wire           predicted;
   wire           shift_term;
   wire           comm1;
   wire           comm2;
   wire           edge_seen;
   wire           win_end;

   assign rx                   = in_data[2];      // ui_in[2] through the synchroniser
   assign tick                 = in_data[10];     // count1_term: the bit clock, mid-bit
   assign too_many             = in_data[11];     // count2 >= COMPARE: errors in this window
   assign predicted            = in_data[12];     // latched_in[0]: f stored by OUT_LATCH
   assign shift_term           = in_data[14];     // the eighth seed bit is due
   assign comm1                = in_data[16];     // slot: comm[1], LFSR stage 7
   assign comm2                = in_data[17];     // slot: comm[2], LFSR stage 6
   assign edge_seen            = in_data[18];     // slot: the sampler's pending flag, an edge on RX
   assign win_end              = in_data[29];     // count3 >= LIMIT3

   // =======================================================
   // Outputs
   // =======================================================
   reg            sync_pin;       // pin_out[0]: locked
   reg            err_pin;        // pin_out[1]: a bit error
   reg            count3_clr;     // pin_out[3]: count3 command bit 1 (alone: clear)
   reg            latch;          // OUT_LATCH: latched_in[0] <= cond_out[0] (the prediction)
   reg            count1_step;    // OUT_COUNT1_INC_DEC: the bit clock runs in every state
   reg            shift_en;       // OUT_SHIFT
   reg            count2_inc;     // an error in the window; with the decrement: clear
   reg            count2_dec;
   reg            count3_inc;     // OUT_COUNT3 (alone: + 1): a bit of the window
   reg            err_count;      // OUT_CRC_UPDATE: the 32-bit error counter + 1
   reg            host_irq;       // OUT_HOST_INTERRUPT: loss of sync
   reg            comm_load;      // OUT_COMM_LOAD: comm <= preload[7:0], shift count 1

   assign out_data[0]          = sync_pin;
   assign out_data[1]          = err_pin;
   assign out_data[3]          = count3_clr;
   assign out_data[4]          = latch;
   assign out_data[6]          = count1_step;
   assign out_data[8]          = shift_en;
   assign out_data[9]          = count2_inc;
   assign out_data[10]         = count2_dec;
   assign out_data[11]         = count3_inc;
   assign out_data[13]         = err_count;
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

      sync_pin       = 1'b0;
      err_pin        = 1'b0;
      count3_clr     = 1'b0;
      latch          = 1'b0;
      count1_step    = 1'b1;
      shift_en       = 1'b0;
      count2_inc     = 1'b0;
      count2_dec     = 1'b0;
      count3_inc     = 1'b0;
      err_count      = 1'b0;
      host_irq       = 1'b0;
      comm_load      = 1'b0;
      cond_out[0]    = 1'b0;      // the shifter's input: RX while seeding, the feedback f after
      cond_out[1]    = 1'b0;
      pinmux_reg     = PINMUX;
      ctrl_reg       = {FIFO_SRAM, COMM_LOAD_K, FLAG_LATCH, SHIFT_IN_COND,
                        CRC_SRC_OUT, CRC_XOR_OUT, CRC_INIT_ONES, SEMA_SET_WINS, FIFO_DIR_TX,
                        CRC_REFLECT, CRC_MODE, IN_SYNC_SEL, COMM_LOAD_ONE, SHIFT_LOAD_ONE,
                        WRAP_PRELOAD, COUNT_UP, LATCH2, COUNT3_EN,
                        COUNT32, SHIFT_24_EN, SHIFT_DIR, SHIFT_EN, LATCH_IN_OUT, CLR_NOT_LOAD,
                        3'h0, MSHIFT_EN, SHIFT_IN_SEL};

      case (curr_state)
      STATE_START:                                 // an edge centres the bit clock; the seed's shift count starts at the load
         begin
            if (edge_seen)
            begin
               comm_load   = 1'b1;
               next_state  = STATE_SYNC;
            end
         end

      STATE_SYNC:                                  // eight received bits
         begin
            cond_out[0] = 1'b0;
            if (rx)
               cond_out[0] = 1'b1;
            if (tick && shift_term)
            begin
               shift_en    = 1'b1;                 // the eighth
               next_state  = STATE_LAT;
            end
            else if (tick)
            begin
               shift_en    = 1'b1;
               next_state  = STATE_SYNC;
            end
         end

      STATE_LAT:                                   // the prediction of the next bit into latched_in[0]
         begin
            sync_pin    = 1'b1;
            cond_out[0] = 1'b0;
            if (comm1 != comm2)
               cond_out[0] = 1'b1;
            latch       = 1'b1;
            next_state  = STATE_RUN;
         end

      STATE_RUN:                                   // at the tick: does RX match the prediction?
         begin
            sync_pin    = 1'b1;
            if (tick && (rx != predicted))
               next_state  = STATE_ERR;
            else if (tick)
               next_state  = STATE_OK;
         end

      STATE_OK:                                    // advance the LFSR
         begin
            sync_pin    = 1'b1;
            cond_out[0] = 1'b0;
            if (comm1 != comm2)
               cond_out[0] = 1'b1;
            shift_en    = 1'b1;
            count3_inc  = 1'b1;
            if (win_end)
               next_state  = STATE_WEND;
            else
               next_state  = STATE_LAT;
         end

      STATE_ERR:                                   // the same, and count the error
         begin
            sync_pin    = 1'b1;
            err_pin     = 1'b1;
            cond_out[0] = 1'b0;
            if (comm1 != comm2)
               cond_out[0] = 1'b1;
            shift_en    = 1'b1;
            count3_inc  = 1'b1;
            count2_inc  = 1'b1;
            err_count   = 1'b1;
            if (win_end)
               next_state  = STATE_WEND;
            else
               next_state  = STATE_LAT;
         end

      STATE_WEND:                                  // the window is over: too many errors is a loss of sync
         begin
            sync_pin    = 1'b1;
            cond_out[0] = 1'b0;
            if (comm1 != comm2)
               cond_out[0] = 1'b1;
            latch       = 1'b1;                    // as LAT does
            if (too_many)
            begin
               host_irq    = 1'b1;                 // re-seed from the next edge
               count2_inc  = 1'b1;
               count2_dec  = 1'b1;
               count3_clr  = 1'b1;
               next_state  = STATE_START;
            end
            else
            begin
               count2_inc  = 1'b1;
               count2_dec  = 1'b1;
               count3_clr  = 1'b1;
               next_state  = STATE_RUN;
            end
         end

      default:
         next_state = STATE_START;
      endcase
   end

endmodule
