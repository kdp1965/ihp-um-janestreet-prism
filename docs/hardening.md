# Hardening the tile

How the layout is built, locally and in the GitHub workflow.  The runs
behind the promoted layout are recorded in [chip_art.md](chip_art.md); the
reasoning behind the floorplan is in
[prism_interface.md](prism_interface.md), section 4d.

## Where the design comes from

This repository is the IHP SG13CMOS5L port of
[ttsky26a-qv-prism](../ttsky26a/ttsky26a-qv-prism): a PRISM programmable
state-machine engine driven by a TinyQV RISC-V SoC, with the PRISM
configuration held in `CFGMEM_IHP16` latch-array macros built by
[DFFRAM.librelane](../DFFRAM.librelane) (`make cfgmem16_cmos5l` /
`make left_cmos5l`; views in `macros/`). It starts from
`TinyTapeout/ttihp-verilog-template@cmos5l` (workflows, devcontainer, config
defaults) as the competition rules require.

Platform-specific RTL is guarded: `SIM` selects behavioural models,
`SCL_sky130_fd_sc_hd` the original sky130 cells, and the fall-through
branches use `sg13cmos5l_*` cells (same pin names). LibreLane defines the
`SCL_<library>` macro at synthesis.

## Hardening locally

The single-layer Tiny Tapeout PDN cannot reach the macros' Metal4 power pins
on its own (pdngen carves its stripes around macros), so the flow gets one
extra step, `Project.ExtendPowerStripes` (`odb_stripes.py`), that draws the
tile stripes across each macro's pin columns.  The step is a LibreLane
plugin (`librelane_plugin_prism_pdn.py`): LibreLane imports any
`librelane_plugin_*` module it finds on the Python path, and running
`python -m librelane` from the repository root, which is what
`tt_tool.py --harden` and therefore the Tiny Tapeout GDS action do, puts the
root on that path.  `meta.substituting_steps` in `src/config.json` then
inserts the step after `OpenROAD.GeneratePDN`.  Nothing has to be installed
and the CI build gets the same connected macro power as the local one.

The tile's stripes run on a 44.96 um pitch with 5.62 um between VPWR and
VGND: the IHP SRAM's power-column grid (4 x 11.24 um), which the CFGMEM
macros were regenerated to match, so one set of full-height stripes powers
the macros and the SRAM.  With `FP_PDN_VOFFSET` 6.15 the first VPWR stripe
is at 9.03 um; CFGMEM macros go at x = -2.41 + 44.96k um, the SRAM at
3.36 + 11.24i um, all on row boundaries (n x 3.78 um).

    git clone -b cmos-8x4 https://github.com/kdp1965/tt-support-tools tt   # once
    make venv          # once: Python environment for tt_tool.py (.venv-tt)
    make harden-tt     # exactly what CI runs: tt_tool.py --harden --ihp --no-docker
    make harden        # alternative: flow.py (same step, inserted in Python)

The tile is 8x4 (1724.16 x 710.64 um, the size allowed by the Jane Street
competition).  The upstream `cmos` branch of the TT tools has no 8x4 template;
the `cmos-8x4` branch of the fork adds ours from `tt_8x4/` (see its README),
and the GitHub workflows point the actions at that branch.  `make config`
also installs the template into an upstream checkout.  The CFGMEM macros form
two full-height columns of four: bank A (lo macros, `CFGMEM_IHP_LEFT16`,
pins facing east) at x = 537.11 um and bank B (hi macros, `CFGMEM_IHP16`,
pins facing west) at 1346.39 um, with the PRISM logic in the 478 um
channel between them.  The two 512x32 SRAM FIFO macros (one per shard,
2 KB each) are stacked flush left at the bottom with their pin faces
toward each other: (3.36, 3.78 um) `FS` and (3.36, 340.20 um) `N`, the
145 um gap between them holding both FIFO wrappers and the trace ports;
TinyQV lives above
the stack under the tile pins.  All the 1P x32 macros share one width
and the same power-column positions, so the stripes on the columns of
the lower one serve the upper one too.  A CFGMEM column is a routing wall (Metal2 blocked, Metal3 chopped),
so nothing but the SRAM and its wrapper may sit on the far side of one;
docs/prism_interface.md section 4d.1 records the experiments behind this
and the band-layout alternative kept in `src/config_band_v6.json`.

Results land in `runs/wokwi/final/`.  To look at any step's database in the
OpenROAD GUI, or the GDS in KLayout (both come from the nix shell):

    make gui FILE=runs/wokwi/22-project-extendpowerstripes/tt_um_pettit_js_prism.odb
    make gui RUN_DIR=runs/wokwi_phase6      # final database of another run
    make klayout                            # final GDS of runs/wokwi
