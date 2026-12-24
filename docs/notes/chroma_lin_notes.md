# LIN 2.x slave chroma: working notes (2026-12-23)

Raw material for a later write-up, not the post.  Branch `cnt-paths`,
worktree `ihp-um-janestreet-prism-wt-cnt`, no RTL change: the chroma runs
on the counter paths RTL of 2026-12-23 (count1 <= comm, the CRC register as
an 8-bit accumulator with the carry out, export, count3 with a limit).

Files:

- `chromas/chroma_lin_slave.v` (+ `chromas/output/chroma_lin_slave.{lst,tab,c,py}`,
  the `.py` copied to `test/user_peripherals/prism/`)
- `test/user_peripherals/prism/lin_model.py`: `LinMaster` (the bus, the
  master's headers and responses, a UART receiver with edge timing), `pid()`,
  `checksum()`
- `test/user_peripherals/prism/lin_tests.py`: `LinTest` (the protocol cases
  at a scaled bit), `LinRateTest` (9.6 / 19.2 / 20 kb/s); `test.py`:
  `test_lin`, `test_lin_rates`
- blog repo `assets/diagrams/lin_slave_fsm_gen.py` -> `lin_slave_fsm.{txt,png,svg}`

Run: `cd chromas && make YOSYS_DIR=.../yosys-prism chroma_lin_slave.lst`; in
`test/`: `SIM_BUILD=sim_build/lin TESTCASE=test_lin MODULE=user_peripherals.prism.test
make -f test_basic.mk` (4 min), `TESTCASE=test_lin_rates` (9 min).

## 1. LIN in one page

LIN (ISO 17987, LIN 2.x) is the automotive single-wire bus below CAN: one
master, up to 15 slaves, 1-20 kb/s, 12 V open-collector wire with a pull-up,
UART framing (8N1, LSB first).  Every frame is started by the master's
header, and the response comes from whichever node publishes that frame's
identifier - the master itself, or a slave:

```
  header (master)                          response (one node)
  +-------------+---+------+------+        +------+---  ---+------+------+
  | break       |del| sync | PID  | space  | D0   |  ...   | Dn   | CHK  |
  +-------------+---+------+------+        +------+---  ---+------+------+
   >= 13 bits    >=1  0x55   ID+P                  1..8 data bytes
   dominant      bit         bits
```

- Break: the bus dominant for at least 13 bit times (a slave must accept
  11), then a delimiter of at least one recessive bit.  A UART sees it as a
  0x00 with a framing error.
- Sync: 0x55, the alternating pattern a slave may use for auto-baud.
- PID: ID[5:0] with two parity bits, P0 = ID0^ID1^ID2^ID4 in bit 6 and
  P1 = !(ID1^ID3^ID4^ID5) in bit 7.
- Response space: the publisher may wait up to a bit or so; the whole frame
  may stretch to 1.4 x its nominal length.
- Checksum: the inverted modulo-256 sum with end-around carry (a ones'
  complement sum) over the data bytes (classic, LIN 1.x and the diagnostic
  identifiers 60-63 in LIN 2.x) or over PID and data (enhanced, LIN 2.x).
- Go-to-sleep is a master request frame (ID 60, data 0x00 ...); a wake-up is
  any node pulling the bus dominant for 250 us to 5 ms.

## 2. The design

One shard, unfractured (both FIFOs: A receives the subscribe frame, B holds
the publish response), 31 of the 32 states.  A fractured slave + master pair
was ruled out early: the slave alone needs both FIFOs and more than 16
states, so the Python model is the master.

### Pins

| PRISM signal | pin | function |
|---|---|---|
| prism_in[0] | ui_in[0] | the bus level, 1 = recessive; also the shifter's input |
| cond_out[0] | uo_out[1] | pull-low, 1 = drive dominant (a transceiver's TXD is the inverse; an open-drain buffer on the test board) |

Nothing else is driven (PINMUX 7 on the other pins).

### Resources

| resource | use |
|---|---|
| count1 | the receive bit clock: counts up, wraps at PRELOAD = bit - 1 (a tick per bit on input 10); the sampler (CFG3: input 0, falling edge, timer action, preset k = 1) sets it to PRELOAD/2 on every falling edge, so the ticks sit mid-bit after each 1 -> 0 edge.  Also the checksum addend: OUT_COUNT1_CLEAR_LOAD loads it from comm (CFG0[4]).  Hence PRELOAD >= 255: a loaded byte must stay below the wrap |
| timer 2 (PRELOAD2) | the transmit bit clock: period bit, restarted on entry into TXS (T2_RELOAD, T2_STATE = 21).  Our own falling edges would re-centre count1 |
| comm | the byte in flight: shifted in LSB first (CFG0[9]), loaded with K0 = 0 at a start bit (so the 8 shifts fill it), K1 = 0xAB at a break, popped from FIFO B when publishing, written by the CRC export |
| CRC register | counter mode + acc8 (CFG3[10], CFG0[5], CFG0[25] init ones): the ones' complement sum.  Strobes {clear, update, load_crc}: 001 -1, 010 +1, 011 export, 100 preset 0xFF, 101 -= count1, 110 += count1 |
| count2 | the publish PID, written by the host once after enable (input 15 = count2 == comm) |
| count3 / LIMIT3 = 10 | ticks within a byte (break detection), ticks of silence (frame end), ticks of the wake-up pulse, and a pass counter in the publish path |
| flags | the phase, 2 bits: flag2 (output 19 latched) and F1 (cond_out[1] latched): IGNORE 00, HEADER 01, DATA 11, TX 10.  cond_out[0] is the pin and 0 in every latching state |
| CONST | K3 = subscribe PID (input 16 = comm == K3), K1 = 0xAB, K0 = 0 |
| CFG2 slots | 16 comm == K3, 17 sampler pending, 18 comm[5], 19 comm[4], 30 comm[3], 31 flag2; 28 / 29 defaults (timer 2 tick, count3 >= limit) |
| FIFO A | RX: PID, data bytes, checksum of a subscribe frame |
| FIFO B | TX (shard 1 CFG0 = FIFO_DIR_TX): the publish response's data bytes |
| inputs | 0 rxd, 7 comm[0], 9 host_in[1], 10 tick, 13 F1, 14 shift_term, 15 count2 == comm, 16 comm == K3, 17 pending, 18 / 19 / 30 comm[5:3], 22 carry, 26 FIFO B empty, 28 tick2, 29 count3 >= 10, 31 flag2 |
| outputs | 3 count3 clear (with 11), 4 latch, 5 FIFO push / pop, 6 count1 step (every state), 7 count1 <= comm, 8 shift, 11 count3 +1, 12 / 13 / 17 CRC strobes, 14 IRQ, 15 FIFO B select, 16 comm <= K, 18 K select, 19 flag2 value |

### States (31)

```
 0 IDLE        pending -> START; host_in[1] -> WAKE (count3 <= 0)
 1 START       tick & dominant: comm <= K0, shift (consumes the edge), count3 <= 0 -> DATA; tick & recessive -> IDLE
 2 DATA        tick: shift, count3 +1; the eighth -> STOP
 3 STOP        tick & recessive -> DISP; tick & dominant: count3 +1 -> BRK
 4 BRK         tick & recessive -> IDLE (not a break); tick & dominant: count3 +1, comm <= K1 -> BRKC
 5 BRKC        count3 >= 10: count1 <= comm (0xAB), sum <= 0xFF, phase <= HEADER -> SYNCA; else -> BRK
 6 SYNCA       sum += count1 (0xFF + 0xAB = 0xAA) -> SYNC_WAIT
 7 SYNC_WAIT   pending -> START
 8 WAIT        pending -> START; tick: count3 +1 -> WAITC
 9 WAITC       count3 >= 10 -> ENDX; else -> WAIT
10 ENDX        phase <= IGNORE; DATA: sum + 1, IRQ -> IDLE
11 DISP        DATA: push comm -> ACC1; HEADER -> ACC1 (INC); IGNORE -> IDLE
12 ACC1        count1 <= comm
13 ACC2        sum += count1; a HEADER byte with comm[5:3] = 111 (classic PID): sum <= 0xFF instead
14 ACC3        carry: sum += 1 (the end-around carry)
15 ACC4        TX & count3 >= 10 -> TXS; TX -> TXWAIT; else -> DISP2 (INC)
16 DISP2       DATA: count3 <= 0 -> WAIT; HEADER: sum + 1 -> SYNCV (INC)
17 SYNCV       carry & not classic: the sync, count3 <= 0 -> WAIT; else: sum - 1 -> PIDM (INC)
18 PIDM        comm == K3: push, phase <= DATA, count3 <= 0 -> WAIT; count2 == comm: comm <= K0, phase <= TX -> ACC1; else -> IGNS (INC)
19 IGNS        phase <= IGNORE -> IDLE
20 TXWAIT      tick: count3 +1 -> TXPOP
21 TXS         dominant; tick2 -> TXD                      (timer 2 restarts on entry)
22 TXD         pin = !comm[0]; tick2: shift; the eighth -> TXSTOP
23 TXSTOP      tick2 -> TXNEXT
24 TXNEXT      IGNORE: shift (our own edge), IRQ -> IDLE; FIFO B empty -> TXCEXP; else -> TXPOP (INC)
25 TXPOP       pop FIFO B into comm, count3 +1 -> ACC1
26 TXCEXP      comm <= sum (export)
27 TXCLD       count1 <= comm, sum <= 0xFF
28 TXCSUB      sum -= count1                               (0xFF - sum: the checksum)
29 TXCEXP2     comm <= sum, phase <= IGNORE -> TXS
30 WAKE        dominant; tick: count3 +1; count3 >= 10: IRQ, shift -> IDLE
```

Compiler facts met on the way: a state has two jump targets besides
itself / INC, so a three-way branch (DISP, SYNCV, PIDM, ACC4, TXNEXT) must
have its third leg as the INC to the next state (the compiler otherwise
inserts a stub state and renumbers everything after it - the first build
came out at 32 rows with two stubs and TXS at 22 instead of 20); a
conditional cond_out (PIDM's cond_out[1] = sub_match, TXD's pin =
!comm[0]) makes the compiler duplicate the input on a cond mux.

### Receiving a byte and telling a break

The sampler re-centres count1 on every falling edge, so the ticks land
mid-bit without the FSM ever touching the bit clock; START confirms the
start bit at 0.5 bit, DATA shifts at 1.5 ... 8.5, STOP samples at 9.5.  A
recessive stop bit means a byte (DISP); a dominant one is a break
candidate: BRK keeps counting dominant ticks in count3 (the byte's 8 plus
the stop sample = 9) and BRKC accepts the break when count3 reaches
LIMIT3 = 10, i.e. at the 10.5-bit tick.  A 0x00 byte is 9 dominant bits
plus a dominant stop = 9.5 at most, so 10.5 separates it from any byte; the
LIN minimum of 11 (slave) / 13 (master) is above that, and the test's
10-bit break is rejected (BRK sees the bus recessive at 10.5) while 11, 13
and 26 are accepted.  The delimiter needs no state: SYNC_WAIT just waits for
the sync byte's start edge.  A short dominant pulse (framing error, less
than 10.5 bits) goes back to IDLE.

### The checksum in the counter / acc8 register

The LIN checksum is a ones' complement sum: add the bytes modulo 256, add
the carry back in each time, invert at the end.  Per byte (ACC1-ACC3):

    count1 <= comm            (CFG0[4], OUT_COUNT1_CLEAR_LOAD)
    sum += count1             (strobe 110; acc8 wraps at 8 bits, crc_ok = the carry)
    if carry: sum += 1        (strobe 010)

The add has to be the clock after the load, because count1 is the bit clock
and steps on every clock (the first build added hundreds of clocks later and
summed garbage).  The inversion for a transmitted checksum is 0xFF - sum:

    export: comm <= sum       (strobe 011)
    count1 <= comm; sum <= 0xFF   (preset, CFG0[25] init ones)
    sum -= count1             (strobe 101)
    export again, send comm

For a received frame no inversion is needed: PID + data + checksum sums to
0xFF (ones' complement zero), so ENDX adds 1 and the carry says "good";
crc_ok is FLAGS[10] for the host.  (Subtraction was not used for the check
because of the acc8 quirk noted in the counter paths notes: a subtract of
zero reports a false borrow.)

The sync byte is checked by the same arithmetic.  BRKC presets 0xFF and
SYNCA adds K1 = 0xAB through count1: 0xAA.  Only 0x55 makes that 0xFF, and
0xFF is the one value that carries on + 1 (DISP2 / SYNCV).  Both 0xFF and
the 0x00 after the + 1 are ones' complement zero, so the frame's sum is
not disturbed.

HEADER is one phase for the sync and the PID: every HEADER byte is summed
and + 1 tested; a carry means it was the sync; no carry means it was the
PID: - 1 restores the sum and PIDM matches comm.  A classic-checksum PID
(ID 56-63, comm[5:3] = 111) must not be in the sum: ACC2 presets 0xFF
instead of adding it (a four-input condition done as two three-input
trees: `flag2 | !c5 | !c4` -> add, else `c3` -> preset, else add), and
SYNCV sends a classic byte to the PID match whatever the carry.  Side
effect, accepted: a classic PID right after the break with no sync byte is
taken as a header.

### Identifiers

The PID byte is compared whole (parity bits included): comm == K3 is the
subscribe PID (CONST byte 3), count2 == comm the publish PID (the host
writes count2 after enabling the PRISM; count2 is cleared while disabled).
A PID with a wrong parity bit matches nothing and is a foreign frame.  One
subscribe and one publish identifier per load; the host re-points them in
two register writes (the tests switch to 60 / 61 and back).

### Publish timing

The PID's sum loaded count1 with the PID, so the bit clock no longer tells
the bus time.  PIDM's publish leg loads comm <= K0 = 0 and goes through
ACC1 again: count1 <= 0 (and sum += 0, harmless) about 10 clocks after
the 9.5-bit stop sample; the next tick is one bit later, at 10.5 bits + 10
clocks; TXWAIT catches it, TXPOP pops the first byte, ACC1-ACC4 sum it
(count3, 8 after the PID byte, is stepped to 9 by TXWAIT and 10 by TXPOP so
that ACC4's second pass sends instead of waiting) and TXS starts the byte.
Measured response space 0.53 bits after the PID's stop bit at nominal
rate (0.47-0.67 across the detuned-master cases, in nominal bits).
Between bytes: stop bit, then TXNEXT -> TXPOP -> ACC1..ACC4 -> TXS: 6-7
clocks (0.019-0.022 bits at 320 clocks per bit, 0.002 bits at 19.2 kb/s).
The slave's edges sit on the nominal bit grid within one clock (<= 0.0031
bits at 320 clocks per bit, <= 0.0003 at 3125).

The same count1 load shifts the receive-side silence timeout: WAIT counts
10 ticks from the last byte's value rather than from its edge, so the end
of a subscribe frame (and its interrupt) comes 9 to 10 bit times after the
last byte's start edge.

### Wake-up and sleep

host_in[1] set (and cleared again by the host within the pulse) in IDLE
drives the bus dominant for LIMIT3 ticks: 9.9 bits measured = 53 us at 320
clocks per bit, 515 us at 19.2 kb/s (the LIN window is 250 us to 5 ms), then
an interrupt.  Sleep is the host's business: subscribe to PID 0x3C and read
the go-to-sleep request from FIFO A (tested with 0x3C 00 x 8 as a classic
frame); the chroma has no sleep state.

## 3. Not implemented, limits, RTL wishes

- Auto-baud from the sync byte: the FSM has no path to PRELOAD / PRELOAD2.
  A "PRELOAD <= measured count" strobe (count1 captured between two edges,
  or comm as the low byte of a PRELOAD load) would make the slave
  rate-agnostic; today the host sets the rate, as most LIN slaves do with a
  crystal.
- No bit-error / collision check while transmitting (the bus is not read
  back against the pin).
- The frame end is silence: a header arriving less than 10 ticks after a
  subscribe response skips that frame's end interrupt (the bytes stay in
  FIFO A, the next frame's bytes follow them).  LIN's inter-frame space is
  normally longer; a break detector that ends the previous frame would
  need one more state.
- One subscribe and one publish ID per configuration; a table would need
  the CONST_TAB and states.
- Event-triggered frames, sporadic frames, the schedule table are
  master-side concepts and not here.
- Classic vs enhanced is by ID range (56-63 classic), not per ID.
- Minimum bit time 256 clocks (4.3 us at 60 MHz, 234 kb/s), far above LIN's
  20 kb/s; the 320-clock test bit is the scaled case.
- RTL quirk met again: acc8's "- 1" (strobe 001) is 32-bit arithmetic, its
  carry is meaningless; nothing here reads it.

## 4. Tests

`LinTest` (bit = 320 clocks, 42 frames, 4 min of simulation; PASS):

- subscribe 2 / 4 / 8 bytes enhanced (ID 0x10), including 8 x 0xFF (the
  sum folds eight times): FIFO A holds PID, data, checksum; IRQ; crc_ok
- publish 2 and 8 bytes enhanced (ID 0x21), 8 x 0x00, 8 x 0xFF
- classic: subscribe ID 60 (0x3C 00 x 8 go-to-sleep, and 0x3C 01 02 03),
  publish ID 61 (8 bytes)
- PID parity corrupted (bit 7, bit 6) for the subscribe ID and bit 7 for
  the publish ID: ignored (no FIFO data, no response, no IRQ); the next
  good header is served, the queued response goes out on it
- corrupted checksum: IRQ with crc_ok = 0, the bytes in FIFO A
- foreign IDs 0x05 (its data = our two PIDs and 0x55), 0x3F, 0x00 with
  responses from another node: ignored
- wrong sync bytes 0x54, 0xFF, 0x00: ignored
- breaks of 10 (rejected), 11, 13, 26 bits, delimiters 1 and 4 bits, for
  subscribe and publish
- inter-byte spaces of 2 and 6 bits and a 4-bit response space in a
  subscribe frame
- back-to-back: subscribe, 12 bits, publish, 2 bits, subscribe: all three
  served, FIFO A holds the two subscribe frames in order
- master 5 % fast and 5 % slow: subscribe and publish both work; the
  slave's own rate is unchanged (its edges judged against the nominal grid)
- wake-up pulse: 9.89 bits, IRQ, then a frame each way

`LinRateTest` (one 2-byte subscribe + one 2-byte publish frame per rate, 8
bytes each as well at 19.2 kb/s; PASS, 9 min of simulation):

| rate | clocks per bit | frames | response space | inter-byte space | slave edge deviation |
|---|---|---|---|---|---|
| 19.2 kb/s | 3125 | 4 | 0.507 bits (26.4 us) | 0.0019-0.0022 bits (6-7 clocks) | <= 0.0003 bits (1 clock) |
| 9.6 kb/s | 6250 | 2 | 0.503 bits (52.4 us) | 0.0010-0.0011 bits | <= 0.0002 bits |
| 20 kb/s | 3000 | 2 | 0.507 bits (25.4 us) | 0.0020-0.0023 bits | <= 0.0003 bits |

Summary lines:

    ** user_peripherals.prism.test.test_lin        PASS  20412040.00 ns  248 s **   (42 frames)
    ** user_peripherals.prism.test.test_lin_rates  PASS  44674880.00 ns  534 s **   (8 frames)

The bus model `LinMaster` resolves the wire every clock from its own drive
and uo_out[1] (1 = the slave pulls), logs every edge, sends breaks / bytes
with a fractional-bit accumulator (so a detuned rate accumulates properly),
receives with a mid-bit UART sampler, and measures the response space
(first start edge minus the PID's stop end), the inter-byte spaces and the
slave's edge deviation from the nominal bit grid.
