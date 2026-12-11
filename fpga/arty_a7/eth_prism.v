// The Arty's host port: the MII MAC, the IP endpoint and the command app
// together, from the PHY's pins to the host register, the observed pins
// and, while the host holds it, the QSPI Pmod's flash bus.  eth_mii_mac.v,
// eth_ipstack.v and eth_crc32_byte.v are the LISA build's, unchanged.
module eth_prism
#(
   parameter [47:0]  MAC          = 48'h02_4c_49_53_41_00,
   parameter [31:0]  IP           = {8'd192, 8'd168, 8'd1, 8'd200},
   parameter [15:0]  UDP_PORT     = 16'd14500,
   parameter         TICKS_PER_US = 60,
   parameter         EVENT_GAP_US = 100
)
(
   input  wire          clk,
   input  wire          rst_n,

   input  wire          mii_rx_clk,
   input  wire          mii_rx_dv,
   input  wire          mii_rx_er,
   input  wire [3:0]    mii_rxd,
   input  wire          mii_tx_clk,
   output wire          mii_tx_en,
   output wire [3:0]    mii_txd,

   output wire [47:0]   host_reg,
   input  wire [47:0]   pins,
   input  wire          chip_rst,

   output wire          inject_rxd,     // eth_inject.v: frames for the chip's ui_in[3]
   output wire          spi_own,        // the bridge holds the QSPI Pmod's flash bus
   output wire          spi_cs_n,
   output wire          spi_sclk,
   output wire          spi_mosi,
   input  wire          spi_miso,
   output wire          raw_act,        // a B command drives the uio pins directly
   output wire [7:0]    raw_out,
   output wire [7:0]    raw_oe,
   input  wire [7:0]    bus_in,

   output wire          rx_act,         // pulses: any frame, one for us, one sent
   output wire          accepted,
   output wire          tx_act
);

   wire           rx_valid;
   wire [10:0]    rx_len;
   wire [10:0]    rx_addr;
   wire [7:0]     rx_data;
   wire           rx_done;
   wire           tx_we;
   wire [10:0]    tx_addr;
   wire [7:0]     tx_data;
   wire           tx_start;
   wire [10:0]    tx_len;
   wire           tx_busy;

   wire           udp_rx_strobe;
   wire [7:0]     udp_rx_byte;
   wire           udp_rx_first;
   wire           udp_rx_last;
   wire [47:0]    udp_rx_src_mac;
   wire [31:0]    udp_rx_src_ip;
   wire [15:0]    udp_rx_src_port;
   wire           udp_tx_start;
   wire [10:0]    udp_tx_len;
   wire [10:0]    udp_tx_idx;
   wire [7:0]     udp_tx_byte;
   wire [47:0]    udp_tx_dst_mac;
   wire [31:0]    udp_tx_dst_ip;
   wire [15:0]    udp_tx_dst_port;
   wire           udp_tx_ready;

   eth_mii_mac mac
   (
      .clk        ( clk        ),
      .rst_n      ( rst_n      ),
      .mii_rx_clk ( mii_rx_clk ),
      .mii_rx_dv  ( mii_rx_dv  ),
      .mii_rx_er  ( mii_rx_er  ),
      .mii_rxd    ( mii_rxd    ),
      .mii_tx_clk ( mii_tx_clk ),
      .mii_tx_en  ( mii_tx_en  ),
      .mii_txd    ( mii_txd    ),
      .rx_valid   ( rx_valid   ),
      .rx_len     ( rx_len     ),
      .rx_addr    ( rx_addr    ),
      .rx_data    ( rx_data    ),
      .rx_done    ( rx_done    ),
      .tx_we      ( tx_we      ),
      .tx_addr    ( tx_addr    ),
      .tx_data    ( tx_data    ),
      .tx_start   ( tx_start   ),
      .tx_len     ( tx_len     ),
      .tx_busy    ( tx_busy    ),
      .rx_act     ( rx_act     ),
      .tx_act     ( tx_act     )
   );

   eth_ipstack #( .MAC(MAC), .IP(IP), .UDP_PORT(UDP_PORT) ) stack
   (
      .clk             ( clk             ),
      .rst_n           ( rst_n           ),
      .rx_valid        ( rx_valid        ),
      .rx_len          ( rx_len          ),
      .rx_addr         ( rx_addr         ),
      .rx_data         ( rx_data         ),
      .rx_done         ( rx_done         ),
      .tx_we           ( tx_we           ),
      .tx_addr         ( tx_addr         ),
      .tx_data         ( tx_data         ),
      .tx_start        ( tx_start        ),
      .tx_len          ( tx_len          ),
      .tx_busy         ( tx_busy         ),
      .udp_rx_strobe   ( udp_rx_strobe   ),
      .udp_rx_byte     ( udp_rx_byte     ),
      .udp_rx_first    ( udp_rx_first    ),
      .udp_rx_last     ( udp_rx_last     ),
      .udp_rx_src_mac  ( udp_rx_src_mac  ),
      .udp_rx_src_ip   ( udp_rx_src_ip   ),
      .udp_rx_src_port ( udp_rx_src_port ),
      .udp_tx_start    ( udp_tx_start    ),
      .udp_tx_len      ( udp_tx_len      ),
      .udp_tx_idx      ( udp_tx_idx      ),
      .udp_tx_byte     ( udp_tx_byte     ),
      .udp_tx_dst_mac  ( udp_tx_dst_mac  ),
      .udp_tx_dst_ip   ( udp_tx_dst_ip   ),
      .udp_tx_dst_port ( udp_tx_dst_port ),
      .udp_tx_ready    ( udp_tx_ready    ),
      .accepted        ( accepted        )
   );

   prism_eth_app #( .TICKS_PER_US(TICKS_PER_US), .EVENT_GAP_US(EVENT_GAP_US) ) app
   (
      .clk             ( clk             ),
      .rst_n           ( rst_n           ),
      .udp_rx_strobe   ( udp_rx_strobe   ),
      .udp_rx_byte     ( udp_rx_byte     ),
      .udp_rx_first    ( udp_rx_first    ),
      .udp_rx_last     ( udp_rx_last     ),
      .udp_rx_src_mac  ( udp_rx_src_mac  ),
      .udp_rx_src_ip   ( udp_rx_src_ip   ),
      .udp_rx_src_port ( udp_rx_src_port ),
      .udp_tx_start    ( udp_tx_start    ),
      .udp_tx_len      ( udp_tx_len      ),
      .udp_tx_idx      ( udp_tx_idx      ),
      .udp_tx_byte     ( udp_tx_byte     ),
      .udp_tx_dst_mac  ( udp_tx_dst_mac  ),
      .udp_tx_dst_ip   ( udp_tx_dst_ip   ),
      .udp_tx_dst_port ( udp_tx_dst_port ),
      .udp_tx_ready    ( udp_tx_ready    ),
      .host_reg        ( host_reg        ),
      .pins            ( pins            ),
      .chip_rst        ( chip_rst        ),
      .spi_own         ( spi_own         ),
      .spi_cs_n        ( spi_cs_n        ),
      .spi_sclk        ( spi_sclk        ),
      .spi_mosi        ( spi_mosi        ),
      .spi_miso        ( spi_miso        ),
      .raw_act         ( raw_act         ),
      .raw_out         ( raw_out         ),
      .raw_oe          ( raw_oe          ),
      .bus_in          ( bus_in          )
   );

   eth_inject inject
   (
      .clk           ( clk           ),
      .rst_n         ( rst_n         ),
      .udp_rx_strobe ( udp_rx_strobe ),
      .udp_rx_byte   ( udp_rx_byte   ),
      .udp_rx_first  ( udp_rx_first  ),
      .udp_rx_last   ( udp_rx_last   ),
      .rxd           ( inject_rxd    ),
      .busy          (               )
   );

endmodule
