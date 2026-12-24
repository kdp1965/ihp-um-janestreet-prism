#!/bin/bash
# Harden a refloorplan config in the LibreLane 3.1.0rc1 Docker: first to the guide-repair step
# (the SRAM-wall straddle count + GRT overflow = the draw screen), then on into detailed routing
# and signoff from that state.  Usage: runs/harden.sh <tag>   (config src/config_merged_<tag>.json)
cd ~/projects/tiny_tapeout/ihp-um-janestreet-prism-wt-cnt || exit 1
T=$1
V=$HOME/projects/fossi/pdk_ll31rc1/ciel/ihp-sg13/versions/e73adb4045731ddec21634146d536380057f6a26
P=$HOME/projects/tiny_tapeout/librelane31_rc1_patched
S=$PWD/tools
mkdir -p runs/$T
DK="docker run --rm --name prism31_$T --user $(id -u):$(id -g) -e HOME=/tmp/home -e PDK_ROOT=$V -e PYTHONPATH=$P \
    -v $HOME/projects/tiny_tapeout:$HOME/projects/tiny_tapeout -v $HOME/projects/fossi:$HOME/projects/fossi -v $S:/w -w $PWD \
    ghcr.io/librelane/librelane:3.1.0rc1 bash -lc"
LL="python -m librelane --pdk ihp-sg13cmos5l --pdk-root $HOME/projects/fossi/pdk_ll31rc1 --hide-progress-bar --run-tag $T --force-run-dir $PWD/runs/$T"
caffeinate -i $DK "mkdir -p /tmp/home; $LL --to Project.RerouteAndRepairGuides src/config_merged_$T.json; O=\$(ls runs/$T/5*-project-rerouteandrepairguides/2-project-repairguides/*.odb 2>/dev/null | head -1); [ -n \"\$O\" ] && openroad -python -exit /w/straddle.py \$O $T | grep 'nets with guides'" > runs/$T.log 2>&1
g=$(grep -h -A12 "Final congestion report" runs/$T/*-globalrouting/*.log 2>/dev/null | grep -E "Metal[234] |Total" | awk '{printf "%s %s  ", $1, $NF}')
echo "SCREEN $T: $(grep -h 'nets with guides' runs/$T.log | tail -1 | sed 's/.*: //') | GRT $g| $(grep -h 'final weighted congestion' runs/$T/*-globalplacement/*.log 2>/dev/null | awk '{printf "GPL %s", $NF}')" | tee -a runs/$T.log
ST=$(ls runs/$T/5*-project-rerouteandrepairguides/2-project-repairguides/state_out.json 2>/dev/null | head -1)
[ -z "$ST" ] && { echo "no guide-repair state: stopping"; exit 1; }
caffeinate -i $DK "$LL --from OpenROAD.STAMidPNR-3 --with-initial-state $ST src/config_merged_$T.json" >> runs/$T.log 2>&1
echo "HARDEN $T exit $?" | tee -a runs/$T.log
