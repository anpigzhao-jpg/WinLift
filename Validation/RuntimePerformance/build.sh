#!/bin/bash
set -eu
cd "$(dirname "$0")"
out=../../Cache/Engine26
mkdir -p "$out"
for bits in 64 86; do
    case "$bits" in
        64) target=x86_64 ;;
        86) target=i686 ;;
    esac
    "$target-w64-mingw32-g++" -O2 -std=c++17 -Wall -Wextra -static -o "$out/Workload-x$bits.exe" Workload.cpp -ld3d9 -lgdi32
done
