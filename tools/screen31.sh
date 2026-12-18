#!/bin/sh
# screen31.sh TAG [N]
#
# The detailed router's first N iterations (default 6) in the LibreLane 3.1.0rc1 Docker image, from the state a
# native draw left (runs/TAG, tools/draw31.sh), as runs/TAG_drt; stops the container after the Nth violation count
# and prints the trail.  The count after iteration 5 is what screens placements (the VGA notebook): under ~700
# routes to zero, well over 1000 stalls.  N=0: do not stop (a full routing + sign-off run in Docker).
J=$(cd "$(dirname "$0")/.." && pwd)
tag=$1; n=${2:-6}; name="prism31_$tag"
state=$(ls -t "$J/runs/$tag"/*/state_out.json 2>/dev/null | head -1)
[ -n "$state" ] || { echo "usage: screen31.sh TAG [N]  (runs/TAG must hold a draw's state_out.json)"; exit 1; }
cfg="$J/src/config_merged_$tag.json"
V=$HOME/projects/fossi/pdk_ll31rc1/ciel/ihp-sg13/versions/e73adb4045731ddec21634146d536380057f6a26
P=$HOME/projects/tiny_tapeout/librelane31_rc1_patched
cd "$J" && rm -rf "runs/${tag}_drt" && mkdir -p "runs/${tag}_drt"
DECK="$(python3 tools/drc_deck.py)"
echo "from $state" > "runs/${tag}_drt.log"
caffeinate -i docker run --rm --name "$name" --user $(id -u):$(id -g) -e HOME=/tmp/home -e PDK_ROOT=$V -e PYTHONPATH=$P \
  -v $HOME/projects/tiny_tapeout:$HOME/projects/tiny_tapeout -v $HOME/projects/fossi:$HOME/projects/fossi -w "$J" \
  ghcr.io/librelane/librelane:3.1.0rc1 bash -lc "mkdir -p /tmp/home; python -m librelane --pdk ihp-sg13cmos5l --pdk-root $HOME/projects/fossi/pdk_ll31rc1 --hide-progress-bar --run-tag ${tag}_drt --force-run-dir $J/runs/${tag}_drt --from OpenROAD.DetailedRouting --with-initial-state $state $DECK $cfg" >> "runs/${tag}_drt.log" 2>&1 &
flow=$!
if [ "$n" -gt 0 ]; then
  while kill -0 $flow 2>/dev/null; do
    c=$(grep -a -c "Number of violations = " "runs/${tag}_drt.log")
    [ "$c" -ge "$n" ] && { docker kill "$name" > /dev/null 2>&1; break; }
    sleep 20
  done
fi
wait $flow 2>/dev/null
echo "RUN EXIT $?" >> "runs/${tag}_drt.log"
trail=$(grep -a -o "Number of violations = [0-9]*" "runs/${tag}_drt.log" | awk '{print $NF}' | tr '\n' ' ')
echo "${tag}_drt: router $trail$(grep -a -q DRT-0218 runs/${tag}_drt.log && echo ' ; DRT-0218')"
