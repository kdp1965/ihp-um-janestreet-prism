// =======================================================
// PRISM MIL-STD-1553B Remote Terminal, transmit half (v1, 2026-12-23: 13 states)
//
// Shard 1 of a fractured pair with chroma_m1553_rx.  When the RX shard
// pulses its pin_out[1] (our input 26: a valid message for us has ended),
// this shard waits the response delay (count1 from PRELOAD, ~1.5 bits),
// then sends the status word staged by the host in FIFO B (two bytes, MSB
// first: RT address, message error, ..., terminal flag) with a command /
// status sync, and - when the RX shard's semaphore is clear, i.e. no data
// words came with the command (RT-to-BC) - the data words that follow in
// FIFO B, each with a data sync, until FIFO B is empty.  The semaphore
// set by received data words (BC-to-RT) is cleared after the status word.
//
//   timer 2  the half-bit clock: PRELOAD2 = half a bit, restarted on entry
//            to SYNCH so the sync starts on its grid; count2 counts its
//            ticks through the 1.5-bit sync halves (COMPARE = 2)
//   comm     pops from FIFO B, shifts MSB first (shift_data = comm[7]);
//            shift_term after 8 shifts = pop the next byte
//   count3   limit K2 = 15: after 15 shifts the 16th bit is on the pin and
//            stays in the shifter, so the parity bit is parity ^ shift_data
//   latch    cond_out[1] = parity ^ bit at every bit (CFG0[29]): the odd
//            parity bit is the complement of latched_in[1]
//   TXD      cond_out[0] on uo_out[1]: a 1 is high then low (bus polarity)
//   TXEN     pin_out[2] on uo_out[2], high from the sync to the parity bit;
//            also the RX shard's input 27 (ignore our own transmission)
//
//   PRISM_SIGNAL    TT Pin        Function
//   ============    ===========   ======================
//   cond_out[0]     uo_out[1]     TXD (transceiver transmit data)
//   pin_out[2]      uo_out[2]     TXEN (transmitter enable)
//
// Host set-up (shard 1): COMPARE = 2; CONST K2 = 15; PRELOAD = response
// delay - 1; PRELOAD2 = (half bit - 1) | T2_RELOAD | T2_STATE(2); the
// status word's two bytes in FIFO B before the command arrives (refresh
// after every message), plus the data words of a transmit command.
// =======================================================
module chroma_m1553_tx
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
   localparam [0:0]  FIFO_SRAM      = 1'd0;
   localparam [0:0]  COMM_LOAD_K    = 1'd0;
   localparam [0:0]  FLAG_LATCH     = 1'd1;  // OUT_LATCH stores {cond_out[1:0]} in latched_in: the parity
   localparam [0:0]  SHIFT_IN_COND  = 1'd0;
   localparam [0:0]  CRC_SRC_OUT    = 1'd0;
   localparam [0:0]  CRC_XOR_OUT    = 1'd0;
   localparam [0:0]  CRC_INIT_ONES  = 1'd0;
   localparam [0:0]  SEMA_SET_WINS  = 1'd0;
   localparam [0:0]  FIFO_DIR_TX    = 1'd1;  // TX: the FSM pops
   localparam [0:0]  CRC_REFLECT    = 1'd0;
   localparam [1:0]  CRC_MODE       = 2'd0;
   localparam [1:0]  IN_SYNC_SEL    = 2'd0;
   localparam [0:0]  COMM_LOAD_ONE  = 1'd0;  // comm count 0 at a pop: shift_term after 8 shifts
   localparam [0:0]  SHIFT_LOAD_ONE = 1'd0;
   localparam [0:0]  WRAP_PRELOAD   = 1'd0;
   localparam [0:0]  COUNT_UP       = 1'd0;  // count1 counts down: the response delay
   localparam [0:0]  LATCH2         = 1'd1;  // OUT_LATCH enabled
   localparam [0:0]  COUNT3_EN      = 1'd1;  // pin_out[3] is count3's second command bit
   localparam [0:0]  COUNT32        = 1'd0;
   localparam [0:0]  SHIFT_24_EN    = 1'd0;
   localparam [0:0]  SHIFT_DIR      = 1'd0;  // MSB first: shift_data = comm[7]
   localparam [0:0]  SHIFT_EN       = 1'd1;
   localparam [0:0]  LATCH_IN_OUT   = 1'd0;
   localparam [0:0]  CLR_NOT_LOAD   = 1'd0;  // OUT_COUNT1_CLEAR_LOAD loads PRELOAD
   localparam [1:0]  SHIFT_IN_SEL   = 2'd0;
   localparam [31:0] CTRL           = {FIFO_SRAM, COMM_LOAD_K, FLAG_LATCH, SHIFT_IN_COND,
                                       CRC_SRC_OUT, CRC_XOR_OUT, CRC_INIT_ONES, SEMA_SET_WINS, FIFO_DIR_TX,
                                       CRC_REFLECT, CRC_MODE, IN_SYNC_SEL, COMM_LOAD_ONE, SHIFT_LOAD_ONE,
                                       WRAP_PRELOAD, COUNT_UP, LATCH2, COUNT3_EN, COUNT32, SHIFT_24_EN,
                                       SHIFT_DIR, SHIFT_EN, LATCH_IN_OUT, CLR_NOT_LOAD, 4'h0, SHIFT_IN_SEL};
   localparam [2:0]  PIN_OUT0  = 3'd0, PIN_OUT1 = 3'd1, PIN_OUT2 = 3'd2, PIN_OUT3 = 3'd3;
   localparam [2:0]  PIN_COND0 = 3'd4, PIN_COND1 = 3'd5, PIN_SHIFT = 3'd6, PIN_OFF = 3'd7;
   localparam [2:0]  UO1_SRC  = PIN_COND0;    // TXD
   localparam [2:0]  UO2_SRC  = PIN_OUT2;     // TXEN
   localparam [2:0]  UO3_SRC  = PIN_OFF;      // the RX shard's parity error pulse
   localparam [2:0]  UO4_SRC  = PIN_OFF;
   localparam [2:0]  UO5_SRC  = PIN_OFF;
   localparam [2:0]  UO6_SRC  = PIN_OFF;
   localparam [2:0]  UO7_SRC  = PIN_OFF;
   localparam [20:0] PINMUX    = {UO7_SRC, UO6_SRC, UO5_SRC, UO4_SRC, UO3_SRC, UO2_SRC, UO1_SRC};

   // =======================================================
   // States
   // =======================================================
   localparam [3:0]  ST_IDLE   = 4'd0;    // wait for the RX shard's "respond" pulse
   localparam [3:0]  ST_DLY    = 4'd1;    // the response delay (count1); pop the status word's first byte
   localparam [3:0]  ST_SYNCH  = 4'd2;    // status sync, 1.5 bits high (timer 2 restarts on entry)
   localparam [3:0]  ST_SYNCL  = 4'd3;    // 1.5 bits low
   localparam [3:0]  ST_BH1    = 4'd4;    // a data bit's first half: the bit
   localparam [3:0]  ST_BH2    = 4'd5;    // second half: its complement; at the tick shift and count
   localparam [3:0]  ST_BCHK   = 4'd6;    // after a shift: 8 bits = pop the next byte
   localparam [3:0]  ST_PH1    = 4'd7;    // parity bit, first half
   localparam [3:0]  ST_PH2    = 4'd8;    // second half
   localparam [3:0]  ST_NEXT   = 4'd9;    // another data word from FIFO B, or done
   localparam [3:0]  ST_DONE   = 4'd10;   // interrupt
   localparam [3:0]  ST_DSYNCL = 4'd11;   // data sync, 1.5 bits low
   localparam [3:0]  ST_DSYNCH = 4'd12;   // 1.5 bits high

   reg   [3:0]    curr_state, next_state;

   // =======================================================
   // Inputs
   // =======================================================
   wire shift_data  = in_data[7];    // comm[7]: the bit to send
   wire count1_term = in_data[10];   // response delay over
   wire count2_cmp  = in_data[11];   // count2 >= 2: the third half-bit tick of a sync half
   wire parity      = in_data[13];   // latched_in[1]: XOR of the data bits sent
   wire shift_term  = in_data[14];   // eight bits shifted since the pop
   wire fifo_empty  = in_data[20];   // FIFO B empty
   wire sema_in     = in_data[24];   // the RX shard received data words: status only
   wire respond     = in_data[26];   // the RX shard's pin_out[1]
   wire tick        = in_data[28];   // timer 2: half a bit
   wire count3_cmp  = in_data[29];   // count3 >= 15: the 16th bit is on the pin

   // =======================================================
   // Outputs
   // =======================================================
   reg pin_out2;               // TXEN
   reg pin_out3;               // count3 command bit 1
   reg latch;                  // OUT_LATCH
   reg fifo_pop;               // OUT_FIFO_WR_RD
   reg count1_dec;             // OUT_COUNT1_INC_DEC
   reg count1_load;            // OUT_COUNT1_CLEAR_LOAD
   reg shift;                  // OUT_SHIFT
   reg count2_inc;             // OUT_COUNT2_INC
   reg count2_dec;             // OUT_COUNT2_DEC
   reg count3_cmd0;            // OUT_COUNT3
   reg host_irq;               // OUT_HOST_INTERRUPT
   reg sema_clear;             // OUT_SEMA_CLEAR
   reg ksel1;                  // OUT_K_SEL1: the limit load takes K2

   assign out_data[2]  = pin_out2;
   assign out_data[3]  = pin_out3;
   assign out_data[4]  = latch;
   assign out_data[5]  = fifo_pop;
   assign out_data[6]  = count1_dec;
   assign out_data[7]  = count1_load;
   assign out_data[8]  = shift;
   assign out_data[9]  = count2_inc;
   assign out_data[10] = count2_dec;
   assign out_data[11] = count3_cmd0;
   assign out_data[14] = host_irq;
   assign out_data[15] = sema_clear;
   assign out_data[20] = ksel1;

   always @(posedge clk or negedge rst_n)
   begin
      if (~rst_n)
         curr_state <= 4'h0;
      else
         curr_state <= fsm_enable ? next_state : 4'h0;
   end

   always @*
   begin
      next_state   = curr_state;

      pin_out2     = 1'b1;      // TXEN in every state but IDLE / DLY / DONE
      pin_out3     = 1'b0;
      latch        = 1'b0;
      fifo_pop     = 1'b0;
      count1_dec   = 1'b1;
      count1_load  = 1'b0;
      shift        = 1'b0;
      count2_inc   = 1'b0;
      count2_dec   = 1'b0;
      count3_cmd0  = 1'b0;
      host_irq     = 1'b0;
      sema_clear   = 1'b0;
      ksel1        = 1'b0;
      cond_out[0]  = 1'b0;
      cond_out[1]  = 1'b0;
      pinmux_reg   = PINMUX;
      ctrl_reg     = CTRL;

      case (curr_state)
      ST_IDLE:
         begin
            pin_out2 = 1'b0;
            if (respond)
            begin
               count1_load = 1'b1;
               next_state  = ST_DLY;
            end
         end

      ST_DLY:
         begin
            pin_out2 = 1'b0;
            if (count1_term)
            begin
               fifo_pop    = 1'b1;                 // the status word's first byte
               next_state  = ST_SYNCH;
            end
         end

      ST_SYNCH:                                    // timer 2 restarts on entry
         begin
            cond_out[0] = 1'b1;
            if (tick && count2_cmp)
            begin
               count2_inc  = 1'b1;
               count2_dec  = 1'b1;                 // clear count2
               next_state  = ST_SYNCL;
            end
            else if (tick)
            begin
               count2_inc  = 1'b1;
               next_state  = ST_SYNCH;
            end
         end

      ST_SYNCL:
         begin
            if (tick && count2_cmp)
            begin
               count2_inc  = 1'b1;
               count2_dec  = 1'b1;
               pin_out3    = 1'b1;
               count3_cmd0 = 1'b1;                 // 11: limit <= K2 (15), count3 <= 0
               ksel1       = 1'b1;
               latch       = 1'b1;                 // parity <= 0
               next_state  = ST_BH1;
            end
            else if (tick)
            begin
               count2_inc  = 1'b1;
               next_state  = ST_SYNCL;
            end
         end

      ST_BH1:
         begin
            if (shift_data)
               cond_out[0] = 1'b1;
            if (tick)
               next_state  = ST_BH2;
         end

      ST_BH2:
         begin
            if (!shift_data)
               cond_out[0] = 1'b1;
            if (parity ^ shift_data)
               cond_out[1] = 1'b1;
            if (tick && count3_cmp)                // the 16th bit stays in the shifter: the parity
            begin                                  // bit is parity ^ shift_data, no stale flag
               next_state  = ST_PH1;
            end
            else if (tick)
            begin
               shift       = 1'b1;
               latch       = 1'b1;
               count3_cmd0 = 1'b1;                 // 01: count3 + 1
               next_state  = ST_BCHK;
            end
         end

      ST_BCHK:                                     // one clock; the pin already shows the next bit
         begin
            if (shift_data)
               cond_out[0] = 1'b1;
            if (shift_term)                        // a byte went out: the next one
            begin
               fifo_pop    = 1'b1;
               next_state  = ST_BH1;
            end
            else
               next_state  = ST_BH1;
         end

      ST_PH1:                                      // odd parity: the complement of the XOR of 16 bits
         begin
            if (!(parity ^ shift_data))
               cond_out[0] = 1'b1;
            if (tick)
               next_state  = ST_PH2;
            else if (!tick)                        // explicit stay
               next_state  = ST_PH1;
         end

      ST_PH2:
         begin
            if (parity ^ shift_data)
               cond_out[0] = 1'b1;
            if (tick)
               next_state  = ST_NEXT;
         end

      ST_NEXT:
         begin
            if (!sema_in && !fifo_empty)           // a transmit command: data words follow
            begin
               fifo_pop    = 1'b1;
               next_state  = ST_DSYNCL;
            end
            else if (sema_in)                      // data were received: status only
            begin
               sema_clear  = 1'b1;
               next_state  = ST_DONE;
            end
            else
               next_state  = ST_DONE;
         end

      ST_DONE:
         begin
            pin_out2    = 1'b0;
            host_irq    = 1'b1;
            next_state  = ST_IDLE;
         end

      ST_DSYNCL:
         begin
            if (tick && count2_cmp)
            begin
               count2_inc  = 1'b1;
               count2_dec  = 1'b1;
               next_state  = ST_DSYNCH;
            end
            else if (tick)
            begin
               count2_inc  = 1'b1;
               next_state  = ST_DSYNCL;
            end
         end

      ST_DSYNCH:
         begin
            cond_out[0] = 1'b1;
            if (tick && count2_cmp)
            begin
               count2_inc  = 1'b1;
               count2_dec  = 1'b1;
               pin_out3    = 1'b1;
               count3_cmd0 = 1'b1;                 // limit <= K2, count3 <= 0
               ksel1       = 1'b1;
               latch       = 1'b1;                 // parity <= 0
               next_state  = ST_BH1;
            end
            else if (tick)
            begin
               count2_inc  = 1'b1;
               next_state  = ST_DSYNCH;
            end
         end

      default:
         next_state = ST_IDLE;
      endcase
   end
endmodule
