#!/usr/bin/env bash
# Compile-check there are no platform-specific build breaks without touching zig-out/bin/jig.
set -euo pipefail
cd "$(dirname "$0")/.."
for t in x86_64-windows x86_64-linux aarch64-linux aarch64-macos x86_64-macos; do
  echo "== check $t"
  zig build check -Dtarget="$t"
done
echo "all targets compiled"
