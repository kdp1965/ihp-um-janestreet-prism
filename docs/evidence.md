# Evidence ledger

**The rule: no claim stronger than the command behind it.**  Every
statement the [README](../README.md), the [chroma library](chromas.md),
the [datasheet](info.md) and the [verification log](chroma_verification_log.md)
make about PRISM is listed here with the artifact that backs it, the
command that reproduces it, the last measured result and a strength grade.
Where a claim cannot be backed, or two documents disagree, that is written
down at the end rather than papered over.

**In one screen** (the tables below are the receipts):

- **Silicon**: an 8x4 CMOS5L tile, routed and signed off (DRC, LVS, antenna 0; precheck as in [A](#a-the-silicon-flow)). 60 MHz on a typical die with +0.6 ns, 45 MHz guaranteed at the slow corner; the miss is explained path by path in A.
- **RTL simulation**: 148 cocotb tests pass on every push, 135 of them PRISM, one per chroma plus the datapath units ([B](#b-simulation)).
- **Gate level**: the same tests on the submitted netlist: 119 pass, 11 white-box skips, 2 guard-less white-box FAILs, 0 logic failures ([B](#b-simulation)).
- **Real devices**: 23 of the 51 chromas have driven real hardware from the FPGA build of the same RTL (a CAN stick, a USB thumb drive, an Ethernet switch, a Zynq JTAG port, a PS/2 mouse, a MEMS microphone, a flash chip, an OLED and more), each with numbers and a date ([C](#c-the-chromas)). 7 chromas are RTL-only.
- **Formal**: six SymbiYosys properties on the real RTL (both FIFOs, the CRC counter mode, the debugger halt, fracture isolation, the SRAM FIFO); two proven by k-induction, four bounded to 24-30 cycles, every cover reached, five planted bugs all caught, one real finding about halted pins ([F](#f-formal-properties)).
- **Firmware**: NuttX drivers and shell on the chip for Ethernet, USB serial and host, PS/2, QSPI flash ([D](#d-firmware-and-drivers)).
- **What is not proven**: 15 named gaps, from the I2C slave's open bit-shift failure to an unexplained power-grid count in the metrics ([Trust base and gaps](#trust-base-and-gaps)), and 8 places where the documents disagreed, 5 of them since fixed ([Discrepancies](#discrepancies-found-while-writing-this-ledger)).
- **Check it yourself**: three commands, 30 minutes ([How to verify](#how-to-verify-in-30-minutes)).

Written 2026-12-27 against the repository at GitHub `main` bbbb169 plus the
uncommitted work of 2026-12-25 to 2026-12-27 (CAN, I2C, SPI slave, WS2812,
JTAG and I2S microphone board sessions, the I2S chroma).

**Strength grades**

| Grade | Meaning |
| --- | --- |
| `proven-in-CI` | runs on every push in a GitHub workflow; the badge is the evidence |
| `run-locally-log-committed` | too long or too tool-bound for CI; run on the author's machine, the log or result file is in the repository |
| `board-measured` | observed on the Arty A7 FPGA build of the same RTL against a real device, recorded with numbers in the verification log; **not silicon** |
| `simulated-only` | a cocotb test against a model of the other device, nothing else |
| `inferred` | follows from measured facts plus reasoning, not itself measured |
| `claimed-untested` | stated in a document with no artifact behind it |

**How to read the tables.**  Paths are relative to the repository root.
"RTL suite" means `make -C test prism.test`; "gate level" means the same
tests on `test/gate_level_netlist.v` (= `local_build/nl`, the netlist of the
submitted layout) run by `test/gate_level/run_gl.sh`.  Board results name
the device, the program under `test/programs/` and the date of the log
entry.  The FPGA build differs from the chip in the ways the verification
log's "test set-up" section lists (behavioural CFGMEM, flop configuration
registers, block-RAM FIFOs, a TinyQV without latches, and it has never met
60 MHz); a board result therefore verifies the RTL and the firmware, not the
layout.

---

## A. The silicon flow

| Claim | Evidence | How to reproduce | Last result | Date | Strength |
| --- | --- | --- | --- | --- | --- |
| The design is an 8x4 Tiny Tapeout tile in IHP SG13CMOS5L, `tt_um_pettit_js_prism`, specified at 60 MHz | `info.yaml` (`tiles: "8x4"`, `clock_hz: 60000000`) | read the file | as stated | 2026-12-19 | proven-in-CI (the gds workflow builds from it) |
| The submitted GDS is the local build of run `rs2` / `rs2_fix` (SRAMs stacked at the right edge, LibreLane 3.1.0), published by the gds workflow | `local_build/` (gds, lef, nl, metrics.json), `src/config.json` (the recipe), `docs/hardening.md` "rs2 (2026-12-24, PROMOTED)" | `gh run list --workflow gds`; the workflow's `custom_gds` step packages `local_build/` | gds workflow `success` on bbbb169 | 2026-12-25 | proven-in-CI |
| Tiny Tapeout precheck passes | gds workflow step "Run Tiny Tapeout Precheck" (`.github/workflows/gds.yaml`) | `gh run view <id>` of the gds run | success on bbbb169 (the first push, 34fde74, failed the pin-width check; `rs2_fix` widened the VGND stripe to 2.1 um, `docs/hardening.md`) | 2026-12-25 | proven-in-CI |
| DRC 0, LVS 0, antenna 0 | `local_build/metrics.json`: `klayout__drc_error__count 0`, `design__lvs_error__count 0`, `route__antenna_violation__count 0`, `antenna__violating__nets 0` | `python3 -c 'import json;print(json.load(open("local_build/metrics.json"))["klayout__drc_error__count"])'` | 0 / 0 / 0 | 2026-12-24 | run-locally-log-committed (the precheck repeats DRC in CI) |
| Power grid: every VPWR / VGND shape connected | `docs/hardening.md` rs2 (IR drop 0.25 mV; the strip's PSM-0069 disconnection absent after the stripe fix). `local_build/metrics.json` also carries `design__power_grid_violation__count 212` (VPWR 138, VGND 74), which **no document in the repository explains** (gap 15) | the IR-drop report of the run (not committed) | IR drop 0.25 mV, no PSM-0069 | 2026-12-24 | run-locally-log-committed for the IR-drop statement; the 212 count is unexplained |
| Timing at 14.5 ns with a 5 % derate: setup typ +0.595 ns, fast +1.290 ns, slow (1.08 V, 125 C) -7.312 ns; hold fast +0.068 ns, typ +0.233 ns | `docs/hardening.md` rs2 paragraph; `docs/notes/librelane31_recipe.md` table (every candidate run side by side); the STA reports inside the run directory are **not** committed | re-run the flow from `src/config.json` (hours) or read the recipe table | as stated; the README's "+0.60 / +0.07 / -7.3" are the same numbers rounded | 2026-12-24 | run-locally-log-committed (summary only; the raw STA report is not in the repo) |
| Fmax per corner of the submitted layout: fast 107.9 MHz, typical 71.9 MHz, slow (1.08 V, 125 C) 45.8 MHz; the slow corner closes at 45 MHz, not 60 | `04-openroad-stapostpnr/frequencies.rpt` and `nom_slow_1p08V_125C/max.rpt` of run `rs2_fix` (local run directory, not committed; numbers copied here 2026-12-27) | re-run the flow, or `sta` on `local_build/nl` with the PDK libs | 755 violating endpoints, TNS -2191 ns at 14.5 ns | 2026-12-27 | run-locally (summary copied; raw report not in the repo) |
| Where the slow-corner nanoseconds are: the 8 worst paths (-7.3 to -6.2 ns) run from shard 1's state index through the host read-back multiplexer into `i_peripherals.data_out[7:0]`; the next group (about -4.9 ns) ends in the shards' `count1` / `crc_value` adders. 754 of the 755 violating paths carry hold-fix delay cells (3,441 `dlygate` cells in the netlist, placed for the fast-corner hold margin of 0.08 ns) and 3 to 5 ns of small fanout buffers (5,047); the worst path has 4.9 of its 22 ns in them. Without the delay cells the worst slack would be -5.2 ns; without the fanout buffers as well -2.4 ns with 90 paths still negative | same `max.rpt`, counted with awk over the 2,000 reported paths; `local_build/nl/tt_um_pettit_js_prism.nl.v` for the cell counts | `grep -c dlygate local_build/nl/*.nl.v`; the path breakdown needs the run directory | as stated | 2026-12-27 | measured on the signed-off report |
| Operating specification derived from the above: 60 MHz on a typical die (the demo board's room-temperature, 1.2 V operating point, +0.6 ns margin) and 45 MHz guaranteed at the slow corner. At 45 MHz every chroma keeps working except the two that need the clock: 10BASE-T receive keeps its margin down to 50 MHz (`docs/info.md`, Manchester recoverer section) and USB full speed needs 48 MHz | `docs/info.md`, `README.md` hardening table | set the demo board clock to 45 MHz and run the board programs | not board-tested at 45 MHz (the FPGA build runs at 60 MHz) | 2026-12-27 | inferred |
| Utilisation 71.9 %, 43,855 standard cells, 2 SRAM macros, 7,793 flops | `local_build/metrics.json` (`design__instance__utilization`, `design__instance__count__stdcell`, `..__macros`, `..__class:sequential_cell`) | read the file | 0.7194 / 43855 / 2 / 7793 | 2026-12-24 | run-locally-log-committed |
| The CFGMEM state table is latches placed as standard cells (no macro) | `src/config.json` (`CFGMEM_LATCH`), `docs/hardening.md` "latch (2026-12-22)" | synthesise with the define | 2 macros in the metrics = the SRAMs only | 2026-12-23 | run-locally-log-committed |

## B. Simulation

| Claim | Evidence | How to reproduce | Last result | Date | Strength |
| --- | --- | --- | --- | --- | --- |
| The RTL suite passes: 8 CPU / basic, 1 program, 2 UART, 132 PRISM, 1 CFGMEM, 1 gamepad | `.github/workflows/test.yaml` runs `make` in `test/` and fails on any `<failure>` in `results.xml`; `test/Makefile` lists the suites | `make -C test` (all) or `make -C test prism.test` (PRISM only, Icarus, ~1 h) | test workflow `success` on bbbb169 | 2026-12-25 | proven-in-CI |
| Each PRISM test loads its chroma through the CFGMEM loader exactly as software does, then drives the pins with a model of the other device | `test/user_peripherals/prism/bench.py` (loader), `models.py` (the device models), `prism_tests.py` (one class per chroma), `test.py` (the test list) | `TESTCASE=test_<name> MODULE=user_peripherals.prism.test make -C test -f test_basic.mk` | per chroma, see section C | 2026-12-25 | proven-in-CI |
| The compiled tables in `chromas/output/` are what the compiler produces from the sources | `chromas/Makefile` target `check` recompiles every chroma into a scratch directory and `cmp`s all four outputs and the test copies | `make -C chromas check` (needs yosys-prism, `make -C chromas yosys`) | "check: all 50 chromas reproduce output/ and the test copies" expected; last run not logged in the repo | 2026-12-24 | claimed-untested as a logged result (the target exists; its last run is not recorded) |
| Static lint of every chroma against its table (spilled legs, state codes vs localparams, dropped conditions, `cond_out` in legs, FIFO push spacing, CFG0 enables) | `chromas/chroma_check.py`, `make -C chromas lint` | `make -C chromas lint` | exit 1 on 2026-12-27: 20 ERROR lines in four chromas (see discrepancy 9); not in CI | 2026-12-27 | tested, fails |
| Gate-level: the PRISM suite on the submitted netlist, 132 tests, 119 pass, 13 white-box, 0 logic failures; basic suite 8 of 8 | `test/gate_level/gl_prism.log` (`TESTS=132 PASS=119 FAIL=2 SKIP=11`, `GL RUN DONE 2026-12-24T23:27Z`), `gl_prism_results.xml`, `gl_basic.log` (`TESTS=8 PASS=8`), `run_gl.sh` | `test/gate_level/run_gl.sh` (~4.5 h, needs iverilog + cocotb + `PDK_ROOT` for the SRAM models) | as stated. The 13 white-box tests: `test_trace`, `test_timer2`, `test_sampler`, `test_sdadc2`, `test_sddac2`, `test_sdplot_adc`, `test_sdplot_dac`, `test_mfm_flux`, `test_mfm_loop`, `test_mfm_dec`, `test_mfm_real` (SKIP) and `test_sdadc`, `test_sddac` (FAIL: they lacked the skip guard and died on the hierarchy probe before testing anything; the guard was added afterwards and the log was not re-run) | 2026-12-24 | run-locally-log-committed |
| Gate-level for the I2S microphone chroma (added after the 2026-12-24 run) | `docs/notes/i2s_mic_2026-12-27/gl_i2s.log` (`TESTS=1 PASS=1`, 192 s), `rtl_i2s.log` | `TESTCASE=test_i2s_mic GATES=yes MODULE=user_peripherals.prism.test make -C test -f test_basic.mk` | PASS | 2026-12-27 | run-locally-log-committed |
| Firmware tests: TinyQV programs from simulated QSPI flash and PSRAM (CFGMEM loader, SDK, both DMA engines, Ethernet to and from memory, VGA from the frame buffer) | `test/test_prog.mk`, `test/programs/{cfgmem_verify,sdk_check,dma_verify,txdma_verify,ethtx_verify,ethloop_verify,ethring_verify,vga_verify}`, `test/test_*_verify.py` | `make -C test <name>` (e.g. `make -C test vga_verify`) | pass at RTL (the test workflow runs `prog-results.xml`, one program); the README states the firmware tests were last run at gate level on the **previous** layout | 2026-12-25 | proven-in-CI for the one program in `prog-results.xml`; run-locally-unlogged for the others at RTL; gate level **not on this netlist** |
| The CFGMEM loader shifts patterns into every bank and reads every row back | `test/programs/cfgmem_verify`, `test/test_cfgmem_verify.py`, `test/user_peripherals/cfgmem` | `make -C test cfgmem_verify` | passes (test workflow, `peri-cfgmem.test.xml`) | 2026-12-25 | proven-in-CI |

## C. The chromas

Columns: RTL test (all pass in CI); gate level on the 2026-12-24 netlist
run (pass, or "white-box" = probes internal signals and is skipped there);
board = the device, program and date, from `chroma_verification_log.md`
unless another file is named.  Strength is the strongest grade the row
reaches.  Pins, datapath use and host protocol per chroma are in
[chromas.md](chromas.md); this table does not repeat them.

| Chroma | States | Machine | RTL test | Gate level | Board | Strength |
| --- | ---: | --- | --- | --- | --- | --- |
| `uart_tx` | 10 | one shard | `test_uart_tx`, `test_uart_loop` | pass | FTDI USB-serial adapter, `test/programs/uart`, 115200 to 3 Mbaud, 10,512 bytes, 0 errors (2026-12-24) | board-measured |
| `uart_rx` | 5 | one shard | `test_uart_rx`, `test_uart_loop` | pass | as `uart_tx` (fractured pair) | board-measured |
| `spislave` | 7 | one shard | `test_spislave` | pass | RP2350 demo-board SPI0, `test/programs/spi_slave`, 20 frames per setting, 0 errors 100 kHz to 4 MHz with gaps >= 5 us; > 4 MHz and back-to-back fail by design (2026-12-25) | board-measured |
| `spi_master` | 17 | unfractured | `test_spi_master` | pass | W25Q128 on the test board, `test/programs/spi`: 03h / 0Bh / 6Bh / EBh reads, erase, 02h / 32h programs, 739 frames 0 errors at 15 MHz; 30 MHz reads one bit late (the 2026-12-24 "30 MHz works" was of erased flash, retracted in the log); NuttX QSPI + SmartFS `fstest` (2026-12-24) | board-measured |
| `i2c_master` | 25 | unfractured | `test_i2c_master` | pass | SSD1306 OLED, `test/programs/i2c`, 20 / 100 / 400 kHz, 271 frames 0 failures after the 1 nF came off line A (2026-12-25) | board-measured |
| `i2c_slave` | 13 | unfractured | `test_i2c_slave` | pass | RP2350 master, `test/programs/i2c_slave`: scan, NAK and short writes right; 8-byte write-read pairs fail from read-back bounce on the unfiltered board (2 extra SCL edges per 100, 15 per 100 on SDA, measured with an edge-count chroma; a 22 pF filter made SCL 12 per 100, removed again) (2026-12-27) | simulated-only (board fault: the read-back has no hysteresis) |
| `i2c_slave_deb` | 27 | unfractured | `test_i2c_slave_deb` (bouncing lines), `test_i2c_slave_glitch_teeth` (the 13-state chroma on them, `expect_fail`) | not yet run | RP2350 master, `test/i2c_slave_deb.hex` (2026-12-27): every check at 10, 100 and 400 kHz with 2.2 k pull-ups, COMPARE 8 and the quiet program (123 writes, 0 errors; the 13-state chroma: 7-11 short writes per leg); the 400 kHz failures of 2026-12-27 were the program's UART printing (Saleae: clean bus) and COMPARE 12, which NAKs the first data byte at 400 kHz (cause open, log) | board-measured at 10 / 100 / 400 kHz |
| `onewire` | 16 | unfractured | `test_onewire` | pass | none | simulated-only |
| `ws2812` | 8 | one shard | `test_ws2812`, `test_fractured` | pass | 7-LED NeoPixel Jewel, `test/programs/ws2812`, Saleae: every frame decoded right, pulse widths in the datasheet windows (2026-12-25) | board-measured |
| `encoder` | 5 | one shard | `test_encoder`, `test_fractured` | pass | EC11 on the test board, `test/programs/encoder`, count-exact over eight revolutions; `docs/notes/encoder_board_notes.md` (2026-12-24) | board-measured |
| `gpio24` | 7 | one shard | `test_gpio24` | pass | none (also run from firmware against 74165 / 74595 models in `cfgmem_verify`) | simulated-only |
| `pio` | 5 | unfractured | `test_pio` | pass | none | simulated-only |
| `usb_ls` | 32 | unfractured | `test_usb_device` | pass | a Mac, `ioreg` enumeration; NuttX `tinyqv_usbser.c` shell over vendor requests at 7.8 KB/s (2026-12-20) | board-measured |
| `usb_fs` | 32 | unfractured | `test_usb_fs_device`, `test_usb_fs_48`, `test_usb_fs_p4_*` / `p5_*` (64 PID-phase cases) | pass | a Mac at 60 and 48 MHz, nsh over CDC ACM; the 48 MHz "token that read as SOF" root-caused to the recoverer's strobe spacing and fixed in `prism_mrx.v` (2026-12-21) | board-measured |
| `usb_fs_host` | 24 | unfractured | `test_usb_fs_host`, `test_usb_fs_host_4`, `test_usb_fs_host_reset` | pass | FTDI cable loopback 59 of 59, a thumb drive's boot sector, keyboard + mouse dongle under NuttX's USB host driver (2026-12-22/23) | board-measured |
| `usb_ls_host` | 24 | unfractured | `test_usb_ls_host` | pass | a low-speed keyboard enumerated and polled, key reports decoded (2026-12-24) | board-measured |
| `eth_tx` | 16 | one shard, pair | `test_ethernet_tx`, `test_ethernet_loop`; firmware `ethtx_verify`, `ethring_verify` | pass | LAN switch, NuttX `tinyqv_eth.c`: DHCP, ping, telnet, wget (2026-12-20) | board-measured |
| `eth_rx` | 4 | one shard, pair | `test_ethernet_rx`, `test_ethernet_loop`; firmware `ethloop_verify` | pass | LAN switch, `ethsniff` + RX DMA ring: 41 of 41 frames CRC-correct (2026-12-20) | board-measured |
| `can_tx` | 13 | one shard, pair | `test_can_tx`, `test_can_loop` | pass | candleLight USB adapter at 500 kbit/s, `test/programs/can`: 100 frames echoed, 100 decoded by the stick, 0 errors, round trip 0.7 / 1.3 / 1.9 ms (2026-12-25) | board-measured |
| `can_rx` | 13 | one shard, pair | `test_can_rx`, `test_can_loop` | pass | as `can_tx`; two RTL-free chroma fixes found on the board (ACK polarity, ACK timing, the post-CRC stuff bit), all folded back into the tests | board-measured |
| `hdlc_tx` | 11 | one shard | `test_hdlc_tx`, `test_hdlc_loop` | pass | none | simulated-only |
| `hdlc_rx` | 10 | one shard | `test_hdlc_rx`, `test_hdlc_loop` | pass | none | simulated-only |
| `lin_slave` | 31 | unfractured | `test_lin`, `test_lin_rates` | pass | none; `docs/notes/chroma_lin_notes.md` | simulated-only |
| `m1553_rx` | 13 | fractured pair | `test_m1553`, `test_m1553_rate` | pass | none; `docs/notes/chroma_1553_notes.md` | simulated-only |
| `m1553_tx` | 13 | fractured pair | `test_m1553`, `test_m1553_rate` | pass | none | simulated-only |
| `jtag_master` | 14 | unfractured | `test_jtag_master` | pass | Zynq XC7Z020, `test/programs/jtag`: both IDCODEs, BYPASS, 128-bit DR pattern, DAP power-up via DPACC, 10 of 10 at 1 / 2 / 5 / 10 MHz TCK (2026-12-26) | board-measured |
| `swd_host` | 20 | unfractured | `test_swd_host` | pass | none (blocked on the test board's U7 erratum until pins are swapped in the chroma) | simulated-only |
| `ps2_host` | 16 | one shard | `test_ps2_host` | pass | optical mouse, `test/programs/ps2`: 1059 packets 0 errors **with 1 nF on CLK**; one frame in four lost without it (2026-12-22/24/25) | board-measured, with a board condition |
| `ps2_host_deb` | 24 | unfractured | `test_ps2_host_deb` | pass | mouse and keyboard, 0 errors unfiltered; NuttX `tinyqv_ps2.c` /dev/mouse0 (2026-12-22) | board-measured |
| `spw_tx` | 15 | one shard, link | `test_spw_tx`, `test_spw_tx_fractured`, `test_spw_link` | pass | none | simulated-only |
| `spw_rx` | 15 | one shard, link | `test_spw_rx`, `test_spw_link` | pass | none | simulated-only |
| `vga_px` | 6 | one shard, with `vga_ln` | `test_vga`, `test_vga_pins`; firmware `vga_verify` | pass | Tiny VGA Pmod, 160 x 120 on a monitor, checked by `vga_check.v` and a second board; NuttX `tinyqv_vga.c` (2026-12-11, long section with retractions) | board-measured |
| `vga_ln` | 5 | one shard, with `vga_px` | as `vga_px` | pass | as `vga_px` | board-measured |
| `adpcm` | 30 | unfractured | `test_adpcm` | pass | clips from flash decoded bit-exactly against the Python model, `docs/notes/adpcm_board_notes.md` (2026-12-24) | board-measured |
| `sddac` | 5 | one shard | `test_sddac` | white-box (FAIL in the log for the missing guard; nothing ran) | none; `docs/notes/chroma_sigma_delta_notes.md` | simulated-only (RTL only) |
| `sddac2` | 5 | one shard | `test_sddac2` | white-box | PDM at 60 Mb/s into the audio Pmod, spectra measured with a Saleae (2026-12-24) | board-measured |
| `sdadc` | 2 | one shard | `test_sdadc` | white-box (FAIL, as `sddac`) | none; the ADC / DAC daughter card for it is designed, not yet built | simulated-only (RTL only) |
| `sdadc2` | 6 | one shard | `test_sdadc2` | white-box | none | simulated-only (RTL only) |
| `i2s_mic` | 10 | one shard | `test_i2s_mic` | pass (separate run, `docs/notes/i2s_mic_2026-12-27/gl_i2s.log`) | MSM261S4030H0 on the Arty, `test/programs/i2s_mic`: 46,875 S/s, 0 overflows, -78 dBFS floor, tones at 440 to 6000 Hz within 0.1 % (2026-12-27) | board-measured |
| `prbs_gen` | 6 | one shard, pair | `test_prbs` | pass | none; `docs/notes/chroma_prbs_notes.md` | simulated-only |
| `prbs_chk` | 7 | one shard, pair | `test_prbs` | pass | none | simulated-only |
| `mfm_flux` | 5 | one shard | `test_mfm_flux`, `test_mfm_loop`, `test_mfm_real` | white-box | none; `test_mfm_real` replays real KryoFlux / SCP captures (`test/mfm_flux/`, git-excluded data); `docs/notes/chroma_mfm_notes.md` | simulated-only (RTL only, on real captures) |
| `mfm_play` | 10 | one shard | `test_mfm_loop` | white-box | none | simulated-only (RTL only) |
| `mfm_dec` | 16 | one shard | `test_mfm_dec` | white-box | none | simulated-only (RTL only, on real captures) |
| `fifo_loop` (unit) | 3 | unit | `test_fifo_loop`, `test_fifo32`, `test_sram_fifo` | pass | n/a | simulated-only |
| `edge` (unit) | 3 | unit | `test_edge`, `test_sampler` | `test_edge` pass, `test_sampler` white-box | n/a | simulated-only |
| `const_tab` (unit) | 14 | unit | `test_const_table` | pass | n/a | simulated-only |
| `counter` (unit) | 7 | unit | `test_counter` | pass | n/a | simulated-only |
| `count3` (unit) | 9 | unit | `test_count3` | pass | n/a | simulated-only |
| `cnt_paths` (unit) | 24 | unit | `test_cnt_paths` | pass | n/a; `docs/notes/counter_paths_notes.md` | simulated-only |
| `spw_fct_stub` (unit) | 3 | unit | `test_spw_link` | pass | n/a | simulated-only |

Also exercised in CI without a chroma of their own: `test_registers`,
`test_stew_integrity`, `test_fractured`, `test_trace` (white-box at gate
level), `test_timer2` (white-box).

**Count.**  51 chroma sources (`ls chromas/chroma_*.v`), 7 of them unit
tests (i2c_slave_deb added 2026-12-27).  Board-measured rows above: 23 (uart_tx, uart_rx, spislave,
spi_master, i2c_master, ws2812, encoder, usb_ls, usb_fs, usb_fs_host,
usb_ls_host, eth_tx, eth_rx, can_tx, can_rx, jtag_master, ps2_host,
ps2_host_deb, vga_px, vga_ln, adpcm, sddac2, i2s_mic).

## D. Firmware and drivers

| Claim | Evidence | How to reproduce | Last result | Date | Strength |
| --- | --- | --- | --- | --- | --- |
| `prism.h` in the tinyQV-sdk drives PRISM from C (`PRISM_CONFIG` selects the Jane Street register map) | `test/programs/sdk_check/main.c`, `test/test_sdk_check.py`, the [tinyQV-sdk](https://github.com/kdp1965/tinyQV-sdk) repository | `make -C test sdk_check` | passes at RTL | 2026-12-24 | run-locally-unlogged (the program is in the repo; the run is not in CI) |
| NuttX runs on the chip's RTL with drivers for Ethernet, USB serial, USB host, PS/2, VGA, QSPI flash | driver names in the verification log: `tinyqv_eth.c`, `tinyqv_usbser.c`, `tinyqv_ps2.c`, `tinyqv_vga.c`, `tinyqv_qspi.c`, `tinyqv_div64.c` (the USB host driver is not named in this repository's documents); the sources live in the author's NuttX fork (tinyqv branch), **not in this repository** | build the `janestreet-prism:*` configurations in that fork | DHCP / ping / telnet / wget, nsh over USB, HID, /dev/mouse0, SmartFS `fstest`: all board-measured, dates per row in section C | 2026-12-20 to 24 | board-measured, source external |
| TinyQV interrupt-during-multi-register-store hang found and worked around | verification log VGA section items 2, 3, 22, 23 (`src/tinyQV/cpu/cpu.v`), `test/irq_store_repro/` | `test/irq_store_repro/run.sh stock|rtl|gl "<instructions>"` | reproducer passes with the narrowed fix; firmware avoids `sw2 / lw2` | 2026-12-11 | run-locally-log-committed (the reproducer) |
| Board programs for every board-measured chroma | `test/programs/{uart,spi,spi_slave,i2c,i2c_slave,can,ws2812,encoder,jtag,jtag_levels,ps2 (DEB=1 for ps2_host_deb),usbdev,usbdev_fs,usbhost_fs,adpcm_play,i2s_mic,ethsniff,ethwire}` and their `test/*.hex` | `make -C test/programs/<name>`; `fpga/arty_a7/board_test.py test/<name>.hex debug <s> <port>` | as in section C | 2026-12-27 | board-measured |

## E. Tooling

| Claim | Evidence | How to reproduce | Last result | Date | Strength |
| --- | --- | --- | --- | --- | --- |
| yosys-prism compiles an ordinary Verilog state machine into the 32-row table | `chromas/Makefile` (`synth_prism`), the [yosys-prism](https://github.com/kdp1965/yosys-prism) repository, `chromas/output/*.lst` | `make -C chromas` after `make -C chromas yosys` | every chroma compiles; outputs committed | 2026-12-24 | run-locally-log-committed (the outputs are the log) |
| Every chroma also exists in Hardcaml and the two compilers' tables are cycle-equivalent | `chromas_hardcaml/*.ml` (49 files), `chromas_hardcaml/README.md`, the [hardcaml-prism](https://github.com/kdp1965/hardcaml-prism) repository, `make equiv` | `make -C chromas_hardcaml equiv` (OCaml 5 switch with Hardcaml 0.17) | "all 49 are equivalent" per the README; no log file in this repository; `i2s_mic.ml` does not exist yet, so the current library is 49 of 50 | 2026-12-25 | run-locally-unlogged |
| `chroma_check.py` catches the compiler's silent traps (spills, code order, dropped conditions, cond_out in legs, FIFO spacing, enables) | `chromas/chroma_check.py`, `docs/chromas.md` "Checking a chroma" | `make -C chromas lint` | not logged | 2026-12-24 | claimed-untested as a logged result |
| The STEW decode in `prism.v` is generated from the compiler configuration | `chromas/stew_map.py`, `make -C chromas stew-map`, `chromas/tinyqv32.cfg` | run the target and `git diff src/user_peripherals/prism/prism.v` | no diff expected | 2026-12-24 | run-locally-unlogged |
| The hardened layout is reproducible from the repository | `src/config.json` (recipe), `flow.py`, `librelane_plugin_prism_pdn.py`, `docs/hardening.md`, `docs/notes/librelane31_recipe.md` | the gds workflow (`custom_gds`) rebuilds nothing: it publishes `local_build/`; a local re-harden follows `docs/hardening.md` | the same recipe produced rs2; placement is a draw, so a re-run gives a different but equivalent layout | 2026-12-24 | inferred (bit-for-bit reproduction is not claimed) |

---

## F. Formal properties

`formal/` (2026-12-27): SymbiYosys 0.62 on the unmodified RTL, wrappers in
`formal/tb/`, five mutants in `formal/mutants/` that the same properties
must catch, a driver that exits non-zero unless every property passes its
bound, every cover is reached and every mutant fails.  The only RTL change
is a formal-only block of internal invariants at the end of `prism_fifo.v`
(synthesis byte-identical, 522 cells before and after).  Run: `make -C
formal` (19 min with -j4) or `make -C formal one ONLY=p1` (seconds); the
table is `formal/results.md`, the semantics and assumptions `formal/README.md`.

| Property | BMC | k-induction | Covers | Strength |
|---|---|---|---|---|
| P1 flop FIFO occupancy, full / empty / almost flags | pass, depth 40 | **proven**, depth 20 | 4 of 4 | proven under its assumptions |
| P2 flop FIFO ordering, n-th byte in = n-th byte out | pass, depth 30 | open at depth 10 | 1 of 1 | bounded |
| P3 CRC unit counter mode, >= compare, step table, export | pass, depth 40 | **proven**, depth 10 | 4 of 4 | proven under its assumptions |
| P4 a halted shard freezes its state index and outputs | pass, depth 30 | open at depth 12 | 4 of 4 | bounded, and qualified (below) |
| P5 fracture isolation, bank-B addressing | pass, depth 30 | open at depth 12 | 3 of 3 | bounded |
| P6 SRAM FIFO byte integrity across word lanes, count, read gap | pass, depth 24 | open at depth 10 | 4 of 4 | bounded (AW 2, behavioural SRAM) |
| m1-m5 planted bugs (row decode off by one, `full` never, > for >=, halt hold dropped, SRAM lane lost) | all FAIL as required | | | the properties have teeth |

"Bounded" means the base case holds for the listed depth after reset but
the induction step finds an unreachable state that breaks the assertion;
closing it needs strengthening invariants that tie the wrapper's model to
the RTL's internal state.  Assumptions that narrow the claims are listed
per property in `formal/README.md` (reset only in cycle 0, pushes three
clocks apart for P2, the host reading STATUS between writes for P4,
FRAC_CFG written only while disabled for P5, no load / repush for P6).

Finding F1-F3 (`p4x_halt_outputs_finding`, real RTL behaviour, reported
not fixed): a shard halted by halt_req with an entry breakpoint armed on
its current state re-enters the halt every clock and its pins follow the
live outputs instead of holding; the halt snapshot register is shared by
both shards; fractured, the snapshot is the OR of both shards' outputs.
Debugger corner cases only; the datapath is frozen by the `exec` gate
regardless, and a step is one clock of real execution.  The documentation
sentence "a halted shard freezes its pins" is true except in these cases.
P4.b is stated under the assumption that excludes them.

## Trust base and gaps

**What is only simulated.**  Every chroma marked `simulated-only` in
section C (16 protocol chromas and the 7 unit tests) has run against a
cocotb model of its counterpart written by the same author, never against
a device.  The models are independent of the RTL but not of the author's
reading of the specification; the places where that bit back on the board
(CAN ACK polarity and timing, PS/2 crosstalk, I2C read-back filtering) are
the reason the board column exists.  The MFM chromas are a partial
exception: their tests replay flux captured from real disks by other
people's hardware.

**What is board-measured, and what that does not cover.**  "Board" is the
Arty A7 build of the same RTL.  It verifies logic, firmware and protocol
compliance against real devices.  It does **not** verify the layout, the
timing of the slow corner, the latch-based CFGMEM, the SRAM macros or the
pads: those rest on the gate-level simulation (logic, unit delays) and the
signoff numbers of section A.  No silicon exists yet.

**What is inferred.**  The reading of the 212 power-grid "violations" as
abstract-OBS false hits; the slow-corner statement; that a re-harden from
`src/config.json` reproduces an equivalent layout; that the SPI master's
30 MHz read budget on the chip matches the FPGA board's (pads and the Tiny
Tapeout mux are modelled, not measured).

**Known open items**, each recorded where cited:

1. **Two gate-level FAIL lines** in `test/gate_level/gl_prism.log`
   (`test_sdadc`, `test_sddac`): white-box tests without the skip guard,
   dead before testing anything.  The guard is in place; the 4.5-hour run
   has not been repeated, so the committed log still says `FAIL=2`.
2. **The firmware tests at gate level** were last run on the previous
   layout (latch4_usb), not on rs2 (README, Verification).
3. **I2S microphone, one unexplained pass**: a run that captured garbage
   after a re-flash that stopped the microphone's clock mid-frame; not
   reproduced in three more flashes (`chroma_verification_log.md`, I2S
   section item 2).
4. **I2C slave on the board** fails long transfers from read-back bounce
   (a board fault: 1 and 15 extra edges per 100 on SCL / SDA unfiltered on
   2026-12-25; a 22 pF on SCL made it 12 per 100 on 2026-12-27, so a slow
   edge is the wrong fix); the chroma is unverified on hardware until the
   read-back gets hysteresis or the sampler clock a spike filter (log, I2C
   slave section).  The chroma-level answer, `i2c_slave_deb` (every SCL
    edge, level and START / STOP qualified in states for COMPARE clocks),
    passes its simulation with the bounce modelled and, on the board with
    2.2 k pull-ups (2026-12-28), every check of the RP2350 master at 10,
    100 and 400 kHz with COMPARE = 8 and a test program that does not
    print during traffic (the printing had been the 400 kHz failure).
    Still open: COMPARE = 12 fails at 400 kHz on the board for a reason
    the simulation does not show (log), and the 13-state chroma stays
    board-limited.
5. **Test-board erratum U7**: the '126's gate 3 has OE and A swapped by the
   schematic generator, so JTAG needs a wire and SWD needs its pins swapped
   in the chroma until the board is respun (log, JTAG section).
6. **SPI slave limits**: above 4 MHz the MISO path (two-flop synchroniser +
   a state + the output latch, about five clocks) is longer than half a
   bit; back-to-back bytes fail because the firmware stages the reply after
   the interrupt; CPHA 0 is unsupported (log, SPI slave section).
7. **PS/2 crosstalk**: `ps2_host` loses one frame in four on the test board
   without 1 nF on CLK; `ps2_host_deb` is the board's chroma (log, PS/2).
8. **10BASE-T receive frame boundaries on an SRAM FIFO**: the RX DMA closes
   a frame when the FIFO reads empty; on the SRAM FIFO up to about 1 KB can
   still be queued, so back-to-back frames can share a slot.  Documented as
   a limitation in `info.md` (section 9, "Frame end"); the boundary-mark
   fix was designed and not built.  Frame traffic uses the flop FIFO.
9. **USB full speed at 48 MHz** failed once in the field (a token decoded
   as SOF): root-caused to the recoverer's strobe spacing and fixed in
   `prism_mrx.v`; the 60 MHz build never showed it (`chromas.md`, usb_fs).
10. **Timing derate history**: LibreLane releases before 3.0.6 did not apply
    the 5 % derate (an integer-division bug), so timing numbers quoted for
    runs before December 2026 in `docs/hardening.md` are undated by about
    0.3 ns; every number in section A is from LibreLane 3.1.0 with the
    derate applied (`docs/notes/librelane31_recipe.md`).
11. **Retracted conclusions** stay in the verification log marked
    RETRACTED (VGA section items 8, 13 and 16; the SPI master's 30 MHz
    claim): the log is a record, not a summary.
12. **Not in CI**: the gate-level suites (4.5 h), the Hardcaml equivalence
    (OCaml toolchain), `make -C chromas check` and `lint` (yosys-prism),
    the firmware tests other than the one in `prog-results.xml`.  The
    `fpga` workflow is disabled (`branches: none`).
13. **The RTL suite's last committed XML files in `test/` are stale
    scratch outputs** (e.g. `peri-prism.test.xml` holds 44 cases from an
    older run); they are not tracked by git and are not evidence.  The
    evidence for the RTL suite is the CI run.
14. **Four of the six formal properties are bounded, not proven** (P2, P4,
    P5, P6: induction open at depth 10-12, see [F](#f-formal-properties));
    P4 is further qualified by the halted-pins finding; `prism_periph.v`
    (the pin mux, "7 = not mine") has no property at all, nor has liveness.
15. **`design__power_grid_violation__count 212`** in `local_build/metrics.json`
    (138 on VPWR, 74 on VGND) has no explanation in the repository's
    documents; the hardening notes only record the IR-drop report as clean.
    Until the report is committed or the count explained, the power-grid
    row of section A rests on the author's note alone.

## Discrepancies found while writing this ledger

Each is quoted so it can be fixed at the source; the ledger follows the
logs, not the summaries.

1. **How many chromas have run on the board.**  *Fixed at the source 2026-12-27: README and `docs/chromas.md` now both say twenty-three, and the `i2c_master`, `i2c_slave`, `can_tx`, `can_rx` rows carry the log's results.*  README: "50 chromas (7 of
   them unit tests of the datapath), 23 verified on the FPGA" and "Twenty-three
   chromas have run on the FPGA against real hardware"; `docs/chromas.md`:
   "**FPGA status at a glance.**  Seventeen chromas have run on the Arty A7
   build", and its summary table still says "not yet run" for `i2c_master`,
   `can_tx` and `can_rx`, which the verification log records as run on
   2026-12-24/25 (271 frames; 100 of 100).  The log supports 23 (section C).
2. **How many tests are white-box at gate level.**  *Fixed at the source 2026-12-27: README now states the log's 119 / 11 / 2 and names the guard problem.*  README, Verification
   table row 2: "Ten that probe internal signals ... are skipped there";
   README, the results table of the same section: "119 pass, 13 skipped by
   design (white-box)"; `docs/hardening.md` rs2: "PRISM suite 118 pass / 10
   white-box skips / 0 fail"; the log: `TESTS=132 PASS=119 FAIL=2 SKIP=11`.
   The log's 13 (11 SKIP + 2 unguarded FAIL) is the number.
3. **The test count after the I2S chroma.**  *Fixed at the source 2026-12-27: README now says 135 / 148.*  README: "132 cocotb tests" and
   "RTL suite 145 of 145"; `test_i2s_mic` was added on 2026-12-26/27 and
   `test_i2c_slave_deb` + `test_i2c_slave_glitch_teeth` later that day, so the
   suite now holds 135 PRISM tests (148 in all), and the gate-level log of
   2026-12-24 predates them (the I2S run is `docs/notes/i2s_mic_2026-12-27/`).
4. **"Every chroma ... at gate level."**  *Fixed at the source 2026-12-27: README now limits the claim to the chromas with pin-level tests and names the seven exceptions.*  README, Protocols the chip was not
   designed for: "every chroma in the library runs on the netlist of the
   final layout at gate level"; seven chromas (`sddac`, `sddac2`, `sdadc`,
   `sdadc2`, `mfm_flux`, `mfm_play`, `mfm_dec`) have only white-box tests and
   have **not** run at gate level.
5. **The SPI master's frame count.**  README: "739 frames, 0 errors at
   15 MHz"; the number 739 does not appear in `docs/chroma_verification_log.md`
   (the SPI master section gives per-command results and the SmartFS run).
6. **The I2S tone test.**  *Fixed at the source 2026-12-27: the stale sentence in the log was replaced.*  The verification log's I2S section now carries
   the tone-test paragraph (2026-12-27) and still ends with "A tone test (a
   known frequency played at the microphone ...) is still to be done."
7. **Hardcaml coverage.**  `docs/chromas.md`: "all 49 are equivalent" and
   README: 50 chromas; `chromas_hardcaml/i2s_mic.ml` does not exist, so the
   Hardcaml library is 49 of 50.
8. **Committed result files.**  `docs/chromas.md` and the README point at
   `test/gate_level/` for gate-level results (tracked, current) but the
   `test/*.xml` files next to them are untracked scratch (44 PRISM cases in
   `peri-prism.test.xml`), easily mistaken for the suite's result.

9. **`make -C chromas lint` is not clean.**  The ledger's first draft listed
   it as "exit 0 expected".  Run on 2026-12-27 it exits 1 with 20 ERROR
   lines in four chromas: `chroma_gpio24` (3), `chroma_sddac` and
   `chroma_sddac2` (2 each) have `STATE_*` localparams whose values do not
   follow the compiler's case-order numbering, and `chroma_jtag_master`
   (13) has the same for twelve states plus a four-leg `STATE_NEXT` that the
   compiler spills into a second row (a two-clock polling loop, the known
   trap noted in `docs/chromas.md`).  The tests are unaffected: they take
   the state codes from the compiled tables in `chromas/output/` (the gpio24
   test even comments "compiler index 4"), and the JTAG chroma passed on the
   board against a Zynq on 2026-12-26 with that spill in place.  The
   localparams are the discrepancy, not the tables.  Not yet fixed.

## How to verify in 30 minutes

With Icarus Verilog, Python 3 and `pip install -r test/requirements.txt`
(cocotb 1.9), from the repository root: `make -C test prism.test` runs the
132 PRISM cocotb tests on the RTL and writes `test/peri-prism.test.xml`
with no `<failure>` element (about an hour on a laptop; a single test is
`TESTCASE=test_can_loop MODULE=user_peripherals.prism.test make -C test -f
test_basic.mk`, a minute or two).  `make -C chromas lint` runs the static
check of every chroma against its compiled table; on 2026-12-27 it exits 1
with the 20 ERROR lines of discrepancy 9 (four chromas), so the expected
result is those lines and no others until they are fixed.  `make -C formal one ONLY=p1` proves the flop-FIFO contract in seconds
(`make -C formal`, 19 minutes, runs all six properties, the mutants and the
finding and must end with `SUITE: OK`).  The gate-level suite is `test/gate_level/run_gl.sh` (needs
`PDK_ROOT` for the IHP SRAM models and about 4.5 hours); its last committed
result is `test/gate_level/gl_prism.log`, whose summary line reads
`TESTS=132 PASS=119 FAIL=2 SKIP=11` with the two FAILs explained in item 1
above.  The layout's signoff numbers are in `local_build/metrics.json`; the
GitHub `gds` workflow's precheck step re-runs the Tiny Tapeout checks on
every push.
