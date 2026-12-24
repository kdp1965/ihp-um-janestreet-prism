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
# On the Mac, with the boards on USB (no Vivado needed):
#   make fpga       load $(BIT) into the Arty with OpenOCD (volatile)
#   make start      restart the chip through the Ethernet bridge, run vgademo
#   make console    the NuttX console through the Tiny Tapeout demo board:
#                   listen-only breakout bitstream, tools/vga_console_rp2350.py,
#                   then the MicroPython prompt (vc.term() is the terminal,
#                   Ctrl-] leaves it, Ctrl-X leaves mpremote)
VIVADO     ?= vivado
PART       ?= xc7a35ticsg324-1L
CLK_MHZ    ?= 60          # 60 (info.yaml, the Ethernet chroma), 64 (TinyQV's default), 48 (USB full speed, timing-clean), 50, 40, 32
HOST       ?= andromeda2
SETTINGS   ?= ~/xilinx/Vivado/2024.1/settings64.sh
REMOTE_DIR ?= projects/tiny-tapeout/ihp-um-janestreet-prism-fpga
# prism_arty_usbfs.bit: 2026-12-20, the usb-fs RTL (NRZI front end for USB full speed) in the test board's order;
# prism_arty_testboard.bit: 2026-12-19, the 60 MHz RTL with the Pmods in the PRISM test board's order
# (JA uo_out, JB uio, JC ui_in); prism_arty_rtl60.bit: 2026-12-18, the same RTL with the earlier order
# (JA ui_in, JB uo_out, JC uio); prism_arty_rewind60c.bit: 2026-12-13, TinyQV's 64 MHz constants
BIT        ?= bitstreams/prism_arty_usbfs.bit
PYTHON     ?= python3
MPREMOTE   ?= mpremote
TT_PORT    ?= $(firstword $(wildcard /dev/cu.usbmodem*))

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

fpga:
	openocd -f arty_openocd.cfg -f cpld/xilinx-xc7.cfg -c "init; pld load 0 $(BIT); shutdown"

start:
	$(PYTHON) start_demo.py

# The NuttX console through the demo board (the VGA blanking line while the
# display runs, the UART otherwise), serving FS_ROOT to prismtui's ls, cat
# and load.  Ctrl-] leaves.
FS_ROOT    ?= ../../chromas
console:
	@test -n "$(TT_PORT)" || { echo "no /dev/cu.usbmodem* port: is the demo board plugged in? (or TT_PORT=...)"; exit 1; }
	$(PYTHON) ../../tools/prism_console.py --demoboard --port $(TT_PORT) --mpremote $(MPREMOTE) --fs-root $(FS_ROOT)

# The demo board's MicroPython prompt with the console script loaded:
# vc.term() there is the console without the file server.
# resume: no soft reset, so what is loaded on the demo board stays
repl:
	@test -n "$(TT_PORT)" || { echo "no /dev/cu.usbmodem* port: is the demo board plugged in? (or TT_PORT=...)"; exit 1; }
	@# A vc.term() left running takes Ctrl-C for NuttX and mpremote cannot get in: Ctrl-] ends it
	@printf '\035' > $(TT_PORT); sleep 1
	$(MPREMOTE) connect $(TT_PORT) resume exec "tt.shuttle.tt_um_prism_snoop_hiz.enable()"
	$(MPREMOTE) connect $(TT_PORT) resume run ../../tools/vga_console_rp2350.py
	$(MPREMOTE) connect $(TT_PORT) resume repl

clean:
	rm -rf build .Xil sources.f vivado*.jou vivado*.log

.PHONY: repl fpga start console lint synth bit prog remote-prog remote-sync remote-synth remote-bit remote-log remote-reports clean
