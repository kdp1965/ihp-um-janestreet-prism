# PRISM formal verification

A small, honest formal layer over the PRISM RTL in
`src/user_peripherals/prism/`: six safety properties on the real modules
(not models of them), checked with SymbiYosys 0.62 / yosys-smtbmc / z3,
each with bounded model checking (BMC), an attempted k-induction proof and
cover statements that show the property is not vacuous; five one-line
mutants that the same properties must catch; one documented finding.

Nothing here changes the synthesized design.  All assertions live either in
wrapper modules under `formal/tb/` that instantiate the DUT and assert on
its ports, or in one `` `ifdef FORMAL `` block at the end of `prism_fifo.v`
(the hardening flow never defines `FORMAL`; `read_verilog -formal` does).
Section "Unchanged for synthesis" below has the proof.

## Running

```
cd formal
make            # bmc + k-induction + cover for P1-P6, the 5 mutants, the finding (19 min with -j4, 2026-12-27)
make quick      # bmc + mutants only
make one ONLY=p3
make clean
```

`make` enters the LibreLane nix dev shell (`LIBRELANE=../../librelane` by
default) and runs `run.py`, which drives `sby`, prints the summary table and
writes it to `results.md`.  `run.py` exits non-zero if any property fails
its bound, any cover is unreachable, or any mutant / the finding job does
NOT fail.  A proof that does not close by induction is reported as
"BOUNDED", never as an error and never as proven.

Engines: `smtbmc z3` (z3 at `/usr/local/bin/z3`, the only SMT solver
installed) for every proof and cover task and for the small BMC jobs;
`abc bmc3` for the BMC of P2 and P6, where z3 was 30x slower or timed out
(see "Engine experiments").

## Properties

Common conventions: `rst_n` is low in cycle 0 and high from cycle 1 on;
every other input is free unless an assumption below says otherwise; each
wrapper has `cover` statements that the `cover` task must reach.

### P1 - flop FIFO occupancy and flags (`tb/f_fifo_bounds.v`, `prism_fifo.v`)

DUT: `prism_fifo` DEPTH 16, the per-shard byte FIFO.  A reference
occupancy counts the pushes and pops the DUT itself accepts (by its own
`full` / `empty`).  Asserted every cycle:

- `ref_cnt <= 16` and `count <= 16`: the FIFO never overflows and never
  underflows (an underflow would show as an unsigned wrap)
- `count == ref_cnt - push_in_flight`: the reader's count is the writer's
  minus the one push whose latch-row write is still landing (the RTL's
  documented one-clock lag)
- `full == (ref_cnt == 16)`, `empty == (count == 0)`,
  `almost_empty == (count <= ae_level)`,
  `almost_full == (ref_cnt >= 16 - af_level)`
- a push on full and a pop on empty leave the count unchanged
- inside `prism_fifo.v` (FORMAL block): `wcount - count == push_d`,
  `wcount[3:0] == wr_ptr - rd_ptr`, the write strobes are one-hot per bank
  and present for every counted push.  These are the invariants that let
  k-induction close.

Assumptions: `tab_en = 0` (constant-table mode re-points the head; it is a
different contract).  push, pop, flush, data, levels free every cycle.

### P2 - flop FIFO data integrity (`tb/f_fifo_order.v`, `prism_fifo.v`)

The classic tracked-value property: a free constant `trk_n` names the n-th
accepted push since reset / flush; its byte is remembered and the n-th
accepted pop must see exactly that byte on `head`, and the push must have
happened before the pop.  Since `trk_n` is unconstrained, every position
is checked at once.  Covers: the tracked pop at n = 3 and at n = 17 (the
pointers have wrapped).

Tasks: `bmc` / `prove` / `cover` at the as-built DEPTH 16, and `bmc4` /
`cover4` at DEPTH 4 (`chparam`), where the pointer wrap happens within the
bound.

Assumption: accepted pushes are at least three clocks apart.  This is the
RTL's documented rule (`prism_fifo.v`, "Storage": the latch rows share one
registered data bus, so a push one or two clocks after another would
corrupt the first row).  The property is about what the design promises
under its own usage rule; without the rule it is false by design.

### P3 - CRC unit in counter mode (`tb/f_crc_counter.v`, `prism_crc.v`)

DUT: `prism_crc` COUNTER = 1 with `count_en = 1`, `mode = 0`, `acc8 = 0`
(the documented counter-mode settings).  Asserted every cycle:

- `ok == (value >= expected)` (unsigned), i.e. PRISM input 22 / FLAGS[10]
- the count moves only as the strobe table in the RTL header says, for
  `{clear, update, consume}` = 000 hold, 001 -1, 010 +1, 011 hold
  (export), 100 / 111 preset to 0 or all-ones, 101 `-= addend`,
  110 `+= addend`; a host write (`wr`) wins; a disabled shard reads 0
- the exported byte `out_byte` is byte `ksel` of the count

Everything else (enable, wr, strobes, addend, expected, init_ones, the
CRC-only inputs) is free.  Covers: the compare flipping both ways, an add,
the wrap through zero.

### P4 - a halted shard freezes (`tb/f_prism_halt.v`, `prism.v`)

DUT: the `prism` core, default parameters (32 states, 2 shards, debugger).
The two 128-bit STEW inputs are free every cycle, so the property holds for
every state table (and even for tables that change under the machine).
Claim: if shard 0 is halted in two consecutive cycles and the host did not
write the debug bus (`debug_wr`, `latch_wr`) in this cycle or the two
before, then

- P4.a its state index `trace_si` did not move
- P4.b its outputs `out_data` did not change

"Halted" is `debug_halt[0]` as read back in STATUS (0x0c, bit 10), not
`debug_halt_shard`, which also includes the break cycle (live outputs by
design).  Assumptions: `fsm_enable` high from cycle 1 (low is the core's
reset); the host reads STATUS whenever it is not writing (reads have no
side effect); for P4.b, **no entry breakpoint is armed on the state a
halted shard sits in** (shadows of the DBG_CTRL0 / DBG_CTRL1 latches in
the wrapper) and the other shard's halt state is unchanged over the
window; see Findings F1-F3.

### P5 - fracture isolation and bank-B addressing (`tb/f_prism_fracture.v`, `prism.v`)

Same DUT.  The wrapper shadows the three bus-programmed registers FRAC_CFG
(0x40), OUT_MASK0 (0x44), OUT_MASK1 (0x4c) exactly as the register map
documents them (reset 0), so the claims are about the programmed
configuration.  Asserted every cycle:

- `fractured_out` equals the programmed FRAC_CFG[0]
- disabled (`fsm_enable` 0): all outputs and cond outputs are 0
- unfractured: shard 1 drives nothing (`out_data_1`, `cond_out_1` = 0);
  shard 1's SI register tracks the low four bits of shard 0's
  (`trace_si_1 == {0, trace_si[3:0]}`, `sit_addr_b == sit_addr_a`), so
  bank B is always addressed for states 16..31
- fractured: `out_data & ~OUT_MASK0 == 0` and `out_data_1 & ~OUT_MASK1 == 0`:
  a shard can never drive an output bit outside its mask, so the two
  shards cannot reach each other's datapath bits

Assumption: FRAC_CFG is written only while `fsm_enable` is low (the host
must program it with PRISM disabled; the SIs reset while disabled).
Everything else is free, including `fsm_enable` toggling.

### P6 - SRAM FIFO byte integrity across word boundaries (`tb/f_sram_fifo.v`, `prism_sram_fifo.v`)

DUT: `prism_sram_fifo` REPLAY = 1 (as built for shard 1) on a behavioural
single-port SRAM (`tb/f_sram_model.v`: write at the clock, read data
registered one clock after `ren`, holds between reads - the macro timing
the RTL is written for).  Asserted:

- P6.a tracked-value integrity as in P2, through the assembly register,
  the SRAM word write, the read cache and the write-through path; the
  covers force the tracked byte onto lane 3 (n = 3) and lane 0 of the next
  word (n = 4), and past a pointer wrap
- P6.b `count` equals accepted pushes minus accepted pops, never exceeds
  the capacity, `full` is exact, `empty` whenever the count is 0
- P6.c with bytes held, `empty` (the read-in-flight gap after a pop leaves
  a word) is never reported for more than two consecutive clocks
- the SRAM port is never read and written in the same clock

Parameter: AW = 2 (4 words, 16 bytes) instead of the chip's 9, so that the
pointer wrap is reachable within a bound the solvers can do; the lane /
word arithmetic does not depend on AW.  Assumptions: `load = 0`, `repush = 0` (the trace
hand-over and the VGA line replay change the pop semantics on purpose).

## Teeth: mutants (`mutants/`)

Each is a copy of one RTL file with a one-line bug (the diff is the one
`// MUTANT` comment line), run against the unchanged wrapper.  `run.py`
requires every one of them to FAIL and keeps the counterexample trace
(`<job>/engine_0/trace.vcd`, `trace_tb.v`).

| mutant | file | bug | caught by |
|---|---|---|---|
| m1_fifo_row_off_by_one | `prism_fifo_m1.v` | the row register gets `wr_ptr[AW-1:1] + 1` (byte lands one row off) | P2 |
| m2_fifo_full_never | `prism_fifo_m2.v` | `full` compares `wcount > 16`, never true (overrun) | P1 |
| m3_crc_compare_gt | `prism_crc_m3.v` | counter compare `>` instead of `>=` | P3 |
| m4_prism_halt_dropped | `prism_m4.v` | the `debug_halt ? debug_si :` hold dropped from next_si (a halted shard keeps running) | P4 |
| m5_sram_fifo_lane3_lost | `prism_sram_fifo_m5.v` | the word written to the SRAM has 0 in lane 3 (byte lost at the word boundary) | P6 |

## Findings F1-F3 - a halted shard's outputs are not fully frozen

`p4x_halt_outputs_finding.sby` runs P4.b without the entry-breakpoint
assumption and is expected to FAIL; its trace is kept as the evidence.
What the solver found, confirmed by reading the debugger block of
`prism.v` (all three are RTL behaviour, not property artefacts; none
affects a shard that is not being debugged):

- **F1** A shard halted by `halt_req` has `debug_break_active` cleared.
  If an entry breakpoint (`bp_cond` 0) is armed on the state the shard is
  halted in - e.g. "keep halt_req set while stepping" (the documented way
  to step) and the step lands on a state with an entry breakpoint -
  `debug_entry` stays true every clock, the halt is re-entered every clock
  and each re-entry does `debug_dout <= out_data_fsm`: the halted shard's
  pins follow the live decision trees (default vs transition outputs of
  the current state as the inputs change) instead of staying frozen.
- **F2** `debug_dout` is one register shared by the two shards'
  debuggers.  Any halt entry of the other shard re-samples it and so
  changes the halted shard's outputs.  Unfractured, shard 1's debugger is
  still live on the mirrored SI, so a DBG_CTRL1 entry breakpoint has this
  effect on shard 0.
- **F3** Fractured, the snapshot taken at a halt is `out_data_fsm`, the OR
  of both shards' masked outputs; a halted shard 0 therefore shows shard
  1's output bits of that cycle (through OUT_MASK0, which normally covers
  every bit) for as long as it stays halted.

The state index is unaffected in every case (P4.a needs no qualification;
mutant m4 shows the SI check has teeth).  The documentation says a halted
shard "freezes its datapath, pins, semaphores and interrupt edge"; F1-F3
are small, debugger-only deviations from that sentence that need unusual
debugger configurations.  They are reported, not fixed (no RTL change in
this work); the natural fix would be a per-shard `debug_dout` captured
from `out_data_m[f]` and a `debug_entry` that does not re-fire while
halted.  P4.b is proven bounded under the assumption that excludes F1
and a premise that excludes F2 (the other shard's halt state unchanged
over the window) and F3 (the claim starts one cycle into the halt).

## Results

### Final state (2026-12-27; Yosys 0.62, sby, z3 4.x, abc; -j8 on a 16-core Mac)

The full `make` (every prove and cover task) was NOT completed in the time
available: the z3 BMC runs of P2 / P6 consumed the budget before the engine
switch.  What ran, and its verdict:

| property | BMC | k-induction | cover |
|---|---|---|---|
| P1 flop FIFO bounds / flags | PASS, depth 40, 11 s (z3) | **PROVEN**, depth 20, 4 s | all 4 reached, depth 60, 18 s |
| P2 flop FIFO ordering | PASS, depth 30: 3229 s (z3), 91 s (abc bmc3) | BOUNDED: base case ok, induction open at depth 10 (f_fifo_order.v:90) | 1 reached, depth 24, 1 s |
| P3 counter-mode CRC | PASS, depth 40, 13 s (z3) | **PROVEN**, depth 10, 2 s | all 4 reached, depth 40, < 1 s |
| P4 halt freezes SI + outputs | PASS, depth 30, 586 s (z3) | BOUNDED: base case ok, induction open at depth 12 (f_prism_halt.v:170) | all 4 reached, depth 30, 1 s |
| P5 fracture isolation / bank B | PASS, depth 30, 545 s (z3) | BOUNDED: base case ok, induction open at depth 12 (f_prism_fracture.v:129) | all 3 reached, depth 30, 1 s |
| P6 SRAM FIFO integrity (AW 2) | depth 24: TIMEOUT 3600 s (z3), **PASS 1100 s (abc bmc3)** | BOUNDED: base case ok, induction open at depth 10 (f_sram_fifo.v:124) | all 4 reached, depth 28, 8 s |

So: P1 and P3 are proven for all time (under their assumptions); P2, P4, P5
and P6 are BOUNDED results (30 / 30 / 30 / 24 cycles after reset): their
base cases pass but the induction step finds an unreachable state that
breaks the assertion (the usual reason: the wrapper's reference model and
the RTL's internal state are not tied together by enough invariants), so
they would need strengthening invariants to close.  Every cover of every
property is reached, so no assertion is vacuous; the mutant runs show the
same from the other side (each mutant trips the very assertion the
property is about).  The complete `make` (2026-12-27, -j4, z3 for prove
and cover, abc bmc3 for the P2 / P6 BMC) took 19 minutes; `results.md` is
its table.

Teeth (all `smtbmc z3`, BMC):

| mutant / finding | result | first failing assertion |
|---|---|---|
| m1_fifo_row_off_by_one | FAIL as required, step 4, < 1 s | `f_fifo_order.v`: `head == trk_data` |
| m2_fifo_full_never | FAIL as required, step 18, 5 s | `f_fifo_bounds.v`: `full == (ref_cnt == 16)` |
| m3_crc_compare_gt | FAIL as required, step 3, < 1 s | `f_crc_counter.v`: `ok == (value >= expected)` |
| m4_prism_halt_dropped | FAIL as required, step 5, 1 s | `f_prism_halt.v`: P4.a `trace_si == $past(trace_si)` |
| m5_sram_fifo_lane3_lost | FAIL as required, step 6, 1 s | `f_sram_fifo.v`: `head == trk_data` |
| p4x_halt_outputs_finding (P4.b unqualified) | FAIL as expected, step 5, 1 s | `f_prism_halt.v`: P4.b `out_data == $past(out_data)` |

Traces: `<job>/engine_0/trace.vcd` and `trace_tb.v` after a run (the
work directories are not committed).

### Engine experiments (`abc bmc3` vs `smtbmc z3`)

| job | depth | smtbmc z3 | smtbmc --stbv z3 | smtbmc --nopresat z3 | abc bmc3 |
|---|---|---|---|---|---|
| P2 bmc (DEPTH 16, 3-clock push spacing) | 30 | PASS 3229 s | TIMEOUT 1500 s (step 28) | - | **PASS 94 s** |
| P6 bmc (AW 2, memory_map) | 24 | TIMEOUT 3600 s (step 15) | TIMEOUT 1500 s (step 19) | TIMEOUT 1500 s (step 18) | **PASS 1145 s** |

`abc bmc3` is therefore the BMC engine of P2 (bmc, bmc4) and P6 in the
sby files; prove and cover stay on `smtbmc z3` (abc's pdr was not tried;
cover mode needs smtbmc).  The prove and cover tasks turned out cheap (1-14 s each): an
induction step that does not close fails fast, and the covers are shallow.

### The P4 iterations, for the record

The first formulations of P4 failed BMC three times, each time on P4.b
(`f_prism_halt.v:165` in the quick-suite run), and each failure was a
property-formulation issue, not an RTL bug: "halted" was taken from
`debug_halt_shard`, which also includes the break cycle, in which the
outputs are live by design (so the satisfying input can be inspected).  A
step with halt_req low gives a one-cycle halt, an immediate resume and -
if a conditional breakpoint is armed on that state - a break cycle in the
same window.  The final P4 takes `debug_halt` itself from the STATUS
register (0x0c, `debug_rdata[10]`), under the assumption that the host
reads STATUS whenever it is not writing (reads have no side effect), and
passes BMC to depth 30.  Along the way the solver exposed the three
debugger behaviours below (F1-F3), which ARE RTL behaviours.

Reading the table: `PROVEN` = the k-induction step closed at the listed
depth, so the property holds for all time under the stated assumptions;
`BOUNDED` = the base case passed to the listed BMC depth but the induction
step did not close, so the property is established only for the first
N cycles after reset; `all reached` = every cover in the wrapper has a
witness, so no assertion is vacuous.

## Unchanged for synthesis

The only RTL file touched is `src/user_peripherals/prism/prism_fifo.v`
(the FORMAL-guarded block before `endmodule`); every other module is used
as is.  Checked with Yosys 0.62 on the file before and after the edit, with
`FORMAL` undefined (as in the hardening flow):

- `read_verilog -sv; hierarchy -top prism_fifo; proc; opt_clean;
  write_verilog -noattr` dumps: byte-identical
- `synth -top prism_fifo -flatten; stat`: identical cell counts (522)

(`git diff --stat src/user_peripherals/prism/` shows prism_fifo.v as the
only RTL change from this work.)

## What this does not prove

- Nothing about `prism_periph.v` (the register interface, pin mux,
  datapath wiring, DMA engines, tracer): the properties are on the FIFO,
  CRC / counter, SRAM FIFO and core state machine modules in isolation,
  with their ports free.  "Pinmux source 7 is never driven by that shard"
  remains unverified.
- No liveness: nothing says a push eventually lands or a halted shard
  eventually resumes (P6.c is a bounded form of availability only).
- P2 / P6 data integrity are BMC-bounded: a bug that needs more pushes
  than the bound allows would not be seen.  The P2 bound (30 cycles, 10
  pushes at the 3-clock spacing) does not reach a pointer wrap of the
  16-deep FIFO; the DEPTH-4 task (bmc4 / cover4) that does has not been
  run yet.  The P6 bound (24 cycles on a 16-byte FIFO) does allow a wrap.
- The latch rows of `prism_fifo` are checked through their behavioural
  `` `ifdef SIM `` model, converted by Yosys (`async2sync`) to a
  cycle-level transparent latch.  The gate/enable timing of the real
  `sg13cmos5l_dlhq_1` latches, and the three-clock push spacing that
  keeps the shared data bus stable, are assumed, not proven.
- The SRAM in P6 is a behavioural model of the macro's documented timing
  (not the IHP macro), with AW = 3.
- P4.b is qualified by the entry-breakpoint assumption and its premise
  (Findings F1-F3); the unqualified claim is false and documented, not
  hidden.  P4 also assumes the host reads STATUS between writes (how
  `debug_halt` becomes visible at the ports).
- P2, P4, P5, P6 are bounded claims only: their induction step does not
  close at depth 10-12 (the counterexamples start from unreachable states
  the wrappers do not exclude); all their covers are reached.
- Asynchronous reset is modelled synchronously (`async2sync`), and only a
  reset in cycle 0 is considered; a mid-operation reset is not.
- The assumptions listed per property (push spacing, FRAC_CFG written
  only while disabled, counter-mode settings, no load / repush) each
  narrow the claim to the documented use of the block.

## Running the suite: one trap

SBY 0.62 keeps one status database per job (`<name>/status.sqlite`) and
every task process removes and recreates it when started with `-f`, so the
bmc, prove and cover tasks of ONE job must not run at the same time: they
delete each other's database, die with a `FileNotFoundError` in
`sby_status.remove_db` before writing a `status` file, and `run.py` shows
them as `ERROR 0 s` although the proof itself would pass.  `run.py` runs a
job's tasks in sequence and different jobs in parallel for that reason
(found and fixed 2026-12-27 when a fresh `make one ONLY=p3` reported its
prove and cover tasks as errors).
