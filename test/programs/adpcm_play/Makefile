# Builds the adpcm_play board program: the IMA ADPCM decoder chroma
# (chroma_adpcm) decoding a clip from flash into PSRAM, then the
# sigma-delta PDM DAC chroma (chroma_sddac2) playing it on uo_out[7]; or
# tones.  Output: test/adpcm_play.hex, flashed with fpga/arty_a7/board_test.py
# or board_run.py here.  The clips (clips/*.bin, make_clips.py) are written
# to the flash separately at 0x100000 + n * 0x100000 and the control block
# (mode, clip address, seconds per tone) at 0xF0000: see board_run.py.
# Links against memmap_sim like the other programs (the code is small; the
# sample buffer lives at a fixed PSRAM A address, PSRAM_BUF in main.c).

PROJECT_NAME    ?= adpcm_play
OUT_DIR         ?= ../..
RISCV_TOOLCHAIN ?= /opt/tinyQV
TINYQV_SDK      ?= $(HOME)/Documents/Other/TinyTapeout/TinyQV/tinyQV-sdk
CHROMA_DIR      ?= ../../../chromas/output
OBJDIR          ?= obj

CC      = $(RISCV_TOOLCHAIN)/bin/riscv32-unknown-elf-gcc
LD      = $(RISCV_TOOLCHAIN)/bin/riscv32-unknown-elf-ld
OBJCOPY = $(RISCV_TOOLCHAIN)/bin/riscv32-unknown-elf-objcopy

SRCS        = main.c
CHROMA_SRCS = chroma_adpcm.c chroma_sddac2.c
vpath %.c $(CHROMA_DIR)

OBJS = $(addprefix $(OBJDIR)/,$(SRCS:.c=.o) $(CHROMA_SRCS:.c=.o))

CFLAGS = -O2 -I$(TINYQV_SDK) -I.. -march=rv32ec_zicsr_zcb_zicond_zilsd -mabi=ilp32e \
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
