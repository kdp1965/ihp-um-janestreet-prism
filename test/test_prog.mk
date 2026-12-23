# Makefile
# See https://docs.cocotb.org/en/stable/quickstart.html for more info

# defaults
SIM ?= icarus
WAVES ?= 1
TOPLEVEL_LANG ?= verilog
PROG ?= hello
PROG_FILE ?= $(PROG).hex
SRC_DIR = $(PWD)/../src
PROJECT_SOURCES = project.v peri*.v tinyQV/cpu/*.v tinyQV/peri/uart/uart_tx.v user_peripherals/*/*.v

VERILOG_SOURCES += sim_qspi.v
COMPILE_ARGS +=  -DPROG_FILE=\"$(PROG_FILE)\"
# SIM_RAM_BITS=n: 2^n-byte PSRAMs instead of 8 KB (programs that need more RAM B slots)
ifneq ($(SIM_RAM_BITS),)
COMPILE_ARGS +=  -DSIM_RAM_BITS=$(SIM_RAM_BITS)
endif

# The PRISM's SRAM FIFOs and the PDK's behavioural models for them, shared
# by the RTL, synthesis and gate-level builds: the tile netlist keeps the
# SRAMs as black boxes, so the gate-level build needs the models too.
PRISM_SRAM_AW ?= 9
PRISM_SRAM_FIFO ?= 2
export PRISM_SRAM_FIFO
SRAM_MODEL_DIR ?= $(PWD)/ihp_sram
SRAM_MODELS = $(SRAM_MODEL_DIR)/RM_IHPSG13_1P_core_behavioral_bm_bist.v \
              $(SRAM_MODEL_DIR)/RM_IHPSG13_1P_2048x32_c2_bm_bist.v \
              $(SRAM_MODEL_DIR)/RM_IHPSG13_1P_1024x32_c2_bm_bist.v \
              $(SRAM_MODEL_DIR)/RM_IHPSG13_1P_512x32_c2_bm_bist.v

ifneq ($(GATES),yes)

ifneq ($(SYNTH),yes)

# RTL simulation:
SIM_BUILD				= sim_build/rtl
VERILOG_SOURCES += $(addprefix $(SRC_DIR)/,$(PROJECT_SOURCES))
COMPILE_ARGS 		+= -DSIM
# The PRISM's SRAM FIFO macro: the PDK's behavioural model (FUNCTIONAL)
VERILOG_SOURCES += $(SRAM_MODELS)
COMPILE_ARGS 		+= -DFUNCTIONAL
COMPILE_ARGS 		+= -DPRISM_SRAM_AW=$(PRISM_SRAM_AW) -DPRISM_SRAM_FIFO=$(PRISM_SRAM_FIFO)
COMPILE_ARGS 		+= -DPURE_RTL
COMPILE_ARGS 		+= $(CFGMEM_DEFS)
COMPILE_ARGS 		+= -I$(SRC_DIR)
COMPILE_ARGS 		+= -I$(addprefix $(SRC_DIR)/,user_peripherals/pwl_synth)

else

SIM_BUILD				= sim_build/synth
COMPILE_ARGS    += -DGL_TEST
COMPILE_ARGS    += -DFUNCTIONAL
COMPILE_ARGS    += -DSIM
COMPILE_ARGS    += -DUNIT_DELAY=\#1
VERILOG_SOURCES += $(PDK_ROOT)/ihp-sg13cmos5l/libs.ref/sg13cmos5l_io/verilog/sg13cmos5l_io.v
VERILOG_SOURCES += $(PDK_ROOT)/ihp-sg13cmos5l/libs.ref/sg13cmos5l_stdcell/verilog/sg13cmos5l_stdcell.v

NL ?= placement

#VERILOG_SOURCES += ../runs/wokwi/results/synthesis/tt_um_pettit_js_prism.v
VERILOG_SOURCES += ../runs/wokwi/results/$(NL)/tt_um_pettit_js_prism.nl.v
VERILOG_SOURCES += $(PWD)/../macros/CFGMEM_IHP16/CFGMEM_IHP16.nl.v
VERILOG_SOURCES += $(PWD)/../macros/CFGMEM_IHP_LEFT16/CFGMEM_IHP_LEFT16.nl.v
VERILOG_SOURCES += $(PWD)/../macros/CFGMEM_IHP_LEFT16_SRAM/CFGMEM_IHP_LEFT16_SRAM.nl.v
VERILOG_SOURCES += $(SRAM_MODELS)

endif

else

# Gate level simulation:
SIM_BUILD				= sim_build/gl
COMPILE_ARGS    += -DGL_TEST
COMPILE_ARGS    += -DFUNCTIONAL
# No USE_POWER_PINS: the CMOS5L cell models take no supply ports, so the
# gate-level build uses the unpowered netlists (see test_basic.mk).
COMPILE_ARGS    += -DSIM
COMPILE_ARGS    += -DUNIT_DELAY=\#1
VERILOG_SOURCES += $(PDK_ROOT)/ihp-sg13cmos5l/libs.ref/sg13cmos5l_io/verilog/sg13cmos5l_io.v
VERILOG_SOURCES += $(PDK_ROOT)/ihp-sg13cmos5l/libs.ref/sg13cmos5l_stdcell/verilog/sg13cmos5l_stdcell.v

# this gets copied in by the GDS action workflow
#VERILOG_SOURCES += ../runs/wokwi/results/placement/tt_um_pettit_js_prism.pnl.v
VERILOG_SOURCES += $(PWD)/gate_level_netlist.v
# The CFGMEM macros are black boxes in the tile netlist: add their
# netlists (no power ports, like the tile netlist and the cell models)
VERILOG_SOURCES += $(PWD)/../macros/CFGMEM_IHP16/CFGMEM_IHP16.nl.v
VERILOG_SOURCES += $(PWD)/../macros/CFGMEM_IHP_LEFT16/CFGMEM_IHP_LEFT16.nl.v
VERILOG_SOURCES += $(PWD)/../macros/CFGMEM_IHP_LEFT16_SRAM/CFGMEM_IHP_LEFT16_SRAM.nl.v
# ... and so are the SRAMs
VERILOG_SOURCES += $(SRAM_MODELS)

endif

# Include the testbench sources:
VERILOG_SOURCES += $(PWD)/tb_qspi.v
TOPLEVEL = tb_qspi

# MODULE is the basename of the Python test file
MODULE = test_$(PROG)

# include cocotb's make rules to take care of the simulator setup
include $(shell cocotb-config --makefiles)/Makefile.sim
