# PRISM formal suite.  sby / yosys / yosys-smtbmc come from the LibreLane
# nix dev shell; z3 is /usr/local/bin/z3 (visible inside the shell).
#
#   make            run everything (bmc + k-induction + cover, mutants, finding)
#   make quick      bmc + mutants only
#   make one ONLY=p3    the jobs whose name contains p3
#   make clean      remove the sby work directories
#
# LIBRELANE: the checkout whose shell.nix / flake provides the tools.
LIBRELANE ?= $(abspath ../../librelane)
JOBS      ?= 4
HERE      := $(abspath .)
SHELL_RUN  = cd $(LIBRELANE) && nix-shell --run

.PHONY: all quick one clean

all:
	$(SHELL_RUN) 'cd $(HERE) && python3 run.py -j $(JOBS)'

quick:
	$(SHELL_RUN) 'cd $(HERE) && python3 run.py -j $(JOBS) --quick'

one:
	$(SHELL_RUN) 'cd $(HERE) && python3 run.py -j $(JOBS) --only $(ONLY)'

clean:
	rm -rf p[0-9]*/ m[0-9]_*/ results.md
