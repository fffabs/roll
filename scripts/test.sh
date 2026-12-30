#!/bin/bash
# Builds the tests once (optimised: the cloth is slow otherwise), then runs the suites side by side.
cd "$(dirname "$0")/.." || exit 1
out=$(mktemp -d); trap 'rm -rf "$out"' EXIT
swift build --build-tests -c release >"$out/build" 2>&1 || { grep -E "error:" "$out/build" | cut -c1-300 | sort -u | head -20; exit 1; }
suites=(PaperSpecTests SpringTests TearTests ClothTests); pids=()
for s in "${suites[@]}"; do swift test -c release --skip-build --filter "$s" >"$out/$s" 2>&1 & pids+=($!); done
fail=0
for i in "${!pids[@]}"; do
  if wait "${pids[$i]}"; then echo "ok   ${suites[$i]}: $(grep -oE 'Test run with.*' "$out/${suites[$i]}" | tail -1)"
  else fail=1; echo "FAIL ${suites[$i]}"; grep -E "✘|error:|recorded an issue" "$out/${suites[$i]}" | cut -c1-240 | head -12; fi
done
exit $fail
