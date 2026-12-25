# Session log 2026-12-23/24: counter paths, arithmetic chromas, 1553, MFM, plots

Running log so the details survive context compaction.  Worktree
/Users/Ken2/projects/tiny_tapeout/ihp-um-janestreet-prism-wt-cnt, branch
cnt-paths from 0189793 (latch4_usb, the submission candidate).  NOTHING is
committed: the user reviews first.  Companion notes: counter_paths_notes.md,
chroma_adpcm_notes.md (7), chroma_sigma_delta_notes.md (6+), chroma_prbs_notes.md
(wt-prbs), and the per-chroma notes the agents write (chroma_m1553_notes.md,
chroma_mfm_notes.md).

## RTL (done, regression 118/118)

- prism_crc.v counter mode: {CLEAR,UPDATE,LOAD_CRC} 110 += count1, 101 -= count1,
  011 export (comm <= count byte {K_SEL1,K_SEL0}, via the datapath's o_export,
  whatever shift_wide), 100/111 preset; acc8 (CFG0[5]) wraps at 8 bits, crc_ok =
  carry.  Second version: sum_one / sum_add / sum_sub formed early, 3:1 select
  late (the first harden had typ setup -0.239 ns on crc_value[29..31]).
- prism_datapath.v: CFG0[4] count1 <= comm on OUT_COUNT1_CLEAR_LOAD (K_SEL0 =
  shift in as the low byte); o_export port.
- prism_step_rom.v: 89-entry IMA table, CFG0[3] OUT_COMM_LOAD + K_SEL1 = comm <=
  ROM[count2] (K_SEL0 high byte), one ROM shared, shard 0 wins.
- info.yaml + src/config_merged_cnt.json / cnt2.json list the ROM file.
- regs.py: CFG_COMM_ROM 1<<3, CFG_COUNT1_COMM 1<<4, CFG_CNT_ACC8 1<<5.
- docs/prism_interface.md 4b.14.

## Chromas on the new paths (all tests pass in my own re-runs)

| chroma | states | test | key numbers |
|---|---|---|---|
| chroma_cnt_paths | 24 | test_cnt_paths | the four paths exercised |
| chroma_adpcm (30) | 30 | test_adpcm | bit-exact 334 samples, 23 clk/sample max, 16 mean (was 41864 / 2143) |
| chroma_sdadc2 | 6 | test_sdadc2 | counts -> FIFO 2 bytes/window, 1018 counts/Vdd (ideal 1019), error ~4 counts |
| chroma_sddac2 | 5 | test_sddac2 | PDM 60 Mb/s, in-band error -83.5 dB (PWM -40.4), 234 kHz -42.7 dB (PWM +0.3) |

ADPCM at 32 / 44.1 / 48 kHz: 81x / 59x / 54x margin.  PWM carrier is 60 MHz /
period: 256 -> 234 kHz 8 bit, 128 -> 469 kHz 7 bit, 64 -> 938 kHz 6 bit.

## Hardens (latch4_usb recipe, tools/harden_cnt.sh, LibreLane 3.1.0rc1 Docker)

| run | RTL | GRT ovfl | DRT trail | sign-off |
|---|---|---|---|---|
| latch4_usb (ref) | 0189793 | 142 | 0 at 48 / 53 / 57 | clean, typ +0.601 |
| cnt | first adder | 1599 | 0 at 16 / 27 / 31 | DRC/LVS/ant/KLayout 0, hold fast +0.054, typ setup -0.239 (5 paths into crc_value[29..31]), 42910 cells 71.4 % |
| cnt2 | early sums | 1140 | 0 at 48 / 59 / 62 | DRC/LVS/ant/KLayout 0, hold fast +0.074, typ setup -0.077 (2 paths SH[1] si_s[0] -> crc_value[31:30]), 43057 cells 71.5 % |
| cnt3 | 4 adders, AND-OR select | | | killed at step 15 on the user's word: redo with Calvin moved |
| cnt4 | cnt3 RTL + Calvin at the top of the channel (macros/CALVIN_TR, box 1634.9-1670.9 x 648.8-705.5) | | | launched 2026-12-24 ~01:55 |

cnt2 plateau: 3-4 violations passes 15-44 = one Metal2 short clock-tree net vs
_06197_ at x 553 y 486; cleared by the widening at pass 45-48 (as the reference).

cnt2 lesson: the early-sum rewrite gained only 0.16 ns because yosys OPT_SHARE
('cells that share an operand ... merged by moving the $mux in front of them',
prism_crc.v:108) folded the three adders back into one behind the late select.
The worst path = state bit -> LUT -> strobes (12 ns) -> 32-bit carry chain -> crc_value.
cnt3 RTL: sum_inc / sum_dec / sum_add / sum_sub as four adders and an AND-OR of
one-hot selects (no $mux for opt_share to move); standalone yosys shows no merge.

Calvin move (user, 2026-12-24): the mid-height spot (y 464-511) was chosen when the
CFGMEM macros left it empty; with the latch CFGMEMs it sits in logic.  cnt4 puts him at
the top of the same channel between PDN pairs 9 (1626.54-1634.26) and 10 (1671.50-1679.22):
the original CALVIN geometry (36 x 57 um, disc clipped to the channel, extent 1619.3-1686.9),
regenerated as macros/CALVIN_TR with --nofill all and no CFGMEM exclusion (60 x 95 pixels,
419 rectangles, 1196 um2 Metal4, self-checks 0); rows under it cut, Metal2-4 obstructions.
The true corner channel (pair 10 to the last VGND at 1703.91) is only 23.5 um wide: too
narrow for the face.  No pins near the corner (the tile's pins are at the top-left, y 710.14).
Four-adder RTL tests: cnt_paths, counter, adpcm, sddac2 PASS.

## Diagrams (blog assets/diagrams, uncommitted)

adpcm_fsm and adpcm2_fsm restyled 2026-12-23: row_gap 5, self-loop labels right of
the entry arrow on the row under the box, edge labels on the line's row right of
the corner, DEC1->DONE line one row up.  New style for all later diagrams.

## In flight (agents, all in this worktree)

- MIL-STD-1553 RT chroma (chroma_m1553_rt.v, Mil1553Bc model, Mil1553Test,
  chroma_m1553_notes.md, blog m1553_rt_fsm).
- MFM floppy chromas (flux capture / playback / decoder, mfm_model.py,
  mfm_tests.py, test/mfm_flux/<source>/ real captures, chroma_mfm_notes.md,
  blog mfm_*_fsm, plots/mfm_real_histogram.png).
- Sigma-delta pictures (blog assets/plots/sd_dac_*.png, sd_adc_*.png, captures in
  test/sd_captures/, notes section "Pictures"): DAC through the 200 kHz Pmod
  filter model, time + spectrum, PDM vs PWM; ADC at 58.6 kS/s with a sine, a
  two-tone and V.32bis / V.34-style modem signals.

## Ideas list status (memory prism-demo-ideas-filed)

Done: PRBS, sigma-delta ADC/DAC, ADPCM; running: 1553, MFM.  Open: PDM mic, touch,
DMA checksum, logic analyzer/replay, frequency counter, interlocks, coincidence;
ARINC 429, ISO 7816, HDMI CEC, IR remote, Modbus/LIN, SENT, SWO, I2S/SPI TFT.
Baud vs bit/s note for the modem demo: 14.4 kbit/s = 2400 baud QAM at 1800 Hz
(600-3000 Hz); 28.8 kbit/s = 3429 baud max at ~1959 Hz (to ~3.6 kHz): both far
inside the 29.3 kHz Nyquist of the 58.6 kS/s ADC.

## LibreLane 3.1.0 final (2026-12-24)

Released 2026-12-23; tt-gds-action cb8b422 defaults every PDK to 3.1.0.  rc1 -> 3.1.0 is 17 commits:
antenna-repair overhaul (#1085: RepairAntennasPostGRT / PostDRT, post-GRT repair trusts diodes_inserted),
DRT_SEED (#1105), aggregate_metrics zero fix, Odb.ECOCellReplacement, sg13g2 LVS tmp flush.  Same OpenROAD
(lln-26.4.post5), same ihp-sg13 PDK hash e73adb40 (pdk_ll31rc1 serves both), KLayout 0.30.14, Magic 8.3.706,
Yosys 0.72 (rc1 0.71).  corner.tcl report_power still plain -> the STA-0103 two-corner patch is still needed
for our local harden: re-extract the package from ghcr.io/librelane/librelane:3.1.0 (pulled) into
librelane31_patched and point tools/harden_cnt.sh at it for the harden after cnt4.

## Sigma-delta pictures (agent, 2026-12-24) - DONE

Blog assets/plots/ (new, uncommitted): sd_dac_plots.py -> sd_dac_sine1k_{time,spectrum}.png,
sd_dac_adpcm_{time,spectrum}.png; sd_adc_plots.py -> sd_adc_{sine1k,twotone,v32bis,v34}.png.  Captures
in test/sd_captures/ (444 KB).  Tests SdPlotDacTest (test_sdplot_dac, 490 s) / SdPlotAdcTest
(test_sdplot_adc, 1680 s), run by name only.  Notes: chroma_sigma_delta_notes.md section 7.
Venv /private/tmp/claude-503/s/224012637941/scratchpad/sdplotenv (numpy/scipy/matplotlib).
DAC (1 kHz at 8 kS/s, 60 MS/s bit stream through butter(1, 200 kHz) = the Pmod, and RC-RC 200 k/20 k):
 in-band SNR 20 Hz-4 kHz PDM 56.0 dB (= ideal staircase), PWM 47.8; 230-240 kHz PDM -43 dBFS raw / -47 RC /
 -68 RC-RC, PWM +0.1 / -3.6 / -25 (the Pmod filter leaves the PWM carrier at -3 dBc!); 1-10 MHz PDM -10 raw /
 -41 RC / -88 RC-RC.  ADPCM audio = the ADPCM test's sequence decoded by the Python model, top 8 bits.
ADC (N 1024 = 58 593.75 S/s, code 0..1019, SRAM FIFO, 2304 windows): sine 1 kHz SNR 46.0 dB, SINAD 45.9,
 ENOB 7.33, THD -62.7 dB, floor -78 dBFS/bin; two-tone IMD at the floor; V.32bis-style -6 dB band 601-3004 Hz
 (ideal 600-3000), V.34-style 286-3405 (ideal 229-3429), in-band -27 dBFS/bin, out-of-band floor -78.
 The +-4 count loop error (3-clock loop delay) limits the ENOB.

## Next PnR trial idea (user, 2026-12-24, only if cnt4 does not look good)

Move both SRAMs to the far RIGHT edge with SRAM[1] at the very top of the tile.  Reason: the tile's
pins are on the top-left edge (x < 200, y 710.14), so the 6.4-row keep-out above SRAM[1] (latch4:
SRAM[1] top at 682.74 vs the core top at 706.86) exists only for the pin routing; on the right there
are no pins, so the SRAM can touch the top and the keep-out rows come back.  Calvin then goes to the
far LEFT, a dozen rows down from the top (below the pin fan-in).  Facts to carry: right-edge PDN
(irregular last pair VGND 1703.91 / VPWR 1716.46), the 2026-12-22 refloorplan lesson (the 166 um
column mouths are features; stacks are walls) was with the CFGMEM macros, not the latches.

## LIN chroma (agent launched 2026-12-24)

chroma_lin_slave.v (+ master if it fits), lin_model.py, lin_tests.py, chroma_lin_notes.md, blog
lin_slave_fsm; checksum with acc8 + end-around carry; 19.2 kb/s = 3125 clocks per bit.

## Board: ADPCM + PDM DAC on the Arty (2026-12-24, agent launched ~03:15)

Bench facts verified: the Arty's USB is on the Mac (JTAG /dev/cu.usbserial-210319A288760, UART ...761);
`make -C fpga/arty_a7 fpga BIT=...` loads over OpenOCD from the Mac; the board had no bitstream (bridge
silent) until prism_arty_h60.bit (ihp-um-janestreet-prism-usbfs/fpga/arty_a7/build/) was loaded; then
192.168.1.200 answers from the Mac (ping 3 ms, prism_eth.py read OK).  Saleae CH0 on uo_out[7] (Logic 2
running).  FPGA build of the cnt-paths RTL: andromeda2 build_cnt60 (run_cnt.sh, 60 MHz,
AltSpreadLogic_medium), started ~03:05.  Audio: SpaceLove2.m4a (mono 48 k AAC, 217 s), ZZ_Sharp.mp3
(stereo 44.1 k, 252 s) in the worktree root; afconvert -> 8 kHz mono WAV.  Agent deliverables:
test/programs/adpcm_play (TONE / AUDIO modes, PDM via PINMUX on uo_out[7]), clips/, captures/*.wav,
blog plots sd_board_*.png, docs/notes/adpcm_board_notes.md.

## MFM floppy chromas (agent, 2026-12-24) - DONE, 4 tests PASS

chroma_mfm_flux (5 states: interval per READ DATA edge, byte = floor(T/2)-1 in 2-clock units, 255 =
saturation, INDEX markers 0x00/0x01, into the RX FIFO / SRAM FIFO), chroma_mfm_play (10 states: intervals
from the TX FIFO, WRITE DATA pull-low 300 ns pulses, WRITE GATE, pulse-to-pulse = 2m+2 exactly),
chroma_mfm_dec (16 states, HD only: thresholds count2>=150 / count1 from 210, CRC-16 in the CRC unit,
A1 sync via K0=0x28 prefix states, crc_ok at the 2nd CRC byte, host re-arms per field).
Tests (mfm_tests.py): test_mfm_flux (generated HD sector bit-exact, DD at +2 % + jitter 228/228),
test_mfm_loop (shard 1 player -> shard 0 capture: 1237/1237 generated, 3609/3609 REAL Atari ST sector,
timing error 0, CRCs ok), test_mfm_dec (hardware decode of generated + REAL PC HD sectors 1-2, CRC ok in
hardware), test_mfm_real (capture of real HD 8919/8919 bytes and DD 3787/3787).
Real flux in test/mfm_flux/ (1.9 MB, READMEs with URLs): Wolfenstein 3D 1.44 MB KryoFlux, Barbarian Atari
ST DD SCP, OutRun PC 720 KB KryoFlux.  Histogram (clocks): HD 117.9 / 182.7 / 242.4 (FWHM 6.5-8.1, disk
1.8 % fast), Barbarian 241 / 356 / 472, OutRun 240 / 358 / 477 (noisy).  Greaseweazle cross-check: HD
18/18 sectors identical, Barbarian 9/9, OutRun 9/10 (the 10th bad in both).  Plot
assets/plots/mfm_real_histogram.png; diagrams mfm_{flux,play,dec}_fsm.
RTL wishes: 9-bit COMPARE or a 2-clock prescale on count2 (DD decode in hardware), programmable CRC
preset (re-preset at every A1), tick counting while in other states (2 units lost next to INDEX).
Compiler traps: 2 jump targets + INC per state max; cond_out in a 3-input leg = too many inputs;
count3 clear = output 3 alone.  Bench: host push 124 clocks/byte > drive rate: honour FIFO room.
Not done: write precompensation, PLL, DD hardware decode, FM/Amiga, RX-DMA whole revolution.

## LIN 2.x slave chroma (agent, 2026-12-24) - DONE, test_lin + test_lin_rates PASS

chromas/chroma_lin_slave.v: 31 states, one unfractured shard (both FIFOs). ui_in[0] bus, uo_out[1] =
cond_out[0] pull-low. count1 = RX bit clock re-centred by the sampler preset AND the checksum addend
(count1 <= comm), timer 2 = TX bit clock, CRC counter mode + acc8 = ones'-complement checksum (carry ->
+1), count2 = publish PID, count3/LIMIT3 = 10 (break, 10-bit silence = frame end, wake pulse), phase in
flag2/F1, K3 = subscribe PID, K1 = 0xAB (sync check by carry).  Tests: 42 frames at 320 clk/bit (2/4/8 B
subscribe + publish, classic ID 60/61, bad PID parity, bad checksum -> crc_ok 0, foreign IDs, wrong sync,
breaks 10/11/13/26, master +-5 %, wake-up 9.9 bits); rates 19.2 / 9.6 / 20 kb/s: response space 0.50-0.51
bits, edge deviation <= 1 clock.  Bugs fixed: cond_out as pin + flag pulled the bus; += count1 long after the
load summed the bit clock; PID-dependent response space; 3-way branch stub state renumbering (TXS 20 -> 22).
RTL wishes: FSM path to PRELOAD/PRELOAD2 for auto-baud from the sync byte; min bit 256 clocks (count1
carries bytes).  Files: lin_model.py, lin_tests.py, docs/notes/chroma_lin_notes.md, blog lin_slave_fsm.

## Board: ADPCM + PDM DAC results (agent done 2026-12-24)

Bitstream fpga/arty_a7/build/prism_arty_cnt60.bit (cnt-paths RTL, 60 MHz): WNS -3.82 ns (h60 -2.74),
92.9 % LUTs, works at room temperature; sdk_check 51/51.  Program test/programs/adpcm_play (board_run.py,
make_clips.py, pdm_analyse.py, plot_images.py; clips at flash 0x100000.., PCTL block at 0xF0000).
- chroma_adpcm on the board: SpaceLove2 200 000 nibbles decoded BIT-EXACT (hash 258d5757) on 4 runs;
  133-136 instructions per sample (7x margin at 8 kS/s).  Decoder and DAC cannot coexist (30 states, both
  use CRC/count1): decode to PSRAM, then play.
- chroma_sddac2: 8 kS/s and 48 kS/s (PRELOAD2 1249, x6 linear up-sample of the clip, 9.6 s for 200 k
  samples), 0 underruns, 1.1-1.3 refill passes per sample at 48 k.  FIFO32 pushes on the board did not
  arrive (count stayed 0) - unexplained, byte stores used.  UART prints during playback = underruns.
- Measured on uo_out[7] via the Arty's 200 ohm series resistor (Saleae Logic Pro 16, analog 50 MS/s):
  1 kHz at 8 kS/s: ZOH images 7 k -17.0 / 9 k -19.2 dBc (= sinc, what the user heard); at 48 kS/s: -52 /
  -62 dBc, SINAD(20 k) 13.9 -> 34.6 dB; noise SNR 50-55 dB (sim 56.0); clock 59.99973 MHz.  2nd harmonic
  -34 dBc at every tone = node asymmetry (duty 0.525 for mid-scale), not the modulator.
- Bit-exact PDM reconstruction impossible on that node (tau 15-20 ns smears 1-clock bits): needs a probe
  before the series resistor.  Methods: node duty cycle (digital) and analog (trusted).
- Deliverables: captures/*.wav (2.8 MB), blog plots sd_board_*.png + sd_board_images_8k_vs_48k.png,
  docs/notes/adpcm_board_notes.md.  Board left looping SpaceLove2 at 48 kS/s.  ZZ_Sharp clip in flash at
  0x200000 unplayed (board_run.py --ctrl 1 200000 4 48000).

## MIL-STD-1553 agent: first attempt FAILED, relaunched (2026-12-24)

The first 1553 agent read for two hours (45 tool calls) and then died on a single response over the
64 000 output-token limit with nothing on disk (no chroma, no notes).  Relaunched with output discipline
in the brief: write each file as soon as drafted (< 350 lines), notes file in the first 15 minutes,
milestone lines after each step, 90 minutes of reading at most.  Spec in the brief: RT (RX shard 0 / TX
shard 1 fractured or one 32-state RT), recoverer-based sync detection, parity method to be chosen,
tests BC->RT 1/4/32 words with response time, RT->BC, foreign RT, parity error, 60 clk/bit cases.

## MIL-STD-1553B RT chroma pair (second agent, 2026-12-24) - DONE, test_m1553 + test_m1553_rate PASS

chroma_m1553_rx.v (13 states, shard 0) + chroma_m1553_tx.v (13, shard 1), fractured pair.  The CFG3
recoverer cannot do 1553 (half-bit field max 15 clocks = 2 Mb/s, and it locks on the sync's 1.5-bit flats):
RX decodes in the FSM: count1 = 1.2-bit flat timer finds the sync halves, timer 2 (1 bit) samples at 75 %
of every bit; parity = cond_out[1] = latched_in[1] ^ bit via OUT_LATCH (a free 1-bit XOR accumulator);
RT address comm == K3 after 5 bits; TX: timer 2 at half-bit, count3 limit 15 keeps bit 16 in the shifter
so the parity bit = parity ^ shift_data; RX pin_out[1] = "respond" to TX input 26, TXEN back on RX input 27.
Tests: 20 clk/bit: BC->RT 1/4/32 words (32 via the SRAM FIFO), RT->BC 1/4/7, foreign RT, parity errors
(IRQ, no status), bad sync, collision + recovery, 4-bit gap; 60 clk/bit (1 Mb/s): response 5.78-6.03 us
(spec 4-12).  RTL wishes: recoverer 5-bit half-bit field + sync-aware lock; 16-bit push to drop a bad-parity
word; CFG0[30] comm load and the count3 limit load share K[{out20,out18}]; a count2 == COMPARE input.
Traps: constant assign out_data = name conflict; loop_si: an INC-entered waiting state needs an explicit
`else if (!tick) next_state = self`; latched flags reach in_data two clocks later.  Not implemented:
broadcast, mode codes, word-count check, T/R decode.  Files: m1553_model.py, m1553_tests.py, blog
m1553_fsm, docs/notes/chroma_1553_notes.md.

## cnt4 KILLED, rs1 launched: SRAMs at the right edge (2026-12-24)

cnt4 killed by the user in its 60th router iteration ("stubborn tiles"), 3 Metal2 violations (2 shorts
+ 2 spacing on clock-tree nets at x 800-880 y 360-570) since pass 44; passes after 53 did not clear it.
rs1 = the user's floorplan: SRAM[0] FS (1295.96, 3.78), SRAM[1] N (1295.96, 514.08) top 705.42 (x = 3.36 +
115 * 11.24 keeps the supply columns on the pair grid; the core edge is 1721.28 so an 8.68 um strip
behind each SRAM is under KEEPOUT_BOXES); walls Metal2-4 "1295.96 3.78 1712.6 192.5" and "1295.96
516.68 1712.6 705.42"; channel screen "1295.96 192.5 1721.28 516.68 85"; the top keep-out strip is gone
(nothing above SRAM[1]).  Calvin: macros/CALVIN_FL (Calvin.png, --box 16.3 604.8 52.3 661.8 --extent 0.7
604.8 68.3 661.5 --clearance 0.6 --nofill all, self-checks 0) = the channel between PDN pairs 0 (7.98-15.70)
and 1 (52.94-), top 12 rows below the core top; the tile pins (x 29.76-191.04, Metal4, y 710.14) enter above
it.  tools/straddle.py now takes any Metal4 obstruction wider than 300 um as a wall; cell_density.py macro
list updated.  Config src/config_merged_rs1.json ("//rs1"), harden tools/harden_cnt310.sh rs1 (LibreLane
3.1.0 final + the report_power patch), log runs/rs1.log.

## Audio noise root cause (board agent, 2026-12-24): the IMA sample rate

User: the 8 kHz clip was much noisier than the micro ADPCM chip (ttgf26e-um-pettit-adpcm: 32/40/48 kHz, uADPCM
codec, 1 MHz PWM with 16-bit sigma-delta).  Offline codec SNR on the same excerpt (peak 0.8 FS): IMA 8 k 23.6 dB,
16 k 28.5, 32 k 35.5, 48 k 39.9; uADPCM at 31250 Hz 35.6 = IMA 32 k.  Board captures (SNR 0-4 k / quiet-200 ms
residual): old loop (IMA 8 k, linear x6, truncated) 24.5 dB / -38.0 dBFS; 8 k + 16-tap sinc + shaping 25.3 /
-39.5 (staging is NOT the problem); 16 k sinc x3 32.0 / -44.8; 32 k native 35.0 / -46.3; 48 k native 35.4 / -47.7
(best, the user: "sounds good").  32/48 k sit at the DAC's 8-bit floor: matching the micro chip's 16-bit
sigma-delta needs a wider modulator input in the RTL, not host DSP.  Program: 16-bit predictor kept in PSRAM,
quant8 round/shape/dither via the ctrl block's dsp word, polyphase sinc interp.h (x6/x3, 93-142 s staging on
the board), native play for clips >= 32 k; clips spacelove_{16k,32k,48k}_e112.bin at flash 0x400000/0x600000/
0x700000.  Board left looping the 48 kHz clip natively.  Notes: docs/notes/adpcm_board_notes.md section 8.
User's decision 2026-12-24: NO wider modulator input - audio is one feature among many, not a dedicated codec like
the micro tile, and the design already struggles to harden; 48 kHz IMA at the DAC's 8-bit floor is where it stays.

rs1 plateau (pass 24-29): 13 -> 12 Metal2 violations (11 spacing, 2 shorts) at x 1190 y 500-510 (SRAM[1]'s
lower-left corner), 8 on clknet_2_3_0_clk_regs; cell_density.py on the rs1 placement: those bins are only
40-60 % utilised (corridor-like squeeze past the macro corner, not cell density).  rs2 (user's idea) = rs1 + a
45 % density screen "1130 450 1295.96 516.68" launched in parallel as the spare draw; rs1 keeps running.

rs1 KILLED by the user at pass 48 (11 11 10 10, the corner knot would not dissolve).  rs3 (user): both SRAMs
along the bottom edge side by side, pins up: SRAM[0] FS (868.84, 3.78), SRAM[1] FS (1295.96, 3.78), 38 column
pitches apart (10.48 um gap, keep-out), walls over each, 85 % screen over the 107 um band above the pin faces,
Calvin far left; rs1 recipe otherwise.  Stripe step check: odb_stripes.py allocates columns per SRAM instance
and only removes the tile stripes crossing that instance's own footprint (no x overlap between the two), no
tile pair falls in the gap (pairs 28 / 29 at 1266.86 / 1311.82 are inside the macros) - no change expected;
verify its log.  Running in parallel with rs2 (rs1 + corner screen).

rs3 KILLED by the user at the router's start: GRT 10861 (Metal3 9134; rs1 1287, rs2 1004), straddle screen 20
nets crossing an SRAM wall (clean draws 0), DRT pass 1 64327 (rs1/rs2 ~31000). Trail: 64327 
LESSON: two pin faces side by side along the bottom spread the SRAM traffic across 833 um of one edge and
tripled the horizontal (Metal3) demand; the stacked arrangement with the pin faces facing each other across
a channel keeps that traffic inside the channel.  rs2 (stacked at the right edge + corner screen) continues:
4 violations since pass 15.

rs4 (user): the stacked pair CENTRED in x (655.28-1071.92), SRAM[0] FS bottom / SRAM[1] N top as in rs1, so the
channel is open at both ends; rs2's recipe with the corner screen mirrored to both lower corners of SRAM[1];
no edge keep-outs.  Config src/config_merged_rs4.json, running in parallel with rs2.

## Encoder chroma on the board (2026-12-24)

test/programs/encoder (agent): chroma_encoder in shard 0, A = ui_in[0], B = ui_in[1] (EC11E18244A5 on the test
board, 36 detents / 18 pulses, active high, the two A/B jumpers on), debounce 300 us (PRELOAD 18000), position =
count2 (8-bit, wraps; the program accumulates the signed delta), baseline taken 2 ms after enable (the latched A
is 0 at enable: one start-up step when A rests high; raw 255 = baseline 0).  The chroma never raises host_irq.
Idle: 25 s with no change.  Run 1 (user turning, 120 s): 399 changes, every step +-1 (231 up / 167 down), min
gap 16 ms (quick spin ~39 ms/count), slow turns 155-200 ms/count; the first three movements +33 / -40 / +39
(a revolution = 36 counts = 1 count per detent: 36 A edges per revolution).  Log: scratchpad encoder_run1.log;
notes docs/notes/encoder_board_notes.md.
Run 3 (user: one revolution each way, repeated): +35 -37 +37 -36 then EIGHT exact +-36 revolutions in a row
(1 count per detent, count-exact; the first three off by one = start/stop position), slow 3-12 s per
revolution; then a 3 s burst of fast alternating +-8..15 counts every 100 ms (a hand wiggle); steps of +-2/3
in the log are host-read merges at >50 counts/s, not chroma errors.  Log: scratchpad encoder_run3.log.

rs4 KILLED by the user after global routing: GRT 22638 (Metal3 20083; rs2 1004, rs3 10861).  LESSON: a centred
stack is a wall across the tile - with routing over the SRAMs blocked, all left-right traffic funnels through
the 319 um channel and Metal3 saturates (the 2026-12-22 CFGMEM-stack lesson again).  The edge-stacked pair
(rs1/rs2, SRAM[1] at the top) is the right-edge answer; rs2 (corner screen) closed its first router series at
pass 47 and is in the post-antenna second series.

## rs2 SIGNED OFF (2026-12-24 ~23:00 local): SRAMs stacked at the right edge + corner screen, LibreLane 3.1.0

runs/rs2: DRT 0 at 47 / 55 / 60 (three series), route DRC 0, KLayout DRC 0 (the PDK deck in the 3.1.0 image ran
all FEOL/BEOL/PIN/FORBIDDEN rules), LVS 0, antenna 0, illegal overlap 0; typ setup +0.595 @ 14.5 ns (5 % derate),
fast hold +0.068, slow -7.31 (always negative), IR drop 0.25 mV; 91595 instances, 71.9 %.  PSM-0038 x208 /
PSM-0039 x6 come from pdngen's own check before the stripe step bridges the SRAM pins (LVS is the verdict).
Compare latch4_usb (3.1.0rc1 era, left-edge stack): typ +0.601, hold +0.023, GRT 142, DRT 48/53/57, 70.1 %;
cnt2: typ -0.077, hold +0.074 (the old RTL spot), cnt4 never closed.  Gate level: runs/rs2_gl.sh (basic then the
PRISM suite, logs runs/rs2_gl_basic.log / rs2_gl_prism.log, results xml) on test/gate_level_netlist.v =
rs2 final/nl.  Trail: 31456 16117 14436 2556 871 295 135 91 59 59 42 42 5 5 4 4 ... 4 (15-44) 2 2 2 1 1 1 0.

COMMITTED (user: "Commit everything"): cnt-paths 7dc29fe (132 files; the music files, the derived clips /
captures, test/mfm_flux and the tt symlink left out), blog 36ceb34 (diagrams + plots).  Nothing pushed.
Plan (user): if the gate-level suites pass, merge cnt-paths into main as the SUBMISSION CANDIDATE and abandon
the CFGMEM macro approach for good (the tree is latch-based since latch4; rs2 is the right-edge stack).

## Sibling worktrees folded into cnt-paths (2026-12-24, user: "bring them in now")

Survey: every usb-fs commit was already in cnt-paths (cut from 0189793); NOT in it were the uncommitted
ps2_host_deb (main worktree), PRBS tester (wt-prbs), sigma-delta v1 (wt-sdadc), ADPCM v1 (wt-adpcm), the refp
doc edits, and the three fpga-arty commits.  None of them touches src/ (refp's src entries are the parked
stack-experiment configs + two unused cfgmem stack modules), so rs2's netlist and GLS stay valid.
Done: 0edc5f8 (the imports; prism_tests.py / test.py / models.py merged by hand - git apply -3 of the
sibling diffs mangled the appended-class conflicts, so the classes were appended from the sibling files and
the import lines inserted after chroma_vga_px), a2d9c02 = merge of fpga-arty.  ADPCM v1 lives in
docs/notes/attic/adpcm_v1.  prism-test-pcb (7 commits, the board design) left as its own branch.
RTL check: runs/rtl_merge.log = test_ps2_host_deb, test_prbs, test_sdadc, test_sddac, test_cnt_paths.
RTL check PASS 5/5 (test_cnt_paths, test_ps2_host_deb, test_prbs, test_sdadc, test_sddac; the "2 clocks per bit FAILS" line is the PRBS test's expected-failure sweep point).

## USB low-speed host on a real keyboard (2026-12-24, ~23:40-00:10)

User's wired LS keyboard (1A2C:2C27) on the host port, usbhost_ls (make LS=1) on the cnt60 bitstream.
Run 1: attach, reset, GET_DESCRIPTOR(8) at addr 0 OK, SET_ADDRESS "ok", nothing at addr 1.  Diag build:
18-byte read at addr 0 = 0 retries (ACKs fine); after SET_ADDRESS the device still at addr 0.  3 ms recovery
with NO keep-alive -> addr 1 answers -> full enumeration; afterwards, with keep-alives, 100 % timeouts.
1.33 us vs 2 us SE0: no difference.  No keep-alive + 8 ms polls: all NAK, 0 timeouts, hid=0 (device dozes).
No keep-alive + 1 ms polls: 43 key reports / 10 s, 79k transactions / 40 s, 0 timeouts.  => the forced-EOP
keep-alive through the bus-reset hook breaks the link (device or our receiver: open, needs the Saleae on
D+/D- = ui_in[4]/[5]).  main.c: LS defaults now LS_NO_KEEPALIVE + HID_POLL_MS 1 (-DLS_KEEPALIVE restores),
LS diagnostics kept under USB_LS.  Docs: chromas.md usb_ls_host, verification log entry 48, README table
(13 FPGA-verified).  Logs: scratchpad usbls_run1..8.log.
ROOT CAUSE (Saleae CH0 = D+ ui_in[4], CH1 = D- ui_in[5], scratchpad usb_capture.py / usb_analyse.py, captures
usbcap1..3, usbcap_ka3/5, usbcap_nop6/12): the keep-alive SE0 was 3.0 us on the bus for ANY rdcycle loop setting
(floor of the loop + stores; 2 back-to-back stores = 0.4 us) -> the device treats >= 2.5 us as RESET -> address
dropped, no answers (token bursts of 45 edges with no reply in the capture).  LS_KA_NOPS: 6 nops = 1.6 us OK,
12 = 2.4 us OK (SET_IDLE ok, 0 timeouts, NAKs at 8 ms polls).  Defaults now: keep-alive on, 6 nops, 8 ms polls.
TRAP: make does not rebuild on LS_DEFS changes -> `make -B` (runs 9-11 were stale binaries).
FINAL (run 16, 6-nop keep-alive 1.6 us, 8 ms polls, user typing "Hello..."): 203 KBD reports / 35 s, 0 timeouts,
5 CRC errors recovered.  usb_ls_host = FPGA-verified.  Committed on cnt-paths.

## rs2 gate level (2026-12-24 ~04:00): PASS

Basic suite 8/8.  PRISM suite 128 tests: 117 pass, 3 skipped by design, 8 FAIL - all eight the same thing: the
new tests (adpcm, sdadc2, sddac2, sdplot_dac, mfm_flux/loop/dec/real) probe dut.user_project.i_peripherals...
(trace_si, fifo_op, curr_si) and the flattened netlist has no hierarchy; no netlist defect.  Fix: the seven
whose checks rest on the probes skip at gate level (skip=GATE_LEVEL, like trace/timer2/sampler); AdpcmTest's
clock counting made RTL-only and the test re-run at gate level: PASS (334 samples bit-exact, runs/rs2_gl_adpcm.log).
=> rs2 gate level: 118 pass, 10 skipped (white-box), 0 fail.  Full RTL suite re-run: runs/rtl_suite_cnt.log.
Full RTL suite on cnt-paths (2026-12-24 ~04:40): 145/145 (8 CPU, 1 program, 2 UART, 132 PRISM, 1 CFGMEM, 1 gamepad), runs/rtl_suite_cnt.log.  README verification section updated to rs2.

## PROMOTED (2026-12-24, user: "Merge cnt-paths into main")

local_build <- runs/rs2/final (20 files), local_build/gds/info.yaml <- info.yaml; src/config.json carries the rs2
recipe (SRAM positions, walls, keep-outs, screens, CALVIN_FL, //rs1 //rs2 //cnt4 notes, //srams //art rewritten);
docs/notes/librelane31_recipe.md gets the rs2 column.  Then main fast-forwarded to cnt-paths (the main worktree's
uncommitted ps2 edits were already in cnt-paths: stashed there, not lost).  Nothing pushed.

## config.json run notes -> docs/hardening.md; chromas/Makefile (2026-12-24, user)

16 "//" run notes (layout, swap, rsz, keepout_width, la, col, cand4, hold60, scr60, latch..latch4_usb, cnt4,
rs1, rs2) moved out of src/config.json into docs/hardening.md "Run notes" (oldest first); the kept comments
(//1, //rsz one-liner, // padding, //stripes, //illegal_overlap, //srams, //art, //3.1, //TIMING_VIOLATION_CORNERS)
explain only the values beside them, //runs points at the doc; hardening.md's floorplan text brought to rs2
(latch CFGMEM, right-edge stack).  chromas: FINDING - all 49 outputs record "Config: tinyqv32.cfg" and a scratch
recompile with the current yosys-prism (349610727) reproduces all 196 files byte for byte; the fractured chromas
never used tinyqv32_shard.cfg (a 32-state table, bank_rows takes the lowest 16).  Makefile rewritten: grouped
pattern rule into output/ (the old one targeted ./%.lst so it rebuilt everything every time), per-chroma CFG_x hook,
make check (scratch recompile + diff), YOSYS_DIR falls back to ~/Documents/Other/TinyTapeout/TinyQV/yosys-prism;
tinyqv.cfg, tinyqv16.cfg, tinyqv_lut3.cfg, tinyqv32_shard.cfg deleted (nothing referenced them).  Not committed.

## PUSHED (2026-12-24 15:10 UTC, user: "Commit, merge to main and promote / push as the submission candidate")

cnt-paths 34fde74 (the notes move + chromas/Makefile) fast-forwarded into main and pushed over HTTPS:
GitHub main 0189793 -> 34fde74 = SUBMISSION CANDIDATE (local_build = rs2).  Workflows gds 51611757434,
test 51611757374, docs 51611757369 started on the push.

## Precheck FAIL on 34fde74 -> rs2_fix (2026-12-24 15:30-16:xx UTC)

CI gds run 51611757434: everything green except the pin check: "Port VGND has too small width ... 1.05 < 2.1 um".
Cause: pdngen's channel repair beside the right-edge SRAM stack = a 1.05 um VGND stripe at x 1719.84 (two
partial segments, step 25), the only feed of the VGND rail stubs in the 8.68 um keep-out strip east of the
SRAMs; odb_stripes.py tidy() merged them to full height (+40 via stacks), Magic exported a 1.05 um PORT.
latch4_usb (SRAMs left) had none.  Try 1: removed stripe + 337 via shapes -> PSM-0069 VGND disconnected
(the stubs!).  Try 2: widened the swire box only -> LEF still 1.05 (Magic takes PORT geometry from the DEF
PINS boxes).  Try 3 (running): tools/fix_rs2_stripe.py widens stripe AND pin box to 2.1 um (1718.90-1721.00,
0.34 um from the VPWR at 1717.51; Mn.e wide-metal space 0.24; no signal Metal4 east of 1712.6 in the DEF) on
the step-59 ODB; runs/rs2_fix_in/state.json = 62-checker-wirelength state_out with odb/def swapped; flow
--from OpenROAD.FillInsertion.  tt/precheck pin_check.py runs locally with ../ihp-um-janestreet-prism/.venv-tt
python (gdstk): reproduces the CI error on the old LEF.  odb_stripes.py: tidy() widens a sub-grid-width
partial stripe to the grid width (narrowest full-height box = 2.1) before extension, pushed 0.30 um off
neighbouring stripes; tested on rs2's step-25 ODB -> 2.10 um at 1718.86-1720.96; pin-box counter fixed.
rs2_fix (try 3) SIGNED OFF 16:08 UTC: every metric identical to rs2 (DRC/LVS/antenna/KLayout 0, typ +0.595, hold
+0.068, IR drop 0.25 mV), nl/pnl byte-identical, LEF differs only in the VGND rect (1718.90-1721.00, 2.1 um) and
the OBS blanket around it; tt/precheck pin_check passes on the new LEF+GDS locally.  PROMOTED: local_build <-
runs/rs2_fix/final; pushed as the corrected candidate.

## 2026-12-24 (later): CI test workflow red on 1db65ff; README restructure for the judges

- GitHub test workflow on 1db65ff FAILED: PRISM suite 122/132.  test_mfm_loop, test_mfm_dec,
  test_mfm_real open the real flux captures (test/mfm_flux/..., deliberately not in the repo) ->
  FileNotFoundError; the seven tests after them (lin, lin_rates, m1553, m1553_rate, prbs, sdadc,
  sddac) then failed inside tqv.reset (send_instr: qspi_flash_select stayed 1) within 70 clocks
  each = a cascade from the crashed test, not their own fault.  The local 145/145 ran in wt-cnt
  where the captures exist.  Fix (uncommitted, main worktree): mfm_tests.have_real() / HAVE_REAL;
  loop and dec log "skipped: the real flux captures are not present" and return before their real
  parts; test_mfm_real is skip=GATE_LEVEL or not HAVE_REAL.  Checked locally three ways
  (scratchpad/mfm_check.sh, SIM_BUILD=sim_build/mfmchk): captures absent -> loop/dec log the skip and
  pass, lin passes; captures present -> 5/5 incl. the real-disk parts; captures absent with
  test_mfm_real forced by TESTCASE (TESTCASE ignores skip=) -> 2/2 with the in-test guard.  gds/precheck PASSED on 1db65ff;
  gl_test still running (MFM tests are white-box, skipped at gate level).
  OPEN: why a crashed test breaks the next test's reset (a stray driver or model task surviving
  cocotb's task kill?) - any future crash would again take the rest of the suite with it.
- README restructure in the main worktree (JUDGE_PLAN.md at the root, git-excluded; old README in
  docs/notes/attic/README_2026-12-24.md): new opening + reading guide + order, flexibility chapter
  (18 no-RTL-change chromas, feature reuse table), one chroma table, dark diagram variants
  (docs/diagrams/*_dark.png, <picture> in the README, Makefile builds both), bit recoverer /
  NRZI transmitter / CFGMEM wording fixed, d2_chip text fixes.  ~/bin/mdview = pandoc viewer.
- Gate-level evidence (user's decision): the gds workflow's gl_test job is REMOVED (comment in
  gds.yaml says why: the PRISM GL suite is ~4.5 h locally, the RTL test workflow alone 2.5 h on the
  runners, the 6 h job limit was never met).  Instead test/gate_level/run_gl.sh runs the basic and
  PRISM suites on test/gate_level_netlist.v and the logs + cocotb results go into test/gate_level/
  (committed).  TRAP found on the way: test/gate_level_netlist.v is git-IGNORED, so each worktree
  has its own copy; the main worktree's was an older netlist (369k diff lines against rs2's), only
  wt-cnt's was rs2's.  Refreshed from local_build/nl (== rs2 == rs2_fix) and the clean run started
  2026-12-24 ~20:05 UTC with the current test.py (white-box skips in place), so the committed logs
  will be one clean run, not the 117/8/3 log + ADPCM re-run of the sign-off.
- PS/2 board re-test of the ORIGINAL 16-state chroma (user: 1 nF from ui_in[2] = CLK to GND added; board
  powered down -> `make fpga BIT=wt-cnt/fpga/arty_a7/build/prism_arty_cnt60.bit`, then
  `/usr/local/bin/python3.11 board_test.py ../../test/ps2.hex debug 40 /dev/cu.usbserial-210319A288761`
  (the homebrew python3 has no pyserial)): ff -> fa aa 00, f2 -> fa 00, f4 -> fa, then 3185 bytes =
  1059 movement packets, 0 errors in 40 s (2026-12-22 without the cap: 34 bytes, 8 errors).  So the
  crosstalk was the board, and either fix works: the cap, or ps2_host_deb in the chroma.
- UART pair on the board (user: FTDI adapter /dev/cu.usbserial-FTEIOAIE cross-connected): new program
  test/programs/uart (fractured uart_tx / uart_rx, echo = byte + 1, BAUD=) + uart_peer.py (host trials,
  opens the Arty UART itself = reset).  Wiring detours: J_UART is TinyQV's UART (uo0 / ui7), then the
  adapter's TX/RX swapped (ui_in all 0 = the row pull-downs).  Then 115200: 3528 bytes each way, 0 errors;
  921600 / 2 M / 3 Mbaud (20 clk/bit): 2328 bytes each, 0 errors.  Confusing hour: board_test.py opens the
  UART (reset) 1.5 s BEFORE flashing, so the previous image answered my first trials (the "lagging
  behaviour" / fake loopback).  Documented in chromas.md, chroma_verification_log.md, README tables.
- docs/chromas.md brought in line with the README (user: "the README is accurate"): the FPGA column of
  the summary now matches the library table (encoder, VGA, ADPCM, sddac2, both PS/2, UART), and the 14
  chromas that had no section got one (ps2_host_deb, lin_slave, m1553 pair, adpcm, sddac, sddac2, sdadc,
  sdadc2, prbs pair, mfm_flux / play / dec; cnt_paths in the unit table): 42 sections.  Gate-level lines:
  sddac / sdadc / prbs say "see the current run" until the local GL run on the submitted netlist ends
  (they were not in the rs2 GL log); mfm*, sddac2, sdadc2 are the white-box skips.
- SPI / QSPI master on the board (user: on-board W25Q128 target flash enabled, EN_QSPI + JP_TGT_CS, JP_QSPI_IO1
  open): new program test/programs/spi (console mode).  Two hours of "flash answers 00" + a GPIO line test
  that only saw IO0 follow (TinyQV's GPIO does not drive uo5..7, so the test could not wiggle the others: a
  red herring).  The Saleae (CH0-3 lanes, CH4 SCLK, CH5 CS, saleae_capture.py + a CS-framed decoder in the
  scratchpad) showed MOSI `00 9f 00 00`: host bit 0 raised BEFORE the command byte was pushed -> START popped
  an empty FIFO B -> a 00 went out first.  Same shape in the page program (pushing while the FSM ran parked
  it at 5 bytes).  Fixed: first bytes before the host bit, the whole frame in FIFO B (SRAM) before it opens.
  Then everything passes: JEDEC EF 40 18, status 02/02, unique ID, 03h = 0Bh = 6Bh (quad data phase),
  erase + 64-byte page program read back on one lane and four, SCLK 30/15/7.5 MHz; 755 frames, 0 failures.
  Docs: README (SPI row + library row, FPGA count 15 -> 16), chromas.md (glance, summary, section),
  chroma_verification_log.md, info.md / prism.md row.  Uncommitted: test/programs/spi, test/spi.hex, docs.
- Local GL run on the submitted netlist DONE (started 20:05 UTC, ~4.5 h): TESTS=132 PASS=119 FAIL=2 SKIP=11.
  The 2 FAILs are test_sdadc / test_sddac: white-box Peek classes (dut.user_project.i_peripherals...) with no
  gate-level skip guard -> AttributeError on the hierarchy probe, not a logic failure; guards added in test.py
  (now 13 skips by design).  test_prbs, test_ps2_host_deb, test_cnt_paths, test_adpcm PASS (none were in the rs2
  log).  Logs: test/gate_level/gl_prism.log + gl_prism_results.xml (git add -f, *.log is ignored).  README
  verification table + chromas.md gate-level row / sddac / sdadc / prbs lines updated.
- JP_QSPI_IO1 fitted (user): run clean again (751 frames).  Then the chroma was changed so a parked frame
  resumes sending (EBh / 32h need the command on one lane and the address / data on four, in one frame):
  compiler facts learnt the hard way: a state has 2 conditional legs (+ stay / INC), a 3rd leg is silently
  dropped (only the last leg survives); state codes follow CASE ORDER, not the localparam values (a new state
  written in the middle of the case renumbered everything after it: the table row for RX_D held NEXT3's
  logic).  Result: NEXT_A -> NEXT2 -> NEXT3 -> NEXT_A ring, 17 states, NEXT3 last in the case; cocotb
  asserts "parked" as state in (2, 4, 16); new 32h-shaped frame in test_spi_master (PASS); firmware
  parked() = 3 states.  Board: all single / 6Bh paths still pass.  EBh / 32h FAIL with constant garbage:
  Saleae shows IO2 / IO3 at the pull-up level; GPIO walk (needs GPIO_OUT_SEL = 0xC0 at 0x800000C: uo6 =
  debug UART, uo7 = debug signal at reset!) moves IO0 / IO1 only; prism_test_routed.kicad_pcb: U10 gates 3
  and 4 have A and OE swapped (pins 9/10, 12/13) = BOARD ERRATUM, rework needed (not in DESIGN.md yet, that
  file is on branch prism-test-pcb).  test/programs/spi: QUAD_IN=1 (EBh / 32h tests, FIFO-B-on-flop-FIFO
  variant), LINE_LOOP=1 lane walk for the rework check.  All uncommitted.
- User reworked U10 (pins 9<->10, 12<->13), Arty re-programmed: lane walk 1/2/4/8, full spi run PASSES
  incl. EBh, 32h, flop-FIFO 32h, sweep with EBh: 774 frames 0 failures.  (One firmware slip on the way: the
  EBh read-back reused buf1 = the sweep's reference -> 9 bogus sweep FAILs, fixed.)  Docs updated: README
  rows, chromas.md, info.md / prism.md, verification log "after the rework" table.
- 2026-12-24 evening: the "SCLK to 30 MHz" was a FALSE POSITIVE (the sweep read address 0 = erased flash).
  Real table (firmware sweep on programmed data): 2-flop inputs 7.5 MHz only; raw inputs (CFG0[19:18]=2)
  15 MHz; 30 MHz one bit late on the FPGA (round trip 35-65 ns: unconstrained FPGA I/O routing + flash 6-7 ns; the 2-flop sync is the design's own, on silicon too; silicon ~15 ns).
  Docs corrected (README rows, chromas.md, info/prism.md, verification log section).
- NuttX QSPI lower half: arch/risc-v/src/tinyqv/tinyqv_qspi.c + tinyqv_qspi.h + tinyqv_spi_chroma.c,
  Kconfig TINYQV_QSPI (+FLASH_PART_KB, RAWBLOCK), bringup w25qxxxjv -> partition 2 MB -> smart -> SmartFS
  /mnt/flash, configs/flash defconfig, README section.  TinyQV trap: misaligned lh returns rotated bytes ->
  CONFIG_SMARTFS_ALIGNED_ACCESS.  NSH_MAXARGUMENTS 12 (time "cmd" quoting).  SMARTFS_MAXNAMLEN 32 for fstest.
  Results at 15 MHz: mksmartfs, mount, echo/cat/mkdir/cp, survive reboot; dd 64 KB write 7.8 s, read 1.4 s.
  (SmartFS: the user wrote it in 2014.)  All uncommitted (nuttx + apps untouched, design repo docs).
- 2026-12-24: chroma_i2c_master SCL/SDA swapped (SDA = line A uo1/ui2, SCL = line B uo2/ui0) so the user's 128x64 OLED (GND VCC SCL SDA) plugs into J_I2C (GND VPU SDA SCL); I2cSlave model got scl_out/sda_out; test_i2c_master re-run; docs (chromas.md, prism_interface.md). i2c_slave chroma keeps the board's native order.
- 2026-12-24 night: SCLK 30 MHz read question settled. Saleae: flash+board 4-8 ns. Vivado routed paths: cnt60 9.5 out + 21.3 in; constrained build qspi60 8.8 + 18.7 (board still fails 30 MHz); third build stopped by the user (FPGA has proved the chroma). Chip STA (rs2 netlist, OpenSTA, false path lifted): SCLK reg->port 2.7 typ, ui_in[2]->comm D 8.1 typ / 13.0 slow; TT mux round trip 20 ns (sky130 TT3.5 measurement, nothing for IHP) => 15 MHz is the dependable read speed on the chip too; 30 MHz = sample-shift chroma variant (not done). Docs/README/NuttX/memory corrected. The experiment xdc is in the scratchpad only; prism_arty.xdc restored, cnt60 bitstream reloaded.
- 2026-12-24 night: I2C master on the OLED (test/programs/i2c): worked first time at 100 kHz (display shows the picture, 98 ms per 1026-byte frame); NAK/read right only at 20 kHz = the board's 1 nF PS/2 debounce cap on line A's read-back (10 us); user confirmed the cap. 400 kHz writes ok at VPU 3V3, false NAKs at 5V. Bus recovery frame added. Docs updated (log, chromas.md, README, info/prism.md).
