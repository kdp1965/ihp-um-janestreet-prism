# Chroma verification log

A running record of how each chroma is verified beyond its cocotb tests: on
the Arty A7 FPGA build, under NuttX, on real peripherals.  Newest entries at
the bottom of each chroma's section.  Each entry says what was run, what was
measured, and what was concluded; a conclusion that later turned out wrong
stays, marked RETRACTED, with a pointer to what replaced it.

## The test set-up

| Piece | What it is |
|---|---|
| FPGA | Arty A7-100T, `fpga/arty_a7`, built on the build server (`make bit CLK_MHZ=n`), loaded over JTAG with openocd (volatile: reload after a power cycle) |
| Memories | the real QSPI Pmod (flash + two PSRAMs) on JB (the uio Pmod since 2026-12-19; JC before); the bridge sets it up for TinyQV and restarts the chip (`prism_eth.py run`) |
| Host link | Ethernet bridge at 192.168.1.200 (`prism_eth.py`): flash write, pin status, checker read-back |
| Console | TinyQV's UART TX tapped inside the FPGA to the USB-UART, so it survives a chroma taking uo_out[0] |
| Software | NuttX, `janestreet-prism:vga` configuration (tinyqv branch of the nuttx forks), or a bare-metal program from `test/programs` |

How the FPGA build differs from the chip, which matters when a result
differs from simulation:

- **CFGMEM macros** (the PRISM state tables): the behavioural models in
  `src/user_peripherals/cfgmem` (`cfgmem.v`, `cfgmem_left.v`,
  `cfgmem_left_sram.v`), read as they are.  Storage is level-sensitive
  (`always @*` with write-row enables, a shift down the rows), so Vivado
  infers real latches (LDCE) for them; the read is combinational
  (`EN0 ? cfgmem[A0] : 0`, bypass mux).  Same behaviour as the macro, but
  the latch outputs are not ordinary timing start points.
- **Shard configuration registers**: flops (`SYNTH_FPGA`) instead of latches.
- **SRAM FIFO macros**: `fpga_sram.v`, a block RAM with the macro's ports
  (synchronous write, registered read one clock after `A_REN`).
- **TinyQV**: `tinyqv_fpga.v` replaces the latch register file and counters
  with flop versions.
- **Timing**: the build has never met 60 MHz (see the VGA section).

## Measuring tools

- `fpga/arty_a7/vga_check.v` (in the FPGA top, read with
  `PrismEth.vga_check()`): per frame, the shortest and longest hsync period
  in clocks, the line count, the sum of the 6-bit colour over every clock, a
  16-bit signature of the colour at every clock, and counters of frames and
  of frames whose signature changed.
- Diagnostic pictures, each with a known colour sum:
  all white; a per-row gradient (every line one colour); column bars; one
  white column swept across (`P0..P159`); one white row swept down
  (`R0..R119`).  A uniform row hides any error that moves bytes within a
  line; a single column exposes it.
- The standalone NuttX simulation bench (iverilog, the chip RTL with the
  behavioural SRAM and QSPI models): console decoder, typed commands,
  interrupt trace, and a per-line run-length capture of uo_out.
- `test/irq_store_repro/` (minimal TinyQV interrupt reproducer judged by the
  pins, seconds per run at RTL: `run.sh stock|rtl|gl "<instructions>"`).  The
  first, RTL-probing version of item 3 lived in the session's scratch
  directory and is not kept.

## VGA (chroma_vga_ln + chroma_vga_px), 160 x 120 RGB222 on the Tiny VGA Pmod

Pmod on Arty JB, mapped to uo_out.  NuttX frame buffer driver
`tinyqv_vga.c`; the line interrupt is served by a fast handler outside
NuttX's critical sections (`CONFIG_TINYQV_HIPRI_IRQ`).

### 2026-12-11

1. **Sync timing, 60 MHz: PASS.**  1908 clocks per line (31.45 kHz), 525
   lines, steady, at boot and under load.
2. **System hang with the display on: root-caused, worked around.**  Any
   `ps` hung the board.  Found in RTL simulation: TinyQV accepts an
   interrupt during the first write of a multi-register store (`sw2`,
   Zilsd), leaves `data_continue` set, and sits at pc 8 forever
   (`src/tinyQV/cpu/cpu.v` line 181; same line in upstream TinyQV).  NuttX
   itself was built without Zilsd, but the toolchain's libgcc 64-bit divide
   was not.  Workaround: own 64-bit divide routines (`tinyqv_div64.c`), no
   double floats, and a check that the image has no `sw2 / lw2 / sw4 / lw4`.
   With it: `ps`, `getprime`, `fb` all run on the board.
3. **Proposed core fix, reproducer only.**  Adding `!stall_core` to the
   interrupt-accept condition:

   | loop body | stock core | patched |
   |---|---|---|
   | `sw2` | hang after 6 interrupts | 2,000,000 clocks, 5,429 interrupts, no hang |
   | `lw2; sw2` | hang after 8 | no hang |
   | `lw2` | no hang | no hang |
   | `sw; sw` | no hang | no hang |

   Not checked: stored data after an interrupted `sw2`, `sw4`, the core's
   own regression suite.  The tree is unpatched.
4. **Picture content on the board, 60 MHz: FAIL.**  Colour bars: sum
   18,599,220, expected 22,403,304 (83 %).  On a monitor: sync is good, the
   bars interleave at their edges like comb teeth, the edges slightly
   slanted.
5. **Narrowing it down on the board.**

   | picture | result |
   |---|---|
   | all white | exact |
   | per-row gradient | exact |
   | single white row, swept (111 rows read) | every row exactly 1.000 of expected |
   | column bars, no frame | 97.8 % (111 per source line short) |
   | single white column, swept | columns 0-32 show 0.25 of expected; later columns 1.0 to 1.75, in steps of 0.25 |
   | frame buffer read back by the CPU | correct |

   So: geometry, line sequencing and the frame buffer are right, and no
   bytes move between lines.  Within a line, the four showings disagree:
   early bytes are shown in one showing only, later bytes more than four
   times.  That is the SRAM FIFO's replay path, not the software's data.
6. **Same image in RTL simulation: PASS.**  Two frames captured clock by
   clock: every bar 180 clocks, the white frame intact, sum 22,403,304 both
   frames.  The chip's logic with ideal memories is right; the fault is in
   what differs on the FPGA.
7. **FPGA timing.**  The 60 MHz build misses setup by 2.1 ns; the worst
   paths all end at the read / write enables of the two SRAM FIFO block
   RAMs (22 logic levels from the PRISM configuration and state through the
   FSM outputs to the FIFO).  Earlier placement sweeps: -2.3 to -2.7 ns.
8. **50 MHz build: inconclusive.**  It still misses setup on the same paths
   (-0.9 ns).  Colour bars 82.7 % of expected, the column sweep the same
   shape as at 60 MHz.  RETRACTED: "the same error at a different clock
   rules out timing" - the build did not meet timing either, so it rules
   nothing out.  A missed read enable in replay would redisplay the previous
   word of the same line, which fits item 5 (errors stay within a line, a
   uniform line hides them).
9. **40 MHz build: meets timing (+0.38 ns), picture still wrong.**  Colour
   bars 78-82 % of expected, and now changing from frame to frame.  FPGA
   setup timing is therefore not the cause (items 7 and 8 explain nothing;
   the 60 MHz violations are real but are a separate matter).
10. **Single pixel, 40 MHz.**  One white byte in the whole frame buffer,
    for each of rows 0-15:

    | column | pixel-showings seen (4 expected) |
    |---|---|
    | 10 | 1, every row |
    | 70 | 1 on most rows, 6-7 on some |
    | 150 | 5-9 |

    On the monitor the pixel appears in several places.  So the effect is
    per showing, not per source line: one showing is right (presumably the
    first, straight from the DMA copy), and in the replays early bytes of
    the line are gone and late bytes appear several times.  Bytes are being
    duplicated inside FIFO B during replay.
11. **No-replay variant, 40 MHz: inconclusive.**  Each line fetched and
    shown once (replay off, count3 limit 0, 120 active lines): 165 lines per
    frame as expected, but the sum is 52 % and the signature changes every
    frame.  At 40 MHz a line is 1272 clocks and the handler plus the copy
    probably cannot keep up with one request per line, so this says nothing
    about the replay path.
12. **Simulation of the FPGA's source configuration: running.**  The NuttX
    bench compiled as Vivado reads the design (`SIM` + `SYNTH_FPGA`,
    `fpga_sram.v`, `tinyqv_fpga.v`, the behavioural CFGMEMs) instead of the
    chip configuration of item 6.  If it reproduces the fault, the cause is
    in those source differences and can be traced; if it is clean, what is
    left is the real QSPI memories or something only synthesis does
    (inferred latches, the block RAM mapping).

13. **FPGA-configuration simulation: clean** (two frames, sum 22,403,304).
    The source differences of the FPGA build are not the cause.
14. **FIFO B occupancy read by the CPU while the picture runs** (100,000
    samples per line of output, a busy polling loop):

    | build | min | max | notes |
    |---|---|---|---|
    | 40 MHz | 56-65 | 100-132 | never 160 |
    | 60 MHz, first 100k | 160 | 173 | 98.5 % of samples exactly 160 |
    | 60 MHz, second | 148 | 161 | |
    | 60 MHz, third | 105 | 118 | |

    A healthy FIFO holds exactly 160 bytes through the three replays.  On
    the board it starts at 160 and loses bytes while the CPU is busy.  A
    ring shorter than a line, popped 160 times, repeats its late bytes:
    that is item 10.  The picture seen at idle is the damage done during
    boot.
15. **Found in the RTL simulation after all: the fault needs CPU load.**
    The simulation of item 6 went on to type `ps`: frames 0-3 are exact,
    frame 4 breaks at screen line 296 (source line 65, second showing) and
    every frame after it stays wrong (sum 18.7 M, the board's 83 %).  At the
    break the ring holds bytes 32-127, 0-31, 156-159: the copy of line 65
    was still arriving when its first showing began re-pushing, the two
    interleaved, and 28 bytes of the copy were lost.  So this is not an FPGA
    artefact: a late TX DMA copy (late interrupt service, or the copy
    starved on the QSPI bus) breaks the replay permanently, because nothing
    ever restores the FIFO to exactly one line.
    RETRACTED: items 6 and 13's reading that "the chip's logic is right and
    the fault is in what differs on the FPGA".  Those runs were idle.
16. **Running:** the same simulation with an event log around the break
    (interrupt taken / entered / mret, mstatus.MIE, DMA activity, hsync) to
    see what delayed the copy.

17. **Where the bytes are lost.**  `prism_txdma.v`: the tap pauses in a
    re-push clock (`fifo_hold`), but the copy engine loads the next PSRAM
    word on the assumption that the 4-byte word register has drained ("the
    word register is empty by now").  A paused tap leaves a byte in it and
    the next word overwrites it.  The header states the assumption; the
    copy was never meant to overlap a replayed showing.
18. **RTL prototype (FPGA worktree, uncommitted; the RTL is still open
    until the competition entry, deadline 2027-01-18).**
    - `prism_sram_fifo.v`: replay by rewind instead of re-push.  A pop with
      `repush` high reads the byte and keeps it (read pointer on, count
      unchanged, so the writer cannot overwrite it); when `repush` falls the
      read pointer returns to the oldest byte held (`wr_ptr - count`).  A
      new 12-bit `avail` counter (bytes left to pop) drives `empty`.  Pushes
      are free at any time and queue behind the line being replayed, so a
      late copy can no longer mix with it or be lost.
    - `prism_periph.v`: `txd_hold` tied low (the replay no longer pushes).
    - `tinyQV/cpu/cpu.v` line 181: `!stall_core` in the interrupt-accept
      condition (item 3).
    - No register, chroma or software change: CFG3[29] and cond_out[0] mean
      what they did.
    `vga_verify` (cocotb, every pixel of two frames at the 2400-clock line):
    PASS, 7 of 7 program checks.
    Not yet run: the rest of the test suite against these changes, the
    synthesis area delta, a harden.
19. **Running:** the 60 MHz FPGA build of item 18.
20. **What delayed the copy (trace of item 16, old RTL, 60 MHz).**  From
    the request (the hsync before the fourth showing) the copy has 2295
    clocks until the next line's first showing starts popping.

    | | good request | the one that broke the picture |
    |---|---|---|
    | request to handler entry | 3 | 1139 |
    | handler entry to copy start | 363 | 355 |
    | copy (five 32-byte bursts) | 919 | 919 |
    | request to copy done | 1293 | 2421 |

    The 1139 clocks: the request arrived while NuttX's exception exit had
    interrupts globally off (487 clocks from `csrc mstatus` to `mret`, the
    register restores from PSRAM), and at the `mret` the UART TX interrupt
    was also pending and has priority by its lower number, so NuttX's
    exception entry ran first and kept interrupts off for another 753
    clocks before re-enabling.  So the copy is not starved on the bus (919
    clocks, always), the fast handler is not slow (about 360 to start the
    copy); the two masked windows of the NuttX exception path are each a
    large part of the 1000 clocks of slack, and together exceed it.
    Software levers, independent of item 18: shorten the masked windows;
    request one showing earlier (needs item 18).
21. **Program regression against item 18** (cocotb, RTL): `vga_verify`,
    `txdma_verify`, `dma_verify`, `ethtx_verify`, `ethloop_verify`,
    `ethring_verify`, `cfgmem_verify`, `sdk_check`: all PASS.
22. **First FPGA build of item 18 (60 MHz, -2.11 ns): NuttX broken.**
    Sync present, picture black; the plain `nsh` image prints its banner
    and prompt and then answers nothing.  Not the FIFO: the plain image
    does not use it.  The `!stall_core` form of the core fix is too broad.
    `stall_core` is also true whenever no instruction is valid, and the
    original condition takes interrupts there (after a flush, waiting for
    the fetch); with the term added the core decodes the next instruction
    instead, while the parallel `early_branch / is_ret` chain (cpu.v line
    221, which still sees "interrupt being taken") suppresses the early
    branch of a `jal` or `ret` decoded in that clock.  This reading is from
    the source, not yet from a waveform.  The reproducer and the program
    tests did not catch it: none takes an interrupt at a fetch boundary
    with a jump next.
    RETRACTED: item 3's "proposed core fix" in its `!stall_core` form.
23. **Narrowed core fix.**  `mem_op_busy = instr_valid && (is_store ||
    is_load) && !no_write_in_progress`; the interrupt-accept condition gets
    `!mem_op_busy` instead of `!stall_core`, so with no instruction valid
    the behaviour is the original.  Reproducer: `sw2` and `lw2; sw2` run
    2,000,000 clocks, 5,429 interrupts, no hang.
24. **NuttX in simulation on items 18 + 23: PASS.**  Boot, two idle
    frames, `ps` typed and run to completion: 12 frames, every one sum
    22,403,304 and identical line for line (the old RTL broke in frame 4 of
    the same run).
25. **On the board, 60 MHz build of items 18 + 23 (-2.0 ns): PASS.**

    | check | result |
    |---|---|
    | colour bars after boot | sum 22,403,304 of 22,403,304, 1908 clocks, 525 lines |
    | after `uname`, `free`, `ps` | same sum and signature, no frame changed |
    | `getprime` in the background, 6.5 s | 0 frames changed |
    | `fb` example | runs, picture stable afterwards |
    | picture (`CONFIG_TINYQV_VGA_PICTURE`, 160 x 120 dithered) | sum 17,345,664 of 17,345,664 |
    | picture under `getprime`, `ps`, `free`, and 20 s later | same sum and signature, no frame changed |

    On the monitor: confirmed by eye for white (item 4's monitor); bars and
    picture still to be looked at.
26. **Harden** (main checkout, the three RTL files copied in, uncommitted;
    the nix shell's LibreLane 3.0.2).
    - First launch, stopped after global placement and kept as
      `runs/rewind_noart`: I took the committed `src/config.json` for the
      recipe.  Its step list has no chip art and no anchored placement, so
      it is not the submission candidate's recipe (that is `art_fix`,
      `local_build` commit 14d58cc: Classic flow, Calvin on bare oxide, the
      vga3 anchor table, 14 ns).
    - Tag `rewind`: the art_fix recipe unchanged, so the RTL is the only
      difference from `art_fix`.

    | | art_fix | rewind |
    |---|---|---|
    | synthesis cells / area (um2) | 23,630 / 354,371 | 24,051 / 359,432 (+421, +1.4 %) |
    | registers pinned by the anchor table | 3531 of 3534 | 3531 of 3560 (26 new ones free, in the two SRAM FIFOs) |
    | global placement congestion / inflation | 1.2838 / +19.73 % | 1.3034 / +20.18 % |

    `rewind`, continued:

    | | art_fix | rewind |
    |---|---|---|
    | global routing overflow (Metal2 / 3 / 4 / total) | 2762 / 16302 / 1166 / 20230 | 2018 / 16647 / 864 / 19529 |
    | post-GRT timing repair | 193 buffers, 547 resized | 200 buffers, 469 resized |
    | detailed routing, iterations 1-8 | 45457 20127 18155 5234 1908 964 497 395 | 59627 26436 23934 9659 6036 4428 3824 3458 |
    | iterations 9-16 | 331 233 117 109 90 75 75 58 | 2925 2548 2385 2342 2287 2238 2132 2118 |
    | Metal4 shorts in the iteration-8 report | 7 | 2340 |

    Stopped at iteration 17 (`drt_status.py --stop`): frozen.  Of the 216
    Metal4 violation boxes in the iteration-12 report 212 are the same boxes
    as in iteration 8.  They are signal nets against the SRAM macros'
    obstruction and the VPWR / VGND stripes: nets between the channel that
    lies between the two SRAMs (x 3-420, y 196-340 um, where the FIFO logic
    is) and the logic to its right (x 490-620), e.g. SRAM[1]'s new
    `repush_d` flop was placed at x 543 with loads at x 200.  The global
    router saw no more overflow than in `art_fix`; the detailed router could
    not get the extra nets through the mouth of that channel.  Verdict: the
    change as built (replay logic in both SRAM FIFOs, +421 cells, 26 free
    registers) does not route on this recipe.
27. **Lighter build.**  `prism_sram_fifo.v` parameter `REPLAY`: the `avail`
    counter and the rewind exist only in the last SRAM FIFO (shard 1's, the
    one the TX DMA fills); in the other `repush` is ignored.  A functional
    reduction: CFG3[29] no longer replays on shard 0 (it did by re-push, for
    host-pushed data only).  `vga_verify` and `ethloop_verify`: PASS.
    Harden `rewind2`, same recipe: synthesis 23,804 cells / 356,814 um2
    (+174 cells, +0.7 % over `art_fix`).  The anchor table pins 3519
    registers: SRAM[0]'s 12 `cnt` flops lost their names in synthesis (the
    `avail` alias) and are placed freely, with the 13 new ones.  Running.

    `rewind2` result: stopped at iteration 9, the same failure.

    | | art_fix | rewind | rewind2 |
    |---|---|---|---|
    | global placement congestion / inflation | 1.2838 / +19.73 % | 1.3034 / +20.18 % | 1.2817 / +18.84 % |
    | global routing overflow | 20230 | 19529 | 18130 |
    | detailed routing, iterations 1-4 | 45457 20127 18155 5234 | 59627 26436 23934 9659 | 55690 24122 22495 8639 |
    | iterations 5-8 | 1908 964 497 395 | 6036 4428 3824 3458 | 3969 3076 2588 2430 |
    | Metal4 shorts at iteration 8 | 7 | 2340 | 1923 |

    Lesson: on this tile the global-routing overflow says nothing about
    this failure; the Metal4 short count in the iteration-4 report does
    (27 in `art_fix`, 2902 and 2233 in the two that failed).
28. **Why, from the placements.**  In `art_fix` the FIFO's pointers
    (`rd_ptr`, `wr_ptr`, the cache) sit inside the channel between the two
    SRAMs (x 190-360 um) and its byte counter `cnt` outside it by the shard
    logic (x 525-570).  The first rewind computed the rewind target as
    `wr_ptr - cnt` and derived `empty` and `same_word` from a second counter
    kept with `cnt`: a 12-bit bus into the channel for the subtract and its
    result onto `rd_ptr`, about 25 new nets through the channel's mouth,
    which had no room for them.  Halving the logic (item 27) did not change
    that.
29. **Restructured FIFO** (replaces items 18 and 27's FIFO; `REPLAY` still
    only in the last SRAM).  Two halves that share two signals:
    - by the read pointer: `mark`, the read pointer when `repush` rose; the
      rewind loads it back.  No arithmetic.
    - by the counter: `kept`, the bytes read and kept; `cnt` is again
      "bytes left to pop" exactly as in the original (so `empty` and
      `same_word` are the original logic), the rewind adds `kept` back, and
      `count = cnt + kept` is what the SRAM holds (host, DMA room, `full`).
    - crossing: `rewind` and the level of `repush`.
    Synthesis 23,796 cells / 356,860 um2 (+166 cells, +0.7 %).  All 3531
    table registers pinned again (the names are the original ones); 24 new
    registers free.
30. **Verification of item 29's RTL (with item 23's core fix).**

    | check | result |
    |---|---|
    | program tests (cocotb): `vga_verify`, `txdma_verify`, `dma_verify`, `ethtx_verify`, `ethloop_verify`, `ethring_verify`, `cfgmem_verify`, `sdk_check` | all PASS |
    | NuttX in simulation: boot, two idle frames, `ps` typed | 12 frames, all sum 22,403,304, no line differs |
    | board, 60 MHz build (-2.27 ns): colour bars at boot, after commands, under `getprime`, after `fb` | PASS, 0 frames changed |
    | board: picture at boot, under load, 20 s later | 17,345,664 of 17,345,664, same signature |

31. **Harden `rewind3`** (item 29's RTL, the `art_fix` recipe).

    | | art_fix | rewind3 |
    |---|---|---|
    | global placement congestion / inflation | 1.2838 / +19.73 % | 1.2626 / +15.35 % |
    | global routing overflow (Metal2 / 3 / 4 / total) | 2762 / 16302 / 1166 / 20230 | 2983 / 15847 / 1186 / 20016 |
    | post-GRT timing repair | 193 buffers, 547 resized, 2 hold endpoints | 131 buffers, 361 resized, 31 hold endpoints (7 hold buffers) |
    | detailed routing, iterations 1-4 | 45457 20127 18155 5234 | 47284 20932 19436 5106 |
    | Metal4 shorts in the iteration-4 report (of all) | 27 (of 1908) | 466 (of 3020) |

    Between the baseline and the two failures (2233 and 2902 Metal4
    shorts at this point).  Running.
32. **Double buffering and an animation (software only, on item 29's
    bitstream).**
    - Driver: two frame-buffer pages 16 DMA slots apart (248 virtual
      lines, pages at lines 0 and 128); the fast line handler takes
      `g_vga_first` when it wraps from a frame's last line, so a page flip
      takes effect between frames; `FBIOPAN_DISPLAY` writes it and returns
      when the handler has taken it.  Handler cost: one load instead of a
      constant at the wrap, three more instructions per slot boundary.
    - `apps/examples/vgademo`: three 16 x 16 shaded balls with masks bounce
      over the arch picture above a 7-row rainbow text scroller; each frame
      is drawn in the hidden page (restore what that page's last frame
      drew, draw, pan).
    - On the board: `vgademo 900` runs at 59.9 frames/s (every frame makes
      its flip); drawing alone takes 11.9 ms a frame (84 frames/s
      unsynchronised with `single`), of which the band is 4.8 ms and the
      balls 7.3 ms.  First version: the band took 8.0 ms (it kept four
      column bytes and seven colours in stack arrays, a PSRAM read each),
      15.3 ms a frame, and the double-buffered run averaged 47.9 frames/s
      (frames alternately making and missing the flip).
    - Sync timing stays 1908 clocks / 525 lines throughout; the picture is
      static again after the program ends; `ps` afterwards is normal.
    - Not verified by measurement: the absence of tearing itself.  The
      checker's per-frame sum and signature cannot tell a torn frame from
      a whole one; it follows from where the flip happens, and it is to be
      looked at on the monitor (`vgademo 900` against `vgademo 900 single`).

33. **Demo: two backdrops, a host-side model, movies.**
    - `vgademo` now has two backdrops (the arch, a candle) and wipes from
      one to the other, a line a frame, each time the message has gone
      round; each page tracks how far its own copy of the wipe has come.
    - `apps/examples/vgademo/render.py` computes what each frame displays
      from the same data and rules.  Checked against the board's checker
      (pixel-byte sum of the frame left on screen = checker sum / 36):

      | run | frame on screen | model | board |
      |---|---|---|---|
      | `vgademo 900` (one backdrop) | 899 | 454,795 | 454,795 |
      | `vgademo 1260` | 1259, the wipe at line 59 | 302,842 | 302,842 |
      | `vgademo 1400` | 1399, second backdrop | 81,939 | 81,939 |
      | `vgademo 2600` | 2599, first backdrop again | 454,595 | 454,595 |

    - Frame rate with the wipe: 59.9 frames/s (1260 and 1400 frames).  A
      first version of the wipe ran at 31.6: the ball restore had taken a
      seventh argument and a per-row choice of source, which put its loop
      state on the (PSRAM) stack; split into a five-argument row copy it
      is back to 11.9 ms a frame.
    - Movies of the whole sequence (2521 frames, 42 s) in
      `apps/examples/vgademo/media/`, rendered by the model, not captured.
    - Board note: opening the USB serial port resets the FPGA design
      (`ck_rst` is driven by the USB-UART's auto-reset through the jumper
      by the reset button).  Opening with DTR / RTS inactive does not
      prevent it on macOS.  A running program can be observed through the
      Ethernet bridge only, unless the jumper is removed.

34. **Harden results for item 29's RTL** (the `art_fix` recipe, LibreLane
    3.0.2 from the nix shell).

    | run | change from `art_fix`'s recipe | result |
    |---|---|---|
    | `rewind3` | none | first routing pass ended at 32, never closed; stopped by hand after 170 iterations in all |
    | `rewind3_d56` | PL_TARGET_DENSITY_PCT 56 | 831 Metal4 shorts at iteration 4; stopped by hand at iteration 52 with 272 |
    | `rewind3_d58` | PL_TARGET_DENSITY_PCT 58 | **clean, RUN EXIT 0** |

    `rewind3`'s residue: six CPU register-file nets from flops pinned in the
    channel between the SRAMs to muxes placed above the upper SRAM, and one
    SRAM data-out pin; one instruction-counter bit pinned at (164, 275) with
    its loads at (430-520, 570) is among the worst nets of every failed run
    and has the same geometry in `art_fix`.  The anchor table pins 313
    registers in that channel, 62 of them CPU / TinyQV registers.

    `rewind3_d58` against `art_fix`:

    | | art_fix | rewind3_d58 |
    |---|---|---|
    | Metal4 shorts in the iteration-4 report | 27 | 31 |
    | first routing pass | 0 at iteration 41 | 0 at iteration 49 (2 from iteration 22 to 48, one Metal2 spacing spot) |
    | after the antenna repairs | 3808 -> 0 in 10, 188 -> 0 in 4 | 9626 -> 0 in 15, 1458 -> 0 in 6 |
    | routing DRC / KLayout DRC / LVS / antenna nets | 0 / 0 / 0 / 0 | 0 / 0 / 0 / 0 |
    | instances / utilization | 72,332 / 69.95 % | 72,391 / 70.24 % |
    | wire length (um) | 2,591,577 | 2,531,343 |
    | setup slack, slow corner, 14 ns clock | -6.784 ns (915 endpoints) | -6.446 ns (786) |
    | setup slack, typical / fast | +0.230 / +0.990 ns | +0.575 / +1.114 ns |
    | hold slack, fast / typical / slow | +0.084 / +0.256 / +0.550 ns | +0.085 / +0.259 / +0.531 ns |
    | Magic illegal overlaps (the waived SRAM band stripes) | 60 | 80 |
    | worst IR drop | 0.44 mV | 0.84 mV |

    Not promoted: `local_build` is still `art_fix`.
35. **Checks on `rewind3_d58`'s result.**
    - Illegal overlaps, 80 against 60: the same 20 stripe positions and the
      same two bands (the SRAM abstract's Metal4 keep-out bar on each SRAM,
      the waived case of the config's //illegal_overlap note), covering the
      same extent; Magic reports the upper band as two boxes a stripe here
      and one in `art_fix`.  Nothing new.
    - Gate-level `vga_verify` on `final/nl` (unit delay, the PDK's cell
      models, the CFGMEM netlists, the behavioural SRAMs): PASS, 7 of 7
      program checks, every pixel of two frames.  12 minutes.
    - Gate-level interrupt reproducer.  The reproducer of item 3 probed RTL
      signals; `test/irq_store_repro` judges by the pins (the handler's count on
      uo_out[5:2], a hang = the flash not selected for 4000 clocks, and with
      `+pair` the two words of the stored pair checked at the end of every
      PSRAM A write).  300,000 clocks, 816 pulses each:

      | loop body | stock RTL | patched RTL | netlist |
      |---|---|---|---|
      | `sw2` | hang at the first interrupt | 816 taken | 816 taken |
      | `addi a0; addi a1; sw2` with `+pair` | hang | 816 taken, 975 writes consistent | 816 taken, 975 writes consistent |
      | `lw2; sw2` | - | 816 taken | 816 taken |
      | `sw; sw` | 816 taken | - | 816 taken |

      This also closes item 3's open point about the stored data after an
      interrupted `sw2`.  Still open there: `sw4`, the core's own
      regression suite.
    Not done on this netlist: the Tiny Tapeout precheck, the other program
    tests at gate level, timing-annotated (SDF) simulation.

36. **Promotion of `rewind3_d58` (2026-12-12).**  Before the push: the
    whole RTL suite the GitHub test job runs (`make` in test/: basic 8,
    programs 1 + 2, PRISM 44, CFGMEM 1, UART) on the new RTL, 56 of 56.
    The precheck and the gate-level job run on GitHub with the push.  Not
    repeated for this run, unlike art_fix: `check_power_grid` on the final
    DEF, and the timing replay at the 14.5 ns / 5 % derate sign-off
    settings (the run itself was at 14 ns without derate, like art_fix's).

37. **Outside view and the console line (2026-12-12).**  The Arty's VGA pins
    jumpered to the Tiny Tapeout demo board's ui_in (RP2350 GPIO 17-24), and
    the demo board's uo_out[3] (GPIO 36, UART1 TX) to the Arty's JA pin 10
    (ui_in[7], the console's rx); the breakout FPGA loaded with
    `fpga/tt_breakout_hiz` so it drives nothing (the factory test mirrors
    ui_in onto uo_out and garbled the console until then).
    - `tools/vga_snoop_rp2350.py` (PIO at 120 MHz = 18 cycles a pixel,
      line-locked to hsync, DMA): both syncs low-going, hsync 24.5 pixels,
      line 212, back porch 18, vsync 2 lines, active lines 35-514 from the
      start of vsync; the bars exactly 20 pixels each with clean edges; with
      the demo running, the three replays of all 120 source lines identical
      to the first showing (0 of 360 differ).
    - Console line: NuttX with `CONFIG_TINYQV_VGA_CONSOLE` shows a 121st
      source line (lines 515-518, the front porch cut from 10 lines to 6)
      carrying up to 108 bytes a frame of what the serial driver sends;
      `tools/vga_console_rp2350.py` decodes it.  A session of `help`, `ps`
      and `vgademo 500 &` typed through GPIO 36: 3501 bytes, identical to
      the Arty's USB console byte for byte, 0 bad and 0 lost lines, every
      frame captured (1317 in 22 s).  `vgademo 600` alone: 59.8 frames/s
      (59.9 without the console line).  A receiver that opens late sees the
      last line once more (it cannot know it is old).
    Not checked: a monitor's reaction to the lit line in the front porch
    over time, output faster than the line carries for long (the serial
    driver is held off; only the cases above ran), `up_putc` / syslog
    output (not routed to the line).

38. **The console line on a monitor (2026-12-12).**  On a real monitor the
    line of item 37, directly under the picture, was on the screen.  Moved
    to the start of the frame: the console line first, then seven black
    source lines, then the picture (the handler walks the eight blocks of
    one slot before the page; `VGA_CON_BLOCK` picks which block is the
    console line).  Blanking K1 8, K2 9, K3 10: front porch 9, vsync 2,
    back porch 2.  Measured from outside, from the start of vsync: console
    line 4-7, black 8-35, picture 36-515 (one line later than standard).
    The same monitor does not show the line there.  The receiver with
    `LINE = 5`: the last console line decoded from 180 frames, 0 bad, 0
    lost; also checked at block 2 (lines 12-15, `LINE = 13`).  The long
    console session of item 37 was not repeated at the new position.

Open:

- What delayed the copy under load (item 16), and how late it may be.
  With item 18 a late copy costs at most a wrong showing; the cause still
  matters for how often.
- With rewind the next line may arrive during any of the four showings:
  the line chroma could raise its request at the first showing instead of
  the fourth (a chroma change, no RTL), tripling the time the copy has.
- Recovery: the driver must not depend on never being late.  Candidates:
  flush and reload the FIFO in the vertical blanking every frame; start the
  copy earlier; the lost-bytes behaviour of the DMA tap when it yields to a
  re-push (is losing them intended?).
- Then: colour bars, the sweeps, load (`getprime`), the `fb` example.
- The 60 MHz FPGA build's timing violations on the FIFO enable paths
  (separate from this fault; the chip's own timing is signed off
  separately).
- The picture at 64 MHz, the chip's clock (10-clock pixel, 98 % width).

39. **Ethernet on a real line (2026-12-20).**  The PRISM test board's RJ45
    on the LAN switch (TP-Link Archer A7), chip clock 60 MHz: `ethwire`
    (link pulses from timer 2, one broadcast frame a second) brings the
    link up at 10 Mbit half duplex and its frames reach a tcpdump on the
    Mac; `ethsniff` (eth_rx + the RX DMA ring) receives 41 of 41 LAN
    frames with crc=OK in 25 s.  A ripped pin on the comparator U6 (found
    under the microscope after a 5x rework) was the only hardware fault.
    On top of it the NuttX driver `tinyqv_eth.c`: DHCP, ping both ways,
    telnet, DNS, wget, a 300-ping flood at 0 % loss.

40. **USB low-speed device on a Mac (2026-12-20).**  `usb_ls` unfractured,
    `test/programs/usbdev` for the control transfers, J_USB on a USB-C
    multiport adapter's USB 2.0 hub.  First run: the host's three
    SET_ADDRESS retries showed the firmware never queued the status-stage
    ZLP; second run: enumerated and configured, but no strings: a status
    ZLP and the next SETUP arrive within 20 us and were read as one
    packet (the SETUP lost, a 5 s host timeout), and the next packet of a
    multi-packet transfer was queued when FIFO B emptied, while the
    chroma was still sending the previous one (every 4-5 packet string
    transfer corrupt, the 3-packet configuration mostly not).  Third run,
    packets split by CRC-16 and the refill gated on OE low: "PRISM USB LS
    device" / "Tiny Tapeout" / "0001" in the Mac's registry, address 4,
    configuration 1, low speed; 13 SETUPs, 26 packets, 2 merged pairs
    split correctly, 0 unknown.  The host resets the device every 1.1 s
    while enumeration fails (12 ms SE0), which the bridge sampler shows;
    after a reload the cable has to be re-plugged, the 1.5 k pull-up
    hides the chip's reset from the hub.  Then on the Mac's dock (a
    Bridgesil USB 2.1 hub, two levels deep, the Arty and a high-speed HID
    device alongside): the identical 13-SETUP sequence, address 8,
    configured, 4 merged pairs split, the Arty's console undisturbed.
    Not exercised: OUT data stages, STALL (the chroma has none), a second
    low-speed device on the same hub (no address match; a hub repeats
    only low-speed traffic to a low-speed port, so high-speed neighbours
    cannot trigger it).

41. **nsh over USB (2026-12-20).**  CDC ACM is out of reach on this chroma
    (low speed has no bulk endpoints; the chroma does not report tokens,
    so endpoints cannot be told apart), so the console rides on endpoint
    0: vendor request 1 GETs up to 64 bytes of output, request 2 SETs up
    to 7 bytes of input in its data stage (an 8-byte data packet is byte
    for byte a SETUP).  First the transport on the usbdev program with a
    pyusb probe: 200 GETs in 0.20 s, 200 SETs in 0.10 s, 0 failures once
    SETs were kept to 7 bytes (24-byte SETs: 5 of 50 timed out, their
    8-byte packets taken for SETUPs).  Then NuttX: tinyqv_usbser.c as
    /dev/ttyUSB0 (polled from a watchdog and the idle loop), the `usb`
    configuration with nsh's alternate console on it, tools/usbterm.py
    on the Mac.  uname, free, ps and help all answer; help's 801 bytes in
    103 ms (7.8 KB/s), the first byte 30 ms after the command.  Two
    traps: input that arrived before the reader listened was only handed
    on with the next packet (now every pass), and the serial upper half
    gives echo, ICRNL and ONLCR only to /dev/console, so the driver sets
    them itself.  Tested interactively by the user.  Full speed would
    need an NRZI front end in the RTL (5 clocks per bit at 60 MHz, a
    sibling of the Manchester recoverer, ideally sharing its edge
    detector and timer) plus a TX serializer, and the pull-up on D+:
    noted for a future spin.
42. **USB full speed in simulation (2026-12-20, branch usb-fs).**  12 Mb/s
    is 5 clocks per bit at 60 MHz: too few for a state per bit, so the bit
    level moved into the RTL.  The Manchester recoverer gained an NRZI
    mode (CFG3[30]: D+ falling arms it, every edge re-times it, the bit
    after six ones is dropped, SE0 or seven idle bits stop it) that shifts
    its bits into comm and the CRC itself, and an NRZI transmitter on
    timer 2 (CFG3[31]) sends comm's bits with stuffing and the EOP.  The
    chroma (`chroma_usb_fs`, 32 states) sees only bytes and so has room
    for the address match, two endpoints, the CRC-16 check and the token
    bytes in FIFO A; `test_usb_fs_device` passes with the host at 5.0,
    4.85 and 5.15 clocks per bit, and the Manchester and low-speed tests
    still pass.  Compiler lesson re-learnt the hard way: a plain `else` to
    the next declared state is the INC bit and the target loops back on
    no match, so a 3-leg state's `else` target must either always jump or
    spell its "stay" out as a condition; states were renumbered for it.
    Board, the same evening: no rework needed, R50 (the SPI target's IO3
    pull-up) changed to 1.5 k and both J13 jumpers on put it on D+;
    JP_USB_PU open.  First build: SET_ADDRESS and GET_DESCRIPTOR arrived
    and were ACKed, then silence: the host's IN caught FIFO B half
    written (the chroma sends as soon as an IN finds the FIFO non-empty,
    and a full-speed host retries a NAKed IN within tens of microseconds),
    so the descriptor went out truncated and the Mac gave up on the port.
    Fix in the firmware: COMPARE 0 ("for the odd endpoint") while the
    packet is written, 0xFF when complete; simulated first (test phases
    for the host's status-stage OUT ZLP and the gated queue).  Then a
    clean enumeration as "PRISM USB FS device" at full speed, 416 SETUPs,
    0 bad records; GET / SET 200 each, 0 failures.  FIFO B as shard 1's
    SRAM FIFO (simulated: a 64-byte IN streams at 5 clocks per bit) lets
    endpoint 0 use 64-byte packets: GET 0.83 ms, 63-byte SET 2.4 ms.
43. **USB full speed at 48 MHz: the token that read as SOF (2026-12-21).**
    The 60 MHz Arty build misses slow-corner timing on the SRAM FIFO paths
    (-2.8 ns), so a 48 MHz build (4 clocks per bit, +0.02 ns) was made.  It
    enumerated as far as SET_ADDRESS, NAKed the status-stage INs about 25
    times and then ignored one; the host retried twice and reset the bus.
    Saleae: the unanswered token bit-identical to the answered ones, no
    OE from the device.  Tracer (trigger = an edge on input 4): the PID
    state read comm3 = 0, comm2 = 1, a SOF, and the chroma took the ignore
    path.  Ruled out with evidence: FIFO B's empty flag (dumps taken after
    a bus reset had fooled us), the state table (read back at a
    breakpoint), the firmware's timing (prints buffered, rdcycle stamps:
    the CPU had not touched a register yet), single-edge sampling, and a
    glitch on the D+ edge (an edge-blanking fix stayed in, the failure
    did not change).  The recoverer's own strobe on a debug pin: answered
    tokens one strobe per bit, unanswered ones strobe pairs 60 / 110 ns.
    Root cause: the DDR path resets the bit phase on whichever half clock
    sees the edge first, so D+ transitions near the falling clock edge are
    caught by alternating halves and the strobes come 3 and 5 clocks
    apart; the chroma reads the PID 3 clocks after shift_term, and at 4
    clocks per bit a 3-clock gap shifts the next bit in first.  Fix in
    `prism_mrx.v`: minimum strobe spacing = bit clocks - 1 (a full bit
    overflowed the queue with a 3 % fast host).  `test_usb_fs_48` (host
    edges 1 ns either side of the falling clock edge) fails on the old
    RTL and passes on the new; the edge-phase sweep gives 32 / 32 at 5 and
    4 clocks per bit on the new recoverer, 28 / 32 at 4 on the old.  Board:
    the fixed 48 MHz bitstream enumerates on the first plug, the strobe
    histogram's 3-clock bin falls from 5 % to 0.08 %; the 60 MHz bitstream
    was never affected (4 / 6 against a 5-clock budget).  Same day, the
    nsh-over-CDC stall: the driver's FIFO B guard (count2 = 0xFF while
    writing) left bulk INs unanswered, three in a row halted the pipe;
    the chroma's IN decision now NAKs until host bit 0 says the packet is
    ready (endpoint bit 3 dropped; endpoints 8 to 15 alias 0 to 7).  2250
    bytes of shell output complete at 60 and 48 MHz.  Traps: dumps after
    a bus reset are post-mortems; a 1-clock debug pulse smears ±15 ns at
    the probe (use 2 clocks); re-programming over JTAG leaves TinyQV
    unbooted until the bridge's QSPI set-up runs.
44. **USB full-speed host (2026-12-22).**  `chroma_usb_fs_host` (24 states)
    on the device's hardware plus one RTL hook: `pin_out[1]` forces SE0 in
    the NRZI transmitter for the bus reset, registered inside (the
    unregistered version was a combinational loop through exec and
    synthesis died).  The CPU builds the packets, the chroma sends them,
    waits for the answer with a 20-bit-time timeout, checks the CRC-16 and
    ACKs; `test_usb_fs_host` and `test_usb_fs_host_4` pass nine scenarios
    at 5 and 4 clocks per bit with the suite's host model as the peer
    (arm the peer's receive after the register writes that fill FIFO B:
    seventeen of them take over 2000 clocks).  Board, with the test board
    in host mode and `build/prism_arty_h60.bit`: an FTDI TTL232R-3V3 cable
    enumerated on the first run (157 transactions, 85 NAKs, 0 timeouts);
    without the SE0 hook it had stayed in the Powered state.  The FTDI SIO
    set-up and a 115200 baud bulk loopback over the cable's TX-to-RX wire:
    59 / 59 lines in 60 s, 4 ms a round trip.  Firmware lesson: check the
    CRC-16 of received DATA packets, since the chroma withholds the ACK on
    a bad one and the device repeats it; the first run flipped its toggle
    on a bad packet and dropped the repeat.  12 bad packets and 48
    no-answer timeouts in 62 000 transactions, all recovered by retry.
45. **A thumb drive's boot sector (2026-12-22).**  The same program on a
    16 GB mass-storage drive (high speed falling back to full speed, 64-byte
    endpoint 0 on the SRAM FIFO): enumeration, then the bulk-only transport
    with CBW / data / CSW and CLEAR_FEATURE on a data-stage STALL: TEST
    UNIT READY, INQUIRY, READ CAPACITY (31 129 600 × 512) and READ(10) of
    block 0 in 19.6 ms: a master boot record, 55 AA, one FAT32 partition of
    15 199 MB.  Traps: a debug-UART listener piped through `grep` died
    twice at the same line and looked like a chip hang (log the raw UART to
    a file); a drive left configured when the chip was restarted ignored
    three later bus resets until re-plugged, so the program now restarts
    its session when both lines stay low for 100 ms.
46. **A wireless keyboard / mouse dongle, and HID reports (2026-12-23).**
    The HP Wireless Keyboard Kit receiver on the host port turned out to
    be a full-speed device and enumerated on the first run: three HID
    interfaces (keyboard 03/01/01 on endpoint 0x81, a consumer-control one
    on 0x82 that STALLs SET_IDLE, mouse 03/01/02 on 0x83, 8-byte interrupt
    IN endpoints).  `usbhost_fs` now records the HID interrupt endpoints,
    sends SET_IDLE and SET_PROTOCOL boot and polls them every 8 ms, printing
    each report decoded (modifiers and key names, mouse buttons and
    movement).  In the morning the user typed and moved the mouse: 36
    keyboard reports (Enter, Right Shift, cursor keys, then "hello" as
    'h' 'e' 'l' 'l' 'o' with a release report after each) and 166 mouse
    reports (dx / dy up to ±69 a report) decoded on the debug UART; the
    statistics after 524 000 transactions: 222 timeouts, all recovered by
    retry, 8 CRC errors in received DATA, 0 unrecovered.  The debug UART
    bench trap again: opening the FTDI port resets the board and the chip
    stays unbooted until the bridge restarts it (board_test.py does; a bare
    serial logger does not), so the user's first attempt logged nothing.
47. **The low-speed host in simulation (2026-12-23).**  `chroma_usb_ls_host`
    (the full-speed host with the J after an EOP read on D−) on the new
    PRELOAD2[31] mode of the line-code units (the transmitter's J on D−,
    the recoverer stepping every fourth clock): `test_usb_ls_host` runs the
    full-speed host's eight scenarios at 40 clocks per bit against the
    model's device end in low-speed polarity and passes, as do
    `test_usb_fs_host` and `test_usb_fs_48` on the changed recoverer.
    `make LS=1` builds `usbhost_ls.hex` (keep-alives in place of SOFs, a
    low-speed device detected by D− high); no low-speed device on the bench
    yet.
48. **The low-speed host on a real keyboard (2026-12-24).**  A wired
    low-speed keyboard (1A2C:2C27 "USB Keyboard", USB 1.10, bMaxPacketSize0
    8, boot keyboard on endpoint 0x81 and a second HID interface on 0x82,
    interval 10 ms) on the host port.  First run: attach seen on D−, bus
    reset, the device descriptor read at address 0, SET_ADDRESS accepted,
    then nothing at address 1.  Diagnostics in the program: an 18-byte
    three-packet read at address 0 passed with no retries (the host's ACKs
    reach the device); after SET_ADDRESS the device still answered at
    address 0 (it never took the address); waiting the recovery time
    without keep-alives, address 1 answered and the enumeration went
    through, and then with keep-alives between transactions every request
    timed out again.  With the keep-alive removed everything passed (1 ms
    polls: 43 key reports in ten seconds, 79 000 transactions in 40 s, 0
    timeouts; 8 ms polls: NAKs but no keys, the keyboard dozes).  The Saleae
    on D+ / D− then showed the cause: the keep-alive's SE0 was 3.0 us on the
    bus whatever the rdcycle loop asked for (2 us or 1.33 us: the loop's
    floor), and a device may take any SE0 over 2.5 us for a bus reset; the
    IN tokens after it stand alone in the capture, no answer.  Six nops
    between the two stores make a 1.6 us pulse (twelve: 2.4 us), and with it
    the 8 ms polling runs with 0 timeouts and key reports: 203 reports in
    35 s of typing ("Hello" with Left Shift and on), 8 800 transactions, 5
    CRC errors recovered by the device's retransmission.  `usbhost_ls`
    now times the keep-alive that way; `make -B` when changing `LS_DEFS`
    (the objects do not depend on the flags).  Lesson for the chroma: an
    SE0 the state machine timed itself (two bit times from count1) would
    not have depended on the CPU's instruction timing.
## PS/2 host (chroma_ps2_host, chroma_ps2_host_deb) on the test board's J_PS2

### 2026-12-22

An optical PS/2 mouse on J_PS2, firmware `test/programs/ps2` (GPIO line
test, reset / F2 / F4, packet decode), `prism_arty_h60.bit`.  Jumpers that
had to be fitted: JP_VPU (pull-ups), JP_OD_A and JP_OD_B (the open-drain
buffers; without them every command ended in the timer-2 error), the mouse
on USB 5 V (on the boost converter it re-ran its BAT AA 00 every 1.2 s).
Host side works: `ff: fa aa 00`, `f2: fa 00`, `f4: fa`, movement decoded.
About one receive frame in four wrong: the corrupted bytes were the right
byte with one extra 1 inserted exactly at a DATA 1 to 0 transition, so
DATA-to-CLK crosstalk (4.7 k pull-ups, 10 k series read-back) makes a false
CLK falling edge, and the 16-state chroma has no CLK debounce.
`chroma_ps2_host_deb` (24 states, each CLK edge confirmed 2 us later with
CLK still low) in the same session: 30 s, 39 bytes, 11 packets, 0 errors,
against 34 bytes and 8 errors for `ps2_host`.

### 2026-12-24

1 nF from the CLK input (ui_in[2]) to ground on the board, the original
16-state `ps2_host`, `prism_arty_cnt60.bit`: commands as before, then 40 s
of movement: 3185 bytes, 1059 packets, 0 errors.  The crosstalk was the
board's; either fix is enough.

### 2026-12-25

The capacitor came off again: on the same line it filtered the I2C
master's SDA read-back (below).  PS/2 on the board is `ps2_host_deb` from
here on; this chroma needs the capacitor.

## UART pair (chroma_uart_tx + chroma_uart_rx) against a USB-to-serial adapter

### 2026-12-24

Fractured: `uart_tx` in shard 0 (FIFO A), `uart_rx` in shard 1 (FIFO B),
firmware `test/programs/uart` (banner, then every byte echoed as byte + 1
so a loopback in the wiring cannot pass for the chip's answer), host side
`uart_peer.py`.  An FTDI adapter cross-connected to the uo_out / ui_in
pass-through sockets: adapter RXD on uo1 (TXD), adapter TXD on ui0 (RXD).
Two wiring detours first: J_UART is TinyQV's own UART (uo0 / ui7), and the
adapter's wires were swapped (then every `ui_in` bit reads 0, the row
pull-down, because the adapter's input sits on ui0).

| baud | clocks per bit | trials | bytes each way | errors |
|---|---|---|---|---|
| 115200 | 521 | single byte, 15-byte text, 256 values paced and burst, 1000-byte burst, 2000 bytes paced 1 ms | 3528 | 0 |
| 921600 | 65 | single, text, 256 paced, 16-byte burst, 256 and 2000 paced 0.3 ms | 2328 | 0 |
| 2000000 | 30 | same | 2328 | 0 |
| 3000000 | 20 | same | 2328 | 0 |

Above 115200 a long burst overflows the 16-deep FIFO because the TinyQV
loop (7.5 MIPS) takes longer than a byte time to pop, print and push, so
the fast trials pace the bytes; the chromas themselves kept every byte.

Trap found on the way: `board_test.py` opens the Arty's UART first, which
resets the chip, so the PREVIOUS flash image runs and answers for the 1.5 s
before the new one is programmed; a host script that starts talking on the
banner was testing the old build.  Run the trials after the flash with a
plain reset (`uart_peer.py` opens the UART itself).

## SPI / QSPI master (chroma_spi_master) against the test board's W25Q128 flash

### 2026-12-24

Unfractured, both FIFOs; firmware `test/programs/spi` (console mode: the
output is TinyQV's UART tapped inside the FPGA, since the chroma owns
`uo_out[7:1]`).  Board: EN_QSPI on, JP_TGT_CS on, JP_QSPI_IO1 OPEN (IO1
is the flash's MISO on one lane, our buffer must not drive it), the ui1
to ui4 rows on their QSPI positions.  The chroma drives IO0..IO3 from
`uo_out[7:4]` through the 74LVC126 (OE = `uo_out[3]`), SCLK `uo_out[1]`,
CS `uo_out[2]`, and reads the lanes back on `ui_in[4:1]`.

| step | result |
|---|---|
| JEDEC ID (9Fh) | EF 40 18, W25Q128JV |
| status 1 / 2 (05h / 35h), unique ID (4Bh, 4 dummies) | 02 / 02 (QE set), e4 66 20 b7 97 13 18 2f |
| 240 bytes: Read Data 03h, Fast Read 0Bh (1 dummy), Quad Output Fast Read 6Bh | all three equal |
| 06h, sector erase 20h at FF0000, poll 05h, blank check | WEL set, 44 ms, all FF |
| page program 02h, 64 bytes in one 68-byte frame | 1.2 ms, read back equal on one lane (03h) and four (6Bh) |
| SCLK 30 / 15 / 7.5 MHz (PRELOAD 0 / 1 / 3) | 03h, 0Bh, 6Bh equal at each |
| total | 755 frames, 0 failures |

Two hours were spent on a firmware bug that looked like a board fault
(all zeros back, no pull-up seen).  The Saleae on the lanes, SCLK and CS
settled it in one capture: the flash saw `00 9F 00 00`, not `9F 00 00
00`.  Raising host bit 0 before pushing the command byte lets START pop
an empty FIFO B, so a 00 goes out first and every answer arrives one byte
late and the command is never recognised.  The same shape of mistake
in the page-program frame (pushing while the FSM ran) parked the FSM in
NEXT2 with five bytes sent and FIFO B full.  Rules for a host: the first
bytes of a frame are in FIFO B before host bit 0 rises, a frame's whole
payload is in FIFO B before the frame opens (the SRAM FIFO holds a page),
and bytes for a later phase are pushed after the width change while the
FSM is parked.  The cocotb test pushes before it raises the host bit, so
it never saw the bug.  Capture tooling: `saleae_capture.py` through Logic
2's automation server (a scratch venv with `logic2-automation`), the
chip reset by opening the console port, frames decoded per CS from the
CSV on the SCLK rising edges.

### 2026-12-24, later: the IO1 buffer enabled, mixed widths, a board erratum

With JP_QSPI_IO1 fitted the whole single / quad-read run passes again (751
frames, 0 failures): the chroma releases OE in its read states, so the
flash's MISO is never fought.  To try the commands where IO1 is an input to
the flash (EBh Quad I/O read, 32h quad input page program) the chroma had
to learn to resume sending after it parked: the compiler gives a state two
conditional legs, so the three-way wait (more to send / bytes to read /
host ends the frame) became a three-state round NEXT_A, NEXT2, NEXT3 (17
states; the compiler numbers states in case order, so NEXT3 is the last
case item to keep code 16).  `test_spi_master` gained a 32h-shaped frame
and passes; the firmware waits for "parked" as any of the three states.

EBh and 32h then failed on the board with the same data every time, and
the Saleae on the lanes showed why: bits 2 and 3 of every nibble sat at
the pull-up level.  The GPIO walk of uo4..uo7 (after giving uo6 / uo7 to
the peripherals with GPIO_OUT_SEL = 0xC0: at reset uo6 is the debug UART
and uo7 a debug signal, so a chroma on those pins needs that write) moved
IO0 and IO1 but not IO2 or IO3, and the routed board file settles it: on
U10, the QSPI 74LVC126, gates 3 and 4 have their data and enable pins
swapped (pin 9 = QSPI_OE, pin 10 = UO6; pin 12 = QSPI_OE, pin 13 = UO7,
where the part has 3A / 4A on 9 / 12 and 3OE / 4OE on 10 / 13).  IO2 / IO3
are therefore driven to the OE level while uo6 / uo7 are high and float
otherwise.  Quad reads work because the flash drives those lanes; quad
writes and quad addresses needed a rework (swap 9 with 10 and 12 with
13).  `make LINE_LOOP=1` builds a lane walk for checking it with a meter.

### 2026-12-24, after the rework

The lane walk reads 1, 2, 4, 8 and the whole program passes:

| step | result |
|---|---|
| everything above (ID, status, unique ID, 03h = 0Bh = 6Bh, erase, 02h program) | as before |
| Quad I/O Fast Read EBh of the 02h page (address + mode on four lanes, 4 dummy clocks) | equals the pattern |
| Quad Input Page Program 32h, 64 bytes, read back by 03h and EBh | equals the second pattern |
| the same 32h frame with FIFO B on the 16-deep flop FIFO, 12 bytes | equals |
| SCLK 30 / 15 / 7.5 MHz: 03h, 0Bh, 6Bh, EBh of 240 bytes | all equal |
| total | 774 frames, 0 failures |

So every W25Q read and program command a NuttX `w25qxxxjv` driver issues
(EBh reads, 02h programs, and the quad 32h if wanted) runs on the chroma.

### 2026-12-24, evening: the SCLK sweep corrected, and a file system

The sweep above read address 0, which is erased flash: 240 bytes of 0xFF
compare equal however late the sample point is, so its 15 and 30 MHz
"ok" meant nothing.  The NuttX QSPI driver (below) read the JEDEC ID at
30 MHz as `fb 10 06` instead of `ef 40 18`, each byte two bits late, and
the sweep now reads the page programmed in step 5 with the inputs through
the two-flop synchronizer (CFG0[19:18] = 0, the compiled default) and raw:

| SCLK | inputs through 2 flops | inputs raw |
|---|---|---|
| 7.5 MHz | 03h 0Bh 6Bh EBh ok | ok |
| 15 MHz | all FAIL (one bit late) | ok |
| 30 MHz | all FAIL (two bits late) | FAIL (one bit late) |

The chroma samples a lane at the end of SCLK high, one period after the
flash launched the bit on the falling edge, so the round trip (the flash's
7 ns clock-to-output, the lane buffer, the pins) must fit in a period: on
the FPGA board (unconstrained fabric routing to and from the pads, the
flash's 6 to 7 ns, the trace) the round trip measures between 35 and 65 ns, 15 MHz with raw inputs.
The Saleae at 500 MS/s (SCLK and the lanes at the board) puts the flash
and board part at 4 to 8 ns after SCLK's falling edge at 30 and 15 MHz
alike, so the rest is inside the FPGA.  Not the connectors, jumpers or the
lane buffer.  Writes clock out correctly at every speed (the flash samples
on the rising edge, half a period after the lane changes).  The firmware
and the NuttX driver use raw inputs and the test board runs at 15 MHz.

*The FPGA's share, measured in Vivado's routed designs* (the SCLK register
to its pad, the IO1 pad to the shard 0 comm shifter): 9.5 + 21.3 ns in
the bitstream in use (cnt60: the Pmod pins are false paths in
prism_arty.xdc), 37 ns with the flash; with input and output delays on
every Pmod pin (build qspi60) 8.8 + 18.7, 33.5 ns with the flash against
the 33.3 ns period, and the board read the same: raw 15 MHz right, 30 MHz
a bit late.  Fourteen of the 18.7 ns are routing from the JC pad into the
PRISM, and the lanes fan out in raw mode into every condition of both
shards.  A third build with only the SCLK and lane-to-shifter paths
constrained was stopped: the FPGA board has proved the chroma, and
30 MHz there is not worth a floorplan.

*The chip's share, from OpenSTA on the signed-off netlist* (runs/rs2,
SPEF, the SDC's `set_false_path -from ui_in` lifted): the SCLK register
to the uo_out[1] port 2.7 ns typical; the ui_in[2] port to the shard 0
comm shifter's D pin 8.1 ns typical and 13.0 ns slow (the worst
structural path, through the condition logic; the data path alone is
shorter).  Outside the design, Tiny Tapeout's multiplexer and pads: the
only published measurement is 20 ns for the pad-to-pad round trip
through the mux on the TT 3.5 sky130 silicon (tinytapeout.com/specs/gpio);
nothing is published for the IHP chips.  So at 30 MHz the chip's budget
is 2.7 + mux and pads out + 7 flash + mux and pads in + 8.1 against
33.3 ns: with a sky130-like mux it does not close in the typical corner
and misses by 10 ns in the slow one.  **The dependable read speed of the
chroma as submitted is 15 MHz on the chip as on the FPGA board**; 30 MHz
reads need the sample point moved half a period later (sample bit k
during the next bit's SCLK low, one extra half-period state after the
last bit, 1.5 periods = 50 ns of budget), a chroma change with no RTL
change.  Not done.

**NuttX** (`arch/risc-v/src/tinyqv/tinyqv_qspi.c`, config `flash`): the
chroma as a QSPI lower half for the stock `w25qxxxjv` MTD driver, the
first 2 MB as `/dev/smart0` (SMART), SmartFS at `/mnt/flash`.  Every
driver command runs: 9Fh, 05h / 35h, 06h, 20h, 02h page programs and EBh
Quad I/O reads of 1019-byte sectors.  One TinyQV trap: SmartFS reads the
16-bit next-sector field at byte offset 1 with a halfword load, and the
core returns the word's bytes rotated (0xFFFF read as 0x01FF, "logical
sector 511 not allocated"); `CONFIG_SMARTFS_ALIGNED_ACCESS` reads such
fields byte-wise.

## I2C master (chroma_i2c_master) against an SSD1306 OLED

### 2026-12-24

The 128 x 64 OLED module on the test board's J_I2C header, the first
time the I2C master ran outside simulation.  Pins swapped first: the
header is GND / VPU / SDA / SCL and the module GND / VCC / SCL / SDA, so
the chroma now pulls SDA low through line A (`uo_out[1]`, JP_OD_A) and SCL
through line B (`uo_out[2]`, JP_OD_B), and reads SDA back on `ui_in[2]`
(the ui2 row on its OD_A position); the slave model's pins became
parameters and `test_i2c_master` passes with the new ones.  Program
`test/programs/i2c` (test/i2c.hex): probe, a wrong address, the SSD1306
init sequence as one 26-byte frame, the status byte read back, the frame
buffer (border, text at 2x, three lines) as one 1026-byte frame from the
SRAM FIFO (FIFO B on SRAM[1], CFG0[31] of shard 1), 40 frames of a moving
box, at 20, 100 and 400 kHz.  JP_VPU 5V; the module's VCC is VPU.

| SCL | writes | 1026-byte frame | wrong address | status read |
|---|---|---|---|---|
| 20 kHz | ok | 470 ms | NAK seen | 41 off, 01 on: right |
| 100 kHz | ok, the display shows the picture | 98 ms | "ACK" | 00 |
| 400 kHz, VPU 3V3 | ok | 28 ms | "ACK" | 00 |
| 400 kHz, VPU 5V | false NAKs after 3F / 7F | aborted | "ACK" | 00 |

The chroma worked the first time; the ACK / read-side oddities above
are the board: line A's read-back goes through 10 k and the 1 nF
capacitor added for the PS/2 CLK debounce, a 10 us time constant.
Sampling IN_DATA from the firmware during 10 kHz frames (SCOPE=1 in the
program) showed the slave's ACK reaching the PRISM about a phase after
the bus had it, and a wrong address NAKing properly at 10 kHz.  The
chroma samples ACK two phases after it releases SDA, so NAKs and read
bits are right only when a phase is longer than about 15 us (SCL below
~20 kHz); writes do not need the read-back and run at 400 kHz.  Before
the chip's board: drop the capacitor or make it 100 pF (1 us), or keep
SDA on the unfiltered line B and cross the OLED's cable.  Also seen: a
reset in the middle of a frame leaves the display holding SDA low until
it gets clocks, so the program starts with a 9-clock read frame to an
absent address (bus recovery); and most SSD1306 modules do answer the
status read (0x41 with the display off, 0x01 on).  I2C master: 228
frames, 0 failures at 20 and 100 kHz.

### 2026-12-25

After the bench was off overnight the module came up wedged: it ACKed
every byte and NAKed a wrong address, but the status byte stayed 0x41
after display on and nothing showed; a power cycle of the module alone
cured it (the program's `DIAG=1` build loops a panel test at 20 kHz with
the status after each step for this).  At 400 kHz the frames then NAKed
around byte 130, the first all-ones border column of page 1: after a
byte of ones the filtered read-back had not fallen when the chroma
sampled the slave's ACK, 2.5 us into it.  The 1 nF was removed from line
A (`prism_arty_cnt60.bit`, JP_VPU 3V3):

| SCL | wrong address | status read | 1026-byte frame | 40 animation frames |
|---|---|---|---|---|
| 20 kHz | NAK seen | 41 off, 01 on | 470 ms | 471 ms each |
| 100 kHz | NAK seen | 41 off, 01 on | 98 ms | 99 ms each |
| 400 kHz | NAK seen | 41 off, 01 on | 29 ms | 29 ms each |

271 frames, 0 failures; the ACK and read side is right at every speed.
The program's final picture is now drawn after a full re-init at
100 kHz (a frame NAKed at a faster speed had left the module half
configured) and the text lines moved up inside the border.

## CAN node (chroma_can_rx + chroma_can_tx) against a candleLight USB adapter

Set-up: the test board's CAN front end (SN65HVD230D 3.3 V transceiver,
TXD = a 74LVC1G08 AND of `uo1` through JP_CAN_A and `uo2` through
JP_CAN_B, RXD on the `ui3` row, 120 ohm behind JP_CAN_TERM, EN_ETH off),
J_CAN wired CANH / CANL / GND to a USB CAN stick.  The stick is an STM32F072
candleLight clone that came with a blank flash and was programmed with
candleLight v2.0 over DFU; on the Mac python-can's `gs_usb` interface
(`tools/can_echo_candlelight.py`).  Chip side `test/programs/can`: both
chromas fractured, 120 clocks per bit at 60 MHz (500 kbit/s), a hello
frame every 5 s of silence, every received frame echoed with identifier + 1
and each byte + 1.

### 2026-12-25

First power-up read the bus dominant (`ui3` idle 0): the receiver's ACK
output idled low.  The chroma drove "1 = dominant" (the simulation's
wired-AND model took it that way) while the board feeds the pin straight
into the transceiver's TXD, where low is dominant.  The output now has the
transceiver's polarity (recessive high, low only in the ACK slot), the
cocotb bus model inverts the pin, and the hardcaml port follows.  With
that the bus idled recessive and the chip's hello frames were
acknowledged by the stick.

Echo test, 40 frames of 0 to 8 bytes: the chip received and echoed all 40
(0 CRC errors, every echo acknowledged) but the stick decoded only 10
echoes and logged form errors with its receive error counter climbing.
The receiver drove its ACK from the CRC delimiter's own 75 % sample tick
for 1.25 bits, so a controller sampling at 87.5 % saw a dominant CRC
delimiter on three frames in four (the transceiver's loop delay, about a
tenth of a bit, decided which).  Timer 2 is now restarted on entry into
the delimiter state (periodic, 1.25 bits): its first tick is the
delimiter's end and starts the ACK, its second ends it a quarter bit into
the ACK delimiter.  The rx bus model samples at 87.5 % and asserts both
delimiters recessive.  Result: 39 of 40 echoes.  (The stick's CANL and
GND were also found swapped at the terminal block during this run and
put right; the one-sided bus had still carried every frame.)

The remaining failure was the echo of a frame whose CRC ends in five
equal bits: CAN stuffs a bit after them, so the delimiter comes one bit
later, and the receiver, having counted 15 CRC bits, acknowledged during
the real delimiter.  A 13th state waits for the stuff bit's tick when
count2 (the stuff unit's run counter) is at COMPARE after the CRC field;
the tests gained frames with CRCs ending in 11111 and 00000 on both
sides.  Result: 100 frames, 100 echoes decoded by the stick, 0 errors,
round trip 0.7 / 1.3 / 1.9 ms (min / median / max; the firmware pops,
re-packs and restarts the transmitter in between).  The transmitter chroma
needed no change: its hardware stuff unit already inserts the stuff bit
after the CRC, and the stick decoded every chip frame with no stuff or
CRC error.

Open: the stick's driver (gs_usb 0.3.1 on macOS) refuses the kernel-driver
detach on a freshly plugged stick, and a libusb reset then drops the
stick off USB until it is replugged; the script skips the detach on macOS.

## I2C slave (chroma_i2c_slave) against the demo board's RP2350

Set-up: test/programs/i2c_slave (an echo device at address 0x42: bytes
written land in FIFO A, the next read returns each byte + 1 from FIFO B) on
the test board's J_I2C (SDA = line B read back on `ui0`, SCL = line A read
back on `ui2`, 4.7 k pull-ups to VPU at 3V3); the master is MicroPython on
the Tiny Tapeout demo board (GPIO 20 / 21, `tools/i2c_master_rp2350.py`).

### 2026-12-25

The bus scan finds 0x42 alone, a wrong address NAKs, and short writes echo
correctly at 10, 100 and 400 kHz, but nearly every 8-byte write-then-read
pair fails: a byte arrives with an extra 1 bit shifted in (0x90 read as
0xC8), five of eight bytes land, reads return 0xFF early, the master times
out with the slave holding SDA.  An edge-count diagnostic (a null chroma,
the sampler counting rising edges on one input into count2 while the
master pulses the line) measured about 1 extra rising edge per 100 on line
A (SCL) and about 15 per 100 on line B (SDA), each line on its own
transitions (SDA toggling with SCL quiet gave no SCL edges).  Each extra
SCL edge shifts an extra bit.  Conclusion: the read-back path bounces now
that the 1 nF on line A is gone (10 k + BAT54S into the pad with no
filtering), a board problem, not the chroma's.  Options: a small capacitor
on the read-back (22-47 pF; 100 pF would be a 1 us lag, too slow for a
400 kHz slave) or a spike filter on the sampler's clock input in the RTL
(the I2C specification asks for 50 ns).  Decision: wait for the capacitor
kit (2026-12-27) and start with 22 pF on line A.

### 2026-12-27, 22 pF on line A

With the 22 pF fitted on the SCL read-back (line A, the 1 nF's old place)
the echo test is worse, not better.  10 kHz: the scan finds 0x42 and a
wrong address NAKs, but every 8-byte write-then-read pair fails (the chip
receives seven of eight bytes, 11 of 38 writes arrive as a single byte, the
first byte read back is 0x05 for a FIFO B holding 0x02: one extra SCL edge
shifted a 1 in, after which the slave releases SDA and the master reads
0xFF); 100 kHz: timeouts on every pair; 400 kHz: the slave is not found.
127 errors; the firmware's 50 ms watchdog restarted the chroma twice
(stuck in state 1).

Edge count (`EDGES=1`, `tools/i2c_pulse_rp2350.py`: the RP2350 pulses one
line at ~100 rising edges per second for 30 s, then the other), 14 full
2 s windows per phase, 2789 edges sent per phase:

| read-back counted | its own line pulsed | the other line pulsed |
|---|---|---|
| SCL (line A, `ui2`, 22 pF) | 3132 counted, +12 % | 0 |
| SDA (line B, `ui0`, no cap) | 2928 counted, +5 % | 0 |

On 2026-12-25 the same measurement gave about +1 % on SCL and +15 % on
SDA.  The capacitor made the SCL bounce twelve times worse: 10 k into 22 pF
plus the pin is a 200-300 ns ramp through the FPGA input, and a ramp that
slow crosses the threshold more than once.  No crosstalk in either
direction.  One extra edge in eight SCL pulses is more than one per byte,
which is the failure seen.  Conclusion: the slow-edge filter approach
cannot work on this read-back; what the sampler's clock input needs is
hysteresis (a Schmitt buffer, 74LVC1G17 or a '14, in the read-back path on
a rev B) or a digital spike filter in the RTL (the I2C specification asks
for 50 ns in Fast mode; a majority-of-three on the sampler's clock at
60 MHz is 50 ns), which would be an RTL change after the promoted harden.
Next step: remove the 22 pF (back to the 2026-12-25 floor of +1 % / +5 %)
and decide between the two.  The chroma stays unverified on hardware.

Retest the same evening with the 22 pF removed (line A bare again):
echo test 114 errors (10 kHz 34 of 40 pairs bad, 100 kHz 34 of 40, 400 kHz
40 of 40; the scan found 0x42 at 100 and 400 kHz, missed it once at
10 kHz).  The chip now received 22 of 54 writes complete at 8 bytes (2 of
38 with the cap) and the losses moved to the reads: the first two to four
bytes come back right, then one byte shifted, then 0xFF.  Edge count: SCL
2850 counted for 2789 sent (+2 %), SDA 3198 (+15 %), 0 crosstalk either
way, so the 2026-12-25 floor is confirmed.  Note the SDA figure was +5 %
in the run with the cap on SCL, so the floor itself wanders by a factor of
three between runs: it is noise during the threshold crossing, not a fixed
feature of the edge.  At +2 % an 8-byte frame of 72 SCL edges collects
about 1.4 extra edges, which is why short writes pass and 8-byte ones
fail; the chroma needs under about 0.1 %.  A larger capacitor goes the
wrong way (a slower slope spends longer in the threshold band).  Cheap
experiments left: a faster bus edge (1 k across the 4.7 k SCL pull-up,
shorter wires); the real fixes are hysteresis in the read-back (rev B) or
the RTL spike filter.

### 2026-12-27, evening: chroma_i2c_slave_deb (qualified edges, simulation)

A third fix, in the chroma: `chroma_i2c_slave_deb` (27 states, the pattern
of `chroma_ps2_host_deb`).  The sampler only reports SCL edges; a Q state
waits COMPARE clocks on count2 and looks at SCL again before the bit is
shifted; the ACK phases wait for SCL to hold a level that long; a START or
STOP is confirmed by SDA still moved and SCL still high COMPARE clocks
later.  Host set-up: CFG2 0xF5ED0, CFG3 = sampler on input 2 rising with
flag2 inverting, no shift / count, PRELOAD 7, K3 = address, K1 0xFF,
COMPARE = the qualifying time (12 clocks recommended at the time, 8 since 2026-12-28, below; 30 is the most
400 kHz allows).  The I2cMaster model gained a bounce (`glitch=12`,
`seed=20261227`): after every SCL and SDA transition the chip sees the old
level again for 1..12 clocks starting 1..3 clocks after the edge, which
is the measured bounce (up to 250 ns) at 60 MHz.  Three cocotb runs
(`TESTCASE=... MODULE=user_peripherals.prism.test make -f test_basic.mk`):

```
test_i2c_slave_deb passed                       ** TESTS=1 PASS=1 FAIL=0 SKIP=0 **   (27-state chroma, bouncing lines, COMPARE 20; 758 bounces on SCL, 250 on SDA)
test_i2c_slave passed                           ** TESTS=1 PASS=1 FAIL=0 SKIP=0 **   (13-state chroma, clean lines, the 8-byte write / read section added)
test_i2c_slave_glitch_teeth passed: failed as expected (result was AssertionError)   (13-state chroma, the same bouncing lines: fails in "write 3 bytes")
```

The first draft of the new chroma failed the "another address" transaction
with the machine parked in ADDR_WAIT: the master moves SDA for the next
bit right after SCL falls, SCL's falling edge was still bouncing high, and
the chip saw "SDA fell while SCL high", a START that the SDA-only check
confirmed (SDA stays at the bit's level for the whole half period).  A
real START keeps SCL high for tHD;STA (600 ns at 400 kHz) after SDA
falls, a bounce is over within COMPARE: the START and STOP qualification
now also requires SCL still high, one state more (QRESYNC_SCL) because
four inputs do not fit one decision tree.  `chroma_check.py`: no ERROR,
three INFO lines.  `test/i2c_slave_deb.hex` built (`make DEB=1`), the
default `i2c_slave.hex` byte-identical.  Not yet run on the board or at
gate level.

### 2026-12-27, night: chroma_i2c_slave_deb on the board

Same set-up as above (bare line A, no capacitor, 4.7 k pull-ups), the
27-state chroma from `test/i2c_slave_deb.hex` (`make DEB=1`, COMPARE =
QUAL_CLOCKS = 12, 200 ns):

| speed | scan | 40 pairs of 8-byte write + read | read with FIFO B empty | repeated-START read |
|---|---|---|---|---|
| 10 kHz | 0x42 | **0 bad** (13-state chroma the same evening: 34 bad) | PASS | FAIL (0xFF) |
| 100 kHz | 0x42 | **0 bad** (13-state: 34 bad) | PASS | FAIL (0xFF) |
| 400 kHz | 0x42 | 40 bad, bus errors | FAIL | FAIL |

Chip side: 80 of 83 writes arrived as complete 8-byte frames (the two
single bytes are the repeated-START test's), one watchdog restart, in the
400 kHz leg.  44 errors on the master against 114 for the 13-state chroma
on the same board: the qualified edges remove the bounce failures.

With QUAL_CLOCKS = 6 (100 ns): 4 of 40 pairs bad at 10 kHz, 1 of 40 at
100 kHz, 400 kHz as before.  So the bounces last between 100 and 200 ns
(longer than the 50 ns estimate in the chroma header's first draft) and
12 clocks looked like the right default (400 kHz changed that: next section).

The two remaining failures are not bounce:

- The repeated-START read fails identically with both chromas (12/25,
  today): both interrupt the host at a STOP or a read NAK only, so after
  "write one byte, repeated START, read" the firmware has not refilled
  FIFO B and the master reads 0xFF.  The cocotb test passes because it
  preloads FIFO B before the repeated START.  Settled the same night, the
  owner's call: a repeated START ends the write as much as a STOP does and
  a driver (NuttX's) wants the interrupt there, so BOTH chromas now raise
  the host interrupt in the repeated-START leg of RESYNC (one output, no
  new state; `test_i2c_slave`, `test_i2c_slave_deb`, the teeth test and
  `test_i2c_master` still pass).  Board again with the 27-state chroma,
  COMPARE 12: every check PASSES at 10 kHz and at 100 kHz, the
  repeated-START read included (`PASS repeated-START read: 5b`); 42
  errors on the master, all of them the 400 kHz leg; chip side 80 of 83
  writes complete at 8 bytes, one watchdog restart at 400 kHz.
- 400 kHz fails with both chromas and both qualifying times, so it is not
  the qualification: the bus edge with the 4.7 k pull-ups is a ramp of
  several hundred nanoseconds that eats most of the 600 ns SCL high
  before the chip's threshold is crossed.  Next step on the user's side:
  2.2 k pull-ups (a second 4.7 k across J_I2C pins 2-4 and 2-3 gives
  2.35 k), then this test again.  Open.

### 2026-12-28, early: 2.2 k pull-ups, the Saleae, and what 400 kHz was

The user fitted the second 4.7 k (2.35 k to VPU).  First run: scan empty,
ENODEV, the chip stuck in ACK3 holding SDA: the wires had been swapped
when the master was re-plugged (the SCL edge counter saw the master's SDA
pulses).  Swapped back, the SCL read-back bounce fell from +2 % to +0.7 %
extra edges, and the 27-state chroma at COMPARE 12 passed everything at
10 and 100 kHz and 40 of 40 pairs at 400 kHz once, failing only the
repeated-START read at 400 kHz; two further 400 kHz-only runs then stuck
in ACK3 after about 11 pairs, and COMPARE 6 and 8 gave 1-2 "bad" pairs
per run that the firmware saw as a write split in two (write 5, write 3,
all bytes intact and ACKed).

The Saleae (channel 0 SDA, 1 SCL, 100 MS/s) on a split frame: one START,
address, eight bytes, every one ACKed, one STOP, the byte boundary at the
split identical to its neighbours, zero pulses shorter than 150 ns on SCL
in the whole capture.  The split was the firmware: the RP2350 starts the
next write 400 us after a read (measured over 39 pairs: 399-455 us) and
the "read done" UART line takes about 700 us (19 us per character), so
the read-end interrupt was often serviced after the next write had begun
and `fifo_a_count` returned the bytes received so far.  `make QUIET=1`
(no printing while the master is active, a summary after 200 ms of
silence) removed every split: COMPARE 8 quiet, 400 kHz only, 0 errors
twice; then at 10, 100 and 400 kHz 0 errors (123 writes, all 8 long,
repeated-START read included).  The 13-state chroma quiet still fails at
every speed (bounce, 7-11 short writes per leg), so the printing was not
the earlier story.

COMPARE 12 quiet at 400 kHz, however, fails from the first write: the
Saleae shows the address ACKed and the first data byte NAKed in every
write, the reads fine; the master's clock there is 1.13 us high, 1.63 us
low, SDA hold 300 ns (the pico-sdk's 3/5 split).  COMPARE 10: one run of
two.  COMPARE 12 at 100 kHz quiet: 0 errors.  So the usable range at
400 kHz on this board ends between 133 and 200 ns and the cause is not
found: `test_i2c_slave_deb400` (the I2cMaster model with the measured
asymmetric clock, the 300 ns hold and a 10-clock read-back lag, rise and
fall separately) passes at 12 and at 8, with rise lags up to 600 ns;
with the bounce model on (glitch 12) it fails at every COMPARE <= 12 and
every speed, which only says bounces of 200 ns need a longer time than
200 ns.  The PRISM trace on the board is the instrument left.  Decision:
COMPARE = 8 is the documented default (chroma header, main.c, chromas.md),
12 noted as 10 / 100 kHz only.  The rebuilt images, all speeds in one run:
`i2c_slave_debq.hex` 0 errors (123 writes, all 8 long, 129 reads), the
printing `i2c_slave_deb.hex` 0 errors at 10 and 100 kHz and at 400 kHz
one split pair plus the repeated-START read (the printing, as above).

## SPI slave (chroma_spislave) against the demo board's RP2350

Set-up: test/programs/spi_slave, an echo device: every byte is answered one
byte later with the byte + 1 (the reply is staged in PRELOAD at the
per-byte interrupt; the first byte of all answers 0xA5), received bytes
also collected in the RX FIFO with the CRC-8 (poly 0x07), both checked at
the end of each frame.  Pins: CS `ui0`, SCLK `ui1`, MOSI `ui2`, MISO `uo2`
on J_LA_UI / J_LA_UO.  Master: the demo board's hardware SPI0 (GPIO 18 SCK,
19 MOSI, 20 MISO, 21 CS), `tools/spi_master_rp2350.py`: frames of 1 to 16
bytes, 20 per setting, one transfer per byte with a gap between bytes, and
one transfer per frame (no gap); CPOL 0, CPHA 1.

### 2026-12-25

First run (0.5 ms between frames): the chip received every byte but missed
the first one to four bytes of frames after the fifth.  The chip's console
print of a frame takes 1.3 ms (measured with rdcycle), longer than the
master's pause, so the firmware was still printing when the next frame
began.  With 20 ms between frames:

| SCLK | gap 200 / 50 / 20 / 10 / 5 us | no gap |
|---|---|---|
| 100 kHz, 1, 2, 4 MHz | 20 / 20 frames each | 1 of 20 |
| 5 MHz | 2-5 of 20 (MISO one bit late) | 1 of 20 |
| 6, 8 MHz | 0 of 20 | 0 of 20 |

No gap fails by design: the chroma loads the reply at the first SCLK of the
next byte, and the firmware needs a few microseconds after the interrupt
to stage it (back to back, COMM is read after the next byte has started,
so the RX FIFO, which was right, disagreed with COMM there: 118 of the
912 bytes up to and including that mode at 100 kHz, 0 in the gapped
frames; the FIFO is the reliable path when the host is late).  Above 4 MHz the MISO path (two-flop
synchroniser, a state transition, the output latch: about five clocks at
60 MHz) is longer than half a bit, so the master samples the previous
bit.  CPHA 0 fails, as the chroma changes MISO on the rising edge.  The
CRC-8 printed by the chip matched the master's for every frame compared.
Total: 0 errors at the supported rates (100 kHz to 4 MHz).

## WS2812 (chroma_ws2812) driving a NeoPixel Jewel

Set-up: test/programs/ws2812, the prism-tui "flashy" animation (leddemo.c's
seven patterns: zip, star crossed, wipe, circle both ways, rainbow, a
two-colour fade) on a 7-LED Adafruit NeoPixel Jewel, data from `uo_out[1]`
(J_LA_UO pin 2), Saleae channel 0 on the same line.  Per LED the host writes
the GRB word to PRELOAD and a byte to TOGGLE (host bit 0 flips, the
interrupt clears), then polls CTRL[31], which the chroma raises when it has
taken the word; COMM 26 clocks (the short pulse), COMPARE 51 (the long one).

### 2026-12-25

Works first time.  40 s of console: 906 frames through six patterns, 0
interrupt timeouts, the longest wait for the chroma to take a word 27 us
(one 24-bit word is 31 us of wire time, so the host is always a word
ahead).  A one-second Saleae capture at 125 MS/s held 14 frames of the
circle pattern, each 168 bits = 7 words, the blue head and its two-step
tail walking one LED per frame, 80 ms apart as the pattern asks (one gap
of 53 ms where the pattern changed colour).

| pulse | measured | WS2812 datasheet |
|---|---|---|
| T0H | 0.464 us | 0.40 +- 0.15 |
| T1H | 0.888 us | 0.80 +- 0.15 |
| T0L | 0.880 us | 0.85 +- 0.15 |
| T1L | 0.464 us | 0.45 +- 0.15 |
| bit | 1.35 us | 1.25 +- 0.60 |

Each width is its count plus two clocks (the compare state and the
transition), so COMM 24 / COMPARE 47 would hit the nominal values; the
LEDs are happy as is.  Note for anyone porting leddemo.c: its set_color
packed red into the first byte; the WS2812 wants green first, so this
program packs GRB (confirmed by eye: the zip pattern fills red first).

## JTAG master (chroma_jtag_master) against a Zynq XC7Z020

Set-up: test/programs/jtag: TCK `uo1`, TMS `uo2`, TDI `uo3`, TDO `ui2`
(the chroma's pins) to a Xilinx 14-pin JTAG header (even pins VREF, TMS,
TCK, TDO, TDI; odd pins ground) on a "Zynq SL" XC7Z020 board.  In the end
wired straight from the Arty's Pmods through Digilent pass-through boards
(JA = uo_out, JC = ui_in), TCK twisted with its own ground.  The program:
a TDO level probe, a chain discovery (80 ones then 80 zeros in Shift-IR,
Shift-DR with BYPASS and Shift-DR after a reset: the delay of the 1 -> 0
edge is the register length), the IDCODEs, a 128-bit pattern through the
DR, the IR capture values, BYPASS, the IDCODE instruction explicitly, the
DAP's CTRL/STAT power-up handshake through DPACC (ACK and read-back) and
the IDCODEs again at 1, 2, 5 and 10 MHz; it repeats every 3 s for a logic
analyser.  Decoder for Saleae captures: a TAP state machine walked from the
TMS samples at TCK's rising edges (scratchpad jtag_decode.py).

### 2026-12-26

Result: everything passes, 0 errors.  IR chain 10 bits, DR 2 in BYPASS
and 64 with IDCODE; IDCODEs 23727093 (XC7Z020 PL TAP, nearest TDO) and
4BA00477 (ARM DAP); IR captures 110101 (PL: DONE 1, INIT 1, ISC off) and
0001; the 128-bit pattern delayed by exactly 64 bits; BYPASS f294 for
3ca5; DPACC write ACK OK, CTRL/STAT read back F0000000 (both power-up
ACKs beside the requests); IDCODEs 10/10 at 1, 2, 5 and 10 MHz TCK.

Getting there took most of a morning, none of it the chroma's fault:

1. **Test board erratum: U7 gate 3 pins swapped.**  The '126's third
   and fourth gates run Y, A, OE in pin order, the reverse of gates 1 and
   2; the schematic generator wired gate 3 like gate 1, so pin 9 (3A) has
   the JP_SWD_OE net and pin 10 (3OE) has `uo2`.  With the jumper at 2-3
   TMS is driven high when uo2 = 1 and floats when uo2 = 0, so a target's
   TMS pull-up holds its TAP in Test-Logic-Reset and TDO never drives.
   JTAG workaround: keep JP_SWD_OE at 2-3 and run a wire from a `uo2` pin
   (J_LA_UO pin 3) to J_JTAG pin 2; the gate and the wire never disagree.
   SWD needs the chroma's data and enable pins swapped (data on uo3, OE on
   uo2) until a respin exchanges pins 9 and 10.
2. **Crosstalk from TDO into TCK.**  With loose jumper wires bundled
   together the chain enumerated with the right lengths and IR captures
   but a wrong IDCODE stream, the same bits on every run and at every TCK
   rate.  Modelling one extra TCK edge at the Zynq every time TDO rises
   reproduced the observed 64 bits exactly (64/64, with the real IDCODEs
   as the register contents): TDO's rising edge couples a glitch onto TCK
   at the far end, 20 ns after TCK's own falling edge, and the Zynq clocks
   once more.  Constant-TDO tests (the length discovery) were immune,
   anything carrying data was smeared.  Fix: TCK twisted with its own
   ground and kept away from TDO and TDI.
3. The rest was pin counting: the Zynq board's silkscreen is on the
   underside, the Xilinx 14-pin header counted from the wrong end, a Pmod
   pass-through seated one column off (TDO then read TDI with zero delay,
   which no TAP can produce), and the Arty forgetting its bitstream at
   every power cycle (`make fpga` reloads it).  A level program
   (test/programs/jtag_levels: TCK, TMS, TDI high 30 s, low 30 s) and a
   meter at the target header settle such questions quickly.

## I2S microphone (chroma_i2s_mic) on the Arty

Set-up: an MSM261S4030H0 I2S MEMS microphone (24-bit data in a 32-bit
slot, L/R low = left channel, SD tri-stated outside its half) wired to the
Arty's Pmods through the pass-through boards: CK `uo1`, WS `uo2`, L/R
`uo3`, DA `ui1`, VDD 3.3 V from the Pmod.  Program `test/programs/i2s_mic`:
the chroma unfractured in shard 0 with PRELOAD 9 (CK 3.0 MHz, 46.875
kS/s), COMPARE 31, LIMIT3 3, the shard's SRAM FIFO under the chroma
(CFG0[31]); the microphone's first 300 ms discarded; then one-second
passes that pop byte triples into PSRAM B in a register-only loop and
afterwards print count, rate from rdcycle, min, max, mean, RMS about the
mean (first 8192 samples), FIFO overflows and idle polls, plus a 4096-
sample hex dump on the first pass.  Host side `docs/notes/i2s_mic_2026-12-27/
i2s_analyze.py` (numpy): statistics, alignment checks, a Hann-averaged
spectrum, an SVG plot.  No acoustic stimulus was available (the Mac's
sound was off): the judgement rests on the idle noise.

### 2026-12-27

Result: the capture is right.  Every pass counted 46,875 samples in
1,000 ms (46,874 S/s by rdcycle, the chroma's 60 MHz / 20 / 64 exactly),
0 FIFO overflows, about 49,700 idle status polls per 46,875 samples (the
TinyQV loop has roughly one spare poll per sample).  Over 17 passes the
mean (DC offset) stayed within -23 .. +22 LSB of zero on the 24-bit
scale, the RMS 770 .. 1074 LSB (-78 dBFS), extremes about +-4000 LSB.  The
4096-sample dump: 2547 distinct values, top byte only 0x00 / 0xff, no
sample-to-sample jump above 2^20, every one of the 24 bits toggling, no
value beyond half scale; the spectrum rises below 500 Hz (46 and 137 Hz
bins strongest at -84 dBFS, room and handling noise) and is flat at about
-114 dB per bin above 1 kHz with no comb and no tone, which is what a
correctly aligned, two's-complement MSB-first stream of a quiet room looks
like (a bit slip would put most samples at +-full scale and a comb in the
spectrum).  Plot: `docs/notes/i2s_mic_2026-12-27/capture.svg`.

Tone test, the same day: with the program dumping 4096 samples on every
pass (`DUMP_EVERY_PASS`), the Mac played 1000, 2500, 440 and 6000 Hz for
6 s each.  The strongest bin of each pass (zero-padded Hann FFT, 2.9 Hz
resolution) was 1001.4, 2500.5, 440.6 and 5999.6 Hz, each within one
resolution step of the tone, which pins the sample rate to 46,875 S/s
within 0.1 % (both ends run from crystals); the tones stood 45 to 70 dB
above the median bin with the second harmonic at -38 to -70 dB (speaker
and room, not the data path), the loudest at -44 dBFS = 53,000 LSB, and
the passes in the gaps between tones fell back to the quiet-room floor.
A broad hump near 17-20 kHz in every pass is the MEMS element's
resonance and the part's internal noise shaping.  `console_tones.txt`,
`tone_passes.txt`, `mic_passes.py`, `mic_tone_plot.py`,
`tone_spectra.svg` in the notes directory.

Two things learnt on the way:

1. **The host loop, not the chroma, sets the rate.**  The first program
   kept its statistics in a struct and stored each sample through a
   pointer: with TinyQV's code in QSPI flash and its data in QSPI PSRAM
   that loop managed 40.4 kS/s, the SRAM FIFO filled every pass and the
   byte framing slipped (min / max at full scale).  Keeping the loop to
   one status read, three FIFO byte reads and one PSRAM store, with the
   statistics computed afterwards from the stored words, reads 46.9 kS/s
   with headroom.  A print between passes costs more than the 14.5 ms the
   SRAM FIFO holds, so each pass starts with a disable / flush / enable to
   restore the framing (the chroma's first push after enable is always a
   sample's first byte).
2. **One run captured garbage from its first pass** (runs of equal bits,
   full-scale swings, the low bits mostly zero) with the same binary that
   was clean in the run before and after; it followed a re-flash during
   which the microphone's clock had stopped mid-frame.  Not reproduced in
   the next three flashes.  Suspects: a marginal jumper, or the microphone
   needing its clock removed longer than a reset.  Worth a repeat with the
   Saleae on CK / WS / DA if it recurs.

The tone test (a known frequency played at the microphone, the peak read off
the spectrum) is the paragraph above: four tones recovered within 0.1 %.
