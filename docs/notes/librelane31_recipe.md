# Hardening the 8x4 on LibreLane 3.1.0rc1

The Jane Street competition asks for the latest `ttihp27a` release of the
Tiny Tapeout GDS action, which hardens with LibreLane 3.1.0rc1 (OpenROAD
26Q4, Yosys 0.59).  The tile is too large for the runner's six hours, so it
is hardened locally and published through `custom_gds` from `local_build/`.
This is how `runs/t31_cand4`, the promoted layout of 2026-12-17, was made.

## Two tools, one run

1. **Draw, natively** (nix shell `../librelane-3.1.0rc1`), everything up to
   and including `Project.RerouteAndRepairGuides`:

       tools/draw31.sh t31_cand4

   runs `src/config_merged_t31_cand4.json` as `runs/t31_cand4` and prints
   placement, global-routing overflow and the guide repair's counts.

2. **Route and sign off in Docker** (`ghcr.io/librelane/librelane:3.1.0rc1`),
   from the repair step's state:

       tools/screen31_state.sh t31_cand4 \
           runs/t31_cand4/51-project-rerouteandrepairguides/state_out.json \
           src/config_merged_t31_cand4.json 0

   writes `runs/t31_cand4_drt` (`final/` holds the views).  The last argument
   is how many router iterations to watch before killing the run; 0 runs to
   the end.  `tools/drt_trail.sh runs/*_drt.log` prints the violation trails.

The split exists because the native 26Q4 detailed router rejects valid
guides on this design (`DRT-0218`), while the Docker build routes the same
state; both halves are deterministic, so a route can be restarted from the
saved state at any time.

## What the recipe does differently from 3.0.2

- `SYNTH_ABC_NEW`: the netlist the 3.1 router closes; the default mapping
  did not route.
- `Project.CappedGlobalPlacement` with `PL_ROUTABILITY_MAX_DENSITY_PCT` 62:
  OpenROAD's routability cap, which LibreLane has no variable for.
- `DENSITY_SCREENS` (`Project.DensityScreens` / `DropDensityScreens`):
  placement-density ceilings over regions, applied for global placement
  only.  Each one thins a router knot and pushes cells into the
  register-file column, which is the sink for all of them; the five in the
  recipe are the balance that closed.
- `GRT_LAYER_ADJUSTMENTS` 0.45 on Metal2 and 0.10 on Metal4.
- `Project.RerouteAndRepairGuides` (`odb_guide_repair.py`): a fresh global
  route after the post-GRT repairs, then one extra one-gcell guide on the
  neighbouring routing layer wherever two adjacent same-layer guide tracks
  of a net overlap without a routing-layer crossing.  The 26Q4
  GuideProcessor accepts a Metal1 pin-access guide as the bridge between
  adjacent Metal2 columns but never gives Metal1 lateral edges, so one
  column becomes an island and the net is rejected (`docs/notes/
  drt0218_guide_bridge_issue.md`).  Repairing 300-500 nets per run brought
  the rejections to zero on every plan tried.
- `TIMING_VIOLATION_CORNERS` `*typ*`: the 3.1 PDK config checks every
  corner, and the slow corner has always been negative on this design.
- `GRT_RESIZER_ALLOW_SETUP_VIOS` and a post-route hold margin of 0.08
  (t31_60a, the 60 MHz RTL): the 3.1 resizer steps load every STA corner
  whatever `PNR_CORNERS` says, and `repair_timing -hold` refuses a path
  whose setup slack is negative at any of them.  The slow corner is
  negative on this design, so one hold path (shard 1's FIFO pop word, 5 ps
  short at the fast corner on the extracted parasitics) was never buffered,
  and widening the margin alone (t31_60h, 0.12) changed nothing on it.
  Allowing setup violations in the hold repair buffered it and kept the
  full setup repair.  `RSZ_CORNERS` typ + fast, the other way to hide the
  slow corner, is a trap: the resizers then did almost no setup repair and
  the typical corner ended at -4.9 ns (t31_60c).

- The draw screen (scr60, the USB full-speed RTL): the same recipe draws
  a different placement for every value of the register-file screen (54,
  58, 60; 57 and 59 repeat their neighbours), and the draws that never
  closed all had nets whose global-routing guides crossed the SRAM
  routing walls (the placer straddled SRAM 1).  Counting those nets after
  `Project.RerouteAndRepairGuides` (scratch `straddle.py`, 40 minutes into
  a run) screens a draw: every run that closed counted 0.  scr60 closed
  at the register-file screen 60 after a one-violation plateau of 1.5 h.

- The latch CFGMEM (latch4, the refp worktree, 2026-12-22/23): the eight
  configuration memories as `cfgmem_latch16` RTL (`CFGMEM_LATCH`), free-placed
  standard-cell latches instead of the DFFRAM macros.  Global-routing overflow
  fell from 11473 to 28-142: the macro columns' routing walls were the
  congestion.  What the latch floorplan still needed: the SRAM channel screen
  (x 0-420, y 192.5-494) at 85 %, SRAM[1] moved up to y 491.4 so Metal3
  routes through the strip above it, and a hard placement keep-out
  (`KEEPOUT_BOXES`, Project.MouthKeepouts) over that strip: without it the
  placer straddled SRAM[1] and the straddling nets' Metal4 shorts inside the
  SRAM's routing walls never closed (docs/notes/refloorplan_stack.md).  The
  draw screen is the same: nets with guides crossing an SRAM wall after guide
  repair (latch4 0, latch4_usb 1, both closed).  Promoted 2026-12-23 as
  latch4_usb (the tracer's second trigger and the USB low-speed RTL on it).
  Not adopted: Calvin moved from the upper-right corner into the channel
  right of the SRAMs, top aligned with SRAM[1] (runs/latch4_art, box
  420.98-456.98 x 635.34-682.74, 41.8 um of clear Metal4 between the SRAM
  supply stripe and the grid against 37.2 at the corner): GRT 297 against
  142, the router at 1 by pass 10, but two Metal4 shorts of `clk` at the
  box's lower-left corner (the SRAM's top-right corner, latch2's hotspot)
  survived both routing runs.  The clock tree wants that Metal4; the art
  stays in the corner.

## Numbers

| | 3.0.2 (gamepad_b) | 3.1 (t31_cand4) | 3.1, 60 MHz RTL (t31_60a) | 3.1, USB FS RTL (scr60) | 3.1, latch CFGMEM (latch4) | 3.1, latch CFGMEM, trace2 + USB LS RTL (latch4_usb) | 3.1.0, right-edge stack, cnt-paths RTL (rs2) |
|---|---|---|---|---|---|---|---|
| global-routing overflow | 28365 | 12402 | 11048 | 11473 | 28 | 142 | 1004 |
| router closed at iteration | 34 / 14 / 7 | 49 / 13 | 52 / 61 / 67 | 58 / 36 | 48 / 59 | 48 / 53 / 57 | 47 / 55 / 60 |
| instances / utilisation | 72231 / 71.05 % | 72554 / 73.05 % | 72094 / 73.52 % | 72457 / 74.32 % | 90392 / 69.90 % | 90764 / 70.14 % | 91595 / 71.94 % |
| setup typ / fast / slow, 14.5 ns derated | +0.598 / +1.148 / -6.192 | +0.635 / +1.132 / -5.211 | +0.766 / +1.207 / -6.426 | +0.579 / +1.096 / -6.057 | +0.502 / +1.028 / -5.264 | +0.601 / +1.084 / -6.714 | +0.595 / +1.290 / -7.312 |
| hold fast / typ | +0.035 / +0.179 | +0.049 / +0.205 | +0.004 / +0.173 | +0.062 / +0.228 | +0.043 / +0.243 | +0.023 / +0.229 | +0.068 / +0.233 |
| DRC, LVS, antenna | 0 | 0 | 0 | 0 | 0 | 0 | 0 |

rs2 (2026-12-24, promoted): the SRAM stack moved from the left edge to the
right edge (x 1295.96, SRAM[1] touching the top edge at y 514.08), Calvin to
the far left, a 45 % screen over the knot at SRAM[1]'s lower-left corner;
LibreLane 3.1.0 final.  The centred stack (rs4, GRT 22638) and the pair side
by side along the bottom (rs3, GRT 10861) never got past global routing: a
stack away from an edge is a wall across the tile.  Notes in
docs/notes/session_log_2026-12-23.md.

The latch columns' instance counts include the 4096 latches and their
multiplexers that were inside the CFGMEM macros before (the macro tile
counted one instance per macro).
