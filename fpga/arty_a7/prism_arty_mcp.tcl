# src/base.sdc's project exceptions on the Vivado netlist, sourced by
# build.tcl after synthesis (the nets are found by their RTL names; the
# counts are printed, a 0 means the name did not survive synthesis).
#
#  - the fracture configuration bit: two cycles (it only changes while the
#    PRISM is disabled)
#  - the CFGMEM macros' Di0 inputs (the programming shift chain): not timed
#  - the CFGMEM loader's select, bypass and host row address: two cycles
proc mcp2 {what objs} {
   puts "prism_arty_mcp: $what: [llength $objs]"
   if {[llength $objs]} {
      set_multicycle_path -setup 2 -through $objs
      set_multicycle_path -hold  1 -through $objs
   }
}
set P i_chip/i_peripherals
mcp2 "cfg_fractured" [get_nets -quiet $P/i_prism/i_prism/cfg_fractured]
mcp2 "cfgmem loader nets" [get_nets -quiet [list $P/cfgmem_addr_sel $P/cfgmem_byp_lo $P/cfgmem_byp_hi \
   "$P/cfgmem_addr[0]" "$P/cfgmem_addr[1]" "$P/cfgmem_addr[2]" "$P/cfgmem_addr[3]"]]
set di [get_pins -quiet -hierarchical -filter {NAME =~ *cfgmem_*/Di0[*]}]
puts "prism_arty_mcp: CFGMEM Di0 pins: [llength $di]"
if {[llength $di]} { set_false_path -through $di }
