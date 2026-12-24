# PRBS bit-error-rate tester on PRISM: working notes (2026-12-23)

Raw material for a write-up, not the write-up.  Branch `chroma-prbs`
(worktree `ihp-um-janestreet-prism-wt-prbs`, cut from main 0189793),
nothing committed.

Files:

- `chromas/chroma_prbs_gen.v`: the pattern generator, 6 states
- `chromas/chroma_prbs_chk.v`: the error detector, 7 states
- `chromas/output/chroma_prbs_{gen,chk}.{lst,tab,c,py}` and the copies
  `test/user_peripherals/prism/chroma_prbs_{gen,chk}.py`
- `test/user_peripherals/prism/prbs_model.py`: PRBS-7 reference, a Python
  source with error / slip injection, a bit monitor, an edge counter, the
  loopback wire
- `test/user_peripherals/prism/prism_tests.py` class `PrbsTest`,
  `test.py` `test_prbs` (`PRBS_PART=gen,chk,loop` picks parts)
- blog repo `assets/diagrams/prbs_fsm_gen.py` -> `prbs_fsm.txt/.png/.svg`

Run: `cd chromas && make YOSYS_DIR=.../yosys-prism chroma_prbs_gen.lst
chroma_prbs_chk.lst`; `cd test && TESTCASE=test_prbs
MODULE=user_peripherals.prism.test make -f test_basic.mk` (44 s wall,
3.3 ms of simulated time).

## What a BERT is, and what the two chromas do

A lab bit-error-rate tester has a pattern generator (a PRBS from an LFSR
at the line rate, with an "inject one error" button) and an error detector
(recovers the clock, synchronises its own LFSR to the incoming pattern,
runs free, counts every mismatch, reports loss of sync).  BER = errors /
bits over a gating time.

- `chroma_prbs_gen`: PRBS-7 (ITU-T O.150, x^7 + x^6 + 1, period 127) on
  uo_out[1], one bit per tick of count1 (PRELOAD = period - 1), idle high
  until host_in[0] = 1.  A toggle of host_in[1] inverts exactly one bit on
  the pin without touching the LFSR state.
- `chroma_prbs_chk`: RX on ui_in[2] (2-flop synchroniser), bit clock
  recovered by the edge sampler (count1 preset to PRELOAD >> 1 on every RX
  edge), LFSR seeded from eight received bits, then free-running; every
  mismatch counts once in the 32-bit counter (the CRC register in counter
  mode, read at CRC), SYNC on uo_out[2], a one-clock ERR pulse on
  uo_out[3], loss of sync (COMPARE or more errors in a window of LIMIT3 + 1
  bits) = host interrupt + re-seed from the next edge.
- Both fit one fractured PRISM (generator shard 0, checker shard 1) and
  each runs alone.  The host computes the BER from the error counter and
  the bits elapsed (clocks / bit period from its own timer).

## Design decisions and why

### The LFSR is the comm shifter plus one LUT, not the CRC unit

The CRC unit is a Galois LFSR, but it cannot be the PRBS generator:

1. Its widths are 8 / 16 / 32; PRBS-7 / 15 / 31 are 7 / 15 / 31 wide.
   (A reducible characteristic polynomial (x + 1)(x^7 + x^6 + 1) over 8
   bits would output an m-sequence or its complement depending on the
   seed, but see 2.)
2. Nothing reads its state bit by bit.  The FSM sees only `crc_ok` (value
   == expected), one bit of information per state, and OUT_LOAD_CRC into
   comm shifts the register by a byte (an 8-bit CRC is zero afterwards).
3. Its input bit is the shifter's bit, not an arbitrary pin, so it cannot
   see RX in the checker either.

So the 8-bit comm register is the LFSR in Fibonacci form: LSB first, the
new bit enters at comm[7]; stage k (1 newest .. 7 oldest) is comm[8 - k],
comm[0] an eighth stage.  Feedback f = comm[1] ^ comm[2] (stages 7, 6) is
cond_out[0], a LUT2 of input slots 16 / 17 (CFG2 codes 6 / 7 = comm[1] /
comm[2]), and CFG0[28] makes the shifter take cond_out[0] instead of a
pin.  This is the 2026-09-14 "shift_in_cond" feature doing something new:
the FSM is the feedback network of an LFSR.

PRBS-15 / 31 are not possible this way: the 32-bit wide shifter exposes
only its serial-out bit (no slot reads its taps), and the trinomial needs
two.  A `comm` of 8 bits caps the pattern at PRBS-7.

### The generator's "inject one error"

The pin is cond_out[1] = comm[0] (pinmux code 5) rather than the shifter
bit (code 6) so that an INJ state can show the complement for exactly one
bit.  The request comes in through the edge sampler: CFG3 counts every
edge of host_in[1] (input 9) into count2, and `count2 >= COMPARE (= 1)` is
one input; a direct `host1 != in_prev1` would need two.  INJ_END clears
count2.

The first version had RUN wait for the tick, test the injection, compute f
and drive the pin from comm[0] in one state: six inputs, and the compiler
failed in `wire_map.cc` ("Unable to find suitable wire mapping").  The
constraint is structural: cond_out[0] reads muxes 1 and 4, cond_out[1]
muxes 3 and 5, tree 0 muxes 0-2, tree 1 muxes 3-5, so a state that drives
both conditional outputs from two + one inputs has two mux slots left for
its decisions.  Splitting the shift into its own state (ADV, INJ_ADV,
INJ_END) fixed it at the cost of one clock per bit; the generator's
minimum period is 2 clocks, which nothing else reaches.

### The checker's compare: four inputs into a LUT3

The natural compare `tick && (rx != comm[1] ^ comm[2])` is four inputs; a
decision tree is a LUT3.  Three attempts:

1. A pure self-synchronising checker (always shift RX in, check the
   parity comm[7] ^ comm[1] ^ comm[0] of the register): three inputs, no
   sync state machine at all, but every isolated error is counted three
   times (once at each tap position: the known error multiplication of
   self-synchronising descramblers).  Rejected: a BERT must count once.
2. Latch the prediction: OUT_LATCH stores cond_out[0] in latched_in[0]
   (input 12), so RUN compares `tick && (rx != latched)`, three inputs,
   while OK / ERR shift f in and latch f in the same clock.  This locked
   and then lost sync every window: the latch sees the register *before*
   the shift, so it parked the bit just compared, and every prediction
   was one bit stale.  (Found from the trace: the f sequence equalled the
   received sequence exactly, predictions = f delayed one bit.)
3. The same with a LAT state the clock after every shift (shared with the
   end of the seed, where it was already needed): three clocks per bit,
   RUN / OK or ERR / LAT or WEND.  Works.  LAT is the shaded box in the
   diagram.

### Clock recovery, seeding, and the false lock

The sampler's timer action (CFG3: input 2, either edge, preset k = 1)
puts the tick 1 + ceil(PRELOAD / 2) clocks after an RX edge, i.e. just
past mid-bit, and re-centres on every edge; a PRBS-7 has an edge every
two bits on average and runs of at most seven.  START waits for the
sampler's pending flag (input slot 18, CFG2 code 15) before seeding so
the first seed tick is centred too; without that the first lock after
enable seeded at an uncentred phase, lost sync after one window and
re-locked (seen in the first test run).  Side effect: a line with no
edges never locks, so a dead line shows SYNC low instead of the all-zeros
false lock every PRBS checker has.  One edge followed by all zeros still
locks on zeros (the test demonstrates it), and a checker enabled while
the generator idles high locks on all ones from the wire's start-up edge
and counts errors until the pattern arrives and the window declares the
loss (22 errors in the loopback test); the host zeroes CRC and the
interrupt once SYNC is up, as an operator resets a BERT's counters after
sync.

### Window and loss of sync

count3 counts bits (OK / ERR), count2 errors in the window (ERR), WEND
every LIMIT3 + 1 bits: `count2 >= COMPARE` is a loss (interrupt, back to
START), else both clear.  Test values LIMIT3 = 31, COMPARE = 8 (25 %).  A
slip gives ~50 % mismatches, so the loss comes at the first WEND, the
re-seed takes 8 bits + 1 edge: SYNC low 62-78 clocks (8-10 bits) at 8
clocks per bit in the tests.  Errors counted between the slip and the
loss stay in the counter (14-23 of them in the tests), as a BERT's
errored seconds do.  A 20-bit burst cost two losses (the re-seed landed
inside the burst) and recovered.

### Resource use (from the .lst files)

Generator: 6 of 16 states (fits a fractured shard).  Inputs: 7
(shift_data), 8 (host_in[0]), 10 (tick), 11 (count2 >= COMPARE), slots 16
/ 17 (comm[1] / comm[2]).  Outputs: 6 (count1 step), 8 (shift), 9 + 10
(count2 clear).  Both cond_out LUTs.  The fullest states (ADV, INJ_ADV,
INJ_END) use muxes 1, 3, 4 for the two conditional outputs and no tree.

Checker: 7 of 16 states.  Inputs: 2 (RX), 10, 11, 12 (latched_in[0]), 14
(shift_term), slots 16 / 17 / 18 (comm[1], comm[2], sampler pending), 29
(count3 >= LIMIT3).  Outputs: 0 / 1 (SYNC / ERR pins), 3 (count3 clear),
4 (latch), 6, 8, 9 + 10, 11 (count3 + 1), 13 (error counter + 1), 14
(interrupt), 16 (comm load).  Datapath: comm, count1 (bit clock), count2,
count3, the CRC register in counter mode, the sampler, latched_in.  RUN
uses all three muxes of tree 0 (rx, latched, tick) and tick again on tree
1.  Nothing left over in RUN; two spare states.

Host side, generator: PRELOAD = P - 1, COMM = seed (comm[7:1] != 0),
COMPARE = 1, CFG2 = 6 | 7 << 4, CFG3 = SMP_EN | SMP_SRC(9) | SMP_ANY |
SMP_CNT2, HOST = 1.  Checker: PRELOAD = P - 1, CFG2 = 6 | 7 << 4 | 15 <<
8, CFG3 = SMP_EN | SMP_SRC(2) | SMP_ANY | SMP_TIMER | SMP_PRESET(1) |
CNT_EN, LIMIT3 = window - 1, COMPARE = loss threshold, CRC = 0.

## What the test proves (test_prbs, all passing)

Generator alone (8 clocks per bit):

- 302 bits recovered from uo_out[1] are a window of the PRBS-7 cycle
  (seven bits fix the phase, every later bit checked against the
  reference), period exactly 127, every edge spacing a multiple of 8
  clocks, TX high before the start.
- Three host_in[1] toggles: exactly three wrong bits against the
  reference continuation, at least 8 bits apart, the stream in phase
  after each (the LFSR untouched), count2 back to 0.

Checker alone against a Python PRBS-7 source on ui_in[2]:

- Lock (SYNC up, no fall), 1000 clean bits with 0 errors, no interrupt.
- Five single errors 50 bits apart: counter = 5, five ERR pulses 408
  clocks (51 bits) apart, no loss of sync.
- An inserted bit, a dropped bit, a 20-error burst: interrupt each time,
  SYNC down and up (the burst twice), locked again, and no further errors
  over 500 bits after each.
- Shortest bit period: 6, 5, 4, 3 clocks clean over 1000 bits (0 errors,
  no loss); 2 clocks fails (238 errors, 15 losses).  **3 clocks per bit =
  20 Mb/s at 60 MHz.**  The limit is the sampler's preset geometry (at 3
  clocks the tick is the bit's last clock) and the three-clock FSM loop
  equally; the generator alone could do 2.
- A line that dies while locked (all ones): one loss, SYNC stays low, the
  FSM waits in START; the single 1 -> 0 edge then seeds zeros and the
  checker locks on all zeros with 0 errors (documented weakness).

Loopback, fractured, generator shard 0 -> Python wire (delay 11 clocks,
error / slip injection at bit boundaries) -> checker shard 1:

- Lock; 22 errors counted on the idle-high line before the pattern
  started and one false lock / loss, then counters zeroed; 1000 bits, 0
  errors, no shard 1 interrupt.
- Seven errors on the wire 40 bits apart -> counter 7; one from the
  generator's button -> 8; no loss.
- An inserted bit on the wire: shard 1 interrupt, re-lock in 62 clocks,
  no errors over the next 500 bits.

## Measured numbers (8 clocks per bit unless stated)

| quantity | value |
|---|---|
| PRBS period on the pin | 127 bits |
| generator min bit period | 2 clocks (by construction; not tested below 3 in the loop) |
| checker min bit period | 3 clocks = 20 Mb/s at 60 MHz (2 fails) |
| lock from the first edge | 8 seed bits + 2 clocks |
| SYNC low after a slip | 62 / 78 clocks (7.8 / 9.8 bits) incl. the window remainder |
| errors counted per isolated error | exactly 1 (5 of 5, 7 of 7, 3 of 3 on the generator side) |
| errors during a slip transient | 14-23 (window 32, threshold 8) |
| ERR pulse width | 1 clock |
| test wall time | 44 s (3.3 ms simulated) |

## Pitfalls hit (for the compiler / chroma manual)

1. **wire_map "Unable to find suitable wire mapping"**: six distinct
   inputs in one state with both cond_outs in use cannot map (cond 0 owns
   muxes 1 and 4, cond 1 muxes 3 and 5).  Split the shift into a separate
   state.
2. **OUT_LATCH captures the pre-shift cond_out**: latching a value derived
   from the shifter in the same clock as OUT_SHIFT parks the old value.
   Latch one state later.
3. **Seed timing**: seeding right after enable, before the sampler has
   seen an edge, gives an uncentred seed; gate the seed on the pending
   flag (slot code 15).
4. **A constant idle line is an edge-free "pattern"**: the first wire
   edge seeds all ones; the checker counts errors until the loss.  Host
   procedure: zero CRC after SYNC.
5. **count2_cmp with COMPARE = 0 is always true**: a generator host that
   forgets COMPARE = 1 inverts every bit.  (Same class as spw_tx's
   COMPARE = 1.)
6. **INC rules were a non-issue here** by construction: every state has
   at most two legs plus a stay, or a lone unconditional jump, and no
   "else -> next declared state"; the .lst shows Inc = 0 everywhere.
7. The bench's `PRISM_TRACE=1` output lists `in=`: decoding bits 2, 10,
   12, 16, 17 by hand found the stale-latch bug in two minutes.  Worth a
   decoder script some day.

## Open items

- PRBS-9 / 11 / 15 / 23 / 31 need a wider LFSR with two readable taps:
  either CFG2 slot codes for bits of the wide shifter (count1), or the CRC
  unit gaining a "state bit k" input slot and an LFSR-only mode.  An
  8-bit comm caps the pattern at PRBS-7.
- An all-zeros / all-ones detector (a real BERT has one): count3 could
  count bits since the last edge via the sampler if count3 had a sampler
  action, or the host polls the sampler pending flag (FLAGS[11]).
- An exact bit counter alongside the error counter (BER without the host
  timer): no second 32-bit counter exists; count3 is 8 bits.  A window
  interrupt every LIMIT3 + 1 bits would be one extra leg in WEND but
  39 k interrupts/s at 10 Mb/s is too many for TinyQV; left out.
- Error-free seconds / errored seconds: host software over the counter.
- Hardware run: loop uo_out[1] to ui_in[2] on the test board, host
  program to print the BER; long cables / a line driver as the "channel".
- Interrupt on sync acquired (as well as lost) would let the host start
  the gating time without polling SYNC; one output bit in the SYNC -> LAT
  leg, not done to keep a loss unambiguous.
- Gate-level run of test_prbs (GATES=yes) not done.
