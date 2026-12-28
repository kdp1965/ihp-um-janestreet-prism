// Copyright (c) 2026 Ken Pettit
// SPDX-License-Identifier: Apache-2.0
//
// Bit-serial CRC unit for a PRISM shard (changes.md item 8).
//
// A 32-bit LFSR with a programmable polynomial.  The FSM feeds one bit per
// OUT_CRC_UPDATE (the bit the shifter is receiving or transmitting in that
// same cycle) and presets the register with OUT_CRC_CLEAR.  Width comes from
// crc_mode (8 / 16 / 32); reflected mode shifts right and expects the
// reflected polynomial (CRC-32/Ethernet 0xEDB88320, CRC-16/USB 0xA001, the
// USB CRC5 0x14 also works there since a reflected CRC is width independent
// as long as the polynomial fits).  Non-reflected mode shifts left with the
// feedback taken from bit width-1 (CRC-8 0x07, CRC-16/CCITT 0x1021,
// CRC-32 0x04C11DB7).
//
//   ok        = value == expected over the width (receiver check against the
//               protocol's residue / magic value, or a value the host set)
//   out_value = value, complemented when xor_out is set, for loading into a
//               shifter to transmit the checksum (OUT_LOAD_CRC)
//
// Counter mode (count_en, CFG3[10]; the COUNTER parameter builds it): the
// same 32-bit register is a 32-bit up / down counter for a chroma that does
// not use the CRC, driven by the CRC's three strobes: OUT_CRC_CLEAR presets
// it (0, or all ones with crc_init_ones), OUT_CRC_UPDATE counts up and
// OUT_LOAD_CRC counts down (both in one cycle: no change).  `ok` becomes
// the unsigned compare value >= expected, so PRISM input 22 (crc_ok) and
// FLAGS[10] read "count >= compare"; the host reads / presets the count at
// CRC and sets the compare value at CRC_EXPECTED.  The LFSR, the polynomial
// and the width are idle (crc_mode must be 0).
//
// Counter paths (2026-12-23, the four additions for arithmetic chromas):
// the three strobes together select more than step / preset.  In counter
// mode {clear, update, consume} =
//   000 hold            001 - 1                010 + 1
//   011 export: comm <= value byte {ksel}, the count unchanged (the
//       datapath's o_export takes out_byte, whatever shift_wide selects)
//   100 preset          101 value -= addend    110 value += addend
//   111 preset
// addend is the shard's count1, so a chroma adds or subtracts a number it
// loaded (from PRELOAD, comm or the step ROM) in one clock.  acc8 (CFG0[5])
// makes the adds wrap at 8 bits and `ok` the carry out of the last add (a
// first-order sigma-delta modulator: add the sample every tick, the carry is
// the output bit); without it `ok` stays the compare.

`default_nettype none

module prism_crc #( parameter COUNTER = 1 )    // 1: build the up / down counter mode
(
    input  wire        clk,
    input  wire        rst_n,
    input  wire        enable,            // shard enabled (clears the register when low)
    input  wire        clear,             // OUT_CRC_CLEAR: preset to the init value
    input  wire        update,            // OUT_CRC_UPDATE: shift bit_in through the LFSR (counter: + 1)
    input  wire        consume,           // OUT_LOAD_CRC into the 8-bit shifter: drop the byte just taken (counter: - 1)
    input  wire        count_en,          // counter mode: the register counts instead of running the LFSR
    input  wire        bit_in,
    input  wire  [1:0] mode,              // 0 off, 1 = 8 bits, 2 = 16 bits, 3 = 32 bits
    input  wire        reflect,           // 1 = LSB first (shift right), 0 = MSB first
    input  wire        init_ones,         // preset value: all ones (1) or zero (0)
    input  wire        xor_out,           // complement out_value
    input  wire [31:0] poly,
    input  wire [31:0] expected,
    input  wire [31:0] addend,            // counter mode: count1, added / subtracted with clear + update / consume
    input  wire        acc8,              // counter mode: 8-bit accumulator, ok = carry of the last add
    input  wire  [1:0] ksel,              // counter mode export: which byte of the count out_byte shows
    input  wire        wr,                // host preset of the register
    input  wire [31:0] wr_data,

    output reg  [31:0] value,
    output wire [31:0] out_value,
    output wire  [7:0] out_byte,          // next byte to transmit through the 8-bit shifter
    output wire        ok
);

    wire [31:0] mask     = mode == 2'd1 ? 32'h0000_00FF :
                           mode == 2'd2 ? 32'h0000_FFFF : 32'hFFFF_FFFF;
    wire [31:0] init     = init_ones ? mask : 32'h0;
    wire        msb      = mode == 2'd1 ? value[7] :
                           mode == 2'd2 ? value[15] : value[31];
    wire        fb       = (reflect ? value[0] : msb) ^ bit_in;
    wire [31:0] shifted  = reflect ? {1'b0, value[31:1]} : {value[30:0], 1'b0};
    wire [31:0] next     = (shifted ^ (fb ? poly : 32'h0)) & mask;

    assign out_value = (xor_out ? ~value : value) & mask;
    // Byte order on the wire: reflected CRCs go low byte first, others high
    // byte first; each OUT_LOAD_CRC through comm takes one byte and `consume`
    // moves the next one into place (16- and 32-bit CRCs need 2 / 4 loads).
    wire [7:0]  first    = reflect      ? value[7:0]   :
                           mode == 2'd2 ? value[15:8]  :
                           mode == 2'd3 ? value[31:24] : value[7:0];
    wire [31:0] consumed = reflect ? {8'h0, value[31:8]} : {value[23:0], 8'h0};
    wire        cnt_on   = (COUNTER != 0) && count_en;
    assign out_byte  = cnt_on ? value[8*ksel +: 8] : (xor_out ? ~first : first);

    // Counter mode: one adder (+1 / -1 as +0xFFFFFFFF, or +/- the addend with
    // clear) and an unsigned compare; acc8 keeps the low byte and the carry
    wire        cnt_step = update ^ consume;     // both or neither: hold (both = export)
    wire        cnt_addsub = cnt_on && clear && cnt_step;
    // The strobes arrive late (they are the FSM's Mealy outputs), so the
    // sums are formed early from the registers and only the choice is late:
    // value +/- 1 as before, value + addend, value - addend; acc8 masks the
    // operands to a byte and takes the carry out of bit 7
    // (four separate adders and an AND-OR select on one-hot late strobes: a
    // ?: select lets yosys' opt_share move the mux in front of ONE shared
    // adder, which put the 32-bit carry chain after the strobes again)
    wire [31:0] add_m    = acc8 ? {24'h0, addend[7:0]} : addend;
    wire [31:0] sub_m    = acc8 ? {24'h0, 8'd0 - addend[7:0]} : 32'd0 - addend;
    wire [31:0] val_m    = acc8 ? {24'h0, value[7:0]}  : value;
    wire [32:0] sum_inc  = {1'b0, val_m} + 33'h0_0000_0001;
    wire [32:0] sum_dec  = {1'b0, val_m} + 33'h0_FFFF_FFFF;
    wire [32:0] sum_add  = {1'b0, val_m} + {1'b0, add_m};
    wire [32:0] sum_sub  = {1'b0, val_m} + {1'b0, sub_m};
    wire        sel_inc  = !cnt_addsub & !consume;   // used under cnt_step only: exactly one of update / consume
    wire        sel_dec  = !cnt_addsub &  consume;
    wire        sel_add  =  cnt_addsub & !consume;
    wire        sel_sub  =  cnt_addsub &  consume;
    wire [32:0] cnt_sum  = ({33{sel_inc}} & sum_inc) | ({33{sel_dec}} & sum_dec) |
                           ({33{sel_add}} & sum_add) | ({33{sel_sub}} & sum_sub);
    wire [31:0] cnt_next = acc8 ? {24'h0, cnt_sum[7:0]} : cnt_sum[31:0];
    wire        cnt_ge   = cnt_on && (value > expected);   // MUTANT m3: > for >=
    reg         carry;                           // acc8: carry out of the last add (no borrow on a subtract)

    assign ok        = cnt_on ? (acc8 ? carry : cnt_ge) : (mode != 2'd0) && ((value & mask) == (expected & mask));

    always @(posedge clk or negedge rst_n)
    begin
        if (!rst_n)
            carry <= 1'b0;
        else if (!enable || !cnt_on)
            carry <= 1'b0;
        else if (clear && !cnt_addsub)
            carry <= 1'b0;
        else if (cnt_step)
            carry <= cnt_sum[8];
    end

    always @(posedge clk or negedge rst_n)
    begin
        if (!rst_n)
            value <= 32'h0;
        else if (!enable)
            value <= 32'h0;
        else if (wr)
            value <= wr_data & mask;
        else if (clear && !cnt_addsub)
            value <= init;
        else if (cnt_on)
        begin
            if (cnt_step)
                value <= cnt_next;
        end
        else if (consume)
            value <= consumed & mask;
        else if (update && mode != 2'd0)
            value <= next;
    end

endmodule
