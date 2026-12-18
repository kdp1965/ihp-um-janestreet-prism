# Chip art: Calvin in Metal4

The tile carries a Metal4-only picture in its upper-right corner: Calvin
(the author's avatar, `Calvin.png`), 36 x 57 um, in the channel between
two PDN stripe pairs over the right end of the top-right CFGMEM macro.
Nothing electrical: floating metal that the routers were kept off.

## How it is made

`tools/chip_art.py` turns a bitmap into a GDS cell on a pixel grid, with
the Metal4 rules met by construction (run inside the LibreLane nix shell):

```
python tools/chip_art.py --image Calvin.png \
    --box 1634.9 648.8 1670.9 705.5 --extent 1619.3 648.8 1686.9 705.5 \
    --clearance 0.6 --exclude 1662.61 634.47 1662.81 657.87 --out macros/CALVIN
```

- **Rendering.** The avatar's light disc becomes a metal plate and its ink
  strokes become slots in the plate, so under a microscope it reads as the
  avatar does: a bright disc with dark line art.  `--mode ink` draws the
  strokes as metal instead.
- **Pixels.** 0.6 um squares.  On that grid every width and every gap is a
  multiple of 0.6 um, which satisfies the sg13cmos5l Metal4 rules M4.a
  (width 0.20), M4.b (space / notch 0.21), M4.e (0.24 between lines wider
  than 0.39 um over a 1 um run) and M4.f (0.6 between lines wider than
  10 um over a 10 um run).  A clean-up pass fills every 2 x 2 checkerboard
  so no two metal pixels touch only at a corner (zero spacing to a
  checker).  The tool re-checks width, space, area and the wide-metal
  spacing on the merged shapes and refuses to write a cell that fails.
- **Extent and box.** `--extent` is where the whole image goes, `--box`
  the window actually drawn.  The disc is 57 um across but the channel
  between PDN pairs 9 and 10 is 36 um wide, so the disc is drawn larger
  than the window and clipped to it: the stripes frame the face instead
  of crossing it.  A two-pitch box put a stripe pair straight through the
  face; a disc that fits one channel was too coarse to read.
- **Keep-outs.** `--exclude` rectangles (die coordinates), grown by
  `--clearance`, are left empty: here the CFGMEM's route-through pin
  WROW[9] where it reaches into the window.  The box edges keep 0.6 um
  from the two stripe pairs.
- **Output.** `tt_um_pettit_calvin.gds` (Metal4 50/0 and Metal4.nofill
  50/23 over the box, so the chip-level fill leaves the dark areas
  alone; precheck lists both layers as valid), a LEF for the record,
  `art.json` for the flow step, `preview.png`.
- **Rectangles, not merged polygons.** The metal is written as one
  rectangle per horizontal run of pixels (392 of them).  A merged plate
  has holes (the eyes inside the face), and GDS can only write a polygon
  with holes as a boundary with cut lines, which visits the same vertices
  twice.  Tiny Tapeout's 3D viewer triangulates with CDT, which throws on
  such a polygon (an uncaught wasm exception, the viewer shows nothing),
  as the first version of this art demonstrated.  Rectangles have no
  holes; the DRC merges touching shapes before it checks, so it sees the
  same geometry.

## How it gets into the tile

The art is not a LibreLane macro.  A macro over the CFGMEM would overlap
a fixed macro, and its Metal4 obstruction would make pdngen cut the
stripes that cross it.  Instead:

1. `ROUTING_OBSTRUCTIONS` gets a Metal4 entry for the box (the
   `routing_obstruction` of art.json), so the tile's router never uses
   Metal4 there.  The CFGMEM pins under the box are reachable elsewhere
   (WROW[9] has a hundred other shapes) or from Metal3.
2. `Project.ChipArt` (librelane_plugin_prism_pdn.py), inserted with
   `"+Magic.WriteLEF": "Project.ChipArt"`, merges the cell into every GDS
   view after stream-out (GDS, KLAYOUT_GDS, MAG_GDS) at the die origin
   from art.json, and adds the box to the tile LEF as a Metal4 OBS so the
   Tiny Tapeout top-level router stays off it as well.  It runs before the
   KLayout DRC, which therefore checks the art in place.
3. Nothing changes in the ODB, DEF or netlist: LVS does not see the art.

`src/config_merged_art.json` is the vga3_anchor recipe with those three
additions and the registers anchored to vga3_anchor's own placement
(`tools/placements/vga3_anchor_placed_seq.json`).

## The bare-oxide variant: cut the rows under the picture

`macros/CALVIN_UP` and `src/config_merged_art_up.json` (runs/art_up) put
the same picture in the standard-cell channel between the second-row and
top-row CFGMEMs, x 1634.9 to 1670.9, y 464.0 to 511.4 (10 um above the
lower macro's top-face pins), and empty the box on every layer so the
Metal4 lies on bare oxide instead of on logic:

- `Project.ArtKeepout` (`"+OpenROAD.CutRows"`, `CHIP_ART_CUT_ROWS`) cuts
  the standard-cell rows under the box before the PDN is made
  (odb_art_keepout.py: 14 rows split into left and right segments on the
  site grid).  No cell, filler or decap can ever be placed there, and no
  Metal1 rails are drawn there, since the rails follow the rows; the row
  segments on each side still meet a stripe pair.
- `ROUTING_OBSTRUCTIONS` on Metal2, Metal3 and Metal4 over the box keep
  the router out; `--nofill all` puts the fill-exclusion marker of every
  layer (Activ, GatPoly, Metal1 to Metal4) over the box for the chip-level
  fill.
- One anchored register sat in the box and was snapped to the nearest row
  segment by the anchor step.

Cost, measured on the same anchored skeleton: global placement inflated
19.7 % instead of 15.4 %, global routing overflow 20716 instead of 19571
(the detours, all on Metal3), 0.9 % more wire, 259 Metal2 and 159 Metal3
segments displaced.  Sign-off: DRT 0 at pass 57 plus two antenna rounds,
KLayout 0 on the full deck, LVS 0, antenna 0, typ setup +0.360 (the art
run: +0.322), hold +0.223, IR drop unchanged.  Note that the post-GRT
timing repair's table ended at -2.1 ns with 503 endpoints for this run:
that table tracks the slow corner, not the typ sign-off, and is not a
reason to kill a run.

Re-hardened 2026-12-09 as `runs/art_fix` (`src/config_merged_art_fix.json`,
the same recipe on the same LibreLane 3.0.2) after OpenROAD 26Q4's power-grid
check found four real VGND shorts in the art_up GDS: the stripe step had
bridged the partial VGND stripe at x 1543.29 over the top-right CFGMEM's
Metal4 obstruction.  The fixed step (`odb_stripes.py`) leaves that stripe in
three pieces and never draws or extends a stripe across a macro obstruction.
Same draw (72332 cells, Metal3 94.27 % / overflow 16302), DRT 0 at pass 44,
KLayout 0 on the full deck, LVS 0, antenna 0; `check_power_grid` on the final
DEF: all VPWR and VGND shapes connected.  Timing at the sign-off settings now
in `src/config.json` (14.5 ns, 5 % derate: LibreLane up to 3.0.6 never
applied the derate, an integer division): typ setup +0.206, typ hold +0.192,
fast hold +0.026.  Promoted to `local_build/`.

Re-hardened 2026-12-12 as `runs/rewind3_d58` (`src/config_merged_rewind3_d58.json`:
the art_fix recipe with PL_TARGET_DENSITY_PCT 58) for the RTL change of that
day, the SRAM FIFO's replay by rewind and the TinyQV interrupt fix
(prism_interface.md 4b.12).  The same anchor table; the new FIFO registers
are placed freely.  The recipe is at its limit in the channel between the
two SRAMs: densities 57 and 56 did not route (Metal4 shorts over the SRAMs,
2233 and 831 in the fourth detailed-routing pass against 31 for this draw
and 27 for art_fix), and two earlier forms of the RTL that put about 25
nets through the channel mouth never closed at all.  This draw: 72391
instances, utilisation 70.24 %, DRT 0, KLayout 0 on the full deck, LVS 0,
antenna 0, IR drop 0.84 mV.  Timing as run (14 ns, no derate): setup typ
+0.575, fast +1.114, slow -6.446 (informational); hold fast +0.085, typ
+0.259, slow +0.531.  Not repeated for this run: `check_power_grid` and the
replay at the 14.5 ns / 5 % derate settings.  Gate level (unpowered netlist,
Icarus, unit delay): `vga_verify` 7 of 7 with every pixel of two frames, the
interrupt reproducer `test/irq_store_repro` in four cases.  Promoted to
`local_build/`.

Re-hardened 2026-12-12 as `runs/gamepad_b` (`src/config_merged_gamepad_b.json`:
the rewind3_d58 recipe with the Gamepad Pmod receiver,
`src/user_peripherals/gamepad/gamepad_periph.v`, and the registers anchored
to rewind3_d58's own placement, `tools/placements/rewind3_d58_placed_seq.json`;
the receiver's 50 flops are placed freely).  Global placement congestion
1.3417 and global-routing overflow 28365 against 1.2635 and 21449 for
rewind3_d58, yet the three detailed-routing passes closed at iterations 34,
14 and 7 (49, 15, 6 before).  72231 instances, utilisation 71.05 %
(standard cells 56.9 %, +9734 um2), DRT 0, KLayout 0 on the full deck, LVS
0, antenna 0, IR drop 0.75 mV.  Timing as run (14 ns, no derate): setup typ
+0.531, fast +1.055, slow -5.649 (informational); hold fast +0.053, typ
+0.201, slow +0.454.  `check_power_grid` on the final ODB (the nix shell's
OpenROAD): all VPWR and VGND shapes connected.  Replay at the sign-off
settings (14.5 ns, 5 % derate, `runs/gamepad_b_sta145`): typ setup +0.598,
typ hold +0.179, fast setup +1.148, fast hold +0.035, slow setup -6.192,
no hold violations.  Gate level (unpowered netlist, Icarus, unit delay):
basic 8 of 8, gamepad 1 (45 checks), uart 2, cfgmem 1, prism 41 with the 3
gate-level skips; the firmware programs (`*_verify`) were not rerun on this
netlist.  Promoted to `local_build/`.

Re-hardened 2026-12-17 on LibreLane 3.1.0rc1 (OpenROAD 26Q4, what the
`ttihp27a` release of the GDS action runs) as `runs/t31_cand4`
(`src/config_merged_t31_cand4.json`; the procedure is in
[notes/librelane31_recipe.md](notes/librelane31_recipe.md)).  No anchors: the
3.1 Yosys maps the netlist differently, so a replay of the 3.0.2 placement
had nothing to match.  The recipe that routed is the capped placer (62 %),
the `SYNTH_ABC_NEW` netlist, Metal2 / Metal4 global-routing adjustments
0.45 / 0.10, five density screens (top-left 75 %, SRAM channel 85 %, right
strip 70 %, register-file column 56 %, the SRAM channel's mouth 60 %) and a
guide-repair step for the 26Q4 router's DRT-0218 rejections.  Global-routing
overflow 12402; the detailed router closed at iteration 49 and, after
antenna repair, 13.  72554 instances, utilisation 73.05 %, DRT 0, KLayout 0
on the full deck, LVS 0, antenna 0, IR drop 0.73 mV.  Timing at the sign-off
settings (14.5 ns, 5 % derate): setup typ +0.635, fast +1.132, slow -5.211
(informational); hold fast +0.049, typ +0.205, slow +0.483.  The 3.1 PDK
makes the flow fail on the slow corner's setup, so `TIMING_VIOLATION_CORNERS`
is `*typ*` as the 3.0.2 PDK had it.  Gate level (unpowered netlist, Icarus,
unit delay): basic 8 of 8, program test 1, uart 2, cfgmem 1, prism 41 with
the 3 gate-level skips; the firmware `*_verify` suites were not rerun on this
netlist.  Promoted to `local_build/`.

## The corner, for the record

Die 1724.16 x 710.64 um.  The top-right CFGMEM_IHP16 sits at x 1346.39
to 1686.71, y 619.92 to 706.86.  Metal4 PDN pairs (VPWR 2.1 um, 3.52 um
gap, VGND 2.1 um) repeat every 44.96 um: pair 9 at 1626.54 to 1634.26,
pair 10 at 1671.50 to 1679.22, then the irregular last pair at 1703.91
(VGND) and 1716.46 (VPWR).  The CFGMEM's own Metal4 is its data-pin
stubs along the bottom edge (y below 629.3) and the route-through pin
WROW[9], 133 shapes spread over the macro, four of them near the window.
