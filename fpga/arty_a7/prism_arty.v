// PRISM + TinyQV (tt_um_pettit_js_prism, src/ unchanged) on a Digilent Arty
// A7-35T.
//
//   JA   ui_in    (pins 1-4, 7-10 = bits 0-7, as the Tiny Tapeout demo board);
//                 the host can override bits over Ethernet (the I command)
//   JB   uo_out   (a Tiny VGA PMOD here shows the VGA chromas' picture, and
//                 vga_check.v measures it for the host)
//   JC   uio      the Tiny Tapeout QSPI Pmod: flash and two PSRAMs; in reset the
//                 wrapper drives TinyQV's read-latency straps on it
//   USB-UART      TinyQV's UART: rx ANDed with ui_in[7] (both idle high),
//                 tx from the UART itself (as uo_out[0] has it until a
//                 chroma claims the pin)
//   RESET button  reset, held 65536 clocks after release and after the MMCM locks
//   LD4 clock locked, LD5 chip in reset, LD6 uart tx, LD7 uart rx
//   LD0 (RGB)     Ethernet: red a frame received, green one for us, blue one sent
//
// The board's Ethernet PHY is a host port (eth_prism.v: UDP port 14500 at
// 192.168.1.200, MAC 02:4c:49:53:41:00), not the chip's own bit-banged
// Ethernet.  Its X command holds the chip in reset and gives the QSPI Pmod's
// bus to the bridge's SPI engine, so a host programs the flash in
// milliseconds; Y (or 5 s of silence) gives the bus back and the chip
// restarts.  The PHY runs from the MMCM's 25 MHz and its reset follows the
// lock alone, so the link survives the RESET button.
`default_nettype none
module prism_arty
#(
   parameter        CLK_MHZ = 60,
   parameter [31:0] ETH_IP  = {8'd192, 8'd168, 8'd1, 8'd200}
)
(
   input  wire       CLK100MHZ,
   input  wire       ck_rst,          // RESET button, active low
   input  wire [7:0] ui_pmod,         // ui_in  (Pmod JC: the PRISM test board's P1 header)
   output wire [7:0] uo_pmod,         // uo_out (Pmod JA: P3)
   inout  wire [7:0] uio_pmod,        // uio    (Pmod JB: P2, the QSPI memories)
   input  wire       uart_txd_in,     // from the USB-UART
   output wire       uart_rxd_out,    // to the USB-UART
   output wire [3:0] led,
   output wire       led0_r,
   output wire       led0_g,
   output wire       led0_b,

   output wire       eth_ref_clk,     // 25 MHz to the PHY
   output wire       eth_rstn,
   input  wire       eth_rx_clk,
   input  wire       eth_rx_dv,
   input  wire       eth_rxerr,
   input  wire [3:0] eth_rxd,
   input  wire       eth_tx_clk,
   output wire       eth_tx_en,
   output wire [3:0] eth_txd
);
   wire clk, clk25, locked;

   prism_arty_clk #( .CLK_MHZ ( CLK_MHZ ) ) i_clk
   (
      .clk_in  ( CLK100MHZ ),
      .clk_out ( clk       ),
      .clk25   ( clk25     ),
      .locked  ( locked    )
   );

   // Board reset: synchronize the button and the lock, then hold 65536 clocks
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

   // The PHY's reset: the lock alone, held 2^21 clocks (35 ms at 60 MHz)
   reg  [21:0] phy_cnt = 22'd0;

   always @(posedge clk or negedge locked)
   begin
      if (!locked)
         phy_cnt <= 22'd0;
      else if (!phy_cnt[21])
         phy_cnt <= phy_cnt + 1'b1;
   end

   assign eth_rstn = phy_cnt[21];

`ifdef VERILATOR
   assign eth_ref_clk = clk25;
`else
   ODDR #( .DDR_CLK_EDGE("OPPOSITE_EDGE"), .INIT(1'b0), .SRTYPE("SYNC") ) ref_clk_oddr
   (
      .Q  ( eth_ref_clk ),
      .C  ( clk25       ),
      .CE ( 1'b1        ),
      .D1 ( 1'b1        ),
      .D2 ( 1'b0        ),
      .R  ( 1'b0        ),
      .S  ( 1'b0        )
   );
`endif

   // The host port
   wire [47:0] host_reg;
   wire        spi_own, spi_cs_n, spi_sclk, spi_mosi;
   wire        eth_rx_act, eth_accepted, eth_tx_act;

   // The chip: in reset while the bridge holds the flash bus, and four
   // clocks more so the reset-time straps below are on the pins first
   reg         chip_rst_n = 1'b0;
   reg  [3:0]  rel        = 4'h0;
   always @(posedge clk)
   begin
      rel        <= {rel[2:0], rst_n & ~spi_own};
      chip_rst_n <= (&rel) & rst_n & ~spi_own;
   end

   // TinyQV takes its QSPI read latency from SD2, SD1, SD0 (uio[4], [2],
   // [1]) on every clock in reset: 1 is "data on the next SPI clock" (the
   // normal setting, and this board's: no Tiny Tapeout mux in the way), 2 and
   // 3 add half SPI clocks.  Host register byte 2 sets it; 0 means 1.
   wire [2:0]  latency = host_reg[18:16] == 3'd0 ? 3'd1 : host_reg[18:16];

   wire [7:0]  ui_pins = {ui_pmod[7] & uart_txd_in, ui_pmod[6:0]};
   wire [7:0]  ui_ovr  = (ui_pins & ~host_reg[15:8]) | (host_reg[7:0] & host_reg[15:8]);
   // host_reg[20]: the 10BASE-T loopback of test/test_ethloop_verify.py inside
   // the FPGA: TXD (uo_out[1]) while TX_EN (uo_out[2]), else idle low, on ui_in[3]
   wire        inject_rxd;      // the bridge's frame generator (eth_inject.v), low when idle
   wire [7:0]  ui_in   = host_reg[20] ? {ui_ovr[7:4], (uo_out[2] & uo_out[1]) | inject_rxd, ui_ovr[2:0]} : ui_ovr;
   wire [7:0]  uo_out;
   wire [7:0]  uio_out;
   wire [7:0]  uio_oe;

   tt_um_pettit_js_prism i_chip
   (
      .ui_in   ( ui_in      ),
      .uo_out  ( uo_out     ),
      .uio_in  ( uio_pmod   ),
      .uio_out ( uio_out    ),
      .uio_oe  ( uio_oe     ),
      .ena     ( 1'b1       ),
      .clk     ( clk        ),
      .rst_n   ( chip_rst_n )
   );

   // JC: the chip's uio, or the bridge's SPI master while it holds the bus
   // (CS uio[0], MOSI uio[1], MISO uio[2], SCLK uio[3]; uio[7:4] high)
   // or a B command's pins; in reset with the bus free, the latency straps
   // and every select high
   wire        raw_act;
   wire [7:0]  raw_out, raw_oe;
   wire [7:0]  spi_drive = {4'b1111, spi_sclk, 1'b1, spi_mosi, spi_cs_n};
   wire [7:0]  spi_oe    = 8'b1111_1011;
   wire [7:0]  strap_drive = {2'b11, 1'b1, latency[2], 1'b0, latency[1], latency[0], 1'b1};
   wire [7:0]  uio_pmod_out = spi_own ? (raw_act ? raw_out : spi_drive) : chip_rst_n ? uio_out : strap_drive;
   wire [7:0]  uio_pmod_oe  = spi_own ? (raw_act ? raw_oe  : spi_oe)    : chip_rst_n ? uio_oe  : 8'hff;

   genvar i;
   generate
      for (i = 0; i < 8; i = i + 1)
      begin : UIO
         assign uio_pmod[i] = uio_pmod_oe[i] ? uio_pmod_out[i] : 1'bz;
      end
   endgenerate

   // the pins as the host reads them, through one register (uio_pmod is asynchronous)
   reg  [47:0] pins;
   // host_reg[23:21]: one of the VGA checker's values in the spare 16 bits
   wire [15:0] vga_q;

   vga_check i_vga_check
   (
      .clk ( clk             ),
      .uo  ( uo_out          ),
      .sel ( host_reg[23:21] ),
      .q   ( vga_q           )
   );

   always @(posedge clk)
      pins <= {vga_q, ui_in, uio_oe, uio_pmod, uo_out};

   eth_prism #( .IP ( ETH_IP ), .TICKS_PER_US ( CLK_MHZ ) ) i_eth
   (
      .clk        ( clk          ),
      .rst_n      ( rst_n        ),
      .mii_rx_clk ( eth_rx_clk   ),
      .mii_rx_dv  ( eth_rx_dv    ),
      .mii_rx_er  ( eth_rxerr    ),
      .mii_rxd    ( eth_rxd      ),
      .mii_tx_clk ( eth_tx_clk   ),
      .mii_tx_en  ( eth_tx_en    ),
      .mii_txd    ( eth_txd      ),
      .host_reg   ( host_reg     ),
      .pins       ( pins         ),
      .chip_rst   ( ~chip_rst_n  ),
      .inject_rxd ( inject_rxd   ),
      .spi_own    ( spi_own      ),
      .spi_cs_n   ( spi_cs_n     ),
      .spi_sclk   ( spi_sclk     ),
      .spi_mosi   ( spi_mosi     ),
      .spi_miso   ( uio_pmod[2] ),
      .raw_act    ( raw_act      ),
      .raw_out    ( raw_out      ),
      .raw_oe     ( raw_oe       ),
      .bus_in     ( uio_pmod     ),
      .rx_act     ( eth_rx_act   ),
      .accepted   ( eth_accepted ),
      .tx_act     ( eth_tx_act   )
   );

   // LD0: a flash per frame, dimmed to an eighth
   reg  [20:0] act_r = 21'd0, act_g = 21'd0, act_b = 21'd0;
   reg  [2:0]  pwm   = 3'd0;

   always @(posedge clk)
   begin
      pwm   <= pwm + 1'b1;
      act_r <= eth_rx_act   ? 21'h1fffff : act_r - (act_r != 21'd0);
      act_g <= eth_accepted ? 21'h1fffff : act_g - (act_g != 21'd0);
      act_b <= eth_tx_act   ? 21'h1fffff : act_b - (act_b != 21'd0);
   end

   assign led0_r = (act_r != 21'd0) && pwm == 3'd0;
   assign led0_g = (act_g != 21'd0) && pwm == 3'd0;
   assign led0_b = (act_b != 21'd0) && pwm == 3'd0;

   assign uo_pmod      = uo_out;
   // host_reg[19]: the USB-UART listens to TinyQV's debug UART (uo_out[6],
   // clock / 16 baud: 3.75 Mbaud at 60 MHz) in place of the console on uo_out[0]
   // The console is the UART's transmit line itself, not uo_out[0], so it
   // stays up when a chroma claims that pin (the VGA PMOD takes all eight)
   wire        uart_tx = i_chip.i_peripherals.i_uart.uart_txd;
   assign uart_rxd_out = host_reg[19] ? uo_out[6] : uart_tx;
   assign led          = {~uart_txd_in, ~uo_out[0], ~chip_rst_n, locked};
endmodule
`default_nettype wire
