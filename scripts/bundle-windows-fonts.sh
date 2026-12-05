#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SOURCE="$ROOT/Resources/WindowsFonts"
CACHE="$ROOT/Cache/Fonts"
DEST="$1"
mkdir -p "$CACHE" "$DEST"
STAGE="$(mktemp -d "$CACHE/.fonts.XXXXXX")"
trap 'rm -rf "$STAGE"' EXIT

digest() { shasum -a 256 "$1" | awk '{print $1}'; }

while IFS=$'\t' read -r sha name url; do
  cached="$CACHE/$sha"
  if [ ! -f "$cached" ] || [ "$(digest "$cached")" != "$sha" ]; then
    curl --fail --silent --show-error --location --proto '=https' --retry 2 "$url" -o "$STAGE/download"
    if [ "$(digest "$STAGE/download")" != "$sha" ]; then
      echo "Unexpected checksum for $name" >&2
      exit 1
    fi
    mv -f "$STAGE/download" "$cached"
  fi
  case "$name" in
    *.zip|*.tar.gz) cp "$cached" "$STAGE/$name" ;;
    *) cp "$cached" "$DEST/$name" ;;
  esac
done < "$SOURCE/sources.tsv"

tar -xzf "$STAGE/liberation-fonts-ttf-2.1.5.tar.gz" -C "$STAGE"
cp "$STAGE/liberation-fonts-ttf-2.1.5/"*.ttf "$DEST/"
cp "$STAGE/liberation-fonts-ttf-2.1.5/LICENSE" "$DEST/OFL-Liberation.txt"
unzip -q -j "$STAGE/Selawik_Release.zip" '*.ttf' -d "$DEST"
unzip -q -j "$STAGE/ZhuqueFangsong-v0.212.zip" 'ZhuqueFangsong-Regular.ttf' -d "$DEST"

REVISION="$(cat "$SOURCE/sources.tsv" "$SOURCE/compatibility.inf" | shasum -a 256 | awk '{print $1}')"
cp "$SOURCE/compatibility.inf" "$DEST/compatibility.inf"
printf '\nPackRevision="%s"\n' "$REVISION" >> "$DEST/compatibility.inf"
printf '%s\n' "$REVISION" > "$DEST/revision"
