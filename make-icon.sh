#!/bin/bash
# Generate Resources/AppIcon.icns from Tools/make-appicon.swift.
set -euo pipefail
cd "$(dirname "$0")"

TMP="$(mktemp -d)"
swift Tools/make-appicon.swift "$TMP/icon_1024.png"

ICONSET="$TMP/ReserveGauge.iconset"
mkdir -p "$ICONSET"
for s in 16 32 128 256 512; do
  sips -z "$s" "$s" "$TMP/icon_1024.png" --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
  d=$((s * 2))
  sips -z "$d" "$d" "$TMP/icon_1024.png" --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
done

mkdir -p Resources
iconutil -c icns "$ICONSET" -o Resources/AppIcon.icns
rm -rf "$TMP"
echo "wrote Resources/AppIcon.icns"
