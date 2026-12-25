# The chroma library in Hardcaml

Every chroma of `../chromas/chroma_<name>.v` has a second source here,
`<name>.ml`, written in a small OCaml DSL on Hardcaml.  Each file carries the
Verilog's comments in full, so it reads as the same design: a `States` type
(one constructor per Verilog state, in case order), named aliases for the
inputs and outputs the chroma uses, CFG0 as a record of named fields, the
pin mux, the defaults, and one arm per state:

```ocaml
| Tx_dec ->
  [ set tx_on ]
  @ if_ (count3_cmp &: data_follows &: ~:f0)
      [ clear tx_on; next Tok_end ]
  @@ elif ~:fifob_empty
       [ set fifo_op; set push_pop; set count3_lo; next Tx_sync ]
  @@ [ inc ]                                (* else next_state = ST_TX_END *)
```

The compiler (the `prism_chroma` library of the `hardcaml-prism` repository)
evaluates the arms as logic, chooses the input muxes and the LUT functions
for each state, and writes the same `chroma_<name>.{tab,py,c,lst}` files
yosys-prism writes, from the same `tinyqv32.cfg`.  Each run also checks the
compiled table against a Hardcaml model of the chroma over 20,000 random
cycles, and `make equiv` compares every table with yosys-prism's in
`../chromas/output/` cycle for cycle: all 49 are equivalent.

```
make hardcaml  # once: clone hardcaml-prism into ../../hardcaml-prism (or use
               # the checkout found there), install its opam dependencies,
               # build it and install the compiler into the opam switch
make equiv     # build, compile every chroma, compare with yosys-prism
```

The compiler needs an OCaml 5 opam switch with Hardcaml 0.17 (`OPAM_SWITCH`
in the Makefile, 5.2.1 by default, empty for the default switch);
`HARDCAML_PRISM=...` points at another checkout.

The DSL and the compiler are documented in the `hardcaml-prism` repository's
README.  The `.ml` files here are the ones that belong with the competition
entry; that repository keeps a copy as its regression set.
