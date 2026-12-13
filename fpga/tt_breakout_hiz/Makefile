# make: build/tt_um_prism_snoop_hiz.bin (yosys, nextpnr-ice40, icepack on the PATH: OSS CAD Suite)
# make upload PORT=/dev/cu.usbmodem...: copy it to the demo board's /bitstreams
NAME = tt_um_prism_snoop_hiz
PORT ?= auto
B = build
all: $(B)/$(NAME).bin
$(B)/$(NAME).bin: $(NAME).v tt_fpga_fabricfoxv2.pcf
	mkdir -p $(B)
	yosys -q -l $(B)/01-synth.log -p 'read_verilog -sv $(NAME).v; synth_ice40 -top tt_fpga_top -json $(B)/$(NAME).json'
	nextpnr-ice40 -q -l $(B)/02-nextpnr.log --pcf-allow-unconstrained --package sg48 --up5k --asc $(B)/$(NAME).asc --pcf tt_fpga_fabricfoxv2.pcf --json $(B)/$(NAME).json
	icepack $(B)/$(NAME).asc $@
upload: $(B)/$(NAME).bin
	mpremote connect $(PORT) resume cp $< :/bitstreams/$(NAME).bin
clean:
	rm -rf $(B)
