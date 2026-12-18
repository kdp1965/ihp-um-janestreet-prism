# Global placement as the flow does it (its own gpl.tcl, sourced below), with one thing more: a cap
# on how tightly the placer's routability mode may pack the block.
#
# That mode makes room where routing is crowded by swelling the cells there, and takes the room from
# everywhere else by raising the density it places to, as far as 99%.  On this block it gets there:
# large parts end up full to the brim, and every cell a later step puts into such a part (a buffer on
# a slow net, a delay cell for hold, a clock buffer) is thrown hundreds of microns away by the
# legalizer, with a long slow wire behind it.  OpenROAD's global_placement takes the cap as
# -routability_max_density; the flow's script has no setting for it.
#
#   PL_ROUTABILITY_MAX_DENSITY_PCT    the cap, in percent (unset: OpenROAD's own 99)
#
# The flow's script calls global_placement once; this wraps that command to add the option, so the
# rest of that script is used as it is.
rename global_placement fp_flow_global_placement

proc global_placement { args } {
    if { [info exists ::env(PL_ROUTABILITY_MAX_DENSITY_PCT)] && [lsearch -exact $args -routability_driven] >= 0 } {
        lappend args -routability_max_density [expr $::env(PL_ROUTABILITY_MAX_DENSITY_PCT) / 100.0]
    }
    fp_flow_global_placement {*}$args
}

# PL_ROUTABILITY_MAX_LAYER    the top layer the routability mode's congestion estimate may use
#                             (unset: RT_MAX_LAYER).  OpenROAD 26Q4's FastRoute routes through a
#                             macro's top layer where the layer below is obstructed, so the estimate
#                             does not see the SRAMs as a wall and never inflates the cells at their
#                             corners; with the estimate held to Metal3 it does.
# The configuration reaches the Tcl environment only once the flow's script has loaded it, so the
# override wraps set_routing_layers (called by the flow's script just before global_placement).
rename set_routing_layers fp_flow_set_routing_layers
proc set_routing_layers { args } {
    if { [info exists ::env(PL_ROUTABILITY_MAX_LAYER)] && $::env(PL_ROUTABILITY_MAX_LAYER) != "" } {
        set top $::env(PL_ROUTABILITY_MAX_LAYER)
        set new {}
        foreach a $args {
            if { [regexp {^(\w+)-(\w+)$} $a -> lo hi] } { set a "$lo-$top" }
            lappend new $a
        }
        puts "gpl_capped: routability estimate layers $new"
        set args $new
    }
    fp_flow_set_routing_layers {*}$args
}
# PL_ROUTABILITY_MAX_INFLATION_RATIO   OpenROAD's -routability_max_inflation_ratio (unset: its 2.5)
rename global_placement fp_flow_global_placement_1
proc global_placement { args } {
    if { [info exists ::env(PL_ROUTABILITY_MAX_INFLATION_RATIO)] && [lsearch -exact $args -routability_driven] >= 0 } {
        lappend args -routability_max_inflation_ratio $::env(PL_ROUTABILITY_MAX_INFLATION_RATIO)
    }
    fp_flow_global_placement_1 {*}$args
}

source $::env(SCRIPTS_DIR)/openroad/gpl.tcl
