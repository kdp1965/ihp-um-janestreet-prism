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

# The loader's select, bypass and host row address: on the Vivado netlist the
# nets keep their names only inside cfgmem_periph, so the exception starts at
# the registers themselves (the same paths: everything they launch).
set ld [get_cells -quiet [list $P/i_cfgmem/cfgmem_addr_sel_reg $P/i_cfgmem/cfgmem_byp_lo_reg \
   $P/i_cfgmem/cfgmem_byp_hi_reg "$P/i_cfgmem/cfgmem_addr_reg[*]"]]
puts "prism_arty_mcp: cfgmem loader registers: [llength $ld] (7 expected)"
if {[llength $ld]} {
   set_multicycle_path -setup 2 -from $ld
   set_multicycle_path -hold  1 -from $ld
}

# The CFGMEM programming chain: data into the configuration latches is not
# timed (base.sdc's false path through the macros' Di0 pins; here the macros
# are 4096 LDCE cells and the path ends at their D pins)
set lat [get_cells -quiet -hierarchical -filter {REF_NAME == LDCE && NAME =~ *cfgmem_*/cfgmem_reg*}]
puts "prism_arty_mcp: CFGMEM latches: [llength $lat] (4096 expected)"
if {[llength $lat]} { set_false_path -to [get_pins -of_objects $lat -filter {REF_PIN_NAME == D}] }
