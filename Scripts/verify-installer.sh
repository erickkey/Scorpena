#!/bin/sh
# Verify what the updater will actually see. Do not mount by volume name or
# touch a user's copy of the app. A failed check must stop packaging.
set -eu
DMG="${1:?DMG path required}"
NAME="${2:?Expected application name required}"
VERSION="${3:?Expected version required}"
hdiutil verify "$DMG" >/dev/null
MOUNT="$(mktemp -d)"
ATTACHED=0
cleanup() {
    if [ "$ATTACHED" = 1 ]; then
        hdiutil detach "$MOUNT" >/dev/null || hdiutil detach "$MOUNT" -force >/dev/null
    fi
    rmdir "$MOUNT"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM
hdiutil attach "$DMG" -readonly -noautoopen -nobrowse -noverify -mountpoint "$MOUNT" >/dev/null
ATTACHED=1
set -- "$MOUNT"/*.app
APP="$MOUNT/$NAME.app"
[ "$#" = 1 ] && [ "$1" = "$APP" ] && [ -d "$APP" ] && [ ! -L "$APP" ] || {
    echo "Expected exactly one $NAME.app in the installer" >&2
    exit 1
}
INFO="$APP/Contents/Info.plist"
check_field() {
    [ "$(plutil -extract "$1" raw -o - "$INFO")" = "$2" ] || {
        echo "Unexpected $1 in installer" >&2
        exit 1
    }
}
check_field CFBundleIdentifier com.yaroslavlukyanov.VideoDownloader
check_field CFBundleExecutable VideoDownloader
check_field CFBundleShortVersionString "$VERSION"
for file in MacOS/VideoDownloader Resources/bin/yt-dlp Resources/bin/ffmpeg Resources/bin/deno; do
    [ -f "$APP/Contents/$file" ] && [ -x "$APP/Contents/$file" ] || {
        echo "Missing or non-executable: $file" >&2
        exit 1
    }
done
codesign --verify --deep --strict "$APP"
# Exercise the exact bundled dependencies, including yt-dlp's _internal.
# No video, user configuration or external services are needed.
BIN="$APP/Contents/Resources/bin"
"$BIN/yt-dlp" --ignore-config --version >/dev/null
"$BIN/ffmpeg" -version >/dev/null
"$BIN/deno" --version >/dev/null
echo "Verified $NAME $VERSION inside installer"
