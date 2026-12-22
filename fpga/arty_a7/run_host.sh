#!/bin/bash
# the USB host builds: the usb-fs RTL with the forced-SE0 hook (bus reset) at 48 and 60 MHz,
# AltSpreadLogic_medium (the only directive that routed the 48 MHz design).  Run detached:
#   nohup setsid bash run_host.sh 48 > /dev/null 2>&1 &
source ~/xilinx/Vivado/2024.1/settings64.sh
cd ~/projects/tiny-tapeout/ihp-um-janestreet-prism-fpga/fpga/arty_a7
mhz=$1; n=h$mhz; p=AltSpreadLogic_medium
rm -rf build_$n; mkdir -p build_$n
PRISM_OUT=$PWD/build_$n PRISM_PLACE=$p vivado -mode batch -nojournal -log build_$n/vivado.log -source build.tcl -tclargs xc7a35ticsg324-1L $mhz bit > build_$n/run.out 2>&1
{ echo "$n exit $?"; grep -E "Unrouted" build_$n/vivado.log | tail -1; grep -A6 "Design Timing Summary" build_$n/timing.rpt | tail -1 | awk -v n=$n '{print n, "WNS", $1, "failing", $3}'; ls -la build_$n/prism_arty.bit; } > build_$n/RESULT
echo done > build_$n.done
