// =======================================================
// PRISM IMA ADPCM decoder Chroma on the counter paths (2026-12-23)
//
// A self-contained IMA ADPCM decoder: nibbles in from FIFO B (TX mode, the
// host or the TX DMA fills it), one 16-bit PCM sample per nibble in the
// CRC register (counter mode), the host interrupt per sample.  Per sample
//
//   step  = ROM[index]                          (the step ROM at count2)
//   diff  = (n & 4 ? step : 0) + (n & 2 ? step >> 1 : 0)
//         + (n & 1 ? step >> 2 : 0) + step >> 3
//   pred += n & 8 ? -diff : +diff, clamped to -32768 .. 32767
//   index += {-1, -1, -1, -1, 2, 4, 6, 8}[n & 7], clamped to 0 .. 88
//
// Resources (the 2026-12-23 counter paths, no further RTL):
//   predictor  the CRC register in counter mode (CFG3[10]), offset binary
//              pred + 32768.  OUT_CRC_CLEAR with OUT_CRC_UPDATE adds count1,
//              with OUT_LOAD_CRC subtracts it, in one clock.  CRC_EXPECTED =
//              0x10000: input 22 rises when the sum ran past 65535 or wrapped
//              below 0, one compare for both clamps; FIX then presets 0 or
//              adds 0xFFFF (count1 built from K1 = 0xFF) to a preset 0.
//   count1     the step: comm <= ROM high byte (CFG0[3], OUT_COMM_LOAD with
//              OUT_K_SEL1 + OUT_K_SEL0), count1 <= comm (CFG0[4]) while comm
//              <= ROM low byte, count1 <= {count1, comm} (OUT_K_SEL0): three
//              clocks.  Halved by the wide shifter (OUT_SHIFT, LSB first,
//              cond_out[0] = 0 in) between the terms: x 1, >> 1, >> 2, >> 3.
//   count2     the step index 0 .. 88, moved as before: OUT_COUNT2_DEC once
//              if count2 >= COMPARE (= 1), or + 1 in a chain of eight states
//              entered at + 8 / + 6 / + 4 / + 2 that stops at count2 == comm,
//              comm <= K0 = 88 (CFG0[30]; OUT_K_SEL1 = 0 keeps the ROM out).
//   the nibble comm holds it for one clock after the pop; LATCH saves it in
//              the FSM flags before the ROM reads overwrite comm: flag2 <=
//              bit 3 (OUT_FLAG2 on the leg OUT_LATCH takes), latched_in[1:0]
//              <= {bit 2, bit 1} (cond_out[1:0], CFG0[29]) and count3's limit
//              <= bit 0 (the masked limit load, MASK3 = 0xFE), so input 29
//              (count3 >= limit) reads !bit 0.
//
// Host set-up: CFG3 = CFG3_CNT_EN, CRC_EXPECTED = 0x10000, CONST K0 = 88,
// K1 = 0xFF, COMPARE = 1, MASK3 = 0xFE, CFG2 = 0x876E (input 16 = flag2,
// 17-19 = comm[1..3]), shard 1's CFG0 = FIFO TX (optionally the SRAM FIFO),
// CRC = 32768 after the enable.  Then push nibbles (one per byte) into FIFO
// B; every interrupt marks a sample at CRC - 32768, the index at COUNT2.
// The export of the sample into comm / FIFO A is not available here: the
// export code loads count1 instead of comm while shift_wide is set, and
// the wide shifter is what halves the step.
//
//   IDLE   !B empty: pop B                                   -> LATCH
//   LATCH  latch flags, limit <= n & 1; sign: flag2 <= 1      -> ROMHI
//   ROMHI  comm <= ROM hi                                     -> LDHI
//   LDHI   count1 <= comm, comm <= ROM lo                     -> LDLO
//   LDLO   count1 <= {count1, comm}                           -> T0
//   T0     n2: pred +/- count1                                -> S1
//   S1     ge -> FIX; else count1 >>= 1                       -> T1
//   T1     n1: pred +/- count1                                -> S2
//   S2     ge -> FIX; else count1 >>= 1                       -> T2
//   T2     n0: pred +/- count1                                -> S3
//   S3     ge -> FIX; else count1 >>= 1                       -> T3
//   T3     pred +/- count1                                    -> CHK3
//   CHK3   ge -> FIX; else                                    -> IDXD
//   FIX    sign: preset 0 -> IDXD; else comm <= 0xFF          -> C1A
//   C1A    count1 <= comm, preset 0                           -> C1B
//   C1B    count1 <= {count1, comm} (0xFFFF)                  -> ADDFF
//   ADDFF  pred += count1                                     -> IDXD
//   IDXD   !n2 -> DEC1; !n1 -> IDXLO; else                    -> IDXHI
//   IDXHI  comm <= 88; n0 -> INC8 else INC6
//   IDXLO  comm <= 88; n0 -> INC4 else INC2
//   DEC1   count2 >= 1: count2 - 1                            -> DONE
//   INC8 .. INC1  count2 == comm -> DONE; else count2 + 1     -> next
//   DONE   host interrupt                                     -> IDLE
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

   // No pins are driven (pin_out[3] is count3's command bit, CFG0[12])
   localparam [2:0]  PIN_OFF   = 3'd7;
   localparam [20:0] PINMUX    = {PIN_OFF, PIN_OFF, PIN_OFF, PIN_OFF, PIN_OFF, PIN_OFF, PIN_OFF};

   // CFG0: comm_rom (3), count1_comm (4), shift_en (8), LSB first (9), the
   // wide shifter = count1 (10), 32-bit count1 (11), count3_en (12),
   // latch_en (13), shifter input = cond_out[0] (28), flag_latch (29),
   // comm loads K[] (30).  FIFO A unused (RX by default).
   localparam [31:0] CTRL      = 32'h7000_3F18;

   // =======================================================
   // States (INC successors numbered in sequence; IDLE is the only
   // state that stays and it is entered by a jump)
   // =======================================================
   localparam [4:0]  STATE_IDLE  = 5'd0;
   localparam [4:0]  STATE_LATCH = 5'd1;
   localparam [4:0]  STATE_ROMHI = 5'd2;
   localparam [4:0]  STATE_LDHI  = 5'd3;
   localparam [4:0]  STATE_LDLO  = 5'd4;
   localparam [4:0]  STATE_T0    = 5'd5;
   localparam [4:0]  STATE_S1    = 5'd6;
   localparam [4:0]  STATE_T1    = 5'd7;
   localparam [4:0]  STATE_S2    = 5'd8;
   localparam [4:0]  STATE_T2    = 5'd9;
   localparam [4:0]  STATE_S3    = 5'd10;
   localparam [4:0]  STATE_T3    = 5'd11;
   localparam [4:0]  STATE_CHK3  = 5'd12;
   localparam [4:0]  STATE_IDXD  = 5'd13;
   localparam [4:0]  STATE_IDXHI = 5'd14;
   localparam [4:0]  STATE_IDXLO = 5'd15;
   localparam [4:0]  STATE_DEC1  = 5'd16;
   localparam [4:0]  STATE_FIX   = 5'd17;
   localparam [4:0]  STATE_C1A   = 5'd18;
   localparam [4:0]  STATE_C1B   = 5'd19;
   localparam [4:0]  STATE_ADDFF = 5'd20;
   localparam [4:0]  STATE_INC8  = 5'd21;
   localparam [4:0]  STATE_INC7  = 5'd22;
   localparam [4:0]  STATE_INC6  = 5'd23;
   localparam [4:0]  STATE_INC5  = 5'd24;
   localparam [4:0]  STATE_INC4  = 5'd25;
   localparam [4:0]  STATE_INC3  = 5'd26;
   localparam [4:0]  STATE_INC2  = 5'd27;
   localparam [4:0]  STATE_INC1  = 5'd28;
   localparam [4:0]  STATE_DONE  = 5'd29;

   reg   [4:0]    curr_state, next_state;

   // =======================================================
   // Inputs
   // =======================================================
   wire           count2_ge1;     // count2 >= COMPARE (= 1)
   wire           n1;             // latched_in[0]: nibble bit 1
   wire           n2;             // latched_in[1]: nibble bit 2
   wire           count2_eq;      // count2 == comm (= 88)
   wire           sign;           // slot 16 = flag2: nibble bit 3
   wire           raw_n1, raw_n2, raw_sign;   // slots 17-19 = comm[1..3], valid in LATCH
   wire           pred_ge;        // crc_ok: predictor count >= 0x10000 (either clamp)
   wire           b_empty;        // FIFO B empty
   wire           not_n0;         // count3 >= limit: limit = nibble bit 0, count3 = 0

   assign count2_ge1           = in_data[11];
   assign n1                   = in_data[12];
   assign n2                   = in_data[13];
   assign count2_eq            = in_data[15];
   assign sign                 = in_data[16];
   assign raw_n1               = in_data[17];
   assign raw_n2               = in_data[18];
   assign raw_sign             = in_data[19];
   assign pred_ge              = in_data[22];
   assign b_empty              = in_data[26];
   assign not_n0               = in_data[29];

   // =======================================================
   // Outputs
   // =======================================================
   reg            c3_hi;          // pin_out[3]: count3 command bit 1 (CFG0[12])
   reg            latch;          // OUT_LATCH: store the flags
   reg            fifo_op;        // OUT_FIFO_WR_RD
   reg            count1_load;    // OUT_COUNT1_CLEAR_LOAD: count1 <= comm (OUT_K_SEL0: byte shift-in)
   reg            shift;          // OUT_SHIFT: count1 >>= 1
   reg            count2_inc;     // OUT_COUNT2_INC
   reg            count2_dec;     // OUT_COUNT2_DEC
   reg            c3_lo;          // OUT_COUNT3: count3 command bit 0
   reg            crc_clear;      // OUT_CRC_CLEAR: preset, or with UPDATE / LOAD_CRC the add / subtract
   reg            crc_update;     // OUT_CRC_UPDATE
   reg            host_irq;       // OUT_HOST_INTERRUPT
   reg            push_pop;       // OUT_FIFO_PUSH_POP: 1 = FIFO B
   reg            comm_load;      // OUT_COMM_LOAD: comm <= K[OUT_K_SEL0], or the ROM with OUT_K_SEL1
   reg            load_crc;       // OUT_LOAD_CRC
   reg            k_sel0;         // OUT_K_SEL0
   reg            flag2;          // OUT_FLAG2: the value OUT_LATCH stores in flag2
   reg            k_sel1;         // OUT_K_SEL1

   assign out_data[3]          = c3_hi;
   assign out_data[4]          = latch;
   assign out_data[5]          = fifo_op;
   assign out_data[7]          = count1_load;
   assign out_data[8]          = shift;
   assign out_data[9]          = count2_inc;
   assign out_data[10]         = count2_dec;
   assign out_data[11]         = c3_lo;
   assign out_data[12]         = crc_clear;
   assign out_data[13]         = crc_update;
   assign out_data[14]         = host_irq;
   assign out_data[15]         = push_pop;
   assign out_data[16]         = comm_load;
   assign out_data[17]         = load_crc;
   assign out_data[18]         = k_sel0;
   assign out_data[19]         = flag2;
   assign out_data[20]         = k_sel1;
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

      c3_hi          = 1'b0;
      latch          = 1'b0;
      fifo_op        = 1'b0;
      count1_load    = 1'b0;
      shift          = 1'b0;
      count2_inc     = 1'b0;
      count2_dec     = 1'b0;
      c3_lo          = 1'b0;
      crc_clear      = 1'b0;
      crc_update     = 1'b0;
      host_irq       = 1'b0;
      push_pop       = 1'b0;
      comm_load      = 1'b0;
      load_crc       = 1'b0;
      k_sel0         = 1'b0;
      flag2          = 1'b0;
      k_sel1         = 1'b0;
      cond_out[0]    = 1'b0;           // also the wide shifter's input: zeros
      cond_out[1]    = 1'b0;
      pinmux_reg     = PINMUX;
      ctrl_reg       = CTRL;

      case (curr_state)
      STATE_IDLE:                      // a nibble is waiting in FIFO B
         begin
            if (!b_empty)
            begin
               fifo_op     = 1'b1;
               push_pop    = 1'b1;
               next_state  = STATE_LATCH;
            end
         end

      STATE_LATCH:                     // the nibble into the flags
         begin
            latch       = 1'b1;        // latched_in <= {comm[2], comm[1]}
            if (raw_n2)
               cond_out[1] = 1'b1;
            if (raw_n1)
               cond_out[0] = 1'b1;
            c3_hi       = 1'b1;        // limit3 <= comm & ~MASK3 = bit 0
            c3_lo       = 1'b1;
            k_sel0      = 1'b1;
            if (raw_sign)
            begin
               flag2      = 1'b1;      // flag2 <= bit 3
               next_state = STATE_ROMHI;
            end
            else
               next_state = STATE_ROMHI;
         end

      STATE_ROMHI:                     // comm <= ROM[count2] high byte
         begin
            comm_load   = 1'b1;
            k_sel1      = 1'b1;
            k_sel0      = 1'b1;
            next_state  = STATE_LDHI;
         end

      STATE_LDHI:                      // count1 <= comm; comm <= ROM low byte
         begin
            count1_load = 1'b1;
            comm_load   = 1'b1;
            k_sel1      = 1'b1;
            next_state  = STATE_LDLO;
         end

      STATE_LDLO:                      // count1 <= {count1, comm} = step
         begin
            count1_load = 1'b1;
            k_sel0      = 1'b1;
            next_state  = STATE_T0;
         end

      // ---- the four terms, count1 halved between them ----
      STATE_T0:                        // x 1 if bit 2
         begin
            if (n2 & sign)
            begin
               crc_clear  = 1'b1;
               load_crc   = 1'b1;      // pred -= count1
               next_state = STATE_S1;
            end
            else if (n2 & !sign)
            begin
               crc_clear  = 1'b1;
               crc_update = 1'b1;      // pred += count1
               next_state = STATE_S1;
            end
            else
               next_state = STATE_S1;
         end

      STATE_S1:
         begin
            if (pred_ge)
               next_state = STATE_FIX;
            else
            begin
               shift      = 1'b1;
               next_state = STATE_T1;
            end
         end

      STATE_T1:                        // >> 1 if bit 1
         begin
            if (n1 & sign)
            begin
               crc_clear  = 1'b1;
               load_crc   = 1'b1;
               next_state = STATE_S2;
            end
            else if (n1 & !sign)
            begin
               crc_clear  = 1'b1;
               crc_update = 1'b1;
               next_state = STATE_S2;
            end
            else
               next_state = STATE_S2;
         end

      STATE_S2:
         begin
            if (pred_ge)
               next_state = STATE_FIX;
            else
            begin
               shift      = 1'b1;
               next_state = STATE_T2;
            end
         end

      STATE_T2:                        // >> 2 if bit 0
         begin
            if (!not_n0 & sign)
            begin
               crc_clear  = 1'b1;
               load_crc   = 1'b1;
               next_state = STATE_S3;
            end
            else if (!not_n0 & !sign)
            begin
               crc_clear  = 1'b1;
               crc_update = 1'b1;
               next_state = STATE_S3;
            end
            else
               next_state = STATE_S3;
         end

      STATE_S3:
         begin
            if (pred_ge)
               next_state = STATE_FIX;
            else
            begin
               shift      = 1'b1;
               next_state = STATE_T3;
            end
         end

      STATE_T3:                        // >> 3 always
         begin
            if (sign)
            begin
               crc_clear  = 1'b1;
               load_crc   = 1'b1;
               next_state = STATE_CHK3;
            end
            else
            begin
               crc_clear  = 1'b1;
               crc_update = 1'b1;
               next_state = STATE_CHK3;
            end
         end

      STATE_CHK3:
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
            if (!not_n0)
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
            if (!not_n0)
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

      // ---- the clamps ----
      STATE_FIX:
         begin
            if (sign)
            begin
               crc_clear  = 1'b1;      // preset 0 = -32768
               next_state = STATE_IDXD;
            end
            else
            begin
               comm_load  = 1'b1;      // comm <= K1 = 0xFF
               k_sel0     = 1'b1;
               next_state = STATE_C1A;
            end
         end

      STATE_C1A:
         begin
            count1_load = 1'b1;        // count1 <= 0xFF
            crc_clear   = 1'b1;        // preset 0
            next_state  = STATE_C1B;
         end

      STATE_C1B:
         begin
            count1_load = 1'b1;        // count1 <= 0xFFFF
            k_sel0      = 1'b1;
            next_state  = STATE_ADDFF;
         end

      STATE_ADDFF:
         begin
            crc_clear   = 1'b1;        // pred = 0xFFFF = +32767
            crc_update  = 1'b1;
            next_state  = STATE_IDXD;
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
