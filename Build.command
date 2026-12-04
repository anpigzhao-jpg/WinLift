#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
if [[ "$(xcode-select -p 2>/dev/null)" == */CommandLineTools ]]; then
  set -- --skip-tests "$@"
fi
if ./scripts/build-macos.sh --dmg --output-dir "$PWD/dist/本机版" "$@"; then
  open -R "$PWD/dist/本机版/WinLift.app"
else
  echo "构建失败。请查看上方错误；首次使用请先运行 xcode-select --install。" >&2
  read -r -p "按回车关闭…" _ || true
  exit 1
fi
