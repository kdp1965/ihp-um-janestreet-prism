![](../../workflows/gds/badge.svg) ![](../../workflows/docs/badge.svg) ![](../../workflows/test/badge.svg)

# PRISM: a protocol engine you program with a state machine

**PRISM is a small piece of hardware that becomes whatever serial protocol
you load into it.**  You write the protocol as an ordinary Verilog state
machine, a compiler turns it into a table, and the chip runs that table at
one state transition per clock.  A RISC-V core on the same chip loads the
table and handles the data.  The same silicon has been a UART, an SPI
master, an I2C slave, a CAN node, a 10BASE-T Ethernet port, a USB low-speed
device, a SpaceWire link and a VGA display, among others, without changing
a gate.

This repository is the chip: PRISM and its host processor TinyQV on one
8x4 Tiny Tapeout tile in IHP SG13CMOS5L, entered in the Jane Street
protocol-emulator ASIC competition as `tt_um_pettit_js_prism`.

![From a Verilog state machine to a protocol running on the chip](docs/diagrams/d1_flow.png)

PRISM stands for **Programmable Reconfigurable Indexed State Machine**.  A
loaded protocol is called a **chroma**, and each of PRISM's two halves is a
**shard**.

## Chromas at a glance

Every chroma in `chromas/`: the protocol, the source file's name, its state
count, how it occupies the machine
("one shard" fits beside another chroma with PRISM fractured; "unfractured"
takes shard 0 with both FIFOs; a pair is two chromas that run together, one
per shard) and how far it has been verified.  Every chroma passes its RTL
test and, where the test does not probe internal signals, the same test at
gate level; "FPGA" means it has also run on the Arty A7 build against real
hardware.  49 chromas (7 of them unit tests of the datapath), 13 verified on
the FPGA.  Details in [docs/chromas.md](docs/chromas.md) and
[docs/chroma_verification_log.md](docs/chroma_verification_log.md).

| Protocol | Chroma | States | Machine | Verified |
| --- | --- | ---: | --- | --- |
| UART transmitter, 8N1 with CRC-8 | `uart_tx` | 10 | one shard | simulation |
| UART receiver, 8N1 with CRC-8 | `uart_rx` | 5 | one shard | simulation |
| SPI slave with CRC-8 | `spislave` | 7 | one shard | simulation |
| SPI / QSPI master, single or quad lane | `spi_master` | 16 | unfractured | simulation |
| I2C master | `i2c_master` | 25 | unfractured | simulation |
| I2C slave | `i2c_slave` | 13 | unfractured | simulation |
| 1-Wire master | `onewire` | 16 | unfractured | simulation |
| WS2812 LED driver | `ws2812` | 8 | one shard | simulation |
| Quadrature encoder | `encoder` | 5 | one shard | FPGA: EC11 rotary encoder on the test board, count-exact over eight revolutions |
| 24-bit GPIO expander (74165 / 74595) | `gpio24` | 7 | one shard | simulation |
| Logic analyser / waveform generator | `pio` | 5 | unfractured | simulation |
| USB low-speed device | `usb_ls` | 32 | unfractured | FPGA: enumerated by a Mac, nsh console over vendor requests |
| USB full-speed device | `usb_fs` | 32 | unfractured | FPGA: enumerated by a Mac at 60 and 48 MHz, nsh over CDC ACM |
| USB full-speed host | `usb_fs_host` | 24 | unfractured | FPGA: FTDI cable loopback, thumb drive boot sector, keyboard + mouse dongle under NuttX |
| USB low-speed host | `usb_ls_host` | 24 | unfractured | FPGA: a low-speed keyboard enumerated and polled, key reports decoded |
| 10BASE-T Ethernet transmitter | `eth_tx` | 16 | one shard; pair with eth_rx | FPGA: frames on a LAN switch, DHCP / ping / telnet under NuttX |
| 10BASE-T Ethernet receiver | `eth_rx` | 4 | one shard; pair with eth_tx | FPGA: frames from a LAN switch, 41 of 41 CRC-correct |
| CAN 2.0A transmitter | `can_tx` | 13 | one shard; pair with can_rx | simulation |
| CAN 2.0A receiver | `can_rx` | 12 | one shard; pair with can_tx | simulation |
| HDLC / SDLC transmitter | `hdlc_tx` | 11 | one shard | simulation |
| HDLC / SDLC receiver | `hdlc_rx` | 10 | one shard | simulation |
| LIN 2.x slave | `lin_slave` | 31 | unfractured | simulation |
| MIL-STD-1553B remote terminal, receiver | `m1553_rx` | 13 | fractured pair with m1553_tx | simulation |
| MIL-STD-1553B remote terminal, transmitter | `m1553_tx` | 13 | fractured pair with m1553_rx | simulation |
| JTAG master | `jtag_master` | 14 | unfractured | simulation |
| ARM SWD host | `swd_host` | 20 | unfractured | simulation |
| PS/2 host | `ps2_host` | 16 | one shard | FPGA: mouse on the test board; loses a frame in four to CLK crosstalk, see ps2_host_deb |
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

## Contents

- [Chromas at a glance](#chromas-at-a-glance)
- [Why it exists](#why-it-exists)
- [What is on the chip](#what-is-on-the-chip)
- [How PRISM runs a state machine](#how-prism-runs-a-state-machine)
- [Architecture](#architecture)
- [Using PRISM](#using-prism): write, compile, load, run
- [The chroma library](#the-chroma-library)
- [Verification](#verification)
- [Pins and memory map](#pins-and-memory-map)
- [Repository layout](#repository-layout)
- [Further documentation](#further-documentation)

## Why it exists

A microcontroller talks to the world through fixed peripherals: so many
UARTs, so many SPI ports.  When a design needs a protocol the part does
not have, the choices are bit-banging in software, which is slow and has
poor timing, or an FPGA, which is a different class of part.

PRISM sits between the two.  It is not general logic: it is one state
machine with a fixed, protocol-shaped datapath around it (counters, a
shifter, FIFOs, a CRC unit).  That is far cheaper than an FPGA fabric, and
it is enough for most serial protocols, because most of them are a state
machine that shifts bits, counts them and checks them.

The hardware does the per-bit and per-byte timing.  Software does
everything above that: it loads the protocol, fills and drains the FIFOs,
and answers an interrupt per byte or per frame.

## What is on the chip

![What is on the chip](docs/diagrams/d2_chip.png)

| Block | What it is |
| --- | --- |
| **PRISM core** | 32 states. Each state is one 128-bit word that says which inputs to look at, what to decide, where to go, and what to drive. |
| **Two shards** | The 32 states can run as one machine, or split ("fractured") into two independent 16-state machines, for example a transmitter and a receiver. |
| **A datapath per shard** | Counters, an 8-bit shifter, a 16-byte FIFO, a 2 KB SRAM FIFO, a CRC unit, a bit-stuffing unit, a Manchester decoder, an edge sampler and a second timer. |
| **CFGMEM** | Eight latch-array memories that hold the state table. The CPU loads them. |
| **DMA** | Two engines beside the CPU that move whole frames between the FIFOs and the PSRAM with no software per byte. |
| **Debugger and tracer** | Halt, single step and breakpoints per shard; a tracer that records every clock's state and decision into the SRAMs. |
| **TinyQV** | [Michael Bell's](https://github.com/MichaelBell/tinyQV) RV32EC core, running from QSPI flash with data in QSPI PSRAM. It is PRISM's host. |

## How PRISM runs a state machine

Each state's 128-bit word (a State Execution Word, or **STEW**) describes
an `if / else if / else`:

![A state execution word: the conditions, the next states, the outputs](docs/diagrams/d3_stew.png)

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

![The datapath of one shard](docs/diagrams/d4_datapath.png)

| Unit | What a chroma uses it for |
| --- | --- |
| **count1** | The bit clock: a timer that ticks once per bit or half bit. Alternatively a 24 or 32-bit shift register. |
| **count2** | Counting bits or bytes against a compare value; counting ones for bit stuffing. |
| **count3** | Counting against a limit the protocol itself supplies, such as a length byte just received. |
| **comm** | The byte being sent or received. It shifts 1 to 4 bits at a time, so one byte can drive several pins at once (quad SPI, six VGA colour pins). |
| **Constants** | Fixed bytes a protocol needs: a preamble, a sync byte, an address to match. |
| **CRC unit** | CRC-8, 16 or 32 with a programmable polynomial, or a 32-bit up/down counter with a compare. |
| **Bit-stuff unit** | Inserts or removes stuff bits in hardware (CAN). |
| **Manchester recoverer** | Recovers bits from a Manchester line (10BASE-T receive). |
| **Edge sampler** | Acts on an edge of an input pin with no state transition: shift a bit, count, or re-phase the bit clock. This is what lets a receiver follow someone else's clock. |
| **Timer 2** | A second, independent timer: a time-out, a link pulse interval, a porch. |

### FIFOs, SRAM and DMA

![FIFOs, SRAM and DMA](docs/diagrams/d5_fifo.png)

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

Forty-nine chromas are in `chromas/` (the table [at the top](#chromas-at-a-glance) lists them all).  Each has a simulation test against
a model of the device at the other end of the wire.  Details of every one,
with pins, datapath use and how it was verified, are in
**[docs/chromas.md](docs/chromas.md)**.

| Protocol | Chromas | How it uses the machine |
| --- | --- | --- |
| UART, 8N1 with CRC-8 | `uart_tx`, `uart_rx` | one shard each |
| SPI slave with CRC-8 | `spislave` | one shard |
| SPI master, single or quad lane | `spi_master` | unfractured, both FIFOs |
| I2C master and slave | `i2c_master`, `i2c_slave` | unfractured, both FIFOs |
| 1-Wire master | `onewire` | unfractured, both FIFOs |
| WS2812 LED driver | `ws2812` | one shard |
| Quadrature encoder | `encoder` | one shard |
| 24-bit GPIO expander (74165 / 74595) | `gpio24` | one shard |
| Logic analyser and waveform generator | `pio` | unfractured, both FIFOs |
| USB low-speed device | `usb_ls` | unfractured, both FIFOs |
| 10BASE-T Ethernet | `eth_tx`, `eth_rx` | one shard each; both at once when fractured |
| CAN 2.0A node | `can_tx`, `can_rx` | one shard each; a full node when fractured |
| HDLC / SDLC | `hdlc_tx`, `hdlc_rx` | one shard each |
| JTAG master | `jtag_master` | unfractured, both FIFOs |
| ARM SWD host | `swd_host` | unfractured, both FIFOs |
| PS/2 host | `ps2_host` | one shard |
| SpaceWire link | `spw_tx`, `spw_rx` | one shard each; a full link when fractured |
| VGA frame buffer, 160 x 120 RGB222 | `vga_px`, `vga_ln` | one shard each, always as a pair |
| USB full-speed device | `usb_fs` | unfractured, both FIFOs |
| USB host, full and low speed | `usb_fs_host`, `usb_ls_host` | unfractured, both FIFOs |
| LIN 2.x slave | `lin_slave` | unfractured, both FIFOs |
| MIL-STD-1553B remote terminal | `m1553_rx`, `m1553_tx` | one shard each, fractured pair |
| PS/2 host, debounced CLK | `ps2_host_deb` | unfractured |
| IMA ADPCM decoder | `adpcm` | unfractured, both FIFOs |
| Sigma-delta DAC (PWM, PDM) and ADC | `sddac`, `sddac2`, `sdadc`, `sdadc2` | one shard each |
| PRBS-7 bit-error-rate tester | `prbs_gen`, `prbs_chk` | one shard each, a loop when fractured |
| Floppy MFM: flux capture, playback, decoder | `mfm_flux`, `mfm_play`, `mfm_dec` | one shard each |
| Hardware unit tests | `fifo_loop`, `edge`, `const_tab`, `counter`, `count3`, `cnt_paths`, `spw_fct_stub` | - |

## Verification

Each chroma is checked at up to four levels.  The first two cover every
chroma; the others cover what has been taken further so far.

![The four levels of chroma verification](docs/diagrams/d6_verify.png)

| Level | What runs | Where |
| --- | --- | --- |
| **1. RTL simulation** | 132 cocotb tests. Each loads a chroma through the CFGMEM loader exactly as software does, then drives the pins with a model of the other device (an I2C slave, a CAN node, a USB host, a JTAG TAP, a SpaceWire peer and so on) and checks the bytes and the timing. | `test/user_peripherals/prism/` |
| **2. Gate-level simulation** | The same tests, unchanged, on the netlist of the layout. Ten that probe internal signals (a shard's state or FIFO pushes every clock) are skipped there. | same, with `GATES=yes` |
| **3. Firmware tests** | TinyQV programs running from simulated QSPI flash and PSRAM: the CFGMEM loader, the SDK calls, both DMA engines, Ethernet from and to memory, VGA from the frame buffer. | `test/programs/` |
| **4. FPGA board** | The design on a Digilent Arty A7 with the real QSPI Pmod, running NuttX. | `fpga/arty_a7/`, [docs/chroma_verification_log.md](docs/chroma_verification_log.md) |

Current state of the layout candidate (run `rs2_fix`: `rs2`, LibreLane 3.1.0, the SRAMs stacked at the right edge, with its right-edge VGND stripe widened to 2.1 um after routing, see [docs/hardening.md](docs/hardening.md)):

| Check | Result |
| --- | --- |
| RTL suite | 145 of 145 pass (8 CPU, 1 program, 2 UART, 132 PRISM, 1 CFGMEM, 1 gamepad) |
| Gate-level suite | 8 of 8 CPU / basic tests; PRISM suite 118 pass, 10 skipped by design (white-box), 0 fail |
| DRC, LVS, antenna | 0 errors each |
| Power grid | all VPWR and VGND shapes connected |
| Timing, 14.5 ns clock with 5 % derate | meets at the typical (+0.60 ns) and fast corners (hold +0.07 ns); the slow corner (1.08 V, 125 C) misses setup by 7.3 ns |

The firmware tests were last run at gate level on the previous layout, not
on this one.

FPGA verification so far covers the VGA pair, which runs on the board
under NuttX with a real monitor and was also checked from outside with a
second board.  **The other chromas have not yet been run on the FPGA; that
column in [docs/chromas.md](docs/chromas.md) is to be filled in.**

To run the tests:

```
make -C test                  # the whole RTL suite
make -C test prism.test       # the PRISM tests only
make -C test vga_verify       # one firmware test
```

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
| [docs/prism_interface.md](docs/prism_interface.md) | The design record: why each feature is the way it is. |
| [docs/hardening.md](docs/hardening.md) | Building the layout: the flow, the floorplan, the power grid. |
| [docs/chip_art.md](docs/chip_art.md) | The hardening runs behind the promoted layout, and the chip art. |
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
