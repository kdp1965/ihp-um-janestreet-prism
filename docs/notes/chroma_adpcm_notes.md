# IMA ADPCM on the PRISM: feasibility, the chroma as built, numbers (2026-12-23)

Raw material for a write-up, not the write-up.  Branch `chroma-adpcm`
(worktree `ihp-um-janestreet-prism-wt-adpcm`, cut from main 0189793).
Files: `chromas/chroma_adpcm.v` (+ `chromas/output/chroma_adpcm.{lst,tab,c,py}`),
`test/user_peripherals/prism/adpcm_model.py` (reference codec),
`AdpcmTest` in `test/user_peripherals/prism/prism_tests.py`, `test_adpcm`
in `test.py`; the FSM diagram `adpcm_fsm_gen.py` -> `adpcm_fsm.{txt,png,svg}`
in `prism-verification-blog/assets/diagrams/`.

## 1. Verdict

An IMA ADPCM decoder *can* run on the PRISM with no RTL change, as counting
arithmetic, with one thing left to the host: the 89-entry step table.  The
chroma takes the nibble from its FIFO and the step from PRELOAD, forms the
four-term `diff` by loading, halving and counting count1 down into the
predictor (the CRC register in counter mode), clamps the predictor to 16
bits with the counter's one compare, moves the step index in count2 with
both clamps, and interrupts the host with the sample.  29 of 32 states.
Bit-exact against the reference decoder on 270 samples including every
nibble, a sine, both predictor clamps and both index clamps.

The price of having no adder is time: a sample costs `diff + ~25` clocks,
one clock per LSB the predictor moves, because the only way to add N is to
count N.  At 60 MHz and 8 kHz (7500 clocks per sample) that is real time
for steps up to 3660 (index 65 of 88; the worst nibble at index 66 takes
7573) and, measured by the signal, for anything whose slew stays under
about 60 M LSB/s: a full-scale 1 kHz sine averages 15.9 k clocks per
sample (2x too slow), a 1 kHz sine at -15 dBFS (amplitude 6000) 2.9 k with
a worst sample of 5.1 k, a full-scale 300 Hz sine 4.9 k mean but 11.6 k
worst.  Speech at normal levels fits; a full-scale tone does not.

What the engine cannot do, and why the host supplies the step:

- **No table.**  CONST holds 4 bytes, the constant table 16; the IMA table
  is 89 x 15 bits.  The SRAM FIFO could hold it, but a FIFO is not
  addressable: the replay / rewind mechanism (CFG3[29]) always returns to
  the mark, so a table walk would have to restart from entry 0 and be
  counted against the index, and nothing compares a counter with the
  index held in another counter (count3's limit loads only from comm or
  K2/K3; count2's compares are against COMPARE and comm).
- **No way to get a 16-bit value from the FIFO into count1.**  count1 is
  the only loadable, shiftable, terminal-detecting down-counter, and it
  loads from PRELOAD (host), the sampler preset (host-fixed shift of
  PRELOAD) or the CRC register (not in counter mode: the register is the
  predictor).  Shifting a popped byte in bit by bit needs cond_out[0] =
  comm[k] with a different k per clock, i.e. one state per bit (comm
  cannot shift while `shift_wide` selects count1), so 16 states per load
  and the step must be loaded four times per sample.  Hence PRELOAD.
- Counting destroys the value: the four terms are four loads of the same
  step (`>> 3`, `x 1`, `>> 1`, `>> 2`), each load + 0..3 shift clocks.
- The index tracking (count2) is exact and cheap (12 states) but the host
  still has to read it to look up the step, so per sample the host does:
  read COUNT2, write PRELOAD = table[COUNT2], push the nibble, and on the
  interrupt read the CRC register (sample = value - 32768).  About four bus
  operations out of the ~900 TinyQV instructions a sample lasts.

## 2. The design as built

Registers (section 3 of `docs/prism_interface.md` for the bits):

| resource | role | how |
|---|---|---|
| CRC register, counter mode (CFG3[10]) | predictor, offset binary `pred + 32768`, 0..65535 | OUT_CRC_UPDATE + 1, OUT_LOAD_CRC - 1; CRC_EXPECTED = 0x10000, so input 22 (`count >= 0x10000`) rises both when the count runs over 65535 and when it wraps below 0 to 0xFFFFFFFF: one compare, both clamps; FIX steps back by one (to 65535 or 0) |
| count1, 32-bit, count down, wide shifter LSB first | term counter | OUT_COUNT1_CLEAR_LOAD loads PRELOAD (= step), each OUT_SHIFT halves it (shifter input = cond_out[0] = 0 via CFG0[28]); an ADD state stays while `count1 != 0`, each clock count1 - 1 and predictor +/- 1 |
| count2 | step index 0..88 | OUT_COUNT2_DEC once if `count2 >= COMPARE` (COMPARE = 1); OUT_COUNT2_INC in a chain of 8 states entered at +8 / +6 / +4 / +2, each state leaving early when `count2 == comm` with comm loaded from K0 = 88 (CFG0 comm_load_k) |
| comm | the nibble | FIFO A in TX mode, OUT_FIFO_WR_RD pops; CFG2 = 0x8765 puts comm[3:0] on inputs 19:16 (sign, n2, n1, n0) |
| host interrupt | sample ready | DONE state |

CFG0 = 0x5080_0F00: shift_en, LSB first, shift_wide, count32, FIFO TX,
shift_in_cond, comm_load_k.  Host before the run: CFG2 0x8765, CFG3 bit 10,
CRC_EXPECTED 0x10000, CONST K0 = 88, COMPARE = 1, CRC = 32768 *after* the
enable (a disable clears the register), COUNT2 = 0.

State walk per sample (29 states; the diagram shows it):

```
IDLE  !fifo_empty: pop, count1 <= PRELOAD            -> S3A
S3A S3B S3C  shift x 3                                -> ADD3  (step >> 3, always)
ADDk  sign & !term & !ge: pred - 1, count1 - 1  (self jump)
      term | ge                                      -> CHKk
      else:  pred + 1, count1 - 1                (stay, the default leg)
CHK3  ge -> FIX;  n2 -> load, ADD0 (x 1);  else      -> CHK0
CHK0  ge -> FIX;  n1 -> load, S1A (>> 1); else       -> CHK1
CHK1  ge -> FIX;  n0 -> load, S2A S2B (>> 2); else   -> IDXD
CHK2  ge -> FIX;  else                               -> IDXD
FIX   sign: pred + 1 else pred - 1                   -> IDXD
IDXD  !n2 -> DEC1;  !n1 -> IDXLO;  else              -> IDXHI
IDXHI/IDXLO  comm <= 88;  n0 ? INC8 : INC6 / INC4 : INC2
DEC1  count2 >= 1: count2 - 1                        -> DONE
INC8..INC1  count2 == comm -> DONE;  else count2 + 1 -> next
DONE  interrupt                                      -> IDLE
```

The Mealy trick that keeps it in 29 states: a term's load rides on the
CHK leg that enters it (no load states), the sign selects between the self
jump (tree A: `sign & !term & !ge`, outputs dec) and the default stay
(outputs inc) of the same ADD state, and the skips (`!n2`, `!n1`, `!n0`)
are the second tree of each CHK.  Each tree reads 3 inputs; the ADD states
use all 6 muxes.

Resource use from `chroma_adpcm.lst`: 29 states (0..28 used, 29..31 free);
outputs 5, 6, 7, 8, 9, 10, 13, 14, 16, 17; inputs 10, 11, 15, 16-19, 20, 22;
no pins, no cond_out, no count3, no sampler, no timer 2, no CONST table.
The FIFO is the 16-byte flop FIFO A (one nibble per byte; only one sample
is in flight at a time because PRELOAD is per sample).

## 3. What the test proves (`TESTCASE=test_adpcm`, PASS, 153 s wall)

270 samples, every one compared exactly (PCM and the index after it):

1. all 16 nibbles from index 0 (step 7: the `>> 3` term is 0, `>> 2` is 1)
   and a few at a larger step;
2. a 1 kHz sine at 8 kHz, amplitude 6000, 96 samples, nibbles from the
   reference encoder, worst error against the input 1439 LSB (the
   encoder's quantisation, same in the reference);
3. a full-scale square (period 24) for 48 samples: 27 samples hit the
   predictor clamp (both signs), the index ran to 88 and held;
4. 100 samples of silence: the index walks back to 0 by one per sample;
   then nibbles 0, 8, 3 at index 0 (the -1 stays at 0).

The clocks the shard spends outside IDLE are counted per sample by a
monitor on `curr_si` and compared with the closed formula
(`AdpcmTest.busy_clocks`) for every unclamped sample: exact every time.
Clamped samples are only bounded (`<= diff + 40`).  Over the whole test:
max 41864 clocks (the square), mean 2142.8.

Formula (3 shifts, each ADD = term + 1 clocks, each CHK 1, the INC chain
min(k, 88 - index) + 1 when it stops early):

```
clocks = 3 + (s>>3)+1 + 1
       + (n2 ? s+1 + 1 : 1)
       + (n1 ? 1 + (s>>1)+1 + 1 : 1)
       + (n0 ? 2 + (s>>2)+1 + 1 : 0)
       + 1 (IDXD) + (n2 ? 1 + chain : 1) + 1 (DONE)
```

Numbers from it (clock-exact):

| index | step | nibble 7 (all terms) | nibble 0 |
|---|---|---|---|
| 0 | 7 | 36 | 10 |
| 20 | 50 | 118 | 16 |
| 40 | 337 | 656 | 52 |
| 60 | 2272 | 4285 | 294 |
| 65 | 3660 | 6887 | 467 |
| 66 | 4026 | 7573 | 513 |
| 88 | 32767 | 61454 | 4105 |

Signals at 8 kHz / 60 MHz (800 samples each, reference encoder):

| signal | max clocks | mean | samples over 7500 |
|---|---|---|---|
| 1 kHz sine, A = 6000 | 5051 | 2903 | 0 |
| 1 kHz sine, A = 10000 | 8122 | 5264 | 253 |
| 1 kHz sine, A = 16000 | 13071 | 8459 | 394 |
| 300 Hz sine, full scale | 11608 | 4917 | 159 |
| 1 kHz sine, full scale | 27713 | 15894 | 740 |
| full-scale square | 44054 | 7530 | 34 |

Buffering does not change the verdict: the mean is the real-time limit,
60 M LSB/s of predictor movement, and with PRELOAD per sample only one
sample is in flight anyway (a step ROM, section 4, would let the FIFO
absorb the peaks).

## 4. The RTL that would make it self-contained (for the write-up)

Three additions, independent, in order of value:

1. **A step ROM indexed by count2** (89 x 15 bits): a CFG bit makes
   OUT_COUNT1_CLEAR_LOAD load `rom[count2]` instead of PRELOAD.  Synthesised
   as logic the table is ~1.3 kbit of ROM, in the order of 150-300 cells
   (ABC compresses a near-geometric table well).  With it the host does
   nothing per sample: the nibbles stream from PSRAM through the TX DMA
   into the SRAM FIFO and the chroma decodes at the counting speed.  Same
   state count (the host-side read of COUNT2 just goes away).
2. **Add / subtract count1 into the counter**: counter mode already has a
   32-bit adder (`value + 1` / `+ 0xFFFFFFFF`); a second operand select
   (`+ count1` / `- count1` on a new output or on OUT_CRC_UPDATE +
   OUT_LOAD_CRC together, which is "hold" today) is a 32-bit 2:1 mux and
   the inverter, ~50 cells.  Each term becomes one clock: ~25 clocks per
   sample at any step, real time with 300x margin, every ADD state turns
   into a single-clock state (the chroma drops to ~22 states).  The clamp
   detection stays as it is (one compare, FIX) and still works because
   the counter is 32 bits wide.
3. **A shift-by-k on count1** (the sampler preset already computes
   `PRELOAD >> k` for k = 1..3; exposing that preset as an FSM load with k
   from {OUT_K_SEL1, OUT_K_SEL0}) removes the six shift states and 6 clocks.

With 1 + 2 the decoder is ~15 states, ~20 clocks per sample, no host, and
the remaining per-sample I/O question is the DAC: there is no data path
from one shard to the other (semaphores and two pins only), so a PWM / PDM
DAC chroma on the other shard would be fed by the host (read CRC, write
the other shard's PRELOAD), or the same shard could add a one-bit sigma
delta stage with the adder of item 2.  Without any RTL change the sample
goes to the host on the interrupt, which is what the test does.

## 5. Pitfalls hit

- **A staying state entered by INC falls back.**  The first compile had
  ADD0 entered from CHK3's default (INC) leg.  In simulation the shard
  alternated CHK3 / ADD0 every clock: each visit to CHK3 reloaded count1
  and each visit to ADD0 counted once, so the predictor climbed to the
  clamp (nibble 4 gave 32767 instead of 15).  A state whose default is
  "stay" must be entered by an explicit jump; the fix was renumbering
  (ADD0 = 19) so CHK3's `n2` leg is a jump and its `else` INCs into CHK0.
  The compiler encodes an unconditional `next_state = X` as a jump with an
  always-true LUT only when X is not si + 1, so the state order decides.
- The term skips must chain through the CHK states (`!n2 -> CHK0`, not
  `-> S1A`): the first version added `step >> 1` whenever bit 2 was clear.
- The CRC register (the predictor) is cleared by a PRISM disable: preset
  it after the enable.  count2 too, which is what we want (index 0).
- OUT_LOAD_CRC in counter mode does not load a shifter, so the CRC register
  cannot be copied into count1; and comm cannot shift while `shift_wide`.
- The shifter input must be 0 for the halving: CFG0[28] shift_in_cond with
  cond_out[0] = 0 in every state (cond_out is per state, fine here).
  cond_out[0] is also the SRAM replay flag (CFG3[29]); not used.
- AscEE: "+-" and ".." in box text turn into line fragments; write
  "pred by step/8" and "INC8 to INC1".

## 6. Findings for the write-up

- An adder-less engine can decode ADPCM: every addition becomes a count,
  every shift a halving of the term counter, every clamp a compare; the
  reference algorithm's per-term truncation falls out of halving before
  counting.
- The cost is one clock per LSB of predictor movement: the decoder's
  throughput is the clock rate in LSB per second, and at 60 MHz that is
  real time for speech-level material and 2x short for a full-scale 1 kHz
  tone.  This is the cleanest demonstration of why PRISM has counters and
  not an ALU.
- Index tracking with both clamps, in 12 states, exact.
- The one resource really missing is addressable memory: 89 x 15 bits of
  table.  The host provides it with one read and one write per sample.
- Mealy outputs on jump legs (loads riding on the branches that enter a
  term) are what fits four terms, the sign, two clamps and the index move
  into 29 states.
- Verification: a Python reference codec (`adpcm_model.py`), the sine
  through the reference encoder, exact comparison of every sample and
  index, and a clock-exact formula for the state walk checked on every
  unclamped sample.

## 7. On the counter paths RTL (2026-12-23, branch cnt-paths)

The three additions of section 4 exist now (prism_crc.v counter paths,
prism_datapath.v count1 <= comm, prism_periph.v step ROM; the fourth, acc8,
is for a sigma-delta chroma), and the decoder was ported onto them in this
worktree: `chromas/chroma_adpcm.v` (30 states, 2 spare), `AdpcmTest` /
`test_adpcm` appended to `prism_tests.py` / `test.py`,
`adpcm_model.py` copied over, the diagram `adpcm2_fsm_gen.py` ->
`adpcm2_fsm.{txt,png,svg}` in the blog repo.  Nothing under `src/` was
touched and no RTL problem was found: every path behaved as its comment
says on the first simulation.

Verdict: a self-contained IMA ADPCM decoder.  The host pushes nibbles into
FIFO B (one per byte; the TX DMA can do it from PSRAM) and gets a sample
per interrupt at CRC - 32768; nothing else per sample.  Bit-exact on 334
samples (the same material: every nibble at index 0, the 1 kHz sine, the
full-scale square with 27 clamped samples and the index at 88, a
full-scale 1 kHz sine, silence back to index 0, the -1 at 0), plus a burst
of 16 nibbles decoded back to back with the host out of the loop (318 busy
clocks).  `TESTCASE=test_adpcm` PASS, 53 s wall.

Clocks per sample, counted on `curr_si` and matched clock-exactly against
the state walk on every unclamped sample: **max 23, mean 16.1** over the
334 samples, independent of the step.  15 clocks when the nibble's bit 2
is clear (one index decrement), 15 + the index move (2 / 4 / 6 / 8, less
at the 88 stop) when it is set, a clamped sample at most 24.  Against the
7500-clock budget of 8 kHz at 60 MHz that is a 326x margin: real time at
full scale, at any step, and the engine could decode 2.6 Msamples/s.  The
old chroma needed `diff + 25` clocks (41864 worst on the square, 2143
mean); the adder took the sample cost from one clock per LSB to one clock
per term.

How the paths are used (CFG0 = 0x7000_3F18: comm_rom 3, count1_comm 4,
shift_en 8, LSB first 9, shift_wide 10, count32 11, count3_en 12, latch_en
13, shift_in_cond 28, flag_latch 29, comm_load_k 30; CFG3[10]; CONST K0 =
88, K1 = 0xFF; COMPARE 1; MASK3 0xFE; CFG2 0x876E; CRC_EXPECTED 0x10000;
shard 1 CFG0 = FIFO TX; CRC = 32768 after the enable):

- **Step fetch, 3 clocks**: ROMHI comm <= ROM[count2] high byte
  (OUT_COMM_LOAD + K_SEL1 + K_SEL0); LDHI count1 <= comm (zero-extended)
  in the same clock as comm <= ROM low byte (the two register updates are
  independent); LDLO count1 <= {count1, comm} (K_SEL0).  count1 = step.
- **Terms**: T0 adds or subtracts count1 (OUT_CRC_CLEAR + UPDATE /
  LOAD_CRC) if nibble bit 2, S1 halves count1 with the wide shifter
  (cond_out[0] = 0 shifted in) unless the compare says the sum clamped,
  T1 (bit 1), S2, T2 (bit 0), S3, T3 (always), CHK3.  The order x 1, >> 1,
  >> 2, >> 3 is what a halving-in-place sequence allows; the sum is the
  same and the per-term truncation is still the reference's.
- **Clamps**: the one compare (count >= 0x10000) as before.  FIX presets
  0 for the negative side; for the positive side comm <= K1 = 0xFF
  (K_SEL1 = 0 keeps the ROM out of the load), count1 <= comm, count1 <=
  {count1, comm} = 0xFFFF, preset 0 in the same clock as the first load,
  count += count1: 65535 in four states (17-20).  The remaining terms are
  skipped (same sign).
- **The nibble has to be saved**: the ROM reads overwrite comm, and the
  terms and the index move need all four bits later.  LATCH stores them
  in the FSM's flags in one clock: bit 3 into flag2 (OUT_LATCH with
  OUT_FLAG2 on the leg the sign selects, CFG0[29]), bits 2 and 1 into
  latched_in[1:0] (cond_out[1:0] = comm[2], comm[1] in that state; the
  compiler wants them as `if (bit) cond_out[k] = 1'b1`), and bit 0 into
  count3's limit by the masked limit load (pin_out[3] + OUT_COUNT3 +
  K_SEL0 with MASK3 = 0xFE; the load clears count3), so input 29 (count3
  >= limit) reads !bit 0 from then on.  Inputs: sign = 16 (slot = flag2),
  n2 = 13, n1 = 12, !n0 = 29; the raw bits for LATCH on slots 17-19.
- **Index move**: unchanged, count2 with COMPARE = 1 for the -1 and comm
  <= K0 = 88 for the stop of the +2/+4/+6/+8 chain.

What did not fit, and the one RTL remark worth making: the sample cannot
be exported into comm / FIFO A here.  The export code (CLEAR = 0, UPDATE +
LOAD_CRC) loads count1 instead of comm while `shift_wide` is set, and the
wide shifter is what halves the step; `shift_wide` is static CFG0.  The
sample therefore goes out through the interrupt and the CRC register (one
host read per sample), not through the FIFO / RX DMA.  Two ways out, both
small: let the export always target comm (count1 <= count is not needed by
a chroma that has the add paths), or give count1 a shift-by-k load
(`count1 <= count1 >> {K_SEL1, K_SEL0}`, the sampler already has a
PRELOAD >> k) so a decoder needs no wide shifter at all and could also
drop the three S states.  A second small one: a direct `count1 <=
ROM[count2]` load would save two clocks and the LATCH detour (comm would
keep the nibble).

Resource use (`chroma_adpcm.lst`): states 0-29; outputs 3, 4, 5, 7, 8, 9,
10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20 (all but the pins 0-2 and 6);
inputs 11, 12, 13, 15, 16-19, 22, 26, 29; FIFO B (TX) for the nibbles,
FIFO A unused, no pins, count3 as a one-bit flag store.  The LATCH state
is the busiest in the table (two cond LUTs, a sign leg with four
outputs, the limit command).
