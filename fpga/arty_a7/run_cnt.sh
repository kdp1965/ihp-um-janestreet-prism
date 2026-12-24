#!/bin/bash
# the counter-paths RTL (branch cnt-paths: signed add / export / count1<=comm / step ROM / acc8) at 60 MHz,
# AltSpreadLogic_medium like the h60 build.  Run detached on andromeda:
#   nohup setsid bash run_cnt.sh > /dev/null 2>&1 &
source ~/xilinx/Vivado/2024.1/settings64.sh
cd ~/projects/tiny-tapeout/ihp-um-janestreet-prism-fpga/fpga/arty_a7
n=cnt60; p=AltSpreadLogic_medium
rm -rf build_$n build_$n.done; mkdir -p build_$n
PRISM_OUT=$PWD/build_$n PRISM_PLACE=$p vivado -mode batch -nojournal -log build_$n/vivado.log -source build.tcl -tclargs xc7a35ticsg324-1L 60 bit > build_$n/run.out 2>&1
{ echo "$n exit $?"; grep -E "Unrouted" build_$n/vivado.log | tail -1; grep -A6 "Design Timing Summary" build_$n/timing.rpt | tail -1 | awk -v n=$n '{print n, "WNS", $1, "failing", $3}'; ls -la build_$n/prism_arty.bit; } > build_$n/RESULT
echo done > build_$n.done
