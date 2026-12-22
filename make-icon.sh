#!/bin/bash
# Regenerates AppIcon.icns from a square PNG (ideally 1024x1024), then rebuilds
# the app so the new icon is picked up. Run on macOS.
#
#   ./make-icon.sh              # uses AppIcon.png
#   ./make-icon.sh my-icon.png  # uses a different image
set -euo pipefail
cd "$(dirname "$0")"

SRC="${1:-AppIcon.png}"
[ -f "$SRC" ] || { echo "Can't find $SRC" >&2; exit 1; }

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
SET="$TMP_DIR/AppIcon.iconset"
mkdir -p "$SET"
for size in 16 32 128 256 512; do
    sips -z "$size" "$size" "$SRC" --out "$SET/icon_${size}x${size}.png" >/dev/null
    double=$((size * 2))
    sips -z "$double" "$double" "$SRC" --out "$SET/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$SET" -o AppIcon.icns

echo "Wrote AppIcon.icns"
./build.sh
