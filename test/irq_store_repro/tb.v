`default_nettype none
`timescale 1ns / 100ps
// The reproducer judged at the chip's pins only, so it runs on the RTL and
// on a hardened netlist alike.
//   taken    interrupts the handler has counted (uo_out[5:2], 4 bits, unwrapped;
//            uo_out[6] is the debug UART's pin and uo_out[1:0] the UART's)
//   HANG     the flash is not selected for 4000 clocks (the core has stopped fetching)
//   +pair    at every end of a PSRAM A write, word 1 - word 0 of the stored pair
//            must be 0x11111111 (the loop adds 1 to both before each sw2)
module tb;
  reg clk = 0, rst_n = 1, in0 = 0;
  wire [7:0] uo_out, uio_out, uio_oe;
  wire [3:0] buffered;
  reg  [19:0] data_buffer;
  always @(posedge clk) data_buffer <= {data_buffer[15:0], buffered};
  wire [3:0] qin = rst_n ? data_buffer[3:0] : 4'b0001;      // read latency 1
  wire [7:0] uio_in = {2'b00, qin[3:2], 1'b0, qin[1:0], 1'b0};
  tt_um_pettit_js_prism dut (.ui_in({7'h40, in0}), .uo_out(uo_out), .uio_in(uio_in), .uio_out(uio_out),
      .uio_oe(uio_oe), .ena(1'b1), .clk(clk), .rst_n(rst_n));
  sim_qspi_pmod #(.INIT_FILE("repro.hex")) qspi (
    .qspi_data_in({uio_out[5:4], uio_out[2:1]} & {uio_oe[5:4], uio_oe[2:1]}), .qspi_data_out(buffered), .qspi_clk(uio_out[3]),
    .qspi_flash_select(uio_out[0]), .qspi_ram_a_select(uio_out[6]), .qspi_ram_b_select(uio_out[7]));
  always #8 clk = ~clk;
  integer cyc = 0, idle = 0, period = 301, n = 0, maxcyc, taken = 0, pair = 0, bad = 0, writes = 0;
  reg [3:0] last = 0, seen = 0; integer hold = 0; reg ra_d = 1; reg started = 0;
  wire [31:0] w0 = {qspi.ram_a[13'h803], qspi.ram_a[13'h802], qspi.ram_a[13'h801], qspi.ram_a[13'h800]};
  wire [31:0] w1 = {qspi.ram_a[13'h807], qspi.ram_a[13'h806], qspi.ram_a[13'h805], qspi.ram_a[13'h804]};
  initial begin
    if (!$value$plusargs("maxcyc=%d", maxcyc)) maxcyc = 2000000;
    if (!$value$plusargs("pair=%d", pair)) pair = 0;
    repeat (2) @(posedge clk); #1 rst_n = 0; repeat (10) @(posedge clk); #1 rst_n = 1;
    repeat (400) @(posedge clk); started = 1;
    forever begin                       // a pulse on in0 every 'period' clocks, the period creeping
      #1 in0 = 1; repeat (8) @(posedge clk); #1 in0 = 0;
      repeat (period) @(posedge clk); period = period == 420 ? 301 : period + 1; n = n + 1;
    end
  end
  always @(posedge clk) begin
    cyc <= cyc + 1;
    idle <= (uio_out[0] === 1'b0) ? 0 : idle + 1;
    // the byte is written a nibble at a time: take a value once it has held 16 clocks
    seen <= uo_out[5:2];
    hold <= (uo_out[5:2] === seen) ? (hold < 16 ? hold + 1 : hold) : 0;
    if (!started)
      last <= seen;
    else if (hold == 15 && seen !== last && ^seen !== 1'bx) begin
      taken <= taken + ((seen - last) & 4'hf); last <= seen;
    end
    ra_d <= uio_out[6];
    if (pair != 0 && started && uio_out[6] === 1'b1 && ra_d === 1'b0) begin
      writes <= writes + 1;
      if (w1 - w0 !== 32'h11111111) begin
        bad <= bad + 1;
        if (bad < 5) $display("PAIR: cycle %0d w0 %h w1 %h", cyc, w0, w1);
      end
    end
    if (idle == 4000) begin
      $display("HANG: no flash fetch since cycle %0d; %0d pulses sent, %0d interrupts taken; flash/ramA/ramB select_n %b%b%b",
               cyc - 4000, n, taken, uio_out[0], uio_out[6], uio_out[7]);
      $finish;
    end
    if (cyc == maxcyc) begin
      $display("%s: %0d clocks, %0d pulses sent, %0d interrupts taken, stored pair %h %h%s",
               (taken >= n - 1 && taken <= n + 1 && bad == 0) ? "OK" : "FAIL", cyc, n, taken, w0, w1,
               pair != 0 ? (bad == 0 ? ", every stored pair consistent" : ", INCONSISTENT pairs") : "");
      if (pair != 0) $display("    %0d PSRAM A transactions checked, %0d inconsistent", writes, bad);
      $finish;
    end
  end
endmodule
