# Chip art: Calvin in Metal4

The tile carries a Metal4-only picture at its far left, a dozen rows below
the top edge: Calvin (the author's avatar, `Calvin.png`), 36 x 57 um in the
channel between the first two PDN stripe pairs, x 16.3 to 52.3, y 604.8 to
661.8.  Nothing electrical: floating metal on bare oxide, with the
standard-cell rows cut under it and the routers kept off it.  The files are
in `macros/CALVIN_FL`.

## How it is made

`tools/chip_art.py` turns a bitmap into a GDS cell on a pixel grid, with the
Metal4 rules met by construction (run inside the LibreLane nix shell):

```
python tools/chip_art.py --image Calvin.png \
    --box 16.3 604.8 52.3 661.8 --extent 0.7 604.8 68.3 661.5 \
    --clearance 0.6 --nofill all --out macros/CALVIN_FL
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
  so no two metal pixels touch only at a corner.  The tool re-checks width,
  space, area and the wide-metal spacing on the merged shapes and refuses
  to write a cell that fails.
- **Extent and box.** `--extent` is where the whole image goes, `--box` the
  window actually drawn.  The image is laid out 67.6 um wide but the
  channel between PDN pairs 0 and 1 is 36 um, so the disc is drawn larger
  than the window and clipped to it: the stripes frame the face instead of crossing
  it.  The box edges keep 0.6 um from the two stripe pairs.
- **Output.** `tt_um_pettit_calvin.gds` (Metal4 50/0 over the pixels and,
  with `--nofill all`, the fill-exclusion marker of every layer from Activ
  to Metal4 over the box, so the chip-level fill leaves the picture alone;
  precheck lists all of them as valid), a LEF for the record, `art.json`
  for the flow steps, `preview.png`.
- **Rectangles, not merged polygons.** The metal is written as one
  rectangle per horizontal run of pixels (419 of them).  A merged plate has
  holes (the eyes inside the face), and GDS can only write a polygon with
  holes as a boundary with cut lines, which visits the same vertices twice.
  Tiny Tapeout's 3D viewer triangulates with CDT, which throws on such a
  polygon (an uncaught wasm exception, the viewer shows nothing), as the
  first version of this art demonstrated.  Rectangles have no holes; the
  DRC merges touching shapes before it checks, so it sees the same geometry.

## How it gets into the tile

The art is not a LibreLane macro: a macro's Metal4 obstruction would make
pdngen cut the stripes beside it, and a macro over logic would overlap.
Three things in `src/config.json` put it there (the `//art` comment marks
them):

1. `CHIP_ART_JSON` names `macros/CALVIN_FL/art.json`, which carries the
   cell, its die origin and its box; `CHIP_ART_CUT_ROWS` is true.
2. `ROUTING_OBSTRUCTIONS` has the box on Metal2, Metal3 and Metal4, so the
   tile's own router never enters it.
3. Two steps of `librelane_plugin_prism_pdn.py`, inserted through the
   `meta.substituting_steps` of the configuration:
   - `Project.ArtKeepout` (`"+OpenROAD.CutRows"`) cuts the standard-cell
     rows under the box before the PDN is made (`odb_art_keepout.py`: the
     rows are split into a left and a right segment on the site grid).  No
     cell, filler or decap is ever placed there, and no Metal1 rails are
     drawn there, since the rails follow the rows; the segments on each
     side still meet a stripe pair.
   - `Project.ChipArt` (`"+Magic.WriteLEF"`) merges the cell into every
     GDS view after stream-out (GDS, KLAYOUT_GDS, MAG_GDS) at the origin
     from art.json, and adds the box to the tile LEF as a Metal4 OBS so the
     Tiny Tapeout top-level router stays off it as well.  It runs before
     the KLayout DRC, which therefore checks the art in place.

Nothing changes in the ODB, DEF or netlist: LVS does not see the art.  The
tile's pins (Metal4, y 710.14, x from 29.76) enter the die above the box
and pass it on Metal4 outside the obstruction.

## The spot, for the record

Die 1724.16 x 710.64 um.  Metal4 PDN pairs (VPWR 2.1 um, 3.52 um gap, VGND
2.1 um) repeat every 44.96 um from pair 0 at x 7.98 to 15.70; pair 1 starts
at 52.94.  The box sits between them with 0.6 um to spare on each side, its
top 12 rows (45.4 um) below the core's top edge.  Earlier versions of the
tile had the picture in the upper-right corner, over and then beside the
configuration-memory macros of that floorplan; the SRAMs moved to the right
edge on 2026-12-24 and Calvin moved to the left.
