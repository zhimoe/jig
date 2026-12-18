# AGENTS.md

`jig` is a Zig 0.17.1 coding agent: provider gateway → agent runtime → tools/policy → interfaces (TUI, Web, CLI, RPC, ACP).

## Rules

- Zig 0.17.1 only. See `docs/ZIG-0.17.md`; run `zig fmt --check src/` and `python3 scripts/check_deprecated.py src` before finishing.
- Keep layers honest: `src/agent.zig` owns the loop; interfaces (`tui.zig`, `server.zig`, `rpc.zig`, `acp.zig`, `cli.zig`) never reimplement agent logic.
- Ownership: response content lives in the Agent arena; step-scoped tool output is copied before the step arena is freed. Never copy an `ArenaAllocator` before its allocations finish.
- Every new tool or protocol path needs a test in `zig build test` or `tests/e2e.py`; protocol changes update the Web UI/RPC/ACP docs.
- Do not claim a task passed unless the check actually ran and passed. Report failures with output.
- Keep `zig-out/bin/jig` built with `-Doptimize=ReleaseFast` for benchmarks; use `zig build check` for cross-targets (never overwrite the native binary).
- No personal paths, secrets, or API keys in code, tests, or docs. Redact tool output before logging or displaying.

## Verification

```bash
zig fmt src/
python3 scripts/check_deprecated.py src
python3 scripts/check_arch.py
python3 scripts/check_arch_ratchet.py
zig build test
zig build test-core
zig build -Doptimize=ReleaseSafe --prefix zig-out/safe
zig build lib -Doptimize=ReleaseSafe --prefix zig-out/safe
python3 tests/e2e.py zig-out/safe/bin/jig
JIG_BIN=$PWD/zig-out/safe/bin/jig python3 -m unittest discover -s sdk/python/tests -v
make c-abi-smoke
python3 scripts/mutation_gate.py
zig build fuzz
zig build test -Doptimize=ReleaseSafe -Dsanitize-thread=true --summary all
zig build -Doptimize=ReleaseFast
for t in x86_64-windows x86_64-linux aarch64-linux aarch64-macos x86_64-macos; do zig build check -Dtarget=$t; done
```

E2E leak assertions require the ReleaseSafe binary (`zig-out/safe/bin/jig`); keep `zig-out/bin/jig` as ReleaseFast for benchmarks. Architecture boundaries are enforced by `scripts/check_arch.py` (`zig build arch`) plus `scripts/check_arch_ratchet.py`: kernel/sdk/lib never import frontends or TUI, frontends share `src/agent/host.zig` for turn orchestration, and the Python SDK stays standard-library only. C ABI changes must update `include/jig.h`, `src/lib.zig`, the C smoke test, and the SDK FFI tests together.
