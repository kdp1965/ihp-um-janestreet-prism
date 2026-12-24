// =======================================================
// PRISM MFM flux playback Chroma (2026-12-23: 10 states, one shard)
//
// The write side of the floppy pair, and the loopback source for the
// capture chroma: it pops interval bytes from the TX FIFO (the SRAM FIFO
// fed by the TX DMA from PSRAM, or the host) and pulses WRITE DATA once
// per byte, 2 * byte + 2 clocks after the previous pulse, so a stream
// recorded by chroma_mfm_flux (byte = floor(T / 2) - 1) plays back with
// the original timing to within one clock.  WRITE GATE is held for the
// whole stream and dropped when the FIFO runs dry: the end of the data,
// or an underrun, both reported by the host interrupt.
//
//   PRISM_SIGNAL    TT Pin        Function
//   ============    ===========   ======================
//   pin_out[0]      uo_out[1]     WRITE DATA pull-low (1 = pull the open-collector line low)
//   pin_out[1]      uo_out[2]     WRITE GATE pull-low (1 = writing)
//   prism_in[3]     ui_in[3]      INDEX (the sampler's falling edge starts a track write)
//
// Timing.  Timer 2 (PRELOAD2 = 1, restart on entry into PULSE) ticks every
// second clock from the start of each pulse; count1 holds the next interval
// (loaded from comm by CFG0[4] as the pulse starts) and counts down one
// per tick in PULSE / WAIT; count1_term (count1 == 0) starts the next
// pulse.  count2 counts the pulse width: WRITE DATA is low for COMPARE + 2
// clocks (COMPARE = 16: 18 clocks = 300 ns; keep COMPARE even so the pop
// clock never falls on a tick).  The FIFO is read one byte ahead: comm
// holds the interval after the one count1 is counting, so a pop that finds
// the FIFO empty still lets the last interval play (WAITL / PULSEL) before
// the gate drops.
//
// Start: a toggle of host_in[0] arms it; the stream starts at the next
// INDEX falling edge (the sampler on input 3), or at once when host_in[1]
// is set (a sector write, or the loopback).  Marker bytes (0 / 1) of a
// capture must be stripped by the host before playing.
//
// Host set-up (test: MfmLoopTest): CFG1 in_prev0 <- host_in[0] (8); CFG2
// slot 17 = code 15 (edge pending); CFG3 = SMP_EN | SMP_SRC(3) | SMP_FALL;
// PRELOAD2 = 1 | T2_RELOAD | T2_STATE(ST_PULSE); COMPARE = 16; FIFO in TX
// mode (the chroma's CFG0), SRAM FIFO as wanted; push the bytes; toggle.
// =======================================================
module chroma_mfm_play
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

   // CFG0 (ctrl_reg), one named field per bit group
   localparam [0:0]  FIFO_SRAM      = 1'd0;  // 0 = the flop FIFO; the host may OR CFG_FIFO_SRAM in
   localparam [0:0]  COMM_LOAD_K    = 1'd0;
   localparam [0:0]  FLAG_LATCH     = 1'd0;
   localparam [0:0]  SHIFT_IN_COND  = 1'd0;
   localparam [0:0]  CRC_SRC_OUT    = 1'd0;
   localparam [0:0]  CRC_XOR_OUT    = 1'd0;
   localparam [0:0]  CRC_INIT_ONES  = 1'd0;
   localparam [0:0]  SEMA_SET_WINS  = 1'd0;
   localparam [0:0]  FIFO_DIR_TX    = 1'd1;  // TX: the host (or the TX DMA) pushes, the FSM pops
   localparam [0:0]  CRC_REFLECT    = 1'd0;
   localparam [1:0]  CRC_MODE       = 2'd0;
   localparam [1:0]  IN_SYNC_SEL    = 2'd0;
   localparam [0:0]  COMM_LOAD_ONE  = 1'd0;
   localparam [0:0]  SHIFT_LOAD_ONE = 1'd0;
   localparam [0:0]  WRAP_PRELOAD   = 1'd0;
   localparam [0:0]  COUNT_UP       = 1'd0;  // count1 counts down to 0
   localparam [0:0]  LATCH2         = 1'd1;  // OUT_LATCH enabled: it consumes the INDEX edge
   localparam [0:0]  COUNT3_EN      = 1'd0;
   localparam [0:0]  COUNT32        = 1'd0;
   localparam [0:0]  SHIFT_24_EN    = 1'd0;
   localparam [0:0]  SHIFT_DIR      = 1'd0;
   localparam [0:0]  SHIFT_EN       = 1'd0;
   localparam [0:0]  LATCH_IN_OUT   = 1'd0;
   localparam [0:0]  CLR_NOT_LOAD   = 1'd0;  // OUT_COUNT1_CLEAR_LOAD loads ...
   localparam [1:0]  SHIFT_IN_SEL   = 2'd0;
   localparam [0:0]  COUNT1_COMM    = 1'd1;  // ... count1 from comm (CFG0[4])
   localparam [31:0] CTRL           = {FIFO_SRAM, COMM_LOAD_K, FLAG_LATCH, SHIFT_IN_COND,
                                       CRC_SRC_OUT, CRC_XOR_OUT, CRC_INIT_ONES, SEMA_SET_WINS, FIFO_DIR_TX,
                                       CRC_REFLECT, CRC_MODE, IN_SYNC_SEL, COMM_LOAD_ONE, SHIFT_LOAD_ONE,
                                       WRAP_PRELOAD, COUNT_UP, LATCH2, COUNT3_EN, COUNT32, SHIFT_24_EN,
                                       SHIFT_DIR, SHIFT_EN, LATCH_IN_OUT, CLR_NOT_LOAD, 1'b0, COUNT1_COMM, 2'b00, SHIFT_IN_SEL};
   localparam [2:0]  PIN_OUT0 = 3'd0, PIN_OUT1 = 3'd1, PIN_OFF = 3'd7;
   localparam [2:0]  UO1_SRC  = PIN_OUT0;          // WRITE DATA pull-low
   localparam [2:0]  UO2_SRC  = PIN_OUT1;          // WRITE GATE pull-low
   localparam [20:0] PINMUX   = {PIN_OFF, PIN_OFF, PIN_OFF, PIN_OFF, PIN_OFF, UO2_SRC, UO1_SRC};

   // =======================================================
   // States
   // =======================================================
   localparam [3:0]  ST_IDLE   = 4'd0;    // wait for the host's toggle
   localparam [3:0]  ST_ARM    = 4'd1;    // wait for INDEX (or host_in[1])
   localparam [3:0]  ST_POP0   = 4'd2;    // the first interval: pop (empty: nothing to play)
   localparam [3:0]  ST_LOAD0  = 4'd3;    // count1 <= comm, then the first pulse
   localparam [3:0]  ST_WAIT   = 4'd4;    // count1 down on the ticks; 0 -> PULSE (not POP + 1: its else must be a jump)
   localparam [3:0]  ST_POP    = 4'd5;    // the next interval into comm (empty: the last one plays)
   localparam [3:0]  ST_PULSE  = 4'd6;    // WRITE DATA low for COMPARE + 1 clocks, count1 <= comm on entry
   localparam [3:0]  ST_WAITL  = 4'd7;    // the last interval
   localparam [3:0]  ST_PULSEL = 4'd8;    // the last pulse
   localparam [3:0]  ST_DONE   = 4'd9;    // gate off, interrupt

   reg   [3:0]    curr_state, next_state;

   // =======================================================
   // Inputs
   // =======================================================
   wire host0       = in_data[8];     // toggles: start
   wire host1       = in_data[9];     // 1 = do not wait for INDEX
   wire count1_term = in_data[10];    // count1 == 0: the interval is over
   wire count2_cmp  = in_data[11];    // count2 >= COMPARE: the pulse is over
   wire in_prev0    = in_data[16];    // host_in[0] at the last start
   wire pending     = in_data[17];    // slot: INDEX fell
   wire fifo_empty  = in_data[20];
   wire tick        = in_data[28];    // timer 2: every second clock from the pulse start

   // =======================================================
   // Outputs
   // =======================================================
   reg wdata_low;              // pin_out[0]
   reg wgate_low;              // pin_out[1]
   reg latch;                  // OUT_LATCH: consume the INDEX edge
   reg fifo_pop;               // OUT_FIFO_WR_RD (TX: pop into comm)
   reg count1_dec;             // OUT_COUNT1_INC_DEC
   reg count1_load;            // OUT_COUNT1_CLEAR_LOAD: count1 <= comm
   reg count2_inc;             // OUT_COUNT2_INC
   reg count2_dec;             // OUT_COUNT2_DEC (with inc: clear)
   reg host_irq;               // OUT_HOST_INTERRUPT

   assign out_data[0]  = wdata_low;
   assign out_data[1]  = wgate_low;
   assign out_data[4]  = latch;
   assign out_data[5]  = fifo_pop;
   assign out_data[6]  = count1_dec;
   assign out_data[7]  = count1_load;
   assign out_data[9]  = count2_inc;
   assign out_data[10] = count2_dec;
   assign out_data[14] = host_irq;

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
      next_state   = curr_state;

      wdata_low    = 1'b0;
      wgate_low    = 1'b0;
      latch        = 1'b0;
      fifo_pop     = 1'b0;
      count1_dec   = 1'b0;
      count1_load  = 1'b0;
      count2_inc   = 1'b0;
      count2_dec   = 1'b0;
      host_irq     = 1'b0;
      cond_out[0]  = 1'b0;
      cond_out[1]  = 1'b0;
      pinmux_reg   = PINMUX;
      ctrl_reg     = CTRL;

      case (curr_state)
      ST_IDLE:
         begin
            if (host0 ^ in_prev0)
               next_state = ST_ARM;
         end

      ST_ARM:
         begin
            if (pending | host1)                   // INDEX fell, or no index wait
            begin
               latch      = 1'b1;
               next_state = ST_POP0;
            end
         end

      ST_POP0:
         begin
            wgate_low = 1'b1;
            if (fifo_empty)
               next_state = ST_DONE;
            else
            begin
               fifo_pop   = 1'b1;                  // comm <= interval 1
               next_state = ST_LOAD0;
            end
         end

      ST_LOAD0:
         begin
            wgate_low   = 1'b1;
            count1_load = 1'b1;                    // count1 <= interval 1
            count2_inc  = 1'b1;
            count2_dec  = 1'b1;                    // count2 cleared for the first pulse
            next_state  = ST_PULSE;                // the stream starts with a pulse: byte k is the gap
         end                                       // between pulses k and k + 1, as it was captured

      ST_WAIT:
         begin
            wgate_low = 1'b1;
            if (count1_term)
            begin
               count1_load = 1'b1;                 // count1 <= comm: the next interval starts now
               count2_inc  = 1'b1;
               count2_dec  = 1'b1;                 // inc + dec = clear count2
               next_state  = ST_PULSE;
            end
            else if (tick)
               count1_dec = 1'b1;
         end

      ST_POP:                                      // WRITE DATA still low: the pulse's last clock
         begin
            wgate_low = 1'b1;
            wdata_low = 1'b1;
            count1_dec = 1'b1;                      // one tick's worth off the count: the pipeline (the registered
                                                    // inputs) adds two clocks per interval, this takes them back
            if (fifo_empty)
               next_state = ST_WAITL;
            else
            begin
               fifo_pop   = 1'b1;                  // comm <= the interval after this one
               next_state = ST_WAIT;
            end
         end

      ST_PULSE:                                    // timer 2 restarts on entry
         begin
            wgate_low  = 1'b1;
            wdata_low  = 1'b1;
            count2_inc = 1'b1;
            if (count2_cmp)
               next_state = ST_POP;
            else if (tick)
               count1_dec = 1'b1;
         end

      ST_WAITL:                                    // the last interval: comm is stale
         begin
            wgate_low = 1'b1;
            if (count1_term)
            begin
               count2_inc  = 1'b1;
               count2_dec  = 1'b1;
               next_state  = ST_PULSEL;
            end
            else if (tick)
               count1_dec = 1'b1;
         end

      ST_PULSEL:
         begin
            wgate_low  = 1'b1;
            wdata_low  = 1'b1;
            count2_inc = 1'b1;
            if (count2_cmp)
               next_state = ST_DONE;
         end

      ST_DONE:
         begin
            host_irq   = 1'b1;                     // gate off (default outputs)
            next_state = ST_IDLE;
         end

      default:
         next_state = ST_IDLE;
      endcase
   end

endmodule
