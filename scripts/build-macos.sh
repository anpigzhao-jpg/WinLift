#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ARCH="arm64"
RUN_TESTS=1
BUILD_DMG=0
WINE_RUNTIME=""
VULKAN_HEADERS=""
OUTPUT_DIR="$ROOT/dist"
CACHE_DIR="$ROOT/Cache"

usage() {
  cat <<'EOF'
Usage: ./scripts/build-macos.sh [--arch arm64|x86_64|native|universal] [--skip-tests] [--wine-runtime DIR]
                               [--vulkan-headers DIR] [--output-dir DIR] [--dmg]

Builds dist/WinLift/WinLift.app and dist/WinLift-macos-ARCH.zip on macOS.
With --dmg, also build a drag-to-Applications disk image.
Default architecture is arm64 for Apple Silicon. SIGN_IDENTITY may name an
installed Developer ID certificate; the default is a local ad-hoc signature.
With --wine-runtime, include an existing Mach9 Wine tree without changing its signature.
With --vulkan-headers, build the adaptive layer using the Vulkan-Headers include directory.
Local copies in BuildInputs are used by default when present.
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --arch)
      [ "$#" -ge 2 ] || { usage >&2; exit 2; }
      ARCH="$2"; shift 2 ;;
    --skip-tests) RUN_TESTS=0; shift ;;
    --dmg) BUILD_DMG=1; shift ;;
    --wine-runtime)
      [ "$#" -ge 2 ] && [ -x "$2/bin/wine" ] || { usage >&2; exit 2; }
      WINE_RUNTIME="$(cd "$2" && pwd -P)"; shift 2 ;;
    --vulkan-headers)
      [ "$#" -ge 2 ] && [ -f "$2/vulkan/vk_layer.h" ] || { usage >&2; exit 2; }
      VULKAN_HEADERS="$(cd "$2" && pwd -P)"; shift 2 ;;
    --output-dir)
      [ "$#" -ge 2 ] && [ -n "$2" ] || { usage >&2; exit 2; }
      OUTPUT_DIR="$2"; shift 2 ;;
    --help|-h) usage; exit 0 ;;
    *) usage >&2; exit 2 ;;
  esac
done

if [ "$(uname -s)" != "Darwin" ]; then
  echo "WinLift must be built on macOS with Xcode Command Line Tools." >&2
  exit 1
fi
if ! xcrun --find swift >/dev/null 2>&1; then
  echo "Install Apple Command Line Tools first: xcode-select --install" >&2
  exit 1
fi

if [ "$ARCH" = "native" ]; then ARCH="$(uname -m)"; fi
case "$ARCH" in
  arm64|x86_64) ARCHES=("$ARCH") ;;
  universal) ARCHES=("arm64" "x86_64") ;;
  *) echo "Unsupported architecture: $ARCH" >&2; exit 2 ;;
esac
LOCAL_RUNTIME="$ROOT/BuildInputs/winlift-mach9-v0.4.0/wine"
if [ "$ARCH" != "x86_64" ] && [ -z "$WINE_RUNTIME" ] && [ -x "$LOCAL_RUNTIME/bin/wine" ]; then
  WINE_RUNTIME="$LOCAL_RUNTIME"
fi
if [ -n "$WINE_RUNTIME" ] && [ "$ARCH" = "x86_64" ]; then
  echo "The Mach9 Wine runtime requires an Apple silicon build." >&2
  exit 2
fi
if [ -n "$WINE_RUNTIME" ] && [ -z "$VULKAN_HEADERS" ]; then
  for HEADERS in "$ROOT/BuildInputs/Vulkan-Headers-1.4.321/include" "$ROOT/.build/Vulkan-Headers-1.4.321/include"; do
    if [ -f "$HEADERS/vulkan/vk_layer.h" ]; then VULKAN_HEADERS="$HEADERS"; break; fi
  done
fi

mkdir -p "$OUTPUT_DIR" "$CACHE_DIR/SwiftModules"
OUTPUT_DIR="$(cd "$OUTPUT_DIR" && pwd -P)"
WORKSPACE="$OUTPUT_DIR/WinLift"
DEST="$WORKSPACE/WinLift.app"

check_destination() {
  local processes
  processes="$(/bin/ps -axo comm=)" || return 1
  if awk -v prefix="$DEST/" 'index($0, prefix) == 1 { busy = 1 } END { exit !busy }' <<< "$processes"; then
    echo "WinLift or its Wine runtime is running at $DEST. Close it or use --output-dir." >&2
    return 1
  fi
}
if [ -d "$DEST" ]; then check_destination; fi

cd "$ROOT"
export MACOSX_DEPLOYMENT_TARGET=13.0
export CLANG_MODULE_CACHE_PATH="${CLANG_MODULE_CACHE_PATH:-$CACHE_DIR/SwiftModules}"
export SWIFTPM_MODULECACHE_OVERRIDE="${SWIFTPM_MODULECACHE_OVERRIDE:-$CLANG_MODULE_CACHE_PATH}"
if [ "$RUN_TESTS" -eq 1 ]; then xcrun swift test --scratch-path "$CACHE_DIR/Build"; fi

STAGE="$(mktemp -d "$OUTPUT_DIR/.package.XXXXXX")"
trap 'rm -rf "$STAGE"' EXIT
BINARIES=()
for TARGET_ARCH in "${ARCHES[@]}"; do
  xcrun swift build --scratch-path "$CACHE_DIR/Build" -c release --arch "$TARGET_ARCH" --product WinLift
  BIN_DIR="$(xcrun swift build --scratch-path "$CACHE_DIR/Build" -c release --arch "$TARGET_ARCH" --show-bin-path)"
  # Some SwiftPM versions reuse the release output path across architectures.
  xcrun lipo "$BIN_DIR/WinLift" -verify_arch "$TARGET_ARCH"
  cp "$BIN_DIR/WinLift" "$STAGE/WinLift-$TARGET_ARCH"
  BINARIES+=("$STAGE/WinLift-$TARGET_ARCH")
done

PACKAGE="$STAGE/WinLift"
APP="$PACKAGE/WinLift.app"
mkdir -p "$PACKAGE/Config" "$PACKAGE/Downloads" "$PACKAGE/GameData" "$PACKAGE/Cache" "$PACKAGE/Logs"
touch "$PACKAGE/.winlift-workspace"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
if [ "${#BINARIES[@]}" -eq 2 ]; then
  xcrun lipo -create "${BINARIES[@]}" -output "$APP/Contents/MacOS/WinLift"
else
  cp "${BINARIES[0]}" "$APP/Contents/MacOS/WinLift"
fi
chmod 755 "$APP/Contents/MacOS/WinLift"
xcrun strip -x "$APP/Contents/MacOS/WinLift"
cp "$ROOT/Resources/Info.plist" "$APP/Contents/Info.plist"
cp "$ROOT/Resources/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
cp "$ROOT/LICENSE" "$APP/Contents/Resources/LICENSE.txt"
chmod 755 "$APP" "$APP/Contents" "$APP/Contents/MacOS" "$APP/Contents/Resources"
chmod 644 "$APP/Contents/Info.plist" "$APP/Contents/Resources/"*
if [ -n "$WINE_RUNTIME" ]; then
  WINE_MINIMUM_OS="$(xcrun vtool -show-build -arch arm64 "$WINE_RUNTIME/bin/wine" | awk '$1 == "minos" { print $2; exit }')"
  if [[ ! "$WINE_MINIMUM_OS" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ ]]; then
    echo "Could not read the Mach9 loader's minimum macOS version." >&2
    exit 1
  fi
  /usr/libexec/PlistBuddy -c "Add :WinLiftEngineMinimumOS string $WINE_MINIMUM_OS" "$APP/Contents/Info.plist"
  ditto "$WINE_RUNTIME" "$APP/Contents/Resources/wine"
  bash "$ROOT/scripts/bundle-windows-fonts.sh" "$APP/Contents/Resources/WindowsFonts"
  if [ -n "$VULKAN_HEADERS" ]; then
    LAYER="$APP/Contents/Resources/AdaptiveVulkanLayer"
    mkdir -p "$LAYER"
    xcrun clang -arch arm64 -std=c11 -O2 -Wall -Wextra -fvisibility=hidden -dynamiclib \
      -I "$VULKAN_HEADERS" "$ROOT/Sources/AdaptiveVulkanLayer/Layer.c" -o "$LAYER/libWinLiftFramePacing.dylib"
    cp "$ROOT/Sources/AdaptiveVulkanLayer/WinLiftFramePacing.json" "$LAYER/"
    codesign --force --options runtime --sign "${SIGN_IDENTITY:--}" "$LAYER/libWinLiftFramePacing.dylib"
  fi
fi
/usr/bin/plutil -lint "$APP/Contents/Info.plist"

# Keep a valid signature after stripping. Ad-hoc signing is for local use;
# distributing to other Macs requires Developer ID signing and notarization.
codesign --force --options runtime --sign "${SIGN_IDENTITY:--}" "$APP"
codesign --verify --strict --verbose=2 "$APP"

ARCHIVE="$OUTPUT_DIR/WinLift-macos-$ARCH.zip"
ditto -c -k --sequesterRsrc --keepParent "$PACKAGE" "$STAGE/archive.zip"
chmod 644 "$STAGE/archive.zip"
if [ "$BUILD_DMG" -eq 1 ]; then
  VERSION="$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$APP/Contents/Info.plist")"
  if [ -n "$WINE_RUNTIME" ]; then
    DMG_NAME="WinLift-v$VERSION-macos-$ARCH.dmg"
  else
    DMG_NAME="WinLift-v$VERSION-launcher-macos-$ARCH.dmg"
  fi
  bash "$ROOT/scripts/package-dmg.sh" "$APP" "$STAGE/$DMG_NAME"
fi
if [ -d "$DEST" ]; then check_destination; fi
mkdir -p "$WORKSPACE/Config" "$WORKSPACE/Downloads" "$WORKSPACE/GameData" "$WORKSPACE/Cache" "$WORKSPACE/Logs"
touch "$WORKSPACE/.winlift-workspace"
if [ -e "$DEST" ]; then mv "$DEST" "$STAGE/previous.app"; fi
if ! mv "$APP" "$DEST"; then
  if [ -d "$STAGE/previous.app" ]; then
    if ! mv "$STAGE/previous.app" "$DEST"; then trap - EXIT; fi
  fi
  exit 1
fi
mv -f "$STAGE/archive.zip" "$ARCHIVE"
if [ "$BUILD_DMG" -eq 1 ]; then
  mv -f "$STAGE/$DMG_NAME" "$OUTPUT_DIR/$DMG_NAME"
  echo "Installer: $OUTPUT_DIR/$DMG_NAME"
fi
echo "Built: $DEST"
echo "Archive: $ARCHIVE"
du -sh "$DEST" "$ARCHIVE"
