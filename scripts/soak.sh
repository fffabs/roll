#!/bin/bash
# Random sessions without a window, four at a time.
cd "$(dirname "$0")/.." || exit 1
log=$(swift build -c release 2>&1) || { grep -E "error:" <<<"$log" | cut -c1-300 | sort -u; exit 1; }
bin=$(swift build -c release --show-bin-path)/Roll
seq "${1:-4}" | xargs -P 4 -I{} "$bin" --soak {}
