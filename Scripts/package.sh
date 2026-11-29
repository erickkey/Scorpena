#!/bin/sh
#
# Packages a built Scorpena.app for sharing:
#   - <Name>.zip  — plain archive
#   - <Name>.dmg  — pretty window with an arrow → Applications
#
# Usage:
#   Scripts/package.sh [/path/to/Scorpena.app] [output-dir]
#
# With no path, the newest Scorpena.app in DerivedData is used.
# Output defaults to ~/Desktop.

set -eu

HERE="$(cd "$(dirname "$0")" && pwd)"
APP="${1:-}"
OUT="${2:-$HOME/Desktop}"
BG="$HERE/dmg-background.png"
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
MOUNT="$WORK/mounted"
STAGE="$WORK/stage"
LEGACY_STAGE="$WORK/legacy"
mounted=false

detach_image() {
    hdiutil detach "$MOUNT" >/dev/null 2>&1 || hdiutil detach "$MOUNT" -force >/dev/null
}

cleanup() {
    if "$mounted" && ! detach_image; then
        echo "Could not detach the packaging image at $MOUNT. Temporary files were kept." >&2
        return 1
    fi
    rm -rf "$WORK"
}
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

cp -R "$APP" "$WORK/"
APP="$WORK/$NAME.app"
xattr -cr "$APP"
codesign --force --deep --sign - "$APP"
codesign --verify --deep --strict "$APP" \
    && echo "signature: ok" \
    || echo "signature: verify warned (fine for sharing without notarization)"

BIN="$APP/Contents/Resources/bin"
for t in yt-dlp ffmpeg deno; do
    if [ -x "$BIN/$t" ]; then
        echo "  $t: $(lipo -archs "$BIN/$t" 2>/dev/null || echo '?')"
    else
        echo "  WARNING: $t is NOT bundled — recipients would need to install it"
    fi
done

mkdir -p "$OUT"

# ---- zip -------------------------------------------------------------------
ZIP="$OUT/$NAME.zip"
rm -f "$ZIP"
ditto -c -k --keepParent "$APP" "$ZIP"
echo "→ $ZIP"

# ---- dmg with styled window ----------------------------------------------
DMG="$OUT/$NAME.dmg"
TMP_DMG="$WORK/packaging.dmg"
mkdir "$STAGE" "$MOUNT"

cp -R "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
if [ -f "$BG" ]; then
    mkdir "$STAGE/.background"
    cp "$BG" "$STAGE/.background/bg.png"
fi
# "Открыть настройки" — a shortcut that opens Privacy & Security straight away
# (for the "can't be opened" case); an .inetloc keeps working with the
# download quarantine flag where a .webloc to this address does not.
SETTINGS_FILE="$STAGE/Открыть настройки.inetloc"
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

# volume icon = app icon
if [ -f "$APP/Contents/Resources/AppIcon.icns" ]; then
    cp "$APP/Contents/Resources/AppIcon.icns" "$STAGE/.VolumeIcon.icns"
    SetFile -a C "$STAGE" 2>/dev/null || true
fi

SIZE_KB=$(( $(du -sk "$STAGE" | cut -f1) + 40000 ))
hdiutil create -srcfolder "$STAGE" -volname "$VOL" -fs HFS+ \
    -format UDRW -size "${SIZE_KB}k" "$TMP_DMG" >/dev/null

hdiutil attach "$TMP_DMG" -mountpoint "$MOUNT" -readwrite -noverify -noautoopen >/dev/null
mounted=true
sleep 1

osascript - "$MOUNT" "$NAME.app" >/dev/null 2>&1 <<'APPLESCRIPT' || echo "note: could not style the DMG window (approve 'Terminal → control Finder' and re-run for the arrow layout)"
on run argv
    set imageRoot to (POSIX file (item 1 of argv)) as alias
    set appName to item 2 of argv
    tell application "/System/Library/CoreServices/Finder.app"
        set imageWindow to make new Finder window with properties {target:imageRoot}
        set current view of imageWindow to icon view
        set toolbar visible of imageWindow to false
        set statusbar visible of imageWindow to false
        set the bounds of imageWindow to {200, 120, 840, 628}
        set opts to the icon view options of imageWindow
        set arrangement of opts to not arranged
        set icon size of opts to 96
        set text size of opts to 12
        try
            set label position of opts to bottom
        end try
        try
            -- white icon labels, for the dark background
            set color of opts to {65535, 65535, 65535}
        end try
        try
            set background picture of opts to file ".background:bg.png"
        end try
        set position of item appName of imageWindow to {150, 190}
        set position of item "Applications" of imageWindow to {490, 190}
        try
            set position of item "Открыть настройки.inetloc" of imageWindow to {112, 372}
        end try
        update imageRoot without registering applications
        delay 1
        close imageWindow
    end tell
end run
APPLESCRIPT

sync
detach_image
mounted=false

rm -f "$DMG"
hdiutil convert "$TMP_DMG" -format UDZO -imagekey zlib-level=9 -o "$DMG" >/dev/null
echo "→ $DMG"

# ---- legacy dmg for apps that are already installed ----------------------------
# Versions up to 2.1 update themselves from releases/latest/download/VideoDownloader.dmg
# and look for VideoDownloader.app inside it. Keep that asset (same app, old folder
# name) next to Scorpena.dmg so they can still reach this version.
if [ "$NAME" = "Scorpena" ]; then
    mkdir "$LEGACY_STAGE"
    ditto "$APP" "$LEGACY_STAGE/VideoDownloader.app"
    codesign --verify --deep --strict "$LEGACY_STAGE/VideoDownloader.app" \
        || { echo "legacy copy: signature check FAILED"; exit 1; }
    LEGACY_DMG="$OUT/VideoDownloader.dmg"
    rm -f "$LEGACY_DMG"
    hdiutil create -srcfolder "$LEGACY_STAGE" -volname "VideoDownloader" -fs HFS+ \
        -format UDZO -imagekey zlib-level=9 "$LEGACY_DMG" >/dev/null
    echo "→ $LEGACY_DMG   (for older versions' in-app update)"
fi

echo
echo "Send $NAME.dmg (or .zip). First launch on another Mac:"
echo "  right-click the app → Open → Open"
echo "  if it says \"damaged\":  xattr -dr com.apple.quarantine /Applications/$NAME.app"
