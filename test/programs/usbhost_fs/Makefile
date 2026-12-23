# Builds the usbhost_fs RISC-V test program (the PRISM USB full-speed host
# chroma on the test board: enumerate the device on J_USB).  Output:
# test/usbhost_fs.hex, loaded on the board with fpga/arty_a7/board_test.py
# <hex> debug <secs>.  CLK_MHZ=48 for the 48 MHz bitstream (4 clocks per bit).
#
# Modeled on tinyQV-sdk/example-sim-project: links start.o + tinyQV-sim.a
# against memmap_sim (32KB flash at 0, 8KB PSRAM A/B).

# LS=1 builds usbhost_ls: the same program on chroma_usb_ls_host for a
# low-speed device (1.5 Mb/s, PRELOAD2[31]), keep-alives instead of SOFs.
LS              ?= 0
ifeq ($(LS),1)
PROJECT_NAME    ?= usbhost_ls
CHROMA_SRCS      = chroma_usb_ls_host.c
LS_DEFS          = -DUSB_LS
OBJDIR          ?= obj_ls
else
PROJECT_NAME    ?= usbhost_fs
CHROMA_SRCS      = chroma_usb_fs_host.c
LS_DEFS          =
endif
OUT_DIR         ?= ../..
RISCV_TOOLCHAIN ?= /opt/tinyQV
TINYQV_SDK      ?= $(HOME)/Documents/Other/TinyTapeout/TinyQV/tinyQV-sdk
CHROMA_DIR      ?= ../../../chromas/output
OBJDIR          ?= obj

CC      = $(RISCV_TOOLCHAIN)/bin/riscv32-unknown-elf-gcc
LD      = $(RISCV_TOOLCHAIN)/bin/riscv32-unknown-elf-ld
OBJCOPY = $(RISCV_TOOLCHAIN)/bin/riscv32-unknown-elf-objcopy

SRCS        = main.c
vpath %.c $(CHROMA_DIR)

OBJS = $(addprefix $(OBJDIR)/,$(SRCS:.c=.o) $(CHROMA_SRCS:.c=.o))

CLK_MHZ ?= 60
CFLAGS = -O2 -DCLK_MHZ=$(CLK_MHZ) $(LS_DEFS) -I$(TINYQV_SDK) -I.. -march=rv32ec_zicsr_zcb_zicond_zilsd -mabi=ilp32e \
         -mno-strict-align -nostdlib -nostartfiles -ffreestanding \
         -ffunction-sections -fdata-sections -Wall -Werror -MMD -MP

all: $(OUT_DIR)/$(PROJECT_NAME).hex

clean:
	rm -rf $(OBJDIR) $(OUT_DIR)/$(PROJECT_NAME).hex

$(OBJDIR):
	mkdir -p $(OBJDIR)

$(OBJDIR)/%.o: %.c | $(OBJDIR)
	@echo "Compiling $(notdir $<)..."
	@$(CC) $(CFLAGS) -c $< -o $@

$(OBJDIR)/$(PROJECT_NAME).elf: $(OBJS)
	@echo "Linking $@..."
	@$(LD) $^ $(TINYQV_SDK)/start.o $(TINYQV_SDK)/tinyQV-sim.a \
	    $(RISCV_TOOLCHAIN)/riscv32-unknown-elf/lib/libc.a \
	    $(RISCV_TOOLCHAIN)/lib/gcc/riscv32-unknown-elf/*/libgcc.a \
	    -T ../memmap_sim --gc-sections -Map=$(OBJDIR)/$(PROJECT_NAME).map -o $@

$(OBJDIR)/$(PROJECT_NAME).bin: $(OBJDIR)/$(PROJECT_NAME).elf
	@echo "Creating $@..."
	@$(OBJCOPY) $< -O binary $@

$(OUT_DIR)/$(PROJECT_NAME).hex: $(OBJDIR)/$(PROJECT_NAME).bin
	@echo "Creating $@..."
	@od -An -t x1 -w4 -v $< > $@

.PHONY: all clean

-include $(wildcard $(OBJDIR)/*.d)
