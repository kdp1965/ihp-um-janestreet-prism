# Builds the i2c_slave RISC-V test program: the PRISM I2C slave chroma as an echo
# device on the test board's J_I2C header, a MicroPython master on the Tiny Tapeout
# demo board's RP2350 (tools/i2c_master_rp2350.py).  Output: test/i2c_slave.hex,
# loaded on the board with fpga/arty_a7/board_test.py <hex> console <secs>.
# ADDR = the slave's 7-bit address (0x42).
#
# DEB=1 builds i2c_slave_deb.hex with the 27-state chroma_i2c_slave_deb, which
# qualifies every SCL edge for QUAL_CLOCKS (main.c, default 8 = 133 ns at
# 60 MHz) before using it, against the test board's read-back bounce
# (2026-12-27: +2 % extra rising edges on SCL, +15 % on SDA with the 4.7 k
# pull-ups, +0.7 % on SCL with 2.2 k); the default build is the 13-state
# chroma that acts on every edge.  Both answer at ADDR with the same echo
# protocol, so tools/i2c_master_rp2350.py drives either.  At 400 kHz use
# QUIET=1 (below).  8 is the value that passes 10 / 100 / 400 kHz on the
# board; 12 (200 ns) passes 10 / 100 kHz but NAKs the first data byte of
# every write at 400 kHz (2026-12-28, cause open), 10 is marginal there.
#   make DEB=1                      -> ../../i2c_slave_deb.hex
#   make DEB=1 QUAL=30               -> ../../i2c_slave_deb30.hex, the longest qualifying
#                                       time 400 kHz allows (QUAL=n sets QUAL_CLOCKS)
#   make DEB=1 QUIET=1               -> ../../i2c_slave_debq.hex: no printing while the master
#                                       is active (a line costs ~1 ms: at 400 kHz the master's
#                                       next write starts sooner than that after a read, and the
#                                       read-end interrupt serviced late pops a write in progress)
#
# Modeled on tinyQV-sdk/example-sim-project: links start.o + tinyQV-sim.a
# against memmap_sim (32KB flash at 0, 8KB PSRAM A/B).


DEB             ?= 0
QUAL            ?=
QUIET           ?= 0
ifeq ($(DEB),1)
PROJECT_NAME    ?= i2c_slave_deb$(QUAL)
CHROMA_SRCS      = chroma_i2c_slave_deb.c
override DEFS   += -DI2C_DEB
ifneq ($(QUAL),)
override DEFS   += -DQUAL_CLOCKS=$(QUAL)
endif
else
PROJECT_NAME    ?= i2c_slave
CHROMA_SRCS      = chroma_i2c_slave.c
endif
ifeq ($(QUIET),1)
override DEFS   += -DQUIET
PROJECT_NAME    := $(PROJECT_NAME)q
endif
ADDR            ?= 0x42
OUT_DIR         ?= ../..
RISCV_TOOLCHAIN ?= /opt/tinyQV
TINYQV_SDK      ?= $(HOME)/Documents/Other/TinyTapeout/TinyQV/tinyQV-sdk
CHROMA_DIR      ?= ../../../chromas/output
OBJDIR          ?= obj_$(PROJECT_NAME)

CC      = $(RISCV_TOOLCHAIN)/bin/riscv32-unknown-elf-gcc
LD      = $(RISCV_TOOLCHAIN)/bin/riscv32-unknown-elf-ld
OBJCOPY = $(RISCV_TOOLCHAIN)/bin/riscv32-unknown-elf-objcopy

SRCS        = main.c
vpath %.c $(CHROMA_DIR)

OBJS = $(addprefix $(OBJDIR)/,$(SRCS:.c=.o) $(CHROMA_SRCS:.c=.o))

CLK_MHZ ?= 60
CFLAGS = -O2 $(DEFS) -DCLK_MHZ=$(CLK_MHZ) -DADDR=$(ADDR) -I$(TINYQV_SDK) -I.. -march=rv32ec_zicsr_zcb_zicond_zilsd -mabi=ilp32e \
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
