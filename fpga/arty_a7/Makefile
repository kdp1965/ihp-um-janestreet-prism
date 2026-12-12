# PRISM + TinyQV on the Digilent Arty A7-35T.
#
# On a machine with Vivado on the PATH (andromeda: source
# ~/xilinx/Vivado/2024.1/settings64.sh first):
#   make lint       Verilator lint (no Vivado)
#   make synth      synthesis only: build/util_synth.rpt, timing_synth.rpt
#   make bit        place, route, build/prism_arty.bit
#   make prog       program the Arty on this machine's USB (volatile)
# From the Mac (no Vivado here): copy src/ and this directory to $(HOST)
# and run there.
#   make remote-synth | remote-bit | remote-prog | remote-log | remote-reports
VIVADO     ?= vivado
PART       ?= xc7a35ticsg324-1L
CLK_MHZ    ?= 60          # 60 (the Ethernet chroma), 64 (info.yaml), 50, 40, 32
HOST       ?= andromeda2
SETTINGS   ?= ~/xilinx/Vivado/2024.1/settings64.sh
REMOTE_DIR ?= projects/tiny-tapeout/ihp-um-janestreet-prism-fpga

sources.f: ../../info.yaml
	grep '^    - "' ../../info.yaml | sed 's/.*"\(.*\)".*/\1/' > $@

synth bit: sources.f
	mkdir -p build
	$(VIVADO) -mode batch -nojournal -log build/vivado.log -source build.tcl -tclargs $(PART) $(CLK_MHZ) $@

# Verilator lint of the wrapper, the bridge and the chip as the FPGA build
# reads them (no Vivado needed)
SKIP = tinyQV/cpu/latch_reg.v tinyQV/cpu/register.v tinyQV/cpu/counter.v tinyQV/cpu/time.v user_peripherals/prism/sram_2048x32_bb.v
ARTY = tinyqv_fpga.v fpga_sram.v prism_arty_clk.v eth_crc32_byte.v eth_mii_mac.v eth_ipstack.v prism_eth_app.v eth_inject.v vga_check.v eth_prism.v prism_arty.v
CFGM = cfgmem.v cfgmem_left.v cfgmem_left_sram.v
lint: sources.f
	verilator --lint-only -Wno-fatal -Wno-lint -Wno-style -Wno-MULTIDRIVEN -Wno-COMBDLY -Wno-TIMESCALEMOD -Wno-UNOPTFLAT \
	    -Wno-SYNCASYNCNET -Wno-ASSIGNDLY -Wno-INITIALDLY -Wno-LATCH -Wno-NOLATCH -Wno-STMTDLY -Wno-BLKANDNBLK -Wno-MODDUP \
	    -DSIM -DSYNTH_FPGA -DPRISM_SRAM_AW=9 -DPRISM_SRAM_FIFO=2 --top-module prism_arty -I../../src \
	    $(addprefix ../../src/,$(filter-out $(SKIP),$(shell cat sources.f))) $(addprefix ../../src/user_peripherals/cfgmem/,$(CFGM)) $(ARTY)

remote-sync: sources.f
	rsync -a --delete --rsync-path="mkdir -p $(REMOTE_DIR)/src $(REMOTE_DIR)/fpga/arty_a7 && rsync" ../../src/ $(HOST):$(REMOTE_DIR)/src/
	rsync -a --exclude build --exclude .Xil ./ $(HOST):$(REMOTE_DIR)/fpga/arty_a7/
	rsync -a ../../info.yaml $(HOST):$(REMOTE_DIR)/

remote-synth remote-bit: remote-sync
	ssh $(HOST) 'source $(SETTINGS) && make -C $(REMOTE_DIR)/fpga/arty_a7 $(subst remote-,,$@) PART=$(PART) CLK_MHZ=$(CLK_MHZ)'

prog:
	$(VIVADO) -mode batch -nojournal -nolog -source program.tcl

remote-prog:
	rsync -a program.tcl Makefile $(HOST):$(REMOTE_DIR)/fpga/arty_a7/
	ssh $(HOST) 'source $(SETTINGS) && make -C $(REMOTE_DIR)/fpga/arty_a7 prog'

remote-log:
	ssh $(HOST) 'tail -30 $(REMOTE_DIR)/fpga/arty_a7/build/vivado.log'

remote-reports:
	mkdir -p build
	rsync -a $(HOST):$(REMOTE_DIR)/fpga/arty_a7/build/*.rpt $(HOST):$(REMOTE_DIR)/fpga/arty_a7/build/vivado.log build/

clean:
	rm -rf build .Xil sources.f vivado*.jou vivado*.log

.PHONY: lint synth bit prog remote-prog remote-sync remote-synth remote-bit remote-log remote-reports clean
