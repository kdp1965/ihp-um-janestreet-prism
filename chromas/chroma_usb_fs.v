// =======================================================
// PRISM USB full-speed device Chroma
//
// A 12 Mbit/s USB device on two input pins (D+ = ui_in[4], D- = ui_in[5])
// and three output pins (D+ = uo_out[2], D- = uo_out[3], OE = uo_out[4])
// driving external tri-state buffers.  Full speed: idle J = D+ 1 / D- 0.
// At 5 clocks per bit the bit level is hardware (CFG3[31:30]): the
// recoverer (prism_mrx.v in NRZI mode) decodes, drops stuff bits and
// shifts every received bit into comm itself; the transmitter
// (prism_nrzi_tx.v) sends comm's bits on timer 2's tick while out[2] is
// high and ends the packet with the EOP when it drops.  The FSM works on
// bytes: a byte is complete when shift_term rises, and whatever it does
// with it (push, decode, pop the next) must happen within the five clocks
// before the next bit shifts.
//
// Receive: busy (slot 15) rises at the SOP.  Byte 1 is the sync (pid bits
// 00: wait for the next), byte 2 the PID: a token (01) latches IN (F1 =
// pid3 & !pid2) and SOF (F0 = pid2 & !pid3) and reads its two bytes; data
// (11) and handshakes (10) outside a transaction of ours are ignored.
// Token byte 1 ({endp[0], addr}) must equal K3 (even endpoints) or count2
// (odd endpoints: the host writes 0x80 | addr there), which also gives
// endp[0] (F0 <= count2 match).  SETUP / OUT to us: both token bytes go to
// FIFO A, then the DATA packet that follows: its PID, payload and CRC16 go
// to FIFO A too and the CRC is checked over the hardware shifts; a good
// CRC is ACKed (host interrupt), a bad one gets no answer.  IN to us:
// endpoint 0 or 1, the packet in FIFO B complete (host_in[0] = ready: the
// host clears it before writing a packet - PID, payload, CRC16 - and sets
// it after the tag) and the tag matching (count2 >= COMPARE says "for the
// odd endpoint": the host writes COMPARE 0 for endpoint 1, 0xFF for
// endpoint 0) is sent after the EOP; otherwise NAK.  Every IN to us is
// answered: a token left unanswered is a transaction error to the host,
// and three in a row halt the pipe (the nsh stall of 2026-12-21).
// Endpoints 8-15 alias 0-7 (endp[3] is not decoded: the decision state
// has three inputs per tree and ready took endp[3]'s place).
//
// Transmit: after the host's EOP (SE0 seen, then J) count1 times the
// turnaround (PRELOAD = 14: one J bit plus two bit times), comm takes the
// sync (K0 = 0x80) and out[2] rises; each completed byte is followed by the
// next FIFO B byte, or the handshake byte (K1 = ACK 0xD2, K2 = NAK 0x5A),
// and out[2] drops after the last.  Response flags: F1 = data from FIFO B,
// F0 = ACK (neither = NAK).
//
// Not here (host or hardware): CRC5 on tokens, DATA0/1 toggle (the host
// writes the PID), retransmission on a missing ACK, endpoints above 1 for
// IN (always NAK), STALL.
//
// Host set-up: CFG3 = pin 4, enable, hb 5, shifter input = recovered bit,
// DDR, NRZI RX, NRZI TX (0xC0000358 with the pin); PRELOAD2 = 4 (bit
// clock); COMM_PINS lanes: uo_out[2] 0, [3] 1, [4] 2 (0x22000); CFG2 slots:
// in16 = busy (15), in19 = comm[0], in28..30 = comm[1..3], in31 = comm ==
// K3 (0xD876500F); CONST = {addr, 0x5A, 0xD2, 0x80}; count2 = 0x80 | addr;
// COMPARE as above; PRELOAD = 14; CRC_POLY 0xA001, CRC_EXPECTED 0xB001;
// shard 1 CFG0 fifo_dir = TX (FIFO B).
// =======================================================
module chroma_usb_fs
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
   localparam [0:0]  FIFO_SRAM      = 1'd0;  // 0 = the flop FIFO; the host may OR CFG_FIFO_SRAM in for the SRAM FIFO
   localparam [0:0]  COMM_LOAD_K    = 1'd1;  // OUT_COMM_LOAD loads constant K[{out20, out18}] instead of preload[7:0]
   localparam [0:0]  FLAG_LATCH     = 1'd1;  // OUT_LATCH stores {cond_out[1:0]} in latched_in and out19 in flag2
   localparam [0:0]  SHIFT_IN_COND  = 1'd0;  // shifter input = cond_out[0] instead of a pin (CFG3[8] takes the recovered bit)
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
   localparam [0:0]  LATCH_EN       = 1'd1;  // latch_en
   localparam [0:0]  COUNT3_EN      = 1'd0;  // pin_out[3] is count3's second command bit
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
                                       WRAP_PRELOAD, COUNT_UP, LATCH_EN, COUNT3_EN, COUNT32, SHIFT_24_EN,
                                       SHIFT_DIR, SHIFT_EN, LATCH_IN_OUT, CLR_NOT_LOAD, 4'h0, SHIFT_IN_SEL};
   // uo_out[2] = D+, [3] = D-, [4] = OE: the transmitter's lanes 0-2 on
   // pinmux code 6 (COMM_PINS 0x22000)
   localparam [2:0]  PIN_OUT0  = 3'd0, PIN_OUT1 = 3'd1, PIN_OUT2 = 3'd2, PIN_OUT3 = 3'd3;
   localparam [2:0]  PIN_COND0 = 3'd4, PIN_COND1 = 3'd5, PIN_SHIFT = 3'd6, PIN_OFF = 3'd7;
   localparam [2:0]  UO1_SRC  = PIN_OFF;
   localparam [2:0]  UO2_SRC  = PIN_SHIFT;
   localparam [2:0]  UO3_SRC  = PIN_SHIFT;
   localparam [2:0]  UO4_SRC  = PIN_SHIFT;
   localparam [2:0]  UO5_SRC  = PIN_OFF;
   localparam [2:0]  UO6_SRC  = PIN_OFF;
   localparam [2:0]  UO7_SRC  = PIN_OFF;
   localparam [20:0] PINMUX    = {UO7_SRC, UO6_SRC, UO5_SRC, UO4_SRC, UO3_SRC, UO2_SRC, UO1_SRC};

   // =======================================================
   // States.  yosys-prism: a plain `else` to the next declared state is
   // the INC bit, and the state it enters returns here when none of its
   // conditions match (the automatic loop); so an INC target either always
   // jumps (PID2, IN_DEC, NAK) or spells its stay out as a condition
   // (TX_LAST, IGNORE).  Any other `else` is a tree jump.
   // =======================================================
   localparam [4:0]  ST_IDLE        = 5'd0;    // line idle: comm realigned, flags 00
   localparam [4:0]  ST_SYNC_BITS   = 5'd1;    // a packet: bits of the sync / PID byte
   localparam [4:0]  ST_SYNC_BYTE   = 5'd2;
   localparam [4:0]  ST_PID         = 5'd3;    // data / handshake -> IGNORE
   localparam [4:0]  ST_PID2        = 5'd4;    // token -> TOK_PID, sync -> SYNC_BITS
   localparam [4:0]  ST_TOK_PID     = 5'd5;    // F1 <= IN, F0 <= SOF
   localparam [4:0]  ST_TOK2_BITS   = 5'd6;    // token byte 2
   localparam [4:0]  ST_TOK2_BYTE   = 5'd7;
   localparam [4:0]  ST_TOK2_DEC    = 5'd8;    // SETUP / OUT -> its data; IN -> IN_DEC
   localparam [4:0]  ST_IN_DEC      = 5'd9;    // IN: anything queued for this endpoint?
   localparam [4:0]  ST_NAK         = 5'd10;   // response flags <= NAK
   localparam [4:0]  ST_SEND        = 5'd11;   // response flags <= data from FIFO B
   localparam [4:0]  ST_TOK1_BITS   = 5'd12;   // SETUP / OUT token byte 1
   localparam [4:0]  ST_TOK1_BYTE   = 5'd13;
   localparam [4:0]  ST_TOK1_CHK    = 5'd14;   // our address: push it
   localparam [4:0]  ST_TOK1I_BITS  = 5'd15;   // IN token byte 1
   localparam [4:0]  ST_TOK1I_BYTE  = 5'd16;
   localparam [4:0]  ST_TOK1I_CHK   = 5'd17;   // our address: F0 <= endp[0]
   localparam [4:0]  ST_WAIT_EOP    = 5'd18;   // the host's EOP: SE0 then J
   localparam [4:0]  ST_TX_DELAY    = 5'd19;   // turnaround
   localparam [4:0]  ST_TX_SYNC     = 5'd20;   // a byte's bits go out
   localparam [4:0]  ST_TX_BYTE     = 5'd21;   // a byte is out: next from FIFO B, else NEXT2
   localparam [4:0]  ST_TX_NEXT2    = 5'd22;   // end of data, or the handshake byte
   localparam [4:0]  ST_TX_LAST     = 5'd23;   // the handshake byte's bits
   localparam [4:0]  ST_TX_LAST2    = 5'd24;
   localparam [4:0]  ST_DSYNC_BITS  = 5'd25;   // the DATA packet of our SETUP / OUT
   localparam [4:0]  ST_DSYNC_BYTE  = 5'd26;
   localparam [4:0]  ST_DPID        = 5'd27;   // DATA0 / DATA1?
   localparam [4:0]  ST_IGNORE      = 5'd28;   // wait for the line to go idle
   localparam [4:0]  ST_DATA_BITS   = 5'd29;   // payload and CRC bytes
   localparam [4:0]  ST_DATA_BYTE   = 5'd30;
   localparam [4:0]  ST_DATA_END    = 5'd31;   // CRC good -> ACK

   reg   [4:0]    curr_state, next_state;

   // =======================================================
   // Inputs
   // =======================================================
   wire dp          = in_data[4];
   wire ready       = in_data[8];    // host_in[0]: the FIFO B packet is complete (tag set)
   wire count1_zero = in_data[10];
   wire tag_odd     = in_data[11];   // count2 >= COMPARE: the FIFO B packet is for the odd endpoint
   wire f0          = in_data[12];   // latched_in[0]: SOF (after the PID), endp[0] (after token byte 1), ACK (response)
   wire f1          = in_data[13];   // latched_in[1]: IN token, then data response
   wire shift_term  = in_data[14];   // 8 bits shifted
   wire addr_odd    = in_data[15];   // count2 == comm: token byte 1 is {1, our address}
   wire busy        = in_data[16];   // slot: line busy (receiving, or our transmitter on)
   wire comm0       = in_data[19];   // slot: comm[0]
   wire crc_ok      = in_data[22];
   wire fifob_empty = in_data[26];   // FIFO B (TX) empty
   wire comm1       = in_data[28];   // slot: comm[1]
   wire comm2       = in_data[29];   // slot: comm[2]
   wire comm3       = in_data[30];   // slot: comm[3]
   wire addr_even   = in_data[31];   // slot: comm == K3: token byte 1 is {0, our address}

   // =======================================================
   // Outputs
   // =======================================================
   reg tx_on;                  // pin_out[2]: the transmitter sends comm's bits
   reg latch;                  // OUT_LATCH (flags <= {cond_out[1:0]})
   reg fifo_op;                // OUT_FIFO_WR_RD
   reg count1_dec;             // OUT_COUNT1_INC_DEC
   reg count1_load;            // OUT_COUNT1_CLEAR_LOAD
   reg crc_clear;              // OUT_CRC_CLEAR
   reg crc_update;             // OUT_CRC_UPDATE (per hardware shift)
   reg host_irq;               // OUT_HOST_INTERRUPT
   reg push_pop;               // OUT_FIFO_PUSH_POP (1 = FIFO B)
   reg comm_load;              // OUT_COMM_LOAD
   reg ksel0;                  // OUT_K_SEL0
   reg ksel1;                  // OUT_K_SEL1

   assign out_data[2]  = tx_on;
   assign out_data[4]  = latch;
   assign out_data[5]  = fifo_op;
   assign out_data[6]  = count1_dec;
   assign out_data[7]  = count1_load;
   assign out_data[12] = crc_clear;
   assign out_data[13] = crc_update;
   assign out_data[14] = host_irq;
   assign out_data[15] = push_pop;
   assign out_data[16] = comm_load;
   assign out_data[18] = ksel0;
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

      tx_on        = 1'b0;
      latch        = 1'b0;
      fifo_op      = 1'b0;
      count1_dec   = 1'b1;      // the turnaround timer runs in every state
      count1_load  = 1'b0;
      crc_clear    = 1'b0;
      crc_update   = 1'b0;
      host_irq     = 1'b0;
      push_pop     = 1'b0;
      comm_load    = 1'b0;
      ksel0        = 1'b0;
      ksel1        = 1'b0;
      cond_out[0]  = 1'b0;
      cond_out[1]  = 1'b0;
      pinmux_reg   = PINMUX;
      ctrl_reg     = CTRL;

      case (curr_state)
      // ---------------------------------------------------- a packet from the host

      // IDLE: the line is idle (J, D+ high).
      // Every clock comm_load realigns the shifter (comm_count 0, so the
      // first received bit lands in bit 0) and latch stores flags 00. busy
      // rising (the recoverer saw the SOP) ends both and starts the sync byte
      // (SYNC_BITS). Every byte below is received by two states: the _BITS
      // state leaves when shift_term is low (the previous byte's completion
      // has passed, the new byte is under way), the _BYTE state when it rises
      // again (the eighth bit is in). count1 (the turnaround timer) runs in
      // every state.
      ST_IDLE:                               // comm_count 0 for the first bit, flags 00
         begin
            comm_load = 1'b1;
            latch     = 1'b1;
            if (busy)
            begin
               comm_load  = 1'b0;
               latch      = 1'b0;
               next_state = ST_SYNC_BITS;
            end
         end

      // SYNC_BITS: the sync or PID byte is being shifted in.
      // The hardware recoverer decodes NRZI, drops the stuff bits and shifts
      // the bits into comm. busy dropping (SE0, the line going quiet) returns
      // to IDLE; shift_term low means the byte is under way (SYNC_BYTE).
      ST_SYNC_BITS:                          // bits of the sync or the PID
         begin
            if (!busy)
               next_state = ST_IDLE;
            else if (!shift_term)
               next_state = ST_SYNC_BYTE;
         end

      // SYNC_BYTE: wait for the eighth bit of the sync or PID.
      // busy dropping: IDLE. shift_term: the byte is in comm, PID decodes it.
      ST_SYNC_BYTE:
         begin
            if (!busy)
               next_state = ST_IDLE;
            else if (shift_term)
               next_state = ST_PID;
         end

      // PID: the byte in comm is the sync or a PID, first split.
      // pid bit 1 (comm1) set is a data PID (11) or a handshake (10): neither
      // is addressed to us at this point, so the packet is ignored until the
      // line goes quiet (IGNORE). Otherwise PID2 splits token from sync (PID2
      // is the INC target and always jumps).
      ST_PID:                                // the byte in comm: sync (pid bits 00) or a PID
         begin
            if (comm1)
               next_state = ST_IGNORE;       // data or a handshake outside our transaction
            else
               next_state = ST_PID2;         // (INC: PID2 always jumps)
         end

      // PID2: token or sync?
      // comm0 set: pid bits 01, a token (OUT, IN, SOF, SETUP): TOK_PID.
      // Clear: pid bits 00, the byte was the sync (0x80) and the PID comes
      // next (SYNC_BITS).
      ST_PID2:
         begin
            if (comm0)
               next_state = ST_TOK_PID;      // a token
            else
               next_state = ST_SYNC_BITS;    // the sync: the PID comes next
         end

      // TOK_PID: latch the token kind while the PID is still in comm.
      // F1 <= IN (pid3 and not pid2: IN = 1001), F0 <= SOF (pid2 and not
      // pid3: SOF = 0101); OUT (0001) and SETUP (1101) leave both clear. An
      // IN token's byte 1 is read by TOK1I_BITS (the address check latches
      // endp[0] there), the others' by TOK1_BITS.
      ST_TOK_PID:                            // F1 <= IN, F0 <= SOF (the PID is still in comm)
         begin
            if (comm3 && !comm2)
               cond_out[1] = 1'b1;
            if (comm2 && !comm3)
               cond_out[0] = 1'b1;
            latch = 1'b1;
            if (comm3 && !comm2)
               next_state = ST_TOK1I_BITS;
            else
               next_state = ST_TOK1_BITS;
         end

      // TOK2_BITS: token byte 2, {crc5[4:0], endp[3:1]}, under way.
      // Reached only for a token with our address. busy dropping (a truncated
      // token): IDLE. shift_term low: TOK2_BYTE.
      ST_TOK2_BITS:                          // token byte 2: {crc5, endp[3:1]}
         begin
            if (!busy)
               next_state = ST_IDLE;
            else if (!shift_term)
               next_state = ST_TOK2_BYTE;
         end

      // TOK2_BYTE: wait for the eighth bit of token byte 2.
      // busy dropping: IDLE. shift_term: TOK2_DEC decides by the token kind.
      ST_TOK2_BYTE:
         begin
            if (!busy)
               next_state = ST_IDLE;
            else if (shift_term)
               next_state = ST_TOK2_DEC;
         end

      // TOK2_DEC: the token is complete, what follows it?
      // F1 clear (SETUP or OUT): push byte 2 into FIFO A (the host reads the
      // whole token) and wait for the DATA packet the host sends next
      // (DSYNC_BITS). F1 set (IN): IN_DEC decides the response (the INC
      // target, it always leaves).
      ST_TOK2_DEC:
         begin
            if (!f1)                         // SETUP / OUT: the host sees the token, its DATA follows
            begin
               fifo_op    = 1'b1;
               next_state = ST_DSYNC_BITS;
            end
            else
               next_state = ST_IN_DEC;       // (INC: IN_DEC always leaves)
         end

      // IN_DEC: an IN token to us, is there a packet to send?
      // comm0 / comm1 are endp[1] / endp[2] from byte 2: set means endpoint 2
      // or above, always NAK (endpoints 8-15 alias 0-7: endp[3] is not
      // decoded, the tree's third input is ready). ready (host_in[0]) low
      // means the host is still writing FIFO B: NAK, never silence, since an
      // unanswered IN is a transaction error and three in a row halt the
      // pipe. Otherwise FIFO B not empty and its tag matching the endpoint
      // (tag_odd = count2 >= COMPARE, f0 = endp[0] from the address check)
      // sends it (SEND); anything else NAK.
      ST_IN_DEC:                             // IN: endpoint 0 / 1 with its packet queued?
         begin
            if (comm0 || comm1 || !ready)    // endpoint 2 or above, or a packet being written
               next_state = ST_NAK;
            else if (!fifob_empty && tag_odd == f0)
               next_state = ST_SEND;
            else
               next_state = ST_NAK;          // (INC)
         end

      // NAK: the response is a NAK.
      // Latch the response flags 00 (F1 = 0: no data, F0 = 0: not ACK), then
      // wait for the host's EOP (WAIT_EOP).
      ST_NAK:                                // response flags 00
         begin
            latch      = 1'b1;
            next_state = ST_WAIT_EOP;
         end

      // SEND: the response is the packet in FIFO B.
      // Latch the response flags 10 (F1 = 1: data from FIFO B follows the
      // sync), then WAIT_EOP.
      ST_SEND:                               // response flags 10: FIFO B
         begin
            cond_out[1] = 1'b1;
            latch      = 1'b1;
            next_state = ST_WAIT_EOP;
         end

      // TOK1_BITS: byte 1 of an OUT, SETUP or SOF token, {endp[0], addr}.
      // F0 set means SOF: the frame number is nobody's address, ignore the
      // packet (IGNORE); busy dropping goes there too. shift_term low:
      // TOK1_BYTE.
      ST_TOK1_BITS:                          // SETUP / OUT token byte 1: {endp[0], address}
         begin
            if (f0 || !busy)                 // SOF: not ours
               next_state = ST_IGNORE;
            else if (!shift_term)
               next_state = ST_TOK1_BYTE;
         end

      // TOK1_BYTE: wait for the eighth bit of token byte 1.
      // busy dropping: IDLE. shift_term: TOK1_CHK compares the address.
      ST_TOK1_BYTE:
         begin
            if (!busy)
               next_state = ST_IDLE;
            else if (shift_term)
               next_state = ST_TOK1_CHK;
         end

      // TOK1_CHK: is the OUT / SETUP token ours?
      // addr_even (comm == K3 = {0, addr}) or addr_odd (comm == count2 = {1,
      // addr}) is our address with endp[0] = 0 or 1: push byte 1 into FIFO A
      // (the host takes endp[0] from it) and read byte 2 (TOK2_BITS).
      // Neither: IGNORE until the line is quiet.
      ST_TOK1_CHK:                           // our address?  the host sees the token
         begin
            if (!addr_even && !addr_odd)
               next_state = ST_IGNORE;
            else
            begin
               fifo_op    = 1'b1;
               next_state = ST_TOK2_BITS;
            end
         end

      // TOK1I_BITS: byte 1 of an IN token under way.
      // busy dropping: IDLE. shift_term low: TOK1I_BYTE.
      ST_TOK1I_BITS:                         // IN token byte 1
         begin
            if (!busy)
               next_state = ST_IDLE;
            else if (!shift_term)
               next_state = ST_TOK1I_BYTE;
         end

      // TOK1I_BYTE: wait for the eighth bit of the IN token's byte 1.
      // busy dropping: IDLE. shift_term: TOK1I_CHK.
      ST_TOK1I_BYTE:
         begin
            if (!busy)
               next_state = ST_IDLE;
            else if (shift_term)
               next_state = ST_TOK1I_CHK;
         end

      // TOK1I_CHK: is the IN token ours?  Then F0 <= endp[0].
      // The flags are latched with F1 kept (cond_out[1] = f1, still IN) and
      // F0 <= addr_odd, which is endp[0] of the matching address. Ours
      // (addr_even or addr_odd): TOK2_BITS reads byte 2 for the endpoint. Not
      // ours: no latch, IGNORE.
      ST_TOK1I_CHK:                          // our address?  F0 <= endp[0], F1 kept
         begin
            if (f1)
               cond_out[1] = 1'b1;
            if (addr_odd)
               cond_out[0] = 1'b1;
            latch = 1'b1;
            if (!addr_even && !addr_odd)
            begin
               latch      = 1'b0;
               next_state = ST_IGNORE;
            end
            else
               next_state = ST_TOK2_BITS;
         end

      // WAIT_EOP: the host's EOP, SE0 then J.
      // busy drops at the SE0; dp high after that is the J that ends the EOP.
      // Then count1 is loaded with the turnaround (PRELOAD = 14: the J bit
      // plus two bit times) and the response starts (TX_DELAY).
      ST_WAIT_EOP:                           // SE0 ends the packet, J ends the EOP
         begin
            if (!busy && dp)
            begin
               count1_load = 1'b1;
               next_state  = ST_TX_DELAY;
            end
         end

      // ---------------------------------------------------- our response

      // TX_DELAY: the turnaround before our response.
      // At count1 zero comm takes the sync (K0 = 0x80) and the transmitter is
      // turned on in TX_SYNC.
      ST_TX_DELAY:
         begin
            if (count1_zero)
            begin
               comm_load  = 1'b1;            // K0 = sync
               next_state = ST_TX_SYNC;
            end
         end

      // TX_SYNC: the transmitter sends comm's bits.
      // tx_on (out[2]) makes prism_nrzi_tx shift comm out on timer 2's tick.
      // Once shift_term is low the byte is under way: TX_BYTE waits for its
      // end.
      ST_TX_SYNC:                            // the byte's first bits go out
         begin
            tx_on = 1'b1;
            if (!shift_term)
               next_state = ST_TX_BYTE;
         end

      // TX_BYTE: the byte is out, the next one must be in comm within five clocks.
      // shift_term with F1 (a data response) and FIFO B not empty: pop the
      // next byte into comm (fifo_op with push_pop = FIFO B) and keep sending
      // (TX_SYNC). shift_term otherwise: TX_NEXT2 ends the data or sends the
      // handshake.
      ST_TX_BYTE:                            // a byte is out: the next data byte at once
         begin
            tx_on = 1'b1;
            if (shift_term && f1 && !fifob_empty)
            begin
               fifo_op    = 1'b1;
               push_pop   = 1'b1;
               next_state = ST_TX_SYNC;
            end
            else if (shift_term)
               next_state = ST_TX_NEXT2;
         end

      // TX_NEXT2: end of the data, or the handshake byte.
      // F1 (data, and FIFO B is now empty): drop tx_on, the transmitter
      // appends the EOP, and wait for the line to go quiet (IGNORE). Not F1:
      // the response is a handshake; comm takes K1 = ACK (0xD2) when F0 is
      // set, else K2 = NAK (0x5A), and TX_LAST sends it (the INC target).
      ST_TX_NEXT2:                           // data done, or the handshake byte
         begin
            tx_on     = 1'b1;
            comm_load = 1'b1;                // (the else: NAK, K2)
            ksel1     = 1'b1;
            if (f1)                          // no more data: the EOP
            begin
               tx_on      = 1'b0;
               comm_load  = 1'b0;
               ksel1      = 1'b0;
               next_state = ST_IGNORE;
            end
            else if (f0)                     // ACK, K1
            begin
               ksel1      = 1'b0;
               ksel0      = 1'b1;
               next_state = ST_TX_LAST;
            end
            else
               next_state = ST_TX_LAST;      // (INC)
         end

      // TX_LAST: the handshake byte's bits go out.
      // Stays while shift_term is still high from the sync (spelled out as a
      // condition: an INC target's unmatched case would loop back to
      // TX_NEXT2), then TX_LAST2 waits for the end of the byte.
      ST_TX_LAST:                            // the handshake byte's first bits
         begin
            tx_on = 1'b1;
            if (!shift_term)
               next_state = ST_TX_LAST2;
            else if (shift_term)
               next_state = ST_TX_LAST;      // (a tree, not the loop)
         end

      // TX_LAST2: wait for the end of the handshake byte.
      // shift_term: drop tx_on, the transmitter sends the EOP, IGNORE until
      // the line is quiet.
      ST_TX_LAST2:
         begin
            tx_on = 1'b1;
            if (shift_term)
            begin
               tx_on      = 1'b0;
               next_state = ST_IGNORE;
            end
         end

      // ---------------------------------------------------- the DATA packet of our SETUP / OUT

      // DSYNC_BITS: the DATA packet after our SETUP / OUT token.
      // The line is idle between the token's EOP and the DATA packet;
      // shift_term is still high from token byte 2, and drops when the first
      // bit of the DATA packet's sync shifts in (the byte count stays
      // aligned: the token was three bytes). Then DSYNC_BYTE.
      ST_DSYNC_BITS:                         // after the token's EOP: its first bits
         begin
            if (!shift_term)
               next_state = ST_DSYNC_BYTE;
         end

      // DSYNC_BYTE: wait for the eighth bit of the DATA packet's sync or PID.
      // busy dropping here is a truncated packet: IDLE. shift_term: DPID.
      ST_DSYNC_BYTE:
         begin
            if (!busy)
               next_state = ST_IDLE;
            else if (shift_term)
               next_state = ST_DPID;
         end

      // DPID: sync, DATA0 / DATA1, or something else?
      // pid bits 00: it was the sync, the PID follows (DSYNC_BITS). pid bits
      // 11: DATA0 or DATA1; push the PID into FIFO A (the host sees the
      // toggle), preset the CRC (crc_clear, all ones) and receive the payload
      // (DATA_BITS). Anything else (a token or a handshake where data was
      // expected): IGNORE (the INC target).
      ST_DPID:                               // sync, DATA0 / DATA1, or something else
         begin
            if (!comm0 && !comm1)
               next_state = ST_DSYNC_BITS;
            else if (comm0 && comm1)
            begin
               fifo_op    = 1'b1;            // the PID: the host sees the toggle
               crc_clear  = 1'b1;
               next_state = ST_DATA_BITS;
            end
            else
               next_state = ST_IGNORE;       // (INC)
         end

      // IGNORE: not for us, or our own EOP: wait for the line to go quiet.
      // busy dropping returns to IDLE. The stay while busy is spelled out as
      // a condition because IGNORE is an INC target of DPID: its unmatched
      // case would otherwise loop back there.
      ST_IGNORE:                             // not for us, or our EOP: wait for the line
         begin
            if (!busy)
               next_state = ST_IDLE;
            else if (busy)
               next_state = ST_IGNORE;       // (a tree, not the loop)
         end

      // DATA_BITS: a payload or CRC byte under way, the CRC running.
      // crc_update enables the CRC over every hardware shift. busy dropping
      // is the packet's EOP: DATA_END checks the CRC. shift_term low:
      // DATA_BYTE.
      ST_DATA_BITS:                          // payload and CRC: every byte to FIFO A
         begin
            crc_update = 1'b1;
            if (!busy)
               next_state = ST_DATA_END;
            else if (!shift_term)
               next_state = ST_DATA_BYTE;
         end

      // DATA_BYTE: wait for the eighth bit of a payload or CRC byte.
      // crc_update stays on. busy dropping: DATA_END. shift_term: push the
      // byte into FIFO A (payload and the two CRC bytes alike) and continue
      // (DATA_BITS).
      ST_DATA_BYTE:
         begin
            crc_update = 1'b1;
            if (!busy)
               next_state = ST_DATA_END;
            else if (shift_term)
            begin
               fifo_op    = 1'b1;
               next_state = ST_DATA_BITS;
            end
         end

      // DATA_END: the DATA packet ended, was its CRC16 good?
      // crc_ok (the residue over payload and CRC equals CRC_EXPECTED): latch
      // the response flags 01 (F0 = ACK), raise the host interrupt (a packet
      // is in FIFO A) and send the ACK after the turnaround (WAIT_EOP). A bad
      // CRC gets no answer: IDLE, the host retries.
      ST_DATA_END:                           // good CRC: ACK (flags 01) and tell the host
         begin
            cond_out[0] = 1'b1;
            if (crc_ok)
            begin
               latch      = 1'b1;
               host_irq   = 1'b1;
               next_state = ST_WAIT_EOP;
            end
            else
               next_state = ST_IDLE;
         end

      default:
         next_state = ST_IDLE;
      endcase
   end

endmodule
