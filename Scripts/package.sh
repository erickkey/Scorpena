#!/bin/sh
#
# Packages a built Scorpena.app for sharing:
#   - <Name>.zip  — plain archive
#   - <Name>.dmg  — pretty window with an arrow → Applications
#
# Usage:
#   Scripts/package.sh [/path/to/Scorpena.app] [output-dir]
#   SCORPENA_LEGACY_DMG=1 also builds VideoDownloader.dmg for versions up to 2.1.
#
# With no path, the newest Scorpena.app in DerivedData is used.
# Output defaults to ~/Desktop.

set -eu

HERE="$(cd "$(dirname "$0")" && pwd)"
APP="${1:-}"
OUT="${2:-$HOME/Desktop}"
VOL="Scorpena"

# ---- locate the app --------------------------------------------------------
if [ -z "$APP" ]; then
    APP="$(find "$HOME/Library/Developer/Xcode/DerivedData" \
        -type d -name 'Scorpena.app' -path '*/Build/Products/*' 2>/dev/null \
        | xargs -I{} stat -f '%m %N' {} 2>/dev/null | sort -rn | head -1 | cut -d' ' -f2-)"
fi
[ -n "$APP" ] && [ -d "$APP" ] || {
    echo "Scorpena.app not found — build it in Xcode (Release) first."
    exit 1
}
NAME="$(basename "$APP" .app)"
echo "packaging: $APP"

# ---- clean copy + ad-hoc sign -------------------------------------------------
WORK="$(mktemp -d)"
LEGACY_STAGE="$WORK/legacy"
trap 'rm -rf "$WORK"' EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

cp -R "$APP" "$WORK/"
APP="$WORK/$NAME.app"
xattr -cr "$APP"
codesign --force --deep --sign - "$APP"
codesign --verify --deep --strict "$APP"
VERSION="$(plutil -extract CFBundleShortVersionString raw -o - "$APP/Contents/Info.plist")"

BIN="$APP/Contents/Resources/bin"
for t in yt-dlp ffmpeg deno; do
    if [ -x "$BIN/$t" ]; then
        echo "  $t: $(lipo -archs "$BIN/$t" 2>/dev/null || echo '?')"
    else
        echo "Missing required tool: $t" >&2
        exit 1
    fi
done

mkdir -p "$OUT"

# ---- zip -------------------------------------------------------------------
ZIP="$OUT/$NAME.zip"
ditto -c -k --keepParent "$APP" "$WORK/$NAME.zip"

# ---- dmg with styled window ----------------------------------------------
DMG="$OUT/$NAME.dmg"
# "Открыть настройки" — a shortcut that opens Privacy & Security straight away
# (for the "can't be opened" case); an .inetloc keeps working with the
# download quarantine flag where a .webloc to this address does not.
SETTINGS_FILE="$WORK/Открыть настройки.inetloc"
cat > "$SETTINGS_FILE" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>URL</key>
	<string>x-apple.systempreferences:com.apple.preference.security?General</string>
</dict>
</plist>
PLIST
if [ -f "$HERE/settings-icon.png" ]; then
    swift "$HERE/set-file-icon.swift" "$HERE/settings-icon.png" "$SETTINGS_FILE" \
        || echo "note: could not set the icon on the settings shortcut"
fi
SetFile -a E "$SETTINGS_FILE" 2>/dev/null || true   # hide the extension

# The layout writes the destination into this file once the drop folder is known.
LAUNCH_FILE="$WORK/Запустить Scorpena.fileloc"
touch "$LAUNCH_FILE"
swift "$HERE/make-settings-icon.swift" "$WORK/launch-icon.png" play.fill
swift "$HERE/set-file-icon.swift" "$WORK/launch-icon.png" "$LAUNCH_FILE"

# Write Finder's icon-view records, including the background bookmark, into the
# image itself. This works with Finder closed and with another Scorpena volume mounted.
swift "$HERE/make-dmg-background.swift" "$WORK/installer.tiff"
if ! python3 -c 'import dmgbuild' 2>/dev/null; then
    python3 -m pip install --disable-pip-version-check --target "$WORK/layout-tools" 'dmgbuild==1.6.5'
    export PYTHONPATH="$WORK/layout-tools${PYTHONPATH:+:$PYTHONPATH}"
fi
python3 -m dmgbuild --no-hidpi -s "$HERE/dmg-layout.py" \
    -D "app=$APP" -D "shortcut=$SETTINGS_FILE" -D "launcher=$LAUNCH_FILE" -D "background=$WORK/installer.tiff" \
    "$VOL" "$WORK/$NAME.dmg"
sh "$HERE/verify-installer.sh" "$WORK/$NAME.dmg" "$NAME" "$VERSION"
mv -f "$WORK/$NAME.zip" "$ZIP"
echo "→ $ZIP"
mv -f "$WORK/$NAME.dmg" "$DMG"
echo "→ $DMG"

# ---- legacy dmg for apps that are already installed ----------------------------
# Versions up to 2.1 update themselves from releases/latest/download/VideoDownloader.dmg
# and look for VideoDownloader.app inside it. This extra image is opt-in since 3.2.7.
if [ "$NAME" = "Scorpena" ] && [ "${SCORPENA_LEGACY_DMG:-0}" = "1" ]; then
    mkdir "$LEGACY_STAGE"
    ditto "$APP" "$LEGACY_STAGE/VideoDownloader.app"
    codesign --verify --deep --strict "$LEGACY_STAGE/VideoDownloader.app" \
        || { echo "legacy copy: signature check FAILED"; exit 1; }
    LEGACY_DMG="$OUT/VideoDownloader.dmg"
    hdiutil create -srcfolder "$LEGACY_STAGE" -volname "VideoDownloader" -fs HFS+ \
        -format UDZO -imagekey zlib-level=9 "$WORK/VideoDownloader.dmg" >/dev/null
    sh "$HERE/verify-installer.sh" "$WORK/VideoDownloader.dmg" VideoDownloader "$VERSION"
    mv -f "$WORK/VideoDownloader.dmg" "$LEGACY_DMG"
    echo "→ $LEGACY_DMG   (for older versions' in-app update)"
fi
