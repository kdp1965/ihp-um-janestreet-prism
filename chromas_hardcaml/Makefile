# The chroma library in OCaml / Hardcaml.  Every chromas/chroma_<name>.v has
# its rendering <name>.ml here; the Hardcaml compiler (the prism_chroma
# library of the hardcaml-prism repo) turns it into the same STEW table
# files yosys-prism writes, and `make equiv` proves the two tables cycle
# equivalent.
#
#   make hardcaml    fetch and build the compiler into $(HARDCAML_PRISM) (once)
#   make             build every chroma executable
#   make chromas     compile every chroma into out/chroma_<name>.{tab,py,c,lst}
#   make equiv       compare out/*.py with ../chromas/output/*.py (yosys-prism)
#   make clean
#
# A chroma run on its own prints its lockstep check (the FSM model against
# the compiled table over 20000 random cycles) and writes its files:
#   ./_build/default/uart_tx.exe ../chromas/tinyqv32.cfg out

CFG     ?= ../chromas/tinyqv32.cfg
REF     ?= ../chromas/output
OUT     ?= out
CHROMAS := $(sort $(patsubst %.ml,%,$(wildcard *.ml)))

# The compiler: ../../hardcaml-prism by default (make hardcaml puts it there),
# or the first checkout found in the usual places; override with HARDCAML_PRISM=...
HARDCAML_PRISM ?= $(firstword $(wildcard ../../hardcaml-prism $(HOME)/projects/tiny_tapeout/hardcaml-prism) ../../hardcaml-prism)
HARDCAML_PRISM_URL ?= https://github.com/kdp1965/hardcaml-prism

# the opam switch that has OCaml 5 and hardcaml 0.17; empty = the default switch
OPAM_SWITCH ?= 5.2.1
OPAM_ENV = eval $$(opam env $(if $(OPAM_SWITCH),--switch=$(OPAM_SWITCH) --set-switch))

all:
	$(OPAM_ENV) && dune build 2>&1

chromas: all
	@mkdir -p $(OUT)
	@for c in $(CHROMAS); do \
	  ./_build/default/$$c.exe $(CFG) $(OUT) | grep -o 'lockstep:.*' | sed "s/^/$$c: /" || exit 1; \
	done

equiv: chromas
	@ok=0; n=0; for c in $(CHROMAS); do n=$$((n+1)); \
	  r=$$($(OPAM_ENV) && prism_table_equiv $(CFG) $(OUT)/chroma_$$c.py $(REF)/chroma_$$c.py | tail -1); \
	  printf '%-14s %s\n' $$c "$$r"; [ "$$r" = EQUIVALENT ] && ok=$$((ok+1)); \
	done; echo "$$ok of $$n equivalent to yosys-prism"

# The compiler: clone it if it is not there, install its opam dependencies
# (hardcaml, core, ppx_jane) into the switch, build it and install the
# prism_chroma library, prismc and prism_table_equiv into the switch.
# Rerun after changing the compiler.
hardcaml: hardcaml_fetch
	$(OPAM_ENV) && opam install -y --deps-only $(HARDCAML_PRISM)/prism_chroma.opam
	$(OPAM_ENV) && cd $(HARDCAML_PRISM) && dune build @install && dune install prism_chroma

hardcaml_fetch:
	@if [ ! -d $(HARDCAML_PRISM) ]; then \
	git clone $(HARDCAML_PRISM_URL) $(HARDCAML_PRISM); fi

clean:
	rm -rf _build $(OUT)

.PHONY: all chromas equiv hardcaml hardcaml_fetch clean
