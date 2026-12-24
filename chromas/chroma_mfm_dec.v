// =======================================================
// PRISM MFM decoder Chroma (2026-12-23: 16 states, one shard; 500 kb/s
// HD disks with the hardware CRC, see "Intervals" for the DD limit)
//
// Turns a floppy drive's READ DATA pulses into the bytes of an IBM MFM
// track, in hardware: the A1 sync marks are found from the flux intervals,
// the data bits are separated from the clock bits by a phase the FSM
// carries in its state, every byte is pushed into the RX FIFO, and the
// CRC-16 (CCITT 0x1021, preset 0xFFFF at the first A1) runs in the CRC
// unit so crc_ok is 1 right after the two CRC bytes of a good ID or data
// field.  The host (or the RX DMA) reads A1 A1 A1 FE C H R N CRC CRC, the
// gap, 00s, A1 A1 A1 FB, 512 data bytes, CRC CRC, ... as a byte stream.
//
//   PRISM_SIGNAL    TT Pin        Function
//   ============    ===========   ======================
//   prism_in[2]     ui_in[2]      READ DATA (open collector, a low pulse per flux transition)
//
// Intervals.  In MFM a flux transition sits 2, 3 or 4 half cells after
// the previous one (S / M / L: a data cell is 2 us at 500 kb/s, so the
// intervals are 2 / 3 / 4 us = 120 / 180 / 240 clocks; 4 us cells at
// 250 kb/s).  Two timers measure each interval in clocks and are reset
// at every flux: count2 counts up (count2 >= COMPARE: at least T1
// clocks, the S / M boundary, 150 for HD), count1 counts down from
// PRELOAD and sticks at 0 (count1_term: at least T2 clocks, the M / L
// boundary, 210).  The thresholds are host registers, but count2 and
// COMPARE are 8 bits wide, so a DD disk's S / M boundary (300 clocks)
// does not fit: this decoder is HD only (a DD disk goes through
// chroma_mfm_flux and a software decode; a wider count2 or a 2-clock
// prescale on it is the RTL wish).  The sampler (input 2, falling edge)
// sets "edge pending" on every pulse; the FSM reads the two flags in the
// clock after it sees the flag and resets the timers then.
//
// Raw bits.  A flux is a raw 1 followed by 1 / 2 / 3 raw 0s.  Raw bits
// alternate clock / data; the FSM knows the phase of the next raw 1 (D
// states: a data bit, C states: a clock bit) and emits only the data bits
// into the shifter (cond_out[0] through shift_in_cond, MSB first) with a
// CRC update each:  D,S: 1          D,M: 1 0 (then C)     D,L: 1 0
//                   C,S: 0          C,M: 0   (then D)     C,L: 0 0
// An M interval flips the phase, S and L keep it.  count3 counts the bits
// (limit 8): at the limit the W state pushes comm and reloads the limit,
// which clears the count; when the byte ends with the first bit of a
// two-bit interval, ED0 / EC0 push first and ED0P / EC0P emit the second
// bit a clock later (a third jump target costs a state: 16 in all).
//
// Sync.  The A1 mark with its missing clock (raw 0100 0100 1000 1001) is
// the only place in legal MFM where the sequence L M L occurs (a C2 index
// mark run gives it too): the hunter H0 / H1 / H2 looks for it; at the
// second L (raw bit 12 of the A1, a clock position) it presets the CRC,
// loads comm with the six data bits already passed (1 0 1 0 0 0 = K0 =
// 0x28) and feeds them to the CRC in P1 .. P4 (P4 loops on count3 to the
// limit K2 = 2 for the three zeros, then reloads the limit to 2 so the
// two remaining bits of the A1 complete the first byte); H3 then wants
// the fourth interval to be an M (an A1: raw 15 = 1; C2 C2 and C2 FC
// read L M L S and send the hunter back), emits bit 13 = 0 and hands over
// to the engine at phase D.  The hunt starts at enable (state 0).  The engine
// decodes the following A1 marks as plain 0xA1 bytes (their missing
// clocks are L intervals at phase C, "0 0", exactly the bits 9 and 11),
// so one hunt serves ID and data fields written in one pass; a write
// splice between them can invert the phase, and the CRC is preset once
// per hunt, so the host re-arms the hunter per field (debugger new_si =
// 0, or disable / enable), as an FDC's READ ID / READ DATA commands do.
//
// Host set-up (test: MfmDecTest): CFG2 slot 17 = code 15 (edge pending);
// CFG3 = SMP_EN | SMP_SRC(2) | SMP_FALL; COMPARE = 150; PRELOAD = 210;
// CONST K0 = 0x28, K2 = 2, K3 = 8; CRC_POLY = 0x1021, CRC_EXPECTED = 0;
// FIFO in RX mode (the chroma's CFG0); enable starts the hunt.
// =======================================================
module chroma_mfm_dec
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
   localparam [0:0]  COMM_LOAD_K    = 1'd1;  // OUT_COMM_LOAD loads constant K[{out20, out18}]
   localparam [0:0]  FLAG_LATCH     = 1'd0;  // OUT_LATCH only consumes the sampler's pending flag
   localparam [0:0]  SHIFT_IN_COND  = 1'd1;  // the shifter (and the CRC) take cond_out[0]: the decoded bit
   localparam [0:0]  CRC_SRC_OUT    = 1'd0;  // CRC over the shifter input bit
   localparam [0:0]  CRC_XOR_OUT    = 1'd0;
   localparam [0:0]  CRC_INIT_ONES  = 1'd1;  // CRC-CCITT preset 0xFFFF
   localparam [0:0]  SEMA_SET_WINS  = 1'd0;
   localparam [0:0]  FIFO_DIR_TX    = 1'd0;  // RX: the FSM pushes, the host reads
   localparam [0:0]  CRC_REFLECT    = 1'd0;  // MSB first
   localparam [1:0]  CRC_MODE       = 2'd2;  // CRC-16
   localparam [1:0]  IN_SYNC_SEL    = 2'd0;  // 2-flop sync
   localparam [0:0]  COMM_LOAD_ONE  = 1'd0;
   localparam [0:0]  SHIFT_LOAD_ONE = 1'd0;
   localparam [0:0]  WRAP_PRELOAD   = 1'd0;
   localparam [0:0]  COUNT_UP       = 1'd0;  // count1 counts down to 0 and stays: "at least T2 clocks"
   localparam [0:0]  LATCH2         = 1'd1;  // OUT_LATCH enabled
   localparam [0:0]  COUNT3_EN      = 1'd1;  // pin_out[3] is count3's second command bit (the limit load)
   localparam [0:0]  COUNT32        = 1'd0;
   localparam [0:0]  SHIFT_24_EN    = 1'd0;  // comm shifts
   localparam [0:0]  SHIFT_DIR      = 1'd0;  // MSB first
   localparam [0:0]  SHIFT_EN       = 1'd1;
   localparam [0:0]  LATCH_IN_OUT   = 1'd0;
   localparam [0:0]  CLR_NOT_LOAD   = 1'd0;  // OUT_COUNT1_CLEAR_LOAD loads PRELOAD (T2)
   localparam [1:0]  SHIFT_IN_SEL   = 2'd0;
   localparam [31:0] CTRL           = {FIFO_SRAM, COMM_LOAD_K, FLAG_LATCH, SHIFT_IN_COND,
                                       CRC_SRC_OUT, CRC_XOR_OUT, CRC_INIT_ONES, SEMA_SET_WINS, FIFO_DIR_TX,
                                       CRC_REFLECT, CRC_MODE, IN_SYNC_SEL, COMM_LOAD_ONE, SHIFT_LOAD_ONE,
                                       WRAP_PRELOAD, COUNT_UP, LATCH2, COUNT3_EN, COUNT32, SHIFT_24_EN,
                                       SHIFT_DIR, SHIFT_EN, LATCH_IN_OUT, CLR_NOT_LOAD, 4'h0, SHIFT_IN_SEL};
   localparam [2:0]  PIN_OFF  = 3'd7;
   localparam [20:0] PINMUX   = {PIN_OFF, PIN_OFF, PIN_OFF, PIN_OFF, PIN_OFF, PIN_OFF, PIN_OFF};

   // =======================================================
   // States (the engine's W / E states come in a D and a C flavour)
   // =======================================================
   localparam [3:0]  ST_H0     = 4'd0;    // hunt (from enable): an L
   localparam [3:0]  ST_H1     = 4'd1;    // then an M
   localparam [3:0]  ST_H2     = 4'd2;    // then an L: a mark's missing clock
   localparam [3:0]  ST_P1     = 4'd3;    // CRC <- 1   (the A1's data bits already passed)
   localparam [3:0]  ST_P2     = 4'd4;    // CRC <- 0
   localparam [3:0]  ST_P3     = 4'd5;    // CRC <- 1
   localparam [3:0]  ST_P4     = 4'd6;    // CRC <- 0 0 0 (count3 to the limit 2, then limit 2 again)
   localparam [3:0]  ST_H3     = 4'd7;    // then an M: it is an A1 (a C2 index mark gives an S: hunt on)
   localparam [3:0]  ST_WD     = 4'd8;    // wait for a flux; the next raw 1 is a data bit
   localparam [3:0]  ST_WC     = 4'd9;    // ... a clock bit
   localparam [3:0]  ST_ED     = 4'd10;   // D: emit 1; S -> WD, else -> ED0
   localparam [3:0]  ST_ED0    = 4'd11;   // D: emit 0; M -> WC, L -> WD (byte done: push, then ED0P)
   localparam [3:0]  ST_ED0P   = 4'd12;   // D: the 0 after the push
   localparam [3:0]  ST_EC     = 4'd13;   // C: emit 0; S -> WC, M -> WD, L -> EC0
   localparam [3:0]  ST_EC0    = 4'd14;   // C: emit 0 -> WC (byte done: push, then EC0P)
   localparam [3:0]  ST_EC0P   = 4'd15;   // C: the 0 after the push

   reg   [3:0]    curr_state, next_state;

   // =======================================================
   // Inputs
   // =======================================================
   wire at_t2       = in_data[10];    // count1_term: the interval is at least T2 clocks (L)
   wire at_t1       = in_data[11];    // count2_cmp: at least T1 clocks (M or L)
   wire pending     = in_data[17];    // slot: READ DATA fell
   wire byte_done   = in_data[29];    // count3 >= limit: 8 data bits (2 for the first A1)

   // =======================================================
   // Outputs
   // =======================================================
   reg limit_hi;               // pin_out[3]: count3 command bit 1 (with bit 0: limit load, clears count3)
   reg latch;                  // OUT_LATCH: consume the pending flag
   reg fifo_push;              // OUT_FIFO_WR_RD
   reg count1_dec;             // OUT_COUNT1_INC_DEC: the T2 timer runs in every state
   reg count1_load;            // OUT_COUNT1_CLEAR_LOAD: count1 <= PRELOAD at a flux
   reg shift;                  // OUT_SHIFT: comm <= {comm, cond_out[0]}
   reg count2_inc;             // OUT_COUNT2_INC: the T1 timer runs in every state
   reg count2_dec;             // OUT_COUNT2_DEC: with inc, clear at a flux
   reg count3_cmd;             // OUT_COUNT3: alone + 1 (a bit), with pin_out[3] the limit load
   reg crc_clear;              // OUT_CRC_CLEAR: preset 0xFFFF
   reg crc_update;             // OUT_CRC_UPDATE: the bit on cond_out[0]
   reg comm_load;              // OUT_COMM_LOAD: comm <= K[{k_sel1, k_sel0}]
   reg k_sel0;                 // OUT_K_SEL0
   reg k_sel1;                 // OUT_K_SEL1

   assign out_data[3]  = limit_hi;
   assign out_data[4]  = latch;
   assign out_data[5]  = fifo_push;
   assign out_data[6]  = count1_dec;
   assign out_data[7]  = count1_load;
   assign out_data[8]  = shift;
   assign out_data[9]  = count2_inc;
   assign out_data[10] = count2_dec;
   assign out_data[11] = count3_cmd;
   assign out_data[12] = crc_clear;
   assign out_data[13] = crc_update;
   assign out_data[16] = comm_load;
   assign out_data[18] = k_sel0;
   assign out_data[20] = k_sel1;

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

      limit_hi     = 1'b0;
      latch        = 1'b0;
      fifo_push    = 1'b0;
      count1_dec   = 1'b1;      // both interval timers run in every state ...
      count1_load  = 1'b0;
      shift        = 1'b0;
      count2_inc   = 1'b1;
      count2_dec   = 1'b0;      // ... and are reset in the clock after a flux (inc + dec = clear)
      count3_cmd   = 1'b0;
      crc_clear    = 1'b0;
      crc_update   = 1'b0;
      comm_load    = 1'b0;
      k_sel0       = 1'b0;
      k_sel1       = 1'b0;
      cond_out[0]  = 1'b0;      // the bit emitted (shift_in_cond); 1 only in ED, P1, P3
      cond_out[1]  = 1'b0;
      pinmux_reg   = PINMUX;
      ctrl_reg     = CTRL;

      case (curr_state)
      // ---- the hunter: L, M, L ---------------------------------------------
      ST_H0:
         begin
            if (pending & at_t2)                   // L
            begin
               latch       = 1'b1;
               count1_load = 1'b1;
               count2_dec  = 1'b1;
               next_state  = ST_H1;
            end
            else if (pending)                      // S or M
            begin
               latch       = 1'b1;
               count1_load = 1'b1;
               count2_dec  = 1'b1;
            end
         end

      ST_H1:
         begin
            if (pending & at_t1 & !at_t2)          // M
            begin
               latch       = 1'b1;
               count1_load = 1'b1;
               count2_dec  = 1'b1;
               next_state  = ST_H2;
            end
            else if (pending)
            begin
               latch       = 1'b1;
               count1_load = 1'b1;
               count2_dec  = 1'b1;
               next_state  = ST_H0;
            end
         end

      ST_H2:
         begin
            if (pending & at_t2)                   // L: an A1 mark, its raw bit 12 (a clock bit)
            begin
               latch       = 1'b1;
               count1_load = 1'b1;
               count2_dec  = 1'b1;
               crc_clear   = 1'b1;                 // CRC <= 0xFFFF
               comm_load   = 1'b1;                 // comm <= K0 = 0x28: the six data bits so far
               next_state  = ST_P1;
            end
            else if (pending)
            begin
               latch       = 1'b1;
               count1_load = 1'b1;
               count2_dec  = 1'b1;
               next_state  = ST_H0;
            end
         end

      // ---- the first A1's data bits 1 0 1 0 0 0 into the CRC ------------------
      ST_P1:
         begin
            cond_out[0] = 1'b1;
            crc_update  = 1'b1;                    // 1
            count3_cmd  = 1'b1;                    // limit <= K2 = 2, count3 <= 0 (the P4 loop)
            limit_hi    = 1'b1;
            k_sel1      = 1'b1;
            next_state  = ST_P2;
         end

      ST_P2:
         begin
            crc_update  = 1'b1;                    // 0
            next_state  = ST_P3;
         end

      ST_P3:
         begin
            cond_out[0] = 1'b1;
            crc_update  = 1'b1;                    // 1
            next_state  = ST_P4;
         end

      ST_P4:
         begin
            if (byte_done)                         // the third 0: limit 2 again for bits 13 and 15
            begin
               crc_update  = 1'b1;
               count3_cmd  = 1'b1;
               limit_hi    = 1'b1;
               k_sel1      = 1'b1;
               next_state  = ST_H3;
            end
            else
            begin
               crc_update  = 1'b1;                 // 0, counted
               count3_cmd  = 1'b1;
            end
         end

      ST_H3:                                       // the raw 1 after the missing clock: bit 12 was a
         begin                                     // clock slot, so this is C,M for an A1 (raw 15 = 1)
            if (pending & at_t1 & !at_t2)          // M: an A1.  Emit bit 13 = 0, the phase flips to D
            begin
               shift       = 1'b1;
               crc_update  = 1'b1;
               count3_cmd  = 1'b1;
               latch       = 1'b1;
               count1_load = 1'b1;
               count2_dec  = 1'b1;
               next_state  = ST_WD;
            end
            else if (pending)                      // S: C2 C2 / C2 FC (the index mark) reads L M L S
            begin
               latch       = 1'b1;
               count1_load = 1'b1;
               count2_dec  = 1'b1;
               next_state  = ST_H0;
            end
         end

      // ---- the engine ---------------------------------------------------------
      ST_WD:
         begin
            if (byte_done)
            begin
               fifo_push  = 1'b1;                  // the byte
               count3_cmd = 1'b1;                  // limit <= K3 = 8, count3 <= 0
               limit_hi   = 1'b1;
               k_sel1     = 1'b1;
               k_sel0     = 1'b1;
            end
            else if (pending)
               next_state = ST_ED;
         end

      ST_WC:
         begin
            if (byte_done)
            begin
               fifo_push  = 1'b1;
               count3_cmd = 1'b1;
               limit_hi   = 1'b1;
               k_sel1     = 1'b1;
               k_sel0     = 1'b1;
            end
            else if (pending)
               next_state = ST_EC;
         end

      ST_ED:                                       // the raw 1 is a data bit: emit 1
         begin
            cond_out[0] = 1'b1;
            if (!at_t1)                            // S: the next raw 1 is a data bit again
            begin
               shift       = 1'b1;
               crc_update  = 1'b1;
               count3_cmd  = 1'b1;
               latch       = 1'b1;
               count1_load = 1'b1;
               count2_dec  = 1'b1;
               next_state  = ST_WD;
            end
            else                                   // M or L: a data 0 follows
            begin
               shift       = 1'b1;
               crc_update  = 1'b1;
               count3_cmd  = 1'b1;
               latch       = 1'b1;
               next_state  = ST_ED0;
            end
         end

      ST_ED0:                                      // emit the 0
         begin
            if (!byte_done & at_t2)                // L: the phase stays D
            begin
               shift       = 1'b1;
               crc_update  = 1'b1;
               count3_cmd  = 1'b1;
               count1_load = 1'b1;
               count2_dec  = 1'b1;
               next_state  = ST_WD;
            end
            else if (!byte_done)                   // M: the phase flips to C
            begin
               shift       = 1'b1;
               crc_update  = 1'b1;
               count3_cmd  = 1'b1;
               count1_load = 1'b1;
               count2_dec  = 1'b1;
               next_state  = ST_WC;
            end
            else                                   // the byte ended with the 1: push it before this bit
            begin                                  // moves the shifter (INC: a third target needs a state)
               fifo_push  = 1'b1;
               count3_cmd = 1'b1;                  // limit <= K3 = 8, count3 <= 0
               limit_hi   = 1'b1;
               k_sel1     = 1'b1;
               k_sel0     = 1'b1;
               next_state = ST_ED0P;
            end
         end

      ST_ED0P:                                     // the 0 after the push
         begin
            if (at_t2)
            begin
               shift       = 1'b1;
               crc_update  = 1'b1;
               count3_cmd  = 1'b1;
               count1_load = 1'b1;
               count2_dec  = 1'b1;
               next_state  = ST_WD;
            end
            else
            begin
               shift       = 1'b1;
               crc_update  = 1'b1;
               count3_cmd  = 1'b1;
               count1_load = 1'b1;
               count2_dec  = 1'b1;
               next_state  = ST_WC;
            end
         end

      ST_EC:                                       // the raw 1 is a clock bit: the data bit after it is 0
         begin
            if (!at_t1)                            // S
            begin
               shift       = 1'b1;
               crc_update  = 1'b1;
               count3_cmd  = 1'b1;
               latch       = 1'b1;
               count1_load = 1'b1;
               count2_dec  = 1'b1;
               next_state  = ST_WC;
            end
            else if (!at_t2)                       // M: the phase flips to D
            begin
               shift       = 1'b1;
               crc_update  = 1'b1;
               count3_cmd  = 1'b1;
               latch       = 1'b1;
               count1_load = 1'b1;
               count2_dec  = 1'b1;
               next_state  = ST_WD;
            end
            else                                   // L: a second data 0 (an A1's missing clock)
            begin
               shift       = 1'b1;
               crc_update  = 1'b1;
               count3_cmd  = 1'b1;
               latch       = 1'b1;
               next_state  = ST_EC0;
            end
         end

      ST_EC0:
         begin
            if (!byte_done)
            begin
               shift       = 1'b1;
               crc_update  = 1'b1;
               count3_cmd  = 1'b1;
               count1_load = 1'b1;
               count2_dec  = 1'b1;
               next_state  = ST_WC;
            end
            else                                   // as in ED0: the byte ended with EC's 0
            begin
               fifo_push  = 1'b1;
               count3_cmd = 1'b1;
               limit_hi   = 1'b1;
               k_sel1     = 1'b1;
               k_sel0     = 1'b1;
               next_state = ST_EC0P;
            end
         end

      ST_EC0P:
         begin
            shift       = 1'b1;
            crc_update  = 1'b1;
            count3_cmd  = 1'b1;
            count1_load = 1'b1;
            count2_dec  = 1'b1;
            next_state  = ST_WC;
         end

      default:
         next_state = ST_H0;
      endcase
   end

endmodule
