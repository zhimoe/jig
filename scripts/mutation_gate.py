#!/usr/bin/env python3
"""Targeted mutation gate for jig.

Applies a small set of hand-written source mutations to a temporary copy of
`src/` and verifies that the matching targeted test kills each one. A mutation
that survives means the regression test is no longer sensitive to the bug it
was written for. Nothing in the working tree is modified.

Run: python3 scripts/mutation_gate.py [--only ID] [--quiet] [--keep-cache]
"""

from __future__ import annotations

import argparse
import os
import shutil
import subprocess
import sys
import tempfile
import time
from dataclasses import dataclass

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


@dataclass(frozen=True)
class Mutation:
    id: str
    file: str
    old: str
    new: str
    test_filter: str


MUTATIONS = [
    Mutation(
        id="sse_crlf",
        file="src/provider/sse.zig",
        old='const line = std.mem.trimEnd(u8, rest[0..i], "\\r");',
        new="const line = rest[0..i];",
        test_filter="Parser",
    ),
    Mutation(
        id="session_rewind_preflight",
        file="src/agent/session.zig",
        old="if (!std.mem.eql(u8, disk, entry.expected)) {",
        new="if (false and !std.mem.eql(u8, disk, entry.expected)) {",
        test_filter="rewind preflight detects",
    ),
    Mutation(
        id="session_parse_oom_mask",
        file="src/agent/session.zig",
        old=(
            "        const v = json.parse(ta, raw) catch |err| switch (err) {\n"
            "            error.OutOfMemory => return error.OutOfMemory,\n"
            "            else => return error.InvalidSession,\n"
            "        };"
        ),
        new="        const v = json.parse(ta, raw) catch return error.InvalidSession;",
        test_filter="session parse is allocation-failure safe",
    ),
    Mutation(
        id="policy_deny_first",
        file="src/coding/policy.zig",
        old="if (candidate.decision.rank() > cur.decision.rank()) {",
        new="if (candidate.decision.rank() < cur.decision.rank()) {",
        test_filter="policy rule precedence",
    ),
    Mutation(
        id="mcp_non_object_guard",
        file="src/coding/mcp.zig",
        old="    if (servers != .object) return &.{};\n",
        new="",
        test_filter="mcp config parsing rejects non-object",
    ),
    Mutation(
        id="regex_findall_end",
        file="src/coding/regex.zig",
        old="try out.append(a, .{ .start = pos + m.start, .end = pos + m.end });",
        new="try out.append(a, .{ .start = pos + m.start, .end = pos + m.start });",
        test_filter="regex findAll returns",
    ),
]


def copy_tree(dst: str) -> None:
    shutil.copytree(os.path.join(ROOT, "src"), os.path.join(dst, "src"))
    for name in ("build.zig", "build.zig.zon"):
        shutil.copy2(os.path.join(ROOT, name), os.path.join(dst, name))


def run_filtered_test(cwd: str, test_filter: str, timeout: int = 180) -> tuple[int, str]:
    cmd = ["zig", "build", "test", f"-Dtest-filter={test_filter}", "--summary", "none"]
    try:
        proc = subprocess.run(
            cmd,
            cwd=cwd,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            timeout=timeout,
        )
        return proc.returncode, proc.stdout
    except subprocess.TimeoutExpired as exc:
        return 124, (exc.stdout or "") + "\n[mutation gate] test timed out"


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--only", action="append", help="run only the named mutation id")
    parser.add_argument("--quiet", action="store_true", help="only print failures and summary")
    parser.add_argument("--timeout", type=int, default=180, help="per-test timeout in seconds")
    args = parser.parse_args()

    selected = [m for m in MUTATIONS if not args.only or m.id in args.only]
    if not selected:
        print(f"no mutations matched {args.only}", file=sys.stderr)
        return 1

    with tempfile.TemporaryDirectory(prefix="jig-mutations-") as work:
        copy_tree(work)

        # Validate that every targeted test passes on the unmutated copy and
        # that each search string is unique in its source file.
        unique_filters: list[str] = []
        for mut in selected:
            if mut.test_filter not in unique_filters:
                unique_filters.append(mut.test_filter)
        if not args.quiet:
            print(f"baseline: checking {len(unique_filters)} targeted test filter(s)...")
        started = time.monotonic()
        for test_filter in unique_filters:
            code, output = run_filtered_test(work, test_filter, args.timeout)
            if code != 0:
                print(f"baseline test '{test_filter}' failed (exit {code}):\n{output}", file=sys.stderr)
                return 1
        if not args.quiet:
            print(f"baseline ok in {time.monotonic() - started:.1f}s")

        survived: list[str] = []
        for mut in selected:
            path = os.path.join(work, mut.file)
            with open(path, "r", encoding="utf-8") as fh:
                original = fh.read()
            count = original.count(mut.old)
            if count != 1:
                print(
                    f"mutation {mut.id}: expected exactly one match in {mut.file}, found {count}",
                    file=sys.stderr,
                )
                return 1
            mutated = original.replace(mut.old, mut.new, 1)
            with open(path, "w", encoding="utf-8") as fh:
                fh.write(mutated)
            t0 = time.monotonic()
            try:
                code, output = run_filtered_test(work, mut.test_filter, args.timeout)
            finally:
                with open(path, "w", encoding="utf-8") as fh:
                    fh.write(original)
            elapsed = time.monotonic() - t0
            if code == 0:
                survived.append(mut.id)
                print(f"SURVIVED {mut.id} ({mut.test_filter}) in {elapsed:.1f}s")
            else:
                if not args.quiet:
                    reason = "timeout" if code == 124 else f"exit {code}"
                    print(f"killed {mut.id} ({mut.test_filter}) in {elapsed:.1f}s [{reason}]")

        if survived:
            print(f"mutation gate failed: {len(survived)} mutant(s) survived: {', '.join(survived)}", file=sys.stderr)
            return 1
        print(f"mutation gate ok: {len(selected)}/{len(selected)} mutations killed")
        return 0


if __name__ == "__main__":
    sys.exit(main())
