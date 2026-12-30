#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
: "${STUDIO_LFM:?Укажите путь к полной локальной LFM в переменной STUDIO_LFM}"
out="$PWD/.build/Studio"
release="$out/Noikos Studio.app"
if [[ ! -d "$release" ]]; then Studio/build.sh; fi
Studio/compile.sh window-test
temp="$(mktemp -d "$out/verify.XXXXXX")"
trap 'rm -rf "$temp"' EXIT
app="$temp/WindowChecks.app"
ditto "$release" "$app"
/usr/bin/install -m 755 "$out/WindowChecks" "$app/Contents/MacOS/NoikosStudio"
plutil -replace CFBundleIdentifier -string local.noikos.studio.window-checks "$app/Contents/Info.plist"
codesign -f -s - "$app"
"$app/Contents/MacOS/NoikosStudio"
