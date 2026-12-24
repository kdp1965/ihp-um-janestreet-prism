// =======================================================
// PRISM counter paths Chroma (unit test of the 2026-12-23 counter additions)
//
// Exercises the four data paths added for arithmetic chromas, all in the
// CRC register's counter mode (CFG3[10]):
//
//   count1 <= comm            CFG0[4]: OUT_COUNT1_CLEAR_LOAD loads count1 from
//                             comm, zero-extended, or shifted in as the low
//                             byte with OUT_K_SEL0 (two loads = 16 bits)
//   count += / -= count1      OUT_CRC_CLEAR with OUT_CRC_UPDATE / OUT_LOAD_CRC
//   comm <= count byte        OUT_LOAD_CRC with OUT_CRC_UPDATE, the byte by
//                             {OUT_K_SEL1, OUT_K_SEL0}; pushed into FIFO A
//   comm <= step ROM byte     CFG0[3]: OUT_COMM_LOAD with OUT_K_SEL1 reads the
//                             IMA step table at count2 (OUT_K_SEL0 = high byte)
//
// One round per host_in[0] toggle (unfractured, FIFO B TX, FIFO A RX):
//   pop B -> comm, count1 <= comm; pop B -> comm, count1 <= {count1, comm};
//   count += count1 (host_in[1] = 0) or -= count1 (1);
//   push the four bytes of the count; push ROM[count2] low, high; count2 + 1
// uo_out[1] = crc_ok (count >= CRC_EXPECTED, or the carry with CFG0[5]).
//
// Host: CFG3 = CFG3_CNT_EN, CFG1 in_prev1 <- host_in[0] (source 8), shard 1
// CFG0 fifo_dir TX; push two bytes at 0x1A0 (high first), toggle host_in[0],
// read six bytes at 0x120.  CFG0[5] (acc8) is the host's to set after the load.
// =======================================================
module chroma_cnt_paths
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
   localparam [2:0]  PIN_OUT0  = 3'd0, PIN_OUT1 = 3'd1, PIN_OUT2 = 3'd2, PIN_OUT3 = 3'd3;
   localparam [2:0]  PIN_COND0 = 3'd4, PIN_COND1 = 3'd5, PIN_SHIFT = 3'd6, PIN_OFF = 3'd7;
   localparam [2:0]  UO1_SRC  = PIN_COND0;      // crc_ok
   localparam [2:0]  UO2_SRC  = PIN_OFF;
   localparam [2:0]  UO3_SRC  = PIN_OFF;
   localparam [2:0]  UO4_SRC  = PIN_OFF;
   localparam [2:0]  UO5_SRC  = PIN_OFF;
   localparam [2:0]  UO6_SRC  = PIN_OFF;
   localparam [2:0]  UO7_SRC  = PIN_OFF;
   localparam [20:0] PINMUX    = {UO7_SRC, UO6_SRC, UO5_SRC, UO4_SRC, UO3_SRC, UO2_SRC, UO1_SRC};

   localparam [31:0] CFG0      = (32'h1 << 3) | (32'h1 << 4);   // comm_rom, count1_comm; FIFO A RX

   // =======================================================
   // States
   // =======================================================
   localparam [4:0]  STATE_IDLE    = 5'd0;
   localparam [4:0]  STATE_POP_HI  = 5'd1;
   localparam [4:0]  STATE_LD_HI   = 5'd2;
   localparam [4:0]  STATE_POP_LO  = 5'd3;
   localparam [4:0]  STATE_LD_LO   = 5'd4;
   localparam [4:0]  STATE_OP      = 5'd5;
   localparam [4:0]  STATE_EMIT0   = 5'd6;
   localparam [4:0]  STATE_PUSH0   = 5'd7;
   localparam [4:0]  STATE_GAP0    = 5'd8;
   localparam [4:0]  STATE_EMIT1   = 5'd9;
   localparam [4:0]  STATE_PUSH1   = 5'd10;
   localparam [4:0]  STATE_GAP1    = 5'd11;
   localparam [4:0]  STATE_EMIT2   = 5'd12;
   localparam [4:0]  STATE_PUSH2   = 5'd13;
   localparam [4:0]  STATE_GAP2    = 5'd14;
   localparam [4:0]  STATE_EMIT3   = 5'd15;
   localparam [4:0]  STATE_PUSH3   = 5'd16;
   localparam [4:0]  STATE_GAP3    = 5'd17;
   localparam [4:0]  STATE_ROMLO   = 5'd18;
   localparam [4:0]  STATE_PUSHR0  = 5'd19;
   localparam [4:0]  STATE_GAPR0   = 5'd20;
   localparam [4:0]  STATE_ROMHI   = 5'd21;
   localparam [4:0]  STATE_PUSHR1  = 5'd22;
   localparam [4:0]  STATE_INC     = 5'd23;

   reg   [4:0]    curr_state, next_state;

   // =======================================================
   // Inputs
   // =======================================================
   wire           host0    = in_data[8];
   wire           host1    = in_data[9];
   wire           in_prev1 = in_data[17];
   wire           cnt_ge   = in_data[22];    // crc_ok: count >= compare, or the acc8 carry

   // =======================================================
   // Outputs
   // =======================================================
   reg            fifo_op;        // OUT_FIFO_WR_RD
   reg            count1_load;    // OUT_COUNT1_CLEAR_LOAD
   reg            count2_inc;     // OUT_COUNT2_INC
   reg            crc_clear;      // OUT_CRC_CLEAR
   reg            crc_update;     // OUT_CRC_UPDATE
   reg            push_pop;       // OUT_FIFO_PUSH_POP (1 = FIFO B)
   reg            comm_load;      // OUT_COMM_LOAD
   reg            load_crc;       // OUT_LOAD_CRC
   reg            k_sel0;         // OUT_K_SEL0
   reg            k_sel1;         // OUT_K_SEL1

   assign out_data[5]          = fifo_op;
   assign out_data[7]          = count1_load;
   assign out_data[9]          = count2_inc;
   assign out_data[12]         = crc_clear;
   assign out_data[13]         = crc_update;
   assign out_data[15]         = push_pop;
   assign out_data[16]         = comm_load;
   assign out_data[17]         = load_crc;
   assign out_data[18]         = k_sel0;
   assign out_data[20]         = k_sel1;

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

      fifo_op        = 1'b0;
      count1_load    = 1'b0;
      count2_inc     = 1'b0;
      crc_clear      = 1'b0;
      crc_update     = 1'b0;
      push_pop       = 1'b0;
      comm_load      = 1'b0;
      load_crc       = 1'b0;
      k_sel0         = 1'b0;
      k_sel1         = 1'b0;
      cond_out[0]    = 1'b0;
      if (cnt_ge)
         cond_out[0] = 1'b1;           // uo_out[1] = crc_ok in every state
      cond_out[1]    = 1'b0;
      pinmux_reg     = PINMUX;
      ctrl_reg       = CFG0;

      case (curr_state)
      STATE_IDLE:
         begin
            if (host0 ^ in_prev1)
               next_state = STATE_POP_HI;
         end

      STATE_POP_HI:
         begin
            fifo_op     = 1'b1;              // pop B into comm
            push_pop    = 1'b1;
            next_state  = STATE_LD_HI;
         end

      STATE_LD_HI:
         begin
            count1_load = 1'b1;              // count1 <= comm
            next_state  = STATE_POP_LO;
         end

      STATE_POP_LO:
         begin
            fifo_op     = 1'b1;
            push_pop    = 1'b1;
            next_state  = STATE_LD_LO;
         end

      STATE_LD_LO:
         begin
            count1_load = 1'b1;              // count1 <= {count1, comm}
            k_sel0      = 1'b1;
            next_state  = STATE_OP;
         end

      STATE_OP:
         begin
            crc_clear   = 1'b1;              // count += count1 / -= count1
            if (host1)
               load_crc   = 1'b1;
            else
               crc_update = 1'b1;
            next_state  = STATE_EMIT0;
         end

      STATE_EMIT0:
         begin
            load_crc    = 1'b1;              // comm <= count[7:0]
            crc_update  = 1'b1;
            next_state  = STATE_PUSH0;
         end

      STATE_PUSH0:
         begin
            fifo_op     = 1'b1;              // push comm into A
            next_state  = STATE_GAP0;
         end

      STATE_GAP0:
         next_state = STATE_EMIT1;

      STATE_EMIT1:
         begin
            load_crc    = 1'b1;              // comm <= count[15:8]
            crc_update  = 1'b1;
            k_sel0      = 1'b1;
            next_state  = STATE_PUSH1;
         end

      STATE_PUSH1:
         begin
            fifo_op     = 1'b1;
            next_state  = STATE_GAP1;
         end

      STATE_GAP1:
         next_state = STATE_EMIT2;

      STATE_EMIT2:
         begin
            load_crc    = 1'b1;              // comm <= count[23:16]
            crc_update  = 1'b1;
            k_sel1      = 1'b1;
            next_state  = STATE_PUSH2;
         end

      STATE_PUSH2:
         begin
            fifo_op     = 1'b1;
            next_state  = STATE_GAP2;
         end

      STATE_GAP2:
         next_state = STATE_EMIT3;

      STATE_EMIT3:
         begin
            load_crc    = 1'b1;              // comm <= count[31:24]
            crc_update  = 1'b1;
            k_sel1      = 1'b1;
            k_sel0      = 1'b1;
            next_state  = STATE_PUSH3;
         end

      STATE_PUSH3:
         begin
            fifo_op     = 1'b1;
            next_state  = STATE_GAP3;
         end

      STATE_GAP3:
         next_state = STATE_ROMLO;

      STATE_ROMLO:
         begin
            comm_load   = 1'b1;              // comm <= ROM[count2][7:0]
            k_sel1      = 1'b1;
            next_state  = STATE_PUSHR0;
         end

      STATE_PUSHR0:
         begin
            fifo_op     = 1'b1;
            next_state  = STATE_GAPR0;
         end

      STATE_GAPR0:
         next_state = STATE_ROMHI;

      STATE_ROMHI:
         begin
            comm_load   = 1'b1;              // comm <= ROM[count2][14:8]
            k_sel1      = 1'b1;
            k_sel0      = 1'b1;
            next_state  = STATE_PUSHR1;
         end

      STATE_PUSHR1:
         begin
            fifo_op     = 1'b1;
            next_state  = STATE_INC;
         end

      STATE_INC:
         begin
            count2_inc  = 1'b1;
            next_state  = STATE_IDLE;
         end

      default:
         next_state = STATE_IDLE;
      endcase
   end

endmodule
