// =======================================================
// PRISM LIN 2.x slave node Chroma (2026-12-23: 31 states)
//
// A LIN slave on one bus wire: break detection, sync and protected
// identifier, one subscribe frame (the data into FIFO A with the checksum
// verified) and one publish frame (the data from FIFO B with the checksum
// appended), classic or enhanced checksum by the identifier, a wake-up
// pulse on request.  The bus is a pulled-up wire behind a transceiver (or
// an open-drain buffer): one output means "pull the bus dominant", the
// wire's level comes back on an input.
//
//   PRISM_SIGNAL    TT Pin        Function
//   ============    ===========   ======================
//   prism_in[0]     ui_in[0]      LIN RX: the bus level (1 = recessive), also the shifter input
//   cond_out[0]     uo_out[1]     LIN TX pull-low (1 = drive dominant; a transceiver's TXD is its inverse)
//
// Timing.  Receive: count1 counts up and wraps at PRELOAD (= bit - 1), so
// count1_term is a tick once per bit; the sampler (CFG3: input 0, falling
// edge, timer action, preset k = 1) sets count1 to PRELOAD >> 1 on every
// falling edge, which puts the ticks half a bit after each 1 -> 0 edge:
// the start bit and every data bit are sampled at their middle and the
// FSM never reloads count1 for timing (the UART receiver's bit clock).
// Transmit: timer 2 (PRELOAD2 = bit - 1, restart on entry into TXS) is
// the bit clock, because our own falling edges would move count1.  count1
// is also the checksum addend (CFG0[4]: OUT_COUNT1_CLEAR_LOAD loads it
// from comm) - a load between two bytes is harmless, the next start edge
// presets it again.  PRELOAD must be >= 255 for that (a loaded byte must
// sit below the wrap value), i.e. a bit of 256 clocks or more.
//
// Break: a byte is received as usual; at the stop-bit sample (9.5 bits)
// the bus still dominant means a break candidate, and count3, which
// counted the byte's ticks (8 data + the stop sample = 9), goes on
// counting dominant ticks until it reaches LIMIT3 (10: dominant at the
// 10.5-bit tick = a run of at least 10.5 bits; LIN asks for >= 11 nominal,
// a 0x00 byte is 9.5).  A recessive tick before that is a corrupted byte
// (back to IDLE).  The delimiter needs no state: the sync byte's own start
// edge is the next event (SYNC_WAIT).
//
// Checksum (the CRC register in counter mode with acc8, CFG0[5]): the
// LIN checksum is the inverted modulo-256 sum with end-around carry.  Per
// byte: count1 <= comm, count += count1, and if the add carried, count +
// 1 (ACC1 / ACC2 / ACC3).  The inversion at the end is 0xFF - sum: export
// the low byte into comm, count1 <= comm, preset the register to all ones
// (CFG0[25]) and count -= count1 (TXCEXP / TXCLD / TXCSUB), then export
// again and send the byte.  A received frame is good when the sum of all
// its bytes including the checksum is 0xFF: a final + 1 then carries, and
// crc_ok (FLAGS[10]) is that carry for the host to read.
//
// The sync byte is checked by the same arithmetic: before it the register
// is set to 0xAA (preset 0xFF, += K1 = 0xAB via count1, the clock after
// the load: count1 is the free-running bit clock), so 0x55 and only 0x55 makes
// it 0xFF, detected by + 1 -> carry (SYNCV).  0xFF or 0x00 (after that
// + 1) are both zero in ones' complement, so the frame's sum is unaffected.
//
// Identifiers: the PID byte is compared whole (parity bits included, so a
// wrong parity matches nothing): comm == K3 is the subscribe PID, count2 ==
// comm the publish PID (the host writes count2 once; the FSM never counts
// it).  Classic checksum (the PID not summed) when ID[5:3] = 111 (IDs 56-63:
// the diagnostic frames 60 / 61), read from comm bits 5:3 on input slots.
//
// Phase, in two FSM flags (OUT_LATCH + FLAG_LATCH: flag2 from output 19,
// F1 from cond_out[1]; cond_out[0] is the bus pin and is 0 in every state
// that latches, so F0 is always 0):
//   flag2 F1
//     0   0  IGNORE  (after a frame, a foreign PID, a bad sync: wait for a break)
//     0   1  HEADER  (break seen: the sync byte, then the PID)
//     1   1  DATA    (subscribe: every byte is pushed and summed until the bus
//                     is quiet for LIMIT3 ticks, then + 1 and the interrupt)
//     1   0  TX      (publish: data bytes from FIFO B; back to IGNORE as the
//                     checksum byte goes out, which is how TXNEXT knows it was last)
//
// In the HEADER phase every byte is summed and then tested with + 1: a
// carry means the register was 0xFF, i.e. the sync byte landed on the 0xAA
// preset (the register is now 0x00: the enhanced sum starts); no carry
// means the byte was the PID (0x00 + PID + 1): - 1 restores the sum and
// the PID is matched.  A classic-checksum PID (ID 56-63, comm[5:3] = 111)
// is not added in ACC2: the register is preset to 0xFF instead, which is
// 0 in ones' complement, and SYNCV sends such a byte to the PID match
// whatever the carry.
//
// Subscribe: FIFO A gets PID, data bytes and the checksum byte (the frame
// length is not known to the slave: the end is LIMIT3 ticks of silence);
// then the host interrupt with FLAGS[10] = 1 for a good checksum.
// Publish: the PID's sum loaded count1 with the PID (ACC1), so the bit
// clock is restarted from 0 (comm <= K0, ACC1 again) right after the
// match, about 10 clocks after the 9.5-bit stop sample: the next tick is
// one bit later, at 10.5 bits (response space half a bit), and the bytes
// in FIFO B go out until it is empty, then the checksum, then the
// interrupt.  The same count1 load shifts the receive ticks of the
// silence timeout by up to a bit (it counts 10 ticks from the last byte's
// value, not from its edge): the frame ends 9 to 10 bit times after the
// last byte's start edge.  Wake-up: host_in[1] high in IDLE pulls
// the bus dominant for LIMIT3 ticks (10 bits) and interrupts; the host
// clears host_in[1] before the pulse ends.
//
// Host set-up (see lin_tests.py): PRELOAD = bit - 1 (>= 255); PRELOAD2 =
// (bit - 1) | reload | state TXS; CFG3 = CNT_EN | SMP_EN | SMP_SRC(0) |
// SMP_FALL | SMP_TIMER | SMP_PRESET(1); CFG2: slot 0 (in 16) = comm == K3,
// slot 1 (in 17) = sampler pending, slots 2 / 3 (in 18 / 19) = comm[5] /
// comm[4], in 30 = comm[3], in 31 = flag2; CONST K3 = subscribe PID, K1 =
// 0xAB, K0 = 0; LIMIT3 = 10; after enabling: COUNT2 = publish PID; shard 1
// CFG0 = FIFO TX (FIFO B holds the publish response).
//
// Not done: a break arriving less than LIMIT3 ticks after a subscribe
// response (the frame's end interrupt is skipped, the bytes stay in FIFO
// A), bit-error detection while transmitting, auto-baud from the sync byte
// (the FSM cannot write PRELOAD), event-triggered frames, go-to-sleep in
// hardware (subscribe to PID 0x3C and let the host decide).  Accepted
// though non-standard: a classic PID (0x3C, 0x7D, 0xFE, 0xBF) right after
// the break with no sync byte.
// =======================================================
module chroma_lin_slave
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
   // Configuration (CFG0 bit numbers, docs/prism_interface.md section 3)
   // =======================================================
   localparam [31:0] CFG0 = (32'h1 << 4)     // count1_comm: OUT_COUNT1_CLEAR_LOAD loads count1 from comm
                          | (32'h1 << 5)     // acc8: 8-bit adds, crc_ok = the carry of the last add
                          | (32'h1 << 8)     // shift_en
                          | (32'h1 << 9)     // shift_dir: LSB first (the newest bit enters at comm[7], comm[0] leaves)
                          | (32'h1 << 12)    // count3_en: pin_out[3] is count3's second command bit
                          | (32'h1 << 13)    // latch_en: OUT_LATCH enabled
                          | (32'h1 << 14)    // count_up: count1 counts up ...
                          | (32'h1 << 15)    // wrap_preload: ... and wraps at PRELOAD: a tick per bit
                          | (32'h1 << 17)    // comm_load_one: a comm load / pop sets its count to 1 (shift_term after 7 shifts)
                          | (32'h1 << 25)    // crc_init_ones: the preset is all ones (0xFF in acc8)
                          | (32'h1 << 29)    // flag_latch: OUT_LATCH stores {cond_out[1:0]} and output 19 (the phase)
                          | (32'h1 << 30);   // comm_load_k: OUT_COMM_LOAD takes K[{out20, out18}]
   // shift_in_sel = 0 (ui_in[0]), crc_mode = 0 (counter mode), FIFO A in RX mode, 2-flop input sync

   // uo_out[7:1] sources, 3 bits per pin: pin_out[k], cond_out[k], the
   // shifter's output bit, or 7 = this chroma leaves the pin alone
   localparam [2:0]  PIN_OUT0  = 3'd0, PIN_OUT1 = 3'd1, PIN_OUT2 = 3'd2, PIN_OUT3 = 3'd3;
   localparam [2:0]  PIN_COND0 = 3'd4, PIN_COND1 = 3'd5, PIN_SHIFT = 3'd6, PIN_OFF = 3'd7;
   localparam [2:0]  UO1_SRC  = PIN_COND0;      // LIN TX pull-low
   localparam [2:0]  UO2_SRC  = PIN_OFF;
   localparam [2:0]  UO3_SRC  = PIN_OFF;
   localparam [2:0]  UO4_SRC  = PIN_OFF;
   localparam [2:0]  UO5_SRC  = PIN_OFF;
   localparam [2:0]  UO6_SRC  = PIN_OFF;
   localparam [2:0]  UO7_SRC  = PIN_OFF;
   localparam [20:0] PINMUX    = {UO7_SRC, UO6_SRC, UO5_SRC, UO4_SRC, UO3_SRC, UO2_SRC, UO1_SRC};

   // =======================================================
   // States (INC legs: DISP -> ACC1, ACC4 -> DISP2, DISP2 -> SYNCV, SYNCV -> PIDM,
   // PIDM -> IGNS, TXNEXT -> TXPOP; their targets always exit.  A state has
   // two jump targets besides itself / INC: a three-way branch costs a stub state)
   // =======================================================
   localparam [4:0]  ST_IDLE      = 5'd0;    // a falling edge starts a byte; host_in[1] a wake-up pulse
   localparam [4:0]  ST_START     = 5'd1;    // mid start bit: still dominant?
   localparam [4:0]  ST_DATA      = 5'd2;    // eight data bits at the ticks
   localparam [4:0]  ST_STOP      = 5'd3;    // mid stop bit: a byte, or a break candidate
   localparam [4:0]  ST_BRK       = 5'd4;    // dominant ticks until LIMIT3
   localparam [4:0]  ST_BRKC      = 5'd5;    // long enough?
   localparam [4:0]  ST_SYNCA     = 5'd6;    // sum += count1 (0xAB): 0xAA, the clock after the load
   localparam [4:0]  ST_SYNC_WAIT = 5'd7;    // the sync byte's start edge
   localparam [4:0]  ST_WAIT      = 5'd8;    // in a frame: the next byte's start edge, or silence
   localparam [4:0]  ST_WAITC     = 5'd9;    // LIMIT3 ticks of silence?
   localparam [4:0]  ST_ENDX      = 5'd10;    // frame end: + 1 (good = carry), interrupt
   localparam [4:0]  ST_DISP      = 5'd11;   // a byte arrived: by phase
   localparam [4:0]  ST_ACC1      = 5'd12;   // count1 <= comm
   localparam [4:0]  ST_ACC2      = 5'd13;   // sum += count1 (a classic PID: sum <= 0xFF)
   localparam [4:0]  ST_ACC3      = 5'd14;   // carry: sum += 1
   localparam [4:0]  ST_ACC4      = 5'd15;   // publish: send it (first pass: TXWAIT); else DISP2
   localparam [4:0]  ST_DISP2     = 5'd16;   // after the sum: data -> WAIT, header -> SYNCV
   localparam [4:0]  ST_SYNCV     = 5'd17;   // carry: it was the sync; else the PID (- 1)
   localparam [4:0]  ST_PIDM      = 5'd18;   // subscribe / publish / foreign
   localparam [4:0]  ST_IGNS      = 5'd19;   // phase <= IGNORE
   localparam [4:0]  ST_TXWAIT    = 5'd20;   // the response space: the tick one bit after the PID's sum
   localparam [4:0]  ST_TXS       = 5'd21;   // start bit (timer 2 restarts on entry)
   localparam [4:0]  ST_TXD       = 5'd22;   // eight data bits
   localparam [4:0]  ST_TXSTOP    = 5'd23;   // stop bit
   localparam [4:0]  ST_TXNEXT    = 5'd24;   // another byte, the checksum, or done
   localparam [4:0]  ST_TXPOP     = 5'd25;   // pop FIFO B into comm
   localparam [4:0]  ST_TXCEXP    = 5'd26;   // comm <= sum
   localparam [4:0]  ST_TXCLD     = 5'd27;   // count1 <= comm, sum <= 0xFF
   localparam [4:0]  ST_TXCSUB    = 5'd28;   // sum -= count1: the inverted sum
   localparam [4:0]  ST_TXCEXP2   = 5'd29;   // comm <= checksum, phase <= IGNORE
   localparam [4:0]  ST_WAKE      = 5'd30;   // dominant for LIMIT3 ticks

   reg   [4:0]    curr_state, next_state;

   // =======================================================
   // Inputs
   // =======================================================
   wire rxd         = in_data[0];    // the bus (1 = recessive)
   wire shift_data  = in_data[7];    // comm[0]: the data bit to send
   wire host1       = in_data[9];    // host_in[1]: send a wake-up pulse
   wire tick        = in_data[10];   // count1_term: the receive bit clock (mid-bit)
   wire f1          = in_data[13];   // phase bit F1 (cond_out[1] latched)
   wire shift_term  = in_data[14];   // comm_count == 0: seven shifts since the load
   wire pub_match   = in_data[15];   // count2 == comm: the publish PID
   wire sub_match   = in_data[16];   // slot: comm == K3: the subscribe PID
   wire pending     = in_data[17];   // slot: a falling edge not yet consumed
   wire c5          = in_data[18];   // slot: comm[5]
   wire c4          = in_data[19];   // slot: comm[4]
   wire carry       = in_data[22];   // crc_ok: the carry of the last add
   wire fifob_empty = in_data[26];   // FIFO B empty (shard 0 unfractured)
   wire tick2       = in_data[28];   // timer 2: the transmit bit clock
   wire c3ge        = in_data[29];   // count3 >= LIMIT3
   wire c3          = in_data[30];   // slot: comm[3]
   wire flag2       = in_data[31];   // slot: phase bit flag2 (output 19 latched)

   // =======================================================
   // Outputs
   // =======================================================
   reg count3_hi;              // pin_out[3]: count3 command bit 1 (10 = clear)
   reg latch;                  // OUT_LATCH: phase <= {out19, cond_out[1]}
   reg fifo_op;                // OUT_FIFO_WR_RD: push comm into A / pop B into comm
   reg count1_step;            // OUT_COUNT1_INC_DEC: the receive bit clock runs always
   reg count1_load;            // OUT_COUNT1_CLEAR_LOAD: count1 <= comm
   reg shift;                  // OUT_SHIFT (also consumes the sampler's pending edge)
   reg count3_lo;              // OUT_COUNT3: command bit 0 (01 = + 1)
   reg crc_clear;              // OUT_CRC_CLEAR
   reg crc_update;             // OUT_CRC_UPDATE
   reg host_irq;               // OUT_HOST_INTERRUPT
   reg push_pop;               // OUT_FIFO_PUSH_POP: 1 = FIFO B
   reg comm_load;              // OUT_COMM_LOAD: comm <= K[{ksel1, ksel0}]
   reg load_crc;               // OUT_LOAD_CRC
   reg ksel0;                  // OUT_K_SEL0
   reg flag2_out;              // OUT_FLAG2: the value a latch stores in flag2
   reg ksel1;                  // OUT_K_SEL1

   assign out_data[3]  = count3_hi;
   assign out_data[4]  = latch;
   assign out_data[5]  = fifo_op;
   assign out_data[6]  = count1_step;
   assign out_data[7]  = count1_load;
   assign out_data[8]  = shift;
   assign out_data[11] = count3_lo;
   assign out_data[12] = crc_clear;
   assign out_data[13] = crc_update;
   assign out_data[14] = host_irq;
   assign out_data[15] = push_pop;
   assign out_data[16] = comm_load;
   assign out_data[17] = load_crc;
   assign out_data[18] = ksel0;
   assign out_data[19] = flag2_out;
   assign out_data[20] = ksel1;
   // out_data[2:0], [10:9] unused by this chroma

   // =======================================================
   // State register
   // =======================================================
   always @(posedge clk or negedge rst_n)
   begin
      if (~rst_n)
         curr_state <= 5'h0;
      else
         curr_state <= fsm_enable ? next_state : 5'h0;
   end

   // =======================================================
   // Next state and outputs.  The CRC strobe codes {crc_clear, crc_update,
   // load_crc}: 001 - 1, 010 + 1, 011 export to comm, 100 preset (0xFF),
   // 101 -= count1, 110 += count1.
   // =======================================================
   always @*
   begin
      next_state   = curr_state;

      count3_hi    = 1'b0;
      latch        = 1'b0;
      fifo_op      = 1'b0;
      count1_step  = 1'b1;
      count1_load  = 1'b0;
      shift        = 1'b0;
      count3_lo    = 1'b0;
      crc_clear    = 1'b0;
      crc_update   = 1'b0;
      host_irq     = 1'b0;
      push_pop     = 1'b0;
      comm_load    = 1'b0;
      load_crc     = 1'b0;
      ksel0        = 1'b0;
      flag2_out    = 1'b0;
      ksel1        = 1'b0;
      cond_out[0]  = 1'b0;                    // the bus released
      cond_out[1]  = 1'b0;
      pinmux_reg   = PINMUX;
      ctrl_reg     = CFG0;

      case (curr_state)
      // ---------------------------------------------------- receive a byte
      ST_IDLE:                                // a falling edge: a start bit (count1 already re-centred)
         begin
            if (pending)
               next_state = ST_START;
            else if (host1)                   // the host wants a wake-up pulse
            begin
               count3_hi  = 1'b1;             // count3 <= 0
               next_state = ST_WAKE;
            end
         end

      ST_START:                               // mid start bit
         begin
            if (tick && !rxd)
            begin
               comm_load  = 1'b1;             // comm <= K0 = 0, its count 1
               shift      = 1'b1;             // the edge is consumed (the load wins over the shift)
               count3_hi  = 1'b1;             // count3 <= 0: it counts this byte's ticks
               next_state = ST_DATA;
            end
            else if (tick && rxd)             // a glitch
            begin
               shift      = 1'b1;
               next_state = ST_IDLE;
            end
         end

      ST_DATA:                                // mid data bit: take it (LSB first)
         begin
            if (tick && !shift_term)
            begin
               shift      = 1'b1;
               count3_lo  = 1'b1;
               next_state = ST_DATA;
            end
            else if (tick && shift_term)      // the eighth bit
            begin
               shift      = 1'b1;
               count3_lo  = 1'b1;
               next_state = ST_STOP;
            end
         end

      ST_STOP:                                // mid stop bit
         begin
            if (tick && rxd)
               next_state = ST_DISP;
            else if (tick && !rxd)            // still dominant: a break, if it lasts
            begin
               count3_lo  = 1'b1;
               next_state = ST_BRK;
            end
         end

      // ---------------------------------------------------- break
      ST_BRK:                                 // dominant ticks
         begin
            if (tick && rxd)                  // recessive before the limit: not a break
               next_state = ST_IDLE;
            else if (tick && !rxd)
            begin
               count3_lo  = 1'b1;
               comm_load  = 1'b1;             // comm <= K1 = 0xAB (for the sync check's preset)
               ksel0      = 1'b1;
               next_state = ST_BRKC;
            end
         end

      ST_BRKC:                                // long enough?
         begin
            cond_out[1] = 1'b1;               // phase HEADER = {0, 1}
            if (c3ge)
            begin
               count1_load = 1'b1;            // count1 <= comm = 0xAB
               crc_clear   = 1'b1;            // sum <= 0xFF
               latch       = 1'b1;            // phase <= HEADER
               next_state  = ST_SYNCA;
            end
            else
               next_state = ST_BRK;
         end

      ST_SYNCA:                               // the clock after the load, before count1 steps on
         begin
            crc_clear  = 1'b1;                // sum += count1: 0xFF + 0xAB = 0xAA (the carry is ignored)
            crc_update = 1'b1;
            next_state = ST_SYNC_WAIT;
         end

      ST_SYNC_WAIT:                           // the delimiter, then the sync byte's start edge
         begin
            if (pending)
               next_state = ST_START;
         end

      // ---------------------------------------------------- between the bytes of a frame
      ST_WAIT:                                // the next byte, or LIMIT3 ticks of silence
         begin
            if (pending)
               next_state = ST_START;
            else if (tick)
            begin
               count3_lo  = 1'b1;
               next_state = ST_WAITC;
            end
         end

      ST_WAITC:
         begin
            if (c3ge)
               next_state = ST_ENDX;
            else
               next_state = ST_WAIT;
         end

      ST_ENDX:                                // the frame ended (phase <= IGNORE)
         begin
            latch = 1'b1;
            if (flag2)                        // DATA: sum + 1 carries when the checksum was right
            begin
               crc_update = 1'b1;
               host_irq   = 1'b1;
               next_state = ST_IDLE;
            end
            else                              // HEADER: no PID came
               next_state = ST_IDLE;
         end

      // ---------------------------------------------------- a byte arrived
      ST_DISP:                                // by phase: DATA -> push and sum, HEADER -> sum, IGNORE -> drop
         begin                                // (a state has two jump targets: the third leg is the INC to ACC1)
            if (flag2 && f1)                  // DATA
            begin
               fifo_op    = 1'b1;             // push comm into FIFO A
               next_state = ST_ACC1;
            end
            else if (!f1)                     // IGNORE: not in a frame
               next_state = ST_IDLE;
            else                              // HEADER
               next_state = ST_ACC1;          // INC
         end

      // ---------------------------------------------------- the ones' complement sum of comm
      ST_ACC1:
         begin
            count1_load = 1'b1;               // count1 <= comm
            next_state  = ST_ACC2;
         end

      ST_ACC2:                                // sum += count1, except a header byte with comm[5:3] = 111
         begin                                // (a classic-checksum PID): sum <= 0xFF, which is 0
            if (flag2 || !c5 || !c4)
            begin
               crc_clear  = 1'b1;
               crc_update = 1'b1;
               next_state = ST_ACC3;
            end
            else if (c3)
            begin
               crc_clear  = 1'b1;             // preset: 0xFF, the carry cleared
               next_state = ST_ACC3;
            end
            else
            begin
               crc_clear  = 1'b1;
               crc_update = 1'b1;
               next_state = ST_ACC3;
            end
         end

      ST_ACC3:                                // the end-around carry
         begin
            if (carry)
            begin
               crc_update = 1'b1;             // sum += 1
               next_state = ST_ACC4;
            end
            else
               next_state = ST_ACC4;
         end

      ST_ACC4:                                // TX: a data byte is summed, send it; the PID pass
         begin                                // (count3 still 8) waits for the response space first
            if (flag2 && !f1 && c3ge)
               next_state = ST_TXS;
            else if (flag2 && !f1)
               next_state = ST_TXWAIT;
            else
               next_state = ST_DISP2;         // INC
         end

      ST_DISP2:                               // DATA -> WAIT; HEADER: + 1 tests for the sync byte
         begin
            if (flag2)
            begin
               count3_hi  = 1'b1;             // count3 <= 0: the silence counter
               next_state = ST_WAIT;
            end
            else
            begin
               crc_update = 1'b1;             // sum + 1: carries from 0xFF only
               next_state = ST_SYNCV;         // INC
            end
         end

      ST_SYNCV:                               // the sync byte (sum was 0xFF, now 0x00) or the PID
         begin                                // (carry and not a classic PID, as two three-input trees)
            if (carry && !(c5 && c4))
            begin
               count3_hi  = 1'b1;             // the sync: wait for the PID
               next_state = ST_WAIT;
            end
            else if (carry && !c3)
            begin
               count3_hi  = 1'b1;
               next_state = ST_WAIT;
            end
            else                              // the PID (or a classic PID: sum 0xFF -> 0x00 by the test, - 1 -> 0xFF)
            begin
               load_crc   = 1'b1;             // sum - 1: the PID's sum restored
               next_state = ST_PIDM;          // INC
            end
         end

      // ---------------------------------------------------- the protected identifier
      ST_PIDM:
         begin
            if (sub_match)
               cond_out[1] = 1'b1;            // phase DATA = {1, 1}, or TX = {1, 0}, when latched
            if (sub_match)                    // subscribe: the PID into FIFO A, the data follows
            begin
               fifo_op    = 1'b1;
               latch      = 1'b1;
               flag2_out  = 1'b1;
               count3_hi  = 1'b1;
               next_state = ST_WAIT;
            end
            else if (pub_match)               // publish: comm <= K0 = 0, so that ACC1 restarts the bit
            begin                             // clock from 0 (the PID's sum had loaded it): the 10.5-bit
               latch      = 1'b1;             // tick is then exactly one bit after this; += 0 is harmless
               flag2_out  = 1'b1;
               comm_load  = 1'b1;
               next_state = ST_ACC1;
            end
            else                              // foreign
               next_state = ST_IGNS;          // INC
         end

      ST_IGNS:                                // phase <= IGNORE (cond_out[1] = 0, output 19 = 0)
         begin
            latch      = 1'b1;
            next_state = ST_IDLE;
         end

      // ---------------------------------------------------- publish
      ST_TXWAIT:                              // the tick one bit after the PID's sum: 10.5 bits
         begin
            if (tick)
            begin
               count3_lo  = 1'b1;             // count3 9, TXPOP makes it 10: ACC4 sends from now on
               next_state = ST_TXPOP;
            end
         end

      ST_TXS:                                 // start bit: timer 2 restarts on entry, one period
         begin
            cond_out[0] = 1'b1;               // dominant
            if (tick2)
               next_state = ST_TXD;
         end

      ST_TXD:                                 // data bits: the pin is the complement of comm[0]
         begin
            cond_out[0] = 1'b1;
            if (shift_data)
               cond_out[0] = 1'b0;
            if (tick2 && !shift_term)
            begin
               shift      = 1'b1;
               next_state = ST_TXD;
            end
            else if (tick2 && shift_term)     // the eighth bit has been on the pin for a period
               next_state = ST_TXSTOP;
         end

      ST_TXSTOP:                              // stop bit (released)
         begin
            if (tick2)
               next_state = ST_TXNEXT;
         end

      ST_TXNEXT:                              // after a byte
         begin
            if (!flag2)                       // IGNORE already: that was the checksum
            begin
               shift      = 1'b1;             // consume our own last falling edge
               host_irq   = 1'b1;
               next_state = ST_IDLE;
            end
            else if (fifob_empty)             // no more data: the checksum
               next_state = ST_TXCEXP;
            else
               next_state = ST_TXPOP;         // INC
         end

      ST_TXPOP:                               // the next data byte
         begin
            fifo_op    = 1'b1;                // pop FIFO B into comm
            push_pop   = 1'b1;
            count3_lo  = 1'b1;
            next_state = ST_ACC1;
         end

      ST_TXCEXP:                              // comm <= sum (byte 0)
         begin
            load_crc   = 1'b1;
            crc_update = 1'b1;
            next_state = ST_TXCLD;
         end

      ST_TXCLD:                               // count1 <= sum; sum <= 0xFF
         begin
            count1_load = 1'b1;
            crc_clear   = 1'b1;
            next_state  = ST_TXCSUB;
         end

      ST_TXCSUB:                              // sum <= 0xFF - sum: the checksum
         begin
            crc_clear  = 1'b1;
            load_crc   = 1'b1;
            next_state = ST_TXCEXP2;
         end

      ST_TXCEXP2:                             // comm <= checksum, phase <= IGNORE
         begin
            load_crc    = 1'b1;
            crc_update  = 1'b1;
            latch       = 1'b1;
            next_state  = ST_TXS;
         end

      // ---------------------------------------------------- wake-up pulse
      ST_WAKE:                                // dominant for LIMIT3 ticks
         begin
            cond_out[0] = 1'b1;
            if (tick && !c3ge)
            begin
               count3_lo  = 1'b1;
               next_state = ST_WAKE;
            end
            else if (tick && c3ge)
            begin
               host_irq   = 1'b1;
               shift      = 1'b1;             // consume our own falling edge
               next_state = ST_IDLE;
            end
         end

      default:
         next_state = ST_IDLE;
      endcase
   end

endmodule
