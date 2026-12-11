# PRISM + TinyQV on the Digilent Arty A7-35T.
#
# On a machine with Vivado on the PATH (andromeda: source
# ~/xilinx/Vivado/2024.1/settings64.sh first):
#   make synth      synthesis only: build/util_synth.rpt, timing_synth.rpt
#   make bit        place, route, build/prism_arty.bit
# From the Mac (no Vivado here): copy src/ and this directory to $(HOST)
# and run there.
#   make remote-synth | remote-bit | remote-log | remote-reports
VIVADO     ?= vivado
PART       ?= xc7a35ticsg324-1L
CLK_MHZ    ?= 64          # 64 (info.yaml), 60 (the Ethernet chroma), 50, 40, 32
HOST       ?= andromeda2
SETTINGS   ?= ~/xilinx/Vivado/2024.1/settings64.sh
REMOTE_DIR ?= projects/tiny-tapeout/ihp-um-janestreet-prism-fpga

sources.f: ../../info.yaml
	grep '^    - "' ../../info.yaml | sed 's/.*"\(.*\)".*/\1/' > $@

synth bit: sources.f
	mkdir -p build
	$(VIVADO) -mode batch -nojournal -log build/vivado.log -source build.tcl -tclargs $(PART) $(CLK_MHZ) $@

remote-sync: sources.f
	rsync -a --delete --rsync-path="mkdir -p $(REMOTE_DIR)/src $(REMOTE_DIR)/fpga/arty_a7 && rsync" ../../src/ $(HOST):$(REMOTE_DIR)/src/
	rsync -a --exclude build --exclude .Xil ./ $(HOST):$(REMOTE_DIR)/fpga/arty_a7/
	rsync -a ../../info.yaml $(HOST):$(REMOTE_DIR)/

remote-synth remote-bit: remote-sync
	ssh $(HOST) 'source $(SETTINGS) && make -C $(REMOTE_DIR)/fpga/arty_a7 $(subst remote-,,$@) PART=$(PART) CLK_MHZ=$(CLK_MHZ)'

remote-log:
	ssh $(HOST) 'tail -30 $(REMOTE_DIR)/fpga/arty_a7/build/vivado.log'

remote-reports:
	mkdir -p build
	rsync -a $(HOST):$(REMOTE_DIR)/fpga/arty_a7/build/*.rpt $(HOST):$(REMOTE_DIR)/fpga/arty_a7/build/vivado.log build/

clean:
	rm -rf build .Xil sources.f vivado*.jou vivado*.log

.PHONY: synth bit remote-sync remote-synth remote-bit remote-log remote-reports clean
