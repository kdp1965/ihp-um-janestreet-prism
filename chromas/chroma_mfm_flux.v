// =======================================================
// PRISM MFM flux capture Chroma (2026-12-23: 5 states, one shard)
//
// A Greaseweazle-style raw flux recorder for a floppy drive's READ DATA
// line: one byte per flux transition, the time since the previous one in
// units of 2 clocks (33.3 ns at 60 MHz), pushed into the RX FIFO (the flop
// FIFO, the SRAM FIFO with CFG0[31], or on to PSRAM by the RX DMA).  The
// host, or a Python decoder, turns the intervals into MFM bits.
//
//   PRISM_SIGNAL    TT Pin        Function
//   ============    ===========   ======================
//   prism_in[2]     ui_in[2]      READ DATA (open collector, a low pulse per flux transition)
//   prism_in[3]     ui_in[3]      INDEX (open collector, low once per revolution)
//
// Timing.  count1 counts up and wraps at PRELOAD = 1: count1_term is a tick
// every second clock.  The CRC register in counter mode (CFG3[10]) counts
// the ticks (OUT_CRC_UPDATE) while it is below 255 (crc_ok = count >=
// CRC_EXPECTED = 255 stops it: the saturation value for a gap with no
// flux).  The sampler (CFG3: input 2, falling edge, no actions) sets its
// "edge pending" flag on every READ DATA pulse; WAIT jumps to EXP, which
// exports the count's low byte into comm (OUT_LOAD_CRC + OUT_CRC_UPDATE),
// consumes the flag (OUT_LATCH) and clears count1 so the tick phase
// restarts at the edge; PUSH pushes comm and presets the count.  Every
// byte is therefore floor(T / 2) - 1 for an interval of T clocks between
// two falling edges: deterministic, no tick-phase jitter.  HD (500 kb/s,
// 2 us cells: T = 120 / 180 / 240) gives 59 / 89 / 119, DD (250 kb/s)
// 119 / 179 / 239; 255 means "8.5 us or more".
//
// INDEX.  count3 (limit 1 from the host) is a one-bit flag holding the
// INDEX level last recorded; when the pin differs from it WAIT jumps to
// EXP as well, EXP finds no pending flux and goes to MARK, which pushes a
// marker byte: K0 = 0x00 when INDEX fell (the start of a revolution), K1 =
// 0x01 when it rose, and updates the flag (count3 clear / + 1).  Intervals
// are never below 28, so 0 and 1 are free.  The flux interval straddling a
// marker loses the ticks of the EXP / MARK clocks (up to 1 unit).  A flux
// arriving during MARK is not lost (the pending flag is sticky), it is
// exported two clocks later.  The first two bytes after enable are a
// marker (the flag starts at 0, INDEX idles high) and the time since
// enable: the host drops them.
//
// Host set-up (test: MfmFluxTest): CFG3 = CNT_EN | SMP_EN | SMP_SRC(2) |
// SMP_FALL; CFG2 slot 17 = code 15 (edge pending); PRELOAD = 1;
// CRC_EXPECTED = 255; LIMIT3 = 1; CONST K0 = 0, K1 = 1; FIFO in RX mode
// (the chroma's CFG0), SRAM FIFO as wanted; RX DMA for a whole revolution.
// =======================================================
module chroma_mfm_flux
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
   localparam [0:0]  COMM_LOAD_K    = 1'd1;  // OUT_COMM_LOAD loads constant K[{out20, out18}]: the markers
   localparam [0:0]  FLAG_LATCH     = 1'd0;  // OUT_LATCH only consumes the sampler's pending flag
   localparam [0:0]  SHIFT_IN_COND  = 1'd0;
   localparam [0:0]  CRC_SRC_OUT    = 1'd0;
   localparam [0:0]  CRC_XOR_OUT    = 1'd0;
   localparam [0:0]  CRC_INIT_ONES  = 1'd0;  // the preset is 0
   localparam [0:0]  SEMA_SET_WINS  = 1'd0;
   localparam [0:0]  FIFO_DIR_TX    = 1'd0;  // RX: the FSM pushes, the host (or the DMA) reads
   localparam [0:0]  CRC_REFLECT    = 1'd0;
   localparam [1:0]  CRC_MODE       = 2'd0;  // off: the register is the counter (CFG3[10])
   localparam [1:0]  IN_SYNC_SEL    = 2'd0;  // 2-flop sync
   localparam [0:0]  COMM_LOAD_ONE  = 1'd0;
   localparam [0:0]  SHIFT_LOAD_ONE = 1'd0;
   localparam [0:0]  WRAP_PRELOAD   = 1'd1;  // count1 wraps at PRELOAD = 1: a tick every 2 clocks
   localparam [0:0]  COUNT_UP       = 1'd1;
   localparam [0:0]  LATCH2         = 1'd1;  // OUT_LATCH enabled
   localparam [0:0]  COUNT3_EN      = 1'd1;  // pin_out[3] is count3's second command bit (the clear)
   localparam [0:0]  COUNT32        = 1'd0;
   localparam [0:0]  SHIFT_24_EN    = 1'd0;  // the export loads comm
   localparam [0:0]  SHIFT_DIR      = 1'd0;
   localparam [0:0]  SHIFT_EN       = 1'd0;
   localparam [0:0]  LATCH_IN_OUT   = 1'd0;
   localparam [0:0]  CLR_NOT_LOAD   = 1'd1;  // OUT_COUNT1_CLEAR_LOAD clears count1 (the tick phase)
   localparam [1:0]  SHIFT_IN_SEL   = 2'd0;
   localparam [31:0] CTRL           = {FIFO_SRAM, COMM_LOAD_K, FLAG_LATCH, SHIFT_IN_COND,
                                       CRC_SRC_OUT, CRC_XOR_OUT, CRC_INIT_ONES, SEMA_SET_WINS, FIFO_DIR_TX,
                                       CRC_REFLECT, CRC_MODE, IN_SYNC_SEL, COMM_LOAD_ONE, SHIFT_LOAD_ONE,
                                       WRAP_PRELOAD, COUNT_UP, LATCH2, COUNT3_EN, COUNT32, SHIFT_24_EN,
                                       SHIFT_DIR, SHIFT_EN, LATCH_IN_OUT, CLR_NOT_LOAD, 4'h0, SHIFT_IN_SEL};
   // No pins driven: a recorder
   localparam [2:0]  PIN_OFF  = 3'd7;
   localparam [20:0] PINMUX   = {PIN_OFF, PIN_OFF, PIN_OFF, PIN_OFF, PIN_OFF, PIN_OFF, PIN_OFF};

   // =======================================================
   // States
   // =======================================================
   localparam [2:0]  ST_WAIT   = 3'd0;    // count ticks; a flux or an INDEX change -> EXP
   localparam [2:0]  ST_EXP    = 3'd1;    // flux: comm <= count[7:0], restart the tick; else MARK
   localparam [2:0]  ST_PUSH   = 3'd2;    // push the interval, preset the count
   localparam [2:0]  ST_MARK   = 3'd3;    // comm <= 0 (INDEX fell) or 1 (rose), record the level
   localparam [2:0]  ST_MPUSH  = 3'd4;    // push the marker

   reg   [2:0]    curr_state, next_state;

   // =======================================================
   // Inputs
   // =======================================================
   wire index      = in_data[3];     // INDEX level (1 = idle)
   wire tick       = in_data[10];    // count1_term: every second clock
   wire pending    = in_data[17];    // slot: READ DATA fell (sampler edge not yet consumed)
   wire saturated  = in_data[22];    // crc_ok: count >= 255
   wire idx_flag   = in_data[29];    // count3 >= 1: the INDEX level last recorded

   // =======================================================
   // Outputs
   // =======================================================
   reg count3_hi;              // pin_out[3]: count3 command bit 1 (with bit 0: clear)
   reg latch;                  // OUT_LATCH: consume the pending flag
   reg fifo_push;              // OUT_FIFO_WR_RD
   reg count1_step;            // OUT_COUNT1_INC_DEC: the tick generator runs in every state
   reg count1_clear;           // OUT_COUNT1_CLEAR_LOAD: restart the tick phase at the edge
   reg count3_cmd;             // OUT_COUNT3: alone + 1 (flag := 1), with pin_out[3] clear
   reg crc_clear;              // OUT_CRC_CLEAR: preset the count to 0
   reg crc_update;             // OUT_CRC_UPDATE: count + 1 (with OUT_LOAD_CRC: export)
   reg comm_load;              // OUT_COMM_LOAD: comm <= K[{k_sel1, k_sel0}]
   reg load_crc;               // OUT_LOAD_CRC
   reg k_sel0;                 // OUT_K_SEL0

   assign out_data[3]  = count3_hi;
   assign out_data[4]  = latch;
   assign out_data[5]  = fifo_push;
   assign out_data[6]  = count1_step;
   assign out_data[7]  = count1_clear;
   assign out_data[11] = count3_cmd;
   assign out_data[12] = crc_clear;
   assign out_data[13] = crc_update;
   assign out_data[16] = comm_load;
   assign out_data[17] = load_crc;
   assign out_data[18] = k_sel0;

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
      next_state   = curr_state;

      count3_hi    = 1'b0;
      latch        = 1'b0;
      fifo_push    = 1'b0;
      count1_step  = 1'b1;      // the tick generator never stops
      count1_clear = 1'b0;
      count3_cmd   = 1'b0;
      crc_clear    = 1'b0;
      crc_update   = 1'b0;
      comm_load    = 1'b0;
      load_crc     = 1'b0;
      k_sel0       = 1'b0;
      cond_out[0]  = 1'b0;
      cond_out[1]  = 1'b0;
      pinmux_reg   = PINMUX;
      ctrl_reg     = CTRL;

      case (curr_state)
      ST_WAIT:
         begin
            if (pending | (index ^ idx_flag))       // a flux, or INDEX changed
               next_state = ST_EXP;
            else if (tick & !saturated)            // one more unit, up to 255
               crc_update = 1'b1;
         end

      ST_EXP:
         begin
            if (pending)
            begin
               load_crc     = 1'b1;                 // comm <= count[7:0]
               crc_update   = 1'b1;
               latch        = 1'b1;                 // the flux is consumed
               count1_clear = 1'b1;                 // the tick phase restarts at the edge
               next_state   = ST_PUSH;
            end
            else
               next_state   = ST_MARK;              // INDEX changed
         end

      ST_PUSH:
         begin
            fifo_push  = 1'b1;                      // the interval byte
            crc_clear  = 1'b1;                      // count <= 0
            next_state = ST_WAIT;
         end

      ST_MARK:
         begin
            if (index)
            begin
               comm_load  = 1'b1;                   // comm <= K1 = 1: INDEX rose
               k_sel0     = 1'b1;
               count3_cmd = 1'b1;                   // flag := 1 (count3 + 1)
               next_state = ST_MPUSH;
            end
            else
            begin
               comm_load  = 1'b1;                   // comm <= K0 = 0: INDEX fell
               count3_hi  = 1'b1;                   // flag := 0 (count3 clear: output 3 alone; with 11 it would load the limit)
               next_state = ST_MPUSH;
            end
         end

      ST_MPUSH:
         begin
            fifo_push  = 1'b1;                      // the marker byte
            next_state = ST_WAIT;
         end

      default:
         next_state = ST_WAIT;
      endcase
   end

endmodule
