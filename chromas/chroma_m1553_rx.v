// =======================================================
// PRISM MIL-STD-1553B Remote Terminal, receive half (v1, 2026-12-23: 13 states)
//
// Shard 0 of a fractured pair with chroma_m1553_tx.  Decodes the 1 Mb/s
// Manchester II bus (single-ended RX output of a transceiver on a ui_in
// pin, bus polarity: a 1 is high then low, a command / status sync is 1.5
// bits high then 1.5 bits low, a data sync the inverse) without the CFG3
// recoverer: its half-bit field stops at 15 clocks (1553 needs 30 at
// 60 MHz) and it would lock on the sync's flats.  Instead
//
//   count1   the flat timer: reloaded on every edge, its terminal count
//            (PRELOAD ~ 1.2 bits, longer than any data flat of 1 bit and
//            shorter than a sync half of 1.5) says "a sync half just
//            passed"; after the sync's middle edge the same timer measures
//            the wait until GO
//   timer 2  the bit clock: PRELOAD2 = one bit, restarted on entry to GO,
//            so the ticks (input 28) fall at 75 % of every data bit; the
//            level there, inverted, is the bit (cond_out[0] -> shifter)
//   latch    cond_out[1] = parity ^ bit at every tick with CFG0[29]:
//            latched_in[1] is the running XOR of the word (odd parity: 1)
//   comm     shifts MSB first; shift_term after 8 shifts = a byte: push
//   count2   bits of the word (COMPARE = 17: the parity bit was the last)
//   count3   limit K2 = 5: after the first five bits comm == K3 is the RT
//            address match (CONST K3 = own address, K0 = 0); count3 >= 5
//            afterwards marks the data phase of the message
//
// Message: a command sync + word for us -> its two bytes to the FIFO; then
// data words (data syncs) follow into the FIFO, each sets the semaphore
// towards the TX shard; 2.4 bits of silence end the message: END pulses
// pin_out[1] (the TX shard's input 26: respond) and interrupts the host.
// A parity error pulses pin_out[2] (uo_out[3]) + interrupt, no response.
// Another RT's address: back to IDLE after five bits.  The bus is ignored
// while the TX shard transmits (its TXEN = our input 27).
//
//   PRISM_SIGNAL    TT Pin        Function
//   ============    ===========   ======================
//   prism_in[3]     ui_in[3]      RXD (transceiver receive data, bus polarity)
//   pin_out[2]      uo_out[3]     parity error pulse (one clock)
//
// Host set-up: CFG1[3:0] = 3 (in_prev0 follows ui_in[3]); CFG2 slot 17
// = 13 (comm == K3); COMPARE = 17; LIMIT via K2 = 5; CONST = K3 << 24 |
// K2 << 16, K0 = 0; PRELOAD = 1.2 bits - 1; PRELOAD2 = (bit - 1) |
// T2_RELOAD | T2_STATE(3); CFG0 |= FIFO_SRAM for long messages.
// =======================================================
module chroma_m1553_rx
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
   localparam [0:0]  FIFO_SRAM      = 1'd0;  // the host may OR CFG_FIFO_SRAM in
   localparam [0:0]  COMM_LOAD_K    = 1'd1;  // OUT_COMM_LOAD loads K[{out20, out18}]: K0 = 0 clears comm
   localparam [0:0]  FLAG_LATCH     = 1'd1;  // OUT_LATCH stores {cond_out[1:0]} in latched_in: the parity
   localparam [0:0]  SHIFT_IN_COND  = 1'd1;  // shifter input = cond_out[0] = the decoded bit
   localparam [0:0]  CRC_SRC_OUT    = 1'd0;
   localparam [0:0]  CRC_XOR_OUT    = 1'd0;
   localparam [0:0]  CRC_INIT_ONES  = 1'd0;
   localparam [0:0]  SEMA_SET_WINS  = 1'd0;
   localparam [0:0]  FIFO_DIR_TX    = 1'd0;  // RX: the FSM pushes
   localparam [0:0]  CRC_REFLECT    = 1'd0;
   localparam [1:0]  CRC_MODE       = 2'd0;  // CRC unit unused
   localparam [1:0]  IN_SYNC_SEL    = 2'd0;  // 2-flop sync on the pin
   localparam [0:0]  COMM_LOAD_ONE  = 1'd0;  // comm count 0 at a load: shift_term after 8 shifts
   localparam [0:0]  SHIFT_LOAD_ONE = 1'd0;
   localparam [0:0]  WRAP_PRELOAD   = 1'd0;
   localparam [0:0]  COUNT_UP       = 1'd0;  // count1 counts down from PRELOAD
   localparam [0:0]  LATCH2         = 1'd1;  // OUT_LATCH enabled
   localparam [0:0]  COUNT3_EN      = 1'd1;  // pin_out[3] is count3's second command bit
   localparam [0:0]  COUNT32        = 1'd0;
   localparam [0:0]  SHIFT_24_EN    = 1'd0;  // the 8-bit comm shifter
   localparam [0:0]  SHIFT_DIR      = 1'd0;  // MSB first: newest bit at comm[0]
   localparam [0:0]  SHIFT_EN       = 1'd1;
   localparam [0:0]  LATCH_IN_OUT   = 1'd0;
   localparam [0:0]  CLR_NOT_LOAD   = 1'd0;  // OUT_COUNT1_CLEAR_LOAD loads PRELOAD
   localparam [1:0]  SHIFT_IN_SEL   = 2'd0;
   localparam [31:0] CTRL           = {FIFO_SRAM, COMM_LOAD_K, FLAG_LATCH, SHIFT_IN_COND,
                                       CRC_SRC_OUT, CRC_XOR_OUT, CRC_INIT_ONES, SEMA_SET_WINS, FIFO_DIR_TX,
                                       CRC_REFLECT, CRC_MODE, IN_SYNC_SEL, COMM_LOAD_ONE, SHIFT_LOAD_ONE,
                                       WRAP_PRELOAD, COUNT_UP, LATCH2, COUNT3_EN, COUNT32, SHIFT_24_EN,
                                       SHIFT_DIR, SHIFT_EN, LATCH_IN_OUT, CLR_NOT_LOAD, 4'h0, SHIFT_IN_SEL};
   // uo_out[7:1] sources, 3 bits per pin
   localparam [2:0]  PIN_OUT0  = 3'd0, PIN_OUT1 = 3'd1, PIN_OUT2 = 3'd2, PIN_OUT3 = 3'd3;
   localparam [2:0]  PIN_COND0 = 3'd4, PIN_COND1 = 3'd5, PIN_SHIFT = 3'd6, PIN_OFF = 3'd7;
   localparam [2:0]  UO1_SRC  = PIN_OFF;      // the TX shard's TXD
   localparam [2:0]  UO2_SRC  = PIN_OFF;      // the TX shard's TXEN
   localparam [2:0]  UO3_SRC  = PIN_OUT2;     // parity error pulse
   localparam [2:0]  UO4_SRC  = PIN_OFF;
   localparam [2:0]  UO5_SRC  = PIN_OFF;
   localparam [2:0]  UO6_SRC  = PIN_OFF;
   localparam [2:0]  UO7_SRC  = PIN_OFF;
   localparam [20:0] PINMUX    = {UO7_SRC, UO6_SRC, UO5_SRC, UO4_SRC, UO3_SRC, UO2_SRC, UO1_SRC};

   // =======================================================
   // States
   // =======================================================
   localparam [3:0]  ST_IDLE   = 4'd0;    // edges reload the flat timer; a 1.2-bit high flat: a command sync's first half
   localparam [3:0]  ST_FLATC  = 4'd1;    // the sync's falling middle edge: start the word
   localparam [3:0]  ST_WAITD  = 4'd2;    // 1.2 bits after the middle edge (an edge here is a violation)
   localparam [3:0]  ST_GO     = 4'd3;    // timer 2 restarts here: ticks at 75 % of each bit from now on
   localparam [3:0]  ST_BITC   = 4'd4;    // command word, first five bits: tick = shift
   localparam [3:0]  ST_CHKC   = 4'd5;    // after five bits: RT address match or not for us
   localparam [3:0]  ST_BITW   = 4'd6;    // the rest of any word: tick = shift
   localparam [3:0]  ST_CHKW   = 4'd7;    // eight bits = push the byte; 17 bits = the word is complete
   localparam [3:0]  ST_PCHK   = 4'd8;    // parity
   localparam [3:0]  ST_HUNTD  = 4'd9;    // between words: edges reload, a 1.2-bit flat = a data sync's first half?
   localparam [3:0]  ST_FLATD  = 4'd10;   // its rising middle edge: next data word; another 1.2 bits: message over
   localparam [3:0]  ST_END    = 4'd11;   // respond (pin_out[1] to the TX shard), interrupt
   localparam [3:0]  ST_ERR    = 4'd12;   // parity error: pin_out[2] pulse, interrupt, no response

   reg   [3:0]    curr_state, next_state;

   // =======================================================
   // Inputs
   // =======================================================
   wire pin         = in_data[3];    // RXD
   wire count1_term = in_data[10];   // flat timer expired
   wire count2_cmp  = in_data[11];   // count2 >= 17: all bits of the word
   wire parity      = in_data[13];   // latched_in[1]: running XOR of the word's bits
   wire shift_term  = in_data[14];   // eight bits shifted since the comm load
   wire in_prev0    = in_data[16];   // RXD at the last edge-reading jump
   wire addr_match  = in_data[17];   // slot: comm == K3 (own RT address after five bits)
   wire tx_busy     = in_data[27];   // the TX shard's pin_out[2] = TXEN
   wire tick        = in_data[28];   // timer 2: 75 % into a bit
   wire count3_cmp  = in_data[29];   // count3 >= 5: five bits taken / data phase


   // =======================================================
   // Outputs
   // =======================================================
   reg pin_out1;               // respond
   reg pin_out2;               // parity error
   reg pin_out3;               // count3 command bit 1 (CFG0[12])
   reg latch;                  // OUT_LATCH: latched_in <= {cond_out[1], cond_out[0]}
   reg fifo_push;              // OUT_FIFO_WR_RD
   reg count1_dec;             // OUT_COUNT1_INC_DEC
   reg count1_load;            // OUT_COUNT1_CLEAR_LOAD
   reg shift;                  // OUT_SHIFT
   reg count2_inc;             // OUT_COUNT2_INC
   reg count2_dec;             // OUT_COUNT2_DEC (with inc: clear)
   reg count3_cmd0;            // OUT_COUNT3: {pin_out3, this}: 01 + 1, 10 clear, 11 limit <= K2 (with ksel1)
   reg host_irq;               // OUT_HOST_INTERRUPT
   reg comm_load;              // OUT_COMM_LOAD (K0 = 0)
   reg sema_set;               // OUT_SEMA_SET: a data word was received
   reg ksel1;                  // OUT_K_SEL1: the limit load takes K2

   assign out_data[1]  = pin_out1;
   assign out_data[2]  = pin_out2;
   assign out_data[3]  = pin_out3;
   assign out_data[4]  = latch;
   assign out_data[5]  = fifo_push;
   assign out_data[6]  = count1_dec;
   assign out_data[7]  = count1_load;
   assign out_data[8]  = shift;
   assign out_data[9]  = count2_inc;
   assign out_data[10] = count2_dec;
   assign out_data[11] = count3_cmd0;
   assign out_data[14] = host_irq;
   assign out_data[16] = comm_load;
   assign out_data[19] = sema_set;
   assign out_data[20] = ksel1;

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

      pin_out1     = 1'b0;
      pin_out2     = 1'b0;
      pin_out3     = 1'b0;
      latch        = 1'b0;
      fifo_push    = 1'b0;
      count1_dec   = 1'b1;      // the flat timer runs in every state
      count1_load  = 1'b0;
      shift        = 1'b0;
      count2_inc   = 1'b0;
      count2_dec   = 1'b0;
      count3_cmd0  = 1'b0;
      host_irq     = 1'b0;
      comm_load    = 1'b0;
      sema_set     = 1'b0;
      ksel1        = 1'b0;
      cond_out[0]  = 1'b0;
      cond_out[1]  = 1'b0;
      pinmux_reg   = PINMUX;
      ctrl_reg     = CTRL;

      case (curr_state)
      ST_IDLE:
         begin
            if (pin ^ in_prev0)                              // any edge: the flat starts again
            begin
               count1_load = 1'b1;
               next_state  = ST_IDLE;
            end
            else if (count1_term && pin && !tx_busy) // a high flat of 1.2 bits: a command sync's first half
               next_state  = ST_FLATC;
         end

      ST_FLATC:
         begin
            if (pin ^ in_prev0)                              // the falling middle edge: the word starts
            begin
               count1_load = 1'b1;
               count2_inc  = 1'b1;
               count2_dec  = 1'b1;                 // inc + dec = clear count2
               pin_out3    = 1'b1;
               count3_cmd0 = 1'b1;                 // 11: limit <= K2 (= 5), count3 <= 0
               ksel1       = 1'b1;
               latch       = 1'b1;                 // parity <= 0 (cond_out[1] = 0)
               next_state  = ST_WAITD;             // (no comm load here: OUT_K_SEL1 would select K2)
            end
         end

      ST_WAITD:
         begin
            if (pin ^ in_prev0)                              // the sync's second half has no edges
               next_state  = ST_IDLE;
            else if (count1_term)
            begin
               comm_load   = 1'b1;                 // comm <= K0 = 0 (and its shift count)
               next_state  = ST_GO;
            end
         end

      ST_GO:                                       // timer 2 restarts on entry
         begin
            if (count3_cmp)                        // data phase: no address check
               next_state  = ST_BITW;
            else
               next_state  = ST_BITC;
         end

      ST_BITC:
         begin
            if (!pin)                              // the bit: second-half level inverted
               cond_out[0] = 1'b1;
            if (!(parity ^ pin))                   // parity ^ bit
               cond_out[1] = 1'b1;
            if (tick)
            begin
               shift       = 1'b1;
               latch       = 1'b1;
               count2_inc  = 1'b1;
               count3_cmd0 = 1'b1;                 // 01: count3 + 1
               next_state  = ST_CHKC;
            end
            else if (!tick)                        // an explicit stay: entered through INC, the
               next_state  = ST_BITC;                  // default would loop back to the INC-ing state
         end

      ST_CHKC:
         begin
            if (!count3_cmp)                       // fewer than five bits yet
               next_state  = ST_BITC;
            else if (!addr_match)                  // another RT's command
               next_state  = ST_IDLE;
            else
               next_state  = ST_BITW;
         end

      ST_BITW:
         begin
            if (!pin)                              // the bit: second-half level inverted
               cond_out[0] = 1'b1;
            if (!(parity ^ pin))                   // parity ^ bit
               cond_out[1] = 1'b1;
            if (tick)
            begin
               shift       = 1'b1;
               latch       = 1'b1;
               count2_inc  = 1'b1;
               next_state  = ST_CHKW;
            end
            else if (!tick)                        // an explicit stay: entered through INC, the
               next_state  = ST_BITW;                  // default would loop back to the INC-ing state
         end

      ST_CHKW:
         begin
            if (!count2_cmp && shift_term)         // eight bits: a byte
            begin
               fifo_push   = 1'b1;
               comm_load   = 1'b1;                 // comm <= 0 (and its count)
               next_state  = ST_BITW;
            end
            else if (!count2_cmp)
               next_state  = ST_BITW;
            else                                   // 17 bits: the parity bit was the last
               next_state  = ST_PCHK;
         end

      ST_PCHK:
         begin
            if (parity)                            // odd parity: the XOR of all 17 bits is 1
            begin
               count1_load = 1'b1;                 // the flat timer from here
               next_state  = ST_HUNTD;
            end
            else
               next_state  = ST_ERR;
         end

      ST_HUNTD:
         begin
            if (pin ^ in_prev0)
            begin
               count1_load = 1'b1;
               next_state  = ST_HUNTD;
            end
            else if (count1_term)                  // a flat of 1.2 bits: a data sync's first half?
            begin
               count1_load = 1'b1;
               next_state  = ST_FLATD;
            end
         end

      ST_FLATD:
         begin
            if (pin ^ in_prev0)                              // its middle edge: a data word
            begin
               count1_load = 1'b1;
               count2_inc  = 1'b1;
               count2_dec  = 1'b1;
               latch       = 1'b1;                 // parity <= 0
               sema_set    = 1'b1;                 // tell the TX shard: data were received
               next_state  = ST_WAITD;
            end
            else if (count1_term)                  // 2.4 bits of silence: the message is over
               next_state  = ST_END;
         end

      ST_END:
         begin
            pin_out1    = 1'b1;                    // the TX shard responds
            host_irq    = 1'b1;
            next_state  = ST_IDLE;
         end

      ST_ERR:
         begin
            pin_out2    = 1'b1;                    // parity error
            host_irq    = 1'b1;
            next_state  = ST_IDLE;
         end

      default:
         next_state = ST_IDLE;
      endcase
   end
endmodule
