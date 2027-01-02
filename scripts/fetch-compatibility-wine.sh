#!/bin/bash
# Fetch a pinned WineHQ macOS package into BuildInputs. Never install globally.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DEST="$ROOT/BuildInputs/WineLegacy"
mkdir -p "$DEST"
if [ -e "$DEST/Wine Stable.app" ]; then
  echo "Wine Stable.app already exists. Keeping the existing build input."
  exit 0
fi
STAGE="$(mktemp -d "$DEST/.download.XXXXXX")"
trap 'rm -rf "$STAGE"' EXIT
URL='https://github.com/Gcenx/macOS_Wine_builds/releases/download/11.0_1/wine-stable-11.0_1-macos-x64.tar.xz'
DIGEST=b50dc50ec7f41d58b115a6b685d4d1315ba3c797bd3aa0f49213f2703cb82388
curl --fail --silent --show-error --location --proto '=https' --retry 2 "$URL" -o "$STAGE/wine.tar.xz"
(cd "$STAGE" && printf '%s  wine.tar.xz\n' "$DIGEST" | shasum -a 256 -c -)
tar -xf "$STAGE/wine.tar.xz" -C "$STAGE"
test -x "$STAGE/Wine Stable.app/Contents/Resources/wine/bin/wine"
mv "$STAGE/Wine Stable.app" "$DEST/"
