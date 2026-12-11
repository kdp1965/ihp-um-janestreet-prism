// FPGA model of the IHP single-port SRAM macro the PRISM SRAM FIFOs use
// (RM_IHPSG13_1P_512x32_c2_bm_bist): synchronous write and registered read
// on A_CLK, as the macro (read data one clock after A_REN).  The design
// drives the bit mask all ones and ties the BIST port off
// (prism_sram_fifo.v, prism_periph.v), so the mask and BIST inputs are
// ignored here and Vivado infers one block RAM per instance.
module RM_IHPSG13_1P_512x32_c2_bm_bist
(
   input  wire        A_CLK,
   input  wire        A_MEN,
   input  wire        A_WEN,
   input  wire        A_REN,
   input  wire  [8:0] A_ADDR,
   input  wire [31:0] A_DIN,
   input  wire        A_DLY,
   output reg  [31:0] A_DOUT,
   input  wire [31:0] A_BM,
   input  wire        A_BIST_CLK,
   input  wire        A_BIST_EN,
   input  wire        A_BIST_MEN,
   input  wire        A_BIST_WEN,
   input  wire        A_BIST_REN,
   input  wire  [8:0] A_BIST_ADDR,
   input  wire [31:0] A_BIST_DIN,
   input  wire [31:0] A_BIST_BM
);
   (* ram_style = "block" *)
   reg [31:0] mem [0:511];

   always @(posedge A_CLK)
   begin
      if (A_MEN && A_WEN)
         mem[A_ADDR] <= A_DIN;
      if (A_MEN && A_REN)
         A_DOUT <= mem[A_ADDR];
   end

   wire _unused = &{A_DLY, A_BM, A_BIST_CLK, A_BIST_EN, A_BIST_MEN, A_BIST_WEN, A_BIST_REN,
                    A_BIST_ADDR, A_BIST_DIN, A_BIST_BM, 1'b0};
endmodule
