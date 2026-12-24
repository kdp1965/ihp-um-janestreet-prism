# Quadrature encoder chroma on the Arty board (2026-12-23)

Branch `cnt-paths`, bitstream `fpga/arty_a7/build/prism_arty_cnt60.bit`
(the counter-paths RTL at 60 MHz, loaded since the ADPCM session), the
PRISM test board on the three Pmods.  The audio Pmod is off; the test
board's two encoder jumpers put the EC11 (36 detents, 18 pulses per
revolution, contacts to +3V3, 100 k pull-downs) on ui_in[0] = A and
ui_in[1] = B.

## Pins

ui_in is Pmod JC (`fpga/arty_a7/prism_arty.xdc`, since 2026-12-19: JA =
uo_out, JB = uio, JC = ui_in): ui_in[0] = JC pin 1 = FPGA U12, ui_in[1] =
JC pin 2 = V12, both with the FPGA's own PULLDOWN as well; ui_in[7] (JC
pin 10, U13) is the console UART rx with a pull-up (reads 1 at rest).
The chroma's fixed mapping (A = prism_in[0] = ui_in[0], B = ui_in[1]) is
the board's: no remapping needed.  `prism_arty.v` can override ui_in from
the bridge (`host_reg[15:8]` mask, `prism_eth.py ui_override`); the mask
is 0 here.

## The chroma (`chromas/chroma_encoder.v`, 5 states, one shard)

IDLE: when A differs from its latched copy (in_prev slot 12 = input 0,
CFG1 = 0, the latch strobe OUT_LATCH with LATCH2 = CFG0 bit 13), load
count1 from PRELOAD and latch A; DEBOUNCE_RISING / _RISING2: count count1
down, back to IDLE (re-latching) if A changes again before it reaches
zero; DECREMENT / INCREMENT: at zero, count2 -= 1 if A == B else += 1.
Both edges of A count, so one detent (one A pulse) = 2 counts, one
revolution = 36.  The position is count2 (8-bit, wraps; the host adds
the signed 8-bit difference).  No state sets host_irq: the chroma never
interrupts (the program counts CTRL[31] anyway; it stays 0).  The sim test
(`EncoderTest`, `test_encoder`) writes PRELOAD = 128 and HOST = 0 and reads
count2; the program does the same with PRELOAD = 18000.

## The program `test/programs/encoder/` (main.c, Makefile; `make` -> test/encoder.hex, 3.0 kB)

Register setup: CTRL 0, `prism_load_chroma(chroma_encoder, 32)`, CFG1 /
CFG2 / CFG3 / PRELOAD2 0, PINMUX = the chroma's 0x1FFFFF (no output
pins), PRELOAD = 18000, HOST byte 0, COUNTS 0, CFG0 = 0x2000 (LATCH2),
CTRL enable, interrupt clear.  **Debounce 300 us** = 18000 clocks at 60
MHz: an edge of A is accepted after A has held its new level that long;
EC11 bounce is < 100 us in practice (the datasheet's worst case 1-10 ms
would need a longer count - PRELOAD is 24-bit, up to 280 ms); at 5 rev/s
(180 edges/s) edges are 5 ms apart, so 300 us is 15x inside.  Output on
the debug UART (uo_out[6], 4 Mbaud): `ENCODER READY: ...` once (with the
chroma load error count, count2 at enable and 2 ms later, the state),
`pos=<signed delta from the baseline> raw=<count2> t=<ms>` on every
change, `alive t=<s> irqs=<n> changes=<n> pos= raw= si=` every 10 s.
Time from rdcycle (clk / 8 = 7500 per ms, wrap-safe).

Start-up: the chroma's latched copy of A is 0 at enable, so if A rests
high the first debounce period steps count2 once (seen: raw 0 -> 255,
pos=-1 at t=3 ms on the first run).  The program waits 2 ms after the
enable and takes the baseline then; the second run shows no step.

## Runs (knob untouched)

1. First build: READY, load errors 0; one step at t=3 ms (the start-up
   latch, above), then nothing for 20 s; `prism_eth.py read`: ui_in 0x83
   = A 1, B 1 (bit 7 = the UART rx idle).
2. With the 2 ms baseline: READY (raw at enable 0, after 2 ms 0), **no
   change in 25 s** (alive at 10 s and 20 s: irqs 0, changes 0, pos 0,
   raw 0, si 0); `prism_eth.py read`: ui_in 0x82 = A 0, B 1.
3. Through board_run.py (12 s, live): READY with raw at enable 0 and
   255 after 2 ms (A high at this enable: the start-up step, absorbed by
   the baseline), then no change (alive at 10 s: changes 0, pos 0).

So ui_in[1:0] do NOT read 0 at rest: the closed contacts pull the lines
to 3V3 against the 100 k and FPGA pull-downs, and an EC11's detents
alternate between AB = 11 and 00 (A 1 B 1 in run 1); A 0 B 1 in run 2
means the shaft sat between detents or was nudged between the runs (the
level change was not seen by the program, which was re-flashed in
between).  Either rest state is fine for the chroma: it reacts to edges
of A only, and the baseline is taken after the start-up settle.
Idle-clean: no spurious counts in 20 s with 300 us debounce.

## Commands

```
cd /Users/Ken2/projects/tiny_tapeout/ihp-um-janestreet-prism-wt-cnt
PY=/private/tmp/claude-503/s/224012637941/scratchpad/sdplotenv/bin/python   # has pyserial (the system python3 does not)
make -C test/programs/encoder
# flash + run, the debug UART for N seconds, printed when the time is up (board_test buffers):
$PY fpga/arty_a7/board_test.py test/encoder.hex debug N /dev/cu.usbserial-210319A288761 > /tmp/encoder.log
# the same, streamed line by line with timestamps while it runs (the ADPCM session's driver):
cd test/programs/encoder && $PY -u ../adpcm_play/board_run.py --hex ../../encoder.hex --seconds N | tee /tmp/encoder.log   # --no-flash to skip re-flashing
python3 fpga/arty_a7/prism_eth.py read        # ui_in byte: bit 0 = A, bit 1 = B (bit 7 = UART rx, 1)
```
Expected while turning: clockwise or counter-clockwise gives pos +2 / -2
per detent (which sign is which is to be seen on the board: count2
decrements when A == B after an A edge).  36 per revolution.
