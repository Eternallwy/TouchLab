#!/bin/bash
set -euo pipefail
if [[ $# != 1 || $1 != /* || -d $1 ]]; then
  echo "用法  $0 /绝对输出路径/TouchProbes" >&2
  exit 2
fi
here="$(cd "$(dirname "$0")" && pwd)"
mkdir -p "$(dirname "$1")"
exec xcrun --sdk macosx swiftc -swift-version 5 -target arm64-apple-macosx15.0 \
  -module-cache-path "${SWIFT_MODULE_CACHE_PATH:-$here/.build/modules}" \
  -O -module-name TouchProbes "$here"/../Shared/*.swift "$here"/*.swift -o "$1"
