#!/bin/sh
# drt_trail.sh LOG...: one line per router log - iteration count and the last four violation counts
for L in "$@"; do
  printf '%s: ' "$L"
  grep -a -o 'Number of violations = [0-9]*' "$L" | awk '{v[NR]=$NF} END {printf "%d iterations, last:", NR; for (i = (NR > 4 ? NR - 3 : 1); i <= NR; i++) printf " %s", v[i]; print ""}'
done
