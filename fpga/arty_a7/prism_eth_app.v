// The Arty's host port over UDP for the PRISM / TinyQV build: the QSPI
// Pmod's flash bus, the chip's pins as the host sees them, and a host
// override of ui_in.  Derived from the LISA build's ttlc_eth_app.v (the
// SPI engine, the reply logic and the datagram format are that file's,
// tested there on the board and in its testbench); the 48-bit input and
// output registers carry this board's signals instead of the TTLC chains.
// A datagram to UDP_PORT is a command byte and, for I, six bytes:
//
//    I b0..b5   set the host register (little-endian): b0 the ui_in
//               override value, b1 its mask (a 1 bit takes that ui_in bit
//               from b0 instead of the ui_in Pmod); b2..b5 spare
//    R          read
//    S          subscribe: send an E datagram to this sender whenever the
//               observed pins change (at most one every EVENT_GAP_US)
//    U          unsubscribe
//    X          take the QSPI Pmod's flash bus: the chip is held in reset
//               and the bridge drives CS, SCLK and MOSI (uio[0], [3], [1])
//               and reads MISO (uio[2]); uio[7:4] (SD2 / SD3 = WP# / HOLD#,
//               the PSRAM selects) are held high.  Released by Y, or 5 s
//               after the last X or T (the host died)
//    Y          give the bus back to the chip (which restarts)
//    T b0..bn   one SPI transaction while the bus is held: CS low, the
//               bytes out on MOSI (mode 0, clk/4), CS high; answered with
//               'T' and the n bytes read on MISO.  n up to 1024: a page
//               program (02 + address + 256 bytes) or a 1020-byte read
//               (03 + address + 1020 dummies) is one datagram
//    B oe b1..bn  bit-bang the eight uio pins while the bus is held, for
//               what single SPI cannot do (the quad address phase that
//               puts the flash into continuous read, the PSRAM selects on
//               uio[6] / uio[7]): oe is the output-enable mask for the
//               whole command, each following byte is the pin state for
//               one step of two clocks.  Answered with 'B', the pins as
//               they were before the first step, then the pins sampled at
//               the end of each step.  The bus goes back to its idle state
//               (all selects high, SCLK low) when the command ends.  Added
//               for TinyQV 2026-12-10; not in the LISA original
//
// Every other datagram is answered with the 20-byte status below, type
// S; an event is the same with type E.  Little-endian throughout.
//
//    0      'S' or 'E'
//    1      flags: bit 0 subscribed, bit 1 the chip is in reset, bit 2 the
//           flash bus is held, bits 7:4 this format's version, 3
//    2..5   microseconds since reset
//    6..11  the pins: uo_out, uio (the uio Pmod pins), uio_oe, ui_in (as the
//           chip sees it), two spare bytes
//    12..17 the host register
//    18..19 events sent
module prism_eth_app
#(
   parameter TICKS_PER_US = 60,
   parameter EVENT_GAP_US = 100
)
(
   input  wire          clk,
   input  wire          rst_n,

   input  wire          udp_rx_strobe,
   input  wire [7:0]    udp_rx_byte,
   input  wire          udp_rx_first,
   input  wire          udp_rx_last,
   input  wire [47:0]   udp_rx_src_mac,
   input  wire [31:0]   udp_rx_src_ip,
   input  wire [15:0]   udp_rx_src_port,

   output reg           udp_tx_start,
   output wire [10:0]   udp_tx_len,
   input  wire [10:0]   udp_tx_idx,
   output wire [7:0]    udp_tx_byte,
   output reg  [47:0]   udp_tx_dst_mac,
   output reg  [31:0]   udp_tx_dst_ip,
   output reg  [15:0]   udp_tx_dst_port,
   input  wire          udp_tx_ready,

   output reg  [47:0]   host_reg,       // the host register (ui_in override)
   input  wire [47:0]   pins,           // the observed pins
   input  wire          chip_rst,       // the chip is in reset

   // the flash bus while it is held (spi_own)
   output reg           spi_own,
   output reg           spi_cs_n,
   output reg           spi_sclk,
   output reg           spi_mosi,
   input  wire          spi_miso,

   // the B command: the eight uio pins driven directly
   output wire          raw_act,
   output reg  [7:0]    raw_out,
   output reg  [7:0]    raw_oe,
   input  wire [7:0]    bus_in
);

   localparam [3:0]  VERSION = 4'd3;
   localparam        SPI_HALF = 2;     // clocks per half SCLK period: clk/4
   localparam [22:0] OWN_TIMEOUT_US = 23'd5000000;

   // microseconds
   reg  [7:0]     us_div;
   reg  [31:0]    us;
   wire           us_tick = us_div == TICKS_PER_US - 1;

   always @(posedge clk or negedge rst_n)
   begin
      if (!rst_n)
      begin
         us_div <= 8'h0;
         us     <= 32'h0;
      end
      else
      begin
         us_div <= us_tick ? 8'h0 : us_div + 1'b1;
         if (us_tick)
            us <= us + 1'b1;
      end
   end

   // the command
   reg  [7:0]     cmd;
   reg  [2:0]     argn;
   reg  [47:0]    arg;
   reg            reply;           // a status datagram is owed to rep_*
   reg  [47:0]    rep_mac;
   reg  [31:0]    rep_ip;
   reg  [15:0]    rep_port;
   reg            subscribed;
   reg  [47:0]    sub_mac;
   reg  [31:0]    sub_ip;
   reg  [15:0]    sub_port;
   reg  [47:0]    last_out;        // the pins as last reported
   reg  [15:0]    events;
   reg  [15:0]    gap;             // microseconds until the next event may go
   reg  [159:0]   tx_vec;

   // the SPI transaction: the bytes to send, the bytes read, the engine
   reg  [7:0]     tbuf [0:1023];
   reg  [7:0]     rbuf [0:1023];
   reg  [10:0]    tcnt;            // bytes of the T command stored
   reg  [10:0]    tlen;            // bytes of the transaction
   reg            t_go;            // a transaction to run
   reg            t_busy;
   reg            t_done;          // the reply is owed
   reg  [10:0]    t_idx;
   reg  [2:0]     t_bit;
   reg  [1:0]     t_div;
   reg  [7:0]     t_sh;            // the byte going out
   reg  [7:0]     t_in;            // the byte coming in
   reg  [2:0]     t_state;
   reg            t_raw;           // the transaction is a B (bit-bang), else a T
   reg            reply_t;         // the reply owed is a T (else a status)
   reg  [22:0]    own_us;          // microseconds since the last X or T
   localparam [2:0] T_IDLE = 3'd0, T_LOW = 3'd1, T_HIGH = 3'd2, T_END = 3'd3, T_RAW = 3'd4;
   assign raw_act = t_busy && t_raw;

   wire [7:0]     cmd_now = udp_rx_first ? udp_rx_byte : cmd;
   wire [7:0]     flags   = {VERSION, 1'b0, spi_own, chip_rst, subscribed};
   wire           change  = subscribed && pins != last_out && gap == 16'h0;
   wire [10:0]    t_rd    = udp_tx_idx - 11'd1;

   assign udp_tx_len  = reply_t ? tlen + 11'd1 : 11'd20;
   assign udp_tx_byte = reply_t ? (udp_tx_idx == 11'd0 ? (t_raw ? 8'h42 : 8'h54) : rbuf[t_rd[9:0]]) :
                        udp_tx_idx < 11'd20 ? tx_vec[udp_tx_idx[4:0] * 8 +: 8] : 8'h00;

   always @(posedge clk or negedge rst_n)
   begin
      if (!rst_n)
      begin
         cmd          <= 8'h0;
         argn         <= 3'h0;
         arg          <= 48'h0;
         reply        <= 1'b0;
         subscribed   <= 1'b0;
         host_reg      <= 48'h0;
         last_out     <= 48'h0;
         events       <= 16'h0;
         gap          <= 16'h0;
         udp_tx_start <= 1'b0;
         tx_vec       <= 160'h0;
         tcnt         <= 11'h0;
         tlen         <= 11'h0;
         t_go         <= 1'b0;
         reply_t      <= 1'b0;
         t_raw        <= 1'b0;
         spi_own      <= 1'b0;
         own_us       <= 23'h0;
      end
      else
      begin
         udp_tx_start <= 1'b0;
         t_go         <= 1'b0;
         if (us_tick && gap != 16'h0)
            gap <= gap - 1'b1;
         // the bus is given back when the host goes quiet
         if (us_tick && spi_own && own_us != OWN_TIMEOUT_US)
            own_us <= own_us + 1'b1;
         if (spi_own && own_us == OWN_TIMEOUT_US && !t_busy)
            spi_own <= 1'b0;

         if (udp_rx_strobe)
         begin
            if (udp_rx_first)
            begin
               cmd  <= udp_rx_byte;
               argn <= 3'h0;
               tcnt <= 11'h0;
            end
            else
            begin
               if (argn != 3'd6)
               begin
                  arg  <= {udp_rx_byte, arg[47:8]};
                  argn <= argn + 1'b1;
                  if (argn == 3'd5 && cmd == 8'h49)             // I: this byte completes the six
                     host_reg <= {udp_rx_byte, arg[47:8]};
               end
               if ((cmd == 8'h54 || cmd == 8'h42) && tcnt != 11'd1024)   // T, B: the bytes to send
               begin
                  tbuf[tcnt[9:0]] <= udp_rx_byte;
                  tcnt <= tcnt + 1'b1;
               end
            end
            if (udp_rx_last)
            begin
               rep_mac  <= udp_rx_src_mac;
               rep_ip   <= udp_rx_src_ip;
               rep_port <= udp_rx_src_port;
               reply    <= 1'b1;                                // a status, unless a T runs
               case (cmd_now)
                  8'h53:                                        // S
                  begin
                     subscribed <= 1'b1;
                     sub_mac    <= udp_rx_src_mac;
                     sub_ip     <= udp_rx_src_ip;
                     sub_port   <= udp_rx_src_port;
                  end
                  8'h55: subscribed <= 1'b0;                   // U
                  8'h58:                                        // X: take the bus
                  begin
                     spi_own <= 1'b1;
                     own_us  <= 23'h0;
                  end
                  8'h59: if (!t_busy) spi_own <= 1'b0;          // Y: give it back
                  8'h54, 8'h42:                                 // T, B
                     if (spi_own && !t_busy && !t_done && !udp_rx_first)
                     begin
                        tlen   <= tcnt + 1'b1;                  // this byte included
                        t_raw  <= cmd_now == 8'h42;
                        t_go   <= 1'b1;
                        own_us <= 23'h0;
                        reply  <= 1'b0;                         // the T reply comes when it is done
                     end
                  default: ;
               endcase
            end
         end

         if (udp_tx_ready && t_done)
         begin
            udp_tx_start    <= 1'b1;
            reply_t         <= 1'b1;
            udp_tx_dst_mac  <= rep_mac;
            udp_tx_dst_ip   <= rep_ip;
            udp_tx_dst_port <= rep_port;
         end
         else if (udp_tx_ready && (reply || change))
         begin
            udp_tx_start    <= 1'b1;
            reply_t         <= 1'b0;
            udp_tx_dst_mac  <= reply ? rep_mac  : sub_mac;
            udp_tx_dst_ip   <= reply ? rep_ip   : sub_ip;
            udp_tx_dst_port <= reply ? rep_port : sub_port;
            tx_vec          <= {reply ? events : events + 1'b1, host_reg, pins, us, flags, reply ? 8'h53 : 8'h45};
            last_out        <= pins;
            if (reply)
               reply <= 1'b0;
            else
            begin
               events <= events + 1'b1;
               gap    <= EVENT_GAP_US;
            end
         end
      end
   end

   // The SPI engine: mode 0 at clk / (2 x SPI_HALF).  MOSI changes while
   // SCLK is low and the flash samples it on the rise; MISO is sampled on
   // the rise too (the flash drives it after the fall).
   always @(posedge clk or negedge rst_n)
   begin
      if (!rst_n)
      begin
         t_state  <= T_IDLE;
         t_busy   <= 1'b0;
         spi_cs_n <= 1'b1;
         spi_sclk <= 1'b0;
         spi_mosi <= 1'b0;
         t_idx    <= 11'h0;
         t_bit    <= 3'h0;
         t_div    <= 2'h0;
         raw_out  <= 8'hff;
         raw_oe   <= 8'h00;
      end
      else
      begin
         case (t_state)
            T_IDLE:
            begin
               spi_sclk <= 1'b0;
               if (t_go)
               begin
                  t_busy   <= 1'b1;
                  spi_cs_n <= 1'b0;
                  t_idx    <= 11'h0;
                  t_bit    <= 3'd7;
                  t_div    <= 2'h0;
                  t_sh     <= tbuf[0];
                  t_state  <= T_LOW;
                  if (t_raw)                         // B: the mask, the pins as they are, then the steps
                  begin
                     spi_cs_n <= 1'b1;
                     raw_oe   <= 8'h00;
                     raw_out  <= 8'hff;
                     rbuf[0]  <= bus_in;
                     t_idx    <= 11'd1;
                     t_state  <= tlen == 11'd1 ? T_END : T_RAW;
                  end
               end
            end

            T_RAW:                                   // one byte on the pins for SPI_HALF clocks
            begin
               raw_oe  <= tbuf[0];
               raw_out <= tbuf[t_idx[9:0]];
               t_div   <= t_div + 1'b1;
               if (t_div == SPI_HALF - 1)
               begin
                  t_div <= 2'h0;
                  rbuf[t_idx[9:0]] <= bus_in;
                  t_idx <= t_idx + 1'b1;
                  if (t_idx + 1'b1 == tlen)
                     t_state <= T_END;
               end
            end

            T_LOW:                                   // SCLK low: the bit on MOSI
            begin
               spi_mosi <= t_sh[7];
               t_div    <= t_div + 1'b1;
               if (t_div == SPI_HALF - 1)
               begin
                  t_div    <= 2'h0;
                  spi_sclk <= 1'b1;
                  t_in     <= {t_in[6:0], spi_miso};
                  t_state  <= T_HIGH;
               end
            end

            T_HIGH:
            begin
               t_div <= t_div + 1'b1;
               if (t_div == SPI_HALF - 1)
               begin
                  t_div    <= 2'h0;
                  spi_sclk <= 1'b0;
                  t_sh     <= {t_sh[6:0], 1'b0};
                  t_bit    <= t_bit - 1'b1;
                  t_state  <= T_LOW;
                  if (t_bit == 3'd0)
                  begin
                     rbuf[t_idx[9:0]] <= t_in;
                     t_idx <= t_idx + 1'b1;
                     t_bit <= 3'd7;
                     t_sh  <= tbuf[t_idx[9:0] + 10'd1];
                     if (t_idx + 1'b1 == tlen)
                        t_state <= T_END;
                  end
               end
            end

            T_END:                                   // SCLK low a half period, then CS high
            begin
               t_div <= t_div + 1'b1;
               if (t_div == SPI_HALF - 1)
               begin
                  spi_cs_n <= 1'b1;
                  t_busy   <= 1'b0;
                  t_state  <= T_IDLE;
                  raw_oe   <= 8'h00;
               end
            end
            default: t_state <= T_IDLE;
         endcase
      end
   end

   // the T reply once the transaction has ended
   always @(posedge clk or negedge rst_n)
   begin
      if (!rst_n)
         t_done <= 1'b0;
      else if (t_busy && t_state == T_END && t_div == SPI_HALF - 1)
         t_done <= 1'b1;
      else if (udp_tx_ready && t_done)
         t_done <= 1'b0;
   end

endmodule
