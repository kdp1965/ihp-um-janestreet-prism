// Copyright (c) 2026 Ken Pettit
// SPDX-License-Identifier: Apache-2.0
//
// PRISM per-shard datapath (changes.md items 2-5):
//
//   count1      24/32-bit counter / shift register (count down with saturate
//               at 0, or count up with roll-over at preload or at the natural
//               maximum), loadable from the 32-bit preload (or, with CFG0[4],
//               from comm: zero-extended, or with OUT_K_SEL0 shifted in as the
//               low byte so a FIFO stream assembles any width), clearable,
//               shifts left (MSB first) or right (LSB first)
//   shift_count 5-bit count of wide shifts, wraps at 24/32; a load can set
//               it to 1 (the first bit is already on the pin)
//   comm        8-bit shift register (full duplex serial byte), loadable from
//               preload[7:0]; 3-bit shift count with the same load-to-1 option
//   count2      8-bit up/down counter with an 8-bit compare register
//   count3      8-bit up counter with an 8-bit limit that the FSM can load
//               from comm (a length taken from the data), flag count3 >= limit
//
// One instance per shard (changes.md item 6).  All PRISM-driven updates are
// gated by `exec` (shard enabled and not halted by the debugger); host writes
// are not.  Disabling the shard clears the counters, like the old peripheral's
// prism_rst_n did.
`default_nettype none

module prism_datapath
(
    input  wire        clk,
    input  wire        rst_n,
    input  wire        enable,            // shard enabled
    input  wire        exec,              // shard executing (enable & !halted)

    // PRISM outputs (raw out_data bits of this shard)
    input  wire        o_count1_step,     // OUT_COUNT1_INC_DEC
    input  wire        o_count1_clrload,  // OUT_COUNT1_CLEAR_LOAD
    input  wire        o_count1_preset,   // sampler edge with a phase preset: count1 <= preset_data
    input  wire [31:0] preset_data,       // (preload >> k: the tick lands a fraction of a period after the edge)
    input  wire        o_shift,           // OUT_SHIFT
    input  wire        o_count2_inc,      // count2 commands, decoded in prism_periph.v
    input  wire        o_count2_dec,      // (one of the three at a time)
    input  wire        o_count2_clear,
    input  wire        o_count3_inc,      // count3 commands, decoded in prism_periph.v
    input  wire        o_count3_clear,
    input  wire        o_count3_limit,    // limit <= comm (K_SEL0: & ~mask; K_SEL1: the constant), and count3 <= 0
    input  wire  [7:0] limit_k,           // the selected constant K[{K_SEL1, K_SEL0}]
    input  wire        o_comm_load,       // OUT_COMM_LOAD
    input  wire        o_fifo_pop,        // OUT_FIFO_WR_RD in TX mode: comm <= FIFO head
    input  wire  [7:0] fifo_data,         // FIFO head
    input  wire        o_load_crc,        // OUT_LOAD_CRC: selected shifter <= CRC value
    input  wire        o_export,          // counter mode export (OUT_LOAD_CRC + OUT_CRC_UPDATE): comm <= crc_byte, whatever shift_wide
    input  wire [31:0] crc_data,          // CRC value (with xor_out applied), wide shifter load
    input  wire  [7:0] crc_byte,          // next CRC byte for the 8-bit shifter
    input  wire  [7:0] comm_load_data,    // OUT_COMM_LOAD value (preload[7:0] or a constant)
    input  wire        shift_in,          // serial input bit (selected pin)
    input  wire  [3:1] shift_in_hi,       // the next three pins up, for multi-bit comm shifts
    input  wire  [1:0] shift_n1,          // {OUT_K_SEL1, OUT_K_SEL0}: bits per comm shift - 1 (CFG_MSHIFT_EN)

    // configuration (CFG0 bits, see prism_periph.v / docs/prism_interface.md)
    input  wire [31:0] cfg,
    input  wire [31:0] preload,
    input  wire  [7:0] compare,

    // host writes (not gated by exec)
    input  wire        wr_count1,
    input  wire [31:0] wr_count1_data,
    input  wire        wr_count2,
    input  wire  [7:0] wr_count2_data,
    input  wire        wr_comm,
    input  wire  [7:0] wr_comm_data,
    input  wire        wr_count3,
    input  wire  [7:0] wr_count3_data,
    input  wire        wr_limit3,
    input  wire  [7:0] wr_limit3_data,
    input  wire        wr_mask3,
    input  wire  [7:0] wr_mask3_data,

    // state
    output reg  [31:0] count1,
    output reg   [7:0] count2,
    output reg   [7:0] count3,
    output reg   [7:0] limit3,
    output reg   [7:0] mask3,             // comm bits a masked limit load (with OUT_K_SEL0) clears
    output reg   [7:0] comm,
    output reg   [4:0] shift_count,
    output reg   [2:0] comm_count,
    output reg         count1_wrap,       // sticky: count-up rolled over

    // flags to the PRISM inputs
    output wire        count1_term,       // ==0 counting down; ==preload / ==max counting up
    output wire        count2_cmp,        // count2 >= compare
    output wire        count2_eq_comm,    // count2 == comm
    output wire        count3_cmp,        // count3 >= limit3
    output wire        shift_term,        // selected shifter's count is 0
    output wire        shift_data         // selected shifter's serial output bit
);

    // CFG0 bit positions
    localparam CFG_CLR_NOT_LOAD   = 6;    // OUT_COUNT1_CLEAR_LOAD clears instead of loading
    localparam CFG_SHIFT_EN       = 8;
    localparam CFG_SHIFT_DIR      = 9;    // 0 = MSB first (shift left), 1 = LSB first (shift right)
    localparam CFG_SHIFT_WIDE     = 10;   // 1 = count1 shifts, 0 = comm shifts
    localparam CFG_COUNT32        = 11;   // 1 = 32-bit count1, 0 = 24-bit
    localparam CFG_COUNT_UP       = 14;
    localparam CFG_WRAP_PRELOAD   = 15;   // count-up rolls over at preload instead of the maximum
    localparam CFG_SHIFT_LOAD_ONE = 16;   // wide load sets shift_count to 1
    localparam CFG_COMM_LOAD_ONE  = 17;   // comm load sets comm_count to 1
    localparam CFG_MSHIFT_EN      = 2;    // comm shifts shift_n1 + 1 bits at a time (PIO-like)
    localparam CFG_C1_COMM        = 4;    // OUT_COUNT1_CLEAR_LOAD loads count1 from comm (OUT_K_SEL0: byte shift-in)

    wire clr_not_load   = cfg[CFG_CLR_NOT_LOAD];
    wire shift_en       = cfg[CFG_SHIFT_EN];
    wire shift_dir      = cfg[CFG_SHIFT_DIR];
    wire shift_wide     = cfg[CFG_SHIFT_WIDE];
    wire count32        = cfg[CFG_COUNT32];
    wire count_up       = cfg[CFG_COUNT_UP];
    wire wrap_preload   = cfg[CFG_WRAP_PRELOAD];
    wire shift_load_one = cfg[CFG_SHIFT_LOAD_ONE];
    wire comm_load_one  = cfg[CFG_COMM_LOAD_ONE];
    // Multi-bit comm shift: nbits pins enter (MSB first: the higher pin the
    // higher bit, below the byte; LSB first: at the top) and the shift count
    // advances by nbits; a load that "counts one" counts nbits instead
    wire [2:0] nbits    = cfg[CFG_MSHIFT_EN] ? {1'b0, shift_n1} + 3'd1 : 3'd1;
    wire [2:0] load_cnt = comm_load_one ? nbits : 3'd0;
    wire [3:0] sin      = {shift_in_hi, shift_in};
    reg  [7:0] comm_shifted;
    always @(*)
    begin
        case (nbits)
            3'd2:    comm_shifted = shift_dir ? {sin[1:0], comm[7:2]} : {comm[5:0], sin[1:0]};
            3'd3:    comm_shifted = shift_dir ? {sin[2:0], comm[7:3]} : {comm[4:0], sin[2:0]};
            3'd4:    comm_shifted = shift_dir ? {sin[3:0], comm[7:4]} : {comm[3:0], sin[3:0]};
            default: comm_shifted = shift_dir ? {sin[0],   comm[7:1]} : {comm[6:0], sin[0]};
        endcase
    end

    wire [31:0] mask        = count32 ? 32'hFFFF_FFFF : 32'h00FF_FFFF;
    wire [31:0] preload_m   = preload & mask;
    wire  [4:0] shift_last  = count32 ? 5'd31 : 5'd23;
    wire        shift_wide_en = o_shift & shift_en &  shift_wide;
    wire        shift_comm_en = o_shift & shift_en & ~shift_wide;
    wire        count1_at_top = wrap_preload ? (count1 == preload_m) : (count1 == mask);
    // count1 load value: PRELOAD, or comm (CFG0[4]): a byte, or shifted in
    // below the low three bytes (OUT_K_SEL0) so two loads make a 16-bit value
    wire [31:0] load_val    = !cfg[CFG_C1_COMM] ? preload_m :
                              shift_n1[0]       ? {count1[23:0], comm} : {24'h0, comm};

    wire [31:0] count1_shl = count32 ? {count1[30:0], shift_in} : {8'h0, count1[22:0], shift_in};
    wire [31:0] count1_shr = count32 ? {shift_in, count1[31:1]} : {8'h0, shift_in, count1[23:1]};

    // ---------------------------------------------------------------- count1
    always @(posedge clk or negedge rst_n)
    begin
        if (!rst_n)
        begin
            count1      <= 32'h0;
            shift_count <= 5'h0;
            count1_wrap <= 1'b0;
        end
        else if (!enable)
        begin
            count1      <= 32'h0;
            shift_count <= 5'h0;
            count1_wrap <= 1'b0;
        end
        else if (wr_count1)
        begin
            count1      <= wr_count1_data & mask;
            shift_count <= 5'h0;
            count1_wrap <= 1'b0;
        end
        else if (exec)
        begin
            if (o_count1_clrload)
            begin
                count1      <= clr_not_load ? 32'h0 : (load_val & mask);
                count1_wrap <= 1'b0;
                if (shift_wide)
                    shift_count <= shift_load_one ? 5'd1 : 5'd0;
            end
            else if (o_count1_preset)
            begin
                // Bit-clock phase reset: counting up with wrap at preload the
                // terminal count is periodic, and an edge puts it a fraction
                // of the period ahead (a CAN sample point 75 % into the bit)
                count1      <= preset_data & mask;
                count1_wrap <= 1'b0;
            end
            else if (o_load_crc && shift_wide)
            begin
                // Transmit the checksum: load the wide shifter from the CRC
                count1      <= crc_data & mask;
                count1_wrap <= 1'b0;
                shift_count <= shift_load_one ? 5'd1 : 5'd0;
            end
            else if (o_count1_step)
            begin
                if (count_up)
                begin
                    if (count1_at_top)
                    begin
                        count1      <= 32'h0;
                        count1_wrap <= 1'b1;
                    end
                    else
                        count1 <= (count1 + 32'd1) & mask;
                end
                else if (count1 != 32'h0)
                    count1 <= count1 - 32'd1;
            end
            else if (shift_wide_en)
            begin
                count1      <= shift_dir ? count1_shr : count1_shl;
                shift_count <= (shift_count == shift_last) ? 5'd0 : shift_count + 5'd1;
            end
        end
    end

    // ------------------------------------------------------------------ comm
    always @(posedge clk or negedge rst_n)
    begin
        if (!rst_n)
        begin
            comm       <= 8'h0;
            comm_count <= 3'h0;
        end
        else if (wr_comm)
        begin
            comm       <= wr_comm_data;
            comm_count <= 3'h0;
        end
        else if (!enable)
            comm_count <= 3'h0;
        else if (exec)
        begin
            if (o_comm_load)
            begin
                comm       <= comm_load_data;
                comm_count <= load_cnt;
            end
            else if (o_fifo_pop)
            begin
                // TX FIFO: next byte to send
                comm       <= fifo_data;
                comm_count <= load_cnt;
            end
            else if ((o_load_crc && !shift_wide) || o_export)
            begin
                // Transmit the checksum: load the 8-bit shifter from the CRC
                // (or, in counter mode, a byte of the count)
                comm       <= crc_byte;
                comm_count <= load_cnt;
            end
            else if (shift_comm_en)
            begin
                comm       <= comm_shifted;
                comm_count <= comm_count + nbits;
            end
        end
    end

    // ---------------------------------------------------------------- count2
    always @(posedge clk or negedge rst_n)
    begin
        if (!rst_n)
            count2 <= 8'h0;
        else if (!enable)
            count2 <= 8'h0;
        else if (wr_count2)
            count2 <= wr_count2_data;
        else if (exec)
        begin
            if (o_count2_clear)
                count2 <= 8'h0;
            else if (o_count2_inc)
                count2 <= count2 + 8'd1;
            else if (o_count2_dec)
                count2 <= count2 - 8'd1;
        end
    end

    // ---------------------------------------------------------------- count3
    // Count up only, so its command set has room for a clear and a load of
    // the limit from comm: clear, take the length from the data, count, and
    // count3_cmp rises after exactly that many steps (at once for 0).  The
    // limit is a setting as well (host read / write) and survives a disable.
    always @(posedge clk or negedge rst_n)
    begin
        if (!rst_n)
            count3 <= 8'h0;
        else if (!enable)
            count3 <= 8'h0;
        else if (wr_count3)
            count3 <= wr_count3_data;
        else if (exec)
        begin
            if (o_count3_clear || o_count3_limit)     // a new limit starts a new count
                count3 <= 8'h0;
            else if (o_count3_inc)
                count3 <= count3 + 8'd1;
        end
    end

    always @(posedge clk or negedge rst_n)
    begin
        if (!rst_n)
            limit3 <= 8'h0;
        else if (wr_limit3)
            limit3 <= wr_limit3_data;
        else if (exec && o_count3_limit)
            limit3 <= shift_n1[1] ? limit_k :                       // OUT_K_SEL1 with the load: a constant (K2 / K3)
                      comm & ~(shift_n1[0] ? mask3 : 8'h0);         // OUT_K_SEL0: keep only the unmasked comm bits
    end

    always @(posedge clk or negedge rst_n)
    begin
        if (!rst_n)
            mask3 <= 8'h0;
        else if (wr_mask3)
            mask3 <= wr_mask3_data;
    end

    // ----------------------------------------------------------------- flags
    assign count1_term    = count_up ? count1_at_top : (count1 == 32'h0);
    assign count2_cmp     = count2 >= compare;
    assign count2_eq_comm = count2 == comm;
    assign count3_cmp     = count3 >= limit3;
    assign shift_term     = shift_wide ? (shift_count == 5'h0) : (comm_count == 3'h0);
    assign shift_data     = shift_wide ? (shift_dir ? count1[0] : (count32 ? count1[31] : count1[23]))
                                       : (shift_dir ? comm[0]   : comm[7]);

endmodule
