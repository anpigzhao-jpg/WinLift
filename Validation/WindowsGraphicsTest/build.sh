#!/bin/bash
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$here/../.." && pwd)"
output="$root/dist/GraphicsFontTest"
headers="${VULKAN_HEADERS:-$root/BuildInputs/Vulkan-Headers-1.4.321/include}"
if [ "$#" -gt 0 ]; then output="$1"; fi
if [ ! -f "$headers/vulkan/vulkan.h" ]; then
    printf '%s\n' 'Set VULKAN_HEADERS to the Vulkan-Headers include directory.' >&2
    exit 2
fi
mkdir -p "$output"
for target in x86_64 i686; do
    case "$target" in
        x86_64) name=x64 ;;
        i686) name=x86 ;;
    esac
    "$target-w64-mingw32-g++" -std=c++17 -O2 -Wall -Wextra -Wno-cast-function-type \
        -DUNICODE -D_UNICODE -municode -static -I "$headers" \
        "$here/main.cpp" "$here/directx.cpp" "$here/vulkan.cpp" -o "$output/WinLiftGraphicsTest-$name.exe" \
        -ldwrite -lgdi32 -ldxguid -luuid
done
