#!/bin/bash
set -euo pipefail

if [ "$#" -ne 2 ] || [[ "$2" != *.dmg ]]; then
  echo "Usage: $0 /path/to/WinLift.app /path/to/WinLift.dmg" >&2
  exit 2
fi

APP="$1"
OUTPUT="$2"
if [ ! -x "$APP/Contents/MacOS/WinLift" ]; then
  echo "WinLift executable not found in $APP" >&2
  exit 1
fi
codesign --verify --strict "$APP"

mkdir -p "$(dirname "$OUTPUT")"
STAGE="$(mktemp -d "$(dirname "$OUTPUT")/.dmg.XXXXXX")"
trap 'rm -rf "$STAGE"' EXIT
PAYLOAD="$STAGE/payload"
FOLDER="$PAYLOAD/WinLift"
mkdir -p "$FOLDER/Config" "$FOLDER/Downloads" "$FOLDER/GameData" "$FOLDER/Cache" "$FOLDER/Logs"
touch "$FOLDER/.winlift-workspace"
ditto "$APP" "$FOLDER/WinLift.app"
ln -s /Applications "$PAYLOAD/Applications"

hdiutil create -quiet -srcfolder "$PAYLOAD" -volname WinLift -fs HFS+ \
  -format UDZO "$STAGE/WinLift.dmg"
if [ -n "${SIGN_IDENTITY:-}" ] && [ "$SIGN_IDENTITY" != "-" ]; then
  codesign --sign "$SIGN_IDENTITY" --timestamp "$STAGE/WinLift.dmg"
  codesign --verify "$STAGE/WinLift.dmg"
fi
mv -f "$STAGE/WinLift.dmg" "$OUTPUT"
echo "Disk image: $OUTPUT"
