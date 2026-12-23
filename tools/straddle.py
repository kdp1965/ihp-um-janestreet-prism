# nets whose global-routing guides pass through the SRAM routing obstructions (a full
# Metal2-4 wall): the detailed router can never legalise them
import sys, odb
db = odb.dbDatabase.create(); odb.read_db(db, sys.argv[1]); blk = db.getChip().getBlock(); u = blk.getDbUnitsPerMicron()
walls = [(3.36, 3.78, 420.0, 192.5), (3.36, 342.8, 420.0, 531.54)]
# the SRAM walls of this tag's config when it has them (the full-width Metal4 obstructions at x 3.36-420)
try:
    import json, os
    cfg = json.load(open(os.path.join("src", "config_merged_%s.json" % sys.argv[2])))
    w = []
    for o in cfg.get("ROUTING_OBSTRUCTIONS", []):
        if isinstance(o, str) and o.startswith("Metal4 3.36 "):
            w.append(tuple(float(v) for v in o.split()[1:]))
    if w:
        walls = w
except Exception as e:
    print("straddle: using the default walls (%s)" % e)
M = 8.0   # ignore guides that only touch the wall's edge gcell
bad = {}
for n in blk.getNets():
    if n.isSpecial(): continue
    for g in n.getGuides():
        if g.getLayer().getName() not in ("Metal2", "Metal3", "Metal4"): continue
        b = g.getBox(); x0, y0, x1, y1 = b.xMin()/u, b.yMin()/u, b.xMax()/u, b.yMax()/u
        for wx0, wy0, wx1, wy1 in walls:
            ix0, iy0, ix1, iy1 = max(x0, wx0 + M), max(y0, wy0 + M), min(x1, wx1 - M), min(y1, wy1 - M)
            if ix1 > ix0 and iy1 > iy0 and (iy1 - iy0) > 40:
                bad.setdefault(n.getName(), []).append((g.getLayer().getName(), round(x0), round(y0), round(x1), round(y1)))
print("%s: %d nets with guides crossing an SRAM wall" % (sys.argv[2], len(bad)))
for k, v in sorted(bad.items())[:12]: print("   ", k[:48], v[:3])
