"""guide_repair.py IN.guide OUT.guide: repair a global-routing guide file for OpenROAD v26.4's detailed router.

The router turns each net's guides into per-track gcell intervals.  Two parallel guides on ADJACENT tracks of one layer
(a box two gcells wide on a vertical layer, say) only connect through a guide on a neighbouring layer that crosses both
tracks; the router adds such a bridge itself when none exists (GuideProcessor::addTouchingGuidesBridges), BUT it
accepts a Metal1 interval as that bridge, and Metal1 is its via-access layer whose gcells never link sideways.  Typical
case: two pins of one net in horizontally adjacent gcells, each with its Metal1 access guide; the two Metal1 guides
merge into one interval that looks like a bridge between the two Metal2 columns, nothing real joins the columns, and
detailed routing dies with DRT-0218 "Guide is not connected to design".  This script adds the bridge the router should
have added: a Metal3 box over the two columns' overlap wherever a Metal2 adjacent-track overlap has no crossing guide
on Metal3 (and, symmetrically, a box on the neighbouring layer for every other adjacent-track overlap that lacks one).
Pure geometry on the guide file; install the result with tools/replace_guides.tcl."""
import sys
from collections import defaultdict
G = 7200
LAYERS = ["Metal1", "Metal2", "Metal3", "Metal4", "TopMetal1"]; HORIZ = [True, False, True, False, True]; VIA_ACCESS = 0
ROUTE_MIN, ROUTE_MAX = 1, 3   # Metal2 .. Metal4: the signal routing range (RT_MIN_LAYER / RT_MAX_LAYER)
src, dst = sys.argv[1], sys.argv[2]
lines = open(src).read().split("\n"); out = []; n_nets = n_fixed = n_boxes = 0; i = 0
def merged(lst):
    lst = sorted(lst); res = []
    for b, e in lst:
        if res and b <= res[-1][1] + 1: res[-1] = (res[-1][0], max(res[-1][1], e))
        else: res.append((b, e))
    return res
while i < len(lines):
    name = lines[i]
    if i + 1 >= len(lines) or lines[i + 1] != "(":
        out.append(name); i += 1; continue
    j = i + 2; boxes = []
    while lines[j] != ")":
        p = lines[j].split(); boxes.append((int(p[0]), int(p[1]), int(p[2]), int(p[3]), p[4])); j += 1
    n_nets += 1
    intv = [defaultdict(list) for _ in LAYERS]
    for x1, y1, x2, y2, Ln in boxes:
        if Ln not in LAYERS: continue
        L = LAYERS.index(Ln); gx1, gy1, gx2, gy2 = x1 // G, y1 // G, (x2 - 1) // G, (y2 - 1) // G
        if HORIZ[L]:
            for t in range(gy1, gy2 + 1): intv[L][t].append((gx1, gx2))
        else:
            for t in range(gx1, gx2 + 1): intv[L][t].append((gy1, gy2))
    for L in range(len(LAYERS)):
        for t in list(intv[L]): intv[L][t] = merged(intv[L][t])
    def has_bridge(BL, lo, hi, t1, t2):
        if BL < 0 or BL >= len(LAYERS): return False
        return any(lo <= t <= hi and any(b <= t1 <= e and b <= t2 <= e for b, e in ivs) for t, ivs in intv[BL].items())
    add = []
    for L in range(ROUTE_MIN, ROUTE_MAX + 1):   # only routing layers need (or can take) bridges
        tracks = sorted(intv[L])
        for t in tracks:
            if t + 1 not in intv[L]: continue
            for b1, e1 in intv[L][t]:
                for b2, e2 in intv[L][t + 1]:
                    lo, hi = max(b1, b2), min(e1, e2)
                    if lo > hi: continue
                    real = [BL for BL in (L - 1, L + 1) if BL > VIA_ACCESS and has_bridge(BL, lo, hi, t, t + 1)]
                    if real: continue
                    cands = [BL for BL in (L + 1, L - 1) if ROUTE_MIN <= BL <= ROUTE_MAX]   # the bridge must be routable
                    if not cands: continue
                    add.append((L, cands[0], t, lo, hi))
    if add:
        n_fixed += 1
        for L, BL, t, lo, hi in add:
            n_boxes += 1
            if HORIZ[L]: boxes.append((lo * G, t * G, (hi + 1) * G, (t + 2) * G, LAYERS[BL]))
            else: boxes.append((t * G, lo * G, (t + 2) * G, (hi + 1) * G, LAYERS[BL]))
    out.append(name); out.append("(")
    for x1, y1, x2, y2, Ln in boxes: out.append(f"{x1} {y1} {x2} {y2} {Ln}")
    out.append(")")
    i = j + 1
open(dst, "w").write("\n".join(out))
print(f"{src}: {n_nets} nets, {n_fixed} given bridges ({n_boxes} boxes) -> {dst}")
