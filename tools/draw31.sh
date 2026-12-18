#!/bin/sh
# draw31.sh TAG [TO_STEP]
#
# A draw of this project on the native LibreLane 3.1.0rc1 nix shell (../librelane-3.1.0rc1): the merged
# config src/config_merged_TAG.json, run as runs/TAG as far as TO_STEP (default OpenROAD.ResizerTimingPostGRT:
# placement, global routing and the repairs after it, about 30 min on a free machine), then one line of the
# numbers that decide the next step.  The native 26Q4 detailed router rejects valid guides on this design
# (DRT-0218), so the router runs in Docker from the state this leaves: tools/screen31.sh.
#
#   python3 tools/draw31.py runs/TAG      prints the line again for a finished draw
J=$(cd "$(dirname "$0")/.." && pwd)
tag=$1; to=${2:-OpenROAD.ResizerTimingPostGRT}
[ -n "$tag" ] && [ -f "$J/src/config_merged_$tag.json" ] || { echo "usage: draw31.sh TAG [TO_STEP]  (needs src/config_merged_TAG.json)"; exit 1; }
cd "$J" && rm -rf "runs/$tag" && mkdir -p "runs/$tag"
DECK="$(python3 tools/drc_deck.py)"
caffeinate -i nix-shell ../librelane-3.1.0rc1/shell.nix --run "python -m librelane --pdk ihp-sg13cmos5l --pdk-root $HOME/projects/fossi/pdk_ll31rc1 --hide-progress-bar --run-tag $tag --force-run-dir $J/runs/$tag --to $to $DECK src/config_merged_$tag.json" > "runs/$tag.log" 2>&1
echo "RUN EXIT $?" >> "runs/$tag.log"
python3 tools/draw31.py "runs/$tag"
