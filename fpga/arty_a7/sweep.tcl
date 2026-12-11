# One placement-directive trial from the synthesized checkpoint:
#   vivado -mode batch -source sweep.tcl -tclargs <name> <place directive> [route directive]
# Results in build/sweep_<name>/ (timing.rpt, post_route.dcp, prism_arty.bit
# when setup slack is >= 0), one summary line in build/sweep.log.
set name [lindex $argv 0]
set pdir [lindex $argv 1]
set rdir [expr {$argc > 2 ? [lindex $argv 2] : "Explore"}]
set here [file dirname [file normalize [info script]]]
set out  $here/build/sweep_$name
file mkdir $out
set_param general.maxThreads 2
open_checkpoint $here/build/post_synth.dcp
source $here/prism_arty_mcp.tcl
opt_design
place_design -directive $pdir
phys_opt_design -directive AggressiveExplore
route_design -directive $rdir
phys_opt_design -directive AggressiveExplore
report_timing_summary -file $out/timing.rpt
report_timing -max_paths 10 -nworst 1 -file $out/timing_paths.rpt
set setup [get_property SLACK [get_timing_paths -max_paths 1 -nworst 1 -setup]]
set hold  [get_property SLACK [get_timing_paths -max_paths 1 -nworst 1 -hold]]
write_checkpoint -force $out/post_route.dcp
if {$setup >= 0 && $hold >= 0} { write_bitstream -force $out/prism_arty.bit }
set fh [open $here/build/sweep.log a]
puts $fh "$name place=$pdir route=$rdir setup=$setup hold=$hold"
close $fh
