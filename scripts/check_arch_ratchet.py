#!/usr/bin/env python3
"""Architecture debt ratchet for jig frontends.

The layer guard (`check_arch.py`) forbids wrong-way imports. This ratchet
tracks duplicated worker/approval orchestration that should live in
`src/agent/host.zig`: a frontend may not add new `workerMain` loops or
`approval.Gate` fields beyond the checked-in baseline. Existing debt (the
TUI's UI-owned loop) is recorded in `scripts/arch_ratchet_baseline.json`
and can only shrink; run with `--update` after paying down debt.

Metric definitions (matched on comment/string-masked Zig source):
  worker_main_defs      number of `fn workerMain` definitions
  approval_gate_fields  number of `approval_mod.Gate` references
"""

from __future__ import annotations

import argparse
import json
import os
import re
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from check_arch import ROOT, SRC, code_mask, rel_path  # noqa: E402

BASELINE_PATH = os.path.join(ROOT, "scripts", "arch_ratchet_baseline.json")
METRICS = {
    "worker_main_defs": re.compile(r"\bfn\s+workerMain\b"),
    "approval_gate_fields": re.compile(r"\bapproval_mod\s*\.\s*Gate\b"),
}


def scan() -> dict[str, dict[str, int]]:
    result: dict[str, dict[str, int]] = {}
    frontends = os.path.join(SRC, "frontends")
    for dirpath, _, filenames in os.walk(frontends):
        for filename in sorted(filenames):
            if not filename.endswith(".zig"):
                continue
            path = os.path.join(dirpath, filename)
            with open(path, "r", encoding="utf-8") as fh:
                mask = code_mask(fh.read())
            counts = {}
            for name, pattern in METRICS.items():
                n = len(pattern.findall(mask))
                if n:
                    counts[name] = n
            if counts:
                result[rel_path(path)] = counts
    return result


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--update", action="store_true", help="rewrite the baseline from current sources")
    args = parser.parse_args()

    current = scan()
    if args.update:
        payload = {
            "version": 1,
            "description": "Maximum allowed workerMain/approval.Gate occurrences per frontend file; may only decrease.",
            "metrics": current,
        }
        with open(BASELINE_PATH, "w", encoding="utf-8") as fh:
            json.dump(payload, fh, indent=2, sort_keys=True)
            fh.write("\n")
        print(f"ratchet baseline updated: {len(current)} files")
        return 0

    if not os.path.isfile(BASELINE_PATH):
        print(f"ratchet baseline missing: {BASELINE_PATH} (run with --update)", file=sys.stderr)
        return 1
    with open(BASELINE_PATH, "r", encoding="utf-8") as fh:
        baseline = json.load(fh).get("metrics", {})

    violations: list[str] = []
    slack: list[str] = []
    files = sorted(set(current) | set(baseline))
    for rel in files:
        cur = current.get(rel, {})
        base = baseline.get(rel, {})
        for name in sorted(set(cur) | set(base)):
            c = cur.get(name, 0)
            b = base.get(name, 0)
            if c > b:
                violations.append(f"{rel}: {name} increased from {b} to {c}")
            elif c < b:
                slack.append(f"{rel}: {name} decreased from {b} to {c} (run --update to tighten)")

    if violations:
        print("architecture ratchet violations:", file=sys.stderr)
        for item in violations:
            print(f"  {item}", file=sys.stderr)
        return 1
    if slack:
        print("architecture ratchet baseline can be tightened:", file=sys.stderr)
        for item in slack:
            print(f"  {item}", file=sys.stderr)
        return 1
    print(f"arch ratchet ok: {files} frontend files within baseline")
    return 0


if __name__ == "__main__":
    sys.exit(main())
