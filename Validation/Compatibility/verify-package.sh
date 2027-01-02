#!/bin/bash
# Validate the actual ZIP after a move to a path with spaces and non-ASCII text.
set -euo pipefail
archive="${1:?Path to a multi-engine arm64 ZIP is required}"
temp="$(mktemp -d "${TMPDIR:-/tmp}/WinLift-check.XXXXXX")"
trap 'rm -rf "$temp"' EXIT
out="$temp/安装 测试"
ditto -x -k "$archive" "$out"
app="$out/WinLift/WinLift.app"
test -f "$out/WinLift/.winlift-workspace"
codesign --verify --strict "$app"
info="$app/Contents/Info.plist"
minimum="$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' "$info")"
test "$minimum" = "11.0"
xcrun vtool -show-build -arch arm64 "$app/Contents/MacOS/WinLift" | awk -v min="$minimum" '$1=="minos" && $2==min {ok=1} END {exit !ok}'
test -f "$app/Contents/Frameworks/libswift_Concurrency.dylib"
test -f "$app/Contents/Resources/WindowsFonts/revision"
check_engine() {
  local root="$app/Contents/Resources/$1" arch="$2" key="$3"
  local min digest
  for exe in wine wineserver; do
    test -x "$root/bin/$exe"
    xcrun lipo "$root/bin/$exe" -verify_arch "$arch"
  done
  min="$(xcrun vtool -show-build -arch "$arch" "$root/bin/wine" | awk '$1=="minos" {print $2}')"
  test "$min" = "$(/usr/libexec/PlistBuddy -c "Print :${key}MinimumOS" "$info")"
  digest="$(shasum -a 256 "$root/bin/wine" | awk '{print $1}')"
  test "$digest" = "$(/usr/libexec/PlistBuddy -c "Print :${key}Revision" "$info")"
  echo "$1 $arch $min PASS"
}
check_engine wine arm64 WinLiftEngine
check_engine Wine26 arm64 WinLiftEngine26
check_engine WineLegacy x86_64 WinLiftLegacy
python3 "$(dirname "$0")/audit.py" "$app"
