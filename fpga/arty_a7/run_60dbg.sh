#!/bin/bash
# the 60 MHz debug build with the final recoverer (min gap bit-1) and the 2-clock debug strobe
source ~/xilinx/Vivado/2024.1/settings64.sh
cd ~/projects/tiny-tapeout/ihp-um-janestreet-prism-fpga/fpga/arty_a7
n=60dbg; p=AltSpreadLogic_medium
rm -rf build_$n; mkdir -p build_$n
PRISM_OUT=$PWD/build_$n PRISM_PLACE=$p vivado -mode batch -nojournal -log build_$n/vivado.log -source build.tcl -tclargs xc7a35ticsg324-1L 60 bit > build_$n/run.out 2>&1
{ echo "$n exit $?"; grep -E "Unrouted" build_$n/vivado.log | tail -1; grep -A6 "Design Timing Summary" build_$n/timing.rpt | tail -1 | awk -v n=$n '{print n, "WNS", $1, "failing", $3}'; ls -la build_$n/prism_arty.bit; } > build_$n/RESULT
echo done > build_$n.done
