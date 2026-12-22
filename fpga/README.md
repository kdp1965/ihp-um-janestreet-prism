# PRISM + TinyQV on an FPGA

`arty_a7/` puts the chip's RTL (`src/`, unchanged) on a Digilent Arty A7-35T
(XC7A35T) with Vivado, with the PRISM test board (pcb/prism_test) on JA / JB / JC, or the Tiny
Tapeout QSPI Pmod alone on JB.  Status
2026-12-10: TinyQV runs `test/hello.hex` from the Pmod's flash at 60 MHz and
prints on the USB-UART; PRISM itself has not been exercised on the board.
`arty_a7/build/prism_arty_h60.bit` (2026-12-22) is the current build: the
usb-fs RTL (NRZI receive / transmit for USB full speed, CFG3[31:30], the
recoverer's minimum strobe spacing, the forced-SE0 hook for the host chroma)
with the test board's Pmod order; setup -2.74 ns at the slow corner like the
builds before it, fine on the bench at room temperature.  `prism_arty_h48.bit`
is the same RTL at 48 MHz (4 clocks per USB bit, -0.49 ns, the Ethernet chroma
needs 60), `prism_arty_gap1.bit` the 48 MHz device-only build that confirmed the
strobe-spacing fix, and `bitstreams/prism_arty_usbfs.bit` (2026-12-20) the
usb-fs device RTL before those fixes.  `prism_arty_testboard.bit` (2026-12-19) is the main RTL
before it: the 60 MHz RTL with the Pmods in the PRISM test board's order (JA
`uo_out`, JB `uio`, JC `ui_in`).  On the test board it identified the W25Q128
and both APS6404L, ran hello and dma_verify (24/24) and booted NuttX with the
VGA checker at 525 lines.  `prism_arty_rtl60.bit` (2026-12-18) is the same RTL
with the earlier Pmod order (JA `ui_in`, JB `uo_out`, JC `uio`, the Tiny
Tapeout QSPI Pmod on JC), verified with hello, dma_verify, the NuttX console
and vgademo.  `prism_arty_rewind60c.bit` is the build before that, with
TinyQV's 64 MHz constants.

What differs from the chip:

- The two IHP 512 x 32 SRAMs are block RAM (`fpga_sram.v`).
- TinyQV's four technology-dependent files take their plain edge-triggered
  branches (`tinyqv_fpga.v`), as on its iCE40 builds.
- PRISM's latches (the eight CFGMEM macros, the FIFO rows, the loader) are
  the RTL's behavioural `SIM` branches, which Vivado maps to LDCE latch
  cells: 4,352 of them, their enables on global clock buffers.  The shard
  configuration registers are flops (`SYNTH_FPGA`).
- Vivado refuses `input clk` without a net type under `default_nettype none`:
  the build works from a copy of `src/` in `build/src` with that directive
  removed.
- Clock: the 100 MHz oscillator through an MMCM, `CLK_MHZ` = 60 (default),
  64, 50, 40 or 32.  The UART's reset divider, the debug UART and the
  microsecond tick are set for 60 MHz; at another CLK_MHZ the USB-UART
  baud rate, the debug port and mtime scale with it.
- Timing: `prism_arty_mcp.tcl` is `src/base.sdc`'s project exceptions on the
  Vivado netlist.  60 MHz does not close at the slow corner (-1L part): -2.0
  to -2.9 ns over nine builds (`sweep.tcl`, the `PRISM_*` knobs of
  `build.tcl`), on PRISM's single-cycle path from the datapath counters and
  shard configuration to the SRAM FIFO's enables, about 22 logic levels,
  three quarters routing.  The board passes the programs below at 60 MHz at
  room temperature all the same.

Pins (`prism_arty.v`, `prism_arty.xdc`): JA `uo_out`, JB `uio` (the QSPI
memories), JC `ui_in` (the test board's P3, P2, P1; before 2026-12-19: JA
`ui_in`, JB `uo_out`, JC `uio`), USB-UART = TinyQV's UART (rx ANDed into `ui_in[7]`,
`uo_out[0]` tx), RESET button, LD4 locked, LD5 chip in reset, LD6 tx, LD7
rx, LD0 Ethernet activity.

Build (Vivado 2024.1 on andromeda; `HOST` in the Makefile):

    make -C fpga/arty_a7 lint            # Verilator, no Vivado
    make -C fpga/arty_a7 remote-bit      # sync, synthesize, place, route (~20 min)
    make -C fpga/arty_a7 remote-prog     # program the board (volatile)
    make -C fpga/arty_a7 remote-reports  # fetch the reports into build/

## The host port over Ethernet

The board's Ethernet PHY is a host port (`eth_prism.v`: 192.168.1.200, UDP
port 14500), not the chip's own bit-banged Ethernet.  The MAC and IP stack
are the LISA Arty build's, unchanged; `prism_eth_app.v` is derived from its
command layer.  `prism_eth.py` is the client (run it on a wired host: the
Mac on wifi got no ARP answer, andromeda does):

    prism_eth.py read                       # uo_out, uio, uio_oe, ui_in, flags
    prism_eth.py flash id | read <addr> <n> | write <file> [base]
    prism_eth.py run [latency]              # set the Pmod up for TinyQV, restart the chip
    prism_eth.py ui <value> <mask>          # drive ui_in bits from the host
    prism_eth.py reset

- `X` / `T` / `Y`: the chip is held in reset and the bridge runs single-SPI
  transactions on the flash; a 14.8 KB image erases, programs and verifies in
  0.3 s.
- `B`: bit-bangs the eight uio pins.  `run` uses it for what the demo
  board's RP2040 does before TinyQV starts: both PSRAMs into QPI mode (35h)
  and the flash into continuous quad read (EBh, mode bits A0h).
- In reset the wrapper drives TinyQV's read-latency straps on SD2..SD0;
  latency 1 works on this board.

Opening the USB-UART resets the board (the Arty's JP2 ties DTR to RESET):
open the port first, then write the flash and `run`.

    hello.hex at 60 MHz, latency 1 (2026-12-10):
    Hello, world! / Hello 3 / Hello 36 / Cycles 13138, time 1642, instret 3144

Not done: the LISA bridge's cocotb testbench is not ported; the PSRAMs and
PRISM are untested on the board; the Pmod's flash held a LISA image, whose
first 64 KB block is saved on andromeda as `flash_block0_backup.bin`.

## Board tests

`board_test.py <image> [console|debug|loop] [seconds]` (on the machine the
board is cabled to) flashes a program over Ethernet, restarts TinyQV and
prints its output.  `debug` switches the USB-UART to the debug UART
(`uo_out[6]`, 3.75 Mbaud at 60 MHz; host register bit 19); `loop` adds the
10BASE-T loopback inside the FPGA (`ui_in[3]` = `uo_out[1]` while
`uo_out[2]`; bit 20) and the frame generator: `eth_inject.v` in the bridge
plays line bytes the host loaded (`J` packets: `inject_load`, `inject_fire`
in `prism_eth.py`) onto `ui_in[3]`, Manchester coded, and `board_test.py`
fires the ring test's three frames (the second with a wrong FCS) when the
program prints "ETH INJECT".  The three *_verify programs turn the link
pulses off; `ethwire` and `ethsniff` leave timer 2 running (16 ms) so a
real partner on the test board's RJ45 brings the link up.  At 60 MHz,
build at -2.26 ns:

| program | mode | result |
|---|---|---|
| hello | console | prints |
| dma_verify | debug | pass=24 fail=0 |
| txdma_verify | debug | pass=35 fail=0 |
| ethtx_verify | debug | pass=12 fail=0 |
| sdk_check | debug | pass=51 fail=0 |
| ethloop_verify | loop | pass=26 fail=0 |
| ethring_verify | loop | pass=30 fail=0 (the "ETH INJECT" frames come from the bridge's generator) |
| ethwire | debug | link pulses on, one broadcast frame a second for a real line (2026-12-20: a switch links at 10 Mbit, the frames reach a tcpdump on the LAN) |
| ethsniff | debug | eth_rx + RX DMA ring on a real line: 41/41 LAN frames crc=OK in 25 s on the PRISM test board's RJ45 |
| usbdev | debug | usb_ls on the test board's J_USB: a Mac enumerates "PRISM USB LS device" (2026-12-20, through a USB-C adapter's hub); re-plug the cable after a reload, the pull-up hides the reset from the host |
| usbdev_fs | debug | usb_fs (the NRZI front end, CFG3[31:30]) on J_USB with the 1.5 k pull-up on D+ (R50 1.5 k, both J13 jumpers, JP_USB_PU open): a Mac enumerates "PRISM USB FS device" at full speed (2026-12-20), 64-byte endpoint 0 on the SRAM FIFO; re-plug after a reload |
| usbdev_fs at 48 MHz, NuttX usbfs | debug | the 48 MHz bitstream NAKed ~25 INs and went silent until the recoverer's minimum strobe spacing (2026-12-21, log item 43); with it, and the chroma's "packet ready" bit, NuttX's CDC ACM console runs nsh at 48 and 60 MHz (2250-byte transcripts complete) |
| usbhost_fs | debug | usb_fs_host with the test board in host mode (USBH power jumper on, `build/prism_arty_h60.bit`): bus reset, SOFs, full enumeration of an FTDI TTL232R-3V3 (157 transactions, 0 timeouts), FTDI set-up and 115200 bulk loopback 59/59 over the cable's TX-to-RX wire (2026-12-22); a 16 GB thumb drive enumerated and its boot sector read over bulk-only SCSI in 19.6 ms (MBR, one FAT32 partition); `make CLK_MHZ=48` for the 48 MHz bitstream |
