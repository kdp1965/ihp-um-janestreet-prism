/*
 * cfgmem_latch16: the CFGMEM_IHP16 configuration memory as plain RTL latches,
 * for the flow to free-place (refp experiment "latch", 2026-12-22).  Same
 * ports and behaviour as the DFFRAM macro: sixteen 32-bit latch words in a
 * shift chain (word 0 loads Di0, word r loads word r-1, each while its own
 * WROW[r] & WE0 enable is high), read-out word A0 gated by EN0, bypassed by
 * BYP.  Yosys infers one $dlatch per bit (the PDK's latch map puts a
 * sg13cmos5l_dlhq_1 on each).
 */
module cfgmem_latch16
(
    input   wire         WE0,
    input   wire [15:0]  WROW,
    input   wire         EN0,
    input   wire         BYP,
    input   wire [3:0]   A0,
    input   wire [31:0]  Di0,
    output  wire [31:0]  Do0
);
    wire [15:0]  le = WROW & {16{WE0}};
    wire [511:0] q;                         // the sixteen words, flat

    /* verilator lint_off LATCH */
    genvar r;
    generate
        for (r = 0; r < 16; r = r + 1) begin : row
            reg [31:0] l;
            if (r == 0) begin : head
                always @* if (le[0]) l = Di0;
            end else begin : link
                always @* if (le[r]) l = q[r*32-1 -: 32];
            end
            assign q[r*32 +: 32] = l;
        end
    endgenerate
    /* verilator lint_on LATCH */

    wire [31:0] rd = q[A0*32 +: 32];
    assign Do0 = BYP ? Di0 : (EN0 ? rd : 32'h0);
endmodule
