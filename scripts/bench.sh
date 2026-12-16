#!/usr/bin/env bash
# Lightweight performance snapshot for jig (startup, binary size, RSS).
set -euo pipefail
cd "$(dirname "$0")/.."
BIN="${1:-zig-out/bin/jig}"
if [ ! -x "$BIN" ]; then
  echo "building ReleaseFast..."
  zig build -Doptimize=ReleaseFast
fi
echo "binary: $BIN"
ls -lh "$BIN" | awk '{print "size_bytes: "$5}'
python3 - "$BIN" <<'PY'
import subprocess, sys, time, statistics, re, os
b = sys.argv[1]
# startup: 50 sequential --version calls
times = []
for _ in range(50):
    t = time.perf_counter()
    subprocess.run([b, "--version"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=True)
    times.append((time.perf_counter() - t) * 1000)
times.sort()
print(f"startup_ms (version, n=50): median={statistics.median(times):.2f} p95={times[int(0.95*len(times))-1]:.2f} min={times[0]:.2f}")
# help output size sanity
r = subprocess.run([b, "--help"], capture_output=True, text=True)
print(f"help_bytes: {len(r.stdout)}")
PY
if [ "$(uname -s)" = "Darwin" ]; then
  /usr/bin/time -l "$BIN" --version 2>&1 | grep -E "maximum resident set size|real" | head -2 || true
else
  /usr/bin/time -v "$BIN" --version 2>&1 | grep -E "Maximum resident|Elapsed" | head -2 || true
fi
