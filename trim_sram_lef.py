#!/usr/bin/env python3
"""Write a copy of an IHP SRAM macro LEF whose obstructions no longer stand in
for the gaps between the segments of its power pin columns.

The IHP SRAM LEFs (RM_IHPSG13_1P_*) carry, on the layer of their power columns
(Metal4), an OBS band between the VDD! and VDDARRAY! segments of every bit-cell
array column (y 39.085-45.205 on the 256x16 to 512x32 macros).  The macro GDS
has no Metal4 in that band at the columns: the obstruction only stands in for
the gap between the two pins.  A tile power stripe that feeds both segments
runs straight through it, and OpenROAD's IR-drop analysis from 26Q4 (LibreLane
3.1.0.dev6 and later) checks the power shapes against every master obstruction
minus the master's pins, so it reports each such stripe as a short (PSM-0043
"Shorted shape on net VPWR to instance ...", then PSM-0069 and the step fails).

This module cuts, out of each obstruction rectangle on the given layer, the
x range of every power pin column that has a pin segment ending at or below
the rectangle and another starting at or above it (the rectangle fills the
gap of that column).  Nothing else changes: the PIN sections, every other
layer and the file's formatting are kept, so the abstract still places the
power pins exactly where the GDS has them.

    python3 trim_sram_lef.py in.lef out.lef [--layer Metal4]

trim(text, layer) -> (new_text, report) is what the LibreLane flow uses.
"""
import re
import sys

_RECT = re.compile(r"^(\s*RECT\s+)(\S+)\s+(\S+)\s+(\S+)\s+(\S+)(\s*;.*)$")


def _rects(section, layer):
    """(x1, y1, x2, y2) of the RECTs under LAYER <layer> in a LEF section."""
    out = []
    current = None
    for line in section.splitlines():
        t = line.split()
        if not t:
            continue
        if t[0] == "LAYER":
            current = t[1].rstrip(";")
        elif t[0] == "RECT" and current == layer:
            out.append(tuple(float(v) for v in t[1:5]))
    return out


def trim(text, layer="Metal4", tol=0.005):
    """Return (new LEF text, report lines).  No change -> the same text."""
    macro = re.search(r"^\s*MACRO\s+(\S+)", text, re.M)
    name = macro.group(1) if macro else "?"

    # power / ground pin rectangles on the layer, as (x1, y1, x2, y2)
    pins = []
    for m in re.finditer(r"^\s*PIN\s+(\S+)\s*\n(.*?)^\s*END\s+\1\s*$", text, re.S | re.M):
        body = m.group(2)
        if not re.search(r"^\s*USE\s+(POWER|GROUND)\s*;", body, re.M):
            continue
        pins.extend(_rects(body, layer))

    obs = re.search(r"^(\s*OBS\s*\n)(.*?)(^\s*END\s*$)", text, re.S | re.M)
    if not obs or not pins:
        return text, [f"{name}: no OBS section or no power pins on {layer}; left unchanged"]

    report = []
    out = []
    current = None
    cut_rects = 0
    for line in obs.group(2).splitlines(keepends=True):
        t = line.split()
        if t and t[0] == "LAYER":
            current = t[1].rstrip(";")
        m = _RECT.match(line.rstrip("\n")) if (t and t[0] == "RECT" and current == layer) else None
        if not m:
            out.append(line)
            continue
        lead, sx1, sy1, sx2, sy2, tail = m.groups()
        x1, y1, x2, y2 = (float(v) for v in (sx1, sy1, sx2, sy2))
        # columns whose gap this rectangle fills: a pin segment below and one above
        below = [p for p in pins if p[3] <= y1 + tol and p[0] < x2 - tol and p[2] > x1 + tol]
        above = [p for p in pins if p[1] >= y2 - tol and p[0] < x2 - tol and p[2] > x1 + tol]
        cuts = []
        for b in below:
            for a in above:
                if abs(a[0] - b[0]) <= tol and abs(a[2] - b[2]) <= tol:
                    cuts.append((max(b[0], x1), min(b[2], x2), b, a))
        if not cuts:
            out.append(line)
            continue
        cuts.sort()
        pieces = []
        x = x1
        for (c1, c2, b, a) in cuts:
            if c1 > x + tol:
                pieces.append((x, c1))
            x = max(x, c2)
        if x < x2 - tol:
            pieces.append((x, x2))
        nl = "\n" if line.endswith("\n") else ""
        for (p1, p2) in pieces:
            # reuse the original strings where a coordinate is unchanged, the
            # pin's own strings where it was cut, so the file keeps its spelling
            a1 = sx1 if abs(p1 - x1) <= tol else _fmt(p1)
            a2 = sx2 if abs(p2 - x2) <= tol else _fmt(p2)
            out.append(f"{lead}{a1} {sy1} {a2} {sy2}{tail}{nl}")
        cut_rects += 1
        report.append(
            f"{layer} OBS {sx1} {sy1} {sx2} {sy2}: cut at "
            + ", ".join(f"{_fmt(c1)}..{_fmt(c2)}" for (c1, c2, _, _) in cuts)
            + (f" -> {len(pieces)} piece(s)" if pieces else " -> removed")
        )
    if not cut_rects:
        return text, [f"{name}: no {layer} obstruction fills a power column gap; left unchanged"]
    report.insert(0, f"{name}: {cut_rects} {layer} obstruction rectangle(s) cut around power column gaps")
    new = text[: obs.start(2)] + "".join(out) + text[obs.end(2):]
    return new, report


def _fmt(v):
    s = f"{v:.3f}".rstrip("0").rstrip(".")
    return s if s else "0"


def main(argv):
    args = [a for a in argv if not a.startswith("--")]
    layer = "Metal4"
    for a in argv:
        if a.startswith("--layer="):
            layer = a.split("=", 1)[1]
    if len(args) != 2:
        sys.exit(__doc__)
    text = open(args[0]).read()
    new, report = trim(text, layer)
    open(args[1], "w").write(new)
    print("\n".join(report))


if __name__ == "__main__":
    main(sys.argv[1:])
