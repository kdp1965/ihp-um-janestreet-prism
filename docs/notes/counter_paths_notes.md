# Counter paths: the RTL behind the arithmetic chromas (2026-12-23)

Raw material for a write-up, not the write-up.  Branch cnt-paths, uncommitted.

## Why

Three chromas written the same day (IMA ADPCM, sigma-delta ADC and DAC, PRBS
tester; docs/notes/chroma_*_notes.md) hit the same three walls:

1. a number in a counter could not reach comm, so not the FIFO, the host's
   DMA or a DAC;
2. a number in comm (a FIFO byte) could not reach a counter;
3. the only arithmetic was counting by one: the ADPCM decoder cost one clock
   per LSB the predictor moved (36 to 61454 clocks a sample), real time at
   8 kHz only for quiet material.

## What was added (docs/prism_interface.md 4b.14)

All in the CRC register's counter mode (CFG3[10]) and the count1 load, on
existing output bits (all 21 were allocated), so no STEW change:

| path | how | cells (cmos5l typ, standalone) |
|---|---|---|
| count += / -= count1 | OUT_CRC_CLEAR with OUT_CRC_UPDATE / OUT_LOAD_CRC | 54 |
| export comm <= count byte | OUT_LOAD_CRC with OUT_CRC_UPDATE, byte by the K_SEL bits | in the above |
| count1 <= comm | CFG0[4], OUT_COUNT1_CLEAR_LOAD, K_SEL0 = shift in as the low byte | ~40 |
| IMA step ROM | CFG0[3], OUT_COMM_LOAD with OUT_K_SEL1, one ROM for both shards | 209 / 1896 um2 |
| acc8 | CFG0[5]: adds wrap at 8 bits, crc_ok = the carry | ~12 |

Estimate 263 cells / 2435 um2 for ROM + add; in the hardened tile the
synthesis area grew 1.3 % (580k vs 573k um2) and the placed cell count
3.2 % (42910 vs 41563), hold buffers included.

## What it bought

- ADPCM (chroma_adpcm.v, 30 states): bit-exact, 23 clocks per sample worst
  case, 16 mean, independent of the step; 326x margin at 8 kHz, 54x at
  48 kHz; nibbles from the FIFO (TX DMA), one interrupt per sample for the
  16-bit result at CRC.  Was 41864 worst / 2143 mean with the host supplying
  the step.
- Sigma-delta DAC (chroma_sddac2.v, 5 states): a true first-order modulator,
  the accumulator adds the sample every clock, 60 Mb/s PDM.  1 kHz at
  8 kS/s: in-band error 83.5 dB below the signal (PWM 40.4), energy at
  230-240 kHz -42.7 dB (PWM +0.3: the carrier), shaped noise 1-10 MHz
  -9.9 dB total.  The 8-bit samples floor the SNR at ~50 dB.
- ADC (chroma_sdadc2.v, 6 states): the window count leaves through the FIFO
  (2 bytes per window), so the RX DMA can land conversions in PSRAM; 1018
  counts/Vdd fit vs 1019 ideal, 42 back-to-back windows with no gap.

## Harden (latch4_usb recipe, LibreLane 3.1.0rc1 Docker)

Run cnt (first RTL): GRT overflow 1599 (ref 142), straddle screen 0, DRT
closed at pass 16 then two antenna series (27, 31); route DRC / KLayout /
LVS / antenna 0, IR drop 0.30 mV, hold fast +0.054 (ref +0.023); typ setup
-0.239 ns at 14.5 ns, 5 endpoints, all crc_value[29..31]: the strobes are
the FSM's Mealy outputs (input -> LUT -> output -> strobe) and the full
32-bit add sat after them.  Still 1.9 ns inside the 60 MHz spec clock.
Fix: form value +/- 1, value + addend, value - addend early from the
registers and select late (prism_crc.v).  Run cnt2 = that RTL, same recipe.

## Open

- A sample has no path between the shards except the host or the DMA chain
  (FIFO A drains into FIFO B): a decoder + DAC player is host-assisted at
  one read and one write per sample.
- acc16 (16-bit accumulator) is a mask change if 16-bit samples into the
  modulator are wanted.
- A count1 <= ROM direct load would save 2 clocks per ADPCM term.
- The PRBS chroma was not reworked (it did not need these paths).
