# ADPCM decoder and sigma-delta DAC chromas on the Arty board (2026-12-23/24)

Running notes of the board session (branch `cnt-paths`, the counter paths
RTL).  Raw material, kept up to date as the session goes; the numbers are
in section 5, the things that did not work in section 6, the measurement
method (and why it is not the bit-exact one first planned) in section 4a.

## 1. What runs where

- **Board**: Digilent Arty A7-35T with the PRISM test board's three Pmods
  (JA = uo_out, JB = uio with the Tiny Tapeout QSPI Pmod: W25Q128 flash +
  two 8 MB PSRAMs, JC = ui_in); JTAG `/dev/cu.usbserial-210319A288760`,
  USB-UART `/dev/cu.usbserial-210319A288761` (opening it resets the
  board).  Ethernet host port 192.168.1.200 UDP 14500
  (`fpga/arty_a7/prism_eth.py`).
- **Bitstream**: `fpga/arty_a7/build/prism_arty_cnt60.bit`, the counter
  paths RTL at 60 MHz built on andromeda2 (`build_cnt60/`), loaded with
  `make -C fpga/arty_a7 fpga BIT=build/prism_arty_cnt60.bit` (OpenOCD,
  volatile).  WNS: see section 5.
- **Pins**: the PDM stream on `uo_out[7]` (Pmod JA pin 10): the Tiny
  Tapeout audio Pmod takes its input from uo[7] and the Saleae's channel
  0 is on the same line.  `uo_out[0]` console UART, `uo_out[6]` debug UART
  (4 Mbaud), untouched.
- **Chromas**: `chromas/chroma_adpcm.v` (30 states, IMA decoder on the
  counter paths) and `chromas/chroma_sddac2.v` (5 states, first-order
  sigma-delta modulator, acc8).  Both run **unfractured in shard 0, one
  after the other**: the decoder's 30 states do not fit a fractured
  16-state shard, and both chromas need the same CRC register (predictor /
  accumulator) and count1 (step / sample).  So the clip is decoded first
  into PSRAM A by the ADPCM chroma (the host pushes a nibble into FIFO B,
  waits for the sample interrupt, reads CRC, keeps the top byte) and then
  played from PSRAM by the DAC chroma.  The decoded bytes are the chroma's
  own output; a hash in the clip header (computed by the Python encoder
  from the bit-exact model) checks every sample on the board.
- **PINMUX override** for the DAC: the chroma's word is `0x001FFFE7`
  (cond_out[0] on uo_out[2]); the program writes `0x00F3FFFF` =
  `{uo_out[0]: 7, uo_out[7]: 4 = cond_out[0], uo_out[6..1]: 7}` and
  `set_gpio_func(7, 8)` (`prism_claim_pins(1 << 7)`), then
  `set_debug_sel(get_debug_sel() | 0x80)` because `uo_out[7]` is
  `gpio_out_sel[7] ? peri_out[7] : debug_signal` (project.v).  The
  decoder's word is all 7s (no pins).
- **Program**: `test/programs/adpcm_play/` (`main.c`, `Makefile`, the
  table `sine256.h`); `make` writes `test/adpcm_play.hex` (10.7 kB).  Modes
  from a control block in flash at `0xF0000` (`"PCTL"`, mode, clip address,
  seconds per tone, rate): 0 tones (1 kHz, 440 Hz, 100 Hz, each N s), 1 the
  clip in a loop (0.5 s of mid-scale between repeats), 2 tones then the
  clip, 3 decode only, 4 tones on uo_out[7] and uo_out[2] with register
  dumps (diagnostic).  Rate 8000 = the clip's / table's native rate, 48000
  = the 48 kS/s path of section 7.  Tones: a 256-entry sine table (128 +
  102 sin, 80 % of full scale) through a 32-bit phase accumulator (inc =
  f 2^32 / fs: 536870912, 236223201, 53687091 at 8 kS/s; 89478485,
  39370533, 8947849 at 48 kS/s).
- **Clips**: `test/programs/adpcm_play/clips/*.bin` from `make_clips.py`
  (the loudest 25 s window of each track by 1-s RMS, peak scaled to 80 %
  of full scale, IMA-encoded with `adpcm_model.encode`; header `"PADP"`,
  u32 rate, u32 samples, u32 hash, then two nibbles per byte, the earlier
  sample in the low nibble).  Hash = rotate-left-5-xor over the decoded
  samples as `pred + 32768`.
- **Flash layout**: program at 0, control block at 0xF0000, clips at
  0x100000 SpaceLove2 8 kS/s (25 s, 100016 B), 0x200000 ZZ Top "Sharp
  Dressed Man" 8 kS/s, 0x300000 the 1 kHz tone 8 kS/s (4 s), 0x400000
  SpaceLove2 16 kS/s (15 s), 0x500000 ZZ Top 16 kS/s (15 s).  PSRAM A:
  0x1100000 the decoded 8-bit samples, 0x1300000 the up-sampled 48 kS/s
  copy (1.2 M samples), 0x1500000 the n / 6 table.
- **Host-side scripts**: `board_run.py` (opens the UART, writes clips and
  the control block, flashes the program, restarts, prints the debug UART,
  starts a Saleae capture - digital 500 MS/s or `--analog` 50 MS/s - on
  each `CAPTURE <tag>` line), `pdm_analyse.py` (Saleae binary export ->
  metrics, WAV, plots; three modes, section 4a), `plot_images.py` (the 8
  vs 48 kS/s comparison figure).

## 2. Commands

```
cd test/programs/adpcm_play && make                      # test/adpcm_play.hex
PY=/private/tmp/claude-503/s/224012637941/scratchpad/sdplotenv/bin/python   # numpy/scipy/matplotlib/pyserial/logic2-automation
$PY make_clips.py /tmp/x/spacelove_8k.wav clips/spacelove_8k.bin --seconds 25
$PY make_clips.py --tone 1000 8000 4 clips/tone1k_8k.bin
# bitstream
make -C fpga/arty_a7 fpga BIT=build/prism_arty_cnt60.bit
python3 fpga/arty_a7/prism_eth.py read
# first time: clips + program; later runs: --no-flash (the control block is always rewritten)
$PY board_run.py --clip clips/spacelove_8k.bin 100000 --ctrl 3 100000 4 --seconds 20      # decode only
# tones, 6 s each, 3 s of each captured digitally at 500 MS/s (tags tone1000, tone440, tone100)
$PY board_run.py --no-flash --ctrl 0 100000 6 8000  --capture $C 3 --seconds 24
$PY board_run.py --no-flash --ctrl 0 100000 6 48000 --capture $C 3 --seconds 24           # tags tone1000_48k ...
$PY board_run.py --no-flash --ctrl 0 100000 5 48000 --capture $C 1.5 --tags tone1000_48k --analog --seconds 7
# the clip in a loop (leaves the board playing), 5 s captured (tag clip / clip_48k)
$PY board_run.py --no-flash --ctrl 1 100000 4 48000 --capture $C 5 --tags clip_48k --seconds 45
# analysis (B = the blog's assets/plots, W = test/programs/adpcm_play/captures)
$PY pdm_analyse.py $C/tone1000/digital_0.bin --tone 1000 --fs 8000 --seconds 2 --wav $W/board_tone1000_8k.wav --png $B/sd_board_tone1000_8k --title "..."
$PY pdm_analyse.py --analog $C/tone1000_48k_analog/analog_0.bin --tone 1000 --fs 48000 --wav ... --png ...
$PY plot_images.py $C/tone1000_analog/analog_0.bin $C/tone1000_48k_analog/analog_0.bin $B/sd_board_images_8k_vs_48k.png
```

## 3. Timeline

- 2026-12-24 ~03:05 the cnt60 bitstream build started on andromeda2.
- 2026-12-23 18:50 (local) program, clip builder and board driver written
  while the build runs; the clips encoded (SpaceLove2 excerpt 112-137 s,
  rms 0.253 FS, coder SNR 23.1 dB, final index 65; ZZ Top 96-121 s, rms
  0.152 FS, 21.5 dB; the 1 kHz tone at 80 %: 20.9 dB - IMA at 8 kS/s on a
  1 kHz tone of this level slews near its largest steps; 16 kS/s versions
  120-135 s / 113-128 s, 27.5 / 23.3 dB).
- 19:01 build_cnt60 done (WNS -3.817); 19:02 loaded, Ethernet answers;
  sdk_check 51/51; 19:03 DECODE PASS (section 5); 19:04-19:12 tones at 8
  kS/s heard by the user, the Saleae blind (section 6: the probe harness
  was not plugged in); 19:13 the 48 kS/s path added (section 7).
- 19:05 dry run on the OLD bitstream (prism_arty_h60, no counter paths):
  clips and control block written, program flashed, mode 3: the chroma
  loads (0 errors), the loop runs 200 000 samples in 3.5 s, the index
  ends at 65 as the encoder's (count2 is old RTL), every sample reads
  -32768 and the hash is 0 (no add path: CLEAR + UPDATE presets) -> DECODE
  FAIL as expected.  The flow itself works.
- Later in the evening: the harness plugged in; a 100 ms check capture
  toggles (5.2 M edges); tones captured at 8 and 48 kS/s (digital 3 s +
  analog 1.5 s each), the SpaceLove2 clip at both rates (digital 5 s +
  analog 3 s); the analysis rewritten for the real node (section 4a); the
  board left looping SpaceLove2 at 48 kS/s.

## 4. Host loop

Decode loop (`adpcm_decode` in main.c): push the nibble (byte store to
0x1A0), poll CTRL[31], read CRC, clear the interrupt, store the byte, hash:
**133-136 instructions = 1064-1088 clocks per sample** (rdcycle over
200 000 samples, the same on the old and the new bitstream).  Against the
7500-clock period of 8 kS/s that is 7.0x margin, 3.5x at 16 kS/s, so a
live loop that also feeds a DAC would fit at both rates.  The chroma
itself needs 15-24 clocks per sample (section 7 of chroma_adpcm_notes.md),
so the host is the bottleneck by 50x.  Decoding the 25 s clip takes 3.6 s.

DAC refill loop (`dac_play_buffer` / `dac_play_tone`): a pass reads
FIFO_STATUS, pushes 4 bytes when the count is <= 12 (byte stores: the
FIFO32 word store did not deliver on the board, section 6), polls CTRL and
DBG_STATUS for interrupts / the URUN state.  Measured with rdcycle (the
"wall instructions per sample" the program prints is the sample period:
937 at 8 kS/s, 156 at 48 kS/s, because the loop is throttled by the FIFO;
the margin is the pass count):

| run | passes / sample | min FIFO fill | irqs | underruns |
|---|---|---|---|---|
| tones 8 kS/s | 8.1 | 12 of 16 | 0 | 0 |
| tones 48 kS/s | 1.1 | 12 | 0 | 0 |
| SpaceLove2 up-sampled, 48 kS/s | 1.3 | 12 | 0 | 0 |

One push per 4 samples is needed, so at 48 kS/s the loop could push about
4.4 samples per sample time: **~4x margin at 48 kS/s** (the 32 kS/s
fallback was not needed).  The FIFO never dropped below 12 (the push
threshold) in any run.  Up-sampling 200 000 samples x6 by linear
interpolation takes 9.6 s (8 us per output sample, the n / 6 table lookup
and the PSRAM traffic).

Anything that prints during playback costs samples: a register dump on
the debug UART (~600 us) or a console status line at 115.2 kbaud (~3 ms,
longer than the 16-sample FIFO at 48 kS/s = 333 us) each gave one real
underrun per tone until the prints were moved before `dac_start`.

## 4a. Saleae and the measurement method

Logic Pro 16 (device CBBB03BBED599E0F): digital up to 500 MS/s with one
channel (125 MS/s with 16), 16 analog inputs at up to 50 MS/s (12 bit,
~5 MHz front end).  Logic 2 automation on port 10430 (`logic2-automation`
pip package).  Export: `export_raw_data_binary` - digital: 44-byte header
then float64 edge times; analog: 48-byte header then float32 volts;
needs an absolute directory, a relative one lands inside Logic2.app.  A
3 s digital capture of the PDM is 80-100 M edges = 650-770 MB, a 5 s clip
capture 1.9 GB; the raw files stay in the scratchpad
(`/private/tmp/claude-503/s/224012637941/scratchpad/captures/<tag>/`), the
WAVs and PNGs are the deliverables.

**The node is not a clean digital signal.**  The plan was to recover the
60 MHz bit stream exactly (every edge on the clock grid, a least-squares
line through the unwrapped edge indices; `pdm_analyse.py --exact`,
validated on a synthetic acc8 stream with a 37 ppm clock offset and 2 ns
edge quantisation: 23903 / 23903 samples exact, PDM mean error max 0.021
LSB, SINAD 63.0 dB).  On the board the edge-interval histogram of
uo_out[7] has its 1-clock peak smeared from 4 to 22 ns (peaks at 14-18
ns), the 2-clock lobe from 52 to 76 ns, and 3-14 % of all intervals are
shorter than 8 ns: the pin goes through the Arty's 200 ohm JA series
resistor into the test board, the audio Pmod's input and the probe, so the
node has a 15-20 ns time constant and a lone 1 (or 0) bit only grazes the
Saleae's threshold.  The comparator view is therefore pattern-dependent,
the unwrap fails (the first try reported a 60.400 MHz clock and a tone at
-39 dBFS) and the bit stream cannot be recovered from this node.  To get
the bit-exact capture, probe the FPGA pin before the series resistor or a
buffered copy.

What is measured instead (both are independent of the bit grid):

1. **Node duty cycle** (`pdm_analyse.py` default): the high time of the
   comparator view integrated exactly from the edge list into 25-clock
   bins (2.4 MS/s); spectrum, tone metrics, images, the WAV (butter 1st
   order 200 kHz like the Pmod + 4th order 20 kHz, to 48 kHz) and the
   per-sample-period duty (the sample phase found by maximising the
   staircase's step energy; the clock calibrated from the tone).  The
   per-period duty x 256 spans 15..245 for the 26..230 table (the slowed
   node expands the swing by ~13 %) and never sits on integers (rms 0.29
   LSB): it is the node's duty cycle, not the bit count.  Its THD figures
   are the thresholding's, not the DAC's.
2. **Analog** (`--analog`): the node's voltage at 50 MS/s through the
   Saleae's analog front end, which is linear in the PDM duty cycle; the
   same spectrum / metrics / WAV.  This is the trustworthy measurement of
   what the audio Pmod receives; the 1 kHz tone's noise floor agrees with
   the duty-cycle method within 1 dB.

## 5. Numbers

- **Bitstream** `build_cnt60` (AltSpreadLogic_medium, 60 MHz): exit 0, 0
  unrouted nets, **WNS -3.817 ns**, 979 failing endpoints (h60 was -2.739
  / 629), 19313 LUTs = 92.9 %, 26369 registers; worst path
  `gpio_out_func_sel_reg[1][2]` -> `SRAM[1] mem_reg/ENBWREN`.  Works at
  room temperature like the earlier -2 to -2.9 ns builds.
- **Smoke test** `sdk_check` (debug UART): `pass=51 fail=0`.
- **ADPCM decode on the board** (SpaceLove2 8 kS/s clip, 200 000
  nibbles, repeated on every clip run, 4 runs): chroma load errors 0,
  first samples 11 41 104 240 (= the encoder's), index after 65 (= the
  encoder's), **hash 258d5757 = expected: DECODE PASS, bit-exact over
  200 000 samples**, every run; 133-136 instructions per sample, 3.6 s.
- **Tones** (mode 0; the tone recovered, its level, SNR excluding
  harmonics and SINAD in 20 Hz-4 kHz, SINAD in 20 Hz-20 kHz, the
  zero-order-hold images relative to the tone).  "duty" = the digital
  node-duty method on 2 s, "analog" = the Saleae analog on 1.5 s:

| tone, rate | method | f recovered | SNR 4k | SINAD 4k | SINAD 20k | images |
|---|---|---|---|---|---|---|
| 1 kHz, 8 kS/s | duty | 999.995 Hz | 53.9 dB | 28.7 dB | 14.0 dB | 7 k -17.1, 9 k -19.3 dBc |
| 1 kHz, 8 kS/s | analog | 999.988 Hz | 53.9 dB | 33.8 dB | 13.9 dB | 7 k -17.0, 9 k -19.2 dBc |
| 1 kHz, 48 kS/s | duty | 999.995 Hz | 54.9 dB | 16.9 dB | 12.1 dB | (7 / 9 k = H7 / H9 of the thresholding) |
| 1 kHz, 48 kS/s | analog | 1000.004 Hz | 49.5 dB | 35.3 dB | 34.6 dB | 7 k -52.3, 9 k -61.8 dBc; 47 k -33.5 |
| 440 Hz, 8 kS/s | duty | 439.998 Hz | 16.8 dB | 12.8 dB | 11.3 dB | 7.56 k -24.9, 8.44 k -25.9 dBc |
| 440 Hz, 48 kS/s | duty | 439.998 Hz | 40.8 dB | 14.1 dB | 12.0 dB | 7.56 k -64.4, 8.44 k -54.4 dBc |
| 440 Hz, 48 kS/s | analog | 439.988 Hz | 50.1 dB | 34.9 dB | 34.4 dB | 7.56 k -84.3, 8.44 k -73.5 dBc; 47.56 k -40.8 |
| 100 Hz, 8 kS/s | duty | 100.000 Hz | 53.5 dB | 12.2 dB | 11.9 dB | 7.9 k -38.2, 8.1 k -38.4 dBc |
| 100 Hz, 48 kS/s | duty | 100.000 Hz | 53.8 dB | 11.9 dB | 11.9 dB | 7.9 k -54.4, 8.1 k -78.7 dBc |
| 100 Hz, 48 kS/s | analog | 100.004 Hz | 55.1 dB | 34.7 dB | 34.4 dB | 7.9 k -74.5, 8.1 k -81.0 dBc; 47.9 k -53.7 |

  Readings: (a) the 8 kS/s images measured on the board (-17.0 / -19.2 dBc
  for 1 kHz) are the sinc values of a zero-order hold (-16.9 / -19.1 dBc
  by calculation) - what the user heard; (b) at 48 kS/s they are 35-60 dB
  lower (the linear interpolator's sinc^2 plus the ear-deaf 47-49 kHz
  images at -34 dBc), and the 20 Hz-20 kHz SINAD goes from 14 to 35 dB;
  (c) the analog SINAD of ~35 dB at every tone and rate is set by a second
  harmonic at -34 dBc (H3 -53 to -57) that is also in the duty view: an
  even-order term of the node (the mean duty of a mid-scale signal reads
  0.525, not 0.500: the rising and falling slews through the series
  resistor differ) rather than of the modulator - the simulated PDM has no
  such harmonic; the Pmod's own RC sits on the same node, so a listener
  gets it too; (d) the noise floor, SNR 50-55 dB in 20 Hz-4 kHz excluding
  harmonics, matches the simulation's PDM raw SNR 56.0 dB
  (sd_dac_sine1k_spectrum) within a few dB; the simulation's 13.9 dB in
  20 Hz-20 kHz at 8 kS/s is reproduced exactly (13.9 / 14.0 dB on the
  board); the 230-240 kHz and 1-10 MHz shaped-noise figures of the
  simulation (-43.2 / -10.4 dBFS) are not comparable on this node (the
  analog front end rolls off at 5 MHz, the duty bins at 1.2 MHz); (e) the
  duty method's 440 Hz 8 kS/s SNR of 16.8 dB is an artefact of the
  thresholding on that pattern (13.5 % sub-8 ns intervals vs 2.9 % for
  the 1 kHz tone) - the analog of the same tone at 48 kS/s gives 50 dB.
- **Clock**: the tone frequencies give the Arty's 60 MHz at -4.5 ppm
  (59.99973 MHz, consistent across all six tone captures).
- **Clip** (SpaceLove2 112-137 s, decoded by the chroma, played in a loop):
  at 8 kS/s and at 48 kS/s (x6 linear interpolation), 0 interrupts, 0
  underruns, min FIFO fill 12 in every loop; WAVs below.  The 48 kS/s
  version is what the board plays now.
- **Deliverables**: WAVs in `test/programs/adpcm_play/captures/`
  (`board_tone{1000,440,100}_{8k,48k}.wav` from the duty method,
  `board_tone*_{8k,48k}_analog.wav`, `board_spacelove_{8k,48k}.wav`,
  `board_spacelove_{8k,48k}_analog.wav`; 2-3 s each at 48 kHz, normalised
  to -1 dBFS).  Plots in the blog's `assets/plots/`:
  `sd_board_<tag>_time.png` / `_spectrum.png` / `_edges.png` (duty method:
  the edge-interval histogram and 5 us of the comparator view) and
  `sd_board_<tag>_analog_time.png` / `_spectrum.png`, and the comparison
  **`sd_board_images_8k_vs_48k.png`** (the 1 kHz tone at both rates,
  analog, 0-20 kHz, image and harmonic levels annotated).

## 6. What did not work / caveats

- **The Saleae saw nothing at first**: 0 edges on channel 0 at 500 MS/s
  (3 captures), 0 edges on all 16 channels at 125 MS/s, analog channel 0
  reading -1..14 mV with the tone as mV-level pickup, while the user heard
  the tone through the audio Pmod on the same pin.  Reported after two
  tries, per the rule.  Cause (the user): the 8-pin probe harness was not
  plugged into the Logic unit.  With it in, the 100 ms check capture had
  5.2 M edges.
- **The node is RC-slowed** (section 4a): the bit-exact reconstruction
  that was validated in simulation does not apply to uo_out[7] as wired;
  the duty-cycle and analog methods replace it.  `pdm_analyse.py --exact`
  keeps the exact method for a clean node.
- **FIFO32 word pushes** (CFG3[11], four samples per 32-bit store): on the
  board at 48 kS/s the FIFO count stayed at 0, the DAC idled at K0 with
  count1 = 128 and nothing played, with the same program working with
  byte stores.  Not root-caused (the FIFO32 test passes in simulation; it
  may be the word store's address or ordering on this bitstream);
  `USE_FIFO32 0` in main.c, byte pushes throughout.
- The Ethernet bridge's status byte is not a probe for a fast pin: with the
  PDM toggling at up to 30 MHz on uo_out[7] (and on uo_out[2] in the
  diagnostic mode 4) `prism_eth.py read` returned `uo_out 41` on every one
  of 46 reads; the bridge reports a debounced / event view, not a live
  sample.
- The first "underruns 1" per tone was the idle URUN state before the
  first sample (the counter now ignores URUN until RUN has been seen); the
  next one per tone was the UART printing during playback (section 4).
- `export_raw_data_binary` with a relative directory writes into
  /Applications/Logic2.app/Contents/MacOS/<dir> (the app's cwd).
- The ADPCM chroma (30 states) and the DAC chroma cannot run at the same
  time: fractured shards have 16 states each and both chromas use the CRC
  register and count1.  Staged through PSRAM instead (section 1).
- In the duty method, for a 1 kHz tone the 7 / 9 kHz images coincide with
  the 7th / 9th harmonics of the thresholding nonlinearity, so its 48 kS/s
  "image" numbers for that tone mean nothing; the 440 / 100 Hz tones (and
  the analog captures) separate them.

## 7. The 48 kS/s path (added after the first listening test)

At 8 kS/s the DAC reproduces the staircase, and the staircase's images
(for a 1 kHz tone at 7 and 9 kHz, only sinc-attenuated: 17-19 dB down,
measured -17.0 / -19.2 dBc on the board) go straight through the Pmod's
200 kHz filter to the speaker.  The fix is oversampling in the host: the
control block got a `rate` word (8000 keeps the original path, 48000 =
PRELOAD2 1249):

- **Tones**: the same 256-entry table stepped at 48 kS/s (inc = f 2^32 /
  48000: 89478485, 39370533, 8947849), four byte stores per refill.
- **Clips**: after the chroma's decode into PSRAM_BUF (8-bit, the chroma's
  own output), `upsample()` writes PSRAM_BUF48 = linear interpolation by
  U = 48000 / clip rate (6 for the 8 kS/s clips, 3 for the 16 kS/s ones),
  exact floor division through a 1276-entry n / 6 table built at start
  (rv32e has no divider), padded to a multiple of 4.  1 199 996 samples
  for the 25 s clip, 9.6 s to build.
- **Host margin**: 1.1-1.3 loop passes per sample against one push per
  four samples, min FIFO fill 12, no underruns (section 4): ~4x; the 32
  kS/s fallback was not needed.
- **Result** (section 5, `sd_board_images_8k_vs_48k.png`): the 1 kHz
  tone's images at 7 / 9 kHz go from -17.0 / -19.2 dBc to -52.3 / -61.8
  dBc; for 440 Hz from -24.9 / -25.9 to -84 / -74 dBc; the 20 Hz-20 kHz
  SINAD from 14 to 35 dB.  The 48 kS/s staircase's own images sit at 47-49
  kHz at -34 dBc, above the ear and inside the Pmod's filter's reach.
- The board was left in mode 1 / rate 48000: "PLAYING SpaceLove2 in a loop
  (decoded by chroma_adpcm, up-sampled to 48 kS/s, chroma_sddac2 PDM on
  uo_out[7])", 25 s of music + 0.5 s of silence per loop, confirmed
  afterwards by a 200 ms Saleae look (10.9 M edges, the per-ms duty
  swinging 0.16-0.88).

## 8. The noise question: codec rate, requantisation, interpolation (2026-12-23 evening)

The user hears more noise on the 48 kS/s SpaceLove2 loop than on the
previous design (ttgf26e-um-pettit-adpcm: its own 4-bit uADPCM at 31250 Hz,
decoded to a 16-bit predictor, 1 MHz PWM with 5-bit duty and first-order
sigma-delta from the full 16 bits; audio2ua.py autoboost + look-ahead
limiter before encoding).  Taken apart:

**Offline, same excerpt (112-130 s), peak scaled to 0.8 FS, `codec_cmp.py`
in the scratchpad** (IMA = adpcm_model = the chroma; uADPCM = their
tools/uadpcm.py reference coder; SNR against the coder's own band-limited
input, and against the 48 kHz source; the quietest 200 ms of the excerpt
is 1.90-2.10 s at -18.1 dBFS):

| codec | SNR vs its input | vs the 48 kHz source | error in the quiet 200 ms |
|---|---|---|---|
| IMA 8 kHz | 23.6 dB | 20.4 dB | -41.6 dBFS |
| IMA 16 kHz | 28.5 dB | 28.2 dB | -49.3 dBFS |
| IMA 32 kHz | 35.5 dB | 35.6 dB | -56.7 dBFS |
| IMA 48 kHz | 39.9 dB | 39.9 dB | -60.7 dBFS |
| uADPCM 31250 Hz | 35.6 dB | 35.7 dB | -56.4 dBFS |

So the codec is not the difference (uADPCM at 31250 = IMA at 32 kHz within
0.1 dB); the sample rate is: IMA at 8 kHz has 12 dB more granular noise
than at 32 kHz and 15 dB more in the quiet passage, and it is the noise
the user hears (the board's old 48 kS/s loop measures 23.8 dB against the
source, section 8b: the codec's 23.6 dB, nothing else is visible).
Their audio2ua.py on the same excerpt (venv, runs here): `--autoboost
--limit` = +4.6 dB boost, the limiter touching 89.7 % of the samples (max
3.9 dB), rms -8.7 dBFS and SNR 35.8 dB; plain (gain 0.9) rms -10.9 dBFS,
35.6 dB; make_clips.py's peak -> 0.8 FS gives rms -11.9 dBFS: their chain
plays 1-3 dB louder, the codec SNR is the same.

### 8a. The DAC path's own contributions (model, `quant.py` / `quant2.py` in the scratchpad)

The same excerpt through each candidate staging path, against the
band-limited ideal (the 16-bit decoded 8 kHz clip up-sampled by
resample_poly), at 48 kS/s: the 4-12 kHz / 0-4 kHz band ratio (the
interpolation images; the capture of the old path measures exactly the
model's -33.4 dB) and the SNR of the path's own error:

| path (8 kHz clip to 48 kS/s, 8-bit out) | 4-12k / 0-4k | 12-20k / 0-4k | SNR 0-4 kHz | SNR 0-20 kHz |
|---|---|---|---|---|
| old: truncate to 8 bit at 8 kHz, linear x6 | -33.4 dB | -40.5 dB | 41.1 dB | 40.3 dB |
| cubic (Catmull-Rom) x6 on 16 bit, round | -35.3 | -42.8 | 51.3 | 47.7 |
| cubic, 1st-order shaped | -35.3 | -38.1 | 51.8 | 47.1 |
| windowed sinc 8 taps, round | -40.9 | -42.7 | 53.2 | 50.5 |
| windowed sinc 16 taps, round | -42.5 | -42.5 | 55.8 | 51.6 |
| windowed sinc 16 taps, 1st-order shaped | -42.3 | -38.0 | 57.2 | 50.3 |
| ideal 16-bit | -45.8 | -65.1 | - | - |

Cubic buys 2 dB of images; the 16-tap Kaiser(6) windowed sinc (cutoff
0.92 Nyquist) 9 dB, within 3 dB of the ideal (the remaining 4-12 kHz
energy is the 8-bit floor).  First-order noise shaping of the 16 -> 8 bit
rounding gains only ~1.4 dB in 0-4 kHz (at 48 kS/s only a sixth of the
flat quantisation noise is in band to begin with) and costs 4.5 dB of
hiss in 12-20 kHz; TPDF dither adds 2-5 dB of noise everywhere.  The
8-bit DAC input (acc8) is a floor of about 51-56 dB for this material
(rms -11.9 dBFS), which the codec at 8 kHz (23.6 dB) is 30 dB below:
the codec rate dominates, not the staging.

Implemented in main.c (the control block's `dsp` word, bit 0 sinc, bit 1
shaping, bit 2 dither; `gen_interp.py` writes `interp.h`, the 6- and
3-phase polyphase weights as literal constants, 16 taps, sums 1024, gcc
turns most constant multiplies into shift-adds, ten of the 144 become
`__mulsi3` calls): the decoder now keeps the 16-bit predictor in PSRAM
(`PSRAM_BUF16`, padded) and `quant8()` does the requantisation for both
the up-sampled and the native-rate paths.  The sinc up-sampler runs
from a 16-sample window in RAM; its run time on the board is in 8b.

### 8b. Board: the sample rate comparison (same excerpt, Saleae analog, 3 s each, `ab_clip.py`)

Against the 48 kHz source after alignment and a 2nd-order fit (gain,
offset and the node's H2 removed; the order-1 numbers, with H2 left in,
are about 5 dB lower for the 32 / 48 kHz runs and 1 dB for the 8 kHz
ones); the quiet window is the source's quietest 200 ms in the captured
span (level -16.3 dBFS):

| clip, playback | decode | SNR vs source 0-4k | 0-8k | 0-20k | residual in the quiet 200 ms | 4-12k / 0-4k |
|---|---|---|---|---|---|---|
| IMA 8 kHz, native 8 kS/s, truncated | PASS | 25.1 dB | 20.5 | 18.4 | -33.6 dBFS | -20.3 dB |
| IMA 8 kHz, linear x6 to 48 kS/s, truncated (the loop the user heard) | PASS | 24.5 | 23.7 | 23.6 | -38.0 dBFS | -33.4 dB |
| IMA 32 kHz, native 32 kS/s (PRELOAD2 1874), shaped 8-bit | PASS (hash b10d0874) | 35.0 | 34.1 | 32.2 | -46.3 dBFS | -32.2 dB |
| IMA 48 kHz, native 48 kS/s (PRELOAD2 1249), shaped 8-bit | PASS (hash b4dcae0e) | 35.4 | 34.9 | 33.4 | -47.7 dBFS | -32.8 dB |
| IMA 16 kHz, sinc x3 to 48 kS/s, shaped | PASS (hash dc1386ad) | 32.0 | 30.6 | 30.0 | -44.8 dBFS | -31.8 dB |
| IMA 8 kHz, sinc x6 to 48 kS/s, rounded | PASS | 25.0 | 24.4 | 24.3 | -39.1 dBFS | -41.6 dB |
| IMA 8 kHz, sinc x6, 1st-order shaped | PASS | 25.1 | 24.6 | 24.4 | -39.0 dBFS | -41.5 dB |
| IMA 8 kHz, sinc x6, shaped + TPDF dither | PASS | 25.3 | 24.7 | 24.4 | -39.5 dBFS | -39.2 dB |

Readings:

- The three 8 kHz staging variants are within 0.3 dB of each other and of
  the old linear path in every band: the IMA codec at 8 kHz (23.6 dB) is
  what the user heard; the sinc up-sampler removes the interpolation
  images (4-12 kHz / 0-4 kHz from -33.4 to -41.6 dB, the model said -42.5)
  but that is not where the audible noise was.  Noise shaping and dither
  change nothing measurable here (the model said 1.4 dB in band at the
  8-bit floor, invisible under the codec); dither adds 3 dB in 12-20 kHz.
- The sample rate is the lever: 32 kHz native 35.0 / 32.2 dB and 48 kHz
  native 35.4 / 33.4 dB (0-4 kHz / 0-20 kHz) against the source, and the
  quiet-passage residual from -38 to -46 / -48 dBFS (10 dB less noise
  where it is audible).  Both are at the DAC's 8-bit floor now: the codec
  alone is 35.5 / 39.9 dB and the quiet-window error -56.7 / -60.7 dBFS,
  the 8-bit requantisation of an acc8 modulator input at -12 dBFS rms
  leaves about 36-38 dB.  The previous design's 1 MHz PWM took the full
  16-bit predictor into its sigma-delta (10-bit equivalent per sample
  period); matching that needs a wider modulator input (acc8 -> a 16-bit
  path, an RTL change, out of scope here), not more host-side DSP.
- The 16-tap sinc up-sampler on the board takes 93 s for the 16 kHz clip
  (x3, 864 k outputs) and 131-142 s for the 8 kHz clip (x6, 1.2 M
  outputs): 110 us = ~800 instruction times per output sample against the
  ~150 estimated - the inlined 9-case switch of shift-add chains is
  several kB of code fetched over QSPI flash, and ten of the constants
  became `__mulsi3` calls.  Fine for a staged demo, not for the live
  path; the native-rate clips need no up-sampling at all (decode 10 s for
  the 32 kHz clip, 15.6 s for the 48 kHz one).  Host margin at 32 and 48
  kS/s native: 2.1 / 1.3 loop passes per sample, min FIFO fill 12, 0
  underruns over every loop.
- Flash now: 0x100000 SpaceLove2 IMA 8 kHz 112-137 s (25 s), 0x200000 ZZ
  Top 8 kHz, 0x300000 the 1 kHz tone, 0x400000 SpaceLove2 IMA 16 kHz
  112-130 s (18 s, replaced), 0x500000 ZZ Top 16 kHz, 0x600000 SpaceLove2
  IMA 32 kHz 112-130 s (288 kB), 0x700000 SpaceLove2 IMA 48 kHz 112-130 s
  (432 kB).  Clips in `clips/spacelove_{16k,32k,48k}_e112.bin`.
- WAVs: `captures/board_spacelove_ima{32k,48k}_native_shaped.wav`,
  `ima16k_sinc3_shaped`, `ima8k_sinc6_{rounded,shaped,dithered}`; plots
  `sd_board_spacelove_<same>_analog_{time,spectrum}.png` in the blog's
  assets/plots.
- **Board left on**: mode 1, clip 0x700000, dsp 3: "PLAYING SpaceLove2 in
  a loop: IMA ADPCM decoded by chroma_adpcm and played at its own rate by
  chroma_sddac2 (PDM on uo_out[7]), S/s 48000" - the 48 kHz IMA clip
  (112-130 s of the track, 18 s + 0.5 s silence per loop), 16 -> 8 bit
  noise-shaped, decode PASS (hash b4dcae0e), 0 underruns.  Commands:
  `board_run.py --no-flash --ctrl 1 700000 4 48000 3` (48 kHz native),
  `--ctrl 1 600000 4 48000 3` (32 kHz native), `--ctrl 1 100000 4 48000 1`
  (the 8 kHz clip through the sinc up-sampler, 2.5 min of staging).
