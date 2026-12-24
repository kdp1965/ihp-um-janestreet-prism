# Sigma-delta ADC and PWM DAC chromas: working notes (2026-12-23)

Raw material for a later write-up, not the post.  Sections 1-5 are the
first version on main 0189793 unchanged (branch `chroma-sdadc`, worktree
`ihp-um-janestreet-prism-wt-sdadc`: no RTL change, the result in a register
and a PWM DAC).  Section 6 is the rework on the counter paths RTL of
2026-12-23 (branch `cnt-paths`, worktree `ihp-um-janestreet-prism-wt-cnt`):
`chroma_sdadc2.v` pushes its window count into the FIFO and
`chroma_sddac2.v` is a real first-order sigma-delta modulator.  The v1
files are not in this worktree; the v2 ones are listed in section 6.

Files:

- `chromas/chroma_sdadc.v`, `chromas/chroma_sddac.v` (+ `chromas/output/*.lst
  .tab .c .py`, copies of the `.py` in `test/user_peripherals/prism/`)
- `test/user_peripherals/prism/models.py`: `RcIntegrator` (the ADC's RC loop)
- `test/user_peripherals/prism/prism_tests.py`: `SdAdcTest`, `SdDacTest`;
  `test.py`: `test_sdadc`, `test_sddac`
- blog repo `assets/diagrams/sdadc_fsm_gen.py` -> `sdadc_fsm.{txt,png,svg}`,
  `sddac_fsm_gen.py` -> `sddac_fsm.{txt,png,svg}` (fsm_diagram + ascee)

Run: `cd chromas && make YOSYS_DIR=.../yosys-prism chroma_sdadc.lst` and in
`test/` `TESTCASE=test_sdadc MODULE=user_peripherals.prism.test make -f
test_basic.mk` (Icarus + cocotb 1.9.2, /usr/local/bin python3.11).

## 1. The ADC

### Circuit

```
                R1                 node
   Vin  o------/\/\/\-----+----------+--------> ui_in[2]   comparator: the pin's
                          |          |                     input threshold (or a
                R2        |         === C                  comparator at Vdd/2)
   uo_out[1] o--/\/\/\----+          |
   feedback = !comp                  #
```

Every clock the FSM reads the comparator (`comp` = node above the threshold)
and drives the feedback pin with its complement (`cond_out[0]`, in every
state).  The node integrates `(Vin - v)/R1 + (Vfb - v)/R2`; in regulation
the mean of the feedback is `Vth - (Vin - Vth) R2/R1`, so with R1 = R2 and
Vth = Vdd/2 the fraction of clocks with `comp = 1` is exactly `Vin / Vdd`.
The chroma steps count1 on every `comp = 1`.  Timer 2 (`PRELOAD2 = N - 1`)
ticks every N clocks and is the conversion window: on the tick the FSM
goes through IRQ (host interrupt, that clock's one is still counted) and
back.  The tick clock itself is not counted, so a window has N - 1 counted
clocks and full scale is N - 1.

### FSM (2 states)

```
SAMPLE (0): cond_out[0] = !comp
            if (tick) -> IRQ   else if (comp) count1 + 1 (a jump to itself)
IRQ    (1): host interrupt; comp ? count1 + 1; -> SAMPLE
```

Compiled table (`chromas/output/chroma_sdadc.lst`): state 0 muxes {28, -,
-, -, 2, -}, JmpA 1 (tick), JmpB 0 (self, OutB = count1 step); state 1 mux 2,
both legs to 0 with OutA = irq + step, OutB = irq.  Resources: 2 of 32
states, 2 inputs, 2 outputs (6, 14), cond_out[0], count1 (32-bit, count
up, natural wrap), timer 2.  CFG0 = 0x4800.  Nothing else of the shard is
used: the CRC counter, count2, count3, comm, the FIFO and the shifter are
free (and the DAC fits the other shard, fractured, with its own FIFO).

### The result is a register, not a FIFO byte

The brief asked for the count to be pushed into the FIFO.  It cannot be,
and this is the main finding of the day: **no counter has a path into
`comm`, and `comm` is the only thing the FIFO push takes** (`prism_periph.v`
`push_src = comm`; `prism_datapath.v`: comm is loaded from preload / K /
CONST_TAB, the FIFO head, the CRC byte, or shifted from a pin / cond_out).
The one candidate, `OUT_LOAD_CRC` taking a byte of the CRC register, is
gated off in counter mode (`prism_periph.v` line 1061: `o_load_crc = ... &
!cnt_en`, and the counter mode makes the strobe a decrement).  Everything
else I tried on paper fails at the same wall:

- count1 as the wide shifter shifts out `shift_data`, but `OUT_SHIFT` with
  `shift_wide` set never shifts comm, and the sampler's shift is the same
  strobe (`o_shift`).
- count3's `limit <= comm` compares, it does not transfer.
- comm as an LFSR (shift in a LUT of its own bits through `shift_in_cond`)
  with `count2 == comm` as the stop condition would turn count2 into comm
  by exhaustive search: 7 bits at most (the cond LUT has 2 inputs, no 2-tap
  8-bit maximal polynomial exists), up to 127 search clocks per window.
- Two shards: shard 0 shifts count1 out on `pin_out[1]` (Mealy: `if
  (shift_data) pin1 = 1`) with `pin_out[2]` as a strobe, shard 1 sees them
  as inputs 26 / 27 (fractured), shifts `cond_out[0] = in26` into its comm
  and pushes into its SRAM FIFO.  Buildable (about 5 + 4 states), costs
  both shards and ~20 dead clocks per window; not built.

So the host reads `COUNT1` (+0x0C) on each interrupt.  The count is a
free-running 32-bit total and the host differences successive readings
modulo 2^32: the difference is the ones in the window.  That turned out
better than an FSM-cleared window counter would have been: no read-before-
clear race, a late read merges two windows without losing a count, and
the window is set by the timer alone, so it is N clocks exactly.  (The
alternative with a cleared count, two counters alternating between windows
so the host has a whole window to read the finished one, is possible with
the CRC counter + count1 and two SAMPLE states; not needed.)

Consequence: the interrupt rate is the sample rate, which bounds the ADC
to what TinyQV can service (an ISR of ~50 instructions at 16 clocks each is
~800 clocks: fine at N = 4096 and above, 14.6 kS/s; N = 1024 is marginal).
The RTL change that would lift it is in section 4.

### Numbers

Clock 60 MHz; sample rate = 60 MHz / N; counts 0 .. N - 1:

| N | rate | count range |
|---|---|---|
| 256 | 234.4 kS/s | 8 bits |
| 1024 | 58.6 kS/s | 10 bits |
| 4096 | 14.65 kS/s | 12 bits |
| 65536 | 915 S/s | 16 bits |
| 2^24 | 3.6 S/s | 24 bits (PRELOAD2 is 24 bits) |

"Bits" here is the count range; the effective resolution of a first-order
loop is set by the comparator's noise and the RC's ripple, not by N alone
(the measured deviation is 1-3 counts at N = 1024, i.e. 9-10 bits real).
Loop delay: 2 synchroniser flops + the output register = 3 clocks (CFG0
[19:18] = 2 makes it 1).  The delay does not change the DC transfer (the
counted bit is the fed-back bit) but it sets the limit cycle: ripple ~
delay * Vdd / tau per clock, and an offset from the slope asymmetry of the
node, ~ delay * (1 - 2 Vin/Vdd) / tau of full scale.  With tau = R C =
1000 clocks (16 us) that was a visible +0.3 % FS at Vin = 0.1 Vdd in the
first test run; with tau = 10000 clocks (R = 10k, C = 16 nF) it is 0.03 %,
under one count, and a real R = 10k / C = 100 nF (tau = 60000 clocks) makes
it negligible.  Use tau >= 10k clocks.

### What the test proves (`test_sdadc`, 1.87 ms simulated, 19 s)

RC model: Euler per clock, `dv = ((Vin - v) + (Vdd * fb - v)) / tau`, the
comparator on `ui_in[2]`, the node starting at the threshold.  State and
count1 are sampled every clock (hierarchy `i_prism.trace_si`, `SH[0].count1`)
so windows are measured on the IRQ-state clocks.

- N = 1024, Vin = 0.1 / 0.25 / 0.5 / 0.75 / 0.9 Vdd: every window exactly
  1024 clocks; counts [104, 104, 100, 104], [258, 255, 255, 255], [511,
  512, 512, 512], [768, 768, 768, 765], [919, 919, 923, 919] against
  102.3, 255.8, 511.5, 767.2, 920.7 (tolerance 3); node ripple 1.2-1.3
  mV; feedback duty 1 - Vin/Vdd to 0.001.  Least-squares line through the
  means: 1021.7 counts per Vdd (ideal 1023, 0.13 % low), intercept 0.68
  counts.
- N = 256 at 0.25 and 0.5 Vdd: [65, 65, 65, 63, 61, 65] vs 63.8, [128,
  129, 126, 128, 129, 126] vs 127.5.
- Host view at N = 4096: no interrupt before the first tick (after clearing
  the start-up tick, see pitfalls), the interrupt per window, cleared with
  a byte write of 0x80 to +0x03, two COUNT1 reads both found in the live
  trace, 6197 ones in 12403 clocks (3.03 windows) vs 6200 expected.

## 2. The DAC

### The honest feasibility question first

A first-order sigma-delta DAC is `acc += sample; out = carry` once per
tick.  The PRISM has no adder that takes a register as an operand: count1,
count2, count3 and the CRC counter step by one, comm shifts or loads, and
no counter bit is a PRISM input (only flags: terminal count, `>= compare`,
`== comm`, `>= limit`).  A binary rate multiplier needs the counter bits
and is out for the same reason.

What *can* be built from the primitives is a **serial** accumulator: per
tick, `count3` with `limit <= comm` (the sample) counts `sample` pulses
while `count2` steps once per pulse as the 8-bit accumulator; `count2 >=
COMPARE` with COMPARE = 255 flags the clock before count2 wraps, so a
second ADD state remembers the carry and the tick's output level is that
carry.  It works on paper (about 6 states, no RTL), but the add takes up to
255 clocks, so the modulator runs at one bit per ~260 clocks = 230 kHz.  A
first-order modulator at that rate has an oversampling ratio of only ~6
for a 20 kHz band: SNR ~ 1.76 + 6.02 - 5.17 + 30 log10(5.9) ~ 26 dB, about
4 bits in band.  The plain 8-bit PWM at the same 234 kHz carrier keeps all
8 bits (~50 dB) below the carrier, so the serial sigma-delta is strictly
worse than PWM on this machine.  Verdict: PWM, and the real sigma-delta
needs the RTL of section 4.

### The PWM

One pin, 8-bit samples from the shard's FIFO, a 256-clock carrier (234.375
kHz at 60 MHz), high for `sample` clocks of each carrier cycle (0 = never,
255 = all but one clock), one FIFO pop per period, the host interrupt when
the FIFO is almost empty and once on an underrun, and an idle level K0
(CONST[7:0], e.g. 0x80 = mid-scale) before the first sample and after the
FIFO runs dry, on the same clock grid (no phase step).

Mechanism: timer 2 is the period (`PRELOAD2 = 256 k - 1`); its tick pops
the next sample into comm (`OUT_FIFO_WR_RD`, FIFO in TX mode); the LOAD
clock loads count3's limit from comm (`{pin_out[3], OUT_COUNT3}` = 11 with
CFG0[12]), which also clears count3; then count3 steps once per clock in
RUN and the pin is `cond_out[0] = count3 < limit` (input 29 inverted), low
in the load states by their own cond_out.  count3 = 0 .. 254 in the 255
RUN clocks, so the high time is exactly the sample.

count3 is 8 bits and wraps, which turned a bug into a feature: with
`PRELOAD2 = 256 k - 1` the 256-clock carrier repeats k times per sample
and the sample rate is 234.4 kS/s / k at a constant carrier (k = 3: 78.1,
k = 5: 46.9, k = 6: 39.1 kS/s).  A period that is not a multiple of 256
truncates the last carrier cycle and distorts the level; the host must use
multiples.

### FSM (5 states)

```
INIT   (0): comm <= K0                                 -> URLOAD
URLOAD (1): limit <= comm (pin low)                    -> URUN
URUN   (2): count3 + 1; tick & !empty: pop -> LOAD; tick: -> URLOAD
LOAD   (3): limit <= comm (pin low); almost empty: irq -> RUN
RUN    (4): count3 + 1; tick & !empty: pop -> LOAD;
            tick & empty: comm <= K0, irq -> URLOAD    (underrun)
```

Compiled (`chromas/output/chroma_sddac.lst`): rows 0-4 as above; URUN / RUN
muxes {20, 29, 28, 28, -, -}, LOAD mux {21, 29}; outputs 3, 5, 11, 14, 16;
CFG0 = 0x40801000 (FIFO TX, count3_en, comm_load_k).  Resources: 5 of 32
states, inputs 20 / 21 / 28 / 29, count3 + limit, comm, K0, timer 2, the
FIFO.  Free: count1, count2, the CRC, the shifter, so it fits a fractured
shard with the ADC in the other (not tested together).

FIFO: the chroma pops its own FIFO (output 5 alone), so in shard 0 it is
FIFO A (flop, 16 bytes, or the SRAM FIFO with CFG0[31]) and in shard 1
(fractured) FIFO B, which is where the TX DMA streams from PSRAM.  At
234 kS/s the flop FIFO lasts 68 us: TinyQV cannot refill that from an ISR
for long (a byte store is ~32 clocks, a period 256, so it can, but with
nothing else to do); the SRAM FIFO (8.7 ms) with the TX DMA is the real
audio path, or k = 5-6 for 40-47 kS/s.  Host: CFG1 = (level << 16) |
(3 << 26) puts almost-empty on input 21; CONST = K0; samples at +0x20 or
as words at FIFO32 (+0x54, CFG3[11]).

### What the test proves (`test_sddac`, 1.21 ms simulated, 11.5 s)

The pin (uo_out[2]) and the state are sampled every clock; a period starts
at every URLOAD / LOAD clock; the pin is registered so its window is
shifted by one clock.

- 16-step ramp 0, 17, ... 255 pushed before enabling: 22 periods, every
  one 256 clocks (the first, from enable to the first tick, excepted), the
  16 high times equal the ramp in order and back to back (one pop per
  period), idle periods at 128 before and after, the interrupt set (almost
  empty, then the underrun), not set again while idle.
- 64-sample sine (128 + 100 sin) streamed as 16 FIFO32 words, 3 words
  first then 2 per almost-empty interrupt (level 4): 64 periods with the
  sine's high times in order, no idle period between them (no underrun),
  all 256 clocks; mean level per period = sample / 256 with zero error.
- PRELOAD2 = 511: samples 10, 200, 255, 0 give high times 20, 400, 510,
  0 per 512-clock period, (10, 10), (200, 200), (255, 255), (0, 0) per
  carrier half; idle periods 256 high (two cycles of 128).

## 3. Pitfalls hit (the useful part)

1. **INC fall-back**: `LOAD`'s `else -> RUN` with RUN = LOAD + 1 in the
   source numbering compiled to the INC; a state entered by INC returns to
   where it came from when none of its legs matches (`prism.v` `loop_si`),
   so RUN bounced back to LOAD every clock (the FSM sat in LOAD 1400 of
   1400 clocks).  Fix: give RUN a number below LOAD so the leg is a jump.
   The compiler decides INC from the *source* encoding.
2. **The compiled rows follow the `case` order**, not the localparams:
   with LOAD = 4, RUN = 3 in the source the table still had LOAD in row 3
   and RUN in row 4.  The `.lst` has no state names; the mapping is in the
   compile's stdout (`STATE n: ... XIT(state=m ...)`).  Tests that watch
   `trace_si` must use the compiled rows.
3. **Outputs are registered** (`latched_out`): the pin shows a state's
   cond_out one clock later.  A per-period pin window must be shifted by
   one clock, and a sample of 255 otherwise "leaks" its last high clock into
   the next period's count.  Making the load clock low by its own cond_out
   (cond_out is per state, so it is free) made every period exact.
4. **Timer 2 ticks at once when started**: writing PRELOAD2 over 0 gives a
   tick on the first clock (the count is 0), then every N.  An interrupt
   check right after starting it must clear that first one.
5. **count3 wraps at 256** (8 bits): a 512-clock period doubled the high
   time.  Documented as the sample-rate divisor instead of fought.
6. **The bench's bus costs ~300 clocks per access** (instruction feeding),
   so a 256-clock period cannot be fed byte by byte from the test: prefill
   before enabling (FIFO contents survive the disable), stream with FIFO32
   (4 samples per access), `sync=False` on the pushes.  Real TinyQV is ~10x
   faster per access.
7. **RC time constant vs loop delay** (ADC): tau = 1000 clocks gave a
   0.3 % FS offset at the band edges; use tau >= 10k clocks in the model
   and in the circuit.
8. **A self-jump leg with outputs works** (SAMPLE's `else if (comp) count1 +
   1` with no next_state change became JmpB = self with OutB), and two legs
   to the same target with different outputs work (LOAD's almost-empty irq).
9. **No counter reaches comm** (section 1): plan the result path before the
   counting scheme.

## 4. RTL additions that would close both gaps (not done)

**ADC result into the FIFO** (counter -> comm): in counter mode
(CFG3[10]) make `OUT_LOAD_CRC` together with `OUT_CRC_UPDATE`, today "no
change", mean "comm <= value[7:0], value >>= 8".  The datapath already has
the `comm <= crc_byte` path (`prism_datapath.v`, `o_load_crc && !shift_wide`);
it only needs the gate at `prism_periph.v` line 1061 opened for that
combination and an 8-bit right shift as a third case of `cnt_next` in
`prism_crc.v`.  About 40 cells per shard, no STEW bits.  Then the ADC chroma
takes one, two or three bytes per window into the FIFO (SRAM FIFO: 1024
16-bit results) and clears the count 2-3 clocks later (a known, constant
dead time), and the interrupt rate drops to the FIFO's almost-full rate.

**Sigma-delta DAC** (accumulate-and-carry on comm): the CRC counter mode
already owns a 32-bit adder (`cnt_next = value + (+1 | -1)`).  An
"accumulate" mode (a CFG3 bit) makes the addend comm (zero-extended) on
`OUT_CRC_UPDATE`, with the width masked to 8 (or 16) bits and the carry out
of that width registered into a flag that replaces `crc_ok` on input 22.
Cost: a 32-bit 2:1 mux on the addend, a carry flop, the mask: ~40-50 cells
per shard, no STEW bits.  The chroma is then one state: `OUT_CRC_UPDATE`
every clock (or every tick), `cond_out[0] = carry`, a FIFO pop into comm
every 256 ticks on count1's wrap: a first-order modulator at up to 60 MHz
(OSR 1500 for 20 kHz: ~98 dB theoretical, the analog side will limit it
first), or at 7.5 MHz with an 8-clock tick for a gentler RC.  16-bit
samples need two pops into a 16-bit accumulator (comm is 8 bits: a second
load strobe into the high byte, or the FIFO32 word register as the source).
A second-order modulator needs a second accumulator: not worth it here.

## 5. Open items

- Fractured run of both: ADC in shard 0 (uo_out[1], ui_in[2]), DAC in
  shard 1 popping FIFO B fed by the TX DMA from PSRAM; the pins and
  resources do not clash, the test is not written.
- The two-shard ADC with the FIFO path (section 1), if the RTL change is
  not wanted.
- Board test: an RC pair on the test board (R1 = R2 = 10k, C = 100 nF),
  the comparator being the ui_in pin's own threshold (an LVCMOS threshold
  is not Vdd/2 and has hysteresis: expect an offset and a dead band; a real
  comparator with Vref = Vdd/2 fixes both); a 10k / 1 nF low-pass on the
  DAC pin into a scope.
- NuttX / SDK: `prism_sdadc_read()` (difference + N), `prism_sddac_push()`,
  the k divisor as the sample-rate setting.
- A noise-shaped PWM variant (high nibble as a 16-clock PWM repeated 16
  times, the low nibble adding one clock in the first L sub-periods, count3
  with the masked limit load for L): same 8 bits, carrier at 3.75 MHz
  instead of 234 kHz, far easier filtering.  About 8-10 states; not built.

## 6. On the counter paths RTL (2026-12-23, branch `cnt-paths`)

The two RTL additions asked for in section 4 exist (docs/prism_interface.md
4b.14, `prism_crc.v` / `prism_datapath.v` / `prism_periph.v`), in a
slightly different shape than proposed:

- **export**: in counter mode `OUT_LOAD_CRC` with `OUT_CRC_UPDATE` (no
  clear) copies byte `{OUT_K_SEL1, OUT_K_SEL0}` of the count into comm, the
  count unchanged (no shift; the byte select replaces it).
- **signed add**: `OUT_CRC_CLEAR` with `OUT_CRC_UPDATE` is count += count1,
  with `OUT_LOAD_CRC` instead count -= count1; the addend is count1, not
  comm, so a sample goes FIFO -> comm -> count1 (`CFG0[4]`:
  `OUT_COUNT1_CLEAR_LOAD` loads count1 from comm).
- **acc8** (`CFG0[5]`): the adds wrap at 8 bits and input 22 (`crc_ok`) is
  the carry of the last add; the preset clears it.

Files (this worktree): `chromas/chroma_sdadc2.v`, `chromas/chroma_sddac2.v`
(+ `chromas/output/*`, the `.py` copies in `test/user_peripherals/prism/`);
`models.py`: `RcIntegrator` (copied from v1); `prism_tests.py`:
`SdAdc2Test`, `SdDac2Test` (the last block, after the ADPCM one);
`test.py`: `test_sdadc2`, `test_sddac2`.  Blog `assets/diagrams/
sdadc2_fsm_gen.py` -> `sdadc2_fsm.{txt,png,svg}`, `sddac2_fsm_gen.py` ->
`sddac2_fsm.{txt,png,svg}`.  `test_cnt_paths` passes on the same tree
(the setup check).

### 6.1 ADC v2: the window count into the FIFO (6 states)

```
SAMPLE  (0)  fb = !comp; tick -> EXP_LO; comp: count + 1 (OUT_CRC_UPDATE)
EXP_LO  (1)  comm <= count[7:0]  (load_crc + crc_update); af: host irq
PUSH_LO (2)  push comm (RX FIFO)
EXP_HI  (3)  comm <= count[15:8] (+ k_sel0)
CLR     (4)  count <= 0 (crc_clear alone = preset)
PUSH_HI (5)  push comm (3 clocks after the low push); comp: count + 1 -> SAMPLE
```

The ones are counted in the CRC counter (`CFG3[10]`, acc8 off) instead of
count1; the feedback `cond_out[0] = !comp` is unchanged.  Five clocks per
window are not counted (the tick clock, both exports, the low push, the
preset): full scale is N - 5, a constant, so the host computes Vin / Vdd =
count / (N - 5).  Two bytes per window, low first, appear in the FIFO
(+0x20) or, with `CFG0[31]`, in the SRAM FIFO (1024 windows), or go to
PSRAM by the RX DMA.  The interrupt is the FIFO's almost-full flag (input
21, `CFG1[27:26] = 1`, level `CFG1[23:20]`), raised in EXP_LO: at N = 1024
and level 14 bytes that is one interrupt per 7 windows = 8.4 kHz instead
of one per window.  Host setup: CFG3 = CNT_EN, PRELOAD2 = N - 1, CFG1,
FIFO in RX mode (the chroma's CFG0 = 0), `shift_wide` clear.

Numbers (`test_sdadc2`, 2.33 ms simulated, 27 s; tau = 10000 clocks, Vdd
3.3 V, the comparator at Vdd / 2):

| Vin / Vdd | N | FIFO counts (4 windows) | expected (N - 5) * Vin / Vdd |
|---|---|---|---|
| 0.10 | 1024 | 104 101 100 104 | 101.9 |
| 0.25 | 1024 | 255 255 255 255 | 254.8 |
| 0.50 | 1024 | 510 508 508 508 | 509.5 |
| 0.75 | 1024 | 764 764 764 764 | 764.2 |
| 0.90 | 1024 | 915 919 919 915 | 917.1 |
| 0.25 | 256 | 60 61 65 65 | 62.8 |
| 0.50 | 256 | 125 126 126 125 | 125.5 |
| 0.75 | 512 (SRAM FIFO, 42 windows) | 382 377 382 380 379 ... | 380.2 |

Linear fit over the five levels: 1018.3 counts per Vdd (ideal 1019),
intercept 0.19 counts; node ripple 1.2-1.3 mV; the feedback duty is
1 - Vin / Vdd to 1 %; window starts exactly N apart in every case.  The
flop FIFO case: 12 windows of 256 offered, 16 bytes kept (8 windows, the
first the stale count since the previous preset), the almost-full
interrupt raised, the pushes on a full FIFO dropped.  The SRAM FIFO case:
41 ticks, 84 bytes = 42 windows (the immediate tick on the PRELOAD2 write
is the first), nothing lost, no gap.

The per-window error is bounded by about 4 counts independent of N (the
3-clock loop delay of the two sync flops and the output register, plus the
rounding): a first-order modulator's count error does not average down
within a window, it is the integrator's state change.  So the resolution
is N - 5 : 4, about 8 bits at N = 1024 (58.6 kS/s), 12 bits at N = 16384
(3.7 kS/s), 14 bits at N = 65536 (915 S/s); the 16-bit export covers N up
to 65541.  A second-order loop (an RC pair) would change that, the chroma
would not.

### 6.2 DAC v2: a first-order sigma-delta modulator (5 states)

```
INIT  (0)  comm <= K0 (CONST[7:0], the idle level)
ULOAD (1)  count1 <= comm
URUN  (2)  acc += count1 every clock; tick & !empty: pop -> LOAD
LOAD  (4)  count1 <= comm (the popped sample); ae: host irq -> RUN
RUN   (3)  acc += count1 every clock; tick & !empty: pop -> LOAD;
           tick & empty: comm <= K0, host irq -> ULOAD (underrun)
```

(RUN source-numbered 3 below LOAD 4 so LOAD's else leg is a jump, not the
INC fall-back; the compiled rows are LOAD 3 / RUN 4 by case order, section
3.)  The accumulator add (`crc_clear + crc_update`) and `cond_out[0] =
input 22` (the carry) are in every state, so the stream never pauses: the
pop clock, the LOAD clock and the first clock of RUN all add, the new
sample simply takes effect two clocks after the tick.  CFG0 from the
chroma = `0x4080_0030`: FIFO TX (23), comm_load_k (30), count1_comm (4),
acc8 (5).  Host: CFG3 = CNT_EN, PRELOAD2 = P - 1 (the sample period, any
P; 7499 = 8 kS/s, 1360 = 44.1 kS/s, 255 = 234 kS/s), CFG1 = ae level in
[19:16] and 3 in [27:26], CONST = the idle level, samples at +0x20 or
FIFO32 words.

PDM rate: one bit per clock, 60 MHz (60 MHz / 1 clock per loop).  The
accumulator returns to its start every 256 clocks, so the number of ones
in any 256 consecutive clocks is exactly the sample: a period that is a
multiple of 256 has a mean of exactly sample / 256, any other period is
within one count (7500 clocks: 0.0235 LSB).  Theoretical first-order
modulator noise (1-bit quantiser, OSR = 60 MHz / 2 / band): 98 dB below
full scale for 20 kHz, 119 dB for 4 kHz; the 8-bit samples set the floor
at 50 dB, so the DAC is exactly as good as its samples and the modulator
adds nothing measurable in band.

Numbers (`test_sddac2`, 7.4 ms simulated, 90 s):

- 16-step ramp 0 .. 255 prefilled: ones per 256-clock period = the sample
  exactly, 0 and 255 included (the PWM's 255 / 256 and 0 are the same
  here, no lag leak: the pin is a registered carry); one pop per period;
  before the first tick and after the FIFO ran dry 128 ones per 256
  clocks (K0 = 0x80), the interrupt once (ae, then the underrun), not
  repeated while idle.
- 64-sample sine (128 + 100 sin) streamed as FIFO32 words, 2 per
  almost-empty interrupt: all 64 periods exact, mean error 0, no underrun.
- 1 kHz sine at 8 kS/s (P = 7500), 48 samples, the PDM captured at the full
  60 MHz and decimated by 75 (boxcar) + Hann FFT in numpy; the same
  samples through a Python model of the v1 PWM (256-clock carrier) and the
  ideal staircase (ZOH):

| | SNR 0-4 kHz (1 kHz line vs the other bins) | error vs the staircase, in band |
|---|---|---|
| PDM (v2) | 56.0 dB | 83.5 dB below the signal |
| PWM (v1 model) | 47.7 dB | 40.4 dB |
| ZOH (the samples) | 55.7 dB | - |

  The PDM is indistinguishable from the samples themselves (the 0.3 dB is
  the window); the PWM loses 8 dB in band to its carrier's beat products.
  Full-rate spectrum, 230-240 kHz relative to the 1 kHz tone: PWM +0.3 dB
  (the carrier is as strong as the signal; the RC must kill it), PDM -42.7
  dB; the PDM's shaped noise sits at 1-10 MHz, -9.9 dB relative to the tone
  in total, where a single RC of 20 kHz is 34-54 dB down.  The 0-20 kHz
  figure is 13.9 dB for all three: the 8 kS/s images at 7 / 9 kHz, which
  no DAC in this chain removes (interpolate in software or sample
  faster).

### 6.3 What changed against v1, in one list

- ADC: count1 -> the CRC counter; the IRQ-per-window -> two FIFO bytes per
  window + almost-full interrupt (or the RX DMA, no interrupt at all);
  2 states -> 6; the host reads a byte pair, not a 32-bit difference;
  full scale N - 1 -> N - 5; count1 is free again.
- DAC: count3 PWM (carrier 234 kHz, 256 clocks per sample at best) -> acc8
  modulator (one bit per clock, 60 Mbit/s, no carrier); 5 states both;
  PRELOAD2 = any sample period instead of 256 k - 1; count3 is free;
  needs count1 (the sample) and the CRC register (the accumulator), both
  idle in v1.
- Both: `CFG3[10]` counter mode and the new CFG0 bits; the ADC is not
  usable in the same shard as a CRC user, which v1 was.

### 6.4 What the PWM version still has going for it

- Edge rate.  The PDM toggles the pin up to 30 million times a second
  (worst at mid-scale: 0101...); the PWM 234 k times.  Pin drive, the
  board trace, the EMI budget and the RC's series resistor all prefer the
  PWM: at 60 MHz the pad's rise time is a real fraction of a bit, so the
  analog mean of the PDM is not exactly the digital mean (a rise/fall
  asymmetry of 1 ns is a 6 % error at full toggle rate, 0.4 % for the
  PWM).  The PDM wants a fast pad or a tick-gated add (one add every k
  clocks: 60 / k Mbit/s, the same exactness, the RC noise corner lower).
- A simpler host contract: the PWM is one output pin and count3; the PDM
  owns the CRC register and count1 and needs `CFG3[10]`, so it cannot
  share a shard with a CRC-checking protocol.
- Sample period: the PWM's period is naturally 256 k clocks; the PDM's is
  anything, but a period that is not a multiple of 256 carries the
  accumulator phase into the next sample (within one count, harmless).
- Filtering: the PWM's carrier is a known single line at 234 kHz (a notch
  or a second-order RC removes it); the PDM's noise is broadband 1-10 MHz
  and its total is only 10 dB below the signal before filtering, so the RC
  (or an LC) has to do more work, although at a far higher frequency.
- Nothing else: in band the PWM is 8 dB worse than its own samples, the PDM
  is not worse at all.

### 6.5 Pitfalls (v2 additions)

- The trailing idle period never closes (ULOAD -> URUN loops with no new
  LOAD / ULOAD start), so a period-based check after the FIFO runs dry is
  vacuous; count the pin's ones over the last 256 clocks instead.
- After the last FIFO push the DAC still has up to 8 samples to play: wait
  that many periods, or the tone comes up short (42 of 48 the first time).
- The immediate tick on writing PRELOAD2 from 0 is a window of its own
  (its count is the stale count since the previous preset, e.g. 4288 at
  N = 512): take the peek's start index before the write, and discard the
  first pair of bytes.
- The CRC counter's export caveat of 4b.14 (shift_wide loads count1 instead
  of comm) does not apply any more on this tree ("the datapath's o_export
  takes out_byte, whatever shift_wide selects"); the chromas keep
  shift_wide clear anyway.
- The ADC tolerance: 3 counts failed once at N = 512 (377 vs 380.2); the
  bound is the loop delay + 1 = 4, independent of N.

## 7. Pictures (2026-12-23)

Capture runs in the simulation, offline processing in Python, plots in the
blog repo.  Everything reproducible from the files:

- `test/user_peripherals/prism/prism_tests.py`: `RcSource` (the
  RcIntegrator with a per-clock Vin array), `SdPlotDacTest`, `SdPlotAdcTest`
  (the last block); `test.py`: `test_sdplot_dac`, `test_sdplot_adc`.
  Run from `test/` with the usual PATH / PDK_ROOT (section 0):
  `TESTCASE=test_sdplot_dac MODULE=user_peripherals.prism.test make -f
  test_basic.mk SIM_BUILD=sim_build/sdplot WAVES=0` (490 s, 47 ms
  simulated) and the same with `test_sdplot_adc` (1680 s, 152 ms).
- Captures in `test/sd_captures/` (numpy):
  `sd_dac_sine1k_pdm.npy` / `_samples.npy` (the uo_out[2] pin per clock,
  packed bits, 1.2 M bits = 20 ms; the 160 samples), `sd_dac_adpcm_*`
  (1.68 M bits, 224 samples), `sd_adc_{sine1k,twotone,v32bis,v34}_counts.npy`
  (2304 window counts each, int16) and `_vin.npy` (Vin / Vdd at the window
  centres, alignment approximate).
- Scripts in the blog repo `assets/plots/`: `sd_dac_plots.py`,
  `sd_adc_plots.py` (numpy / scipy / matplotlib; a venv at
  /private/tmp/claude-503/s/224012637941/scratchpad/sdplotenv was used:
  `python3.11 -m venv sdplotenv && sdplotenv/bin/pip install numpy scipy
  matplotlib`); `sdplotenv/bin/python sd_dac_plots.py [captures_dir]
  [out_dir]` writes the PNGs next to itself and prints the numbers.

### 7.1 DAC: `sd_dac_sine1k_time.png`, `sd_dac_sine1k_spectrum.png`

The PDM pin stream of the 1 kHz sine at 8 kS/s (160 samples, 128 + 100 sin,
20 ms) captured from the simulation at 60 MS/s, with the audio Pmod's
passive low-pass modelled as a first-order RC at 200 kHz
(`scipy.signal.butter(1, 200e3, fs=60e6)`, `lfilter` on the float32 bit
stream) and an RC-RC 200 kHz / 20 kHz cascade; the v1 PWM DAC (256-clock
carrier, 234.4 kHz, high for `sample` clocks) modelled on the same samples.

- Time plot: panel 1 the whole burst through the 200 kHz RC over the
  sample staircase (they coincide); panel 2 three ms of the filtered
  streams, where the PWM through the same RC is a 234 kHz band of
  almost full swing (the RC barely touches the carrier) while the PDM is
  the staircase with a thin fuzz; panel 3 five us of raw PDM bits at a
  mid-scale sample (the 0101 pattern, 128 ones per 256 clocks); panel 4
  seventeen us of the PWM (four carrier cycles).
- Spectrum plot: Hann FFT of the whole 20 ms, dBFS with 0 dBFS = a sine
  swinging the full pin range (amplitude 0.5); top row 100 Hz - 30 MHz on
  a log axis as the peak envelope in 2000 log bins, bottom row 0 - 20 kHz
  per bin; left PDM, right PWM, each raw / RC / RC-RC.

Numbers (the tone is the +-150 Hz lobe sum, so -0.6 dBFS rather than the
-2.1 dB of 100 / 256 over 0.5; the ratios are what matter):

| stream | SNR 20 Hz-4 kHz | 20 Hz-20 kHz | 230-240 kHz | 1-10 MHz |
|---|---|---|---|---|
| PDM raw | 56.0 dB | 13.9 dB | -43.2 dBFS (-42.7 dBc) | -10.4 dBFS (-9.9 dBc) |
| PDM, RC 200 kHz | 56.0 dB | 13.9 dB | -47.0 dBFS | -41.0 dBFS (-40.4 dBc) |
| PDM, RC-RC 200 k / 20 k | 56.0 dB | 14.8 dB | -68.4 dBFS | -88.4 dBFS |
| PWM raw | 47.8 dB | 13.8 dB | +0.1 dBFS (+0.7 dBc) | -5.9 dBFS |
| PWM, RC 200 kHz | 47.8 dB | 13.8 dB | -3.6 dBFS (-3.0 dBc) | -24.6 dBFS |
| PWM, RC-RC 200 k / 20 k | 47.8 dB | 14.6 dB | -25.0 dBFS | -61.4 dBFS |

For the caption: in band (0-4 kHz) the PDM is the 8-bit samples themselves
(56 dB, the same as the ideal staircase, section 6.2), the PWM is 8 dB
worse from its carrier's beat products; the 0-20 kHz figure (14 dB) is the
8 kS/s images at 7 and 9 kHz in all cases, not the DAC.  The PWM's carrier
at 234 kHz is as strong as the signal (+0.7 dBc) and still -3 dBc after
the 200 kHz RC (the Pmod's filter does not remove it: a second pole at 20
kHz gets it to -25 dBFS); the PDM has nothing at 234 kHz (-43 dBFS) and
its shaped noise sits at 1-10 MHz, -10 dBc in total raw, -40 dBc after the
single RC, -88 dBFS after the pair.  In the log spectrum the PDM's noise
rises from about 100 kHz at 20 dB per decade (first-order shaping) to a
plateau at 10-30 MHz; the PWM has the carrier line at 234 kHz and its
harmonics at 469, 703 kHz ... with sidebands.

### 7.2 DAC: `sd_dac_adpcm_time.png`, `sd_dac_adpcm_spectrum.png`

The same for the ADPCM chroma test's audio sequence (a 1 kHz sine of
amplitude 6000, a square wave of amplitude 32767 and period 24, a
full-scale 1 kHz sine, a 1 kHz sine of amplitude 12000; 224 samples at 8
kS/s = 28 ms), IMA-encoded and decoded by the Python model the ADPCM
chroma is tested against (`adpcm_model.encode` / `decode`, the decoded
PCM clamped), the top 8 bits + 128 as the DAC samples.  The DAC chroma
itself decoded nothing: the chroma test proves the ADPCM chroma's output
equals the model's, this run plays the model's output.  Time plot: the
sections are visible (small sine, square with the IMA slew, big sine
clipping at 0 and 255, the step-size recovery after it); panel 3 shows
sample 255 = a single zero in 256 clocks.  Spectrum: the audio lines at
1 kHz and the square's harmonics (333 Hz and odd multiples), the IMA
coder's noise at -40 .. -60 dBFS, the PDM noise and the PWM carrier as in
7.1.  No SNR number (not a single tone).

### 7.3 ADC: `sd_adc_sine1k.png`, `sd_adc_twotone.png`, `sd_adc_v32bis.png`, `sd_adc_v34.png`

The chroma at N = 1024: 58 593.75 S/s, counts 0 .. 1019 for 0 .. Vdd,
into the SRAM FIFO (CFG0[31]), the host popping FIFO32 words live (two
windows per word, CFG3[11]); 2304 windows per signal, the first 256
dropped before the FFT (2048 points).  The RC node model is the v1
RcIntegrator (tau = 10 000 clocks, Vdd 3.3 V, comparator at Vdd / 2) fed
with a per-clock Vin array: a coherent 1001.36 Hz sine (35 cycles in 2048
windows) of amplitude 0.4 Vdd around Vdd / 2 (80 % of the range); a
two-tone 1001.36 + 7009.51 Hz of 0.2 Vdd each; a V.32bis-style 16-QAM
signal (2400 baud, 1800 Hz carrier, root-raised-cosine alpha 0.12, span
12 symbols, random symbols, generated on a 480 kHz grid and interpolated
to the clock) and a V.34-style one (3200 baud, 1829 Hz), both scaled to
+-0.4 Vdd peak.  Each plot: the first 10 ms of counts over the generated
input (scaled to counts), and the Blackman-Harris spectrum of the last
2048 windows in dBFS (0 dBFS = a sine swinging 0 .. 1019) from 0 to 29.3
kHz.

Sine: amplitude 407.1 counts (39.9 % of the range, -1.95 dBFS), SNR 46.0
dB, SINAD 45.9 dB, ENOB 7.33 bits (at -1.95 dBFS; the rectangular-window
periodogram, fundamental +-1 bin, harmonics 2-6 as distortion); THD -62.7
dB with H2 -68.2, H3 -68.3, H4 -75.1, H5 -69.1, H6 -71.0 dBc; the
three-parameter sine fit leaves 1.46 counts rms (an ideal 1019-level
quantiser: 0.29), i.e. 7.65 quantiser-equivalent bits.  The noise floor is
white at about -78 dBFS per bin (no visible shaping left after the
window-count decimation).  So the ADC as built and modelled is a 58.6 kS/s,
7.3-ENOB (10-bit code) converter at N = 1024: the +-4 count loop error of
section 6.1 is the limit, not the code width.  Two-tone: tones -8.0 and
-8.2 dBFS; IMD2 at 6008 / 8010 Hz -77.8 / -77.3 dBFS, IMD3 at 13 017 /
5007 Hz -73.2 / -75.0 dBFS: at the floor, -65 to -70 dBc, not measurable
above the noise with 2048 points.  V.32bis: -6 dB band 601 - 3004 Hz
(ideal, carrier +- baud / 2: 600 - 3000), -20 dB band 458 - 3147 Hz, the
in-band level -27.4 dBFS per bin, the out-of-band floor -77.8 dBFS per
bin (50 dB down): the band's flat top and RRC skirts are plainly visible.
V.34: -6 dB band 286 - 3405 Hz (ideal 229 - 3429), -20 dB band 29 - 3548
Hz (the RRC skirt reaches 37 Hz in theory), in-band -27.5, floor -77.7
dBFS per bin.  Both are well inside the 29.3 kHz Nyquist band with 25 kHz
of clean floor above them: the ADC takes a modem line signal at 10x
oversampling.

### 7.4 What did not work / caveats

- The ADC's -20 dB band edges need a walk outwards from the carrier on a
  15-bin smoothed spectrum with the in-band median as the reference;
  "within 20 dB of the peak" picked up the floor or a single excursion.
- The input alignment in `_vin.npy` is approximate (the bus delay between
  the PRELOAD2 write and the first tick is not known to the clock), so a
  direct count - input difference mixes a timing error in; the sine fit
  and the FFT are the honest numbers.
- The DAC tone power (+-150 Hz lobe sum under the Hann window) reads 1.5
  dB above the amplitude-based figure; the ratios in the table are
  unaffected.
- Both capture tests keep the per-clock Peek list in Python (2.9 M entries
  for the DAC run) and the ADC run is 28 minutes; they are not part of the
  regression (run them by name).
