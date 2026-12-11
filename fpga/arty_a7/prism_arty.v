// PRISM + TinyQV (tt_um_pettit_js_prism, src/ unchanged) on a Digilent Arty
// A7-35T.
//
//   JA   ui_in    (pins 1-4, 7-10 = bits 0-7, as the Tiny Tapeout demo board)
//   JB   uo_out
//   JC   uio      the Tiny Tapeout QSPI Pmod: flash and two PSRAMs
//   USB-UART      TinyQV's UART: rx ANDed with JA pin 10 into ui_in[7] (both
//                 idle high), uo_out[0] drives tx
//   RESET button  reset, held 65536 clocks after release and after the MMCM locks
//   LD4 clock locked, LD5 in reset, LD6 uart tx, LD7 uart rx
//
// First step (2026-12-10): the chip alone, for a synthesis size and timing
// figure.  The Ethernet flash bridge and the reset-time QSPI latency strap
// are not here yet.
`default_nettype none
module prism_arty
#(
   parameter CLK_MHZ = 64
)
(
   input  wire       CLK100MHZ,
   input  wire       ck_rst,          // active low
   input  wire [7:0] ja,
   output wire [7:0] jb,
   inout  wire [7:0] jc,
   input  wire       uart_txd_in,     // from the USB-UART
   output wire       uart_rxd_out,    // to the USB-UART
   output wire [3:0] led
);
   wire clk, clk25, locked;

   prism_arty_clk #( .CLK_MHZ ( CLK_MHZ ) ) i_clk
   (
      .clk_in  ( CLK100MHZ ),
      .clk_out ( clk       ),
      .clk25   ( clk25     ),
      .locked  ( locked    )
   );

   // Reset: synchronize the button and the lock, then hold 65536 clocks
   reg  [2:0]  rst_sync = 3'b000;
   reg  [16:0] rst_cnt  = 17'h0;
   wire        rst_n    = rst_cnt[16];

   always @(posedge clk)
   begin
      rst_sync <= {rst_sync[1:0], ck_rst & locked};
      if (!rst_sync[2])
         rst_cnt <= 17'h0;
      else if (!rst_cnt[16])
         rst_cnt <= rst_cnt + 1'b1;
   end

   wire [7:0] ui_in = {ja[7] & uart_txd_in, ja[6:0]};
   wire [7:0] uo_out;
   wire [7:0] uio_out;
   wire [7:0] uio_oe;

   tt_um_pettit_js_prism i_chip
   (
      .ui_in   ( ui_in   ),
      .uo_out  ( uo_out  ),
      .uio_in  ( jc      ),
      .uio_out ( uio_out ),
      .uio_oe  ( uio_oe  ),
      .ena     ( 1'b1    ),
      .clk     ( clk     ),
      .rst_n   ( rst_n   )
   );

   genvar i;
   generate
      for (i = 0; i < 8; i = i + 1)
      begin : UIO
         assign jc[i] = uio_oe[i] ? uio_out[i] : 1'bz;
      end
   endgenerate

   assign jb           = uo_out;
   assign uart_rxd_out = uo_out[0];
   assign led          = {~uart_txd_in, ~uo_out[0], ~rst_n, locked};

   wire _unused = &{clk25, 1'b0};
endmodule
`default_nettype wire
