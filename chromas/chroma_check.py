#!/usr/bin/env python3
"""Static checker for PRISM chromas: the source against the compiled table.

    python3 chroma_check.py chroma_uart_tx.v [chroma_x.v ...]     # one or more chromas
    python3 chroma_check.py --all                                  # every chroma_*.v here
    options: --cfg tinyqv32.cfg  --words output/<name>.py  -q (findings only)  -v (per-state detail)

The compiler (yosys-prism synth_prism) maps a chroma's Verilog FSM onto the
STEW words without complaining about several things that then fail on the
board: a third conditional leg in a state (spilled into an extra inc-chained
row, so the state polls every other clock and every later state's code
moves), state codes that follow the case order rather than the localparam
values, a plain
`else` to the next state that becomes the auto-loop (inc), a cond_out
assignment inside a transition leg (lifted to the state), FIFO pushes
closer than three clocks, an OUT_* used without its CFG0 enable.  This
script parses the chroma source (states, legs, conditions, outputs), decodes
the compiled words with the same cfg the compiler used, cross-checks the
two, and prints findings as ERROR / WARN / INFO plus a summary of what the
chroma uses.  Exit status 1 when any ERROR was found.

It knows nothing about the protocol: it checks structure.  See the
prism-chroma skill (references/compiler.md) for the rules it enforces.
"""
import argparse
import glob
import os
import re
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
from stew_map import parse_items  # noqa: E402

OUTPUT_NAMES = {
    0: "pin_out[0]", 1: "pin_out[1]", 2: "pin_out[2]", 3: "pin_out[3]",
    4: "OUT_LATCH", 5: "OUT_FIFO_WR_RD", 6: "OUT_COUNT1_INC_DEC", 7: "OUT_COUNT1_CLEAR_LOAD",
    8: "OUT_SHIFT", 9: "OUT_COUNT2_INC", 10: "OUT_COUNT2_DEC", 11: "OUT_COUNT3",
    12: "OUT_CRC_CLEAR", 13: "OUT_CRC_UPDATE", 14: "OUT_HOST_INTERRUPT",
    15: "OUT_SEMA_CLEAR/FIFO_PUSH_POP", 16: "OUT_COMM_LOAD", 17: "OUT_LOAD_CRC",
    18: "OUT_K_SEL0", 19: "OUT_SEMA_SET/FLAG2", 20: "OUT_K_SEL1",
}
INPUT_NAMES = {
    0: "ui_in[0]", 1: "ui_in[1]", 2: "ui_in[2]", 3: "ui_in[3]", 4: "ui_in[4]", 5: "ui_in[5]", 6: "ui_in[6]",
    7: "shift_data", 8: "host_in[0]", 9: "host_in[1]", 10: "count1_term", 11: "count2_cmp",
    12: "latched_in[0]", 13: "latched_in[1]", 14: "shift_term", 15: "count2_eq_comm",
    16: "slot16/in_prev0", 17: "slot17/in_prev1", 18: "slot18/in_prev2", 19: "slot19/in_prev3",
    20: "fifo_flagE(empty)", 21: "fifo_flagF(full)", 22: "crc_ok", 23: "count1_wrap",
    24: "sema_in", 25: "other_halted", 26: "fifoB_E/other_pin1", 27: "fifoB_F/other_pin2",
    28: "slot28/timer2", 29: "slot29/count3_lim", 30: "slot30/stuff_drop", 31: "slot31/stuff_due",
}
CFG0_FLAGS = [
    (2, "mshift_en"), (3, "comm_rom"), (4, "count1_comm"), (5, "cnt_acc8"), (6, "clr_not_load"),
    (7, "latch_in_out"), (8, "shift_en"), (9, "shift_lsb_first"), (10, "shift_wide"), (11, "count32"),
    (12, "count3_en"), (13, "latch_en"), (14, "count_up"), (15, "wrap_preload"), (16, "shift_load_one"),
    (17, "comm_load_one"), (22, "crc_reflect"), (23, "fifo_dir_tx"), (24, "sema_set_wins"),
    (25, "crc_init_ones"), (26, "crc_xor_out"), (27, "crc_src_out"), (28, "shift_in_cond"),
    (29, "flag_latch"), (30, "comm_load_k"), (31, "fifo_sram"),
]


# ----------------------------------------------------------------------------
# Verilog front end: just enough for the chroma dialect
# ----------------------------------------------------------------------------
def strip_comments(text):
    text = re.sub(r"/\*.*?\*/", lambda m: re.sub(r"[^\n]", " ", m.group(0)), text, flags=re.S)
    return re.sub(r"//[^\n]*", "", text)


def vnum(tok):
    ''' 4'h3, 5'd12, 1'b1, 12 -> int '''
    m = re.match(r"^\s*(\d+)?\s*'\s*([hdbo])\s*([0-9a-fA-F_xz?]+)\s*$", tok)
    if m:
        base = {"h": 16, "d": 10, "b": 2, "o": 8}[m.group(2)]
        return int(m.group(3).replace("_", ""), base)
    m = re.match(r"^\s*(\d+)\s*$", tok)
    return int(m.group(1)) if m else None


TOKEN_RE = re.compile(r"\d+\s*'\s*[hdbo]\s*[0-9a-fA-F_xz?]+|[A-Za-z_][A-Za-z_0-9$]*|\d+|==|!=|<=|>=|&&|\|\||[^\s]")


def tokenize(text):
    return TOKEN_RE.findall(text)


class Stmt:
    ''' kind: 'assign' (lhs, rhs) | 'if' (cond, then, orelse) | 'block' (stmts) '''
    def __init__(self, kind, **kw):
        self.kind = kind
        self.__dict__.update(kw)


class Parser:
    def __init__(self, tokens):
        self.t = tokens
        self.i = 0

    def peek(self, k=0):
        return self.t[self.i + k] if self.i + k < len(self.t) else None

    def take(self):
        tok = self.t[self.i]
        self.i += 1
        return tok

    def expect(self, tok):
        got = self.take()
        if got != tok:
            raise SyntaxError("expected %r got %r near token %d" % (tok, got, self.i))

    def parse_paren(self):
        self.expect("(")
        depth, out = 1, []
        while depth:
            tok = self.take()
            if tok == "(":
                depth += 1
            elif tok == ")":
                depth -= 1
                if depth == 0:
                    break
            out.append(tok)
        return out

    def parse_stmt(self):
        tok = self.peek()
        if tok == "begin":
            self.take()
            stmts = []
            while self.peek() != "end":
                if self.peek() is None:
                    raise SyntaxError("unterminated begin")
                stmts.append(self.parse_stmt())
            self.take()
            return Stmt("block", stmts=stmts)
        if tok == "if":
            self.take()
            cond = self.parse_paren()
            then = self.parse_stmt()
            orelse = None
            if self.peek() == "else":
                self.take()
                orelse = self.parse_stmt()
            return Stmt("if", cond=cond, then=then, orelse=orelse)
        if tok == ";":
            self.take()
            return Stmt("block", stmts=[])
        if tok in ("case", "casez", "casex"):
            self.take()
            sel = self.parse_paren()
            items = []
            while self.peek() != "endcase":
                if self.peek() is None:
                    raise SyntaxError("unterminated case")
                labels = []
                while True:
                    lab = self.take()
                    labels.append(lab)
                    if self.peek() == ",":
                        self.take()
                        continue
                    self.expect(":")
                    break
                body = self.parse_stmt()
                for lab in labels:
                    items.append((lab, body))
            self.take()
            return Stmt("case", sel="".join(sel), items=items)
        # assignment: lhs tokens up to '=' or '<=', rhs up to ';'
        lhs = []
        while self.peek() not in ("=", "<="):
            if self.peek() is None or self.peek() == ";":
                raise SyntaxError("bad statement near %r" % lhs)
            lhs.append(self.take())
        self.take()
        rhs = []
        while self.peek() != ";":
            if self.peek() is None:
                raise SyntaxError("unterminated assignment")
            rhs.append(self.take())
        self.take()
        return Stmt("assign", lhs="".join(lhs), rhs="".join(rhs))


class Leg:
    ''' one leg of an if/else chain: cond tokens (None = bare else), the
        assignments it makes, nested ifs, cond_out assignments inside '''
    def __init__(self, cond):
        self.cond = cond
        self.assigns = []          # (lhs, rhs)
        self.nested = []           # nested if conditions (token lists), ANDed semantics assumed
        self.cond_out = []         # cond_out assignments inside this leg
        self.target = None         # next_state target name


def flatten_chain(stmt):
    legs = []
    while stmt is not None and stmt.kind == "if":
        legs.append((stmt.cond, stmt.then))
        stmt = stmt.orelse
    if stmt is not None:
        legs.append((None, stmt))
    return legs


def collect(stmt, leg):
    ''' gather assignments / nested ifs of a leg body into leg '''
    if stmt.kind == "block":
        for s in stmt.stmts:
            collect(s, leg)
    elif stmt.kind == "assign":
        leg.assigns.append((stmt.lhs, stmt.rhs))
        if stmt.lhs.startswith("cond_out"):
            leg.cond_out.append((stmt.lhs, stmt.rhs))
        if stmt.lhs == "next_state":
            leg.target = stmt.rhs
    elif stmt.kind == "if":
        for cond, body in flatten_chain(stmt):
            if cond is not None:
                leg.nested.append(cond)
            collect(body, leg)


class StateInfo:
    def __init__(self, name, index):
        self.name = name
        self.index = index
        self.trans_chains = []     # list of list[Leg] (chains that assign next_state / outputs)
        self.cond_chains = []      # chains that only assign cond_out
        self.plain = []            # top-level assignments (defaults for the state)
        self.plain_target = None   # an unconditional `next_state = X` at state level
        self.errors = []


def analyse_state(name, index, body):
    st = StateInfo(name, index)
    stmts = body.stmts if body.kind == "block" else [body]
    for s in stmts:
        if s.kind == "assign":
            st.plain.append((s.lhs, s.rhs))
            if s.lhs == "next_state":
                st.plain_target = s.rhs
        elif s.kind == "if":
            legs = []
            for cond, lbody in flatten_chain(s):
                leg = Leg(cond)
                collect(lbody, leg)
                legs.append(leg)
            only_cond = all(all(l.startswith("cond_out") for l, _ in leg.assigns) for leg in legs)
            (st.cond_chains if only_cond else st.trans_chains).append(legs)
        elif s.kind == "block":
            st.errors.append("nested begin/end at state level")
    return st


# ----------------------------------------------------------------------------
# Source-level facts
# ----------------------------------------------------------------------------
class Source:
    def __init__(self, path):
        self.path = path
        text = strip_comments(open(path).read())
        self.text = text
        self.module = (re.search(r"\bmodule\s+(\w+)", text) or [None, None])[1]
        # localparams (possibly several per statement)
        self.params = {}
        for m in re.finditer(r"\blocalparam\b([^;]*);", text):
            body = re.sub(r"^\s*(?:(?:integer|reg|wire|signed|unsigned)\s+)*(?:\[[^\]]*\]\s*)?", "", m.group(1))
            for part in re.split(r",(?![^\[]*\])", body):
                mm = re.match(r"\s*(\w+)\s*=\s*(.+?)\s*$", part, re.S)
                if mm:
                    v = vnum(mm.group(2))
                    if v is not None:
                        self.params[mm.group(1)] = v
        # input aliases: assign name = in_data[..]; wire name = in_data[..];
        self.inputs = {}           # name -> (hi, lo)
        for m in re.finditer(r"\b(?:assign|wire)\s+(?:\[[^\]]*\]\s*)?(\w+)\s*=\s*in_data\s*\[\s*(\d+)\s*(?::\s*(\d+))?\s*\]\s*;", text):
            hi = int(m.group(2))
            lo = int(m.group(3)) if m.group(3) else hi
            self.inputs[m.group(1)] = (hi, lo)
        # output aliases: assign out_data[n] = name; assign out_data[h:l] = name;
        self.outputs = {}          # name -> (hi, lo) of out_data
        for m in re.finditer(r"\bassign\s+out_data\s*\[\s*(\d+)\s*(?::\s*(\d+))?\s*\]\s*=\s*(\w+)\s*;", text):
            hi = int(m.group(1))
            lo = int(m.group(2)) if m.group(2) else hi
            self.outputs[m.group(3)] = (hi, lo)
        # the combinational always block: global statements + the case
        m = re.search(r"\balways\s*@\s*(?:\*|\(\s*\*\s*\))", text)
        if not m:
            raise SyntaxError("no `always @*` block in %s" % path)
        p = Parser(tokenize(text[m.end():]))
        block = p.parse_stmt()
        top = block.stmts if block.kind == "block" else [block]
        cases = [st for st in top if st.kind == "case"]
        if len(cases) != 1 or "curr_state" not in cases[0].sel:
            raise SyntaxError("expected one `case (curr_state)` in the always block of %s" % path)
        self.case = cases[0].items
        self.globals = [st for st in top if st.kind != "case"]
        self.global_cond_inputs = set()        # inputs read by cond_out logic outside the case
        self.global_errors = []
        for st in self.globals:
            if st.kind == "if":
                for cond, body in flatten_chain(st):
                    leg = Leg(cond)
                    collect(body, leg)
                    if cond is not None:
                        bits, unknown = self.cond_inputs(cond)
                        self.global_cond_inputs |= bits
                        for u in unknown:
                            self.global_errors.append("`%s` in a global condition is not a PRISM input alias" % u)
                    if any(not l.startswith("cond_out") for l, _ in leg.assigns):
                        self.global_errors.append("an if outside the case assigns %s: only cond_out may be conditional outside the states" %
                                                  ", ".join(l for l, _ in leg.assigns if not l.startswith("cond_out")))
        self.states = []
        idx = 0
        self.default = None
        for lab, st_body in self.case:
            if lab == "default":
                self.default = st_body
                continue
            self.states.append(analyse_state(lab, idx, st_body))
            idx += 1
        self.by_name = {s.name: s for s in self.states}

    # -- resolving names in conditions ------------------------------------
    def cond_inputs(self, tokens):
        ''' input bit numbers referenced by a condition; unknown names returned separately '''
        bits, unknown = set(), set()
        i = 0
        while i < len(tokens):
            tok = tokens[i]
            if re.match(r"^[A-Za-z_]\w*$", tok):
                idx = None
                if i + 3 < len(tokens) and tokens[i + 1] == "[" and tokens[i + 3] == "]":
                    idx = vnum(tokens[i + 2])
                    if idx is None:
                        idx = self.params.get(tokens[i + 2])
                if tok == "in_data":
                    if idx is None:
                        unknown.add("in_data (whole vector)")
                    else:
                        bits.add(idx)
                    i += 4 if idx is not None else 1
                    continue
                if tok in self.inputs:
                    hi, lo = self.inputs[tok]
                    if idx is not None:
                        bits.add(lo + idx)
                        i += 4
                        continue
                    bits.update(range(lo, hi + 1))
                elif tok in self.params:
                    pass                      # a constant
                else:
                    unknown.add(tok)
            i += 1
        return bits, unknown

    def output_bits(self, lhs):
        ''' out_data bit numbers of an assignment target (None for cond_out / next_state / other) '''
        if lhs.startswith("cond_out") or lhs == "next_state" or lhs in ("pinmux_reg", "ctrl_reg"):
            return None
        m = re.match(r"^(\w+)(?:\[(\d+)\])?$", lhs)
        if not m or m.group(1) not in self.outputs:
            return None
        hi, lo = self.outputs[m.group(1)]
        if m.group(2) is not None:
            return {lo + int(m.group(2))}
        return set(range(lo, hi + 1))


# ----------------------------------------------------------------------------
# Compiled words
# ----------------------------------------------------------------------------
class Table:
    def __init__(self, cfg_path, words):
        size, mux_size, mux_count, fields = parse_items(open(cfg_path).read())
        self.size, self.mux_size, self.mux_count = size, mux_size, mux_count
        cfg_text = open(cfg_path).read()
        m = re.search(r"unused\s*:\s*(\d+)", cfg_text)
        self.unused = int(m.group(1)) if m else 0
        self.fields = fields
        self.nwords = size // 32
        self.rows = []
        n = len(words) // self.nwords
        for si in range(n):
            b = (n - 1 - si) * self.nwords
            stew = 0
            for j in range(self.nwords):
                stew = (stew << 32) | words[b + j]
            self.rows.append(self.decode(stew))

    def decode(self, stew):
        def field(pos):
            return sum(((stew >> p) & 1) << i for i, p in enumerate(pos))
        row = {"mux": [], "jmp": [], "out": [], "cfg": [], "stew": stew}
        for typ, pos in self.fields:
            v = field(pos)
            if typ == "inc":
                row["inc"] = v
            elif typ == "mux":
                row["mux"] = [(v >> (self.mux_size * k)) & ((1 << self.mux_size) - 1) for k in range(self.mux_count)]
            else:
                row[typ].append(v)
        return row

    def empty(self, row):
        ''' the compiler's pattern for a state the chroma does not define '''
        return row["inc"] == 0 and row["jmp"] == [0, 0] and row["out"] == [0, 0, 0] and all(m == self.unused for m in row["mux"])


def load_words(py_path):
    ns = {}
    exec(open(py_path).read(), ns)
    name = os.path.basename(py_path)[:-3]
    return ns[name], ns.get(name + "_ctrlReg"), ns.get(name + "_pinmuxReg")


# ----------------------------------------------------------------------------
# Checks
# ----------------------------------------------------------------------------
class Report:
    def __init__(self):
        self.items = []

    def add(self, level, msg):
        self.items.append((level, msg))

    def error(self, msg): self.add("ERROR", msg)
    def warn(self, msg): self.add("WARN", msg)
    def info(self, msg): self.add("INFO", msg)

    @property
    def errors(self):
        return sum(1 for l, _ in self.items if l == "ERROR")


def check(src, table, ctrl, pinmux, rep, verbose=False):
    names = {s.index: s.name for s in src.states}
    idx_of = {s.name: s.index for s in src.states}
    nstates = len(src.states)

    # 0. how many rows each state takes: legs beyond the two trees spill into
    #    extra inc-chained rows (two legs per row), and every later state moves
    for s in src.states:
        s.legs_all = [l for ch in s.trans_chains for l in ch]
        if s.plain_target is not None:
            for leg in s.legs_all:
                if leg.target is None:
                    leg.target = s.plain_target
            if not s.legs_all:
                fake = Leg(None)
                fake.target = s.plain_target
                s.legs_all = [fake]
        s.cond_legs = [l for l in s.legs_all if l.cond is not None]
        s.bare = [l for l in s.legs_all if l.cond is None]
        s.else_is_tree = any(l.target is None or l.target not in src.by_name or src.by_name[l.target].index != s.index + 1 or not s.cond_legs for l in s.bare)
        s.nlegs = len(s.cond_legs) + (1 if s.else_is_tree else 0)
        s.spill = max(0, (s.nlegs - 2 + 1) // 2)
    row = 0
    row_of = {}
    for s in src.states:
        s.row = row
        row_of[s.index] = row
        row += 1 + s.spill
    row_names = {}
    for s in src.states:
        for k in range(1 + s.spill):
            row_names[s.row + k] = s.name if k == 0 else "%s(spill %d)" % (s.name, k)
    names = row_names
    idx_of = {s.name: s.row for s in src.states}
    total_rows = row

    # 1. case order (+ spills) vs localparam values
    for s in src.states:
        v = src.params.get(s.name)
        if v is None:
            rep.warn("%s: no localparam with this name (cannot check its code)" % s.name)
        elif v != s.row:
            why = " (case order)" if s.row == s.index else " (case order plus %d spilled row%s before it)" % (s.row - s.index, "" if s.row - s.index == 1 else "s")
            rep.error("%s: localparam = %d but the compiler put it in row %d%s; tests and firmware that use the localparam look at the wrong state" % (s.name, v, s.row, why))
    if src.default is None:
        rep.info("no `default:` arm in the case statement (an unwritten state's row falls to state 0 anyway)")
    for e in src.global_errors:
        rep.error(e)
    if total_rows > len(table.rows):
        rep.error("%d rows needed (%d states + spills) but the table has %d" % (total_rows, nstates, len(table.rows)))

    used_out_bits = set()
    used_in_bits = set()
    fifo_tx = bool(ctrl & (1 << 23)) if ctrl is not None else False

    def is_push(vec):
        # output 5 on the own FIFO (output 15 clear) in RX direction; with output 15 the
        # strobe goes to FIFO B, the TX FIFO by convention (the host fills it): a pop
        return bool(vec & (1 << 5)) and not (vec & (1 << 15)) and not fifo_tx
    edges = {}          # si -> list of (target, outvec, kind)  kind: 'tree0'/'tree1'/'inc'
    push_default = []

    for s in src.states:
        rows = [table.rows[r] for r in range(s.row, s.row + 1 + s.spill) if r < len(table.rows)]
        row = rows[0] if rows else None
        legs_all, cond_legs, bare = s.legs_all, s.cond_legs, s.bare
        if len(bare) > 1:
            rep.error("%s: more than one bare else" % s.name)
        if len(s.trans_chains) > 1:
            rep.warn("%s: %d separate if statements assign outputs / next_state; the compiler orders them as tree 0, tree 1 in source order (check the .lst)" % (s.name, len(s.trans_chains)))

        # 2/3. the unconditional leg: inc when it goes to the next declared state, else a tree
        inc_expected = False
        else_is_tree = False
        for leg in bare:
            if leg.target is None:
                rep.info("%s: a bare else that sets outputs but no next_state (compiles to a self-jump with those outputs)" % s.name)
                else_is_tree = True
            elif leg.target not in src.by_name:
                rep.error("%s: else -> %s is not a state of the case statement" % (s.name, leg.target))
            elif src.by_name[leg.target].index == s.index + 1 and cond_legs:
                inc_expected = True
                nxt = leg.target
                nxt_state = src.by_name.get(nxt)
                waits = nxt_state is not None and any(l.cond is not None for ch in nxt_state.trans_chains for l in ch) and \
                    not any(l.cond is None for ch in nxt_state.trans_chains for l in ch) and nxt_state.plain_target is None
                rep.info("%s: `else -> %s` is the inc (auto-loop) leg: %s returns to the loop's first state on no match%s" %
                         (s.name, nxt, nxt, " (so it does not wait there; use `else if (!...)` if it should)" if waits else ""))
            else:
                else_is_tree = True
        else_is_tree = s.else_is_tree
        nlegs = s.nlegs
        if nlegs > 2:
            rep.error("%s: %d transition legs (%d conditional%s) but a state has two trees (plus the stay, or inc to the next state). The compiler spills the rest into %d extra inc-chained row%s: "
                      "the state becomes a %d-clock polling loop (the extra legs are tested only every %d clocks, a bare else fires one clock late) and every later state's code moves up by %d. Split the state." %
                      (s.name, nlegs, len(cond_legs), " + an else to a state other than the next" if else_is_tree else "", s.spill, "" if s.spill == 1 else "s",
                       1 + s.spill, 1 + s.spill, s.spill))

        # 4. cond_out inside legs; nested ifs; unknown names; targets
        src_targets = set()
        src_inputs = set()
        for leg in legs_all:
            if leg.cond_out:
                rep.warn("%s: cond_out assigned inside a transition leg (%s): cond_out is a per-state LUT of the inputs, not per leg; the compiler lifts it to the state" %
                         (s.name, ", ".join(l for l, _ in leg.cond_out)))
            if leg.nested:
                rep.info("%s: nested if inside a leg (%d levels): its inputs are folded into the leg's condition; prefer flat `if (a && b)`" % (s.name, len(leg.nested)))
            if leg.cond is not None:
                bits, unknown = src.cond_inputs(leg.cond)
                for nc in leg.nested:
                    b2, u2 = src.cond_inputs(nc)
                    bits |= b2
                    unknown |= u2
                src_inputs |= bits
                for u in unknown:
                    rep.error("%s: `%s` in a condition is not a PRISM input alias (assign x = in_data[n]) or a constant" % (s.name, u))
            if leg.target is not None and leg.target not in src.by_name:
                rep.error("%s: next_state = %s is not a state of the case statement" % (s.name, leg.target))
            tgt = idx_of.get(leg.target, s.row) if leg.target is not None else s.row
            src_targets.add(tgt)
            for lhs, rhs in leg.assigns:
                ob = src.output_bits(lhs)
                if ob:
                    used_out_bits |= ob
        for chain in s.cond_chains:
            for leg in chain:
                if leg.cond is not None:
                    bits, unknown = src.cond_inputs(leg.cond)
                    src_inputs |= bits
                    for u in unknown:
                        rep.error("%s: `%s` in a cond_out condition is not a PRISM input alias" % (s.name, u))
                    if len(bits) > 2:
                        rep.error("%s: a cond_out condition reads %d inputs; a conditional output is a 2-input LUT" % (s.name, len(bits)))
        for lhs, rhs in s.plain:
            ob = src.output_bits(lhs)
            if ob:
                used_out_bits |= ob
        src_inputs |= src.global_cond_inputs
        used_in_bits |= src_inputs

        if len(src_inputs) > 6:
            rep.error("%s: %d distinct inputs tested; a state has six muxes" % (s.name, len(src_inputs)))

        # 5. cross-check with the compiled row
        if row is None:
            continue
        tbl_inputs = {m for r in rows for m in r["mux"] if m != table.unused}
        if table.unused in src_inputs:
            tbl_inputs.add(table.unused)
        if tbl_inputs != src_inputs:
            missing = sorted(src_inputs - tbl_inputs)
            extra = sorted(tbl_inputs - src_inputs)
            if missing:
                rep.error("%s: inputs %s are tested in the source but no mux selects them in the compiled row: a leg or condition was dropped" % (s.name, missing))
            if extra:
                rep.warn("%s: the compiled row selects inputs %s that the source does not test" % (s.name, extra))
        tree_targets = set()
        own_rows = set(range(s.row, s.row + 1 + s.spill))
        for k, r in enumerate(rows):
            for t in (0, 1):
                if r["cfg"][t] != 0 and r["jmp"][t] not in own_rows:
                    tree_targets.add(r["jmp"][t])
            if r["inc"] and s.row + k + 1 not in own_rows:
                tree_targets.add(s.row + k + 1)
        # a self-jump leg with no outputs and no cond is indistinguishable; compare only real targets
        want = set(src_targets)
        if inc_expected:
            want.add(s.row + 1 + s.spill)
        if not inc_expected and row["inc"] and not s.spill:
            rep.warn("%s: compiled with inc (auto-loop) but the source has no `else -> next state`" % s.name)
        if inc_expected and not row["inc"]:
            rep.info("%s: the else to the next state compiled as a tree, not inc (fine)" % s.name)
        missing_t = want - tree_targets - own_rows
        if missing_t:
            rep.error("%s: jumps to %s in the source are not in the compiled row (dropped leg)" % (s.name, sorted(str(names.get(t, t)) for t in missing_t)))
        extra_t = tree_targets - want
        if extra_t:
            rep.warn("%s: compiled row jumps to %s, not in the source" % (s.name, sorted(str(names.get(t, t)) for t in extra_t)))

        # edges for reachability / FIFO spacing
        for k, r in enumerate(rows):
            ri = s.row + k
            edges[ri] = []
            for t in (0, 1):
                if r["cfg"][t] != 0:
                    edges[ri].append((r["jmp"][t], r["out"][t], "tree%d" % t))
            if r["inc"]:
                edges[ri].append((ri + 1, r["out"][2], "inc"))
            if is_push(r["out"][2]) and not r["inc"]:       # an inc state never stays: its default word drives one clock
                push_default.append(ri)
            for v in r["out"]:
                used_out_bits |= {b for b in range(21) if v & (1 << b)}
            if verbose:
                rep.info("%s (row %d): mux %s inc %d jmp %s out %s lut %s" %
                         (names[ri], ri, r["mux"], r["inc"], r["jmp"], ["%06x" % v for v in r["out"]], ["%02x" % v for v in r["cfg"]]))

    # 6. reachability from state 0
    seen, todo = {0}, [0]
    while todo:
        si = todo.pop()
        for tgt, _, _ in edges.get(si, []):
            if tgt not in seen:
                seen.add(tgt)
                todo.append(tgt)
    for s in src.states:
        if s.row not in seen:
            rep.warn("%s (row %d) is unreachable from state 0 (only the debugger's new_si can enter it)" % (s.name, s.row))
    for si in seen:
        if si >= total_rows:
            rep.error("row %d is a jump target but the source defines no such state (the compiler's padding row falls to state 0)" % si)

    # 7. FIFO push spacing (two pushes of different values must be 3 clocks apart)
    for si in push_default:
        rep.warn("%s: OUT_FIFO_WR_RD in the default outputs of an RX-direction FIFO pushes comm on every clock spent in the state" % names[si])
    if True:
        pushes = is_push
        for si, legs in edges.items():
            for tgt, vec, kind in legs:
                if not pushes(vec):
                    continue
                # one clock later: in tgt; its default or an exiting leg may push
                if tgt in push_default:
                    rep.warn("%s -> %s pushes, and %s pushes in its default outputs: 1 clock apart" % (names[si], names.get(tgt, tgt), names.get(tgt, tgt)))
                for t2, v2, k2 in edges.get(tgt, []):
                    if pushes(v2) and tgt != si:
                        rep.warn("%s -> %s pushes and the %s leg out of %s pushes: can be 1 clock apart (FIFO rows need 3)" % (names[si], names.get(tgt, tgt), k2, names.get(tgt, tgt)))
                    elif tgt != si:
                        for t3, v3, k3 in edges.get(t2, []):
                            if pushes(v3) and t2 not in (si, tgt):
                                rep.info("%s -> %s -> %s -> %s: pushes can be 2 clocks apart if %s and %s exit at once (FIFO rows need 3)" %
                                         (names[si], names.get(tgt, tgt), names.get(t2, t2), names.get(t3, t3), names.get(tgt, tgt), names.get(t2, t2)))

    # 8. CFG0 vs outputs used
    if ctrl is not None:
        def bit(n): return (ctrl >> n) & 1
        if 4 in used_out_bits and not bit(13):
            rep.warn("OUT_LATCH is used but CFG0[13] latch_en = 0")
        if 8 in used_out_bits and not bit(8):
            rep.warn("OUT_SHIFT is used but CFG0[8] shift_en = 0")
        crc_mode = (ctrl >> 20) & 3
        if ({12, 13, 17} & used_out_bits) and crc_mode == 0:
            rep.info("CRC outputs used with crc_mode = 0: counter mode (CFG3[10]) must be set by the host, or this is intended")
        if 11 in used_out_bits and bit(12) and 3 in used_out_bits:
            rep.info("count3_en: pin_out[3] is count3's second command bit, not a pin, in this chroma")
        if 11 in used_out_bits and not bit(12):
            rep.info("OUT_COUNT3 alone (count3_en = 0): count3 only counts up (no clear / limit load)")
        if ({18, 20} & used_out_bits) and 16 in used_out_bits and not bit(30) and not bit(3):
            rep.info("OUT_K_SEL with OUT_COMM_LOAD but comm_load_k = 0: the constant table (CONST_TAB) or multi-bit width is what the host must enable")
        if 15 in used_out_bits:
            rep.info("output 15 used: FIFO B select when unfractured (shard 0), semaphore clear when fractured")
        if 19 in used_out_bits and not bit(29):
            rep.info("output 19 used: semaphore set towards the other shard (fractured); flag2 only with CFG0[29]")
        if 5 in used_out_bits:
            rep.info("FIFO direction: %s" % ("TX (output 5 pops into comm)" if bit(23) else "RX (output 5 pushes comm)"))
        if bit(10) and 8 in used_out_bits:
            rep.info("shift_wide: OUT_SHIFT shifts count1, not comm")

    return used_in_bits, used_out_bits


def summary(src, table, ctrl, pinmux, used_in, used_out, out):
    n = len(src.states)
    out.append("  states: %d (%s)" % (n, "fits one shard" if n <= 16 else "needs the unfractured machine (32 states)" if n <= 32 else "TOO MANY"))
    out.append("  inputs: " + ", ".join("%d=%s" % (b, src_name(src, b)) for b in sorted(used_in)))
    out.append("  outputs: " + ", ".join("%d=%s" % (b, OUTPUT_NAMES[b]) for b in sorted(used_out)))
    if ctrl is not None:
        flags = [name for b, name in CFG0_FLAGS if (ctrl >> b) & 1]
        flags.insert(0, "shift_in_sel=%d" % (ctrl & 3))
        flags.append("in_sync=%s" % ["2flop", "1flop", "raw", "?"][(ctrl >> 18) & 3])
        cm = (ctrl >> 20) & 3
        if cm:
            flags.append("crc=%s" % ["", "CRC8", "CRC16", "CRC32"][cm])
        out.append("  ctrl_reg 0x%08x: %s" % (ctrl, " ".join(flags)))
    if pinmux is not None:
        codes = {0: "pin_out[0]", 1: "pin_out[1]", 2: "pin_out[2]", 3: "pin_out[3]", 4: "cond_out[0]", 5: "cond_out[1]", 6: "shift/lane", 7: None}
        pins = []
        for k in range(1, 8):
            c = (pinmux >> (3 * (k - 1))) & 7
            if codes[c]:
                pins.append("uo_out[%d]=%s" % (k, codes[c]))
        c0 = (pinmux >> 21) & 7
        if codes.get(c0) and c0 != 0:
            pins.append("uo_out[0]=%s" % codes[c0])
        out.append("  pinmux_reg 0x%06x: %s" % (pinmux, ", ".join(pins) if pins else "no uo_out pins driven"))


def src_name(src, bit):
    for name, (hi, lo) in src.inputs.items():
        if lo <= bit <= hi:
            return name if hi == lo else "%s[%d]" % (name, bit - lo)
    return INPUT_NAMES.get(bit, "?")


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("sources", nargs="*", help="chroma_<name>.v files")
    ap.add_argument("--all", action="store_true", help="every chroma_*.v in this directory")
    ap.add_argument("--cfg", default=os.path.join(HERE, "tinyqv32.cfg"))
    ap.add_argument("--words", help="the compiled .py (default output/<name>.py next to the source)")
    ap.add_argument("-q", "--quiet", action="store_true", help="findings only, no summary")
    ap.add_argument("-v", "--verbose", action="store_true", help="per-state decoded rows")
    ap.add_argument("--no-info", action="store_true", help="hide INFO findings")
    args = ap.parse_args()
    sources = list(args.sources)
    if args.all:
        sources += sorted(glob.glob(os.path.join(HERE, "chroma_*.v")))
    if not sources:
        ap.error("give a chroma source or --all")
    total_errors = 0
    for path in sources:
        name = os.path.basename(path)[:-2]
        words_path = args.words or os.path.join(os.path.dirname(os.path.abspath(path)), "output", name + ".py")
        print("== %s" % name)
        try:
            src = Source(path)
        except SyntaxError as e:
            print("  ERROR cannot parse the source: %s" % e)
            total_errors += 1
            continue
        if not os.path.exists(words_path):
            print("  ERROR no compiled words at %s (make -C chromas %s.lst)" % (words_path, name))
            total_errors += 1
            continue
        words, ctrl, pinmux = load_words(words_path)
        table = Table(args.cfg, words)
        rep = Report()
        used_in, used_out = check(src, table, ctrl, pinmux, rep, verbose=args.verbose)
        lines = []
        if not args.quiet:
            summary(src, table, ctrl, pinmux, used_in, used_out, lines)
        for level, msg in rep.items:
            if level == "INFO" and args.no_info:
                continue
            lines.append("  %-5s %s" % (level, msg))
        print("\n".join(lines))
        total_errors += rep.errors
    sys.exit(1 if total_errors else 0)


if __name__ == "__main__":
    main()
