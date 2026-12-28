#!/bin/sh
# Runs every check: the translations, then each test in Tests/ built together with the app's sources
# (without the app's own entry point or secrets), each with an isolated home and data folder.
set -eu
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
SDK="$(xcrun --show-sdk-path)"
OUT="$(mktemp -d)"
trap 'rm -rf "$OUT"' EXIT
failed=0

echo "== translations"
python3 Scripts/check-translations.py || failed=1

# Prefer the build being tested. Some system FFmpeg builds lack libvorbis,
# which the MKV fixture needs even though playback of Vorbis still works.
if [ -z "${SCORPENA_TEST_FFMPEG:-}" ]; then
    version="$(sed -n 's/^APP_VERSION="\([0-9.]*\)"/\1/p' Scripts/build-app.sh)"
    packaged="$ROOT/_Source/Releases/$version/Scorpena.app/Contents/Resources/bin/ffmpeg"
    if [ -n "$version" ] && [ -x "$packaged" ]; then
        SCORPENA_TEST_FFMPEG="$packaged"
    elif command -v ffmpeg >/dev/null 2>&1; then
        SCORPENA_TEST_FFMPEG="$(command -v ffmpeg)"
    fi
fi
if [ -n "${SCORPENA_TEST_FFMPEG:-}" ]; then
    test -x "$SCORPENA_TEST_FFMPEG" || { echo "FAIL  invalid SCORPENA_TEST_FFMPEG"; exit 1; }
    export SCORPENA_TEST_FFMPEG
    echo "== media tests with $SCORPENA_TEST_FFMPEG"
else
    unset SCORPENA_TEST_FFMPEG
    echo "SKIP  FFmpeg unavailable, real exports and track checks will not run"
fi

printf '%s\n' 'enum Secrets { static let telegramBotToken = ""; static let telegramChatID = "" }' > "$OUT/Secrets.swift"
SOURCES="$(ls Scorpena/*.swift | grep -vE '/(ScorpenaApp|Secrets)\.swift$')"
for dir in Tests/*/; do
    name="$(basename "$dir")"
    echo "== $name"
    # shellcheck disable=SC2086
    swiftc -sdk "$SDK" -target arm64-apple-macosx13.0 $SOURCES "$OUT/Secrets.swift" "$dir/main.swift" -o "$OUT/$name" 2>"$OUT/$name.log" \
        || { echo "FAIL  did not compile"; grep error "$OUT/$name.log" | head -5; failed=1; continue; }
    mkdir -p "$OUT/home-$name" "$OUT/support-$name"
    HOME="$OUT/home-$name" CFFIXED_USER_HOME="$OUT/home-$name" SCORPENA_SUPPORT_DIR="$OUT/support-$name" "$OUT/$name" || failed=1
done

[ "$failed" = 0 ] && echo "ALL TESTS PASSED" || { echo "SOME TESTS FAILED"; exit 1; }
