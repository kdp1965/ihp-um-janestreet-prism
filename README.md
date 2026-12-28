![](../../workflows/gds/badge.svg) ![](../../workflows/docs/badge.svg) ![](../../workflows/test/badge.svg)

# PRISM: a protocol engine you program with a state machine

**PRISM is a small piece of hardware that becomes whatever protocol
you load into it.**  You write the protocol as an ordinary Verilog state
machine, a compiler turns it into a table, and the chip runs that table at
one state transition per clock.  A RISC-V core on the same chip loads the
table's bitstream and handles the data.  The same silicon has been a UART, an SPI
master, an I2C slave, a CAN node, a 10BASE-T Ethernet port, a USB device
and a USB host, a SpaceWire link, a floppy-disk decoder and a VGA display,
among others, without changing a gate.

This repository is the chip: PRISM and its host processor TinyQV on one
8x4 Tiny Tapeout tile in IHP SG13CMOS5L, entered in the Jane Street
protocol-emulator ASIC competition as `tt_um_pettit_js_prism`.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/diagrams/d1_flow_dark.png">
  <img alt="From a Verilog state machine to a protocol running on the chip" src="docs/diagrams/d1_flow.png">
</picture>

PRISM stands for **Programmable Reconfigurable Indexed State Machine**.  A
loaded protocol is called a **chroma**, and each of PRISM's two halves is a
**shard**.

## Reading guide

- **Ten minutes.**  [Why it exists](#why-it-exists), [What is on the
  chip](#what-is-on-the-chip), [The protocols the competition asked
  for](#the-protocols-the-competition-asked-for), [Protocols the chip was
  not designed for](#protocols-the-chip-was-not-designed-for) and the [library
  table](#the-chroma-library): what PRISM is, what it has run, and what
  that proves about reprogramming it.
- **An hour.**  Add [How PRISM runs a state
  machine](#how-prism-runs-a-state-machine), [Architecture](#architecture),
  [Using PRISM](#using-prism) with the UART receiver walked through, then
  [Verification](#verification) and [Techniques and flows
  introduced](#techniques-and-flows-introduced).
- **Everything.**  [docs/info.md](docs/info.md) is the datasheet,
  [docs/chromas.md](docs/chromas.md) describes each chroma,
  [docs/chroma_verification_log.md](docs/chroma_verification_log.md) is the
  board record, [docs/prism_interface.md](docs/prism_interface.md) the
  design record and [docs/hardening.md](docs/hardening.md) the layout; see
  [Further documentation](#further-documentation).

## Contents

- [Why it exists](#why-it-exists)
- [What is on the chip](#what-is-on-the-chip)
- [The protocols the competition asked for](#the-protocols-the-competition-asked-for)
- [Protocols the chip was not designed for](#protocols-the-chip-was-not-designed-for)
- [How PRISM runs a state machine](#how-prism-runs-a-state-machine)
- [Architecture](#architecture)
- [Using PRISM](#using-prism): write, compile, load, run, debug
- [The chroma library](#the-chroma-library): every chroma and how far it was verified
- [Verification](#verification)
- [Techniques and flows introduced](#techniques-and-flows-introduced)
- [What PRISM cannot do](#what-prism-cannot-do)
- [Pins and memory map](#pins-and-memory-map)
- [Repository layout](#repository-layout)
- [Further documentation](#further-documentation)

## Why it exists

A microcontroller talks to the world through fixed peripherals: UARTs, SPI ports, I2C.
When a design needs a protocol the part does
not have, the choices are bit-banging in software, which is slow and has
poor timing, or an FPGA, which is a different class of part.

PRISM sits between the two.  It is not general logic: it is a state
machine with a fixed, "protocol-shaped" datapath around it (counters, a
shifter, FIFOs, a CRC unit, etc.).  That is far cheaper than an FPGA fabric, and
it is enough for most serial protocols, because most of them are a state
machine that shifts bits, counts them and checks them.

The hardware does the per-bit and per-byte timing.  Software does
everything above that: it loads the protocol, fills and drains the FIFOs (or let's DMA do it),
and answers an interrupt per byte or per frame.

## What is on the chip

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/diagrams/d2_chip_dark.png">
  <img alt="What is on the chip" src="docs/diagrams/d2_chip.png">
</picture>

| Block | What it is |
| --- | --- |
| **PRISM core** | 32 states. Each state is one 128-bit word that says which inputs to look at, what to decide, where to go, and what to drive. |
| **Two shards** | The 32 states can run as one machine, or split ("fractured") into two independent 16-state machines, for example a transmitter and a receiver. |
| **A datapath per shard** | Counters, an 8-bit shifter, a 16-byte FIFO, a 2 KB SRAM FIFO, a CRC unit, a bit-stuffing unit, a bit recoverer for Manchester or NRZI lines, an edge sampler and a second timer. |
| **CFGMEM** | Eight banks of latches, placed among the logic as standard cells, that hold the state table. The CPU loads them. |
| **DMA** | Two engines beside the CPU that move whole frames between the FIFOs and the PSRAM with no software per byte. |
| **Debugger and tracer** | Halt, single step and breakpoints per shard; a tracer that records every clock's state and decision into the SRAMs. |
| **TinyQV** | [Michael Bell's](https://github.com/MichaelBell/tinyQV) RV32EC core, running from QSPI flash with data in QSPI PSRAM. It is PRISM's host. |

## The protocols the competition asked for

The brief named three baseline protocols, UART, SPI and I2C, and two
stretch goals, low-speed USB and 10 Mbit Ethernet.  All five run on
PRISM, and the stretch goals have run against real equipment.

| Asked for | On PRISM | Verified |
| --- | --- | --- |
| UART | `uart_tx`, `uart_rx`: 8N1 with a CRC-8 trailer, one shard each, so a full duplex port fits in one PRISM | simulation, both directions and a loopback; FPGA: echo with a USB-serial adapter, 115200 to 3 Mbaud, 0 errors |
| SPI | `spislave`; `spi_master` in single or quad lane, with a read count and a dummy byte | FPGA: the slave echoed frames from an RP2350 master at up to 4 MHz with 0 errors; the master read, erased and programmed the test board's W25Q128 flash on one lane and on four (03h, 0Bh, 6Bh, EBh Quad I/O, 02h, 32h quad program), SCLK 15 MHz on the FPGA board (30 MHz clocks out; reads at 30 MHz would need a later sample point: the flash, the Tiny Tapeout mux and the pads use up the one-period budget on the chip too) |
| I2C | `i2c_master` with repeated start and byte reads; `i2c_slave` on the edge sampler, `i2c_slave_deb` with every SCL edge qualified in states against the test board's read-back bounce | simulation; FPGA: the master drove and read back an SSD1306 OLED on the test board at 20, 100 and 400 kHz, every check passing (271 frames, 0 failures) |
| USB low speed | `usb_ls`, a 1.5 Mb/s device: tokens, DATA, ACK / NAK, CRC-16 | FPGA: enumerated by a Mac, a shell served over vendor requests |
| 10 Mbit Ethernet | `eth_tx` and `eth_rx` together, one shard each: 10BASE-T with link pulses, Manchester both ways, frames of 1.5 KB through the SRAM FIFOs and the DMA | FPGA: frames on a LAN switch, DHCP, ping, telnet and wget under NuttX |

Beyond the letter of the brief, the USB work went on to a full-speed
device at 12 Mb/s and to USB hosts at both speeds, which have enumerated a
thumb drive and a keyboard-and-mouse dongle from the board.  The rest of
the library is the subject of the next section.

## Protocols the chip was not designed for

One question the competition asks is to show features the architecture makes possible
that was not mentioned.  PRISM's answer is in its own history.  The datapath was shaped
around the first chromas written for it on day: a UART transmitter, an SPI slave, a WS2812 LED driver,
a quadrature encoder and a shift-register GPIO expander.  Everything else was added by writing
another chroma, and each new chroma either ran on the hardware as it stood or asked for one more
datapath feature, which then stayed and served the protocols after it.  

The library holds 51 chromas.  Seven are unit tests of the hardware; the
other 44 implement 30 protocols and functions, because a port's transmitter
and receiver, the two halves of the VGA display or the three floppy-disk
chromas are separate files that work together.  Of those 30, five shaped
the datapath on day one, 16 asked for a datapath feature, and nine needed
nothing at all: they were written, compiled and tested against the RTL
exactly as it was.  Three more are split: the UART receiver, the SpaceWire
transmitter and the first sigma-delta converters needed nothing, while the
UART transmitter was a day-one chroma, the SpaceWire receiver asked for a
sampler clock mode and the second sigma-delta versions use the counter
paths.  The table below lists all eleven.
The hardware stopped evolving for its protocols on 2026-10-01, with two
late additions in December (an NRZI mode of the bit recoverer for USB full
speed, and the counter paths for arithmetic chromas), and every chroma
with a pin-level test runs on the netlist of the final layout at gate level
(the seven whose tests probe internal signals, the sigma-delta and MFM
monitors, run at RTL only: `docs/evidence.md` grades each one).

**Chromas that needed no change to the RTL**, eight whole protocols and
the three halves.  "Leans on" names the datapath units they use.

| Protocol (chromas) | States | Leans on |
| --- | ---: | --- |
| JTAG master (`jtag_master`) | 14 | count1 as the TCK half period, comm, count3 against a bit limit from the host |
| ARM Serial Wire Debug host (`swd_host`) | 20 | count1, comm, count3 counting bits, the ACK branch in the state machine |
| PS/2 keyboard and mouse host (`ps2_host`, `ps2_host_deb`) | 16, 24 | the edge sampler on CLK, comm, count1 as hold time and time-out, timer 2, constants; the second version qualifies CLK edges against DATA crosstalk found with a real mouse (both run clean on the board: the first with 1 nF on CLK, the second as it is) exposed crosstalk |
| HDLC / SDLC (`hdlc_tx`, `hdlc_rx`) | 11, 10 | count1 as a half-bit clock, comm, count2 counting ones, CRC-16, count3 counting bytes; the stuff bit is sent and dropped by the state machine |
| PRBS bit-error-rate tester (`prbs_gen`, `prbs_chk`) | 6, 7 | comm as the LFSR, the CRC register as the error counter, the edge sampler for lock |
| MIL-STD-1553B remote terminal (`m1553_rx`, `m1553_tx`) | 13, 13 | Manchester decoded in the state machine (the recoverer's timing does not fit 1553), count2 and count3, timer 2 |
| Floppy disk flux capture, playback and MFM decoder (`mfm_flux`, `mfm_play`, `mfm_dec`) | 5, 10, 16 | the edge sampler on READ DATA, count1 as the interval clock, the FIFO as the flux stream, CRC-16 |
| LIN 2.x slave (`lin_slave`) | 31 | the sampler, count3 as the break length, the checksum in the counter path |
| UART receiver (`uart_rx`; the transmitter was a day-one chroma) | 5 | the edge sampler re-centring the bit clock on each falling edge, comm, CRC-8 |
| SpaceWire transmitter (`spw_tx`; the receiver asked for the sampler's Data-Strobe clock) | 15 | count1, comm, the CRC unit as a parity accumulator, count2 as the credit, constants |
| Sigma-delta DAC and ADC, first versions (`sddac`, `sdadc`) | 5, 2 | count1 and the CRC register in counter mode as the integrator and the window |

The 1553, floppy and LIN rows were written on the counter-paths RTL of
the same week and asked nothing of it; all of these compile against the
one hardware description and run on the netlist of the final layout.

**Features one protocol asked for and others then used.**  This is the
other half of the argument: the datapath additions were not
protocol-specific.  Each was shaped as a small, general unit, and the
chromas written afterwards picked it up.

| Feature | Asked for by | Then used by |
| --- | --- | --- |
| Timer 2, a second independent timer | 10BASE-T link pulses | 1-Wire, PS/2, USB host, 1553, LIN, the sigma-delta chromas |
| Edge sampler: act on a pin edge without a state transition | I2C master | UART receive, PS/2, CAN receive, SpaceWire receive, LIN, MFM, PRBS |
| Constant table: fixed bytes a protocol needs | I2C master (the read address) | SPI master dummy byte, PS/2 commands, SpaceWire control characters, CAN, USB, Ethernet preamble |
| CRC register as a 32-bit up/down counter with compare | long counts on the earlier 5x4 tile (ported) | VGA line counting, the PRBS error counter, sigma-delta, ADPCM, LIN |
| count3: a counter whose limit the protocol supplies | CAN data length | HDLC receive, JTAG, SWD, 1553 |
| SRAM FIFO with replay | Ethernet frames | VGA lines shown four times from one fetch |
| Bit recoverer | Manchester for 10BASE-T receive | one mode bit later made it the NRZI decoder of USB full and low speed |
| Counter paths: signed add, export, count1 from comm, step ROM, 8-bit accumulate | the ADPCM decoder | LIN checksum, MFM playback intervals, the PDM sigma-delta DAC |

What the chip cannot be reprogrammed for is set out in [What PRISM cannot
do](#what-prism-cannot-do).

## How PRISM runs a state machine

Each state's 128-bit word (a State Execution Word, or **STEW**) describes
an `if / else if / else`:

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/diagrams/d3_stew_dark.png">
  <img alt="A state execution word: the conditions, the next states, the outputs" src="docs/diagrams/d3_stew.png">
</picture>

- Six selectors each pick one of the shard's 32 inputs.
- Two 3-input lookup tables turn them into two decisions: the `if` and the
  `else if`.
- Each outcome has its own next state and its own set of 21 outputs.  Most
  of the outputs are not pins: they are commands to the datapath, such as
  "shift one bit", "step the counter", "push the byte into the FIFO" or
  "raise the host interrupt".  Four of them are plain pin outputs.
- Two more small lookup tables drive **conditional outputs** that follow
  the inputs within a state, which is how a data bit reaches a pin without
  costing a state.

All of this happens in one clock, every clock.  At 60 MHz that is one
decision every 16.7 ns, which is why a 10 Mb/s Manchester line or a
640 x 480 video signal is within reach.

## Architecture

### Two shards

The state table is two banks of 16 states.  **Unfractured**, shard 0 runs
all 32 states and owns both FIFOs.  **Fractured**, each bank is its own
machine with its own state index, inputs, outputs, datapath, pins and host
interrupt.

Fractured shards talk to each other in two ways: a **semaphore** (one
shard sets a flag, the other reads and clears it), and two **level
signals** each shard can hold up for its neighbour.  The CAN node, the
Ethernet port, the SpaceWire link and the VGA display all use the pair:
one shard transmits or times, the other receives or counts.

### The datapath of one shard

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/diagrams/d4_datapath_dark.png">
  <img alt="The datapath of one shard" src="docs/diagrams/d4_datapath.png">
</picture>

| Unit | What a chroma uses it for |
| --- | --- |
| **count1** | The bit clock: a timer that ticks once per bit or half bit. Alternatively a 24 or 32-bit shift register. |
| **count2** | Counting bits or bytes against a compare value; counting ones for bit stuffing. |
| **count3** | Counting against a limit the protocol itself supplies, such as a length byte just received. |
| **comm** | The byte being sent or received. It shifts 1 to 4 bits at a time, so one byte can drive several pins at once (quad SPI, six VGA colour pins). |
| **Constants** | Fixed bytes a protocol needs: a preamble, a sync byte, an address to match. |
| **CRC unit** | CRC-8, 16 or 32 with a programmable polynomial, or a 32-bit up/down counter with a compare. |
| **Bit-stuff unit** | Inserts or removes stuff bits in hardware (CAN). |
| **Bit recoverer** | Recovers bits and a bit clock from a self-clocked line: Manchester (10BASE-T receive) or NRZI (USB full and low speed, with the bit-unstuffing and SE0 detection USB needs). |
| **NRZI transmitter** | Sends the shifter's bits NRZI-encoded with stuffing on timer 2's bit clock (USB), and drives SE0. |
| **Edge sampler** | Acts on an edge of an input pin with no state transition: shift a bit, count, or re-phase the bit clock. This is what lets a receiver follow someone else's clock. |
| **Timer 2** | A second, independent timer: a time-out, a link pulse interval, a porch. |

### FIFOs, SRAM and DMA

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/diagrams/d5_fifo_dark.png">
  <img alt="FIFOs, SRAM and DMA" src="docs/diagrams/d5_fifo.png">
</picture>

- Each shard has a **16-byte FIFO** for short messages.
- Each shard can instead use a **2 KB FIFO** on its own SRAM macro, which
  holds a full Ethernet frame.
- The **RX DMA** drains a receive FIFO into a ring of 2 KB slots in the
  PSRAM and interrupts the CPU once per frame.
- The **TX DMA** fills FIFO B from a slot, one frame at a time or
  continuously from a ring of frames.
- The SRAM FIFO can **replay** bytes: the VGA chroma shows each line of
  pixels four times from one fetch.

Software can always move bytes itself through the FIFO registers.  The DMA
exists for protocols too fast for that: a 10 Mb/s Ethernet frame arrives at
1.25 MB/s, and TinyQV executes an instruction in about 16 clocks.

## Using PRISM

### 1. Write the protocol as a state machine

A chroma is a Verilog module with fixed ports.  Inputs arrive on
`in_data[31:0]`, commands leave on `out_data[20:0]`.  This is most of the
UART receiver (`chromas/chroma_uart_rx.v`, 5 states), lightly trimmed:

```verilog
assign rxd         = in_data[0];     // the pin
assign count1_term = in_data[10];    // the bit clock's tick, mid-bit
assign shift_term  = in_data[14];    // 8 bits shifted
assign pending     = in_data[17];    // a falling edge was seen

case (curr_state)
STATE_IDLE:                          // a falling edge: the start bit
   if (pending)
      next_state = STATE_START;

STATE_START:                         // mid start bit: still low?
   if (count1_term && !rxd) begin
      comm_load  = 1'b1;             // clear the byte
      latch      = 1'b1;             // the edge is consumed
      next_state = STATE_DATA;
   end else if (count1_term && rxd) begin
      latch      = 1'b1;             // a glitch
      next_state = STATE_IDLE;
   end

STATE_DATA:                          // mid data bit: take it
   if (count1_term) begin
      shift_en   = 1'b1;             // shift RXD into comm
      crc_update = 1'b1;             // and into the CRC
      next_state = STATE_DCHK;
   end

STATE_DCHK:                          // eight bits yet?
   if (shift_term)
      next_state = STATE_STOP;
   else if (!shift_term)
      next_state = STATE_DATA;

STATE_STOP:                          // mid stop bit: a byte, or a framing error
   if (count1_term && rxd) begin
      fifo_push  = 1'b1;             // the byte goes to the FIFO
      host_irq   = 1'b1;
      next_state = STATE_IDLE;
   end else if (count1_term && !rxd)
      next_state = STATE_IDLE;
endcase
```

The module also declares, as constants, how the datapath is to be set up
for it (shift direction, counter mode, CRC width, FIFO direction) and
which pins it drives.

### 2. Compile it

The compiler is a Yosys backend,
[yosys-prism](https://github.com/kdp1965/yosys-prism).

```
cd chromas
make yosys      # once: fetch and build the compiler (or YOSYS_DIR=<checkout>)
make            # compile every chroma whose source changed
make check      # recompile them all and diff against the checked-in outputs
```

For each chroma it checks that every state fits the hardware (six inputs,
two decisions) and writes the state table as a C array, a Python list and
a readable listing in `chromas/output/`, with the configuration and pin
words the chroma declared.  Every chroma compiles against the one hardware
description, `chromas/tinyqv32.cfg`; a fractured chroma is a 32-state
table whose lowest 16 states the loader puts into one bank.

### 3. Load it and run it

From TinyQV, with `prism.h` from the
[tinyQV-sdk](https://github.com/kdp1965/tinyQV-sdk).  This is the UART
transmitter being started, from `test/programs/sdk_check/main.c`:

```c
prism_claim_pins(0x02);                          /* uo_out[1] is PRISM's */
prism_load_chroma_ex(chroma_uart_tx,             /* the state table      */
                     chroma_uart_tx_ctrlReg,     /* datapath setup       */
                     chroma_uart_tx_pinmuxReg);  /* pin routing          */

prism_set_count1_preload(BIT_PERIOD - 2);        /* baud rate            */
prism_crc_set_poly(0x07);                        /* CRC-8                */

prism_fifo_push(0x55);                           /* bytes go out         */
prism_fifo_push(0xA3);
```

What the load does:

1. Writes the 32 state words into the CFGMEM through its loader.
2. Writes the chroma's control word and pin routing.
3. Sets the enable bit.  The machine starts in state 0.

After that the program talks to the running chroma through the shard's
register window: the FIFO for data, a few host bits for handshakes
("start", "send the CRC now"), and the interrupt for completion.  Each
chroma's header comment lists what it expects;
[docs/chromas.md](docs/chromas.md) summarises them.

### 4. Debug it

- **Debugger**: halt a shard, single-step it, set two breakpoints per
  shard, read the current state and outputs.
- **Tracer**: record every clock's state, the inputs it looked at and the
  outcome, 1024 entries per SRAM, triggered by a state, a jump or a pin
  edge.  The SDK rebuilds the outputs from the trace.

## The chroma library

Every chroma in `chromas/`: the protocol, the source file's name, its state
count, how it occupies the machine
("one shard" fits beside another chroma with PRISM fractured; "unfractured"
takes shard 0 with both FIFOs; a pair is two chromas that run together, one
per shard) and how far it has been verified.  Every chroma passes its RTL
test and, where the test does not probe internal signals, the same test at
gate level; "FPGA" means it has also run on the Arty A7 build against real
hardware.  51 chromas (7 of them unit tests of the datapath), 23 verified on
the FPGA.  Details in [docs/chromas.md](docs/chromas.md) and
[docs/chroma_verification_log.md](docs/chroma_verification_log.md).

| Protocol | Chroma | States | Machine | Verified |
| --- | --- | ---: | --- | --- |
| UART transmitter, 8N1 with CRC-8 | `uart_tx` | 10 | one shard | FPGA: echo pair with a USB-serial adapter, 115200 to 3 Mbaud, 0 errors |
| UART receiver, 8N1 with CRC-8 | `uart_rx` | 5 | one shard | FPGA: as `uart_tx`, every byte received up to 3 Mbaud |
| SPI slave with CRC-8 | `spislave` | 7 | one shard | FPGA: echo to an RP2350 hardware SPI master, 0 errors at 100 kHz to 4 MHz, CRC-8 and RX FIFO checked |
| SPI / QSPI master, single or quad lane | `spi_master` | 17 | unfractured | FPGA: the test board's W25Q128 flash on one lane and four (ID, reads 03h / 0Bh / 6Bh / EBh, erase, page programs 02h / 32h), SCLK 7.5 and 15 MHz (30 MHz reads sample a bit early: the one-period read budget is used up by the flash, the mux and the pads), 739 frames, 0 errors at 15 MHz; NuttX QSPI lower half + SmartFS on it |
| I2C master | `i2c_master` | 25 | unfractured | FPGA: an SSD1306 128 x 64 OLED on the test board (init, frame buffer as one 1026-byte frame, status read back) at 20, 100 and 400 kHz, 271 frames, 0 failures |
| I2C slave | `i2c_slave` | 13 | unfractured | simulation; on the test board 8-byte transfers fail from read-back bounce (2026-12-25/27) |
| I2C slave, qualified SCL edges | `i2c_slave_deb` | 27 | unfractured | simulation with bouncing lines (2026-12-27); board run pending |
| 1-Wire master | `onewire` | 16 | unfractured | simulation |
| WS2812 LED driver | `ws2812` | 8 | one shard | FPGA: a 7-LED NeoPixel Jewel animated, every frame decoded right on a logic analyser, pulse widths in the datasheet windows |
| Quadrature encoder | `encoder` | 5 | one shard | FPGA: EC11 rotary encoder on the test board, count-exact over eight revolutions |
| 24-bit GPIO expander (74165 / 74595) | `gpio24` | 7 | one shard | simulation |
| Logic analyser / waveform generator | `pio` | 5 | unfractured | simulation |
| USB low-speed device | `usb_ls` | 32 | unfractured | FPGA: enumerated by a Mac, nsh console over vendor requests |
| USB full-speed device | `usb_fs` | 32 | unfractured | FPGA: enumerated by a Mac at 60 and 48 MHz, nsh over CDC ACM |
| USB full-speed host | `usb_fs_host` | 24 | unfractured | FPGA: FTDI cable loopback, thumb drive boot sector, keyboard + mouse dongle under NuttX |
| USB low-speed host | `usb_ls_host` | 24 | unfractured | FPGA: a low-speed keyboard enumerated and polled, key reports decoded |
| 10BASE-T Ethernet transmitter | `eth_tx` | 16 | one shard; pair with eth_rx | FPGA: frames on a LAN switch, DHCP / ping / telnet / wget under NuttX |
| 10BASE-T Ethernet receiver | `eth_rx` | 4 | one shard; pair with eth_tx | FPGA: frames from a LAN switch, 41 of 41 CRC-correct |
| CAN 2.0A transmitter | `can_tx` | 13 | one shard; pair with can_rx | FPGA: 100 of 100 frames to a candleLight USB adapter at 500 kbit/s, echoed and decoded |
| CAN 2.0A receiver | `can_rx` | 13 | one shard; pair with can_tx | FPGA: 100 of 100 frames from a candleLight USB adapter at 500 kbit/s, 0 CRC errors |
| HDLC / SDLC transmitter | `hdlc_tx` | 11 | one shard | simulation |
| HDLC / SDLC receiver | `hdlc_rx` | 10 | one shard | simulation |
| LIN 2.x slave | `lin_slave` | 31 | unfractured | simulation |
| MIL-STD-1553B remote terminal, receiver | `m1553_rx` | 13 | fractured pair with m1553_tx | simulation |
| MIL-STD-1553B remote terminal, transmitter | `m1553_tx` | 13 | fractured pair with m1553_rx | simulation |
| JTAG master | `jtag_master` | 14 | unfractured | FPGA: a Zynq XC7Z020's two TAPs enumerated, BYPASS and the ARM Debug Port power-up handshake, TCK to 10 MHz |
| ARM SWD host | `swd_host` | 20 | unfractured | simulation |
| PS/2 host | `ps2_host` | 16 | one shard | FPGA: mouse on the test board, 1059 packets with 0 errors while a 1 nF capacitor sat on the CLK input; without it DATA-to-CLK crosstalk on the board loses a frame in four, which `ps2_host_deb` cures in the chroma instead (the capacitor is gone again: it filtered the I2C read-back) |
| PS/2 host, debounced CLK | `ps2_host_deb` | 24 | unfractured | FPGA: mouse and keyboard on the test board, 0 errors; NuttX /dev/mouse0 |
| SpaceWire transmitter | `spw_tx` | 15 | one shard; link with spw_rx | simulation |
| SpaceWire receiver | `spw_rx` | 15 | one shard; link with spw_tx | simulation |
| VGA frame buffer, pixels | `vga_px` | 6 | one shard; always with vga_ln | FPGA: 160 x 120 on a monitor from the Tiny VGA Pmod, checked by a second board |
| VGA frame buffer, lines | `vga_ln` | 5 | one shard; always with vga_px | FPGA: as vga_px |
| IMA ADPCM decoder | `adpcm` | 30 | unfractured | FPGA: decodes clips from flash bit-exactly against the Python model |
| Sigma-delta DAC (PWM output) | `sddac` | 5 | one shard | simulation |
| Sigma-delta DAC, PDM at 60 Mb/s | `sddac2` | 5 | one shard | FPGA: PDM at 60 Mb/s into the audio Pmod, spectra measured with a Saleae |
| Sigma-delta ADC, RC integrator | `sdadc` | 2 | one shard | simulation |
| Sigma-delta ADC, RC integrator, counted window | `sdadc2` | 6 | one shard | simulation |
| I2S microphone receiver | `i2s_mic` | 10 | one shard | FPGA: an MSM261S4030H0 MEMS microphone at 46.875 kS/s, 24-bit samples into the FIFO, noise floor -78 dBFS, played tones recovered within 0.1 % |
| PRBS-7 generator (BERT) | `prbs_gen` | 6 | one shard; pair with prbs_chk | simulation |
| PRBS-7 error detector (BERT) | `prbs_chk` | 7 | one shard; pair with prbs_gen | simulation |
| Floppy MFM flux capture | `mfm_flux` | 5 | one shard | simulation, on real KryoFlux / SCP flux captures |
| Floppy MFM flux playback | `mfm_play` | 10 | one shard | simulation, on real flux captures |
| Floppy MFM decoder, HD | `mfm_dec` | 16 | one shard | simulation, on real flux captures |
| Unit test: FIFO loop | `fifo_loop` | 3 | unit test | simulation |
| Unit test: edge sampler | `edge` | 3 | unit test | simulation |
| Unit test: constant table | `const_tab` | 14 | unit test | simulation |
| Unit test: counter mode | `counter` | 7 | unit test | simulation |
| Unit test: count3 | `count3` | 9 | unit test | simulation |
| Unit test: counter paths | `cnt_paths` | 24 | unit test | simulation |
| Unit test: SpaceWire FCT stub | `spw_fct_stub` | 3 | unit test | simulation |

Details of every one, with pins, datapath use and how it was verified, are
in **[docs/chromas.md](docs/chromas.md)**.

## Verification

Each chroma is checked at up to four levels.  The first two cover every
chroma; the others cover what has been taken further so far.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/diagrams/d6_verify_dark.png">
  <img alt="The four levels of chroma verification" src="docs/diagrams/d6_verify.png">
</picture>

| Level | What runs | Where |
| --- | --- | --- |
| **1. RTL simulation** | 135 cocotb tests. Each loads a chroma through the CFGMEM loader exactly as software does, then drives the pins with a model of the other device (an I2C slave, a CAN node, a USB host, a JTAG TAP, a SpaceWire peer and so on) and checks the bytes and the timing. | `test/user_peripherals/prism/` |
| **2. Gate-level simulation** | The same tests, unchanged, on the netlist of the layout. Thirteen that probe internal signals (a shard's state or FIFO pushes every clock) are skipped there. The run takes about 4.5 hours, longer than a GitHub job allows, so it is run locally by `test/gate_level/run_gl.sh` and its logs and cocotb results are committed in `test/gate_level/`. | same, with `GATES=yes` |
| **3. Firmware tests** | TinyQV programs running from simulated QSPI flash and PSRAM: the CFGMEM loader, the SDK calls, both DMA engines, Ethernet from and to memory, VGA from the frame buffer. | `test/programs/` |
| **4. FPGA board** | The design on a Digilent Arty A7 with the real QSPI Pmod, running NuttX. | `fpga/arty_a7/`, [docs/chroma_verification_log.md](docs/chroma_verification_log.md) |
| **5. Formal properties** | Six SymbiYosys properties on the unmodified RTL (both FIFOs, the CRC counter mode, the debugger halt, fracture isolation, the SRAM FIFO), each with bounded model checking, a k-induction attempt and covers, plus five planted bugs the properties must catch. Two are proven, four bounded to 24-30 cycles; one real finding about halted pins came out of it. `make -C formal`, 19 minutes. | `formal/`, [formal/README.md](formal/README.md) |

Current state of the layout candidate (run `rs2_fix`: `rs2`, LibreLane 3.1.0, the SRAMs stacked at the right edge, with its right-edge VGND stripe widened to 2.1 um after routing, see [docs/hardening.md](docs/hardening.md)):

| Check | Result |
| --- | --- |
| RTL suite | 148 of 148 pass (8 CPU, 1 program, 2 UART, 135 PRISM, 1 CFGMEM, 1 gamepad) |
| Gate-level suite | 8 of 8 CPU / basic tests; PRISM suite on the submitted netlist (run of 2026-12-24, before `test_i2s_mic` was added; that test passed on the same netlist separately): 132 tests, 119 pass, 11 skipped by design (white-box), 2 white-box tests reported FAIL because they lacked the gate-level skip guard and died on the hierarchy probe before running (guard added since), 0 logic failures; logs in `test/gate_level/` |
| DRC, LVS, antenna | 0 errors each |
| Power grid | all VPWR and VGND shapes connected |
| Timing, 14.5 ns clock with 5 % derate | meets at the typical (+0.60 ns, Fmax 72 MHz) and fast corners (+1.29 ns; hold +0.07 ns); the slow corner (1.08 V, 125 C) misses setup by 7.3 ns and closes at 45 MHz. The specification is therefore 60 MHz on a typical die and 45 MHz guaranteed across corners; at 45 MHz only 10BASE-T receive (margin down to 50 MHz) and USB full speed (48 MHz) are affected. The worst slow-corner paths are the host read-back multiplexer and the counter adders, and 754 of the 755 violating paths carry hold-fix delay cells and small fanout buffers worth 3 to 5 ns each; the analysis is in `docs/evidence.md` |

The firmware tests were last run at gate level on the previous layout, not
on this one.

Twenty-three chromas have run on the FPGA against real hardware: the table in
[The chroma library](#the-chroma-library) names what each one talked to,
and [docs/chroma_verification_log.md](docs/chroma_verification_log.md)
records every session.  [docs/evidence.md](docs/evidence.md) maps each
claim in this README to its artifact, command and last result, and lists
what is only simulated, only inferred, or still open.

To run the tests:

```
make -C test                  # the whole RTL suite
make -C test prism.test       # the PRISM tests only
make -C test vga_verify       # one firmware test
```

## Techniques and flows introduced

*[Step 3 of the restructure: one paragraph per idea, each naming the
problem, the obvious alternative and its cost, and what PRISM does instead.
Architecture: fracturing into shards; the state word laid out by consumer;
the constant table; the CRC register as a counter and the counter paths;
the bit recoverer with two line codes (Manchester, NRZI); the edge
sampler with its Data-Strobe clock; SRAM FIFO replay; DMA frame rings; the tracer; LUT-conditional
breakpoints.  Flows: the yosys-prism compiler; chroma tests against
peer models; the latch state table placed as standard cells; the power
stripe step and the right-edge SRAM stack of the layout.]*

## What PRISM cannot do

*[Step 3 of the restructure: the honest limits.  Protocols faster than a
few bits per clock at 60 MHz; anything needing analogue front ends beyond
a comparator; protocols whose state count exceeds 32 (or 16 per shard) and
how that is worked around; the one-shifter-per-shard limit; the FIFO
depths; the two-shard ceiling on concurrent protocols.]*

## Pins and memory map

| Pin | Use |
| --- | --- |
| `ui_in[6:0]` | PRISM inputs 0 to 6. Each shard chooses raw, one-flop or two-flop synchronised. |
| `ui_in[6:4]` | Also the Gamepad Pmod: data, clock, latch. |
| `ui_in[7]` | TinyQV UART RX. |
| `uo_out[7:1]` | PRISM outputs. The running chroma routes each pin, or leaves it to GPIO. |
| `uo_out[0]` | TinyQV UART TX, or a PRISM pin. |
| `uio[7:0]` | QSPI flash and PSRAM (the [QSPI Pmod](https://github.com/mole99/qspi-pmod)). |

| Address | What |
| --- | --- |
| `0x0000000` | Flash (code) |
| `0x1000000`, `0x1800000` | PSRAM A and B (data, DMA slots, frame buffer) |
| `0x8000020` | DMA registers |
| `0x8000040`, `0x8000080` | GPIO, UART |
| `0x8000100` | CFGMEM loader (the state table) |
| `0x8000140` | Gamepad Pmod receiver |
| `0x8000200` | PRISM: common block, shard 0 at +0x100, shard 1 at +0x180 |

PRISM's two shard interrupts are TinyQV user interrupts 8 and 9; the RX
and TX DMA use 10 and 11.

Beyond the QSPI Pmod, external hardware depends on the protocol.  PRISM
drives and reads plain logic levels, so open-drain buses (I2C, 1-Wire,
PS/2) need an external buffer, USB needs its resistors and a tri-state
buffer, and 10BASE-T needs magnetics, a driver and a comparator.

## Repository layout

| Path | Contents |
| --- | --- |
| `src/` | The RTL: `project.v` (top), `peripherals.v`, `tinyQV/` (the CPU), `user_peripherals/prism/` (PRISM, its datapath, FIFOs and DMA), `user_peripherals/cfgmem/`, `user_peripherals/gamepad/` |
| `chromas/` | The chroma sources, the compiler configuration, and the compiled tables in `output/` |
| `test/` | The cocotb bench, the PRISM tests and device models, the firmware programs |
| `fpga/arty_a7/` | The Arty A7 build, its Ethernet bridge and board scripts |
| `tools/` | Placement, routing and board-side helper scripts |
| `macros/` | The CFGMEM latch-array macros of the earlier floorplans (the hardened tile places the latches as standard cells, `CFGMEM_LATCH`) |
| `local_build/` | The hardened layout the GitHub workflow publishes |
| `docs/` | The documentation below |

## Further documentation

| Document | For |
| --- | --- |
| [docs/info.md](docs/info.md) | The datasheet: every register, input, output and configuration bit. |
| [docs/chromas.md](docs/chromas.md) | Each chroma: what it does, its pins, how it was verified. |
| [docs/chroma_verification_log.md](docs/chroma_verification_log.md) | The FPGA and board verification record, entry by entry. |
| [docs/evidence.md](docs/evidence.md) | The evidence ledger: every claim above mapped to its artifact, the command that reproduces it, the last result and a strength grade; the trust base and the known gaps. |
| [docs/prism_interface.md](docs/prism_interface.md) | The design record: why each feature is the way it is. |
| [docs/hardening.md](docs/hardening.md) | Building the layout: the flow, the floorplan, the power grid. |
| [docs/chip_art.md](docs/chip_art.md) | The chip art: how the Metal4 picture is made and merged into the tile. |
| [docs/tinyqv_peripheral_bus.md](docs/tinyqv_peripheral_bus.md) | The bus between TinyQV and its peripherals. |
| [docs/debug.md](docs/debug.md) | TinyQV's debug pins. |

## Credits

- **TinyQV**, the RISC-V core and its SoC template, is by Michael Bell
  ([MichaelBell/tinyQV](https://github.com/MichaelBell/tinyQV)).
- The tile starts from the [Tiny Tapeout](https://tinytapeout.com) IHP
  Verilog template, as the competition rules require.
- PRISM, the chromas, the compiler backend and the layout are by Ken
  Pettit.

Licensed under Apache-2.0; see [LICENSE](LICENSE).
