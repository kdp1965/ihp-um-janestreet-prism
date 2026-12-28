// =======================================================
// PRISM I2C slave (target) Chroma with SCL edge qualification
// (2026-12-27: 27 states, unfractured; chroma_i2c_slave is the 13-state
// version that lets the sampler act on every edge it sees)
//
// The same target as chroma_i2c_slave: an I2C slave behind an external
// open-drain buffer on SDA (one PRISM output means "pull SDA low", the two
// line levels come back on ui_in pins), the bytes the master writes go to
// FIFO A, the bytes it reads come from FIFO B (0xFF when empty), the host
// interrupt fires at a STOP, at a repeated START (both end a write: the
// host pops FIFO A and refills FIFO B before the read that follows a
// repeated START, as a register-read transaction needs; added 2026-12-27
// after the board test) and when the master NAKs a read byte.  Same
// pins, same address constant, same FIFO protocol: the firmware and the
// I2cMaster model of the 13-state chroma drive this one unchanged, only
// the host set-up differs (below).
//
//   PRISM_SIGNAL    TT Pin        Function
//   ============    ===========   ======================
//   cond_out[0]     uo_out[2]     SDA pull-low (1 = drive SDA low)
//   prism_in[0]     ui_in[0]      SDA level (the shifter's input)
//   prism_in[2]     ui_in[2]      SCL level (the sampler's edge source).  Not ui_in[1]:
//                                 TinyQV samples ui_in[1] at reset for its debug mode
//
// Why the extra states.  On the test board (2026-12-27, the edge-count
// diagnostic of test/programs/i2c_slave, EDGES=1, driven by
// tools/i2c_pulse_rp2350.py) the chip counted about 2 % more rising edges
// on the SCL read-back than the master sent and about 15 % more on SDA,
// with no crosstalk between the lines.  The read-back path is a 10 k
// series resistor and a clamp into the FPGA pin: the bus edge arrives as
// a ramp of a few hundred nanoseconds and crosses the input threshold
// more than once.  A 22 pF capacitor on the SCL read-back, tried first,
// made the ramp slower and the SCL figure 12 %: a slow edge spends longer
// in the threshold band, so a filter capacitor is the wrong fix; what the
// edge needs is hysteresis (a Schmitt buffer on a rev B board) or, in the
// chroma, a qualifying time after every edge.  The 13-state chroma lets
// the sampler shift SDA into comm on every SCL rising edge it sees, so
// each extra edge is an extra bit: with 72 SCL edges in an 8-byte write
// and 2 % extras, short writes passed and 8-byte ones failed (one byte
// arrives with an extra 1 shifted in, the slave then holds SDA).
//
// How qualification works here (the pattern of chroma_ps2_host_deb):
//   - the sampler (CFG3) still watches SCL, rising edges while receiving
//     and falling edges while transmitting (flag2 swaps the edge), but it
//     shifts nothing and counts nothing: it only raises "edge pending"
//     (slot code 15, here on input 28), sticky until the FSM's OUT_SHIFT
//     or OUT_LATCH clears it;
//   - a wait state sees the pending edge and enters its Q state; the Q
//     state counts clocks on count2 (cleared in every other state) and at
//     count2 >= COMPARE looks at the SCL level: still at the new level,
//     the edge was real and the FSM shifts (OUT_SHIFT, which also clears
//     the pending flag) or takes the bit; back at the old level, it was
//     a bounce: OUT_LATCH clears the pending flag and the wait goes on;
//   - the ACK phases and the master's ACK/NAK wait for a LEVEL, not an
//     edge: a state counts on count2 while SCL is at the level it waits
//     for and clears count2 (a jump to itself) whenever SCL is not, so it
//     leaves only after SCL has held the level for COMPARE clocks: a
//     bounce restarts the count;
//   - a STOP or repeated START (SDA moving while SCL is high) is qualified
//     twice: SDA must still be at its new level COMPARE clocks later
//     (QRESYNC) AND SCL must still be high then (QRESYNC_SCL).  The SDA
//     check: the STOP / START decision reads the SDA level once, and a
//     bounce there would turn a STOP into a repeated START and lose the
//     interrupt the firmware waits for.  The SCL check: the master moves
//     SDA for the next bit right after SCL falls (I2C allows a zero hold
//     time), and if SCL's own falling edge is still bouncing high at that
//     moment the chip sees "SDA moved while SCL high", a STOP or START
//     that never happened.  A real STOP / START keeps SCL high for at
//     least tHD;STA after SDA moves (600 ns at 400 kHz), a bounce is
//     over within COMPARE: SCL still high after the qualifying time is
//     the proof.  Four inputs (qualified, SDA, in_prev0, SCL) do not fit
//     one decision tree (three), hence the second state.  The START out
//     of idle is qualified the same way in one state (QSTART: SDA still
//     low AND SCL still high COMPARE clocks after SDA fell while SCL was
//     high; three inputs).  A START's own bounce would only re-start the
//     empty address byte, but the chroma also sits in IDLE during another
//     slave's frame (after "not ours") and after a STOP: the bounce of a
//     STOP's rising SDA is a falling SDA while SCL is high, and so is a
//     data bit for another slave falling under a bouncing SCL.  Either
//     one, unqualified, parked the chroma in ADDR_WAIT until the next
//     frame (harmless for the bus, but the firmware's 50 ms watchdog
//     would restart it and the test found ADDR_WAIT instead of IDLE).
//
// Timing.  COMPARE is the qualifying time in clocks; the FSM reacts to a
// qualified edge COMPARE + 2 to COMPARE + 3 clocks after it (one clock for
// the sampler, one or two for the wait state, which polls every clock in
// the address and ACK phases and every other clock in the data phase).
// The sample of SDA or the change of the outgoing bit therefore happens
// that long after the SCL edge, inside the half period the I2C timing
// guarantees (SCL high >= 600 ns, SCL low >= 1300 ns at 400 kHz; 4000 /
// 4700 ns at 100 kHz).  Bounds at 60 MHz: COMPARE must be longer than
// the bounce (on the test board with 4.7 k pull-ups they last 100-200 ns:
// COMPARE = 6 let one 8-byte frame in 10-40 through, 12 none, measured
// 2026-12-27; a 22 pF slowed edge, 300 ns; with 2.2 k pull-ups the bounce
// is rarer, +0.7 % extra edges) and shorter than SCL high minus the latency:
// COMPARE <= 30 at 400 kHz, <= 235 at 100 kHz (count2 is 8 bits: 255 is
// the hard limit).  The START / STOP qualification adds the same kind of
// bound: SCL must still be high COMPARE + 3 clocks after SDA moved, and
// I2C guarantees that for tHD;STA (600 ns = 36 clocks at 400 kHz, 4 us
// at 100 kHz) and tSU;STO before it (same figures), so COMPARE <= 30
// covers it.  Recommended: COMPARE = 8 (133 ns): with 2.2 k pull-ups it
// passed every check of the RP2350 master at 10, 100 and 400 kHz on the
// test board (2026-12-28).  12 (200 ns) passes 10 and 100 kHz but at
// 400 kHz NAKs the first data byte of every write while the address and
// the reads work (the Saleae shows a clean bus; 10 passed one run of two;
// the cause is not found: the simulation with the master's measured
// timing passes at 12, see test_i2c_slave_deb400).  30 (500 ns) is a
// comfortable value at 100 kHz.  The cocotb bounce test uses 20 with
// glitches of up to 12 clocks.
//
// Host side (shard 0, unfractured: it owns both FIFOs):
//   - CONST K3 = the 7-bit address (K3[6:0]; the compare is done after the
//     seventh bit, before R/W arrives), K1 = 0xFF (sent when FIFO B is
//     empty), K0 = 0x00 (clears comm)
//   - COMPARE = the qualifying time in clocks (above), PRELOAD = 7: count1
//     is loaded with it at every START and counts the address bits down
//     (count1_term = seven taken)
//   - CFG2: slot 1 = comm == K3 (code 13), slot 2 = flag2 (14), slot 3 =
//     comm[0] (5), slot 4 (input 28) = sampler edge pending (15):
//     CFG2 = 0xF5ED0; slot 0 stays in_prev[0] (SDA tracking)
//   - CFG3 = sampler on input 2, rising, flag2 swaps the edge, no shift,
//     no count: PRISM_CFG3_SMP_EN | SRC(2) | RISE | INV
//   - FIFO A (own, RX) receives the bytes the master writes; FIFO B
//     (shard 1's, TX mode) holds the bytes the master reads
//   - the host interrupt fires at a STOP, at a repeated START and when the
//     master NAKs a read byte (end of a read)
//
// State flow (Q = the qualifying state of the wait before it):
//
//   IDLE <-> QSTART --START--> ADDR_WAIT <-> QADDR --> ADDR_CHK --7 bits--> ADDR_MATCH
//     ^                            ^                      |                  |      |
//     |                            +------- not yet ------+          not ours|      |ours
//     |                                                           v      v
//     +<----------------------------------------------------------+   RW_WAIT <-> QRW
//     ^                                                                  |
//     |      ACK1 -> ACK2 -> ACK3 -> ACK_DONE --write--> DATA_WAIT <-> DATA_TRACK
//     |       ^   (SDA low, three levels)   |               |   \
//     |       |                         read|          edge |    \ SDA moved, SCL high
//     |       |                             v               v     v
//     |       |                           ACK3R          QDATA   QRESYNC -> QRESYNC_SCL -> RESYNC --STOP--> IDLE
//     |       |                             |               |      (SDA held)  (SCL held)    (irq)   \--rep. START--> ADDR_WAIT
//     |       |                             v               v
//     |       +--------- 8 bits ------- DATA_CHK <----------+
//     |
//     |      ACK3R -> TX_WAIT <-> QTX -> TX_CHK --8 bits--> MACK1 -> MACK_DECIDE --ACK--> MACK_ACK -> ACK3R
//     |                 ^                   |                                  |
//     |                 +---- not yet ------+                               NAK|
//     +<-------------------------------------------------------------------------+ (irq)
//
// Not handled, as in the 13-state chroma: clock stretching, a general
// call, FIFO A full (the push is dropped, the byte still ACKed).  Not
// qualified: SDA while a bit is taken (SDA moves only while SCL is low,
// at least half a period before the edge at 100 kHz and 1.3 us at
// 400 kHz, so its bounce is over by the time the edge is qualified; a
// master with a zero hold time is covered because the SDA bounce is
// over long before SCL rises), and the SDA level read at the master's ACK / NAK
// (the master set it while SCL was low; the SCL level before it has
// already been qualified for COMPARE clocks).  Left out on
// purpose: a time-out (a master that stops mid-byte leaves the chroma in
// a wait state; the firmware's 50 ms watchdog restarts it, as before).
// =======================================================
module chroma_i2c_slave_deb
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
   // Configuration (as chroma_i2c_slave)
   // =======================================================
   localparam [1:0]  SHIFT_IN_SEL       = 2'd0;   // SDA on ui_in[0] feeds the shifter
   localparam [0:0]  CLR_NOT_LOAD       = 1'b0;   // OUT_COUNT1_CLEAR_LOAD loads PRELOAD (= 7, the address bits)
   localparam [0:0]  LATCH_IN_OUT       = 1'b0;
   localparam [0:0]  SHIFT_EN           = 1'b1;
   localparam [0:0]  SHIFT_DIR          = 1'b0;   // MSB first
   localparam [0:0]  SHIFT_24_EN        = 1'b0;
   localparam [0:0]  COUNT32            = 1'b0;
   localparam [0:0]  COUNT3_EN          = 1'b0;
   localparam [0:0]  LATCH2             = 1'b1;   // OUT_LATCH enabled (flag2 = read in progress; it clears "edge pending" too)
   localparam [0:0]  COUNT_UP           = 1'b0;   // count1 counts down: the address bits left
   localparam [0:0]  WRAP_PRELOAD       = 1'b0;
   localparam [0:0]  SHIFT_LOAD_ONE     = 1'b0;
   localparam [0:0]  COMM_LOAD_ONE      = 1'b0;   // a comm load sets its shift count to 0
   localparam [1:0]  IN_SYNC_SEL        = 2'd0;
   localparam [1:0]  CRC_MODE           = 2'd0;
   localparam [0:0]  CRC_REFLECT        = 1'b0;
   localparam [0:0]  FIFO_DIR_TX        = 1'b0;   // FIFO A is RX: the bytes written to us
   localparam [0:0]  SEMA_SET_WINS      = 1'b0;
   localparam [0:0]  CRC_INIT_ONES      = 1'b0;
   localparam [0:0]  CRC_XOR_OUT        = 1'b0;
   localparam [0:0]  CRC_SRC_OUT        = 1'b0;
   localparam [0:0]  SHIFT_IN_COND      = 1'b0;
   localparam [0:0]  FLAG_LATCH         = 1'b1;   // OUT_LATCH stores output 19 in flag2
   localparam [0:0]  COMM_LOAD_K        = 1'b1;   // OUT_COMM_LOAD takes K0 / K1
   localparam [0:0]  FIFO_SRAM          = 1'b0;
   localparam [2:0]  PIN_OUT0  = 3'd0, PIN_OUT1 = 3'd1, PIN_OUT2 = 3'd2, PIN_OUT3 = 3'd3;
   localparam [2:0]  PIN_COND0 = 3'd4, PIN_COND1 = 3'd5, PIN_SHIFT = 3'd6, PIN_OFF = 3'd7;
   localparam [2:0]  UO1_SRC  = PIN_OFF;
   localparam [2:0]  UO2_SRC  = PIN_COND0;         // SDA pull-low
   localparam [2:0]  UO3_SRC  = PIN_OFF;
   localparam [2:0]  UO4_SRC  = PIN_OFF;
   localparam [2:0]  UO5_SRC  = PIN_OFF;
   localparam [2:0]  UO6_SRC  = PIN_OFF;
   localparam [2:0]  UO7_SRC  = PIN_OFF;
   localparam [20:0] PINMUX    = {UO7_SRC, UO6_SRC, UO5_SRC, UO4_SRC, UO3_SRC, UO2_SRC, UO1_SRC};

   // =======================================================
   // States (codes follow this order, which is the case order below)
   // =======================================================
   localparam [4:0]  STATE_IDLE        = 5'd0;   // bus idle: SDA tracked, START = SDA falls while SCL high
   localparam [4:0]  STATE_QSTART      = 5'd1;   // qualify the START: SDA still low and SCL still high COMPARE clocks later
   localparam [4:0]  STATE_ADDR_WAIT   = 5'd2;   // an address bit: wait for an SCL rising edge
   localparam [4:0]  STATE_QADDR       = 5'd3;   // qualify it; real: shift SDA in, one address bit fewer
   localparam [4:0]  STATE_ADDR_CHK    = 5'd4;   // seven bits in?
   localparam [4:0]  STATE_ADDR_MATCH  = 5'd5;   // comm == K3: ours, or back to idle
   localparam [4:0]  STATE_RW_WAIT     = 5'd6;   // the R/W bit: wait for the edge
   localparam [4:0]  STATE_QRW         = 5'd7;   // qualify it; real: shift it in
   localparam [4:0]  STATE_RW_DECIDE   = 5'd8;   // comm[0]: flag2 <= read
   localparam [4:0]  STATE_ACK1        = 5'd9;   // SCL low for COMPARE clocks: the ACK clock is coming
   localparam [4:0]  STATE_ACK2        = 5'd10;   // SDA low; SCL high for COMPARE clocks: the master samples
   localparam [4:0]  STATE_ACK3        = 5'd11;  // SDA low; SCL low for COMPARE clocks: the ACK is over
   localparam [4:0]  STATE_ACK_DONE    = 5'd12;  // read or write?
   localparam [4:0]  STATE_ACK3R       = 5'd13;  // read: the next byte from FIFO B (or 0xFF) into comm
   localparam [4:0]  STATE_DATA_WAIT   = 5'd14;  // receive: an edge, or SDA moving while SCL is high
   localparam [4:0]  STATE_DATA_TRACK  = 5'd15;  // receive: re-capture SDA when it moves while SCL is low
   localparam [4:0]  STATE_QDATA       = 5'd16;  // qualify the edge; real: shift SDA in
   localparam [4:0]  STATE_DATA_CHK    = 5'd17;  // eight bits: the byte into FIFO A
   localparam [4:0]  STATE_QRESYNC     = 5'd18;  // qualify the SDA move: SDA still at its new level COMPARE clocks later?
   localparam [4:0]  STATE_QRESYNC_SCL = 5'd19;  // ... and SCL still high?  (low: SCL was bouncing, an ordinary data bit)
   localparam [4:0]  STATE_RESYNC      = 5'd20;  // SDA high: STOP (interrupt); low: repeated START
   localparam [4:0]  STATE_TX_WAIT     = 5'd21;  // transmit: the comm MSB on SDA, wait for an SCL falling edge
   localparam [4:0]  STATE_QTX         = 5'd22;  // qualify it; real: shift, the next bit out
   localparam [4:0]  STATE_TX_CHK      = 5'd23;  // eight bits out?
   localparam [4:0]  STATE_MACK1       = 5'd24;  // SDA released; SCL high for COMPARE clocks: the master's ACK / NAK
   localparam [4:0]  STATE_MACK_DECIDE = 5'd25;  // SDA low: ACK, more; high: NAK, done (interrupt)
   localparam [4:0]  STATE_MACK_ACK    = 5'd26;  // SCL low for COMPARE clocks, then the next byte (ACK3R)

   reg   [4:0]    curr_state, next_state;

   // =======================================================
   // Inputs
   // =======================================================
   wire           sda;
   wire           scl;
   wire           shift_data;
   wire           addr_bits;
   wire           qualified;
   wire           shift_term;
   wire           in_prev0;
   wire           addr_match;
   wire           reading;
   wire           rw_bit;
   wire           fifo_b_empty;
   wire           pending;

   assign sda                  = in_data[0];      // SDA level
   assign scl                  = in_data[2];      // SCL level (ui_in[2])
   assign shift_data           = in_data[7];      // comm MSB: the bit to send
   assign addr_bits            = in_data[10];     // count1_term: seven address bits taken (count1 loaded with PRELOAD = 7 at START)
   assign qualified            = in_data[11];     // count2 >= COMPARE: the qualifying time is up
   assign shift_term           = in_data[14];     // shift count back at 0: eight shifts since the comm load
   assign in_prev0             = in_data[16];     // SDA as last captured (tree-fire capture)
   assign addr_match           = in_data[17];     // comm == K3 (slot code 13)
   assign reading              = in_data[18];     // flag2 (slot code 14): a read in progress
   assign rw_bit               = in_data[19];     // comm[0] (slot code 5)
   assign fifo_b_empty         = in_data[26];     // nothing to send
   assign pending              = in_data[28];     // slot code 15: the sampler saw an SCL edge the FSM has not consumed

   // =======================================================
   // Outputs
   // =======================================================
   reg            latch_flag;     // OUT_LATCH: flag2 <= flag2_val, and "edge pending" cleared
   reg            fifo_op;        // OUT_FIFO_WR_RD: push comm into A / pop B into comm
   reg            count1_dec;     // OUT_COUNT1_INC_DEC: one address bit fewer
   reg            count1_load;    // OUT_COUNT1_CLEAR_LOAD: count1 <= PRELOAD (7) at a START
   reg            shift_en;       // OUT_SHIFT: SDA into comm (receive) / the next bit out (transmit); clears "edge pending"
   reg            count2_inc;     // OUT_COUNT2_INC: the qualifying time counts in the Q and level-wait states ...
   reg            count2_dec;     // OUT_COUNT2_DEC: ... and both together clear count2 everywhere else
   reg            host_irq;       // OUT_HOST_INTERRUPT
   reg            push_pop;       // OUT_FIFO_PUSH_POP: 1 = FIFO B
   reg            comm_load;      // OUT_COMM_LOAD: comm <= K[ksel]
   reg            ksel0;          // OUT_K_SEL0: 1 = K1 (0xFF), 0 = K0 (0x00)
   reg            flag2_val;      // OUT_FLAG2: what OUT_LATCH stores in flag2

   assign out_data[4]          = latch_flag;
   assign out_data[5]          = fifo_op;
   assign out_data[6]          = count1_dec;
   assign out_data[7]          = count1_load;
   assign out_data[8]          = shift_en;
   assign out_data[9]          = count2_inc;
   assign out_data[10]         = count2_dec;
   assign out_data[14]         = host_irq;
   assign out_data[15]         = push_pop;
   assign out_data[16]         = comm_load;
   assign out_data[18]         = ksel0;
   assign out_data[19]         = flag2_val;
   // other out_data bits unused by this chroma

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
   // Next state and outputs
   // =======================================================
   always @*
   begin
      next_state     = curr_state;

      latch_flag     = 1'b0;
      fifo_op        = 1'b0;
      count1_dec     = 1'b0;
      count1_load    = 1'b0;
      shift_en       = 1'b0;
      count2_inc     = 1'b1;      // with count2_dec: count2 cleared ...
      count2_dec     = 1'b1;      // ... except where the qualifying time counts (count2_dec = 0 there)
      host_irq       = 1'b0;
      push_pop       = 1'b0;
      comm_load      = 1'b0;
      ksel0          = 1'b0;
      flag2_val      = 1'b0;
      cond_out[0]    = 1'b0;     // SDA released
      cond_out[1]    = 1'b0;
      pinmux_reg     = PINMUX;
      ctrl_reg       = {FIFO_SRAM, COMM_LOAD_K, FLAG_LATCH, SHIFT_IN_COND,
                        CRC_SRC_OUT, CRC_XOR_OUT, CRC_INIT_ONES, SEMA_SET_WINS, FIFO_DIR_TX,
                        CRC_REFLECT, CRC_MODE, IN_SYNC_SEL, COMM_LOAD_ONE, SHIFT_LOAD_ONE,
                        WRAP_PRELOAD, COUNT_UP, LATCH2, COUNT3_EN,
                        COUNT32, SHIFT_24_EN, SHIFT_DIR, SHIFT_EN, LATCH_IN_OUT, CLR_NOT_LOAD, 4'h0, SHIFT_IN_SEL};

      case (curr_state)
      // ---- idle: SDA tracked through in_prev0; START = SDA falls while SCL is high,
      // qualified in QSTART (a STOP's bounce, or another slave's data bit under a
      // bouncing SCL, looks the same for a few clocks)
      STATE_IDLE:
         begin
            if ((sda ^ in_prev0) && scl && !sda)
               next_state = STATE_QSTART;          // SDA fell while SCL was high: a START, if it holds
            else if ((sda ^ in_prev0))
               next_state = STATE_IDLE;            // re-capture in_prev0
         end

      STATE_QSTART:                                // counts COMPARE clocks; SDA still low and SCL still high: the START
         begin
            count2_dec  = 1'b0;
            if (qualified && !sda && scl)
            begin
               comm_load    = 1'b1;                // comm <= K0 = 0, shift count 0
               count1_load  = 1'b1;                // count1 <= 7: the address bits to take
               latch_flag   = 1'b1;                // flag2 <= 0 (receiving: rising edges); pending cleared
               next_state   = STATE_ADDR_WAIT;
            end
            else if (qualified && (sda || !scl))  // SDA back high: a STOP's bounce; SCL low: SCL was bouncing over
               next_state = STATE_IDLE;            // another slave's data bit.  Both legs read SDA: in_prev0 re-captured
         end

      // ---- address: seven qualified rising edges shift the address in, then comm == K3?
      STATE_ADDR_WAIT:                             // waits for the sampler's edge; to QADDR
         begin
            if (pending)
               next_state = STATE_QADDR;
         end

      STATE_QADDR:                                 // counts COMPARE clocks; SCL still high: the bit; low: a bounce
         begin
            count2_dec  = 1'b0;
            if (qualified && scl)
            begin
               shift_en    = 1'b1;                 // SDA into comm (clears pending)
               count1_dec  = 1'b1;                 // one address bit fewer
               next_state  = STATE_ADDR_CHK;
            end
            else if (qualified && !scl)
            begin
               latch_flag  = 1'b1;                 // the bounce: forget the edge (flag2 stays 0)
               next_state  = STATE_ADDR_WAIT;
            end
         end

      STATE_ADDR_CHK:                              // seven bits taken (count1 at 0)? to ADDR_MATCH, else the next bit
         begin
            if (addr_bits)
               next_state = STATE_ADDR_MATCH;
            else if (!addr_bits)
               next_state = STATE_ADDR_WAIT;
         end

      STATE_ADDR_MATCH:                            // comm = {0, a6..a0} against K3: ours or not
         begin
            if (addr_match)
               next_state = STATE_RW_WAIT;
            else if (!addr_match)
               next_state = STATE_IDLE;            // not for us: the rest of the frame is ignored
         end

      STATE_RW_WAIT:                               // the eighth edge: the R/W bit
         begin
            if (pending)
               next_state = STATE_QRW;
         end

      STATE_QRW:                                   // qualify it; real: shift it in (comm[0] = R/W)
         begin
            count2_dec  = 1'b0;
            if (qualified && scl)
            begin
               shift_en    = 1'b1;
               next_state  = STATE_RW_DECIDE;
            end
            else if (qualified && !scl)
            begin
               latch_flag  = 1'b1;
               next_state  = STATE_RW_WAIT;
            end
         end

      STATE_RW_DECIDE:                             // flag2 <= R/W: 1 = a read (the sampler turns to falling edges)
         begin
            if (rw_bit)
            begin
               latch_flag = 1'b1;
               flag2_val  = 1'b1;
               next_state = STATE_ACK1;
            end
            else if (!rw_bit)
            begin
               latch_flag = 1'b1;                  // flag2 <= 0: a write
               next_state = STATE_ACK1;
            end
         end

      // ---- our ACK: SDA low through the ninth clock.  Each phase waits for an SCL LEVEL
      // held for COMPARE clocks: count2 counts while SCL is at the level, the jump to the
      // state itself clears it whenever SCL is not (a bounce restarts the count).
      STATE_ACK1:                                  // SCL low after the eighth bit: to ACK2
         begin
            count2_dec  = 1'b0;
            if (qualified && !scl)
               next_state = STATE_ACK2;
            else if (scl)
            begin
               count2_dec  = 1'b1;                 // not low: restart
               next_state  = STATE_ACK1;
            end
         end

      STATE_ACK2:                                  // SDA low; SCL high (the master samples the ACK): to ACK3
         begin
            cond_out[0] = 1'b1;
            count2_dec  = 1'b0;
            if (qualified && scl)
               next_state = STATE_ACK3;
            else if (!scl)
            begin
               count2_dec  = 1'b1;
               next_state  = STATE_ACK2;
            end
         end

      STATE_ACK3:                                  // SDA low; SCL low again: the ACK clock is over
         begin
            cond_out[0] = 1'b1;
            count2_dec  = 1'b0;
            if (qualified && !scl)
               next_state = STATE_ACK_DONE;
            else if (scl)
            begin
               count2_dec  = 1'b1;
               next_state  = STATE_ACK3;
            end
         end

      STATE_ACK_DONE:                              // a read continues in ACK3R; a write clears comm for the data byte
         begin
            cond_out[0] = 1'b1;
            if (reading)
               next_state = STATE_ACK3R;
            else if (!reading)
            begin
               comm_load    = 1'b1;                // write: comm <= 0, shift count 0
               latch_flag   = 1'b1;                // the ninth clock's rising edge is pending: forget it (flag2 stays 0)
               next_state   = STATE_DATA_WAIT;
            end
         end

      STATE_ACK3R:                                 // the next byte to send into comm (the FIFO B head, or 0xFF)
         begin
            cond_out[0] = 1'b1;
            if (!fifo_b_empty)
            begin
               fifo_op      = 1'b1;                // comm <= FIFO B, shift count 0
               push_pop     = 1'b1;
               latch_flag   = 1'b1;                // the ACK clock's falling edge is pending: forget it, flag2 stays 1
               flag2_val    = 1'b1;
               next_state   = STATE_TX_WAIT;
            end
            else
            begin
               comm_load    = 1'b1;                // comm <= K1 = 0xFF
               ksel0        = 1'b1;
               latch_flag   = 1'b1;
               flag2_val    = 1'b1;
               next_state   = STATE_TX_WAIT;
            end
         end

      // ---- receive: WAIT and TRACK alternate (the inc loop); WAIT sees the sampler's edge or
      // SDA moving while SCL is high, TRACK re-captures SDA when it moves while SCL is low
      STATE_DATA_WAIT:
         begin
            if (pending)
               next_state = STATE_QDATA;
            else if ((sda ^ in_prev0) && scl)
               next_state = STATE_QRESYNC;         // a STOP or a repeated START, to be qualified
            else
               next_state = STATE_DATA_TRACK;
         end

      STATE_DATA_TRACK:                            // returns to DATA_WAIT on its own (loop_si) or on an SDA move
         begin
            if ((sda ^ in_prev0) && !scl)
               next_state = STATE_DATA_WAIT;       // re-capture in_prev0
         end

      STATE_QDATA:                                 // qualify the rising edge; real: the bit
         begin
            count2_dec  = 1'b0;
            if (qualified && scl)
            begin
               shift_en    = 1'b1;                 // SDA into comm (clears pending)
               next_state  = STATE_DATA_CHK;
            end
            else if (qualified && !scl)
            begin
               latch_flag  = 1'b1;                 // a bounce: forget the edge
               next_state  = STATE_DATA_WAIT;
            end
         end

      STATE_DATA_CHK:                              // eight shifts since the comm load: the byte into FIFO A
         begin
            if (shift_term)
            begin
               fifo_op    = 1'b1;                  // push comm into FIFO A
               next_state = STATE_ACK1;
            end
            else if (!shift_term)
               next_state = STATE_DATA_WAIT;
         end

      STATE_QRESYNC:                               // SDA moved while SCL high: still at its new level COMPARE clocks later?
         begin
            count2_dec  = 1'b0;
            if (qualified && !(sda ^ in_prev0))
               next_state = STATE_QRESYNC_SCL;     // SDA held (in_prev0 re-captured at the new level): now SCL
            else if (qualified && (sda ^ in_prev0))
               next_state = STATE_DATA_WAIT;       // a bounce on SDA: back (in_prev0 re-captured)
         end

      STATE_QRESYNC_SCL:                           // ... and is SCL still high?  A STOP / START holds it for tHD;STA;
         begin                                     // a bounce of SCL's falling edge is over within COMPARE
            if (scl)
               next_state = STATE_RESYNC;          // real
            else if (!scl)
               next_state = STATE_DATA_WAIT;       // SCL was low: the master moved SDA for the next bit under a bounce
         end

      STATE_RESYNC:                                // SDA high: STOP; low: repeated START (the address follows)
         begin
            if (sda)
            begin
               host_irq   = 1'b1;                  // STOP: the bytes are in FIFO A
               next_state = STATE_IDLE;
            end
            else
            begin
               host_irq     = 1'b1;                // repeated START ends the write too: the bytes are
                                                   // in FIFO A, the host refills FIFO B before the read
               comm_load    = 1'b1;                // then as a START
               count1_load  = 1'b1;
               latch_flag   = 1'b1;
               next_state   = STATE_ADDR_WAIT;
            end
         end

      // ---- transmit (flag2 = 1: the sampler reports SCL falling edges): the comm MSB is on
      // SDA from the moment comm is loaded; a qualified falling edge shifts the next bit out
      STATE_TX_WAIT:
         begin
            cond_out[0] = 1'b1;                    // bit 0: SDA low
            if (shift_data)
               cond_out[0] = 1'b0;                 // bit 1: released
            if (pending)
               next_state = STATE_QTX;
         end

      STATE_QTX:                                   // qualify the falling edge; real: shift (the next bit appears)
         begin
            cond_out[0] = 1'b1;                    // the bit stays on SDA meanwhile
            if (shift_data)
               cond_out[0] = 1'b0;
            count2_dec  = 1'b0;
            if (qualified && !scl)
            begin
               shift_en    = 1'b1;
               next_state  = STATE_TX_CHK;
            end
            else if (qualified && scl)
            begin
               latch_flag  = 1'b1;                 // a bounce: forget the edge, flag2 stays 1
               flag2_val   = 1'b1;
               next_state  = STATE_TX_WAIT;
            end
         end

      STATE_TX_CHK:                                // eight bits out: release SDA for the master's ACK
         begin
            cond_out[0] = 1'b1;                    // the new bit (after the shift)
            if (shift_data)
               cond_out[0] = 1'b0;
            if (shift_term)
               next_state = STATE_MACK1;
            else if (!shift_term)
               next_state = STATE_TX_WAIT;
         end

      STATE_MACK1:                                 // SDA released; SCL high for COMPARE clocks: the ACK / NAK is on SDA
         begin
            count2_dec  = 1'b0;
            if (qualified && scl)
               next_state = STATE_MACK_DECIDE;
            else if (!scl)
            begin
               count2_dec  = 1'b1;
               next_state  = STATE_MACK1;
            end
         end

      STATE_MACK_DECIDE:                           // SDA low: ACK, another byte; high: NAK, the read is over
         begin
            if (!sda)
               next_state = STATE_MACK_ACK;
            else if (sda)
            begin
               latch_flag = 1'b1;                  // flag2 <= 0: rising edges again
               host_irq   = 1'b1;
               next_state = STATE_IDLE;
            end
         end

      STATE_MACK_ACK:                              // SCL low for COMPARE clocks: the next byte may go out (ACK3R)
         begin
            count2_dec  = 1'b0;
            if (qualified && !scl)
            begin
               latch_flag  = 1'b1;                 // this falling edge is pending: forget it, flag2 stays 1
               flag2_val   = 1'b1;
               next_state  = STATE_ACK3R;
            end
            else if (scl)
            begin
               count2_dec  = 1'b1;
               next_state  = STATE_MACK_ACK;
            end
         end

      default:
         next_state = STATE_IDLE;
      endcase
   end

endmodule
