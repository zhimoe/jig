#!/usr/bin/env bash
# Reproducible performance snapshot for jig (startup, binary size, RSS, turns, HTTP/SSE).
set -euo pipefail
cd "$(dirname "$0")/.."
BIN="${1:-zig-out/bin/jig}"
if [ ! -x "$BIN" ]; then
  echo "building ReleaseFast..."
  zig build -Doptimize=ReleaseFast
fi
python3 scripts/bench.py "$BIN" "${@:2}"
if [ "$(uname -s)" = "Darwin" ]; then
  /usr/bin/time -l "$BIN" --version 2>&1 | grep -E "maximum resident set size" | head -1 | awk '{print "version_max_rss_bytes: "$1}' || true
else
  /usr/bin/time -v "$BIN" --version 2>&1 | grep -E "Maximum resident" | head -1 | awk '{print "version_max_rss_kb: "$6}' || true
fi
