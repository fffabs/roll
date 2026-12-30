#!/bin/bash
# Renders scenes side by side: shots.sh <out dir> name=scene ...
cd "$(dirname "$0")/.." || exit 1
out=$1; shift; mkdir -p "$out"
log=$(swift build -c release 2>&1) || { grep -E "error:" <<<"$log" | cut -c1-300 | sort -u; exit 1; }
bin=$(swift build -c release --show-bin-path)/Roll
for a in "$@"; do "$bin" --snapshot "${a#*=}" "$out/${a%%=*}.png" & done; wait
