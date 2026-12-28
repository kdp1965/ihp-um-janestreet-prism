// Behavioural single-port SRAM for the formal runs: the timing contract of
// the IHP RM_IHPSG13_1P macros as prism_sram_fifo.v relies on it - a write
// lands at the clock, read data is registered and valid one clock after
// A_REN, and the data output holds between reads.  Contents after reset are
// unconstrained (the FIFO never reads a word it has not written).
`default_nettype none
module f_sram_model #(parameter AW = 2)
(
    input  wire          clk,
    input  wire [AW-1:0] addr,
    input  wire   [31:0] din,
    input  wire          wen,
    input  wire          ren,
    output reg    [31:0] dout
);
    reg [31:0] mem [0:(1 << AW) - 1];

    always @(posedge clk)
    begin
        if (wen)
            mem[addr] <= din;
        if (ren)
            dout <= mem[addr];
    end
endmodule
