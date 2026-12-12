# PRISM + TinyQV on the Arty A7-35T: the Vivado non-project flow.
#   vivado -mode batch -source build.tcl -tclargs <part> <clock MHz> <synth|bit>
# "synth" stops after synthesis with a utilization report and a timing
# estimate (build/util_synth.rpt, timing_synth.rpt); "bit" goes on to
# place, route and build/prism_arty.bit.
set part [expr {$argc > 0 ? [lindex $argv 0] : "xc7a35ticsg324-1L"}]
set mhz  [expr {$argc > 1 ? [lindex $argv 1] : 60}]
set mode [expr {$argc > 2 ? [lindex $argv 2] : "synth"}]
set here [file dirname [file normalize [info script]]]
set csrc [file normalize $here/../../src]
set out  $here/build
# trial knobs (environment): PRISM_OUT build directory, PRISM_SYNTH extra
# synth_design arguments, PRISM_OPT / PRISM_PLACE directives
proc envor {n d} { expr {[info exists ::env($n)] ? $::env($n) : $d} }
set out       [envor PRISM_OUT $out]
set synth_arg [envor PRISM_SYNTH "-flatten_hierarchy full -directive PerformanceOptimized"]
set opt_dir   [envor PRISM_OPT ExploreWithRemap]
set place_dir [envor PRISM_PLACE ExtraNetDelay_high]
file mkdir $out

# Vivado refuses `input clk` (no net type) under `default_nettype none`,
# which peripherals.v and others use and the chip tools accept: build from a
# copy of src/ in build/src with that directive removed.  src/ is unchanged.
set src $out/src
file delete -force $src
proc copy_v {from to} {
   file mkdir $to
   foreach f [glob -nocomplain -directory $from *] {
      if {[file isdirectory $f]} {
         if {[file tail $f] ni {test verify pico_ice iceFUN}} { copy_v $f $to/[file tail $f] }
      } elseif {[file extension $f] in {.v .sv .vh}} {
         set fh [open $f]; set txt [read $fh]; close $fh
         regsub -all -line {^\s*`default_nettype\s+none.*$} $txt {} txt
         set fh [open $to/[file tail $f] w]; puts -nonewline $fh $txt; close $fh
      }
   }
}
copy_v $csrc $src

# The chip's sources, read as SystemVerilog (uart_rx.v has a function without
# inputs, the CFGMEM models use `int`): info.yaml's list (sources.f, written by the Makefile)
# without the four TinyQV files tinyqv_fpga.v includes and the SRAM black
# boxes, plus the behavioural CFGMEM macros.
set fh [open $here/sources.f]; set sources [split [string trim [read $fh]]]; close $fh
set skip {tinyQV/cpu/latch_reg.v tinyQV/cpu/register.v tinyQV/cpu/counter.v tinyQV/cpu/time.v
          user_peripherals/prism/sram_2048x32_bb.v}
foreach f $sources {
   if {$f ni $skip} { read_verilog -sv $src/$f }
}
read_verilog -sv [list $src/user_peripherals/cfgmem/cfgmem.v $src/user_peripherals/cfgmem/cfgmem_left.v \
   $src/user_peripherals/cfgmem/cfgmem_left_sram.v]
read_verilog -sv [list $here/tinyqv_fpga.v $here/fpga_sram.v $here/prism_arty_clk.v \
   $here/eth_crc32_byte.v $here/eth_mii_mac.v $here/eth_ipstack.v $here/prism_eth_app.v $here/eth_inject.v $here/vga_check.v $here/eth_prism.v $here/prism_arty.v]
read_xdc $here/prism_arty.xdc

# SIM: the PRISM files' behavioural latch branches; SYNTH_FPGA: the shard
# configuration registers as flops; the SRAM FIFO settings as src/config.json
synth_design {*}$synth_arg -top prism_arty -part $part -include_dirs $src -generic CLK_MHZ=$mhz \
   -verilog_define SIM -verilog_define SYNTH_FPGA -verilog_define PRISM_SRAM_AW=9 -verilog_define PRISM_SRAM_FIFO=2
write_checkpoint -force $out/post_synth.dcp
source $here/prism_arty_mcp.tcl
report_utilization -file $out/util_synth.rpt
report_utilization -hierarchical -hierarchical_depth 4 -file $out/util_synth_hier.rpt
report_timing_summary -file $out/timing_synth.rpt
set s [get_property SLACK [get_timing_paths -max_paths 1 -nworst 1 -setup]]
puts "prism_arty: post-synthesis estimate at $mhz MHz: worst setup slack $s ns"
if {$mode eq "synth"} { exit }

opt_design -directive $opt_dir
place_design -directive $place_dir
phys_opt_design -directive AggressiveExplore
route_design -directive Explore
phys_opt_design -directive AggressiveExplore
write_checkpoint -force $out/post_route.dcp
report_timing_summary -file $out/timing.rpt
report_timing -max_paths 10 -nworst 1 -file $out/timing_paths.rpt
report_utilization -hierarchical -file $out/util.rpt
report_drc -file $out/drc.rpt
write_bitstream -force $out/prism_arty.bit
set setup [get_property SLACK [get_timing_paths -max_paths 1 -nworst 1 -setup]]
set hold  [get_property SLACK [get_timing_paths -max_paths 1 -nworst 1 -hold]]
puts "prism_arty: worst setup slack $setup ns, worst hold slack $hold ns, bitstream $out/prism_arty.bit"
