// SPDX-License-Identifier: Apache-2.0
// Tiny Tapeout FPGA breakout (iCE40UP5K, FabricFox pinout) with every project
// pin released: uo_out and uio are inputs with no pull-up, so the RP2350 on
// the demo board owns those nets.  Used with the Arty A7 build of the PRISM
// chip: the RP2350 snoops the Arty's VGA pins on ui_in (GPIO 17..24,
// tools/vga_snoop_rp2350.py) and drives a UART out of uo_out[3] (GPIO 36)
// into the Arty's console receive pin (JA pin 10).
`default_nettype none
module tt_fpga_top (
    input  wire [7:0] ui_in,
    inout  wire [7:0] uo_out,
    inout  wire [7:0] uio,
    input  wire       clk,
    input  wire       rst_n
);
  wire [15:0] unused;
  genvar i;
  generate
    for (i = 0; i < 8; i = i + 1) begin : pins
      (* keep *) SB_IO #(.PIN_TYPE(6'b000001), .PULLUP(1'b0)) uo_io
        (.PACKAGE_PIN(uo_out[i]), .OUTPUT_ENABLE(1'b0), .D_OUT_0(1'b0), .D_IN_0(unused[i]));
      (* keep *) SB_IO #(.PIN_TYPE(6'b000001), .PULLUP(1'b0)) uio_io
        (.PACKAGE_PIN(uio[i]), .OUTPUT_ENABLE(1'b0), .D_OUT_0(1'b0), .D_IN_0(unused[8 + i]));
    end
  endgenerate
endmodule
