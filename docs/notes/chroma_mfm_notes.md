# MFM floppy chromas: working notes (2026-12-23)

Raw material for a write-up, not the write-up.  Branch `cnt-paths`
(worktree `ihp-um-janestreet-prism-wt-cnt`), uncommitted; no RTL change.

Three chromas turn the PRISM into the flux side of a floppy controller:

| chroma | job | states | shard |
|---|---|---|---|
| `chroma_mfm_flux.v` | flux capture: READ DATA pulse intervals to bytes (a Greaseweazle in a shard) | 5 | one |
| `chroma_mfm_play.v` | flux playback / write: interval bytes to WRITE DATA pulses under WRITE GATE | 10 | one |
| `chroma_mfm_dec.v` | hardware decoder: pulses to the bytes of an IBM MFM track, CRC-16 in the CRC unit (500 kb/s) | 16 | one |

Files:

- `chromas/chroma_mfm_flux.v`, `chroma_mfm_play.v`, `chroma_mfm_dec.v`
  (+ `chromas/output/chroma_mfm_*.{lst,tab,c,py}`, `.py` copies in
  `test/user_peripherals/prism/`)
- `test/user_peripherals/prism/mfm_model.py`: IBM track generator, MFM
  encoder, capture format, software decoder, KryoFlux / SCP parsers, slicing
- `test/user_peripherals/prism/mfm_tests.py`: `MfmFluxTest`, `MfmLoopTest`,
  `MfmDecTest`, `MfmRealTest`; `test.py`: `test_mfm_flux`, `test_mfm_loop`,
  `test_mfm_dec`, `test_mfm_real`
- `test/mfm_flux/<name>/`: three real-disk flux captures with READMEs
  (source URLs, licence notes), 1.9 MB in all
- blog repo `assets/diagrams/mfm_{flux,play,dec}_fsm_gen.py` ->
  `mfm_*_fsm.{txt,png,svg}`; `assets/plots/mfm_real_histogram.png`

Run: `cd chromas && make YOSYS_DIR=.../yosys-prism chroma_mfm_flux.lst` (and
`_play`, `_dec`); in `test/`
`TESTCASE=test_mfm_flux MODULE=user_peripherals.prism.test make -f test_basic.mk SIM_BUILD=sim_build/mfm WAVES=0`
(`SIM_BUILD` must be a make variable: the makefile assigns it, the
environment is ignored).  `MFM_DBG=1` runs a short ID + data field through
the decoder and logs bytes and state trail; `MFM_LOOP_SHORT=1` skips the
real-disk half of the loopback.

## 1. The medium in two paragraphs

An IBM-format MFM track is a byte stream clocked at 500 kb/s (3.5" HD,
2 us per data bit, 1.44 MB) or 250 kb/s (DD, 4 us; 720 KB PC, Atari ST,
Amiga uses the same coding with its own sector layout).  Each data bit
occupies one cell of two half-cell slots: a clock slot then a data slot;
the clock slot is 1 only between two 0 data bits.  So a flux transition
(a raw 1) is followed by 1, 2 or 3 raw 0s: the only three intervals on
the disk are 2, 3 and 4 half cells = 1, 1.5 and 2 data cells = 2 / 3 /
4 us HD (120 / 180 / 240 clocks at 60 MHz), 4 / 6 / 8 us DD.  Call them
S / M / L.

A sector is: gap bytes 0x4E, 12 bytes 0x00 (sync), three A1 bytes
written with the clock between bits 5 and 4 missing (raw 0x4489: the
only place where a raw "1 0 0 0 1" sits on a clock slot, so it cannot
be mistaken for data), the address mark (0xFE = ID, 0xFB = data), the
fields (C H R N for an ID; 128 << N data bytes), a CRC-16 CCITT
(0x1021, preset 0xFFFF, over the A1s and everything after them, residue
0 after the two CRC bytes), gap, 12 x 0x00, A1 A1 A1, the data field,
gap 3, next sector.  INDEX is a low pulse once per revolution (200 ms
at 300 rpm).  The drive side is open collector: READ DATA a ~0.3 us low
pulse per flux transition, WRITE DATA the same the other way, WRITE
GATE low while writing.

## 2. The capture format and chroma_mfm_flux (5 states)

Pins: READ DATA on `ui_in[2]` (sampler, falling edge), INDEX on
`ui_in[3]` (level, read by the FSM).  No outputs.

One byte per flux transition: `byte = floor(T / 2) - 1` for T clocks since
the previous one (units of 33.3 ns), 255 for 8.5 us or more (a gap with no
flux).  HD intervals read 59 / 89 / 119, DD 119 / 179 / 239.  Two marker
bytes: 0x00 when INDEX fell, 0x01 when it rose (intervals are never below
28, so 0 and 1 are free).  The bytes go into the RX FIFO: the flop FIFO,
the 2048-byte SRAM FIFO (CFG0[31]) or on to PSRAM through the RX DMA for a
whole revolution (80k bytes HD, 45k DD; the DMA ring in PSRAM B is the
only place that holds a revolution).  A Python decoder (or firmware) turns
the bytes into MFM bits; `mfm_model.decode_capture` does it.

Datapath: count1 counts up and wraps at PRELOAD = 1 (count1_term = a tick
every 2 clocks); the CRC register in counter mode (CFG3[10]) counts the
ticks while crc_ok (count >= CRC_EXPECTED = 255) is 0.  The sampler's
"edge pending" flag (CFG2 slot 17 = code 15) jumps WAIT to EXP, which
exports the count's low byte into comm (OUT_LOAD_CRC + OUT_CRC_UPDATE, the
counter-mode export), consumes the flag (OUT_LATCH) and clears count1 so
the tick phase restarts at the edge; PUSH pushes comm and clears the count
(OUT_CRC_CLEAR).  Hence floor(T / 2) - 1 exactly, no tick-phase jitter.
count3 with limit 1 is a one-bit flag holding the INDEX level last
recorded: `index ^ (count3 >= 1)` also enters EXP, which finds no flux
pending and goes to MARK (comm <= K0 = 0 or K1 = 1 by OUT_COMM_LOAD with
COMM_LOAD_K, count3 clear or + 1) and MPUSH.

Resources: count1, count3, the CRC unit (counter mode), the sampler, one
CFG2 slot, comm, the FIFO.  Outputs used: 3, 4, 5, 6, 7, 11, 12, 13, 16,
17, 18.  Host set-up: CFG3 = CNT_EN | SMP_EN | SMP_SRC(2) | SMP_FALL; CFG2
= 15 << 4; PRELOAD = 1; CRC_EXPECTED = 255; CONST K1 = 1, K0 = 0;
COUNT3 = 0, LIMIT3 = 1.

Known imprecision: the interval that straddles an INDEX marker loses the
ticks of the EXP / MARK / MPUSH clocks (the count only runs in WAIT), up
to 2 units = 67 ns; the test tolerates exactly that on the two bytes next
to a marker (measured: 1-2 units short on 4 of 3683 bytes).  The first
two bytes after enable are a marker (the flag starts at 0, INDEX idles
high) and the time since enable; the host drops them.

Lesson (cost me one run): count3 clear is output 3 alone; output 3 with
output 11 loads the limit from comm, which also clears count3 but leaves
a garbage limit (count3 >= 0 is always true, so the flag stuck).

## 3. chroma_mfm_play (10 states)

Pins: WRITE DATA pull-low on `uo_out[1]` (pin_out[0] = 1 pulls the line
low), WRITE GATE pull-low on `uo_out[2]`, INDEX on `ui_in[3]` (sampler,
falling edge).  Host: a toggle of host_in[0] arms it; the stream starts at
the next INDEX fall, or at once when host_in[1] is set (a sector write, or
the loopback).

Timer 2 (PRELOAD2 = 1 | T2_RELOAD | T2_STATE(PULSE)) ticks every second
clock, restarted on entry into PULSE; count1 is loaded from comm as a pulse
starts (CFG0[4], count1 <= comm, the 2026-12-23 counter path) and counts
down one per tick in PULSE / WAIT; count1 == 0 starts the next pulse.
count2 times the pulse (COMPARE = 16: WRITE DATA low 18 clocks = 300 ns;
COMPARE even so the POP clock never falls on a tick).  The FIFO is read
one byte ahead (comm holds the interval after the one count1 counts), so
POP finding the FIFO empty still plays the interval in flight (WAITL /
PULSEL) before the gate drops; DONE interrupts.  The stream starts with a
pulse (LOAD0 -> PULSE): byte k is the gap between pulses k and k + 1, as
the capture recorded it, N bytes -> N + 1 pulses.

Measured pulse-to-pulse = 2 m + 2 clocks for every byte m, exactly (1237 /
1237 and 3609 / 3609 intervals, error 0).  Two corrections were needed to
get there: the registered inputs cost two clocks per interval (count1_term
is seen a clock after count1 reaches 0, and the state changes a clock
later), taken back by one extra count1 decrement in POP (every interval
visits POP once, never on a tick clock); and the first interval was two
clocks short when WAIT was entered from LOAD0 with the free-running tick
phase, cured by starting with a pulse so every interval begins in PULSE
with the timer restarted.

Feeding it: a sector of HD flux is ~3700 bytes at 156 clocks a byte on
average (DD ~270-310); the bench's host moves a byte per 124 clocks
(measured), so a 2048-byte SRAM FIFO pre-filled and topped up by its
room keeps up at either rate (the real-disk loopback: 2000 bytes
pre-filled, then up to 64 bytes per FIFO_STATUS read while 32+ bytes of
room remain).  Lesson from the first run: topping up without looking at
the room overflowed the FIFO (the host is faster than the drive), the
dropped bytes misaligned the stream from byte ~2095 and it ended 857
bytes early.  On silicon the TX DMA from PSRAM does the feeding.  A real
write also needs the drive's write precompensation (not done) and the
gate to open in a gap (the INDEX start does that for a track write).

## 4. chroma_mfm_dec (16 states, 500 kb/s)

Pins: READ DATA on `ui_in[2]` (sampler, falling edge).  Host: COMPARE =
150, PRELOAD = 210 (the S / M and M / L boundaries at 1.25 and 1.75 cells,
30 clocks of margin to the nominal intervals), CONST K0 = 0x28, K2 = 2, K3
= 8, CRC_POLY = 0x1021, CRC_EXPECTED = 0, CFG2 slot 17 = 15, CFG3 sampler
input 2 falling; the hunt starts at enable (state 0), a re-arm is a
debugger state load of 0 or disable / enable.  States: H0 H1 H2, P1-P4,
H3, WD, WC, ED, ED0, ED0P, EC, EC0, EC0P = 16.

Classification: every flux resets two timers; count2 counts up and
`count2 >= COMPARE` says "at least T1" (M or L), count1 counts down from
PRELOAD and sticks at 0 so `count1_term` says "at least T2" (L).  The CRC
unit is thereby free for the CRC.  count2 and COMPARE are 8 bits, so the DD
boundaries (300 / 420 clocks) do not fit: this decoder is HD only (DD disks
go through the capture chroma and a software decode, which is what the
tests do for the two DD disks).

Sync: the hunter H0 / H1 / H2 looks for the interval sequence L M L, which
only a mark's missing clock produces (L at a clock slot is illegal MFM; at
the second L the raw 1 is the A1's bit 12, a clock slot).  There H2
presets the CRC (OUT_CRC_CLEAR with CRC_INIT_ONES -> 0xFFFF), loads comm
with the six data bits already passed (K0 = 0x28 = 1 0 1 0 0 0) and P1-P4
feed those six bits to the CRC (cond_out[0] through SHIFT_IN_COND, CRC
over the shifter input bit; P4 loops on count3 to limit K2 = 2 for the
three zeros and reloads limit 2 so the A1's last two bits complete the
byte).  Hardware CRC preset is only 0xFFFF or 0, hence the prefix states
(an RTL wish below).  H3 then wants the fourth interval: an A1 continues
with M (raw 15 = 1), the C2 index mark run (C2 C2, C2 FC: raw 0x5224) also
reads L M L but continues with S, so H3 emits bit 13 and hands over on M
and sends the hunter back on S.  Found the hard way: the first real-disk
run synced on the track's index mark (gap4a, 12 x 00, C2 C2 C2 FC, gap1)
with the wrong phase and decoded 1297 bytes of garbage with no sector;
the generated tracks have no index mark.

Engine: the FSM carries the phase of the next raw 1 in its state (WD: a
data bit, WC: a clock bit) and emits only data bits into the shifter and
the CRC, one per raw slot:

    D,S: 1 (stay D)     D,M: 1 0 (then C)     D,L: 1 0 (stay D)
    C,S: 0 (stay C)     C,M: 0 (then D)       C,L: 0 0 (stay C)

An M flips the phase, S and L keep it.  C,L is only ever an A1's missing
clock (a 0 clock between two 0 data bits is illegal MFM), so the following
A1 marks of a run decode as plain 0xA1 bytes through EC -> EC0 and one hunt
serves ID and data fields written in one pass.  count3 counts the bits to
the limit (K3 = 8); at the limit a W state pushes comm (push_src = comm)
and reloads the limit, which clears count3.  When the byte ends with the
first bit of an interval carrying two (D,M / D,L / C,L) the second bit
would move the shifter before W could push: ED0 / EC0 push first and ED0P
/ EC0P emit the second bit a clock later.  That costs two states because a
state has two jump targets plus INC: ED0's three-way branch compiled as a
"(partial)" state whose else leg is the INC fall-through into ED0P.  (My
first attempt, a self-loop on ED0 for the push, made the compiler split
the state itself and duplicate the else outputs: the shift happened
twice.  Keep a state at two jump targets.)

crc_ok (FLAGS bit 10, input 22, and the DMA's crc_ok) is 1 at the push of
the second CRC byte of a good field (checked at the push clock and one
clock later: both 1 for the ID and the data field).  The compiler trap of
the day: a `cond_out[0] = 0` written explicitly in a 3-input leg (H3)
fails with "State condition requires too many inputs" (cond outputs are
LUT2s on two of the muxes); leave the default.  The CRC runs on
through the gap, so the host reads crc_ok at the push (or an RX DMA
frame-end records it).

Per field re-arm: the CRC is preset once per hunt, so for the data field's
CRC the host re-arms the hunter in the gap after the ID field (22 + 12
bytes = 32k clocks HD), exactly as an FDC's READ ID / READ DATA commands
re-sync per field: the test does it with the debugger (write DBG_CTRL
HALT, then HALT | NEW_SI(0), then 0: three bus writes, ~400 clocks; the
new-SI write must follow a halt that is already active, the two in one
write did not take).  Disable / enable would do the same.  Without the
re-arm the bytes still come out right (the engine never loses the phase
in a well-formed track), only crc_ok for the second field is meaningless.

Resources: count1, count2, count3, the CRC unit (CRC-16), the shifter
(comm, MSB first, cond_out[0] as the input), the sampler, one CFG2 slot,
the FIFO.  Outputs used: 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 16, 18, 20.

Robustness measured: a generated sector at -2 % speed with 50 ns rms
jitter decodes; the real HD disk's intervals sit at 117.9 / 183.2 / 242.6
clocks with FWHM 6-7 clocks (section 6): 30 clocks of threshold margin
is plenty for a good drive, no PLL needed at this rate.  A real FDC tracks
speed with a PLL; the fixed thresholds are host-settable, so firmware can
re-centre them from the capture histogram.

## 5. The model (mfm_model.py)

`ibm_track_slice` builds one sector's bytes with the A1 marks noted;
`mfm_encode` makes the raw bits (0x4489 for marked A1s); `raw_to_intervals`
/ `intervals_to_clocks(cell, speed, jitter)` give flux intervals in clocks
with a speed error and Gaussian jitter (cumulative rounding, no drift);
`capture_bytes` is the chroma's format; `decode_intervals` + `parse_stream`
is the software decoder (thresholds at 1.25 / 1.75 cells, A1 search on the
raw stream, records with CRC check); `histogram` the three peaks (centre,
FWHM, share).  Real flux: `kryoflux_track` (stream codes Flux1/2/3, Ovl16,
OOB index and KFInfo sck) and `scp_track_block` (one SCP "TRK" block cut out
of an image, 16-bit BE ticks, 0 = +65536) to ticks + index positions;
`flux_to_clocks` to 60 MHz clocks; `index_slice`, `flux_count_to_sector_end`,
`sector_cut` to cut the bench's slices.  `python3 -I mfm_model.py kryoflux
<raw>` / `scp <trk> <header>` prints a track's summary.

Model self-check: generated HD / DD sectors at +-2 % and up to 6 clocks of
jitter round-trip through capture bytes and the decoder with both CRCs ok.

## 6. Real disks

Downloaded from archive.org into `test/mfm_flux/` (each dir has a README
with URL and licence note; parsed as data only):

| dir | disk | format | sample clock | track 0 side 0 |
|---|---|---|---|---|
| `pc_wolf3d_hd_kryoflux` | Wolfenstein 3D v1.1 shareware, PC 1.44 MB | KryoFlux stream (Greaseweazle 1.22) | 24.027 MHz | 79280 flux / rev, 18 sectors |
| `atarist_barbarian_scp` | Barbarian (Kixx), Atari ST DD | SCP (Greaseweazle 0.11), header + 2 track blocks cut by HTTP range | 40 MHz | 44616 flux / rev, 9 sectors |
| `pc_outrun_dd_kryoflux` | OutRun (Sega), PC 720 KB | KryoFlux stream (Greaseweazle 1.23) | 24.027 MHz | 42969 flux / rev, 9 sectors |

Interval histograms of revolution 1 (clocks at 60 MHz; centre / FWHM /
share of flux), `assets/plots/mfm_real_histogram.png`:

| disk | 1.0 cell | 1.5 cells | 2.0 cells |
|---|---|---|---|
| HD Wolf3D | 117.9 / 6.5 / 56.3 % | 182.7 / 6.7 / 35.2 % | 242.4 / 8.1 / 8.5 % |
| DD Barbarian | 241.4 / 8.2 / 79.2 % | 356.1 / 11.6 / 18.3 % | 471.5 / 15.0 / 2.5 % |
| DD OutRun | 239.8 / 16.8 / 72.3 % | 358.4 / 27.6 / 22.2 % | 476.6 / 30.6 / 5.3 % |

Notes: the HD disk runs 1.8 % fast (117.9 instead of 120) and its long
intervals are stretched (242.4: peak shift); the DD disks show the classic
peak-shift pattern too (S long, L short).  Barbarian's track 0 is 79 % S
intervals (a 4E/00-heavy track with little data).  The OutRun stream has
a comb in its histogram (the 24.027 MHz samples land on alternate 60 MHz
clocks) and a floor of ~10 flux per bin everywhere between the peaks: weak
or noisy bits on an old disk; its sector 0 (of 10 found) has a bad CRC in
both decoders.  FWHM 6-8 clocks (100-130 ns) on the good HD disk, 17-31
(280-510 ns) on the worst DD one, against windows of 60 / 120 clocks.

Cross-check against greaseweazle's decoder (source checkout, pure-python
`IBMTrack(Mode.MFM).decode_flux`, `scripts/gw_compare.py` in the
scratchpad): HD 18 / 18 sectors byte-identical, Barbarian 9 / 9, OutRun
9 / 10 identical and the tenth bad in both (gw reports crc 29498 for it).

## 7. Test results (Icarus, ~4300 clocks per second of wall time)

- `test_mfm_flux` PASS (137 s): a generated HD sector (606 track bytes,
  3683 flux, 9.69 ms) with INDEX before the first flux and at flux 100:
  3683 interval bytes bit-exact against `capture_bytes` except 4 next to
  the markers (1-2 units short), markers in place, decoded ID + data CRC
  ok; the SRAM FIFO holds the first 2048 bytes and the host read matches
  the pushes; a DD ID field at +2 % with 67 ns rms jitter: 228 bytes
  bit-exact, a 700-clock gap saturates to 255.
- `test_mfm_real` PASS (504 s): HD index to the end of sector 2 (8919
  flux, 22.42 ms): all bytes bit-exact, sectors 1 and 2 ID + data CRC ok,
  data identical to the Python decode of the source flux; DD Atari index
  to the end of sector 1 (3787 flux, 19.47 ms): bit-exact, CRCs ok.
- `test_mfm_dec` PASS (437 s): a generated HD sector -> 528 bytes (A1 A1
  A1 FE C H R N CRC CRC, re-arm, A1 A1 A1 FB 512 bytes CRC CRC, re-arm),
  ID fields right, both CRCs ok in software and crc_ok = 1 in hardware at
  both CRC pushes; the same at -2 % with jitter; the real HD disk index to
  the end of sector 2 past its C2 index mark: both sectors' ID and data
  CRCs ok in hardware (section 9).
- `test_mfm_loop`: shard 1 plays, the wire (`ui_in[2] = !uo_out[1]` each
  clock) feeds shard 0: a generated HD N0 sector (198 track bytes, 1237
  interval bytes, FIFO B pre-filled at 124 clocks a push) reproduced
  bit-exact with pulse timing error 0 (1238 pulses) and decoded with CRCs
  ok; a sector cut from the real DD disk (3609 flux, 18.5 ms, 2000 bytes
  pre-filled and the rest pushed by the FIFO's room while it plays): see
  section 9.

Pushes are checked white-box (`SH[s].fifo_op`, `push_src`, `crc_ok`
sampled at the falling edge): a bus access costs ~124 clocks and a byte
arrives every 120-480, so the host could not keep a flop FIFO drained in
the bench while also running the test; on silicon the SRAM FIFO and the
RX DMA take the stream.

## 8. Not implemented / RTL wishes

Not implemented: write precompensation; a PLL (fixed host thresholds
instead); DD-rate hardware decoding (count2 width); C2 index marks (the
decoder treats them as unknown bytes after a hunt only); FM / M2FM /
Amiga sector layout (the capture chroma is format-agnostic, the decoder
is IBM MFM); real-time RX DMA of a whole revolution in the bench (the
model and chroma support it, no test); formatting a track (the player can,
given the byte stream from the host).

RTL wishes, in order of value:

1. A host-programmable CRC preset value (CRC_INIT register, or preset from
   comm / a K constant on OUT_CRC_CLEAR): removes P1-P4 and the K0 trick,
   and lets the engine re-preset at every A1 (C,L) so a hunt covers every
   field with a valid crc_ok, no per-field re-arm.
2. A 2-clock prescale on count2 (or a 9-bit COMPARE): the decoder at
   250 kb/s with the same table.
3. The sampler's pending flag as a counter (two edges before the FSM
   reads them are lost today): the capture chroma's MARK path would then
   be free of its tick loss, and dense bursts safer.
4. "Count in every state" for the counter mode (a CFG bit making
   OUT_CRC_UPDATE implicit on the tick): the capture's marker-adjacent
   loss goes away and WAIT's leg is free.
5. A FIFO-level or crc_ok-change interrupt usable from a chroma without
   an output bit (the decoder has none spare for IRQ; the host polls or
   uses the DMA frame end).

## 9. PASS lines (Icarus 13, cocotb 1.9.2, SIM_BUILD=sim_build/mfm WAVES=0)

- `test_mfm_flux` PASS, 11.19 ms sim, 137 s wall.
- `test_mfm_real` PASS, 41.01 ms sim, 504 s wall: HD 8919 / 8919 bytes
  bit-exact, sectors 1-2 CRC ok; DD 3787 / 3787 bit-exact, sector 1 CRC
  ok; peaks HD 117.9 / 183.2 / 242.6 clocks (FWHM 6.3 / 7.0 / 7.4), DD
  Atari 243.4 / 356.7 / 468.9 (11.1 / 8.5 / 6.7) over the slices.
- `test_mfm_dec` PASS, 40.83 ms sim, 437 s wall: generated HD sector ->
  528 bytes (2 re-arms), ID C1 H1 R9 + 512 bytes, software CRCs ok,
  hardware crc_ok 1/1 at both CRC pushes; the same at -2 % with 50 ns rms
  jitter (ID R10); real HD disk index to the end of sector 2 (8919 flux,
  22.42 ms) -> 1056 bytes, 4 re-arms: ID R1 crc ca6f hw 1, DATA 12cb hw 1,
  ID R2 9f3c hw 1, DATA e6f9 hw 1, bytes identical to the Python decode.
- `test_mfm_loop` PASS, 28.04 ms sim, 390 s wall: generated HD N0 sector
  1237 / 1237 intervals bit-exact, pulse timing error 0 (1238 pulses),
  ID C2 H0 R7 + 128 bytes CRC ok; real DD sector cut 3609 / 3609
  bit-exact, timing error 0 (3610 pulses, 1111116 clocks), ID C0 H0 R1 +
  512 bytes CRC ok, data identical to the Python decode of the source flux.
