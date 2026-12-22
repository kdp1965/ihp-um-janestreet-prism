// =======================================================
// PRISM USB low-speed device Chroma (evaluation, v1)
//
// A 1.5 Mbit/s USB device on two input pins (D+ = ui_in[4], D- = ui_in[5])
// and three output pins (D+ = uo_out[2] = cond_out[0], D- = uo_out[3] =
// cond_out[1], OE = uo_out[4] = pin_out[2]) driving external tri-state
// buffers; the inputs see the line, i.e. the device's own drive while OE.
// Low speed: idle J = D+ 0 / D- 1.
//
// Receive: from the first K the bit engine samples every bit at its
// centre (count1 = half-bit timer, two terminal counts per bit), NRZI
// decodes against in_prev1 (the D- level at the previous sample, captured
// by the sampling tree), drops stuffed zeros (count2 counts ones, compare
// = 6), shifts the decoded bit in through cond_out[0] and feeds the CRC.
// Byte boundaries come from shift_term.  Phase in the FSM flags
// (latched_in = {F1, F0}): 01 = sync / PID, 10 = IN token bytes, 11 =
// data bytes (pushed into FIFO A, CRC16 checked), 00 = anything else
// (OUT / SETUP token bytes, handshakes) until EOP.  EOP (SE0) then: DATA
// -> send ACK; IN -> send the response the CPU queued in FIFO B (PID,
// payload, CRC16), or NAK when it is empty.
//
// Transmit: NRZI through J / K state pairs, count1 half-bit timer,
// stuffing from count2.  Sync / ACK / NAK come from the CONST register
// (K0 = 0x80, K1 = 0xD2, K2 = 0x5A; K3 = address, unused in v1), bytes
// from FIFO B.  TX phase: F1 = handshake pending (F2: 0 = ACK, 1 = NAK),
// F1 = 0 & F2 = 1 = FIFO bytes, F1 = F2 = 0 = EOP next; F0 mirrors the
// line level (D+ is cond_out[0], which OUT_LATCH also stores).  After the
// last bit the line is held one bit from F0, then SE0 for 1.5 bits and
// release.
//
// Not in v1 (findings): address match, CRC5 on tokens, CRC16 on TX (CPU
// computes it), DATA0/1 toggle, edge resync during a packet.
//
// Host set-up: CFG1 in_prev1 <- input 5 (D-); CFG2 slots: in16 = flag2,
// in19 = comm[0], in28..30 = comm[1..3], in31 = comm == K3;
// CONST = {addr, 0x5A, 0xD2, 0x80}; compare = 6; preload = half bit - 1;
// CRC_EXPECTED = 0xB001; shard 1 CFG0 fifo_dir = TX (FIFO B).
// =======================================================
module chroma_usb_ls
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

   // CFG0: shift_en, LSB first, latch_en, CRC16 reflected init ones,
   // shifter input from cond_out[0], flag latch, comm loads from CONST
   // CFG0 (ctrl_reg), one named field per bit group
   localparam [0:0]  FIFO_SRAM      = 1'd0;  // 0 = the flop FIFO; the host may OR CFG_FIFO_SRAM in for the SRAM FIFO
   localparam [0:0]  COMM_LOAD_K    = 1'd1;  // OUT_COMM_LOAD loads constant K[{out20, out18}] instead of preload[7:0]
   localparam [0:0]  FLAG_LATCH     = 1'd1;  // OUT_LATCH stores {cond_out[1:0]} in latched_in and out19 in flag2
   localparam [0:0]  SHIFT_IN_COND  = 1'd1;  // shifter input = cond_out[0] instead of a pin
   localparam [0:0]  CRC_SRC_OUT    = 1'd0;  // 0 = CRC over the shifter input bit, 1 = over its output bit
   localparam [0:0]  CRC_XOR_OUT    = 1'd0;  // complement the CRC on OUT_LOAD_CRC
   localparam [0:0]  CRC_INIT_ONES  = 1'd1;  // OUT_CRC_CLEAR presets all ones instead of zero
   localparam [0:0]  SEMA_SET_WINS  = 1'd0;  // semaphore set beats clear in the same cycle
   localparam [0:0]  FIFO_DIR_TX    = 1'd0;  // 0 = RX (FSM pushes, host reads), 1 = TX (host writes, FSM pops)
   localparam [0:0]  CRC_REFLECT    = 1'd1;  // 1 = LSB-first LFSR (reflected polynomial)
   localparam [1:0]  CRC_MODE       = 2'd2;  // 0 off, 1 = CRC8, 2 = CRC16, 3 = CRC32
   localparam [1:0]  IN_SYNC_SEL    = 2'd0;  // 0 = 2-flop sync, 1 = 1 flop, 2 = raw pins
   localparam [0:0]  COMM_LOAD_ONE  = 1'd0;  // OUT_COMM_LOAD also loads a 1 into the shifter
   localparam [0:0]  SHIFT_LOAD_ONE = 1'd0;  // OUT_SHIFT with preload loads a 1
   localparam [0:0]  WRAP_PRELOAD   = 1'd0;  // count1 wraps to preload
   localparam [0:0]  COUNT_UP       = 1'd0;  // count1 counts up (0 = down)
   localparam [0:0]  LATCH2         = 1'd1;  // use prism_out[2] as input latch enable
   localparam [0:0]  COUNT3_EN      = 1'd0;  // pin_out[3] is count3's second command bit (was the count2 decrement enable)
   localparam [0:0]  COUNT32        = 1'd0;  // 32-bit count1 (0 = 24-bit)
   localparam [0:0]  SHIFT_24_EN    = 1'd0;  // wide shifter (count1) instead of comm
   localparam [0:0]  SHIFT_DIR      = 1'd1;  // 1 = shift right (LSB first, newest bit at the top)
   localparam [0:0]  SHIFT_EN       = 1'd1;  // enable shift operation
   localparam [0:0]  LATCH_IN_OUT   = 1'd0;  // read back latched outputs instead of inputs
   localparam [0:0]  CLR_NOT_LOAD   = 1'd0;  // OUT_COUNT1_CLEAR_LOAD clears (1) or loads from preload (0)
   localparam [1:0]  SHIFT_IN_SEL   = 2'd0;  // shifter input pin ui_in[k]
   localparam [31:0] CTRL           = {FIFO_SRAM, COMM_LOAD_K, FLAG_LATCH, SHIFT_IN_COND,
                                       CRC_SRC_OUT, CRC_XOR_OUT, CRC_INIT_ONES, SEMA_SET_WINS, FIFO_DIR_TX,
                                       CRC_REFLECT, CRC_MODE, IN_SYNC_SEL, COMM_LOAD_ONE, SHIFT_LOAD_ONE,
                                       WRAP_PRELOAD, COUNT_UP, LATCH2, COUNT3_EN, COUNT32, SHIFT_24_EN,
                                       SHIFT_DIR, SHIFT_EN, LATCH_IN_OUT, CLR_NOT_LOAD, 4'h0, SHIFT_IN_SEL};
   // uo_out[2] = cond_out[0] (D+), uo_out[3] = cond_out[1] (D-), uo_out[4] = pin_out[2] (OE)
   // uo_out[7:1] sources, 3 bits per pin: pin_out[k], cond_out[k], the
   // shifter's output bit, or 7 = this chroma leaves the pin alone
   localparam [2:0]  PIN_OUT0  = 3'd0, PIN_OUT1 = 3'd1, PIN_OUT2 = 3'd2, PIN_OUT3 = 3'd3;
   localparam [2:0]  PIN_COND0 = 3'd4, PIN_COND1 = 3'd5, PIN_SHIFT = 3'd6, PIN_OFF = 3'd7;
   localparam [2:0]  UO1_SRC  = PIN_OFF;
   localparam [2:0]  UO2_SRC  = PIN_COND0;
   localparam [2:0]  UO3_SRC  = PIN_COND1;
   localparam [2:0]  UO4_SRC  = PIN_OUT2;
   localparam [2:0]  UO5_SRC  = PIN_OFF;
   localparam [2:0]  UO6_SRC  = PIN_OFF;
   localparam [2:0]  UO7_SRC  = PIN_OFF;
   localparam [20:0] PINMUX    = {UO7_SRC, UO6_SRC, UO5_SRC, UO4_SRC, UO3_SRC, UO2_SRC, UO1_SRC};

   // =======================================================
   // States (INC targets must be the next state: J_DEC -> K_CHK,
   // K_NEXT -> K_NEXT2, K_DEC -> J_CHK, J_NEXT -> J_NEXT2)
   // =======================================================
   localparam [4:0]  ST_IDLE      = 5'd0;
   localparam [4:0]  ST_RX_WAIT_A = 5'd1;
   localparam [4:0]  ST_RX_WAIT_B = 5'd2;
   localparam [4:0]  ST_RX_SAMPLE = 5'd3;
   localparam [4:0]  ST_RX_ZERO   = 5'd4;
   localparam [4:0]  ST_RX_CHECK  = 5'd5;
   localparam [4:0]  ST_RX_BYTE   = 5'd6;
   localparam [4:0]  ST_RX_BYTE2  = 5'd7;
   localparam [4:0]  ST_RX_PID    = 5'd8;
   localparam [4:0]  ST_RX_PID2   = 5'd9;
   localparam [4:0]  ST_RX_TOKEN  = 5'd10;
   localparam [4:0]  ST_RX_NONTOK = 5'd11;
   localparam [4:0]  ST_RX_EOP    = 5'd12;
   localparam [4:0]  ST_RX_EOP2   = 5'd13;
   localparam [4:0]  ST_RX_EOP3   = 5'd14;
   localparam [4:0]  ST_TX_J_A    = 5'd15;
   localparam [4:0]  ST_TX_J_A2   = 5'd16;
   localparam [4:0]  ST_TX_J_DEC  = 5'd17;
   localparam [4:0]  ST_TX_K_CHK  = 5'd18;
   localparam [4:0]  ST_TX_K_NEXT = 5'd19;
   localparam [4:0]  ST_TX_K_NEXT2= 5'd20;
   localparam [4:0]  ST_TX_K_A    = 5'd21;
   localparam [4:0]  ST_TX_K_A2   = 5'd22;
   localparam [4:0]  ST_TX_K_DEC  = 5'd23;
   localparam [4:0]  ST_TX_J_CHK  = 5'd24;
   localparam [4:0]  ST_TX_J_NEXT = 5'd25;
   localparam [4:0]  ST_TX_J_NEXT2= 5'd26;
   localparam [4:0]  ST_TX_HOLD_A = 5'd27;
   localparam [4:0]  ST_TX_HOLD_A2= 5'd28;
   localparam [4:0]  ST_TX_SE0_1  = 5'd29;
   localparam [4:0]  ST_TX_SE0_2  = 5'd30;
   localparam [4:0]  ST_TX_SE0_3  = 5'd31;

   reg   [4:0]    curr_state, next_state;

   // =======================================================
   // Inputs
   // =======================================================
   wire dp          = in_data[4];
   wire dm          = in_data[5];
   wire count1_zero = in_data[10];
   wire count2_cmp  = in_data[11];   // count2 >= 6: six ones in a row
   wire f0          = in_data[12];   // phase bit 0 (latched_in[0])
   wire f1          = in_data[13];   // phase bit 1
   wire shift_term  = in_data[14];   // 8 bits shifted
   wire f2          = in_data[16];   // slot: flag2 (TX phase)
   wire in_prev1    = in_data[17];   // D- at the previous sample
   wire comm0       = in_data[19];   // slot: comm[0]
   wire fifob_empty = in_data[26];   // FIFO B (TX) empty
   wire comm1       = in_data[28];   // slot: comm[1]
   wire comm2       = in_data[29];   // slot: comm[2]
   wire comm3       = in_data[30];   // slot: comm[3]
   wire shift_data  = in_data[7];    // next bit to send

   // =======================================================
   // Outputs
   // =======================================================
   reg oe_o;                   // pin_out[2]; D+ / D- are cond_out[1:0]
   reg latch;                  // OUT_LATCH (flags <= {cond_out[1:0]}, flag2 <= flag2_v)
   reg fifo_op;                // OUT_FIFO_WR_RD
   reg count1_dec;             // OUT_COUNT1_INC_DEC
   reg count1_load;            // OUT_COUNT1_CLEAR_LOAD
   reg shift;                  // OUT_SHIFT
   reg count2_inc;             // OUT_COUNT2_INC
   reg count2_dec;             // OUT_COUNT2_DEC (with inc: clear count2)
   reg crc_clear;              // OUT_CRC_CLEAR
   reg crc_update;             // OUT_CRC_UPDATE
   reg push_pop;               // OUT_FIFO_PUSH_POP (1 = FIFO B)
   reg comm_load;              // OUT_COMM_LOAD
   reg ksel0;                  // OUT_K_SEL0
   reg flag2_v;                // OUT_FLAG2
   reg ksel1;                  // OUT_K_SEL1

   assign out_data[2]  = oe_o;
   assign out_data[4]  = latch;
   assign out_data[5]  = fifo_op;
   assign out_data[6]  = count1_dec;
   assign out_data[7]  = count1_load;
   assign out_data[8]  = shift;
   assign out_data[9]  = count2_inc;
   assign out_data[10] = count2_dec;
   assign out_data[12] = crc_clear;
   assign out_data[13] = crc_update;
   assign out_data[15] = push_pop;
   assign out_data[16] = comm_load;
   assign out_data[18] = ksel0;
   assign out_data[19] = flag2_v;
   assign out_data[20] = ksel1;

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
      next_state   = curr_state;

      oe_o         = 1'b0;
      latch        = 1'b0;
      fifo_op      = 1'b0;
      count1_dec   = 1'b1;      // the bit timer runs in every state
      count1_load  = 1'b0;
      shift        = 1'b0;
      count2_inc   = 1'b0;
      count2_dec   = 1'b0;
      crc_clear    = 1'b0;
      crc_update   = 1'b0;
      push_pop     = 1'b0;
      comm_load    = 1'b0;
      ksel0        = 1'b0;
      flag2_v      = 1'b0;
      ksel1        = 1'b0;
      cond_out[0]  = 1'b0;
      cond_out[1]  = 1'b0;
      pinmux_reg   = PINMUX;
      ctrl_reg     = CTRL;

      case (curr_state)
      // ---------------------------------------------------- receive

      // IDLE: the line is idle (J, D+ low).
      // Holds the receive phase at 01 (sync / PID): cond_out[0] = 1 is
      // latched every clock, and count2 (the ones counter) is cleared. The
      // first K (D+ high) is the start of a packet: count1 is loaded with
      // half a bit so the first sample lands in the centre of that bit, and
      // the bit engine starts at RX_WAIT_B. The bit timer (count1_dec) runs
      // in every state of this chroma.
      ST_IDLE:
         begin
            // phase 01 (sync / PID), counters primed; a K starts a packet
            cond_out[0]  = 1'b1;
            latch        = 1'b1;
            count2_inc   = 1'b1;
            count2_dec   = 1'b1;   // inc + dec = clear count2
            if (dp)
            begin
               count1_load = 1'b1;           // half a bit to the first centre
               next_state  = ST_RX_WAIT_B;
            end
         end

      // RX_WAIT_A: the first half of a received bit.
      // count1 runs down from the half-bit preload; at zero it is reloaded
      // and the second half starts (RX_WAIT_B). SE0 (D+ and D- both low) at
      // any time is the end of the packet: RX_EOP.
      ST_RX_WAIT_A:                          // first half bit
         begin
            if (count1_zero)
            begin
               count1_load = 1'b1;
               next_state  = ST_RX_WAIT_B;
            end
            else if (!dp && !dm)
               next_state  = ST_RX_EOP;
         end

      // RX_WAIT_B: the second half of a received bit.
      // At zero the timer is reloaded and the bit is sampled in its centre
      // (RX_SAMPLE). SE0 at any time: RX_EOP.
      ST_RX_WAIT_B:                          // second half bit, then sample
         begin
            if (count1_zero)
            begin
               count1_load = 1'b1;
               next_state  = ST_RX_SAMPLE;
            end
            else if (!dp && !dm)
               next_state  = ST_RX_EOP;
         end

      // RX_SAMPLE: the centre of a bit, NRZI decoded.
      // The decoded bit is cond_out[0], which is also the shifter's input
      // (SHIFT_IN_COND). D- equal to the level at the previous sample
      // (in_prev1, captured by the sampling tree) is a 1: shift it in, count
      // it in count2, feed it to the CRC, then RX_CHECK. A transition is a 0,
      // which may be a stuffed bit: RX_ZERO decides.
      ST_RX_SAMPLE:                          // NRZI: no transition = 1
         begin
            cond_out[0] = 1'b0;
            if (dm == in_prev1)
               cond_out[0] = 1'b1;
            if (dm == in_prev1)
            begin
               shift       = 1'b1;
               count2_inc  = 1'b1;
               crc_update  = 1'b1;
               next_state  = ST_RX_CHECK;
            end
            else if (dm != in_prev1)
               next_state  = ST_RX_ZERO;
         end

      // RX_ZERO: a received 0, data or a stuff bit.
      // Six ones in a row (count2_cmp: count2 >= 6) mean this 0 was stuffed
      // by the host: it is dropped, count2 is cleared, and the next bit is
      // awaited (RX_WAIT_A). Otherwise it is data: shift a 0 in (cond_out[0]
      // = 0), clear count2, update the CRC, then RX_CHECK.
      ST_RX_ZERO:                            // a 0: stuffed after six ones
         begin
            cond_out[0] = 1'b0;
            if (count2_cmp)
            begin
               count2_inc   = 1'b1;
               count2_dec   = 1'b1;   // inc + dec = clear count2
               next_state   = ST_RX_WAIT_A;
            end
            else if (!count2_cmp)
            begin
               shift        = 1'b1;
               count2_inc   = 1'b1;
               count2_dec   = 1'b1;   // inc + dec = clear count2
               crc_update   = 1'b1;
               next_state   = ST_RX_CHECK;
            end
         end

      // RX_CHECK: after a shifted bit, is the byte complete?
      // shift_term (eight bits shifted) sends the byte to RX_BYTE; otherwise
      // the next bit is awaited (RX_WAIT_A).
      ST_RX_CHECK:
         begin
            if (shift_term)
               next_state = ST_RX_BYTE;
            else if (!shift_term)
               next_state = ST_RX_WAIT_A;
         end

      // RX_BYTE: a byte is in comm, first decision by phase.
      // Phase 11 (F1 and F0: the data bytes of a DATA packet) pushes the byte
      // into FIFO A and goes back for the next bit. Any other phase needs a
      // second decision state (RX_BYTE2): a tree has three inputs.
      ST_RX_BYTE:                            // a byte is in comm
         begin
            if (f0 && f1)                    // data phase: push it
            begin
               fifo_op    = 1'b1;
               next_state = ST_RX_WAIT_A;
            end
            else if (!(f0 && f1))
               next_state = ST_RX_BYTE2;
         end

      // RX_BYTE2: the other phases.
      // Phase 01 (sync / PID) sends the byte to RX_PID to be decoded. Phases
      // 00 and 10 (the token bytes after the PID, handshakes, anything
      // ignored) keep nothing: back to RX_WAIT_A.
      ST_RX_BYTE2:
         begin
            if (f0 && !f1)                   // sync / PID phase
               next_state = ST_RX_PID;
            else if (!f0)                    // token bytes or ignored
               next_state = ST_RX_WAIT_A;
         end

      // RX_PID: the byte is the sync or a PID.
      // The sync (0x80) has pid bits comm[1:0] = 00: the phase stays 01 and
      // the PID is the next byte (RX_WAIT_A). Anything else is a PID: RX_PID2
      // classifies it.
      ST_RX_PID:                             // sync byte (0x80) or a PID
         begin
            if (!comm0 && !comm1)
               next_state = ST_RX_WAIT_A;
            else if (comm0 || comm1)
               next_state = ST_RX_PID2;
         end

      // RX_PID2: which kind of PID?
      // comm[1] = 0 is a token (OUT, IN, SOF, SETUP): RX_TOKEN. comm[1] = 1
      // is a data or handshake PID: RX_NONTOK.
      ST_RX_PID2:
         begin
            if (!comm1)                      // token
               next_state = ST_RX_TOKEN;
            else if (comm1)                  // data or handshake
               next_state = ST_RX_NONTOK;
         end

      // RX_TOKEN: latch the phase from a token PID.
      // IN (comm3 and not comm2) sets phase 10: a response is owed after the
      // EOP. OUT, SETUP and SOF set phase 00: their bytes are not kept (v1
      // has no address match or CRC5). Then RX_WAIT_A for the token's own
      // bytes.
      ST_RX_TOKEN:                           // IN -> phase 10, OUT / SETUP -> 00
         begin
            cond_out[0] = 1'b0;
            cond_out[1] = 1'b0;
            if (comm3 && !comm2)
               cond_out[1] = 1'b1;
            latch      = 1'b1;
            next_state = ST_RX_WAIT_A;
         end

      // RX_NONTOK: a data or handshake PID.
      // comm0 = 1 is DATA0 / DATA1: phase 11 so the bytes that follow are
      // pushed into FIFO A, and the CRC is preset (crc_clear, all ones) for
      // the CRC16 check over them. comm0 = 0 is a handshake: phase 00. Then
      // RX_WAIT_A.
      ST_RX_NONTOK:                          // data -> phase 11 + CRC start, else 00
         begin
            cond_out[0] = 1'b0;
            cond_out[1] = 1'b0;
            if (comm0)
            begin
               cond_out[0] = 1'b1;
               cond_out[1] = 1'b1;
            end
            if (comm0)
            begin
               latch      = 1'b1;
               crc_clear  = 1'b1;
               next_state = ST_RX_WAIT_A;
            end
            else if (!comm0)
            begin
               latch      = 1'b1;
               next_state = ST_RX_WAIT_A;
            end
         end

      // RX_EOP: SE0 was seen, wait for the J after it.
      // D- high again is the end of the EOP: RX_EOP2.
      ST_RX_EOP:                             // SE0 seen: wait for J
         begin
            if (dm)
               next_state = ST_RX_EOP2;
         end

      // RX_EOP2: is a response owed?
      // F1 set (phase 10 after an IN token, 11 after a DATA packet) means
      // yes: RX_EOP3 starts it. Otherwise back to IDLE.
      ST_RX_EOP2:                            // anything to send?  (phase 1x)
         begin
            if (f1)
               next_state = ST_RX_EOP3;
            else if (!f1)
               next_state = ST_IDLE;
         end

      // RX_EOP3: start the response on the J after the EOP.
      // comm takes the sync (K0 = 0x80 by comm_load), count1 the half-bit
      // time, count2 is cleared, and the transmit flags are latched: F0 <= 0
      // (the line is J), F1 <= cond_out[1] = f0 or fifob_empty, flag2 <=
      // flag2_v. After a DATA packet (f0): F1 = 1, F2 = 0, a handshake ACK is
      // pending. After an IN token (not f0): F2 = 1 and F1 = FIFO B empty, so
      // F1 = 0 sends the bytes the CPU queued in FIFO B and F1 = 1 sends a
      // NAK. The first bit (the sync's 0) is sent from TX_J_A.
      ST_RX_EOP3:                            // DATA -> ACK (F1, F2 = 0); IN -> FIFO bytes
         begin                               // (F2 = 1, F1 = 0) or NAK (F2 = 1, F1 = 1)
            cond_out[0] = 1'b0;              // entering on J
            cond_out[1] = 1'b0;
            if (f0 || fifob_empty)
               cond_out[1] = 1'b1;
            if (f0)
            begin
               comm_load    = 1'b1;          // K0 = sync
               latch        = 1'b1;
               flag2_v      = 1'b0;
               count1_load  = 1'b1;
               count2_inc   = 1'b1;
               count2_dec   = 1'b1;   // inc + dec = clear count2
               next_state   = ST_TX_J_A;
            end
            else if (!f0)
            begin
               comm_load    = 1'b1;
               latch        = 1'b1;
               flag2_v      = 1'b1;
               count1_load  = 1'b1;
               count2_inc   = 1'b1;
               count2_dec   = 1'b1;   // inc + dec = clear count2
               next_state   = ST_TX_J_A;
            end
         end

      // ---------------------------------------------------- transmit, line J (cond = 01)

      // TX_J_A: line J for the first half of a bit.
      // cond = 01 drives D-, OE is on. At count1 zero the timer is reloaded
      // and the second half starts (TX_J_A2).
      ST_TX_J_A:
         begin
            cond_out[1] = 1'b1; oe_o = 1'b1;
            if (count1_zero)
            begin
               count1_load = 1'b1;
               next_state  = ST_TX_J_A2;
            end
         end

      // TX_J_A2: line J for the second half of a bit.
      // At count1 zero the timer is reloaded and the next bit is chosen
      // (TX_J_DEC).
      ST_TX_J_A2:
         begin
            cond_out[1] = 1'b1; oe_o = 1'b1;
            if (count1_zero)
            begin
               count1_load = 1'b1;
               next_state  = ST_TX_J_DEC;
            end
         end

      // TX_J_DEC: on J, choose the next bit (NRZI: a 1 stays, a 0 toggles).
      // Six ones sent (count2_cmp): a stuff bit, a 0 that consumes no shifter
      // bit, so the line toggles to K (TX_K_A) and count2 is cleared. Next
      // bit (shift_data) = 1: shift it out, count it, stay on J (TX_J_CHK).
      // Next bit = 0: shift it out, clear count2, toggle to K (TX_K_CHK, the
      // INC target).
      ST_TX_J_DEC:                           // next bit: stuff / one (stay J) / zero (to K)
         begin
            cond_out[1] = 1'b1; oe_o = 1'b1;
            shift        = 1'b1;             // default path: a 0 -> K_CHK
            count2_inc   = 1'b1;
            count2_dec   = 1'b1;   // inc + dec = clear count2
            if (count2_cmp)
            begin
               shift        = 1'b0;
               count2_inc   = 1'b1;
               count2_dec   = 1'b1;   // inc + dec = clear count2
               next_state   = ST_TX_K_A;
            end
            else if (!count2_cmp && shift_data)
            begin
               shift        = 1'b1;
               count2_inc   = 1'b0;
               count2_dec   = 1'b0;
               count2_inc   = 1'b1;
               next_state   = ST_TX_J_CHK;
            end
            else
               next_state   = ST_TX_K_CHK;
         end

      // TX_K_CHK: on K after a shifted bit, is the byte out?
      // shift_term (the byte's last bit was just taken) goes to TX_K_NEXT for
      // the next byte; otherwise the bit is timed (TX_K_A).
      ST_TX_K_CHK:
         begin
            cond_out[0] = 1'b1; oe_o = 1'b1;
            if (shift_term)
               next_state = ST_TX_K_NEXT;
            else if (!shift_term)
               next_state = ST_TX_K_A;
         end

      // TX_K_NEXT: the byte is out (on K), is a handshake byte owed?
      // F1 set: load the handshake into comm, K1 = ACK (0xD2) when F2 = 0 or
      // K2 = NAK (0x5A) when F2 = 1, and latch F1 <= 0, F2 <= 0 (the EOP
      // follows it) and F0 <= 1 (K, the level HOLD will keep). Then TX_K_A.
      // F1 clear: TX_K_NEXT2 looks at the data case.
      ST_TX_K_NEXT:                          // byte done: handshake byte, else NEXT2
         begin
            cond_out[0] = 1'b1; oe_o = 1'b1; // LATCH keeps F0 = K
            if (f1 && !f2)                   // ACK
            begin
               comm_load = 1'b1; ksel0 = 1'b1; latch = 1'b1;
               next_state = ST_TX_K_A;
            end
            else if (f1 && f2)               // NAK
            begin
               comm_load = 1'b1; ksel1 = 1'b1; latch = 1'b1;
               next_state = ST_TX_K_A;
            end
            else
               next_state = ST_TX_K_NEXT2;
         end

      // TX_K_NEXT2: the next data byte, or the end of the packet.
      // F1 = 0, F2 = 1 and FIFO B not empty: pop the next byte into comm
      // (fifo_op with push_pop = FIFO B) and send it (TX_K_A). F2 = 0 (the
      // handshake byte was the last) or FIFO B empty: the packet is done;
      // latch F0 <= K so the last bit's level is held for its full bit time
      // (TX_HOLD_A).
      ST_TX_K_NEXT2:                         // FIFO byte, or hold the last bit then EOP
         begin
            cond_out[0] = 1'b1; oe_o = 1'b1;
            if (!f1 && f2 && !fifob_empty)
            begin
               fifo_op  = 1'b1;
               push_pop = 1'b1;
               next_state = ST_TX_K_A;
            end
            else if (!f1 && (!f2 || fifob_empty))
            begin
               latch      = 1'b1;            // F0 <= K: the level HOLD keeps
               next_state = ST_TX_HOLD_A;
            end
         end

      // ---------------------------------------------------- transmit, line K (cond = 10)

      // TX_K_A: line K for the first half of a bit.
      // cond = 10 drives D+, OE is on. At count1 zero the timer is reloaded
      // and the second half starts (TX_K_A2).
      ST_TX_K_A:
         begin
            cond_out[0] = 1'b1; oe_o = 1'b1;
            if (count1_zero)
            begin
               count1_load = 1'b1;
               next_state  = ST_TX_K_A2;
            end
         end

      // TX_K_A2: line K for the second half of a bit.
      // At count1 zero the timer is reloaded and the next bit is chosen
      // (TX_K_DEC).
      ST_TX_K_A2:
         begin
            cond_out[0] = 1'b1; oe_o = 1'b1;
            if (count1_zero)
            begin
               count1_load = 1'b1;
               next_state  = ST_TX_K_DEC;
            end
         end

      // TX_K_DEC: on K, choose the next bit (mirror of TX_J_DEC).
      // Stuff bit: toggle to J (TX_J_A), count2 cleared. Next bit = 1: shift,
      // count, stay on K (TX_K_CHK). Next bit = 0: shift, clear count2,
      // toggle to J (TX_J_CHK, the INC target).
      ST_TX_K_DEC:
         begin
            cond_out[0] = 1'b1; oe_o = 1'b1;
            shift        = 1'b1;             // default path: a 0 -> J_CHK
            count2_inc   = 1'b1;
            count2_dec   = 1'b1;   // inc + dec = clear count2
            if (count2_cmp)
            begin
               shift        = 1'b0;
               count2_inc   = 1'b1;
               count2_dec   = 1'b1;   // inc + dec = clear count2
               next_state   = ST_TX_J_A;
            end
            else if (!count2_cmp && shift_data)
            begin
               shift        = 1'b1;
               count2_inc   = 1'b0;
               count2_dec   = 1'b0;
               count2_inc   = 1'b1;
               next_state   = ST_TX_K_CHK;
            end
            else
               next_state   = ST_TX_J_CHK;
         end

      // TX_J_CHK: on J after a shifted bit, is the byte out?
      // shift_term goes to TX_J_NEXT; otherwise the bit is timed (TX_J_A).
      ST_TX_J_CHK:
         begin
            cond_out[1] = 1'b1; oe_o = 1'b1;
            if (shift_term)
               next_state = ST_TX_J_NEXT;
            else if (!shift_term)
               next_state = ST_TX_J_A;
         end

      // TX_J_NEXT: the byte is out (on J), is a handshake byte owed?
      // Mirror of TX_K_NEXT: F1 set loads K1 (ACK) or K2 (NAK) into comm and
      // latches F1 <= 0, F2 <= 0, F0 <= 0 (J); then TX_J_A. F1 clear:
      // TX_J_NEXT2.
      ST_TX_J_NEXT:
         begin
            cond_out[1] = 1'b1; oe_o = 1'b1; // LATCH keeps F0 = J; F1 <- 0
            if (f1 && !f2)
            begin
               comm_load = 1'b1; ksel0 = 1'b1; latch = 1'b1;
               next_state = ST_TX_J_A;
            end
            else if (f1 && f2)
            begin
               comm_load = 1'b1; ksel1 = 1'b1; latch = 1'b1;
               next_state = ST_TX_J_A;
            end
            else
               next_state = ST_TX_J_NEXT2;
         end

      // TX_J_NEXT2: the next data byte, or the end of the packet (on J).
      // Mirror of TX_K_NEXT2: pop the next FIFO B byte and send it (TX_J_A),
      // or latch F0 <= J and hold the last bit (TX_HOLD_A).
      ST_TX_J_NEXT2:
         begin
            cond_out[1] = 1'b1; oe_o = 1'b1;
            if (!f1 && f2 && !fifob_empty)
            begin
               fifo_op  = 1'b1;
               push_pop = 1'b1;
               next_state = ST_TX_J_A;
            end
            else if (!f1 && (!f2 || fifob_empty))
            begin
               latch      = 1'b1;            // F0 <= J
               next_state = ST_TX_HOLD_A;
            end
         end

      // ---------------------------------------------------- last bit held (level from F0), EOP

      // TX_HOLD_A: the last bit's level for its first half bit.
      // The decision states took the last bit at the start of its bit time,
      // so its level, F0 (1 = K drives D+, 0 = J drives D-), is held here for
      // a full bit time. At count1 zero: TX_HOLD_A2.
      ST_TX_HOLD_A:
         begin
            cond_out[0] = 1'b0;
            if (f0)
               cond_out[0] = 1'b1;
            cond_out[1] = 1'b0;
            if (!f0)
               cond_out[1] = 1'b1;
            oe_o = 1'b1;
            if (count1_zero)
            begin
               count1_load = 1'b1;
               next_state  = ST_TX_HOLD_A2;
            end
         end

      // TX_HOLD_A2: the last bit's level for its second half bit.
      // Same level from F0; at count1 zero the EOP starts (TX_SE0_1).
      ST_TX_HOLD_A2:
         begin
            cond_out[0] = 1'b0;
            if (f0)
               cond_out[0] = 1'b1;
            cond_out[1] = 1'b0;
            if (!f0)
               cond_out[1] = 1'b1;
            oe_o = 1'b1;
            if (count1_zero)
            begin
               count1_load = 1'b1;
               next_state  = ST_TX_SE0_1;
            end
         end

      // TX_SE0_1: the EOP, first half bit of SE0.
      // Both cond bits low with OE on drive D+ and D- low. The SE0 lasts
      // three half-bit periods (SE0_1, SE0_2, SE0_3), 1.5 bit times.
      ST_TX_SE0_1:                           // SE0 for 1.5 bits, then release
         begin
            oe_o = 1'b1;
            if (count1_zero)
            begin
               count1_load = 1'b1;
               next_state  = ST_TX_SE0_2;
            end
         end

      // TX_SE0_2: the EOP, second half bit of SE0.
      // At count1 zero: TX_SE0_3.
      ST_TX_SE0_2:
         begin
            oe_o = 1'b1;
            if (count1_zero)
            begin
               count1_load = 1'b1;
               next_state  = ST_TX_SE0_3;
            end
         end

      // TX_SE0_3: the EOP, third half bit of SE0, then release.
      // At count1 zero OE drops: the pull-up returns the line to J and the
      // chroma is back in IDLE for the next packet.
      ST_TX_SE0_3:
         begin
            oe_o = 1'b1;
            if (count1_zero)
            begin
               count1_load = 1'b1;
               next_state  = ST_IDLE;
            end
         end

      default:
         next_state = ST_IDLE;
      endcase
   end

endmodule
