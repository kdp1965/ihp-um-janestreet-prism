# Hardening the tile

How the layout is built, locally and in the GitHub workflow.  The runs
behind the promoted layout are recorded in [Run notes](#run-notes) at the
end of this file (the chip art's own runs in [chip_art.md](chip_art.md));
the reasoning behind the floorplan is in
[prism_interface.md](prism_interface.md), section 4d.

## Where the design comes from

This repository is the IHP SG13CMOS5L port of
[ttsky26a-qv-prism](../ttsky26a/ttsky26a-qv-prism): a PRISM programmable
state-machine engine driven by a TinyQV RISC-V SoC, with the PRISM
configuration held in eight `cfgmem_latch16` latch arrays (4096 latches
and their read multiplexers, free-placed by the flow; until 2026-12-22
they were `CFGMEM_IHP16` macros built by
[DFFRAM.librelane](../DFFRAM.librelane), see the `latch` run note). It
starts from
`TinyTapeout/ttihp-verilog-template@cmos5l` (workflows, devcontainer, config
defaults) as the competition rules require.

Platform-specific RTL is guarded: `SIM` selects behavioural models,
`SCL_sky130_fd_sc_hd` the original sky130 cells, and the fall-through
branches use `sg13cmos5l_*` cells (same pin names). LibreLane defines the
`SCL_<library>` macro at synthesis.

## Hardening locally

The single-layer Tiny Tapeout PDN cannot reach the SRAM macros' Metal4
power pins on its own (pdngen carves its stripes around macros), so the flow
gets one extra step, `Project.ExtendPowerStripes` (`odb_stripes.py`), that
draws the tile stripes across each macro's supply columns.  The step is a LibreLane
plugin (`librelane_plugin_prism_pdn.py`): LibreLane imports any
`librelane_plugin_*` module it finds on the Python path, and running
`python -m librelane` from the repository root, which is what
`tt_tool.py --harden` and therefore the Tiny Tapeout GDS action do, puts the
root on that path.  `meta.substituting_steps` in `src/config.json` then
inserts the step after `OpenROAD.GeneratePDN`.  Nothing has to be installed
and the CI build gets the same connected macro power as the local one.

The tile's stripes run on a 44.96 um pitch with 5.62 um between VPWR and
VGND: the IHP SRAM's power-column grid (4 x 11.24 um), so full-height
stripes land on the SRAM's own supply columns.  With `FP_PDN_VOFFSET` 6.15
the first VPWR stripe is at 9.03 um; an SRAM goes at x = 3.36 + 11.24i um
on a row boundary (n x 3.78 um).  The promoted layout (`rs2`) builds with
LibreLane 3.1.0 through `tools/harden_cnt310.sh <tag>` (the Docker image,
the patched package, `src/config_merged_<tag>.json`), see
[notes/librelane31_recipe.md](notes/librelane31_recipe.md).

    git clone -b cmos-8x4 https://github.com/kdp1965/tt-support-tools tt   # once
    make venv          # once: Python environment for tt_tool.py (.venv-tt)
    make harden-tt     # exactly what CI runs: tt_tool.py --harden --ihp --no-docker
    make harden        # alternative: flow.py (same step, inserted in Python)

The tile is 8x4 (1724.16 x 710.64 um, the size allowed by the Jane Street
competition).  The upstream `cmos` branch of the TT tools has no 8x4 template;
the `cmos-8x4` branch of the fork adds ours from `tt_8x4/` (see its README),
and the GitHub workflows point the actions at that branch.  `make config`
also installs the template into an upstream checkout.  The two 512x32 SRAM
FIFO macros (one per shard, 2 KB each) are the only macros.  They are
stacked at the right edge with their pin faces toward each other:
SRAM[0] `FS` at (1295.96, 3.78 um) with its pins on top, SRAM[1] `N` at
(1295.96, 514.08 um) touching the top edge with its pins at its bottom,
so nothing sits above it and no net has to cross it.  The channel between
them holds both FIFO wrappers and the trace ports under an 85 % density
screen, each macro is a Metal2-4 routing wall, an 8.68 um strip to the
core edge is a hard keep-out, and a 45 % screen on SRAM[1]'s lower-left
corner keeps standard-cell pins out of the clock tree's knot there.  Both
macros share one width and the same supply-column positions, so one set
of stripes serves both.  A stack anywhere but an edge is a wall across
the tile (the `rs3` / `rs4` notes); the earlier CFGMEM macro columns and
the left-edge stack are in the run notes and in docs/prism_interface.md
section 4d.1 (the band-layout alternative is `src/config_band_v6.json`).
Calvin, the chip art, sits at the far left below the top edge
([chip_art.md](chip_art.md)).

Results land in `runs/wokwi/final/`.  To look at any step's database in the
OpenROAD GUI, or the GDS in KLayout (both come from the nix shell):

    make gui FILE=runs/wokwi/22-project-extendpowerstripes/tt_um_pettit_js_prism.odb
    make gui RUN_DIR=runs/wokwi_phase6      # final database of another run
    make klayout                            # final GDS of runs/wokwi

## Run notes

The hardens behind the promoted layout, oldest first, as they were kept
beside the values in `src/config.json` until 2026-12-24.  The exact
recipe of each run is its `src/config_merged_<run>.json`; the day-by-day
account is in `docs/notes/` (librelane31_recipe.md, the session logs) and
the memory of the chip art's runs in [chip_art.md](chip_art.md).  The
configuration's own `//` comments now only explain the values they sit
beside.

### CFGMEM macro layout (macro era, to 2026-12-22)

Two columns on the 44.96 um grid (regenerated CFGMEM rails at 11.44/17.06 +
44.96k, tile VOFFSET 6.15 so the SRAM flush left at 3.36 has its columns on
the stripes): LEFT16 at -2.41 + 44.96*12 = 537.11 (117 um corridor to the
SRAM; 31 um failed, 81 um routed), IHP16 at -2.41 + 44.96*30 = 1346.39
(channel 478 um). Magic DRC off (no notion of the SRAM bit cells), KLayout
deck on, 2 um halo for NW.b at the SRAM edge.

### CFGMEM_IHP_LEFT16_SRAM swap (runs/rtl16, 2026-09-26)

CFGMEMS_LEFT[1].cfgmem_lo is CFGMEM_IHP_LEFT16_SRAM in the RTL
(src/peripherals.v writes the left column out; model
src/user_peripherals/cfgmem/cfgmem_left_sram.v): the LEFT16 netlist and pins
built with its Metal4 rails on SRAM[1]'s supply columns for this spot
(DFFRAM make left_cmos5l_sram), so the SRAM stripes run through it on its
rails.  runs/rtl16 (2026-09-26) signed off with exactly this.
Project.SwapMacroCells stays in the flow for post-synthesis swaps
(MACRO_CELL_SWAPS, unset); branch dma keeps the swap variant (runs/sram16).

### txdma_rsz (2026-09-27): timing repair on the routed parasitics

Timing repair on global-route parasitics (runs/txdma_rsz, 2026-09-27): the
post-CTS repair works on placement estimates and signs the slow corner off
at +0.2 ns, but the routed wires then cost this tile 6 ns there, and with
the TX DMA's extra routing the typical corner missed by 0.82 ns (a weak gate
driving a long wire after the FIFO head). This step's repair (148 buffers,
285 upsizes, +0.3 % area) and its own re-placement / re-route gave typ
+0.56, slow -5.29 (better than rtl16's -5.78) and a detailed route clean at
pass 59 instead of 77; it takes about 50 min on one core. Keep-out width and
placement density were not the lever (30/35/45/60 um, 55 % all worse or no
better).

### Mouth keep-out width (runs/can_ko40, runs/spw, 2026-09-28/29)

40 um (runs/spw, 2026-09-29: the SpaceWire link RTL, the same recipe; GPL
1.285 with no inflation, GRT 12776, detailed routing to 0 at pass 53 after a
stall at 2 Metal2 spacing violations against the clock tree; typ setup
+0.526).  40 um (runs/can_ko40, 2026-09-28): the CAN tree at 60 um placed
with +13.9 % inflation (runs/can, stopped) and at 40 um with +3.9 %, which
routed clean in 16 passes.  Before that 60 um was the good draw for txring2
(40 / 30 um placed at ~28 %).  One draw each: placement changes wholesale
with any netlist change.

### t31_strips_abc_la (2026-12-16): layer adjustments

Metal2 adjustment 0.45 / Metal4 0.10 as in t31_strips_abc_la: 25 % fewer
router violations at every iteration on the strips_abc placement

### Register-file column screen (2026-12-16)

+ a 56 % density screen over the register-file column x 950-1350 y 100-600
(util 0.64, 38k pins; 8711 of 13044 DRT violations of strips_abc at it. 5
were Metal2 shorts there): spread it into the 0.55 column on its left

### t31_cand4 (2026-12-17): the first 3.1 route that closed

the 3.1 route that closed, runs/t31_cand4 (2026-12-17; the exact recipe is
src/config_merged_t31_cand4.json): top-left 75 %, the SRAM channel 85 %, the
right strip 70 % (at 85 % the CFGMEM read muxes piled into the column's
mouth at x 1350-1360, y 540-590), the register-file column 56 %, and 60 %
over the SRAM channel's mouth (x 420-537, y 192-345: util 0.876 and the
frozen knot of the route without it); DRT 0 at iteration 49 and 13 after
antenna repair, signoff clean, GL regression 0 failures, typ setup +0.635 ns

### t31_60a (2026-12-19): the 60 MHz RTL and the fast-corner hold

t31_60a (2026-12-19, the 60 MHz RTL, the exact recipe is
src/config_merged_t31_60a.json): the fast-corner hold missed by 5-9 ps on
one SH[1].pop_w path in t31_60 / t31_60h because the post-GRT hold repair
refuses a path whose setup slack is negative at any loaded corner, and the
slow corner is negative here; the 3.1 resizers load every STA corner
whatever PNR_CORNERS says. GRT_RESIZER_ALLOW_SETUP_VIOS lets the repair
buffer those paths (RSZ_CORNERS typ+fast instead killed the setup repair:
typ -4.9 ns); margin 0.08 gave fast hold +0.004 on the extracted parasitics

### scr60 (2026-12-22): the USB full-speed RTL, the draw screen

the usb-fs route that closed, runs/scr60 (2026-12-22; the exact recipe is
src/config_merged_usbfs_scr60.json): the register-file screen at 60 % is the
draw lever (54 / 58 / 60 give different placements, 57 and 59 the same as
their neighbours); a draw is screened after guide repair by counting the
nets whose guides cross an SRAM routing wall (0 for every run that closed)

### latch (2026-12-22): the CFGMEM macros become latches

latch (2026-12-22, refp worktree): no CFGMEM macros at all - the eight
configuration memories are cfgmem_latch16 (4096 sg13cmos5l_dlhq_1 latches +
the read muxes) free-placed by the flow; scr60's recipe otherwise, only the
two SRAM density screens, no mouth keep-outs; the art stays.

### latch2 (2026-12-22)

latch2 (2026-12-22): latch + a hard placement keep-out over the area above
SRAM[1] (x 3.36-420, y 531.54-710.64, ~75k um2): in latch, 11 nets straddled
SRAM[1] (logic above it talking to logic below) and 467 of the 590
violations at pass 8 were their Metal4 shorts inside the SRAM's routing
walls, 119 more at its top-right corner, 4 elsewhere. The 75 % screen over
that area goes (redundant).

### latch4 (2026-12-22)

latch4 (2026-12-22): latch2 with SRAM[1] moved up to y 491.4 (top 682.74,
24.12 um = 6.4 rows below the core's top row at 706.86) so Metal3 can route
through the strip above it; the routing walls, the channel screen (now
192.5-494.00) and the hard keep-out (now the strip 682.74-710.64) follow it.

### latch4_usb (2026-12-23, promoted)

latch4_usb (2026-12-23, PROMOTED: local_build, the exact recipe is
src/config_merged_latch4_usb.json): the latch4 recipe on the tracer second-
trigger / change-only + USB low-speed RTL (301c64b).  SRAM-wall straddle
count 1, GRT overflow 142 (scr60 11473: the latch arrays take the CFGMEM
macros' routing walls away), GPL 1.285; the router closed at pass 48 after
three Metal2 spacing violations against the clock tree held from pass 21,
and at 53 and 57 after the antenna repairs; 90764 instances, utilisation
70.14 %; signoff clean (route DRC, antenna, LVS, KLayout full deck 0, IR
drop 0.46 mV); 14.5 ns derated: setup typ +0.601, fast +1.084, slow -6.714;
hold fast +0.023, typ +0.229.  Gate level on final/nl: basic 8/8, PRISM 111
pass / 3 netlist skips.  A spare draw with the channel screen at 83
(config_merged_latch4_usb2.json) ended with 2 routing DRC errors at the pass
limit.

### cnt4 (2026-12-24)

cnt4 (2026-12-24): the cnt3 RTL (four adders + AND-OR select in the CRC
counter) with Calvin moved from the mid-height channel (y 464-511.4, empty
when the CFGMEM macros were there, logic now) to the top of the same channel
between PDN pairs 9 and 10, x 1634.9-1670.9 y 648.8-705.5 (macros/CALVIN_TR:
the original CALVIN geometry, disc clipped to the channel, nofill all, no
CFGMEM exclusion); rows under it cut, Metal2-4 obstructions over it.

### rs1 (2026-12-24): the SRAMs to the right edge

rs1 (2026-12-24, user): the SRAMs moved from the left edge to the right
edge, x 1295.96 (= 3.36 + 115 * 11.24, the supply columns stay on the tile's
pair grid; 8.68 um strip to the core edge 1721.28 under a hard keep-out),
SRAM[1] N raised to y 514.08 (top 705.42: nothing above it, so no pin-
routing keep-out strip and no straddling nets), SRAM[0] FS at y 3.78; the
walls, the 85 % channel screen (192.5-516.68) follow; Calvin at the far left
a dozen rows below the top (macros/CALVIN_FL, box 16.3-52.3 x 604.8-661.8
between PDN pairs 0 and 1, same geometry as CALVIN_TR); cnt4 RTL (four-adder
counter); LibreLane 3.1.0 final.

### rs2 (2026-12-24, PROMOTED)

rs2 (2026-12-24, user): rs1 + a 45 % density screen over the knot at
SRAM[1]'s lower-left corner (x 1130-1295.96, y 450-516.68: rs1's router
plateau of 12-13 Metal2 violations sat at x 1190 y 500-510, 8 of them on one
clock-tree net, in bins that were only 40-60 % utilised) to take standard-
cell pin demand out of the corner; otherwise rs1, run in parallel as the
spare draw.  PROMOTED 2026-12-24: local_build, the exact recipe is
src/config_merged_rs2.json; the cnt-paths RTL (7dc29fe: counter paths, step
ROM, 49 chromas).  GRT overflow 1004, straddle 0, GPL as the cap; the router
closed at pass 47 and at 55 / 60 after the antenna repairs; 91595 instances,
utilisation 71.94 %; signoff clean (route DRC, antenna, LVS, KLayout full
deck 0, IR drop 0.25 mV); 14.5 ns derated: setup typ +0.595, fast +1.290,
slow -7.312; hold fast +0.068, typ +0.233.  Gate level on the netlist: basic
suite 8 / 8, PRISM suite 118 pass / 10 white-box skips / 0 fail.  The
centred stack (rs4: GRT 22638) and the side-by-side pair along the bottom
(rs3: GRT 10861) were killed at global routing: a stack away from an edge is
a wall across the tile.

The first push of this build (main 34fde74, 2026-12-24 15:10 UTC) failed the
Tiny Tapeout precheck on one check, the pin check: "Port VGND has too small
width: 1.05 < 2.1 um".  pdngen's channel repair beside the right-edge SRAM
stack is a half-width VGND stripe at x = 1719.84 um in the 8.68 um strip
between the SRAMs' keep-out and the core edge, the only feed of that strip's
VGND rail stubs (54 via stacks of pdngen's, 40 of the stripe step's); the
stripe step merged its two pieces into one full-height stripe, Magic's
abstract exported it as a VGND PORT rect, and the check rejects a power port
under 2.1 um (the latch4_usb build, SRAMs on the left, had no such stripe).
Removing it disconnects the strip (PSM-0069 at the IR-drop report), so
`rs2_fix` widens it to 2.1 um (x 1718.90-1721.00, 0.34 um from the tile's
VPWR stripe at 1717.51, Mn.e wide-metal space 0.24) in the step-59 ODB,
stripe and pin box both (`tools/fix_rs2_stripe.py`), and continues the flow
from fill insertion, so placement and routing are rs2's.  `odb_stripes.py`
now widens such a sub-width channel-repair stripe to the grid's width
itself before extending it (tested on rs2's post-pdngen database: 2.10 um at
1718.86-1720.96).
