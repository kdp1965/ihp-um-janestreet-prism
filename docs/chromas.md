# The chroma library

A **chroma** is a protocol written as a Verilog state machine and compiled
into PRISM's state table.  This document describes each chroma in
`chromas/`: what it does, which pins it uses, which parts of the datapath
it relies on, how the host drives it, and how it has been verified.

For what PRISM is and how a chroma is written, compiled and loaded, start
with the [README](../README.md).  For the exact meaning of every input,
output and configuration bit, see the datasheet, [info.md](info.md).  The
authoritative description of each chroma is the comment at the top of its
source file.

Every chroma also exists as OCaml / Hardcaml source in
[chromas_hardcaml/](../chromas_hardcaml/README.md), compiled by the
Hardcaml compiler of the `hardcaml-prism` repository into the same table
files; `make equiv` there proves the two tables of every chroma cycle
equivalent.

## How to read the entries

**Pins.**  `ui_in[n]` is PRISM input n and `uo_out[n]` an output pin.  A
chroma's pin choice is a default: inputs are selected by its state table
and outputs by its pin-routing word, so both can be moved.

**Machine.**  "One shard" means the chroma fits in 16 states and uses one
FIFO, so two such chromas can run at once with PRISM fractured.
"Unfractured" means it uses shard 0 with both FIFOs: FIFO B (written by the
host) for bytes to send and FIFO A (read by the host) for bytes received.

**Checking a chroma.**  `make -C chromas lint` (or `python3
chromas/chroma_check.py chroma_<name>.v`) parses every chroma's source and
its compiled table and reports what the compiler does not: states with
more than two transition legs (spilled into an extra row, which renumbers
the states after it), localparam values that differ from the compiler's
row numbers, conditions whose inputs never reached a mux, `cond_out` set
inside a transition leg, FIFO pushes closer than the latch rows allow, and
outputs used without their CFG0 enable.  It also prints the inputs,
outputs, CFG0 flags and pins the chroma uses.

**Verification.**  Each entry lists three levels:

| Level | Meaning |
| --- | --- |
| **RTL** | The named cocotb test in `test/user_peripherals/prism/`, which loads the chroma through the CFGMEM loader and drives the pins with a model of the other device. |
| **Gate level** | The same test, unchanged, on the netlist of the layout. On the submitted netlist (`local_build/nl` = `rs2`, run of 2026-12-24 in `test/gate_level/gl_prism.log`) the PRISM suite ran 132 tests at gate level: 119 passed, 13 are white-box tests that probe internal signals (trace, timer 2, the sampler, the sigma-delta and MFM Peek monitors), 0 logic failures. The log shows two of the white-box tests (`test_sdadc`, `test_sddac`) as FAIL because they lacked the gate-level skip guard and died on the hierarchy probe before running; the guard was added afterwards. |
| **FPGA** | Run on the Arty A7 build with real hardware. Recorded in [chroma_verification_log.md](chroma_verification_log.md). |

**FPGA status at a glance.**  Twenty-three chromas have run on the Arty A7
build against real devices: the UART pair (a USB-serial adapter), the
SPI / QSPI master (the test board's W25Q128 flash), the
encoder (an EC11), both PS/2 hosts (a mouse, a keyboard), the USB device
and host chromas at both speeds (a Mac, an FTDI cable, a thumb drive, HID
devices), the Ethernet pair (a LAN switch), the VGA pair (a monitor), the
ADPCM decoder and the PDM DAC (clips from flash, measured with a Saleae),
and the I2S microphone receiver (a MEMS microphone, 2026-12-27).
The rest say "not yet run": their verification is the RTL and gate-level
tests.  The README's chroma library table carries the same column, and
[evidence.md](evidence.md) grades every row (board-measured, simulated-only,
white-box at gate level) with the artifact and command behind it.

## Summary

| Chroma | Protocol | Machine | RTL test | FPGA |
| --- | --- | --- | --- | --- |
| [uart_tx](#uart_tx) | UART transmit, 8N1, CRC-8 | one shard | `test_uart_tx`, `test_uart_loop` | echo with a USB-serial adapter, 115200 to 3 Mbaud, 0 errors (2026-12-24) |
| [uart_rx](#uart_rx) | UART receive, 8N1, CRC-8 | one shard | `test_uart_rx`, `test_uart_loop` | echo with a USB-serial adapter, 115200 to 3 Mbaud, 0 errors (2026-12-24) |
| [spislave](#spislave) | SPI slave, CRC-8 | one shard | `test_spislave` | echo to an RP2350 master: 0 errors at 100 kHz to 4 MHz |
| [spi_master](#spi_master) | SPI master, single / quad | unfractured | `test_spi_master` | W25Q128 flash: reads 03h / 0Bh / 6Bh / EBh, erase, programs 02h / 32h, SCLK 7.5 and 15 MHz (the 30 MHz reads of 2026-12-24 were of erased flash: see the log); NuttX SmartFS on it |
| [i2c_master](#i2c_master) | I2C controller | unfractured | `test_i2c_master` | SSD1306 OLED at 20 / 100 / 400 kHz: 271 frames, 0 failures, NAK of a wrong address seen (2026-12-24) |
| [i2c_slave](#i2c_slave) | I2C target | unfractured | `test_i2c_slave` | RP2350 master at 10 / 100 / 400 kHz: address and single bytes right, multi-byte write-then-read fails with a bit shifted in; traced to the board's read-back bounce (2 extra SCL edges per 100, 15 on SDA; a 22 pF filter made it 12 per 100), not to the chroma (2026-12-27) |
| [i2c_slave_deb](#i2c_slave_deb) | I2C target, every SCL edge qualified | unfractured | `test_i2c_slave_deb` (and `test_i2c_slave_glitch_teeth`, the 13-state chroma on the same bouncing bus, expected to fail) | not yet run (2026-12-27) |
| [onewire](#onewire) | 1-Wire master | unfractured | `test_onewire` | not yet run |
| [ws2812](#ws2812) | WS2812 LED string | one shard | `test_ws2812`, `test_fractured` | a 7-LED NeoPixel Jewel animated, pulse widths checked on a logic analyser |
| [encoder](#encoder) | Quadrature encoder | one shard | `test_encoder`, `test_fractured` | EC11 on the test board, count-exact over eight revolutions (2026-12-24) |
| [gpio24](#gpio24) | 24-bit GPIO expander | one shard | `test_gpio24` | not yet run |
| [pio](#pio) | Logic analyser / waveform generator | unfractured | `test_pio` | not yet run |
| [usb_ls](#usb_ls) | USB low-speed device | unfractured | `test_usb_device` | enumerated by a Mac (2026-12-20) |
| [usb_fs](#usb_fs) | USB full-speed device | unfractured | `test_usb_fs_device`, `test_usb_fs_48` | enumerated by a Mac at 60 and 48 MHz, nsh over CDC ACM (2026-12-21) |
| [usb_fs_host](#usb_fs_host) | USB full-speed host | unfractured | `test_usb_fs_host`, `test_usb_fs_host_4` | enumerates an FTDI cable, a thumb drive and a wireless keyboard / mouse dongle (HID reports), bulk loopback, boot sector read (2026-12-22) |
| [usb_ls_host](#usb_ls_host) | USB low-speed host | unfractured | `test_usb_ls_host` | a low-speed keyboard enumerated and polled, key reports decoded (2026-12-24) |
| [eth_tx](#eth_tx) | 10BASE-T transmit | one shard | `test_ethernet_tx`, `test_ethernet_loop` | on a LAN switch (2026-12-20) |
| [eth_rx](#eth_rx) | 10BASE-T receive | one shard | `test_ethernet_rx`, `test_ethernet_loop` | on a LAN switch (2026-12-20) |
| [can_tx](#can_tx) | CAN 2.0A transmit | one shard | `test_can_tx`, `test_can_loop` | candleLight USB stick at 500 kbit/s: hello frames decoded by the stick; echo test 100 frames, 100 echoes decoded, 0 errors (2026-12-25) |
| [can_rx](#can_rx) | CAN 2.0A receive | one shard | `test_can_rx`, `test_can_loop` | candleLight USB stick at 500 kbit/s: 100 frames received and acknowledged, 0 CRC errors (2026-12-25) |
| [hdlc_tx](#hdlc_tx) | HDLC transmit | one shard | `test_hdlc_tx`, `test_hdlc_loop` | not yet run |
| [hdlc_rx](#hdlc_rx) | HDLC receive | one shard | `test_hdlc_rx`, `test_hdlc_loop` | not yet run |
| [lin_slave](#lin_slave) | LIN 2.x slave | unfractured | `test_lin`, `test_lin_rates` | not yet run |
| [m1553_rx](#m1553_rx-and-m1553_tx) | MIL-STD-1553B RT, receive | fractured pair | `test_m1553`, `test_m1553_rate` | not yet run |
| [m1553_tx](#m1553_rx-and-m1553_tx) | MIL-STD-1553B RT, transmit | fractured pair | `test_m1553`, `test_m1553_rate` | not yet run |
| [jtag_master](#jtag_master) | JTAG controller | unfractured | `test_jtag_master` | a Zynq XC7Z020: IDCODEs, BYPASS, the DAP powered up, 10 MHz TCK |
| [swd_host](#swd_host) | ARM SWD host | unfractured | `test_swd_host` | not yet run |
| [ps2_host](#ps2_host) | PS/2 host port | one shard | `test_ps2_host` | mouse on the test board: 1059 packets, 0 errors with 1 nF on CLK (2026-12-24); one frame in four lost without it (2026-12-22, and again since the capacitor came off on 2026-12-25: use `ps2_host_deb`) |
| [ps2_host_deb](#ps2_host_deb) | PS/2 host port, CLK edges qualified | unfractured | `test_ps2_host_deb` | mouse and keyboard on the test board, 0 errors; NuttX /dev/mouse0 (2026-12-22) |
| [spw_tx](#spw_tx) | SpaceWire transmit | one shard | `test_spw_tx`, `test_spw_tx_fractured`, `test_spw_link` | not yet run |
| [spw_rx](#spw_rx) | SpaceWire receive | one shard | `test_spw_rx`, `test_spw_link` | not yet run |
| [vga_px + vga_ln](#vga_px-and-vga_ln) | VGA frame buffer | both shards | `test_vga`, `test_vga_pins`, `vga_verify` | 160 x 120 on a monitor from the Tiny VGA Pmod, checked by a second board (2026-12-11) |
| [adpcm](#adpcm) | IMA ADPCM decoder | unfractured | `test_adpcm` | clips from flash decoded bit-exactly against the Python model (2026-12-24) |
| [sddac](#sddac) | Sigma-delta DAC, PWM | one shard | `test_sddac` | not yet run |
| [sddac2](#sddac2) | Sigma-delta DAC, PDM at 60 Mb/s | one shard | `test_sddac2` | PDM into the audio Pmod, spectra measured with a Saleae (2026-12-24) |
| [sdadc](#sdadc) | Sigma-delta ADC, RC integrator | one shard | `test_sdadc` | not yet run |
| [sdadc2](#sdadc2) | Sigma-delta ADC, counted window into the FIFO | one shard | `test_sdadc2` | not yet run |
| [i2s_mic](#i2s_mic) | I2S master for a MEMS microphone | one shard | `test_i2s_mic` | MSM261S4030H0 on the Arty: 46,875 S/s, 0 overflows, noise floor -78 dBFS, tones at 440-6000 Hz recovered within 0.1 % (2026-12-27) |
| [prbs_gen](#prbs_gen-and-prbs_chk) | PRBS-7 generator (BERT) | one shard | `test_prbs` | not yet run |
| [prbs_chk](#prbs_gen-and-prbs_chk) | PRBS-7 error detector (BERT) | one shard | `test_prbs` | not yet run |
| [mfm_flux](#mfm_flux) | Floppy MFM flux capture | one shard | `test_mfm_flux`, `test_mfm_loop`, `test_mfm_real` | simulation on real KryoFlux / SCP flux captures; no drive yet |
| [mfm_play](#mfm_play) | Floppy MFM flux playback | one shard | `test_mfm_loop` | simulation on real flux captures; no drive yet |
| [mfm_dec](#mfm_dec) | Floppy MFM decoder, HD | one shard | `test_mfm_dec` | simulation on real flux captures; no drive yet |
| [Unit-test chromas](#unit-test-chromas) | Hardware features | various | see the section | not applicable |

---

## uart_tx

An 8N1 UART transmitter.  Bytes the host writes to the FIFO go out on the
pin; on request it appends a CRC-8 of the data as a trailer byte.

| | |
| --- | --- |
| Source | `chromas/chroma_uart_tx.v` |
| Machine | one shard, FIFO in TX mode |
| Pins | TXD on `uo_out[1]` (idle high) |
| Datapath | count1 as the bit timer, comm shifting LSB first, the CRC unit in CRC-8 mode over the bits as they leave the pin, a conditional output to put the data bit on the pin |
| Host | PRELOAD = bit period in clocks − 2. Push bytes into the FIFO. Set host bit 0 to send the CRC byte after the FIFO drains; the chroma interrupts, waits for the bit to clear, then clears the CRC. |

**Verification**

- RTL, `test_uart_tx`: a UART receiver model on the pin checks every byte
  and the CRC-8 trailer.
- RTL, `test_uart_loop`: fractured, this chroma in shard 0 feeds
  `uart_rx` in shard 1; the message and trailer arrive and the receiver's
  own CRC equals the trailer.
- Firmware, `sdk_check`: loaded and driven through the SDK from TinyQV,
  including the tracer on its DATA state.
- Gate level: passed.
- FPGA, test board (2026-12-24): fractured with `uart_rx`, a USB-to-serial
  adapter cross-connected to uo1 / ui0 (`test/programs/uart`, echo as
  byte + 1 so a wiring loopback cannot pass for the chip): 3528 bytes each
  way at 115200 (single bytes, all 256 values, 1000 and 2000-byte streams)
  and 2328 bytes at each of 921600, 2 M and 3 Mbaud (20 clocks per bit), no
  errors.  Above 115200 the firmware loop, not the chroma, limits a long
  burst (the FIFO is 16 deep), so those trials pace the bytes.

## uart_rx

An 8N1 UART receiver (5 states).  Every byte goes into the FIFO with an
interrupt, and a CRC-8 runs over the data bits.

| | |
| --- | --- |
| Source | `chromas/chroma_uart_rx.v` |
| Machine | one shard, FIFO in RX mode |
| Pins | RXD on `ui_in[0]` (idle high) |
| Datapath | count1 as a free-running bit clock; the edge sampler re-centres it on every falling edge of RXD so each bit is sampled mid-bit; comm; CRC-8 |
| Host | PRELOAD = bit period − 1; the sampler configured for input 0, falling edge; K0 = 0; CRC polynomial 0x07. Read bytes from the FIFO. |

Because every 1-to-0 edge re-centres the bit clock, a baud-rate error of
5 % costs nothing.

**Verification**

- RTL, `test_uart_rx`: bytes at the nominal rate, 5 % fast and 5 % slow,
  back to back; a framing error (the byte is dropped); the CRC checked
  against a reference.
- RTL, `test_uart_loop`: see `uart_tx`.
- Gate level: passed.
- FPGA, test board (2026-12-24): see `uart_tx`; the receiver took every
  byte at 115200 up to 3 Mbaud (20 clocks per bit) from the adapter.

## spislave

An SPI slave.  Received bytes go to the RX FIFO with a CRC-8; the byte to
send back is staged by the host.

| | |
| --- | --- |
| Source | `chromas/chroma_spislave.v` |
| Machine | one shard |
| Pins | CSB `ui_in[0]`, SCLK `ui_in[1]`, MOSI `ui_in[2]`, MISO `uo_out[2]` |
| Datapath | comm as the shift register, CRC-8, the FIFO |
| Host | Stage each byte to transmit in PRELOAD; one interrupt per byte.  The chroma loads the staged byte at the first SCLK edge of the next byte, so the master must leave a gap after each byte for the host to stage the reply (a few microseconds of firmware on TinyQV). |

Mode: SCLK idle low, MOSI sampled on the rising edge, MISO changes on the
rising edge, so the master samples MISO on the falling edge (CPOL 0, CPHA 1).

**Verification**

- RTL, `test_spislave`: an SPI master model sends bytes and reads the
  replies; the received bytes, the CRC-8 and the per-byte interrupt are
  checked.
- Gate level: passed.  FPGA: 2026-12-25, an echo device (`test/programs/
  spi_slave`: each byte answered one byte later with the byte + 1) against
  the Tiny Tapeout demo board's RP2350 hardware SPI
  (`tools/spi_master_rp2350.py`): frames of 1 to 16 bytes, 20 per setting,
  0 errors at 100 kHz, 1, 2 and 4 MHz with inter-byte gaps from 200 us
  down to 5 us (plus MicroPython's own transfer overhead); one transfer
  per frame (no gap) fails as the protocol predicts; 5 MHz fails on MISO
  (the two-flop synchroniser and the state machine take about five
  60 MHz clocks, more than half a bit), 6 and 8 MHz fail; CPHA 0 fails
  as expected.  The RX FIFO matched the bytes and the CRC-8 matched the
  master's (`docs/chroma_verification_log.md`).

## spi_master

A mode-0 SPI controller that sends each byte on one lane or four,
selectable per byte, so it can talk to a QSPI flash.

| | |
| --- | --- |
| Source | `chromas/chroma_spi_master.v` |
| Machine | unfractured, both FIFOs |
| Pins | SCLK `uo_out[1]`, CS_N `uo_out[2]`, OE `uo_out[3]` (drives external tri-state buffers), IO0..IO3 out `uo_out[7:4]`, IO0..IO3 in `ui_in[4:1]` |
| Datapath | the multi-bit comm shift (1 or 4 bits per clock), count2 for the read count, constants for the dummy byte |
| Host | FIFO B = bytes to send, FIFO A = bytes received. COMPARE = bytes to read after the send. Host bit 0 frames chip select; host bit 1 picks single or quad for the next byte. A frame whose FIFO B runs dry parks (states NEXT_A, NEXT2, NEXT3 in a three-clock round) and resumes when more bytes land, so the host can switch width between the phases of one frame: a QSPI flash's EBh (address on four lanes) and 32h (data on four lanes) are one frame each. |

Single mode is full duplex (8 clocks per byte), quad mode half duplex
(2 clocks per byte).

**Verification**

- RTL, `test_spi_master`: a QSPI slave model resolves the lanes behind the
  external buffers; single and quad transfers, mixed widths in one frame,
  and the read phase are checked.
- Gate level: passed.
- FPGA (2026-12-24): the test board's W25Q128JV flash through the board's
  74LVC126 lane buffers, firmware `test/programs/spi`: JEDEC ID, status
  registers, unique ID, 240 bytes by Read Data (03h), Fast Read (0Bh) and
  Quad Output Fast Read (6Bh, the data phase on four lanes) all equal,
  sector erase and a 64-byte page program read back on one lane and four,
  SCLK 7.5, 15 and 30 MHz: 755 frames, 0 errors (the 15 / 30 MHz legs read
  erased flash, all 0xFF, which a late sample point cannot be told on: the
  real speed table is in the verification log; 15 MHz with raw input pins).
  Host-side rule learnt on
  the Saleae: the first bytes of a frame must be in FIFO B before host
  bit 0 rises (START pops at once; an empty FIFO sends a 00 first), and a
  frame's whole payload before it opens, since the FSM parks once FIFO B
  runs dry; the SRAM FIFO holds a page program.  Later the same day the
  chroma gained its third parked state (17 states) so a parked frame resumes
  sending: the RTL test gained a 32h-shaped frame (single-lane header, 64
  bytes on four lanes) and the board re-ran clean with the IO1 buffer
  enabled.  EBh and 32h first failed on the board because the test board's
  QSPI buffer had the data and enable pins of its IO2 / IO3 gates swapped
  (U10 pins 9 / 10 and 12 / 13; the Saleae showed the lanes at the pull-up
  level where the data should be); after the rework Quad I/O Fast Read (EBh,
  address and mode on four lanes) and Quad Input Page Program (32h) pass,
  read back on one lane and four: 774 frames, 0 errors (at 7.5 MHz; the
  speed sweep of that run compared erased flash, see the log's correction).

## i2c_master

An I2C controller at standard-mode timing (25 states).  No clock
stretching and no arbitration.

| | |
| --- | --- |
| Source | `chromas/chroma_i2c_master.v` |
| Machine | unfractured, both FIFOs |
| Pins | SDA pull-low `uo_out[1]`, SCL pull-low `uo_out[2]` (1 = drive the line low, through external open-drain buffers: the test board's lines A and B), SDA level `ui_in[2]`, SCL level `ui_in[0]`. Swapped 2026-12-24 so a GND / VCC / SCL / SDA OLED module plugs straight into the board's GND / VPU / SDA / SCL header |
| Datapath | count1 for the SCL phases, comm, count2 for the bytes read, a constant for the read address |
| Host | FIFO B = bytes to write, address first. K0 = the address byte for a read, COMPARE = number of bytes to read. Host bit 0 starts a transaction; the interrupt ends it. A NAK aborts with a STOP and leaves the unsent bytes in FIFO B. |

**Verification**

- RTL, `test_i2c_master`: an I2C slave model resolves the bus and answers
  one address: a write, a read, a write then repeated-START read, and NAKs
  from an absent slave.
- Gate level: passed.
- FPGA, test board (2026-12-24 and 25): an SSD1306 128 x 64 OLED on J_I2C,
  program `test/programs/i2c`: init, status read, 1026-byte frame-buffer
  frames, 40 animation frames at 20 / 100 / 400 kHz.  Every check passes at
  every speed (271 frames, 0 failures) since the 1 nF PS/2 debounce
  capacitor came off line A on 2026-12-25; with it the board filtered the
  SDA read-back and ACK / NAK and reads were right at 20 kHz only: see the
  log.

## i2c_slave

An I2C target (13 states).  The edge sampler does the bit work, so the
state machine only acts at byte boundaries.

| | |
| --- | --- |
| Source | `chromas/chroma_i2c_slave.v` |
| Machine | unfractured, both FIFOs |
| Pins | SDA pull-low `uo_out[2]`, SDA level `ui_in[0]`, SCL level `ui_in[2]` |
| Datapath | the edge sampler clocked by SCL (rising edges for writes, falling for reads), comm, count2, a constant compared with comm for the address match |
| Host | K3 = the 7-bit address. FIFO A receives what the master writes; FIFO B holds what the master reads (0xFF is sent when it is empty). Interrupt at STOP, at a repeated START (both end a write; the repeated-START one added 2026-12-27 so the host can refill FIFO B before the read that follows, as a register read needs) and at the end of a read. |

**Verification**

- RTL, `test_i2c_slave`: an I2C master model drives the bus: writes, reads,
  a NAK for another address, a register write with a repeated-START read,
  an 8-byte write then an 8-byte read, the interrupts, and a fast clock.
- Gate level: passed.
- FPGA, test board with the demo board's RP2350 as the master
  (`test/programs/i2c_slave`, 2026-12-25 and 2026-12-27): the scan finds
  the address, a wrong address NAKs, short writes echo at 10 / 100 /
  400 kHz; 8-byte write-then-read pairs fail (114 errors in the last run)
  with a byte arriving one bit shifted.  An edge-count chroma measured the
  cause on the board's read-back path (10 k + clamp into the FPGA pin,
  no hysteresis): about 2 extra SCL rising edges per 100 and 15 per 100 on
  SDA, no crosstalk; a 22 pF filter on SCL made it 12 per 100 (a slower
  ramp spends longer in the threshold band).  Each extra SCL edge shifts
  an extra bit.  The chroma is correct for a clean bus; `i2c_slave_deb`
  below is the one for this board.  Log: `docs/chroma_verification_log.md`,
  "I2C slave".

## i2c_slave_deb

The I2C target again (27 states, the whole machine), with every SCL edge
the sampler reports qualified before it is used, the pattern of
`ps2_host_deb`: the sampler shifts and counts nothing, it only raises
"edge pending"; a Q state waits COMPARE clocks on count2 and looks at SCL
again (still at the new level: real, shift; back at the old one: a bounce,
dropped).  The ACK phases and the master's ACK / NAK wait for SCL to HOLD
a level for COMPARE clocks (a bounce restarts the count), and a START or
STOP (SDA moving while SCL is high) is confirmed by SDA still at its new
level and SCL still high COMPARE clocks later, because the master moves
SDA right after SCL falls and a bouncing SCL makes that look like a STOP
or START.  Written after the test board's read-back bounce (above) broke
every 8-byte transfer of the 13-state chroma.

| | |
| --- | --- |
| Source | `chromas/chroma_i2c_slave_deb.v` |
| Machine | unfractured, both FIFOs |
| Pins | as `i2c_slave`: SDA pull-low `uo_out[2]`, SDA level `ui_in[0]`, SCL level `ui_in[2]` |
| Datapath | the edge sampler on SCL reporting edges only (no shift, no count; flag2 swaps rising / falling), comm shifted by the FSM, count1 counting the 7 address bits (PRELOAD = 7), count2 against COMPARE as the qualifying time, K3 compared with comm for the address |
| Host | K3 = the 7-bit address, K1 = 0xFF (sent when FIFO B is empty), K0 = 0; CFG2 = 0xF5ED0 (slot 1 = comm == K3, 2 = flag2, 3 = comm[0], input 28 = edge pending); CFG3 = sampler on input 2, rising, flag2 inverts, no shift / count; PRELOAD = 7; COMPARE = the qualifying time: 8 clocks (133 ns) recommended (passes 10 / 100 / 400 kHz on the board with 2.2 k pull-ups; 12 passes 10 / 100 kHz but fails 400 kHz on the board, cause open), at most 30 at 400 kHz and 235 at 100 kHz (SCL high minus the 3-clock latency; count2 is 8 bits).  FIFO A receives, FIFO B is read; interrupt at STOP, at a repeated START and at the end of a read, as `i2c_slave`.  `test/programs/i2c_slave`: `make DEB=1` (`QUAL=n`, default 8; `QUIET=1` at 400 kHz). |

**Verification**

- RTL, `test_i2c_slave_deb` (2026-12-27): every transaction of
  `test_i2c_slave` (3-byte write, a NAK for another address, a 3-byte
  read, a read with FIFO B empty, register write with repeated START and
  read, an 8-byte write then an 8-byte read, the interrupts, a fast
  clock) with the I2cMaster model bouncing both lines as the board does:
  after every transition the chip sees the old level again for 1..12
  clocks starting 1..3 clocks after the edge (758 bounces on SCL, 250 on
  SDA in the run), COMPARE = 20, SCL half period 48 then 36 clocks.
  Passes.  The first draft (SDA checked alone at a START, no SCL check at
  a STOP) failed on another slave's data bit under a bouncing SCL, which
  the trace showed as a qualified false START; the SCL check fixed it.
- RTL, `test_i2c_slave_glitch_teeth` (`expect_fail`): the 13-state
  `i2c_slave` on the same bouncing bus, same seed.  It fails in the first
  transaction (the 3-byte write arrives with extra bits), as the board
  did, so the bounce model bites.
- Gate level: not yet run (the suite's next gate-level run picks it up).
- FPGA (2026-12-27, the test board with the bare read-back, RP2350 master): 40 of 40 8-byte write-then-read pairs clean at 10 kHz and at 100 kHz with COMPARE = 12 (the 13-state chroma: 34 of 40 bad the same evening); COMPARE = 6 lets 1 in 10-40 frames through (the bounces last 100-200 ns); 400 kHz fails with either chroma (the bus edge with 4.7 k pull-ups, not the qualification); the master script's repeated-START read failed at first because neither chroma interrupted at a repeated START; both do since the same night (the write ends there as at a STOP, and a driver wants to refill before the read), after which every check passes at 10 and 100 kHz.  2.2 k pull-ups (2026-12-28; the SCL read-back then bounces on 0.7 % of edges): the 400 kHz failures turned out to be two things, neither the bus (a Saleae capture of a failing frame shows one STOP, every byte ACKed, no short pulse on SCL): the test program's UART line after each transaction (about 1 ms) outlasts the RP2350's 400 us gap between a read and its next write, so the read-end interrupt serviced late popped a write in progress (`make QUIET=1` prints only after 200 ms of silence); and COMPARE = 12 itself, which at 400 kHz NAKs the first data byte of every write while the address and the reads work (10 passed one run of two, 8 all three; cause open, the simulation at the master's measured timing passes at 12).  With COMPARE = 8 and the quiet program: 0 errors at 10, 100 and 400 kHz, repeated-START read included.

## onewire

A Dallas / Maxim 1-Wire master at standard speed.

| | |
| --- | --- |
| Source | `chromas/chroma_onewire.v` |
| Machine | unfractured, both FIFOs |
| Pins | DQ pull-low `uo_out[1]` (through an external open-drain buffer), DQ level `ui_in[0]` |
| Datapath | count1 as a 5.5 us time unit, count2 counting units per slot, timer 2 for the 480 us reset pulse and presence window |
| Host | Host bit 0 starts a session with a reset; presence is latched into a flag. Bytes in FIFO B are written; while host bit 1 is set and FIFO B is empty, bytes are read into FIFO A. |

**Verification**

- RTL, `test_onewire`: a 1-Wire slave model playing a DS18B20-like device:
  reset and presence, bytes written and read LSB first, slot timing, and a
  device that is absent.
- Gate level: passed.  FPGA: not yet run.

## ws2812

A WS2812 ("NeoPixel") LED string driver.

| | |
| --- | --- |
| Source | `chromas/chroma_ws2812.v` |
| Machine | one shard |
| Pins | data out `uo_out[1]` |
| Datapath | count1 as the 24-bit shift register holding one LED's colour; count2 timing the pulses against two host-set widths |
| Host | Write the 24-bit GRB value to PRELOAD and the long and short pulse widths to COMPARE and COMM, then set host bit 0. The chroma interrupts when the LED's bits are out; writing the next value through the toggle register sends the next LED. |

**Verification**

- RTL, `test_ws2812`: a WS2812 receiver model decodes the pulse widths
  into colours; the test also exercises a conditional breakpoint.
- RTL, `test_fractured`: runs in shard 1 while `encoder` runs in shard 0.
- Gate level: passed.
- FPGA, test board (2026-12-25): `test/programs/ws2812` drives a 7-LED
  Adafruit NeoPixel Jewel on `uo_out[1]` with the prism-tui "flashy"
  animation (seven patterns, 15 to 120 ms a frame, one PRELOAD write and
  one TOGGLE per LED, the interrupt polled in between): 900 frames in 40 s,
  no interrupt wait over 27 us.  A Saleae capture decoded every frame as
  7 x 24 bits with the right words and gaps; pulse widths with COMM 26 /
  COMPARE 51: T0H 0.46 us, T1H 0.89, T0L 0.88, T1L 0.46, bit 1.35 us (the
  state machine adds two clocks to each count), all inside the WS2812's
  +-150 ns windows (`docs/chroma_verification_log.md`).

## encoder

A quadrature rotary encoder decoder with debounce.

| | |
| --- | --- |
| Source | `chromas/chroma_encoder.v` |
| Machine | one shard |
| Pins | phase A `ui_in[0]`, phase B `ui_in[1]` |
| Datapath | count1 as the debounce timer, count2 as the position (up and down) |
| Host | Reads the position from count2. |

**Verification**

- RTL, `test_encoder`: an encoder model turns both ways at a set speed and
  the position is compared.
- RTL, `test_fractured`: runs in shard 0 beside `ws2812`.
- Gate level: passed.
- FPGA, test board (2026-12-24): an EC11 detent encoder (36 detents a
  revolution) on `ui_in[0:1]`, debounce 300 us, `test/programs/encoder`
  accumulating count2's signed delta: 399 steps in two minutes of turning,
  every one +-1, then eight revolutions each way counted exactly +-36.
  The notes are in `docs/notes/encoder_board_notes.md`.

## gpio24

A 24-input, 24-output GPIO expander using three 74165 and three 74595
shift registers.

| | |
| --- | --- |
| Source | `chromas/chroma_gpio24.v` |
| Machine | one shard |
| Pins | 74165 load `uo_out[1]`, 74595 store `uo_out[2]`, shift data out `uo_out[5]`, shift clock `uo_out[7]`, shift data in `ui_in[0]` |
| Datapath | count1 as a 24-bit shift register |
| Host | Host bit 0 starts a shift; host bit 1 latches new outputs. |

**Verification**

- RTL, `test_gpio24`: models of the 74165 and 74595 chains; the test also
  sets a breakpoint, single-steps and resumes on the way.
- Firmware, `cfgmem_verify`: used as the chroma that the CFGMEM loader
  test loads and reads back from TinyQV.
- Gate level: passed.  FPGA: not yet run.

## pio

A general-purpose pin engine with two modes, chosen by host bit 1 and
started by an edge on a trigger pin.

| | |
| --- | --- |
| Source | `chromas/chroma_pio.v` |
| Machine | unfractured, both FIFOs |
| Pins | trigger and channel 0 `ui_in[0]`, channels `ui_in[3:0]`, sample clock `ui_in[4]`, waveform lanes `uo_out[1]` and `uo_out[2]` |
| Datapath | the multi-bit comm shift, the edge sampler, count1 and count2 |
| Host | Host bit 0 = trigger polarity, host bit 1 = mode. |

- **Logic analyser** (4 channels): the sampler takes four bits per sample
  clock into FIFO A until it is full (16 bytes, or 2 KB with the SRAM
  FIFO), then interrupts.
- **Waveform generator** (2 lanes): each byte from FIFO B is played as
  four bit pairs, one per count1 period.

**Verification**

- RTL, `test_pio`: both modes, both trigger polarities, MSB and LSB first.
- Gate level: passed.  FPGA: not yet run.

## usb_ls

A USB low-speed (1.5 Mb/s) device.  An evaluation version: it handles the
bit level and the handshakes and leaves the rest to the host.

| | |
| --- | --- |
| Source | `chromas/chroma_usb_ls.v` |
| Machine | unfractured, both FIFOs |
| Pins | D+ in `ui_in[4]`, D− in `ui_in[5]`, D+ out `uo_out[2]`, D− out `uo_out[3]`, OE `uo_out[4]` (external tri-state buffers) |
| Datapath | count1 as the half-bit timer, edge capture for NRZI decoding, count2 counting ones for bit unstuffing, comm, CRC-16, constants for the sync, ACK and NAK bytes |
| Host | Received SETUP / OUT data lands in FIFO A with its CRC-16 and is ACKed. The host queues the reply to an IN token in FIFO B (PID, payload, CRC-16); with FIFO B empty the chroma NAKs. |

Not in this version: address match, CRC-5 on tokens, CRC-16 generation on
transmit (the CPU computes it), the DATA0 / DATA1 toggle, and edge
resynchronisation during a packet.

**Verification**

- RTL, `test_usb_device`: a USB host model drives the lines at 40 clocks
  per bit and reads the device's drive: SETUP and OUT data with ACK, IN
  answered from FIFO B, IN NAKed when it is empty.
- Gate level: passed.
- **FPGA: enumerated by a Mac (2026-12-20).**  The PRISM test board's
  J_USB (74LVC126 buffers, 1.5 k on D-) on a USB-C multiport adapter's
  hub; `test/programs/usbdev` serves the control transfers (device,
  configuration and string descriptors, SET_ADDRESS and
  SET_CONFIGURATION, the DATA0/1 toggle and the CRC-16 in software).
  The Mac lists "PRISM USB LS device", "Tiny Tapeout", serial 0001,
  configured, low speed: 13 SETUPs, 26 packets sent, every string asked
  for once.  Two lessons for the firmware: split FIFO A's bytes into
  packets by their CRC-16 (a status ZLP and the next SETUP arrive within
  20 us), and refill FIFO B only after OE drops (the chroma pops the last
  byte before it is on the wire; a refill before that ran into the same
  packet and broke every transfer of four packets or more).
  NuttX's `usb` configuration then runs nsh over it (tinyqv_usbser.c,
  tools/usbterm.py): help's 801 bytes in 103 ms.  CDC ACM is not
  possible at low speed (no bulk endpoints) nor on this chroma (it does
  not report tokens, so endpoints cannot be told apart); a full-speed
  device would need an NRZI front end in the RTL.

## usb_fs

A USB full-speed (12 Mb/s) device on the NRZI front end (CFG3[31:30]):
the hardware recovers, unstuffs and shifts the bits and the chroma works
on bytes, so it has the states for what the low-speed one left out.

| | |
| --- | --- |
| Source | `chromas/chroma_usb_fs.v` |
| Machine | unfractured, both FIFOs, 32 states |
| Pins | D+ in `ui_in[4]`, D− in `ui_in[5]`, D+ out `uo_out[2]`, D− out `uo_out[3]`, OE `uo_out[4]` (external tri-state buffers, 1.5 k pull-up on D+) |
| Datapath | recoverer in NRZI mode (5 clocks per bit, DDR), NRZI transmitter on timer 2, comm with comm[3:0] and comm == K3 on slots, count1 as the turnaround timer, count2 as the odd-endpoint address, CRC-16 over the hardware shifts, constants for the sync, ACK, NAK and the address |
| Host | Address: K3 = addr (even endpoints), count2 = 0x80 \| addr (odd). SETUP / OUT to us: both token bytes, then the DATA packet's PID, payload and CRC-16 land in FIFO A; a good CRC is ACKed with a host interrupt, a bad one gets no answer. IN: the packet the host queued in FIFO B (PID, payload, CRC-16) is sent when its tag matches the endpoint (COMPARE 0 = for endpoint 1, 0xFF = for endpoint 0), otherwise NAK; endpoints 2 and up NAK. Other addresses and SOF are ignored. |

Not in this version: CRC-5 on tokens, the DATA0 / DATA1 toggle and the
CRC-16 on transmit (the CPU writes the PID and the CRC), retransmission,
STALL, IN endpoints above 1.

**Verification**

- RTL, `test_usb_fs_device`: the host model drives the lines at 5 clocks
  per bit, and 3 % fast and slow: SETUP + DATA0 ACKed and in FIFO A; IN
  with FIFO B empty NAKed; IN answered from FIFO B; a zero-length IN;
  another address and SOF ignored; address 7 with an IN to endpoint 1 by
  tag, endpoint 2 NAKed, a 32-byte OUT to endpoint 1; a bad CRC gets no
  ACK.
- RTL, `test_usb_fs_48`: the device at 4 clocks per bit (a 48 MHz tile)
  with the host model's D+ edges placed 1 ns either side of the falling
  clock edge.  Fails on the recoverer before the minimum-strobe-spacing fix
  (no NAK to the first IN, the board's symptom), passes after it.  The
  phase sweep behind it (32 edge phases per bit length, `SWEEP` in
  `test.py`) passes 32 of 32 at 5 and at 4 clocks per bit.
- Gate level: `test_usb_fs_device` passed on the usbfs_w20 and usbfs_s54
  netlists (2026-12-21, whole suite 42 pass / 0 fail / 3 skip).
- **FPGA: enumerated by a Mac at full speed (2026-12-20).**  The test board
  with R50 changed to 1.5 k and both J13 jumpers on (the ui4 row to USB D+
  and to the SPI target's IO3, whose pull-up then sits on D+), JP_USB_PU
  open; `test/programs/usbdev_fs` serves the control transfers.  Clean
  enumeration (address, device, strings, configuration, SET_CONFIGURATION:
  416 SETUPs, 0 bad records) and the vendor GET / SET transport: 200 of
  each, 0 failures.  With endpoint 0 at 64 bytes on shard 1's SRAM FIFO a
  GET takes 0.83 ms and a 63-byte SET 2.4 ms (26 KB/s in), against 3.8 ms
  and 2.9 ms with 8-byte packets.  The one lesson: the chroma sends FIFO B
  as soon as an IN finds it non-empty and tagged, and a full-speed host
  retries a NAKed IN every few tens of microseconds, so the first build's
  descriptor went out half-written and the host gave up.  The firmware
  tags the packet "for the odd endpoint" (COMPARE 0) while it writes and
  "for endpoint 0" (0xFF) when it is complete.
- **FPGA at 48 MHz (2026-12-21): the token that read as SOF.**  The
  48 MHz build (4 clocks per bit) NAKed about 25 INs and then ignored one;
  the tracer showed its PID decoded as SOF, the Saleae showed the token
  bit-identical to the ones before.  Root cause in the recoverer: its
  double-edge path re-times the bit phase on whichever half clock sees an
  edge first, and with the host's D+ transitions near the falling clock
  edge the sample strobes alternate 3 and 5 clocks apart while the chroma
  reads the PID 3 clocks after the shift.  Fix in `prism_mrx.v`: a minimum
  strobe spacing of one bit less a clock.  The fixed 48 MHz bitstream
  enumerates on the first plug; the 60 MHz one (4 / 6 clock jitter against
  a 5-clock budget) never had the problem.  Log item 43 and the blog post
  "The token that went quiet" have the whole hunt.
- **FPGA: nsh over CDC ACM (2026-12-21).**  NuttX's `usbfs` configuration
  runs the shell over a CDC ACM port (`/dev/cu.usbmodem*` on the Mac).
  Its stall after a few lines was the driver's FIFO B guard (count2 = 0xFF
  while writing a packet) leaving bulk INs unanswered: three in a row and
  the host halts the pipe.  The chroma's IN decision gained a "packet
  ready" input on host bit 0 in place of endpoint bit 3 (endpoints 8 to 15
  alias 0 to 7) and NAKs until the firmware sets it; 2250 bytes of shell
  output complete at 60 MHz, the same at 48.

## usb_fs_host

The host end of the full-speed bus, on the same pins and the same NRZI
hardware as `usb_fs`.  The CPU builds every packet (token with its CRC-5,
DATA with its CRC-16, the SOF each millisecond) and the chroma is the
packet engine: it sends what is queued, splits the token from the DATA
packet behind it, waits for the device's answer with a timeout, receives
it into FIFO A with the CRC checked, ACKs good data and interrupts.

| | |
| --- | --- |
| Source | `chromas/chroma_usb_fs_host.v` |
| Machine | unfractured, both FIFOs, 24 states |
| Pins | D+ in `ui_in[4]`, D− in `ui_in[5]`, D+ out `uo_out[2]`, D− out `uo_out[3]`, OE `uo_out[4]`; the host side has the 15 k pull-downs and supplies VBUS (the test board's USBH power jumper) |
| Datapath | recoverer in NRZI mode, NRZI transmitter on timer 2 with the forced-SE0 hook (`pin_out[1]` holds D+ = D− = 0 with OE for a bus reset), count3 against limit3 = 3 (the token's three bytes, then the turnaround periods), count1 on PRELOAD = 5 bit times, CRC-16 over the received bits (residue 0xB001), constants for the sync (0x80) and the ACK (0xD2), flags for "no answer expected" and "DATA packet follows", COMPARE as the data-follows marker |
| Host | One transaction: clear host bit 0, write FIFO B = token (PID, {endp[0], addr}, {crc5, endp[3:1]}) followed for OUT / SETUP by the DATA packet (PID, payload, CRC-16), write COMPARE (0 = a DATA packet follows, 1 = token only), set host bit 0 (host = 11 for a SOF: go, no answer).  The answer lands in FIFO A: a handshake PID, or DATA PID + payload + CRC-16 (a good CRC is ACKed 6 bit times after the device's EOP and the interrupt follows the ACK; a bad one is not ACKed, the interrupt comes at once and the CRC register is not the residue), or nothing after 20 bit times (interrupt with FIFO A empty).  Bus reset: host = 10 with FIFO B empty holds SE0 until the CPU clears it (10 ms is the CPU's timing).  Registers: CFG2 0x7806500F, CONST 0xD280, PRELOAD 5 × bit clocks, limit3 3 (written after enable), CRC 0xA001 / 0xB001, shard 1 CFG0 = TX (+ SRAM for packets over 16 bytes). |

Not in this version: the PRE token (low speed through a hub), attach
detection (the CPU reads the line state), a NAK of received data, split and
isochronous transactions.  A low-speed device on the port itself is
`usb_ls_host` below.  Retries, data toggles, timeouts beyond the chroma's and the
whole protocol above packets are the CPU's: `test/programs/usbhost_fs`
enumerates a device, drives an FTDI serial cable and reads a mass-storage
device's boot sector in about 600 lines of C.

**Verification**

- RTL, `test_usb_fs_host` (5 clocks per bit) and `test_usb_fs_host_4` (4):
  the device end is the test suite's USB host model used as a peer.  Bus
  reset holds SE0 while host bit 1 is set; SETUP + DATA0 is ACKed by the
  device and the ACK lands in FIFO A; an IN answered with DATA1 is ACKed
  by the chroma (30 clocks after the EOP at 5 clocks per bit, 24 at 4) and
  delivered with its CRC; an IN NAKed; an IN with no answer times out with
  FIFO A empty and the chroma back in IDLE; a bad CRC is delivered but not
  ACKed and the CRC register shows it; an OUT with a zero-length DATA1 is
  ACKed; a SOF gets no interrupt; a SETUP to address 5, endpoint 1.
- Gate level: `test_usb_fs_host`, `test_usb_fs_host_4` and `test_usb_fs_host_reset`
  passed on the scr60 netlist (the whole PRISM suite there: 113 tests, 0
  failures, 3 skipped as always, unit delay, 2026-12-22).
- **FPGA: an FTDI cable enumerated and looped back (2026-12-22).**  The
  test board in host mode (USBH power jumper on, `build/prism_arty_h60.bit`
  with the SE0 hook) and `test/programs/usbhost_fs`: 20 ms of SE0, SOFs at
  1000 a second, then GET_DESCRIPTOR, SET_ADDRESS, device, configuration
  (one vendor interface, bulk IN 0x81 and OUT 0x02, 64 bytes), strings
  "FTDI" / "TTL232R-3V3" and SET_CONFIGURATION in 157 transactions, 85 of
  them NAKs, 0 timeouts.  Without the SE0 hook the same device sat in the
  Powered state and answered nothing: a real bus reset is not optional.
  Then the FTDI SIO set-up (reset, 115200 8N1, no flow control, DTR / RTS,
  2 ms latency) and a bulk loopback with the cable's TX wired to its RX:
  59 of 59 lines back intact in a 60 s soak, about 4 ms a round trip with
  3 IN polls each, every IN packet led by the two FTDI status bytes.  The
  one firmware lesson: check the CRC-16 of every DATA packet taken from
  FIFO A.  The chroma withholds its ACK on a bad CRC and the device
  repeats the packet; the firmware that trusted the bytes flipped its
  toggle and dropped the repeat as a duplicate (1 mismatch in 19 before
  the check, 12 bad packets caught and recovered in 62 000 transactions
  after it).
- **FPGA: a thumb drive's boot sector (2026-12-22).**  A 16 GB drive
  (a high-speed device falling back to full speed, endpoint 0 at 64
  bytes on the SRAM FIFO, class 08/06/50) enumerated the same way, then
  the bulk-only transport: GET MAX LUN, TEST UNIT READY, INQUIRY
  ("VendorCo ProductCode"), READ CAPACITY (31 129 600 blocks of 512 bytes)
  and READ(10) of block 0 in 19.6 ms, a master boot record with the 55 AA
  signature and one FAT32 partition of 15 199 MB.  Status: STALL on the
  data stage is cleared with CLEAR_FEATURE, the CSW's signature and tag
  are checked, and the program restarts its session when both lines stay
  low for 100 ms, so the drive can be re-plugged without a reload.

## usb_ls_host

`usb_fs_host` for a low-speed device (1.5 Mb/s) plugged into the port
itself: a keyboard or a mouse without a hub.  The same 24 states and the
same CPU contract; what changes is in the registers.  PRELOAD2[31] puts the
line-code units into low speed: the NRZI transmitter's J is D− high and the
recoverer steps every fourth clock, so CFG3[7:4] counts steps of four
(5 = 20 clocks, half of the 40-clock bit at 60 MHz, no double-edge
sampling), and the one place the chroma reads the line level itself, the J
after the device's EOP before its ACK, looks at D− instead of D+.  A
low-speed host sends no SOF: the CPU keeps the device awake with a
keep-alive (an EOP, SE0 for two bit times) each millisecond through the
bus-reset hook.

| | |
| --- | --- |
| Source | `chromas/chroma_usb_ls_host.v` |
| Machine | unfractured, both FIFOs, 24 states |
| Pins | as `usb_fs_host`; the device's 1.5 k pull-up is on D− |
| Registers | CFG3 0xC0000158 (pin 4, 5 steps per half bit, no CFG3[9]), PRELOAD2 = 39 \| (1 << 31), PRELOAD 200 (5 bit times), the rest as `usb_fs_host` |

**Verification**

- RTL, `test_usb_ls_host`: the full-speed host's eight scenarios at 40
  clocks per bit with the model's device end in low-speed polarity: bus
  reset, SETUP + DATA0 ACKed, IN with DATA1 ACKed by the chroma, NAK, no
  answer, bad CRC, zero-length OUT, SOF without an interrupt, SETUP to
  address 5 endpoint 1.  Passes (2026-12-23).
- Board, `usbhost_ls` (2026-12-24): a wired low-speed keyboard (1A2C:2C27,
  USB 1.10, bMaxPacketSize0 8, two HID interfaces) enumerates, SET_IDLE and
  SET_PROTOCOL boot are accepted, and its boot keyboard endpoint polled every
  8 ms delivers key reports (203 in 35 s of typing, 0 timeouts in 8 800
  transactions, 5 CRC errors recovered by retransmission).  The bug on the way there was in the program, not
  the chroma: the keep-alive, an EOP forced through the bus-reset hook every
  millisecond, was timed by an rdcycle loop whose shortest pulse on the bus
  was 3.0 us (Saleae on D+ / D-), and the device took each one for a bus
  reset (allowed from 2.5 us): it dropped its address after SET_ADDRESS and
  answered no token afterwards (the capture shows the IN tokens with no
  reply).  Timed by six nops between the two stores the pulse is 1.6 us and
  everything works; 2.4 us works too, 0.4 us (back-to-back stores) is no EOP.

## eth_tx

A 10BASE-T Ethernet transmitter: Manchester coding at 6 clocks per bit,
which is 10 Mb/s at 60 MHz.

| | |
| --- | --- |
| Source | `chromas/chroma_eth_tx.v` |
| Machine | one shard, meant for the SRAM FIFO |
| Pins | TXD `uo_out[1]`, TX_EN `uo_out[2]` |
| Datapath | count1 as the half-bit timer, a conditional output for the Manchester line (a bit costs two states and no decision), comm, CRC-32 for the frame check sequence, timer 2 for link pulses, a constant for the preamble |
| Host | Queue the frame in the FIFO (with the last four preamble bytes in front) and toggle host bit 0. The chroma sends the preamble, the frame, the four FCS bytes and the idle pattern, then interrupts. With the TX DMA the frame comes from the PSRAM instead. |

Not in this version: inter-frame gap timing, collision and carrier sense.

**Verification**

- RTL, `test_ethernet_tx`: an Ethernet decoder model checks every frame
  byte for byte, including the FCS, the idle pattern and link pulses.
- RTL, `test_ethernet_loop`: fractured, this chroma in shard 0 looped into
  `eth_rx` in shard 1; a queued frame is read back.
- Firmware, `ethtx_verify`: frames sent from the PSRAM by the TX DMA
  (minimum, odd-length and maximum frames) and decoded on the line.
- Firmware, `ethloop_verify` and `ethring_verify`: PSRAM to wire to PSRAM
  with both DMA engines, and six frames queued in the TX ring going out
  back to back.
- Gate level: the cocotb tests passed.  FPGA: not yet run.

## eth_rx

A 10BASE-T Ethernet receiver.

| | |
| --- | --- |
| Source | `chromas/chroma_eth_rx.v` |
| Machine | one shard, meant for the SRAM FIFO |
| Pins | RXD on a `ui_in` pin chosen by the host (the tests use `ui_in[3]`) |
| Datapath | the Manchester bit recoverer, comm, count2 counting bits, count1 as the idle timer that ends the frame, CRC-32 |
| Host | Configure the recoverer with the clocks per half bit. Read the frame from the FIFO at the interrupt; the CRC flag says whether the FCS was good. With the RX DMA each frame lands in a PSRAM slot instead. |

Not in this version: a destination address filter, a partial last byte is
dropped, no carrier or collision sense.

**Verification**

- RTL, `test_ethernet_rx`: an encoder model sends a link pulse (no frame
  reported), a 64-byte frame, a 300-byte frame from a line 8 % slower than
  the clock, and a frame with a bad FCS; then double-edge sampling with a
  12 % slow line and a 50 MHz clock.
- RTL, `test_ethernet_loop`: see `eth_tx`.
- Firmware, `dma_verify`, `ethloop_verify`, `ethring_verify`: frames
  received into PSRAM slots by the RX DMA, including three injected at the
  minimum gap with a bad FCS in the middle one.
- Gate level: the cocotb tests passed.  FPGA: not yet run.

## can_tx

A CAN 2.0A transmitter (13 states): standard 11-bit identifiers, bit-level
arbitration, hardware bit stuffing, CRC-15 and the ACK check.

| | |
| --- | --- |
| Source | `chromas/chroma_can_tx.v` |
| Machine | one shard |
| Pins | TXD `uo_out[2]` (1 = recessive), bus level `ui_in[3]` |
| Datapath | count1 as the bit clock, comm, the bit-stuff unit inserting stuff bits, the CRC unit, count3 counting frame bits against a limit from the host |
| Host | Pack the header and data as a bit stream into the FIFO, write the bit count, toggle host bit 0. Flags report "acknowledged" and "lost arbitration". |

**Verification**

- RTL, `test_can_tx`: a CAN node model decodes and acknowledges: a 3-byte
  frame, identifier 0 with eight zero bytes (a stuff bit every five bits),
  no data, 0xFF / 0x00 patterns, a frame nobody acknowledges, and one lost
  in arbitration.
- RTL, `test_can_loop`: fractured with `can_rx`; see below.
- Gate level: passed.  FPGA: 2026-12-25, the test board's SN65HVD230 at
  500 kbit/s against a candleLight USB adapter: 100 frames of 0 to 8 bytes
  received and echoed (identifier + 1, each byte + 1), 100 echoes decoded
  by the adapter, 0 errors, 1.3 ms median round trip through the firmware
  (`docs/chroma_verification_log.md`).

## can_rx

A CAN 2.0A receiver (13 states) that acknowledges good frames.

| | |
| --- | --- |
| Source | `chromas/chroma_can_rx.v` |
| Machine | one shard |
| Pins | bus level `ui_in[3]`, ACK drive `uo_out[1]` (a transceiver's TXD polarity: 0 = drive dominant, 1 otherwise) |
| Datapath | count1 as the bit clock, re-phased by the edge sampler on every recessive-to-dominant edge so the sample point sits 75 % into the bit; the bit-stuff unit dropping stuff bits; CRC-15; count3 with its limit taken from the frame's length code; timer 2, restarted at the end of the CRC field, marks the CRC delimiter's end (the ACK starts there) and 1.25 bits later the ACK's end; count2 against COMPARE tells whether a stuff bit follows the CRC |
| Host | Reads the header and data bytes from the FIFO at the interrupt after the end of frame. |

**Verification**

- RTL, `test_can_rx`: a bus model at 64 clocks per bit: a 3-byte frame,
  all-zero identifier and data, identifier 0x7FF with no data, a bad CRC
  (not acknowledged), 0xFF / 0x00 patterns, two frames back to back
  with the minimum spacing, and two whose CRC ends in five equal bits (a
  stuff bit before the delimiter).  The model samples at 87.5 % of the
  bit and checks that the CRC and ACK delimiters are recessive there.
- RTL, `test_can_loop`: a complete node.  `can_rx` in shard 0 and `can_tx`
  in shard 1 share a wired-AND bus; frames sent by shard 1 arrive in
  shard 0's FIFO, shard 1 sees shard 0's ACK, and both interrupt.
- Gate level: passed.  FPGA: 2026-12-25, with `can_tx` against a
  candleLight adapter at 500 kbit/s: 100 of 100 frames received and
  acknowledged, see `can_tx`.  Three fixes came out of it: the ACK output
  now has a transceiver's polarity, the ACK starts at the CRC delimiter's
  end instead of its 75 % sample tick (a form error for a controller
  sampling at 87.5 %), and a stuff bit after a CRC ending in five equal
  bits is waited for.

## hdlc_tx

A synchronous HDLC / SDLC transmitter (11 states).  It drives the clock
and data, idles with flags, and sends frames with zero insertion and a
16-bit frame check sequence.

| | |
| --- | --- |
| Source | `chromas/chroma_hdlc_tx.v` |
| Machine | one shard |
| Pins | TXC `uo_out[3]`, TXD `uo_out[2]` |
| Datapath | count1 as a half-bit clock, comm, count2 counting ones in a row, CRC-16 / X.25. The generic datapath only: the state machine sends the stuff bit itself. |
| Host | Write a frame into the FIFO and toggle host bit 0; interrupt after the closing flag. |

**Verification**

- RTL, `test_hdlc_tx`: a decoder model checks a plain frame, one full of
  ones and 0x7E (zero insertion), one byte, 16 bytes (the small FIFO
  full), the clock period, and 200 bytes from the SRAM FIFO.
- RTL, `test_hdlc_loop`: fractured with `hdlc_rx`; see below.
- Gate level: passed.  FPGA: not yet run.

## hdlc_rx

A synchronous HDLC / SDLC receiver (10 states): flags, zero deletion,
aborts and the frame check sequence.

| | |
| --- | --- |
| Source | `chromas/chroma_hdlc_rx.v` |
| Machine | one shard |
| Pins | RXC `ui_in[2]`, RXD `ui_in[3]` |
| Datapath | count2 counting ones in a row, comm fed through a conditional output, CRC-16 / X.25, count3 counting bytes. The generic datapath only. |
| Host | Each frame's bytes, FCS included, arrive in the FIFO; one interrupt per frame, and a flag says whether the FCS was good. |

**Verification**

- RTL, `test_hdlc_rx`: a line model at 16 clocks per bit: a plain frame,
  one needing zero deletion, a bad FCS, two frames sharing one flag, an
  abort mid-frame, a 62-byte frame, and idle patterns that report nothing.
- RTL, `test_hdlc_loop`: `hdlc_tx` in shard 1 looped into `hdlc_rx` in
  shard 0, at 16-clock bits and at the transmitter's fastest, 10-clock
  bits.
- Gate level: passed.  FPGA: not yet run.

## lin_slave

A LIN 2.x slave node (31 states) on one bus wire: break detection, sync and
protected identifier, one subscribe frame (the data into FIFO A with the
checksum verified) and one publish frame (the data from FIFO B with the
checksum appended), classic or enhanced checksum by the identifier, a
wake-up pulse on request.  No RTL change: the checksum with its end-around
carry is the CRC register in counter mode with the 8-bit accumulator.

| | |
| --- | --- |
| Source | `chromas/chroma_lin_slave.v` |
| Machine | unfractured |
| Pins | bus level `ui_in[0]` (also the shifter input), pull-low `uo_out[1]` (a transceiver's TXD is its inverse) |
| Datapath | count1 as the receive bit clock re-centred by the sampler on every falling edge (the UART receiver's scheme) and as the checksum addend, timer 2 as the transmit bit clock, count3 counting dominant ticks for the break, the CRC register in counter mode with acc8 as the checksum, constants for the sync check |
| Host | PRELOAD = bit - 1 (256 clocks or more), PRELOAD2 the same for transmit; the subscribe data arrives in FIFO A with `crc_ok` as the checksum verdict; publish data is staged in FIFO B. |

**Verification**

- RTL, `test_lin`: a LIN master model at a scaled bit of 320 clocks:
  subscribe frames of 2 / 4 / 8 bytes with the enhanced checksum and 4 / 8
  classic (the go-to-sleep request), publish frames of 2 and 8 bytes
  enhanced and 8 classic (the slave response frame), a PID with a corrupted
  parity bit, a corrupted checksum (flagged, data in the FIFO), foreign IDs
  answered by another node, breaks of 10 (ignored), 11, 13 and 26 bits, a
  wake-up pulse.
- RTL, `test_lin_rates`: 19.2, 9.6 and 20 kb/s at 60 MHz, the response
  space and the slave's bit timing measured.
- Gate level: passed.  FPGA: not yet run.

## m1553_rx and m1553_tx

A MIL-STD-1553B remote terminal as a fractured pair (13 + 13 states): the
receiver decodes the 1 Mb/s Manchester II bus without the CFG3 recoverer
(its half-bit field stops short of 1553's 30 clocks and would lock on the
sync's flats), using count1 as a flat timer that tells a sync half from a
data flat; the transmitter answers with the status word and data words
staged in FIFO B after the response delay.  No RTL change.

| | |
| --- | --- |
| Source | `chromas/chroma_m1553_rx.v`, `chromas/chroma_m1553_tx.v` |
| Machine | fractured: rx in shard 0, tx in shard 1 |
| Pins | RXD `ui_in[3]`, parity-error pulse `uo_out[3]`; TXD `uo_out[1]`, TXEN `uo_out[2]` |
| Datapath | rx: count1 as the flat timer, timer 2 as the bit clock at 75 % of each bit, the parity as a latched XOR, comm MSB first, count2 as the bit count, count3 for the address match, constants for the own address; tx: timer 2 as the half-bit clock, count2 for the sync halves, comm from FIFO B, count3 for the parity position |
| Host | rx: the received words in the FIFO, an interrupt at the end of a message; tx: the status word's two bytes (and a transmit command's data words) in FIFO B before the command arrives.  The shards talk through the fractured inputs 26 / 27 and the semaphore. |

**Verification**

- RTL, `test_m1553`: a bus controller model at a scaled bit of 20 clocks:
  BC-to-RT 1 / 4 / 32 data words with the status answer timed, RT-to-BC
  1 / 4 / 7 words from FIFO B, host-chosen status bits, a command for
  another RT (ignored), parity errors in the command and in a data word
  (interrupt, no status), messages at the minimum gap.
- RTL, `test_m1553_rate`: 60 clocks per bit (1 Mb/s at 60 MHz), response
  time in microseconds.
- Gate level: passed.  FPGA: not yet run.

## jtag_master

A JTAG (IEEE 1149.1) controller (14 states).  It generates TCK, walks the
target's TAP state machine with TMS, and shifts IR and DR bits.

| | |
| --- | --- |
| Source | `chromas/chroma_jtag_master.v` |
| Machine | unfractured, both FIFOs |
| Pins | TCK `uo_out[1]`, TMS `uo_out[2]`, TDI `uo_out[3]`, TDO `ui_in[2]` |
| Datapath | count1 for the TCK half period, comm, count3 counting the bits of an operation against a limit from the host |
| Host | One operation is 1 to 256 bits: write the bit count, put the bytes in FIFO B, pick WALK (the bytes are a TMS pattern) or SCAN (the bytes are TDI) with host bit 1, and toggle host bit 0. The TDO bits come back in FIFO A. Scans can be chained for registers longer than 256 bits. |

**Verification**

- RTL, `test_jtag_master`: a TAP model: reset, IDCODE, an IR scan, a
  20-bit register written and read back, BYPASS, and a 300-bit register
  scanned in three chained operations.
- Gate level: passed.
- FPGA (2026-12-26): `test/programs/jtag` against a Xilinx Zynq XC7Z020
  board: after a TAP reset the chain reads 23727093 (the PL TAP, nearest
  TDO) and 4BA00477 (the ARM DAP); a chain discovery by shifting ones
  then zeros measures the IR at 10 bits (6 + 4), the DR at 2 in BYPASS
  and 64 with IDCODE; the IR capture values are 110101 and 0001; a
  16-bit pattern comes through BYPASS two bits late; the Debug Port's
  CTRL/STAT written with the power-up requests through DPACC reads back
  F0000000 with every ACK OK; the IDCODEs read right 10 times each at
  TCK = 1, 2, 5 and 10 MHz.  Two wiring lessons on the way, in
  `docs/chroma_verification_log.md`.

## swd_host

An ARM Serial Wire Debug host (20 states): requests, turnarounds, the
acknowledge, reads and writes.

| | |
| --- | --- |
| Source | `chromas/chroma_swd_host.v` |
| Machine | unfractured, both FIFOs |
| Pins | SWCLK `uo_out[1]`, SWDIO out `uo_out[2]`, SWDIO output enable `uo_out[3]` (external buffer), SWDIO level `ui_in[2]` |
| Datapath | count1 for the clock, comm, count3 counting bits |
| Host | Two operations, started by toggling host bit 0. RAW sends a bit sequence from FIFO B (line reset, JTAG-to-SWD switch, idle cycles). TRANSFER sends a request byte and runs the read or write that follows; the acknowledge and any read data come back in FIFO A. |

**Verification**

- RTL, `test_swd_host`: a target model: the line reset, reading DPIDR,
  registers written and read back, WAIT and FAULT responses, a missing
  target, a write with wrong parity; the clocks of every operation are
  counted and the line is checked never to be driven from both ends.
- Gate level: passed.  FPGA: not yet run.

## ps2_host

The host side of a PS/2 port (16 states): what a keyboard or mouse plugs
into.

| | |
| --- | --- |
| Source | `chromas/chroma_ps2_host.v` |
| Machine | one shard |
| Pins | CLK pull-low `uo_out[1]`, DATA pull-low `uo_out[2]` (external open-drain buffers), CLK level `ui_in[2]`, DATA level `ui_in[3]` |
| Datapath | the edge sampler on CLK's falling edges, comm, count1 as the request hold time and in-frame time-out, timer 2, constants for the command byte and its parity |
| Host | Received bytes arrive in the FIFO with an interrupt when parity and stop bit are right; errors are counted. To send a command, put it in K0 with its parity in K1 and toggle host bit 0. |

**Verification**

- RTL, `test_ps2_host`: a device model: bytes of every parity, a wrong
  parity, a wrong stop bit, a frame that stops, a glitch on CLK; commands
  with the device's acknowledge and reply, a device that does not
  acknowledge, no device at all, and a command while the device is
  sending.
- Gate level: passed.
- FPGA, test board with an optical PS/2 mouse (2026-12-22): reset, read-ID
  and enable-reporting commands answered, movement packets decoded, but one
  frame in four lost: DATA-to-CLK crosstalk on the board (4.7 k pull-ups,
  10 k series read-back) made a false CLK falling edge at each DATA 1 to 0
  transition.  Two fixes, both verified: `ps2_host_deb` qualifies CLK edges
  in the chroma (0 errors, 2026-12-22); a 1 nF capacitor from the CLK input
  to ground lets this chroma run unchanged (2026-12-24: 1059 packets, 3185
  bytes, 0 errors in 40 s).  The capacitor was removed again on 2026-12-25
  (it filtered the I2C read-back on the same line), so on the board as it is
  PS/2 means `ps2_host_deb`.

## ps2_host_deb

The PS/2 host again (24 states, the whole machine), with every CLK edge
the sampler reports qualified before it is used: a Q state waits COMPARE
clocks on count2 and looks at CLK again; still low, the edge was real;
high, it was a glitch and the pending edge is dropped.  Written after the
test board's mouse showed a dip of a few hundred ns coupled from DATA onto
CLK at every DATA fall, which the 16-state chroma took for a clock.

| | |
| --- | --- |
| Source | `chromas/chroma_ps2_host_deb.v` |
| Machine | unfractured |
| Pins | as `ps2_host`: CLK pull-low `uo_out[1]`, DATA pull-low `uo_out[2]`, CLK level `ui_in[2]`, DATA level `ui_in[3]` |
| Datapath | as `ps2_host`, plus count2 against COMPARE as the qualifying time (120 clocks = 2 us at 60 MHz: longer than a dip, shorter than the 5 us PS/2 minimum from DATA to CLK) |
| Host | as `ps2_host`; set COMPARE to the qualifying time. |

**Verification**

- RTL, `test_ps2_host_deb`: everything `test_ps2_host` does, then with the
  device model coupling a dip onto CLK at every DATA fall as the board's
  mouse does: every byte right, commands acknowledged through the dip at
  the acknowledge, and a dip longer than the qualifying time is a clock
  again.
- Gate level: passed.
- FPGA, test board (2026-12-22): the optical mouse that cost `ps2_host`
  one frame in four: 30 s, 39 bytes, 11 packets, 0 errors; a keyboard's
  scan codes decoded; NuttX's `tinyqv_ps2.c` on this chroma gives
  `/dev/mouse0`, the pointer drawn by the board's TUI.

## spw_tx

The transmit half of a SpaceWire link (ECSS-E-ST-50-12C, 15 states):
Data-Strobe encoding, characters with parity, NULLs when idle, flow-control
tokens, and data under credit.

| | |
| --- | --- |
| Source | `chromas/chroma_spw_tx.v` |
| Machine | one shard |
| Pins | D `uo_out[1]`, S `uo_out[2]` |
| Datapath | count1 as the bit clock, comm, the CRC unit used as a parity accumulator, count2 as the flow-control credit, constants for the control characters |
| Host | Push data bytes into the FIFO; request an FCT, end of packet or error end of packet with host bits. Fractured, the credit arrives from the receiving shard over the semaphore. |

The bit period cannot be shorter than 6 clocks, which is 10 Mb/s at
60 MHz, the rate a SpaceWire link starts at.

**Verification**

- RTL, `test_spw_tx`: a decoder model recovers the bits from the edges of
  D xor S and checks every character's parity, the NULLs, FCTs, data under
  credit and packet ends.
- RTL, `test_spw_tx_fractured`: on shard 1, with a stub chroma on shard 0
  supplying credit by semaphore.
- RTL, `test_spw_link`: see `spw_rx`.
- Gate level: passed.  FPGA: not yet run.

## spw_rx

The receive half of a SpaceWire link (15 states), and the passive end of
link start-up.

| | |
| --- | --- |
| Source | `chromas/chroma_spw_rx.v` |
| Machine | one shard |
| Pins | D `ui_in[1]`, S `ui_in[2]` |
| Datapath | the edge sampler clocked by D xor S, comm, count1 as the disconnect time-out (850 ns), count2 counting character bits, the CRC unit as a parity accumulator |
| Host | Data bytes and packet-end marks arrive in the FIFO. Each received FCT becomes a semaphore to the transmitting shard. Any link error interrupts the host and silences the transmitter; the link then re-forms by itself. |

**Verification**

- RTL, `test_spw_rx`: with `spw_tx` on shard 1 and an encoder model as the
  other end: link start, FCTs into the transmitter's credit, packets with
  their ends, NULLs and FCTs inside a packet, then every link error
  (parity on data, on control, on a NULL, a bad escape sequence, a
  time-code, the lines stopping) and recovery without the host.
- RTL, `test_spw_link`: both chromas against a model of the standard's
  link state machine: the link reaches Run on the first attempt, packets
  go both ways, and a parity error or the other end switching off and on
  takes the link down and brings it back with nothing done by the host.
- Gate level: passed.  FPGA: not yet run.

## vga_px and vga_ln

A 160 x 120 RGB222 frame buffer shown at 640 x 480 timing on the
[Tiny VGA Pmod](https://github.com/mole99/tiny-vga).  The two chromas
always run as a pair: `vga_px` on shard 1 produces a line of pixels and the
horizontal sync, `vga_ln` on shard 0 counts lines and produces the vertical
sync.

| | |
| --- | --- |
| Source | `chromas/chroma_vga_px.v`, `chromas/chroma_vga_ln.v` |
| Machine | both shards, fractured; FIFO B on the SRAM |
| Pins | R1 G1 B1 `uo_out[2:0]`, VSync `uo_out[3]`, R0 G0 B0 `uo_out[6:4]`, HSync `uo_out[7]` |
| Datapath, pixel shard | comm driving six colour pins at once; count1 as the pixel-unit timer; count2 counting pixels; timer 2, the counter mode and count3 for the front porch, sync and back porch; the SRAM FIFO's line replay |
| Datapath, line shard | the 32-bit counter for the active lines, count2 for the blanking lines, count3 for the four showings of each source line |
| Between the shards | a semaphore per line from the pixel shard (the line clock); "active lines" and "replay" level signals from the line shard |
| Host | The frame buffer is in PSRAM B. The line shard interrupts once per source line; the handler starts one 160-byte TX DMA copy of the next line into FIFO B. |

Each source line is fetched once and shown four times: on the first three
showings the FIFO replays the bytes it pops, and on the fourth it consumes
them while the next line arrives behind.

**Verification**

- RTL, `test_vga_pins`: the six-lane colour output and `uo_out[0]` routing.
- RTL, `test_vga`: a frame checker over two shortened frames: line timing,
  pixel data, black in the blanking, vertical structure, and the four
  showings of each line.
- Firmware, `vga_verify`: TinyQV serving the line interrupt with the TX
  DMA from a frame buffer in the PSRAM model; every pixel of two frames
  checked.  7 of 7 at gate level on the previous layout.
- Gate level: the cocotb tests passed on the current layout.
- **FPGA: run on the Arty A7 at 60 MHz under NuttX.**
  - An on-board checker counts 525 lines per frame with a constant line
    length, and a per-frame colour checksum matches simulation.
  - Captured from outside by a second board (a Tiny Tapeout demo board's
    RP2350 sampling the eight VGA pins): sync timing measured, and all
    three replays of all 120 source lines identical to the first showing.
  - Displayed on a real monitor, with an animated demo.
  - The NuttX console is carried on a line in the vertical blanking and
    decoded by the second board; a 3,501-byte session matched the wired
    console byte for byte.
  - This work found and fixed two hardware faults: bytes lost when a DMA
    copy met a replay, and a TinyQV hang when an interrupt arrived during
    a two-instruction store.  The full record is in
    [chroma_verification_log.md](chroma_verification_log.md).

## adpcm

An IMA ADPCM decoder (30 states): nibbles from FIFO B, one 16-bit PCM
sample per nibble in the CRC register, an interrupt per sample.  The
chroma that asked for the 2026-12-23 counter paths (count1 from comm, add
and subtract into the counter, export a byte, the step ROM).

| | |
| --- | --- |
| Source | `chromas/chroma_adpcm.v` |
| Machine | unfractured |
| Pins | none |
| Datapath | the CRC register in counter mode as the predictor with one compare for both clamps, count1 as the step halved by the wide shifter between the terms, count2 as the step index with both clamps, the nibble parked in the FSM flags, the step ROM read at count2 |
| Host | CFG3 counter mode, CRC_EXPECTED 0x10000, K0 88, K1 0xFF; push nibbles into FIFO B (or stream them with the TX DMA), read the sample at CRC minus 32768 on each interrupt. |

**Verification**

- RTL, `test_adpcm`: an encoded clip through the chroma against the IMA
  reference decoder, every sample equal, both clamps and both index limits
  exercised.
- Gate level: passed.
- FPGA, test board (2026-12-24): `test/programs/adpcm_play` decodes clips
  from flash into PSRAM; 200 000 nibbles decoded bit-exactly against the
  Python model (the same hash on four runs), 133 to 136 instructions per
  sample on the host side.  Decoder and DAC cannot run together (both use
  the CRC register and count1), so a clip is decoded, then played by
  `sddac2`.  Notes in `docs/notes/adpcm_board_notes.md`.

## sddac

An audio DAC as 8-bit PWM on one pin (5 states): a 256-clock period
(234 kHz at 60 MHz), high for `sample` clocks, one sample popped from the
FIFO per period, the idle level K0 when the FIFO runs dry.

| | |
| --- | --- |
| Source | `chromas/chroma_sddac.v` |
| Machine | one shard |
| Pins | PWM `uo_out[2]` |
| Datapath | timer 2 as the period, count3 with its limit loaded from the popped sample as the high time, the FIFO in TX mode with the almost-empty interrupt |
| Host | PRELOAD2 = 256 k - 1; push samples, refill on the interrupt; an RC on the pin at about 20 kHz. |

**Verification**

- RTL, `test_sddac`: the pin sampled every clock and cut into periods at
  the state trace: every period 256 clocks, its high time the sample (a
  16-step ramp, 0 and 255 included), one pop per period, the idle level
  before the first sample and after an underrun, the interrupt per
  underrun.
- Gate level: white-box (its Peek reads the shard's state), skipped by design.  FPGA: not yet run (the PDM
  version `sddac2` went to the board instead).

## sddac2

The DAC as a first-order sigma-delta modulator (5 states): the sample is
added to an 8-bit accumulator every clock and the carry is the pin, a PDM
stream at the clock rate (60 Mb/s) with no carrier line.  On the counter
paths: the accumulator is the CRC register with acc8, the sample sits in
count1.

| | |
| --- | --- |
| Source | `chromas/chroma_sddac2.v` |
| Machine | one shard |
| Pins | PDM `uo_out[2]` |
| Datapath | the CRC register in counter mode with acc8 as the accumulator (input 22 = the carry), count1 loaded from comm as the addend, timer 2 as the sample period, the FIFO in TX mode with the almost-empty interrupt |
| Host | CFG3 counter mode; PRELOAD2 = period - 1 (7500 for 8 kS/s, 1249 for 48 kS/s); push samples or stream them from PSRAM with the TX DMA into the SRAM FIFO; an RC on the pin. |

**Verification**

- RTL, `test_sddac2`: pin and state sampled every clock: over each period
  the number of ones equals the sample (a 16-step ramp), one pop per
  period, the idle level and the interrupt on underrun.  A spectral
  check against the PWM version: in-band error -83.5 dB (PWM -40.4), the
  234 kHz line -42.7 dB (PWM +0.3).
- Gate level: skipped by design (the test reads the accumulator inside the
  RTL).
- FPGA, test board (2026-12-24): clips from flash at 8 and 48 kS/s (the
  48 kS/s clip up-sampled x6), 0 underruns, measured on the pin through
  the Arty's series resistor with a Saleae Logic Pro 16 at 50 MS/s: the
  zero-order-hold images at 8 kS/s at -17 / -19 dBc as the sinc predicts,
  at 48 kS/s -52 / -62 dBc, SINAD 34.6 dB, noise 50 to 55 dB below the
  tone (simulation 56.0).  Plots in the verification blog.

## sdadc

A sigma-delta ADC from one input and one output pin (2 states) with an
external RC integrator: every clock the FSM reads the comparator (the pin's
own input threshold) and drives the feedback pin with its complement, so
the loop holds the RC node at the threshold and the fraction of ones is
Vin / Vdd.  count1 totals the ones; timer 2 marks the conversion window
and the host differences two readings.

| | |
| --- | --- |
| Source | `chromas/chroma_sdadc.v` |
| Machine | one shard |
| Pins | comparator `ui_in[2]`, feedback `uo_out[1]` |
| Datapath | count1 as a 32-bit free-running total of the ones, timer 2 as the window |
| Host | PRELOAD2 = N - 1; on each interrupt read COUNT1 and subtract the previous reading: N - 1 is full scale, resolution about log2(N) bits (N = 1024: 58.6 kS/s at 10 bits). |

**Verification**

- RTL, `test_sdadc`: an RC integrator model (two equal resistors into one
  capacitor, the comparator at Vdd / 2) at five input levels: every window
  exactly N clocks, the counts against the model, a late read merging two
  windows without losing a count.
- Gate level: white-box (its Peek reads the shard's state and count1), skipped by design.  FPGA: not yet run.

## sdadc2

The sigma-delta ADC with its window count delivered through the FIFO (6
states): the ones are counted in the CRC register's counter and at every
timer-2 tick the count's two bytes are exported into comm and pushed, so
the RX DMA can move the samples into PSRAM.  Five clocks a window are not
counted: full scale is N - 5.

| | |
| --- | --- |
| Source | `chromas/chroma_sdadc2.v` |
| Machine | one shard |
| Pins | comparator `ui_in[2]`, feedback `uo_out[1]` |
| Datapath | the CRC register in counter mode as the count, exported a byte at a time into comm (the counter paths), the FIFO in RX mode with the almost-full interrupt, timer 2 as the window |
| Host | CFG3 counter mode; PRELOAD2 = N - 1; read two bytes per window from the FIFO, low byte first, or let the RX DMA ring them into PSRAM. |

**Verification**

- RTL, `test_sdadc2`: the same RC model at five levels: window starts
  exactly N clocks apart, the two bytes per window against the model, the
  almost-full interrupt.
- Gate level: skipped by design (the test reads the counter inside the
  RTL).  FPGA: not yet run.

## i2s_mic

An I2S master for one MEMS microphone (10 states): the chroma generates the
bit clock CK from count1 wrapping at PRELOAD (every tick toggles CK, so CK =
clk / (2 (PRELOAD + 1)): 3.0 MHz at 60 MHz with PRELOAD 9) and the word
select WS = CK / 64 (count2 counts the 32 CK periods of each half, COMPARE
31, and WS toggles on a falling edge of CK), holds the microphone's L/R
pin low (left channel), shifts the 24 data bits of the WS-low half into
comm MSB first (sampled at the end of each CK high half, one CK after the
WS edge for the MSB) and pushes each byte into the RX FIFO: three bytes
per sample, most significant first, two's complement.  count3 (limit 3)
counts the bytes of a sample so exactly 24 bits are shifted per frame and
the byte framing never drifts.  46.875 kS/s at 3.0 MHz.

| | |
| --- | --- |
| Source | `chromas/chroma_i2s_mic.v` |
| Machine | one shard |
| Pins | CK `uo_out[1]`, WS `uo_out[2]`, L/R `uo_out[3]` (low), data `ui_in[1]` |
| Datapath | count1 counting up with wrap at PRELOAD as the CK half-period tick, count2 as the CK counter of a WS half (COMPARE 31), count3 as the byte counter (limit 3), comm as the shifter from `ui_in[1]`, the FIFO in RX mode with the almost-full interrupt |
| Host | PRELOAD = CK half period - 1; COMPARE = 31; LIMIT3 = 3; CFG1 for the almost-full interrupt if wanted; read three bytes per sample from the FIFO (never flush it while running: the first push after enable is a sample's first byte); CFG0[31] puts the 2 KB SRAM FIFO under it (682 samples) so the host can print between reads. |

**Verification**

- RTL, `test_i2s_mic`: an I2sMic model (24-bit words in a 32-bit slot, the
  MSB one CK after the WS edge, driving only its half, a 3-clock output
  delay): CK every 20 clocks from the first edge, WS every 64 CK with its
  edges on CK falling edges, L/R low; 41 samples (signs, full scale,
  patterns, a ramp) bit-exact as byte triples; the almost-full interrupt
  at 12 bytes and the framing intact after the reads paused; 40 samples
  collected in the SRAM FIFO; PRELOAD 11 (CK 2.5 MHz).
- Gate level: passed (the same test on `test/gate_level_netlist.v`, the
  rs2 netlist, 2026-12-27; pins and registers only).
- FPGA, Arty A7 (2026-12-27): an MSM261S4030H0 on CK `uo1`, WS `uo2`,
  L/R `uo3`, DA `ui1` at 3.3 V, `test/programs/i2s_mic`: 46,875 samples
  per second (rdcycle-timed, 46,874 S/s), 0 FIFO overflows with the SRAM
  FIFO and a register-only read loop (about one idle poll per sample of
  headroom; the first, PSRAM-bound loop managed only 40.4 kS/s), 17
  one-second passes, each DC offset within +-25 LSB of zero, idle noise
  780 to 1070 LSB RMS (24-bit scale: -78 dBFS), peaks +-4000 LSB; a 4096-
  sample dump analysed on the host: only 0x00 / 0xff in the top byte, no
  jumps, every bit toggling, a spectrum rising below 500 Hz (room and
  handling noise, +26 dB over the 5-15 kHz floor) with no comb and no tone
  above -84 dBFS.  Capture, spectrum and plot in `docs/notes/i2s_mic_2026-12-27/`.
  Tone test (2026-12-27, Mac speaker, `DUMP_EVERY_PASS`): 1000, 2500, 440
  and 6000 Hz tones came back at 1001.4, 2500.5, 440.6 and 5999.6 Hz
  (2.9 Hz resolution, so the 46,875 S/s rate is confirmed to 0.1 %),
  45 to 70 dB above the floor, second harmonic -38 to -70 dB; the
  440 Hz tone reached -44 dBFS (53,000 LSB).  A broad hump at 17-20 kHz
  is the microphone's own resonance / noise shaping.  Log, per-pass
  analysis and spectra: `console_tones.txt`, `mic_passes.py`,
  `tone_spectra.svg` in the same directory.

## prbs_gen and prbs_chk

A bit-error-rate tester as a pair (6 + 7 states): the generator sends a
PRBS-7 stream (x^7 + x^6 + 1, period 127) at a bit clock set by PRELOAD
with a lab BERT's "inject one error" button; the checker recovers the bit
clock from the data edges, seeds its own LFSR from eight received bits,
then runs free and compares every bit with its prediction, counting errors
in the 32-bit counter and declaring loss of sync on too many in a window.
The LFSR is the comm shifter with the feedback computed in a LUT2 and
shifted in through cond_out, since the CRC unit's state cannot be read.
No RTL change.

| | |
| --- | --- |
| Source | `chromas/chroma_prbs_gen.v`, `chromas/chroma_prbs_chk.v` |
| Machine | one shard each; a fractured pair or alone |
| Pins | gen: TX `uo_out[1]`; chk: RX `ui_in[2]`, SYNC `uo_out[2]`, ERR `uo_out[3]` |
| Datapath | gen: comm as the LFSR, count1 as the bit clock, the sampler counting host-bit toggles into count2 as the injection request; chk: comm as the LFSR, count1 re-centred by the sampler on every RX edge, the prediction parked in a latched input, count3 as the window, count2 as the window's errors, the CRC register in counter mode as the error total |
| Host | gen: PRELOAD = bit - 1, the seed in COMM, host bit 0 to run, flip host bit 1 to inject one error (the minimum bit is 2 clocks, 30 Mb/s); chk: PRELOAD, the window in LIMIT3 and its error threshold in COMPARE, read the error total in the CRC register. |

**Verification**

- RTL, `test_prbs`: the generator alone against the PRBS-7 reference (a
  full period, the period itself, the bit timing, three injected errors);
  the checker alone against a Python source (lock, zero errors over 1000
  bits, the exact count of five sparse errors, an inserted and a dropped
  bit each re-synchronising, a burst declaring loss of sync); the two
  fractured together with injected errors counted one for one.
- Gate level: passed (`test_prbs`, run of 2026-12-24).  FPGA: not yet run.

## mfm_flux

A Greaseweazle-style raw flux recorder (5 states) for a floppy drive's
READ DATA line: one byte per flux transition, the time since the previous
one in units of two clocks, pushed into the RX FIFO (or on to PSRAM by the
RX DMA), with marker bytes at INDEX's edges.  No RTL change.

| | |
| --- | --- |
| Source | `chromas/chroma_mfm_flux.v` |
| Machine | one shard |
| Pins | READ DATA `ui_in[2]`, INDEX `ui_in[3]` |
| Datapath | count1 as a two-clock tick, the CRC register in counter mode counting ticks and saturating at 255 through CRC_EXPECTED, the sampler's pending flag on each flux, the count exported into comm and pushed, count3 as a one-bit INDEX flag, constants for the markers |
| Host | PRELOAD 1, CRC_EXPECTED 255, LIMIT3 1, K0 0, K1 1; the FIFO in RX mode, the SRAM FIFO and the RX DMA for a whole revolution. |

**Verification**

- RTL, `test_mfm_flux`: a generated HD sector's flux: every interval byte
  bit-exact (floor(T / 2) - 1), the INDEX markers, the saturation on a
  long gap.
- RTL, `test_mfm_loop`: `mfm_play` in shard 1 drives WRITE DATA, mirrored
  into READ DATA, into this chroma in shard 0: the stream comes back with
  its timing; part 2 plays a real capture.
- RTL, `test_mfm_real`: slices of real disks captured with a KryoFlux
  and in SCP format (an HD PC 1.44 MB disk from the index to sector 2, a
  DD Atari ST disk to sector 1) replayed into the pin, the bytes against
  the capture's intervals.  The captures are not in the repository (they
  are disk images); the test skips itself when they are absent.
- Gate level: skipped by design (the tests read internal signals).
- FPGA: not yet run; no drive is wired to the test board.

## mfm_play

The write side of the floppy pair and the loopback source for the capture
chroma (10 states): interval bytes popped from the TX FIFO (the SRAM FIFO
fed by the TX DMA, or the host), WRITE DATA pulsed once per byte at 2 x
byte + 2 clocks after the previous pulse, WRITE GATE held for the stream
and dropped when the FIFO runs dry.  A capture plays back to within one
clock of the original.

| | |
| --- | --- |
| Source | `chromas/chroma_mfm_play.v` |
| Machine | one shard |
| Pins | WRITE DATA pull-low `uo_out[1]`, WRITE GATE pull-low `uo_out[2]`, INDEX `ui_in[3]` |
| Datapath | timer 2 as a two-clock tick restarted at each pulse, count1 as the next interval loaded from comm and counted down, count2 as the pulse width against COMPARE, the FIFO read one byte ahead, the sampler on INDEX's falling edge to start a track write |
| Host | COMPARE 16 (an 18-clock pulse); push the bytes (markers stripped), toggle host bit 0; host bit 1 starts at once instead of at INDEX. |

**Verification**

- RTL, `test_mfm_loop`: see `mfm_flux`: the loopback through the pins of
  a generated sector and of a real capture, the gate dropping at the end
  and on an underrun with the interrupt.
- Gate level: skipped by design.  FPGA: not yet run; no drive is wired.

## mfm_dec

An MFM decoder in hardware (16 states) for HD disks: the A1 sync marks
found from the flux intervals (the L M L sequence that legal MFM has
nowhere else), the data bits separated from the clock bits by a phase the
FSM carries in its state, every byte pushed into the RX FIFO, the CRC-16
(CCITT, preset 0xFFFF at the first A1) in the CRC unit so `crc_ok` is 1
right after a good ID or data field.  The host reads the track as a byte
stream.  DD disks need a wider count2 (the RTL wish) and go through
`mfm_flux` with a software decode.

| | |
| --- | --- |
| Source | `chromas/chroma_mfm_dec.v` |
| Machine | one shard |
| Pins | READ DATA `ui_in[2]` |
| Datapath | count2 against COMPARE and count1 counting down from PRELOAD as the two interval thresholds, reset at every flux by the sampler; comm MSB first through the shifter with a CRC update per bit, count3 as the bit count with its limit reloaded per byte, constants for the six data bits of the A1 passed before the lock |
| Host | COMPARE 150 and PRELOAD 210 at 60 MHz for HD; CRC_POLY 0x1021; re-arm the hunter for the next field through the debugger (load state H0), as an FDC's READ ID / READ DATA do. |

**Verification**

- RTL, `test_mfm_dec`: generated HD tracks: the A1 hunt, the data bits,
  the bytes against the track image, `crc_ok` after every ID and data
  field, the re-arm between fields; part 3 decodes a real HD capture.
- Gate level: skipped by design.  FPGA: not yet run; no drive is wired.

## Unit-test chromas

These exist to exercise one hardware feature each.  They drive no
protocol and most drive no pins.

| Chroma | What it exercises | RTL test |
| --- | --- | --- |
| `fifo_loop` | Shard 0 owning both FIFOs: every byte the host pushes into FIFO B is moved to FIFO A. Also the vehicle for the SRAM FIFO and 32-bit FIFO access tests. | `test_fifo_loop`, `test_fifo32`, `test_sram_fifo` |
| `edge` | The edge-capture flops: counts pin transitions and host-bit toggles. Also used to test timer 2. | `test_edge`, `test_timer2` |
| `const_tab` | The constant table: six loads with each index mode. | `test_const_table` |
| `counter` | The CRC register as a 32-bit up / down counter with compare. | `test_counter` |
| `count3` | count2's command encoding and count3 with a limit taken from the data. | `test_count3` |
| `spw_fct_stub` | Stands in for a SpaceWire receiver: sets the semaphore a given number of times. | `test_spw_tx_fractured` |
| `cnt_paths` | The 2026-12-23 counter paths: count1 loaded from comm (two bytes make 16 bits), the count added to and subtracted by count1, the count exported a byte at a time into comm and the FIFO, the step ROM read at count2, the 8-bit accumulator with its carry. | `test_cnt_paths` |

Tests of the machine itself, not tied to a chroma:

| Test | What it checks |
| --- | --- |
| `test_registers` | Register access with PRISM disabled: the shard windows, FIFO and CRC registers. |
| `test_stew_integrity` | Patterns shifted through all eight CFGMEM macros and read back; the state word the core fetches for states in both banks. |
| `test_fractured` | Two unrelated chromas running at once, each on its own datapath. |
| `test_sampler` | The edge sampler on rising, falling and either edge, down to a 4-clock period. Skipped at gate level. |
| `test_timer2` | Timer 2 free-running, restarted on state entry, and one-shot, against a clock-by-clock model. Skipped at gate level. |
| `test_trace` | The tracer against a golden record of the core's internal signals, with each trigger type. Skipped at gate level. |

The three skipped tests compare against internal RTL signals that do not
exist by name in the netlist.
