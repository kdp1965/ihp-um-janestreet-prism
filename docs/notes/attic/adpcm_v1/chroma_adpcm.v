// =======================================================
// PRISM IMA ADPCM decoder Chroma (counting arithmetic, 2026-12-23)
//
// Decodes one IMA ADPCM nibble per sample into a 16-bit PCM value with
// no adder in the engine: every addition is a count.  Per sample
//
//   step  = table[index]                       (the host: PRELOAD = step)
//   diff  = step >> 3
//         + (n & 4 ? step      : 0)
//         + (n & 2 ? step >> 1 : 0)
//         + (n & 1 ? step >> 2 : 0)
//   pred += n & 8 ? -diff : +diff, clamped to -32768 .. 32767
//   index += {-1, -1, -1, -1, 2, 4, 6, 8}[n & 7], clamped to 0 .. 88
//
// Registers (all existing datapath, no RTL change):
//   predictor  the CRC register in counter mode (CFG3[10]), offset binary
//              pred + 32768 (0 .. 65535); OUT_CRC_UPDATE + 1, OUT_LOAD_CRC - 1.
//              CRC_EXPECTED = 0x10000: input 22 (count >= 0x10000) rises on
//              65536 (ran over the top) and on 0xFFFFFFFF (wrapped below 0),
//              so one compare catches both clamps; FIX puts the value back
//              by one step (65535 or 0).
//   count1     the term counter and the wide shifter (CFG0 shift_wide, LSB
//              first, cond_out[0] = 0 shifted in): OUT_COUNT1_CLEAR_LOAD
//              loads it with PRELOAD = step, each OUT_SHIFT halves it, and
//              the ADD states count it down to 0 while stepping the
//              predictor once per clock: pred += step >> k takes step >> k
//              clocks.  The four terms are four loads (counting destroys
//              the value), in the order >> 3, x 1, >> 1, >> 2.
//   count2     the step index 0 .. 88: OUT_COUNT2_DEC once (if count2 >= 1:
//              COMPARE = 1, input 11), or OUT_COUNT2_INC 2 / 4 / 6 / 8 times
//              in a chain that stops at count2 == comm (input 15) with comm
//              loaded from K0 = 88 (CFG0 comm_load_k) once the nibble is done.
//   comm       the nibble, popped from FIFO A (TX mode, the host pushes one
//              byte per sample); CFG2 = 0x8765 puts comm[3:0] on inputs 19:16.
//
// Host per sample: PRELOAD = step_table[COUNT2]; push the nibble; on the
// interrupt read CRC (+0x2C) - 32768 = the PCM sample.  Clocks per sample
// = diff + about 20 + the index moves, so the decoder keeps up with 8 kHz
// at 60 MHz while the per-sample movement stays under ~7400 LSB.
//
//   IDLE: !fifo_empty: pop, count1 <= PRELOAD      -> S3A
//   S3A, S3B, S3C: shift (step >> 3)               -> ADD3
//   (a state that stays, ADDk, must be entered by a jump: entered by the
//   INC default it falls back to the state before it every clock)
//   ADDk: sign & !term & !ge: pred - 1, count1 - 1  (stay)
//         term | ge                                -> CHKk
//         else:        pred + 1, count1 - 1         (stay)
//   CHK3: ge -> FIX; n2 -> load, ADD0 (x 1); else  -> CHK0
//   CHK0: ge -> FIX; !n1 -> CHK1; else load        -> S1A  (>> 1)
//   CHK1: ge -> FIX; !n0 -> IDXD; else load        -> S2A  (>> 2)
//   CHK2: ge -> FIX; else                          -> IDXD
//   FIX:  sign: pred + 1 else pred - 1              -> IDXD
//   IDXD: !n2 -> DEC1; !n1 -> IDXLO; else          -> IDXHI
//   IDXHI: comm <= 88; n0 -> INC8 else INC6
//   IDXLO: comm <= 88; n0 -> INC4 else INC2
//   DEC1: count2 >= 1: count2 - 1                  -> DONE
//   INC8 .. INC1: count2 == comm -> DONE; else count2 + 1 -> next
//   DONE: host interrupt                           -> IDLE
// =======================================================
module chroma_adpcm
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

   // No pins are driven
   localparam [2:0]  PIN_OFF   = 3'd7;
   localparam [20:0] PINMUX    = {PIN_OFF, PIN_OFF, PIN_OFF, PIN_OFF, PIN_OFF, PIN_OFF, PIN_OFF};

   // CFG0: shift_en (8), LSB first (9), the wide shifter = count1 (10),
   // 32-bit count1 (11), FIFO TX (23: OUT_FIFO_WR_RD pops into comm),
   // shifter input = cond_out[0] (28, always 0 here), comm loads K[] (30)
   localparam [31:0] CTRL      = 32'h5080_0F00;

   // =======================================================
   // States (the INC successors are numbered in sequence)
   // =======================================================
   localparam [4:0]  STATE_IDLE  = 5'd0;
   localparam [4:0]  STATE_S3A   = 5'd1;
   localparam [4:0]  STATE_S3B   = 5'd2;
   localparam [4:0]  STATE_S3C   = 5'd3;
   localparam [4:0]  STATE_ADD3  = 5'd4;
   localparam [4:0]  STATE_CHK3  = 5'd5;
   localparam [4:0]  STATE_CHK0  = 5'd6;
   localparam [4:0]  STATE_S1A   = 5'd7;
   localparam [4:0]  STATE_ADD1  = 5'd8;
   localparam [4:0]  STATE_CHK1  = 5'd9;
   localparam [4:0]  STATE_S2A   = 5'd10;
   localparam [4:0]  STATE_S2B   = 5'd11;
   localparam [4:0]  STATE_ADD2  = 5'd12;
   localparam [4:0]  STATE_CHK2  = 5'd13;
   localparam [4:0]  STATE_IDXD  = 5'd14;
   localparam [4:0]  STATE_IDXHI = 5'd15;
   localparam [4:0]  STATE_IDXLO = 5'd16;
   localparam [4:0]  STATE_DEC1  = 5'd17;
   localparam [4:0]  STATE_FIX   = 5'd18;
   localparam [4:0]  STATE_ADD0  = 5'd19;   // entered by a jump only (a staying state must be)
   localparam [4:0]  STATE_INC8  = 5'd20;
   localparam [4:0]  STATE_INC7  = 5'd21;
   localparam [4:0]  STATE_INC6  = 5'd22;
   localparam [4:0]  STATE_INC5  = 5'd23;
   localparam [4:0]  STATE_INC4  = 5'd24;
   localparam [4:0]  STATE_INC3  = 5'd25;
   localparam [4:0]  STATE_INC2  = 5'd26;
   localparam [4:0]  STATE_INC1  = 5'd27;
   localparam [4:0]  STATE_DONE  = 5'd28;

   reg   [4:0]    curr_state, next_state;

   // =======================================================
   // Inputs
   // =======================================================
   wire           count1_zero;    // count1 == 0 (counting down)
   wire           count2_ge1;     // count2 >= COMPARE (= 1)
   wire           count2_eq;      // count2 == comm (= 88)
   wire           n0, n1, n2;     // nibble bits, slots 16-18 = comm[2:0]
   wire           sign;           // nibble bit 3, slot 19 = comm[3]
   wire           fifo_empty;
   wire           pred_ge;        // crc_ok: predictor count >= 0x10000 (either clamp)

   assign count1_zero          = in_data[10];
   assign count2_ge1           = in_data[11];
   assign count2_eq            = in_data[15];
   assign n0                   = in_data[16];
   assign n1                   = in_data[17];
   assign n2                   = in_data[18];
   assign sign                 = in_data[19];
   assign fifo_empty           = in_data[20];
   assign pred_ge              = in_data[22];

   // =======================================================
   // Outputs
   // =======================================================
   reg            fifo_op;        // OUT_FIFO_WR_RD: pop the nibble into comm
   reg            count1_dec;     // OUT_COUNT1_INC_DEC
   reg            count1_load;    // OUT_COUNT1_CLEAR_LOAD: count1 <= PRELOAD (the step)
   reg            shift;          // OUT_SHIFT: count1 >>= 1
   reg            count2_inc;     // OUT_COUNT2_INC
   reg            count2_dec;     // OUT_COUNT2_DEC
   reg            pred_inc;       // OUT_CRC_UPDATE: predictor + 1
   reg            host_irq;       // OUT_HOST_INTERRUPT
   reg            comm_load;      // OUT_COMM_LOAD: comm <= K0 (88)
   reg            pred_dec;       // OUT_LOAD_CRC: predictor - 1

   assign out_data[5]          = fifo_op;
   assign out_data[6]          = count1_dec;
   assign out_data[7]          = count1_load;
   assign out_data[8]          = shift;
   assign out_data[9]          = count2_inc;
   assign out_data[10]         = count2_dec;
   assign out_data[13]         = pred_inc;
   assign out_data[14]         = host_irq;
   assign out_data[16]         = comm_load;
   assign out_data[17]         = pred_dec;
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

      fifo_op        = 1'b0;
      count1_dec     = 1'b0;
      count1_load    = 1'b0;
      shift          = 1'b0;
      count2_inc     = 1'b0;
      count2_dec     = 1'b0;
      pred_inc       = 1'b0;
      host_irq       = 1'b0;
      comm_load      = 1'b0;
      pred_dec       = 1'b0;
      cond_out[0]    = 1'b0;           // also the wide shifter's input: zeros
      cond_out[1]    = 1'b0;
      pinmux_reg     = PINMUX;
      ctrl_reg       = CTRL;

      case (curr_state)
      STATE_IDLE:                      // a nibble is waiting: take it, count1 <= step
         begin
            if (!fifo_empty)
            begin
               fifo_op     = 1'b1;
               count1_load = 1'b1;
               next_state  = STATE_S3A;
            end
         end

      // ---- term step >> 3 (always) ----
      STATE_S3A:
         begin
            shift      = 1'b1;
            next_state = STATE_S3B;
         end
      STATE_S3B:
         begin
            shift      = 1'b1;
            next_state = STATE_S3C;
         end
      STATE_S3C:
         begin
            shift      = 1'b1;
            next_state = STATE_ADD3;
         end
      STATE_ADD3:
         begin
            if (sign & !count1_zero & !pred_ge)
            begin
               pred_dec   = 1'b1;
               count1_dec = 1'b1;
               next_state = STATE_ADD3;
            end
            else if (count1_zero | pred_ge)
               next_state = STATE_CHK3;
            else
            begin
               pred_inc   = 1'b1;
               count1_dec = 1'b1;
            end
         end
      STATE_CHK3:
         begin
            if (pred_ge)
               next_state = STATE_FIX;
            else if (n2)
            begin
               count1_load = 1'b1;
               next_state  = STATE_ADD0;     // a jump: ADD0 stays, so it is never entered by INC
            end
            else
               next_state  = STATE_CHK0;     // no x 1 term: decide the next
         end

      STATE_CHK0:
         begin
            if (pred_ge)
               next_state = STATE_FIX;
            else if (!n1)
               next_state  = STATE_CHK1;     // no >> 1 term: decide the next
            else
            begin
               count1_load = 1'b1;
               next_state  = STATE_S1A;
            end
         end

      // ---- term step >> 1 (n & 2) ----
      STATE_S1A:
         begin
            shift      = 1'b1;
            next_state = STATE_ADD1;
         end
      STATE_ADD1:
         begin
            if (sign & !count1_zero & !pred_ge)
            begin
               pred_dec   = 1'b1;
               count1_dec = 1'b1;
               next_state = STATE_ADD1;
            end
            else if (count1_zero | pred_ge)
               next_state = STATE_CHK1;
            else
            begin
               pred_inc   = 1'b1;
               count1_dec = 1'b1;
            end
         end
      STATE_CHK1:
         begin
            if (pred_ge)
               next_state = STATE_FIX;
            else if (!n0)
               next_state = STATE_IDXD;
            else
            begin
               count1_load = 1'b1;
               next_state  = STATE_S2A;
            end
         end

      // ---- term step >> 2 (n & 1) ----
      STATE_S2A:
         begin
            shift      = 1'b1;
            next_state = STATE_S2B;
         end
      STATE_S2B:
         begin
            shift      = 1'b1;
            next_state = STATE_ADD2;
         end
      STATE_ADD2:
         begin
            if (sign & !count1_zero & !pred_ge)
            begin
               pred_dec   = 1'b1;
               count1_dec = 1'b1;
               next_state = STATE_ADD2;
            end
            else if (count1_zero | pred_ge)
               next_state = STATE_CHK2;
            else
            begin
               pred_inc   = 1'b1;
               count1_dec = 1'b1;
            end
         end
      STATE_CHK2:
         begin
            if (pred_ge)
               next_state = STATE_FIX;
            else
               next_state = STATE_IDXD;
         end

      // ---- index update ----
      STATE_IDXD:
         begin
            if (!n2)
               next_state = STATE_DEC1;
            else if (!n1)
               next_state = STATE_IDXLO;
            else
               next_state = STATE_IDXHI;
         end
      STATE_IDXHI:                     // + 8 or + 6; comm <= 88 for the stop
         begin
            if (n0)
            begin
               comm_load  = 1'b1;
               next_state = STATE_INC8;
            end
            else
            begin
               comm_load  = 1'b1;
               next_state = STATE_INC6;
            end
         end
      STATE_IDXLO:                     // + 4 or + 2
         begin
            if (n0)
            begin
               comm_load  = 1'b1;
               next_state = STATE_INC4;
            end
            else
            begin
               comm_load  = 1'b1;
               next_state = STATE_INC2;
            end
         end
      STATE_DEC1:                      // - 1, not below 0
         begin
            if (count2_ge1)
            begin
               count2_dec = 1'b1;
               next_state = STATE_DONE;
            end
            else
               next_state = STATE_DONE;
         end
      STATE_FIX:                       // clamp: back by one to 65535 / 0
         begin
            if (sign)
            begin
               pred_inc   = 1'b1;
               next_state = STATE_IDXD;
            end
            else
            begin
               pred_dec   = 1'b1;
               next_state = STATE_IDXD;
            end
         end
      // ---- term step (n & 4) ----
      STATE_ADD0:
         begin
            if (sign & !count1_zero & !pred_ge)
            begin
               pred_dec   = 1'b1;
               count1_dec = 1'b1;
               next_state = STATE_ADD0;
            end
            else if (count1_zero | pred_ge)
               next_state = STATE_CHK0;
            else
            begin
               pred_inc   = 1'b1;
               count1_dec = 1'b1;
            end
         end
      STATE_INC8:
         begin
            if (count2_eq)
               next_state = STATE_DONE;
            else
            begin
               count2_inc = 1'b1;
               next_state = STATE_INC7;
            end
         end
      STATE_INC7:
         begin
            if (count2_eq)
               next_state = STATE_DONE;
            else
            begin
               count2_inc = 1'b1;
               next_state = STATE_INC6;
            end
         end
      STATE_INC6:
         begin
            if (count2_eq)
               next_state = STATE_DONE;
            else
            begin
               count2_inc = 1'b1;
               next_state = STATE_INC5;
            end
         end
      STATE_INC5:
         begin
            if (count2_eq)
               next_state = STATE_DONE;
            else
            begin
               count2_inc = 1'b1;
               next_state = STATE_INC4;
            end
         end
      STATE_INC4:
         begin
            if (count2_eq)
               next_state = STATE_DONE;
            else
            begin
               count2_inc = 1'b1;
               next_state = STATE_INC3;
            end
         end
      STATE_INC3:
         begin
            if (count2_eq)
               next_state = STATE_DONE;
            else
            begin
               count2_inc = 1'b1;
               next_state = STATE_INC2;
            end
         end
      STATE_INC2:
         begin
            if (count2_eq)
               next_state = STATE_DONE;
            else
            begin
               count2_inc = 1'b1;
               next_state = STATE_INC1;
            end
         end
      STATE_INC1:
         begin
            if (count2_eq)
               next_state = STATE_DONE;
            else
            begin
               count2_inc = 1'b1;
               next_state = STATE_DONE;
            end
         end

      STATE_DONE:                      // the sample is in the CRC register
         begin
            host_irq   = 1'b1;
            next_state = STATE_IDLE;
         end

      default:
         next_state = STATE_IDLE;
      endcase
   end

endmodule
