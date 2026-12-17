#!/usr/bin/env python3
"""Local startup / footprint comparison across agent CLI binaries.

Only runs `<cmd> --version` (no prompts, no network calls, no API keys) and
measures spawn-to-exit latency plus the resolved executable's file size.
Competitor CLIs are auto-discovered on PATH; missing tools are skipped.

Usage: python3 scripts/compare.py [jig-binary] [--runs N] [--json] [--tool NAME=PATH ...]
"""
from __future__ import annotations

import argparse
import json
import math
import os
import shutil
import statistics
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
DEFAULT_TOOLS = ("niya", "mote", "pi", "codex", "claude")


def measure(name: str, path: str, runs: int) -> dict | None:
    version = None
    times: list[float] = []
    for i in range(max(runs, 1)):
        t = time.perf_counter()
        try:
            r = subprocess.run([path, "--version"], capture_output=True, text=True, timeout=15)
        except Exception:
            return None
        times.append((time.perf_counter() - t) * 1000.0)
        if i == 0:
            out = (r.stdout + r.stderr).strip().splitlines()
            version = out[0][:120] if out else ""
    s = sorted(times)
    p95_idx = min(len(s) - 1, max(0, math.ceil(0.95 * len(s)) - 1))
    try:
        resolved = Path(path).resolve()
        size = resolved.stat().st_size if resolved.is_file() else None
    except OSError:
        size = None
    return {
        "name": name,
        "version": version,
        "median_ms": round(statistics.median(s), 2),
        "p95_ms": round(s[p95_idx], 2),
        "min_ms": round(s[0], 2),
        "executable_bytes": size,
        "runs": len(s),
    }


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("jig", nargs="?", type=Path, default=ROOT / "zig-out" / "bin" / "jig")
    ap.add_argument("--runs", type=int, default=int(os.environ.get("COMPARE_RUNS", "20")))
    ap.add_argument("--json", action="store_true")
    ap.add_argument("--tool", action="append", default=[], help="extra NAME=PATH entry")
    args = ap.parse_args()

    tools: list[tuple[str, str]] = []
    if args.jig.is_file():
        tools.append(("jig", str(args.jig.resolve())))
    else:
        print(f"warning: jig binary not found at {args.jig}", file=sys.stderr)
    for name in DEFAULT_TOOLS:
        p = shutil.which(name)
        if p:
            tools.append((name, p))
    for spec in args.tool:
        if "=" not in spec:
            ap.error("--tool expects NAME=PATH")
        name, path = spec.split("=", 1)
        if not Path(path).is_file():
            ap.error(f"tool not found: {path}")
        tools.append((name, path))

    results = []
    for name, path in tools:
        res = measure(name, path, args.runs)
        if res is not None:
            results.append(res)
    if args.json:
        print(json.dumps(results, indent=2))
        return 0
    print(f"{'tool':<8} {'version':<24} {'median_ms':>10} {'p95_ms':>9} {'exec_bytes':>12}")
    for r in results:
        size = str(r["executable_bytes"]) if r["executable_bytes"] is not None else "-"
        print(f"{r['name']:<8} {str(r['version']):<24} {r['median_ms']:>10} {r['p95_ms']:>9} {size:>12}")
    print(f"(n={args.runs} sequential `--version` runs per tool; auto-discovered tools listed only when installed)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
