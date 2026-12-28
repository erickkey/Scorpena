#!/bin/sh
# The square master includes the transparent Dock margins. Export it once
# per size and use the same mark for downloads without a cover.

set -eu
HERE="$(cd "$(dirname "$0")" && pwd)"
SRC="$HERE/icon-source.png"
SET="$HERE/../Scorpena/Assets.xcassets/AppIcon.appiconset"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
swift "$HERE/make-icon.swift" "$SRC" "$WORK"

for pair in \
    16:icon_16x16.png     32:icon_16x16@2x.png \
    32:icon_32x32.png     64:icon_32x32@2x.png \
    128:icon_128x128.png  256:icon_128x128@2x.png \
    256:icon_256x256.png  512:icon_256x256@2x.png \
    512:icon_512x512.png  1024:icon_512x512@2x.png
do
    size="${pair%%:*}"
    name="${pair##*:}"
    if [ ! -f "$WORK/$size.png" ]; then
        sips -s format png -z "$size" "$size" "$WORK/AppIcon.png" --out "$WORK/$size.png" >/dev/null
    fi
    cp "$WORK/$size.png" "$WORK/$name"
done

cp "$WORK"/icon_*.png "$SET/"
cp "$WORK"/CardPlaceholder.png "$WORK"/HistoryPlaceholder.png "$HERE/../Scorpena/"
echo "icon regenerated in $SET"
