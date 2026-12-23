// =======================================================
// PRISM USB LOW-SPEED HOST Chroma (2026-12-23)
//
// chroma_usb_fs_host for a low-speed device (1.5 Mbit/s: a keyboard or a
// mouse on the port directly): the same pins and packet engine, with the
// line-code units in their low-speed mode (PRELOAD2[31]: the transmitter's
// J is D- high and the recoverer steps every fourth clock, its half bit
// CFG3[7:4] = 5 of those steps = 20 clocks, 40 clocks a bit at 60 MHz, no
// double-edge sampling) and the one place the chroma reads the line's
// level itself, the J after the device's EOP, on D- instead of D+.  A
// low-speed host sends no SOF: the CPU keeps the device awake with a
// keep-alive (an EOP, SE0 for two bit times) every millisecond through the
// bus-reset hook, host_in = 10 with FIFO B empty held about 2 us.
//
// The host end of the bus on the same pins and hardware as
// chroma_usb_fs: D+ = ui_in[4], D- = ui_in[5], the NRZI recoverer (CFG3[30])
// shifts received bits into comm, the NRZI transmitter (CFG3[31]) sends
// comm's bits on timer 2's tick while out[2] is high and appends the EOP
// when it drops.  The CPU builds every packet (token with its CRC5, DATA
// with its CRC16, the SOF each millisecond); the chroma is the packet
// engine: it sends what is queued, splits the token from the DATA packet
// that follows it, waits for the device's answer with a timeout, receives
// it into FIFO A with the CRC checked, ACKs good data, and interrupts.
//
// One transaction: the CPU clears host_in[0], writes FIFO B = token (3
// bytes: PID, {endp[0], addr}, {crc5, endp[3:1]}) followed, for OUT / SETUP,
// by the DATA packet (PID, payload, CRC16), writes COMPARE (0 = a DATA
// packet follows the token, 1 = token only), then sets host_in[0].  count3
// counts the popped bytes against limit3 = 3 (written once by the CPU): at
// the third the token is complete; with a DATA packet queued the
// transmitter is stopped (its EOP goes out), one timer period is left idle
// and the sync restarts with the rest of FIFO B.  When FIFO B is empty the
// last EOP goes out and, unless host_in[1] said "no answer" (SOF), the
// chroma waits for the device: count1 periods (PRELOAD = 5 bit times = 25
// clocks) counted in count3 up to limit3 = 3, so 15 bit times, the bus
// turnaround window.  No answer: interrupt with FIFO A empty.  A handshake
// (ACK / NAK / STALL): its PID into FIFO A, interrupt.  DATA0 / DATA1: PID,
// payload and CRC16 into FIFO A; a good CRC (residue CRC_EXPECTED) is ACKed
// after the turnaround (K1 = 0xD2) and the interrupt follows the ACK; a bad
// one gets no ACK, the interrupt comes at once (the CPU reads the CRC
// register: not the residue).
//
// Bus reset: host_in = 10 with FIFO B empty holds SE0 (out[1] = se0: the
// transmitter forces D+ = D- = 0 with OE while it is high) until the CPU
// clears host_in[1]; 10 ms is the CPU's timing.  SOF: the CPU queues the 3-byte SOF token every millisecond with
// host_in = 11 (go, no answer).  Flags: F1 = no answer expected, F0 = the
// DATA packet after the token is being sent.
//
// Not here: low speed (the transmitter's J polarity and the recoverer's
// half-bit field are full speed only), device attach detection, a NAK of
// received data, split transactions, isochronous.
//
// Host set-up: CFG3 0xC0000158 (pin 4, no double-edge sampling, 5 steps
// per half bit), PRELOAD2 = 39 | (1 << 31), COMM_PINS 0x22000 and CFG2 slots: in16 = busy (15), in19 = comm[0],
// in28 = comm[1], in29 = count3 >= limit (0), in30 = comm[3], in31 = comm[2]
// (0x7806500F); CONST = {-, -, 0xD2, 0x80}; PRELOAD = 200 (5 bit times); limit3 = 3;
// count2 = 0 and COMPARE as above; CRC_POLY 0xA001, CRC_EXPECTED 0xB001;
// shard 1 CFG0 fifo_dir = TX (FIFO B).  The device end (FIFO B as the SRAM
// FIFO for packets over 16 bytes) is unchanged.
// =======================================================
module chroma_usb_ls_host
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

   // CFG0 (ctrl_reg), one named field per bit group: as chroma_usb_fs
   localparam [0:0]  FIFO_SRAM      = 1'd0;
   localparam [0:0]  COMM_LOAD_K    = 1'd1;  // OUT_COMM_LOAD loads constant K[{out20, out18}]
   localparam [0:0]  FLAG_LATCH     = 1'd1;  // OUT_LATCH stores {cond_out[1:0]} in latched_in
   localparam [0:0]  SHIFT_IN_COND  = 1'd0;  // CFG3[8] takes the recovered bit
   localparam [0:0]  CRC_SRC_OUT    = 1'd0;
   localparam [0:0]  CRC_XOR_OUT    = 1'd0;
   localparam [0:0]  CRC_INIT_ONES  = 1'd1;
   localparam [0:0]  SEMA_SET_WINS  = 1'd0;
   localparam [0:0]  FIFO_DIR_TX    = 1'd0;
   localparam [0:0]  CRC_REFLECT    = 1'd1;
   localparam [1:0]  CRC_MODE       = 2'd2;  // CRC16
   localparam [1:0]  IN_SYNC_SEL    = 2'd0;
   localparam [0:0]  COMM_LOAD_ONE  = 1'd0;
   localparam [0:0]  SHIFT_LOAD_ONE = 1'd0;
   localparam [0:0]  WRAP_PRELOAD   = 1'd0;
   localparam [0:0]  COUNT_UP       = 1'd0;
   localparam [0:0]  LATCH_EN       = 1'd1;
   localparam [0:0]  COUNT3_EN      = 1'd1;  // pin_out[3] is count3's second command bit
   localparam [0:0]  COUNT32        = 1'd0;
   localparam [0:0]  SHIFT_24_EN    = 1'd0;
   localparam [0:0]  SHIFT_DIR      = 1'd1;
   localparam [0:0]  SHIFT_EN       = 1'd1;
   localparam [0:0]  LATCH_IN_OUT   = 1'd0;
   localparam [0:0]  CLR_NOT_LOAD   = 1'd0;
   localparam [1:0]  SHIFT_IN_SEL   = 2'd0;
   localparam [31:0] CTRL           = {FIFO_SRAM, COMM_LOAD_K, FLAG_LATCH, SHIFT_IN_COND,
                                       CRC_SRC_OUT, CRC_XOR_OUT, CRC_INIT_ONES, SEMA_SET_WINS, FIFO_DIR_TX,
                                       CRC_REFLECT, CRC_MODE, IN_SYNC_SEL, COMM_LOAD_ONE, SHIFT_LOAD_ONE,
                                       WRAP_PRELOAD, COUNT_UP, LATCH_EN, COUNT3_EN, COUNT32, SHIFT_24_EN,
                                       SHIFT_DIR, SHIFT_EN, LATCH_IN_OUT, CLR_NOT_LOAD, 4'h0, SHIFT_IN_SEL};
   // uo_out[2] = D+, [3] = D-, [4] = OE: the transmitter's lanes (COMM_PINS 0x22000)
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
   // the INC bit and that state returns here when none of its conditions
   // match, so an INC target always leaves or spells its stay out.
   // =======================================================
   localparam [4:0]  ST_IDLE        = 5'd0;    // wait for go (host_in[0] with FIFO B filled) or reset
   localparam [4:0]  ST_RESET       = 5'd1;    // SE0 while host_in[1]
   localparam [4:0]  ST_TX_SYNC     = 5'd2;    // a byte's first bits go out
   localparam [4:0]  ST_TX_BYTE     = 5'd3;    // wait for its end
   localparam [4:0]  ST_TX_DEC      = 5'd4;    // token complete?  next byte?  done?
   localparam [4:0]  ST_TX_END      = 5'd5;    // the last EOP goes out
   localparam [4:0]  ST_IGNORE      = 5'd6;    // wait for the line to go quiet
   localparam [4:0]  ST_TOK_END     = 5'd7;    // the token's EOP goes out, a DATA packet follows
   localparam [4:0]  ST_TX_GAP      = 5'd8;    // the inter-packet gap
   localparam [4:0]  ST_RX_WAIT     = 5'd9;    // the device's answer, with a timeout
   localparam [4:0]  ST_RX_TICK     = 5'd10;   // a timeout period passed
   localparam [4:0]  ST_RX_SYNC_BITS= 5'd11;   // the answer's sync / PID byte
   localparam [4:0]  ST_RX_SYNC_BYTE= 5'd12;
   localparam [4:0]  ST_RX_PID      = 5'd13;   // sync, DATA, or a handshake
   localparam [4:0]  ST_RX_HS       = 5'd14;   // handshake: push, interrupt
   localparam [4:0]  ST_DATA_BITS   = 5'd15;   // payload and CRC bytes
   localparam [4:0]  ST_DATA_BYTE   = 5'd16;
   localparam [4:0]  ST_DATA_END    = 5'd17;   // CRC good?
   localparam [4:0]  ST_ACK_WAIT    = 5'd18;   // the device's EOP: SE0 then J
   localparam [4:0]  ST_ACK_DELAY   = 5'd19;   // turnaround
   localparam [4:0]  ST_ACK_SYNC    = 5'd20;   // the ACK's sync
   localparam [4:0]  ST_ACK_BYTE    = 5'd21;
   localparam [4:0]  ST_ACK_LAST    = 5'd22;   // the ACK PID
   localparam [4:0]  ST_ACK_LAST2   = 5'd23;

   reg   [4:0]    curr_state, next_state;

   // =======================================================
   // Inputs
   // =======================================================
   wire dm          = in_data[5];    // D-: high = J at low speed
   wire go          = in_data[8];    // host_in[0]: FIFO B holds a transaction, send it
   wire no_answer   = in_data[9];    // host_in[1]: no answer expected (SOF); with FIFO B empty and go low: bus reset
   wire count1_zero = in_data[10];
   wire data_follows= in_data[11];   // count2 >= COMPARE: a DATA packet follows the token in FIFO B
   wire f0          = in_data[12];   // latched_in[0]: the DATA packet after the token is being sent
   wire f1          = in_data[13];   // latched_in[1]: no answer expected
   wire shift_term  = in_data[14];   // 8 bits shifted
   wire busy        = in_data[16];   // slot: line busy (receiving, or our transmitter on)
   wire comm0       = in_data[19];   // slot: comm[0]
   wire crc_ok      = in_data[22];
   wire fifob_empty = in_data[26];   // FIFO B (TX) empty
   wire comm1       = in_data[28];   // slot: comm[1]
   wire count3_cmp  = in_data[29];   // slot: count3 >= limit3 (3): token bytes, timeout periods
   wire comm3       = in_data[30];   // slot: comm[3]
   wire comm2       = in_data[31];   // slot: comm[2]

   // =======================================================
   // Outputs
   // =======================================================
   reg se0_o;                  // pin_out[1]: the transmitter forces SE0 (bus reset)
   reg tx_on;                  // pin_out[2]: the transmitter sends comm's bits
   reg count3_hi;              // pin_out[3]: count3 command bit 1 (clear)
   reg latch;                  // OUT_LATCH (flags <= {cond_out[1:0]})
   reg fifo_op;                // OUT_FIFO_WR_RD
   reg count1_dec;             // OUT_COUNT1_INC_DEC
   reg count1_load;            // OUT_COUNT1_CLEAR_LOAD
   reg count3_lo;              // OUT_COUNT3: command bit 0 (increment)
   reg crc_clear;              // OUT_CRC_CLEAR
   reg crc_update;             // OUT_CRC_UPDATE (per hardware shift)
   reg host_irq;               // OUT_HOST_INTERRUPT
   reg push_pop;               // OUT_FIFO_PUSH_POP (1 = FIFO B)
   reg comm_load;              // OUT_COMM_LOAD
   reg ksel0;                  // OUT_K_SEL0
   reg ksel1;                  // OUT_K_SEL1

   assign out_data[1]  = se0_o;
   assign out_data[2]  = tx_on;
   assign out_data[3]  = count3_hi;
   assign out_data[4]  = latch;
   assign out_data[5]  = fifo_op;
   assign out_data[6]  = count1_dec;
   assign out_data[7]  = count1_load;
   assign out_data[11] = count3_lo;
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

      se0_o        = 1'b0;
      tx_on        = 1'b0;
      count3_hi    = 1'b0;
      latch        = 1'b0;
      fifo_op      = 1'b0;
      count1_dec   = 1'b1;      // the timer runs in every state
      count1_load  = 1'b0;
      count3_lo    = 1'b0;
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

      // IDLE: nothing in flight.
      // go with FIFO B filled starts a transaction: comm takes the sync (K0),
      // count3 is cleared for the token byte count and the flags are
      // latched: F1 <= no_answer, F0 <= 0.  no_answer alone, FIFO B empty,
      // is the bus reset.
      ST_IDLE:
         begin
            if (no_answer)
               cond_out[1] = 1'b1;
            if (go && !fifob_empty)
            begin
               comm_load  = 1'b1;
               latch      = 1'b1;
               count3_hi  = 1'b1;
               next_state = ST_TX_SYNC;
            end
            else if (no_answer && !go && fifob_empty)
               next_state = ST_RESET;
         end

      // RESET: SE0 on the bus for as long as the CPU holds host_in[1].
      ST_RESET:
         begin
            se0_o = 1'b1;
            if (!no_answer)
               next_state = ST_IDLE;
            else if (no_answer)
               next_state = ST_RESET;
         end

      // TX_SYNC: the transmitter sends comm's bits; once shift_term is low
      // the byte is under way.
      ST_TX_SYNC:
         begin
            tx_on = 1'b1;
            if (!shift_term)
               next_state = ST_TX_BYTE;
         end

      // TX_BYTE: shift_term is the end of the byte; the next byte must be
      // in comm within five clocks, TX_DEC takes one.
      ST_TX_BYTE:
         begin
            tx_on = 1'b1;
            if (shift_term)
               next_state = ST_TX_DEC;
         end

      // TX_DEC: three popped bytes with a DATA packet queued and not yet in
      // it: the token is complete, stop the transmitter (TOK_END).  FIFO B
      // not empty: pop the next byte, count it, keep sending (TX_SYNC).
      // Empty: the packet is complete (TX_END, the INC target).
      ST_TX_DEC:
         begin
            tx_on = 1'b1;
            if (count3_cmp && data_follows && !f0)
            begin
               tx_on      = 1'b0;
               next_state = ST_TOK_END;
            end
            else if (!fifob_empty)
            begin
               fifo_op    = 1'b1;
               push_pop   = 1'b1;
               count3_lo  = 1'b1;
               next_state = ST_TX_SYNC;
            end
            else
               next_state = ST_TX_END;
         end

      // TX_END: the transmitter appends the EOP; busy stays high until its
      // J bit is out.  Then an answer is awaited (count1 loaded, count3
      // cleared for the timeout periods) unless F1 says none is expected:
      // IGNORE (the INC target) waits for the line to go quiet.
      ST_TX_END:
         begin
            count3_hi = 1'b1;
            if (busy)
               next_state = ST_TX_END;
            else if (!f1)
            begin
               count1_load = 1'b1;
               next_state  = ST_RX_WAIT;
            end
            else
               next_state = ST_IGNORE;
         end

      // IGNORE: wait for the line to go quiet, then IDLE.
      ST_IGNORE:
         begin
            if (!busy)
               next_state = ST_IDLE;
            else if (busy)
               next_state = ST_IGNORE;
         end

      // TOK_END: the token's EOP goes out; F0 <= 1 (the DATA packet is next,
      // F1 kept).  When busy drops count1 times the inter-packet gap.
      ST_TOK_END:
         begin
            cond_out[0] = 1'b1;
            if (f1)
               cond_out[1] = 1'b1;
            latch = 1'b1;
            if (!busy)
            begin
               count1_load = 1'b1;
               next_state  = ST_TX_GAP;
            end
         end

      // TX_GAP: one timer period of idle, then the DATA packet's sync.
      ST_TX_GAP:
         begin
            if (count1_zero)
            begin
               comm_load  = 1'b1;
               next_state = ST_TX_SYNC;
            end
         end

      // RX_WAIT: busy rising is the device's SOP.  Each count1 period
      // without it is counted in count3 (RX_TICK, the INC target).
      ST_RX_WAIT:
         begin
            if (busy)
               next_state = ST_RX_SYNC_BITS;
            else if (!count1_zero)
               next_state = ST_RX_WAIT;
            else
               next_state = ST_RX_TICK;
         end

      // RX_TICK: a timeout period passed: count it, reload the timer.  At
      // the limit the device did not answer: interrupt with FIFO A empty.
      ST_RX_TICK:
         begin
            count1_load = 1'b1;
            count3_lo   = 1'b1;
            if (count3_cmp)
            begin
               host_irq   = 1'b1;
               next_state = ST_IDLE;
            end
            else if (!count3_cmp)
               next_state = ST_RX_WAIT;
         end

      // RX_SYNC_BITS: the answer's sync or PID byte under way.
      ST_RX_SYNC_BITS:
         begin
            if (!busy)
               next_state = ST_IDLE;
            else if (!shift_term)
               next_state = ST_RX_SYNC_BYTE;
         end

      // RX_SYNC_BYTE: wait for its eighth bit.
      ST_RX_SYNC_BYTE:
         begin
            if (!busy)
               next_state = ST_IDLE;
            else if (shift_term)
               next_state = ST_RX_PID;
         end

      // RX_PID: pid bits 00 = the sync, the PID follows.  11 = DATA0 / DATA1:
      // push the PID, preset the CRC, receive the payload.  Anything else
      // is a handshake (RX_HS, the INC target).
      ST_RX_PID:
         begin
            if (!comm1 && !comm0)
               next_state = ST_RX_SYNC_BITS;
            else if (comm1 && comm0)
            begin
               fifo_op    = 1'b1;
               crc_clear  = 1'b1;
               next_state = ST_DATA_BITS;
            end
            else
               next_state = ST_RX_HS;
         end

      // RX_HS: the handshake PID into FIFO A, interrupt, wait for the EOP.
      ST_RX_HS:
         begin
            fifo_op    = 1'b1;
            host_irq   = 1'b1;
            next_state = ST_IGNORE;
         end

      // DATA_BITS: a payload or CRC byte under way, the CRC running; busy
      // dropping is the EOP.
      ST_DATA_BITS:
         begin
            crc_update = 1'b1;
            if (!busy)
               next_state = ST_DATA_END;
            else if (!shift_term)
               next_state = ST_DATA_BYTE;
         end

      // DATA_BYTE: the eighth bit: push the byte into FIFO A.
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

      // DATA_END: a good CRC is ACKed after the device's EOP; a bad one is
      // left unanswered and reported at once.
      ST_DATA_END:
         begin
            if (crc_ok)
               next_state = ST_ACK_WAIT;
            else if (!crc_ok)
            begin
               host_irq   = 1'b1;
               next_state = ST_IDLE;
            end
         end

      // ACK_WAIT: the J (D- high) after the device's SE0 starts the turnaround timer.
      ST_ACK_WAIT:
         begin
            if (!busy && dm)
            begin
               count1_load = 1'b1;
               next_state  = ST_ACK_DELAY;
            end
         end

      // ACK_DELAY: at the timer's end comm takes the sync.
      ST_ACK_DELAY:
         begin
            if (count1_zero)
            begin
               comm_load  = 1'b1;
               next_state = ST_ACK_SYNC;
            end
         end

      // ACK_SYNC: the sync goes out.
      ST_ACK_SYNC:
         begin
            tx_on = 1'b1;
            if (!shift_term)
               next_state = ST_ACK_BYTE;
         end

      // ACK_BYTE: at its end comm takes the ACK PID (K1).
      ST_ACK_BYTE:
         begin
            tx_on = 1'b1;
            if (shift_term)
            begin
               comm_load  = 1'b1;
               ksel0      = 1'b1;
               next_state = ST_ACK_LAST;
            end
         end

      // ACK_LAST: the ACK PID goes out.
      ST_ACK_LAST:
         begin
            tx_on = 1'b1;
            if (!shift_term)
               next_state = ST_ACK_LAST2;
         end

      // ACK_LAST2: at its end the transmitter appends the EOP; the
      // interrupt tells the CPU the data in FIFO A was acknowledged.
      ST_ACK_LAST2:
         begin
            tx_on = 1'b1;
            if (shift_term)
            begin
               tx_on      = 1'b0;
               host_irq   = 1'b1;
               next_state = ST_IGNORE;
            end
         end

      default:
         next_state = ST_IDLE;
      endcase
   end

endmodule
