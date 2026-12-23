# The stacked-CFGMEM floorplans (2026-12-22, worktree refp, branch refloorplan) - PARKED

Question: does a floorplan with the eight CFGMEM macros stacked in columns route
better than the scr60 floorplan (two porous columns at x 537.11 and 1346.39, three
166 um mouths each, the LEFT16_SRAM variant above the SRAMs)?  Answer: no, in six
tries, and the reason is understood.

## The stack macros

`CFGMEM_IHP16_STK` (W-edge control / read word) and `CFGMEM_IHP_LEFT16_STK` (E edge),
built in the DFFRAM worktree `../DFFRAM-stack` (branch cfgmem-stack, `make stack_cmos5l`
/ `left_stack_cmos5l`): the CFGMEM with its 48 Di0 / WROW inputs on the S edge and a
buffered copy of them, DC0[31:0] / WROWO[15:0], on the N edge at the same x, so a
chain link between stacked neighbours is a straight 2-row jump and the host's WROW
enters a stack once.  336.96 x 90.72 um (24 rows), rails on the 44.96 um grid, DRC /
LVS / antenna clean, the DFFRAM pair bench passes on RTL and both netlists.  Views in
`macros/*_STK`, sim models `src/user_peripherals/cfgmem/cfgmem_*stack.v`, RTL
`src/peripherals.v` (all eight instances written out under the old escaped names).

## The runs (configs `src/config_merged_stk*.json`, logs `runs/stk*.log`)

| run | floorplan | GPL cong. | GRT M2 / M3 / M4 = total | router trail (per pass) | end |
|---|---|---|---|---|---|
| scr60 | reference, two porous columns | 1.527 | 1966 / 8962 / 545 = 11473 | 49465 24504 21264 7980 5041 3647 2749 2178 1702 ... 0 at 58 | closed |
| stk | 6-stack at 1346.39 + 2-stack at 761.91 (bottom), all scr60 screens | 1.482 | 1208 / 8667 / 454 = 10329 | 45157 25638 23399 11990 9663 8152 7297 6636 6331 ... 2964 (17) 8337 5091 3994 3539 | killed at 21: frozen knot x 600-950 y 300-420 |
| stk2 | stk without the register-file screen | 1.456 | 1158 / 10413 / 370 = 11941 | 47954 27826 24671 13031 9754 | killed at 5: same knot, 100 um east |
| stk3 | column moved west to 1166.55 | 1.695 | 4439 / 21757 / 1595 = 27791 | - | killed after GRT: the 220 um strip behind the column filled with logic, 838 nets over the macros' route-through Metal3 |
| stk4 | stk3 + hard placement keep-out over the strip (`KEEPOUT_BOXES`) | 1.681 | 2116 / 9825 / 916 = 12857 | 54546 36180 32806 21747 17922 14992 14140 13113 12725 11980 10442 9307 8225 7651 7134 6733 6278 17139 9369 7543 6855 | killed at 21: same knot at x 600-800 |
| stk5 | stk4 + LEFT[1].lo / LEFT[1].hi (originals) back at the top of the tile | 1.634 | 1155 / 18184 / 909 = 20248 | 91948 77378 73036 62375 59508 | killed in 6 |
| stk6 | scr60's two column positions, the columns stacked (4 right, 2 left), scr60's screens + mouths | 1.628 | 1970 / 17515 / 900 = 20385 | 70801 48408 43188 31432 28352 | killed at 5 |

## What the runs taught

- **The mouths of the scr60 floorplan are features.**  The 166 um gaps between the
  macros of a column hold logic that routes on Metal3 inside the column's own x range
  (a demand of 60-85 per 50 um bin at every height in scr60's right column).  A stack
  is a wall: in stk6 that strip is empty from y 150 to 550 and the displaced logic
  lifts the band at x 800-1150 from 60-90 to 90-110 at every height.
- **One line of pin faces crowds the band in front of it.**  Every stack run knotted
  in the shard logic between the SRAM pin faces (x 420) and the column, whatever the
  column's x and whatever the density screens did (stk vs stk2: the screen moved the
  knot 100 um, it did not dissolve it).
- **A strip of logic behind a macro wall is poison** (stk3): 5321 nets reached it and
  838 of them crossed the macros on their route-through tracks.  A hard placement
  keep-out (`KEEPOUT_BOXES` on `Project.MouthKeepouts`, dropped before fill) removes
  the crossings but not the knot.
- **GRT totals are not the verdict** (gamepad_b closed from 28365 on 3.0.2); the
  router trail at passes 4-8 is, and the first iteration is not predictive either.
- A guide-length map per 50 um bin from `after_grt.guide` (Metal3) shows where the
  horizontal demand sits before the router runs; the DRC report binned by region shows
  where it fails.

The way out was no macro at all: the eight configuration memories as free-placed
RTL latches (`cfgmem_latch16`, `CFGMEM_LATCH`; `//latch`, `//latch2`, `//latch4` in
`src/config.json`, the recipes `src/config_merged_latch*.json`).  Global-routing
overflow fell to 28 (latch4) from scr60's 11473; what remained was the placer
straddling SRAM[1], cured by a hard keep-out over the strip above it with the SRAM
moved up to y 491.4.  latch4 signed off (typ +0.502) and latch4_usb, the same recipe
on the tracer second-trigger and USB low-speed RTL, was promoted on 2026-12-23
(docs/notes/librelane31_recipe.md has the numbers).  The stack macros stay in
`../DFFRAM-stack`, unused.
