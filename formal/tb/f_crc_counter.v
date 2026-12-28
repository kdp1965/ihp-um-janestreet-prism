// Formal wrapper: prism_crc in counter mode (property P3).
//
// The DUT is the real prism_crc (COUNTER = 1, as built).  In counter mode
// the 32-bit CRC register is an up / down counter driven by the three CRC
// strobes; the header of prism_crc.v gives the table this wrapper asserts:
//
//   {clear, update, consume} = 000 hold, 001 -1, 010 +1, 011 export (hold),
//   100 preset, 101 -= addend, 110 += addend, 111 preset
//   ok = (value >= expected), unsigned
//
// Assumptions: rst_n low in cycle 0 only; count_en = 1 and mode = 0 (the
// documented counter-mode setting, "crc_mode must be 0"); acc8 = 0 (the
// 8-bit accumulator variant is a different contract).  enable, wr, wr_data,
// the strobes, addend, expected and every CRC-only input are free.
`default_nettype none
module f_crc_counter
(
    input  wire        clk,
    input  wire        rst_n,
    input  wire        enable,
    input  wire        clear,
    input  wire        update,
    input  wire        consume,
    input  wire        bit_in,
    input  wire        reflect,
    input  wire        init_ones,
    input  wire        xor_out,
    input  wire [31:0] poly,
    input  wire [31:0] expected,
    input  wire [31:0] addend,
    input  wire  [1:0] ksel,
    input  wire        wr,
    input  wire [31:0] wr_data
);
    wire [31:0] value, out_value;
    wire  [7:0] out_byte;
    wire        ok;

    prism_crc #(.COUNTER(1)) dut
    (
        .clk(clk), .rst_n(rst_n), .enable(enable),
        .clear(clear), .update(update), .consume(consume),
        .count_en(1'b1), .bit_in(bit_in), .mode(2'd0),
        .reflect(reflect), .init_ones(init_ones), .xor_out(xor_out),
        .poly(poly), .expected(expected), .addend(addend), .acc8(1'b0),
        .ksel(ksel), .wr(wr), .wr_data(wr_data),
        .value(value), .out_value(out_value), .out_byte(out_byte), .ok(ok)
    );

    reg past_valid = 1'b0;
    always @(posedge clk) past_valid <= 1'b1;

    initial assume(!rst_n);
    always @(posedge clk) if (past_valid) assume(rst_n);

    wire [31:0] init = init_ones ? 32'hFFFF_FFFF : 32'h0;
    // the strobes of the previous clock, as an explicit register: Yosys sizes
    // $past(...) to one bit when it is the expression of a `case`
    wire  [2:0] strobes = {clear, update, consume};
    reg   [2:0] strobes_p;
    always @(posedge clk) strobes_p <= strobes;

    always @(posedge clk)
    begin
        if (past_valid && rst_n && $past(rst_n))
        begin
            // P3.a: the compare output is the unsigned compare, every cycle
            assert(ok == (value >= expected));

            // P3.b: the count moves only as the strobe table says
            if (!$past(enable))
                assert(value == 32'h0);                               // disabled shard: cleared
            else if ($past(wr))
                assert(value == $past(wr_data));                      // host preset wins
            else
                case (strobes_p)
                    3'b000: assert(value == $past(value));            // hold
                    3'b001: assert(value == $past(value) - 32'd1);    // OUT_LOAD_CRC: -1
                    3'b010: assert(value == $past(value) + 32'd1);    // OUT_CRC_UPDATE: +1
                    3'b011: assert(value == $past(value));            // export: the count holds
                    3'b100: assert(value == $past(init));             // preset
                    3'b101: assert(value == $past(value) - $past(addend));
                    3'b110: assert(value == $past(value) + $past(addend));
                    3'b111: assert(value == $past(init));             // preset
                endcase

            // P3.c: the exported byte is the selected byte of the count
            assert(out_byte == value[8*ksel +: 8]);
        end
    end

    // reachability: the compare flips both ways, an add, a wrap through zero
    always @(posedge clk)
    begin
        if (past_valid && rst_n)
        begin
            cover(ok && !$past(ok) && $past(strobes) == 3'b010);
            cover(!ok && $past(ok) && $past(strobes) == 3'b001);
            cover($past(strobes) == 3'b110 && value == 32'h1234_5678);
            cover($past(value) == 32'hFFFF_FFFF && value == 32'h0 && $past(strobes) == 3'b010);
        end
    end
endmodule
