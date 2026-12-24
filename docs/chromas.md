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

## How to read the entries

**Pins.**  `ui_in[n]` is PRISM input n and `uo_out[n]` an output pin.  A
chroma's pin choice is a default: inputs are selected by its state table
and outputs by its pin-routing word, so both can be moved.

**Machine.**  "One shard" means the chroma fits in 16 states and uses one
FIFO, so two such chromas can run at once with PRISM fractured.
"Unfractured" means it uses shard 0 with both FIFOs: FIFO B (written by the
host) for bytes to send and FIFO A (read by the host) for bytes received.

**Verification.**  Each entry lists three levels:

| Level | Meaning |
| --- | --- |
| **RTL** | The named cocotb test in `test/user_peripherals/prism/`, which loads the chroma through the CFGMEM loader and drives the pins with a model of the other device. |
| **Gate level** | The same test, unchanged, on the netlist of the layout. On the current candidate (`rs2`, 2026-12-24) the PRISM suite ran 128 tests at gate level: 118 passed, 10 skipped by design because they probe internal signals (trace, timer 2, the sampler, the sigma-delta Peek monitors, the MFM push monitor), 0 failed. |
| **FPGA** | Run on the Arty A7 build with real hardware. Recorded in [chroma_verification_log.md](chroma_verification_log.md). |

**FPGA status at a glance.**  Only the VGA pair has been run on the board
so far.  Every other entry says "not yet run"; these are to be filled in
as the board work proceeds.

## Summary

| Chroma | Protocol | Machine | RTL test | FPGA |
| --- | --- | --- | --- | --- |
| [uart_tx](#uart_tx) | UART transmit, 8N1, CRC-8 | one shard | `test_uart_tx`, `test_uart_loop` | not yet run |
| [uart_rx](#uart_rx) | UART receive, 8N1, CRC-8 | one shard | `test_uart_rx`, `test_uart_loop` | not yet run |
| [spislave](#spislave) | SPI slave, CRC-8 | one shard | `test_spislave` | not yet run |
| [spi_master](#spi_master) | SPI master, single / quad | unfractured | `test_spi_master` | not yet run |
| [i2c_master](#i2c_master) | I2C controller | unfractured | `test_i2c_master` | not yet run |
| [i2c_slave](#i2c_slave) | I2C target | unfractured | `test_i2c_slave` | not yet run |
| [onewire](#onewire) | 1-Wire master | unfractured | `test_onewire` | not yet run |
| [ws2812](#ws2812) | WS2812 LED string | one shard | `test_ws2812`, `test_fractured` | not yet run |
| [encoder](#encoder) | Quadrature encoder | one shard | `test_encoder`, `test_fractured` | not yet run |
| [gpio24](#gpio24) | 24-bit GPIO expander | one shard | `test_gpio24` | not yet run |
| [pio](#pio) | Logic analyser / waveform generator | unfractured | `test_pio` | not yet run |
| [usb_ls](#usb_ls) | USB low-speed device | unfractured | `test_usb_device` | enumerated by a Mac (2026-12-20) |
| [usb_fs](#usb_fs) | USB full-speed device | unfractured | `test_usb_fs_device`, `test_usb_fs_48` | enumerated by a Mac at 60 and 48 MHz, nsh over CDC ACM (2026-12-21) |
| [usb_fs_host](#usb_fs_host) | USB full-speed host | unfractured | `test_usb_fs_host`, `test_usb_fs_host_4` | enumerates an FTDI cable, a thumb drive and a wireless keyboard / mouse dongle (HID reports), bulk loopback, boot sector read (2026-12-22) |
| [usb_ls_host](#usb_ls_host) | USB low-speed host | unfractured | `test_usb_ls_host` | a low-speed keyboard enumerated and polled, key reports decoded (2026-12-24) |
| [eth_tx](#eth_tx) | 10BASE-T transmit | one shard | `test_ethernet_tx`, `test_ethernet_loop` | on a LAN switch (2026-12-20) |
| [eth_rx](#eth_rx) | 10BASE-T receive | one shard | `test_ethernet_rx`, `test_ethernet_loop` | on a LAN switch (2026-12-20) |
| [can_tx](#can_tx) | CAN 2.0A transmit | one shard | `test_can_tx`, `test_can_loop` | not yet run |
| [can_rx](#can_rx) | CAN 2.0A receive | one shard | `test_can_rx`, `test_can_loop` | not yet run |
| [hdlc_tx](#hdlc_tx) | HDLC transmit | one shard | `test_hdlc_tx`, `test_hdlc_loop` | not yet run |
| [hdlc_rx](#hdlc_rx) | HDLC receive | one shard | `test_hdlc_rx`, `test_hdlc_loop` | not yet run |
| [jtag_master](#jtag_master) | JTAG controller | unfractured | `test_jtag_master` | not yet run |
| [swd_host](#swd_host) | ARM SWD host | unfractured | `test_swd_host` | not yet run |
| [ps2_host](#ps2_host) | PS/2 host port | one shard | `test_ps2_host` | not yet run |
| [spw_tx](#spw_tx) | SpaceWire transmit | one shard | `test_spw_tx`, `test_spw_tx_fractured`, `test_spw_link` | not yet run |
| [spw_rx](#spw_rx) | SpaceWire receive | one shard | `test_spw_rx`, `test_spw_link` | not yet run |
| [vga_px + vga_ln](#vga_px-and-vga_ln) | VGA frame buffer | both shards | `test_vga`, `test_vga_pins`, `vga_verify` | **run on the board** |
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
- Gate level: passed.  FPGA: not yet run.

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
- Gate level: passed.  FPGA: not yet run.

## spislave

An SPI slave.  Received bytes go to the RX FIFO with a CRC-8; the byte to
send back is staged by the host.

| | |
| --- | --- |
| Source | `chromas/chroma_spislave.v` |
| Machine | one shard |
| Pins | CSB `ui_in[0]`, SCLK `ui_in[1]`, MOSI `ui_in[2]`, MISO `uo_out[2]` |
| Datapath | comm as the shift register, CRC-8, the FIFO |
| Host | Stage each byte to transmit in PRELOAD; one interrupt per byte. |

**Verification**

- RTL, `test_spislave`: an SPI master model sends bytes and reads the
  replies; the received bytes, the CRC-8 and the per-byte interrupt are
  checked.
- Gate level: passed.  FPGA: not yet run.

## spi_master

A mode-0 SPI controller that sends each byte on one lane or four,
selectable per byte, so it can talk to a QSPI flash.

| | |
| --- | --- |
| Source | `chromas/chroma_spi_master.v` |
| Machine | unfractured, both FIFOs |
| Pins | SCLK `uo_out[1]`, CS_N `uo_out[2]`, OE `uo_out[3]` (drives external tri-state buffers), IO0..IO3 out `uo_out[7:4]`, IO0..IO3 in `ui_in[4:1]` |
| Datapath | the multi-bit comm shift (1 or 4 bits per clock), count2 for the read count, constants for the dummy byte |
| Host | FIFO B = bytes to send, FIFO A = bytes received. COMPARE = bytes to read after the send. Host bit 0 frames chip select; host bit 1 picks single or quad for the next byte. |

Single mode is full duplex (8 clocks per byte), quad mode half duplex
(2 clocks per byte).

**Verification**

- RTL, `test_spi_master`: a QSPI slave model resolves the lanes behind the
  external buffers; single and quad transfers, mixed widths in one frame,
  and the read phase are checked.
- Gate level: passed.  FPGA: not yet run.

## i2c_master

An I2C controller at standard-mode timing (25 states).  No clock
stretching and no arbitration.

| | |
| --- | --- |
| Source | `chromas/chroma_i2c_master.v` |
| Machine | unfractured, both FIFOs |
| Pins | SCL pull-low `uo_out[1]`, SDA pull-low `uo_out[2]` (1 = drive the line low, through external open-drain buffers), SDA level `ui_in[0]`, SCL level `ui_in[2]` |
| Datapath | count1 for the SCL phases, comm, count2 for the bytes read, a constant for the read address |
| Host | FIFO B = bytes to write, address first. K0 = the address byte for a read, COMPARE = number of bytes to read. Host bit 0 starts a transaction; the interrupt ends it. A NAK aborts with a STOP and leaves the unsent bytes in FIFO B. |

**Verification**

- RTL, `test_i2c_master`: an I2C slave model resolves the bus and answers
  one address: a write, a read, a write then repeated-START read, and NAKs
  from an absent slave.
- Gate level: passed.  FPGA: not yet run.

## i2c_slave

An I2C target (13 states).  The edge sampler does the bit work, so the
state machine only acts at byte boundaries.

| | |
| --- | --- |
| Source | `chromas/chroma_i2c_slave.v` |
| Machine | unfractured, both FIFOs |
| Pins | SDA pull-low `uo_out[2]`, SDA level `ui_in[0]`, SCL level `ui_in[2]` |
| Datapath | the edge sampler clocked by SCL (rising edges for writes, falling for reads), comm, count2, a constant compared with comm for the address match |
| Host | K3 = the 7-bit address. FIFO A receives what the master writes; FIFO B holds what the master reads (0xFF is sent when it is empty). Interrupt at STOP and at the end of a read. |

**Verification**

- RTL, `test_i2c_slave`: an I2C master model drives the bus: writes, reads,
  a NAK for another address, a register write with a repeated-START read,
  the interrupts, and a fast clock.
- Gate level: passed.  FPGA: not yet run.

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
- Gate level: passed.  FPGA: not yet run.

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
- Gate level: passed.  FPGA: not yet run.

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
- Gate level: passed.  FPGA: not yet run.

## can_rx

A CAN 2.0A receiver (12 states) that acknowledges good frames.

| | |
| --- | --- |
| Source | `chromas/chroma_can_rx.v` |
| Machine | one shard |
| Pins | bus level `ui_in[3]`, ACK drive `uo_out[1]` (1 = drive dominant) |
| Datapath | count1 as the bit clock, re-phased by the edge sampler on every recessive-to-dominant edge so the sample point sits 75 % into the bit; the bit-stuff unit dropping stuff bits; CRC-15; count3 with its limit taken from the frame's length code; timer 2 for the ACK pulse |
| Host | Reads the header and data bytes from the FIFO at the interrupt after the end of frame. |

**Verification**

- RTL, `test_can_rx`: a bus model at 64 clocks per bit: a 3-byte frame,
  all-zero identifier and data, identifier 0x7FF with no data, a bad CRC
  (not acknowledged), 0xFF / 0x00 patterns, and two frames back to back
  with the minimum spacing.
- RTL, `test_can_loop`: a complete node.  `can_rx` in shard 0 and `can_tx`
  in shard 1 share a wired-AND bus; frames sent by shard 1 arrive in
  shard 0's FIFO, shard 1 sees shard 0's ACK, and both interrupt.
- Gate level: passed.  FPGA: not yet run.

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
- Gate level: passed.  FPGA: not yet run.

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
- Gate level: passed.  FPGA: not yet run.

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
