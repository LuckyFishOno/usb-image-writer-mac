#!/bin/bash
# Regenerates resources/AppIcon.icns from tools/make-icon.swift.
set -euo pipefail
cd "$(dirname "$0")/.."
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
/usr/bin/xcrun swift tools/make-icon.swift "$work/icon.png"
set="$work/AppIcon.iconset"; mkdir "$set"
for s in 16 32 128 256 512; do
  /usr/bin/sips -z $s $s "$work/icon.png" --out "$set/icon_${s}x${s}.png" >/dev/null
  /usr/bin/sips -z $((s*2)) $((s*2)) "$work/icon.png" --out "$set/icon_${s}x${s}@2x.png" >/dev/null
done
/usr/bin/iconutil -c icns "$set" -o resources/AppIcon.icns
echo resources/AppIcon.icns
