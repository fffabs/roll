#!/bin/bash
# Builds build/Roll.app, or the path in ROLL_APP. Signed for this Mac only; see release.sh.
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
( xcrun metal -O2 -std=metal3.1 -mmacosx-version-min=15.0 -c Sources/Roll/Shaders.metal -o "$tmp/Roll.air" && xcrun metallib "$tmp/Roll.air" -o "$tmp/Roll.metallib" ) & shaders=$!
swift build -c release >"$tmp/log" 2>&1 || { grep -E "error:" "$tmp/log" | cut -c1-300 | sort -u; exit 1; }
wait $shaders
bin=$(swift build -c release --show-bin-path)/Roll
if [ ! -f Resources/Roll.icns ] || [ "${1:-}" = "--icon" ]; then
  "$bin" --icon "$tmp/icon.png"; mkdir "$tmp/Roll.iconset"
  for s in 16 32 128 256 512; do
    sips -z $s $s "$tmp/icon.png" --out "$tmp/Roll.iconset/icon_${s}x$s.png" >/dev/null &
    sips -z $((s*2)) $((s*2)) "$tmp/icon.png" --out "$tmp/Roll.iconset/icon_${s}x$s@2x.png" >/dev/null &
  done; wait
  iconutil -c icns "$tmp/Roll.iconset" -o Resources/Roll.icns
fi
app=${ROLL_APP:-build/Roll.app}
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$bin" "$app/Contents/MacOS/Roll"
strip -S -x "$app/Contents/MacOS/Roll" 2>/dev/null   # no debug paths from this Mac
cp Resources/Info.plist "$app/Contents/"; cp Resources/Roll.icns "$tmp/Roll.metallib" "$app/Contents/Resources/"
codesign --force --sign - "$app" 2>/dev/null
echo "$app"
