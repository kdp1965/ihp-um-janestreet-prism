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
Removes the density screens (odb_density_screens.py) after global placement
and before detailed placement: the detailed placer treats every placement
blockage as hard (it ignores the max density), which would empty the screened
area and pile the logic up around it.  Only blockages whose box matches a
--screen rectangle are removed; the mouth keep-outs stay.
"""

import click
import odb

from reader import click_odb


@click.command()
@click.option("--screen", multiple=True, help="'x1 y1 x2 y2 pct' as given to odb_density_screens.py")
@click_odb
def main(reader, screen):
    block = reader.block
    u = block.getDbUnitsPerMicron()
    core = block.getCoreArea()
    boxes = set()
    for s in screen:
        x1, y1, x2, y2, _ = (float(v) for v in s.split())
        boxes.add((max(core.xMin(), int(x1 * u)), max(core.yMin(), int(y1 * u)), min(core.xMax(), int(x2 * u)), min(core.yMax(), int(y2 * u))))
    dropped = 0
    for b in list(block.getBlockages()):
        bb = b.getBBox()
        if (bb.xMin(), bb.yMin(), bb.xMax(), bb.yMax()) in boxes:
            odb.dbBlockage.destroy(b)
            dropped += 1
    print(f"dropped {dropped} density screen(s); {len(block.getBlockages())} placement blockage(s) remain")


if __name__ == "__main__":
    main()
