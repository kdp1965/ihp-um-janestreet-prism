# Copyright 2026 Ken Pettit
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#      http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.
"""
Repair the global-routing guides for OpenROAD v26.4's detailed router.

The router turns each net's guides into per-track gcell intervals.  Two parallel
guides on ADJACENT tracks of one layer (a box two gcells wide on a vertical
layer, say) only connect through a guide on a neighbouring layer that crosses
both tracks; the router adds such a bridge itself when none exists
(GuideProcessor::addTouchingGuidesBridges), BUT it accepts a Metal1 interval as
that bridge, and Metal1 is its via-access layer whose gcells never link
sideways (constructAdjList).  Typical case: two pins of one net in horizontally
adjacent gcells, each with its Metal1 access guide; the merged Metal1 interval
looks like a bridge between the two Metal2 columns, nothing real joins them,
and detailed routing dies with DRT-0218 "Guide is not connected to design".

This step adds the bridge the router should have added: a box on the
neighbouring routing layer over the two tracks' overlap wherever an adjacent-
track overlap on a routing layer has no crossing guide on a neighbouring
ROUTING layer (Metal1 does not count).  A few hundred one-gcell boxes on a
30k-net design; the router may use them or not.
"""

from collections import defaultdict

import click
import odb

from reader import click_odb


def merged(ivs):
    ivs = sorted(ivs)
    out = []
    for b, e in ivs:
        if out and b <= out[-1][1] + 1:
            out[-1] = (out[-1][0], max(out[-1][1], e))
        else:
            out.append((b, e))
    return out


@click.command()
@click.option("--min-layer", default="Metal2", help="lowest signal routing layer (RT_MIN_LAYER)")
@click.option("--max-layer", default="Metal4", help="highest signal routing layer (RT_MAX_LAYER)")
@click_odb
def main(reader, min_layer, max_layer):
    block = reader.block
    tech = reader.db.getTech()
    grid = block.getGCellGrid()
    gx = grid.getGridX() if grid else []
    gy = grid.getGridY() if grid else []
    if len(gx) < 2 or len(gy) < 2:
        raise click.ClickException("no gcell grid in the database: run global routing first")
    GX, GY = gx[1] - gx[0], gy[1] - gy[0]
    OX, OY = gx[0], gy[0]
    layers = [L for L in tech.getLayers() if L.getRoutingLevel() >= 1]
    layers.sort(key=lambda L: L.getRoutingLevel())
    names = [L.getName() for L in layers]
    horiz = [L.getDirection() == "HORIZONTAL" for L in layers]
    lo_i, hi_i = names.index(min_layer), names.index(max_layer)
    n_nets = n_fixed = n_boxes = 0
    for net in block.getNets():
        guides = net.getGuides()
        if net.isSpecial() or not guides:
            continue
        n_nets += 1
        intv = [defaultdict(list) for _ in layers]
        for g in guides:
            L = names.index(g.getLayer().getName())
            b = g.getBox()
            x1, y1 = (b.xMin() - OX) // GX, (b.yMin() - OY) // GY
            x2, y2 = (b.xMax() - 1 - OX) // GX, (b.yMax() - 1 - OY) // GY
            if horiz[L]:
                for t in range(y1, y2 + 1):
                    intv[L][t].append((x1, x2))
            else:
                for t in range(x1, x2 + 1):
                    intv[L][t].append((y1, y2))
        for L in range(len(layers)):
            for t in list(intv[L]):
                intv[L][t] = merged(intv[L][t])

        def has_bridge(BL, lo, hi, t1, t2):
            return any(lo <= t <= hi and any(b <= t1 <= e and b <= t2 <= e for b, e in ivs)
                       for t, ivs in intv[BL].items())

        add = []
        for L in range(lo_i, hi_i + 1):
            for t in sorted(intv[L]):
                if t + 1 not in intv[L]:
                    continue
                for b1, e1 in intv[L][t]:
                    for b2, e2 in intv[L][t + 1]:
                        lo, hi = max(b1, b2), min(e1, e2)
                        if lo > hi:
                            continue
                        if any(lo_i <= BL <= hi_i and has_bridge(BL, lo, hi, t, t + 1) for BL in (L - 1, L + 1)):
                            continue
                        cands = [BL for BL in (L + 1, L - 1) if lo_i <= BL <= hi_i]
                        if cands:
                            add.append((L, cands[0], t, lo, hi))
        if not add:
            continue
        n_fixed += 1
        for L, BL, t, lo, hi in add:
            if horiz[L]:
                box = odb.Rect(OX + lo * GX, OY + t * GY, OX + (hi + 1) * GX, OY + (t + 2) * GY)
            else:
                box = odb.Rect(OX + t * GX, OY + lo * GY, OX + (t + 2) * GX, OY + (hi + 1) * GY)
            odb.dbGuide.create(net, layers[BL], layers[BL], box, False)
            n_boxes += 1
    print(f"guide repair: {n_nets} nets with guides, {n_fixed} given {n_boxes} bridge boxes")


if __name__ == "__main__":
    main()
