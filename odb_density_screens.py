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
Placement density screens: explicit rectangles where the placer may fill
only part of the sites (a DEF PARTIAL placement blockage), before global
placement.  The 2026Q4 global placer packs the routing channel beside the
SRAM stack 10-15 points denser than the February 2026 one did, and the
detailed router then stalls at the channel's mouth; a screen thins the
logic there the way the older placer happened to.

OpenROAD's dbBlockage max density is a PERCENTAGE (gpl blocks
(100 - maxDensity) % of the sites in the box; dpl ignores it unless the
blockage is also soft).  --screen "x1 y1 x2 y2 percent" in um, repeatable.
"""

import click
import odb

from reader import click_odb


@click.command()
@click.option("--screen", multiple=True, help="'x1 y1 x2 y2 max_density_percent' (um); repeatable")
@click_odb
def main(reader, screen):
    block = reader.block
    u = block.getDbUnitsPerMicron()
    core = block.getCoreArea()
    for s in screen:
        x1, y1, x2, y2, pct = (float(v) for v in s.split())
        kx0, ky0 = max(core.xMin(), int(x1 * u)), max(core.yMin(), int(y1 * u))
        kx1, ky1 = min(core.xMax(), int(x2 * u)), min(core.yMax(), int(y2 * u))
        blk = odb.dbBlockage.create(block, kx0, ky0, kx1, ky1)
        if pct > 0:
            blk.setMaxDensity(pct)   # percent: PARTIAL blockage, the placer fills at most pct % of the sites
        print(f"density screen x {kx0 / u:.2f}-{kx1 / u:.2f}  y {ky0 / u:.2f}-{ky1 / u:.2f}  max density {pct:.0f} %"
              + (" (hard)" if pct <= 0 else ""))


if __name__ == "__main__":
    main()
