# The PRISM chromas: one state table per chroma_*.v, compiled by yosys-prism.
#
#   make            every chroma whose source (or the config) is newer than its outputs
#   make chroma_x   one chroma
#   make check      recompile everything into a scratch directory and diff against output/
#   make clean      remove the outputs
#   make yosys      fetch and build the compiler into $(YOSYS_DIR)
#
# Every chroma, fractured or not, compiles against the one config,
# tinyqv32.cfg (the 32-state / 128-bit STEW of src/user_peripherals/prism/prism.v).
# The compiler always emits the full 32-row table, highest state first, the
# unused rows as the idle filler row; a fractured chroma is a chroma of at
# most 16 states, and the loader (PrismBench.bank_rows, the firmware's
# chroma + PRISM_BANK_STATES * PRISM_STEW_WORDS) takes the lowest 16 rows of
# its table for one bank.  To compile one chroma against another config:
# CFG_chroma_x := other.cfg
#
# Outputs, per chroma, in output/: .lst (readable listing), .tab (the table),
# .c (the C array for firmware), .py (the Python list the cocotb tests import;
# a copy goes to ../test/user_peripherals/prism/).

TOPDIR  := $(shell pwd)
OUT     := output
TESTDIR := ../test/user_peripherals/prism

# The compiler: ../../yosys-prism by default (make yosys puts it there), or the
# first checkout found in the usual places; override with YOSYS_DIR=...
YOSYS_DIR ?= $(firstword $(wildcard ../../yosys-prism $(HOME)/Documents/Other/TinyTapeout/TinyQV/yosys-prism) ../../yosys-prism)
YOSYS     := $(YOSYS_DIR)/yosys

CFG     := tinyqv32.cfg
SRCS    := $(sort $(wildcard chroma_*.v))
CHROMAS := $(SRCS:.v=)

.PHONY: all check lint clean yosys yosys_fetch stew-map $(CHROMAS)
# output/%.py is a prerequisite of the test copy and made by a pattern rule:
# without this make would treat it as intermediate and delete it after the copy
.SECONDARY:

all: $(CHROMAS:%=$(OUT)/%.lst) $(CHROMAS:%=$(TESTDIR)/%.py)

# "make chroma_x" builds that chroma's outputs and the test copy
$(CHROMAS): %: $(OUT)/%.lst $(TESTDIR)/%.py

# A chroma's four outputs come from one compiler run (a pattern rule with
# several targets runs its recipe once for all of them)
$(OUT)/%.lst $(OUT)/%.tab $(OUT)/%.c $(OUT)/%.py: %.v $(CFG) | $(OUT)
	@echo "Building chroma: $* ($(or $(CFG_$*),$(CFG)))"
	$(YOSYS) -q -p 'read_verilog $<; synth; synth_prism -cfg $(TOPDIR)/$(or $(CFG_$*),$(CFG)) -top $* -list $(OUT)/$*.lst -tab $(OUT)/$*.tab -cfile $(OUT)/$*.c -py $(OUT)/$*.py'

# the cocotb copy (test/user_peripherals/prism imports these)
$(TESTDIR)/%.py: $(OUT)/%.py
	cp $< $@

$(OUT):
	mkdir -p $(OUT)

# Recompile every chroma into a scratch directory and compare with output/
# and the test copies: the checked-in outputs are what the compiler
# produces, or the diff says which are not.
CHECKDIR := $(OUT)/.check
check:
	@rm -rf $(CHECKDIR) && mkdir -p $(CHECKDIR)
	@fail=0; for v in $(SRCS); do c=$${v%.v}; \
	  $(YOSYS) -q -p "read_verilog $$v; synth; synth_prism -cfg $(TOPDIR)/$(CFG) -top $$c -list $(CHECKDIR)/$$c.lst -tab $(CHECKDIR)/$$c.tab -cfile $(CHECKDIR)/$$c.c -py $(CHECKDIR)/$$c.py" \
	    || { echo "COMPILE FAILED: $$c"; fail=1; continue; }; \
	  for e in lst tab c py; do cmp -s $(CHECKDIR)/$$c.$$e $(OUT)/$$c.$$e || { echo "DIFFERS: $(OUT)/$$c.$$e"; fail=1; }; done; \
	  cmp -s $(CHECKDIR)/$$c.py $(TESTDIR)/$$c.py || { echo "DIFFERS: $(TESTDIR)/$$c.py"; fail=1; }; \
	done; rm -rf $(CHECKDIR); \
	if [ $$fail = 0 ]; then echo "check: all $(words $(SRCS)) chromas reproduce output/ and the test copies"; else exit 1; fi

clean:
	rm -rf $(OUT)/*.lst $(OUT)/*.tab $(OUT)/*.c $(OUT)/*.py $(CHECKDIR)

# Regenerate the PRISM's STEW decode (prism.v) from the config's field table
stew-map:
	python3 stew_map.py $(CFG) ../src/user_peripherals/prism/prism.v

yosys: yosys_fetch
	$(MAKE) -C $(YOSYS_DIR) -j8

yosys_fetch:
	@if [ ! -d $(YOSYS_DIR) ]; then \
	git clone --recursive https://github.com/kdp1965/yosys-prism $(YOSYS_DIR); fi

# vim: noet

# Static check of every chroma against its compiled table (chroma_check.py):
# leg counts and spills, state codes vs localparams, dropped conditions,
# cond_out inside legs, FIFO push spacing, CFG0 enables.  Exit 1 on an ERROR.
lint:
	python3 chroma_check.py --all -q --no-info
