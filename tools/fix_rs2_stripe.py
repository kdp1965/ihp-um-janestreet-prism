# Widen one power stripe in a routed ODB to the grid's stripe width
#   openroad -python -exit fix_rs2_stripe.py in.odb out.odb out.def NET X_UM NEW_X0_UM NEW_X1_UM
#
# runs/rs2 (2026-12-24): pdngen's channel repair beside the right-edge SRAM
# stack is a half-width (1.05 um) VGND stripe at x = 1719.84 um, the only
# feed of the VGND rail stubs in the 8.68 um strip between the SRAMs' keep-out
# and the core edge (54 via stacks of pdngen's plus 40 of the stripe step's).
# Magic's abstract exports it as a VGND PORT rect and the Tiny Tapeout pin
# check rejects a power port narrower than 2.1 um.  Removing it disconnects
# the strip's rails (PSM-0069), so the stripe is widened instead: its one
# Metal4 box is replaced by [NEW_X0, NEW_X1] over the same y range; every via
# stack stays where it is (their Metal4 enclosures lie inside the new box).
# No signal metal routes on Metal4 east of the SRAMs (checked on the DEF).
import sys
import odb

in_db, out_db, out_def, net_name = sys.argv[1:5]
x_um, nx0_um, nx1_um = map(float, sys.argv[5:8])

db = odb.dbDatabase.create()
odb.read_db(db, in_db)
block = db.getChip().getBlock()
dbu = block.getDbUnitsPerMicron()
x = int(round(x_um * dbu))
tol = int(0.6 * dbu)
net = block.findNet(net_name)
m4 = db.getTech().findLayer("Metal4")

targets = []
for sw in net.getSWires():
    for b in sw.getWires():
        if b.getTechLayer() is not None and b.getTechLayer().getName() == "Metal4" \
                and abs((b.xMin() + b.xMax()) // 2 - x) <= tol and (b.yMax() - b.yMin()) > (b.xMax() - b.xMin()):
            targets.append((sw, b))
assert len(targets) == 1, f"expected one Metal4 stripe box at x = {x_um}, found {len(targets)}"
sw, b = targets[0]
y0, y1 = b.yMin(), b.yMax()
print(f"[INFO] {net_name} stripe ({b.xMin()/dbu:.3f}, {y0/dbu:.3f}) - ({b.xMax()/dbu:.3f}, {y1/dbu:.3f}), "
      f"width {(b.xMax()-b.xMin())/dbu:.3f} um")
nx0, nx1 = int(round(nx0_um * dbu)), int(round(nx1_um * dbu))
assert nx0 <= b.xMin() and nx1 >= b.xMax(), "the new box must contain the old one (the via enclosures)"
odb.dbSBox.destroy(b)
nb = odb.dbSBox_create(sw, m4, nx0, y0, nx1, y1, "STRIPE")
print(f"[INFO] replaced by ({nx0/dbu:.3f}, {y0/dbu:.3f}) - ({nx1/dbu:.3f}, {y1/dbu:.3f}), width {(nx1-nx0)/dbu:.3f} um")

# The block pin's box at that x (the stripe step gives every full-height
# stripe one): Magic's abstract takes the PORT geometry from the DEF PINS
# section, so the pin box has to grow with the stripe (the first try of this
# fix widened only the stripe and the LEF still showed 1.05 um).
npins = 0
for bterm in net.getBTerms():
    for bpin in bterm.getBPins():
        for pb in list(bpin.getBoxes()):
            if pb.getTechLayer() is not None and pb.getTechLayer().getName() == "Metal4" \
                    and abs((pb.xMin() + pb.xMax()) // 2 - x) <= tol and (pb.yMax() - pb.yMin()) > (pb.xMax() - pb.xMin()):
                py0, py1 = pb.yMin(), pb.yMax()
                print(f"[INFO] pin box ({pb.xMin()/dbu:.3f}, {py0/dbu:.3f}) - ({pb.xMax()/dbu:.3f}, {py1/dbu:.3f}) -> "
                      f"({nx0/dbu:.3f}, {py0/dbu:.3f}) - ({nx1/dbu:.3f}, {py1/dbu:.3f})")
                odb.dbBox_destroy(pb)
                odb.dbBox_create(bpin, m4, nx0, py0, nx1, py1)
                npins += 1
assert npins == 1, f"expected one Metal4 pin box at x = {x_um}, found {npins}"

# the nearest other full-height power stripe boxes on Metal4, for the spacing record
near = []
for nn in (net_name, "VPWR" if net_name == "VGND" else "VGND"):
    n2 = block.findNet(nn)
    for sw2 in n2.getSWires():
        for b2 in sw2.getWires():
            if b2.getTechLayer() is not None and b2.getTechLayer().getName() == "Metal4" and b2 is not nb \
                    and (b2.yMax() - b2.yMin()) > 100 * dbu and abs((b2.xMin() + b2.xMax()) // 2 - x) < 10 * dbu:
                near.append((nn, b2.xMin(), b2.xMax()))
for nn, a0, a1 in near:
    if a0 == nx0 and a1 == nx1:
        continue
    gap = (nx0 - a1) / dbu if a1 <= nx0 else (a0 - nx1) / dbu
    print(f"[INFO] neighbour {nn} stripe {a0/dbu:.3f}-{a1/dbu:.3f}: gap {gap:.3f} um (Mn.e wide-metal space 0.24)")
print(f"[INFO] core right edge {block.getCoreArea().xMax()/dbu:.3f}, die {block.getDieArea().xMax()/dbu:.3f} um")

odb.write_db(db, out_db)
odb.write_def(block, out_def)
print(f"[INFO] wrote {out_db} and {out_def}")
