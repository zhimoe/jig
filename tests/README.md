# Verification

Run from the repository root with Zig 0.17.1, Python 3.9+ and a POSIX host with PTYs, loopback sockets and sandbox support. The deprecated API scanner is vendored under `scripts/`, so no sibling checkout is required.

~~~bash
make check                  # formatting, deprecated API scan, architecture guard
zig build test --summary all
zig build test-core --summary all
zig build test -Doptimize=ReleaseSafe --summary all
zig build test -Doptimize=ReleaseSafe -Dsanitize-thread=true --summary all
zig build fuzz               # replay parser fuzz seeds
zig build fuzz -Doptimize=ReleaseSafe --fuzz=20000
zig build lib -Doptimize=ReleaseSafe --prefix zig-out-safe
zig build -Doptimize=ReleaseSafe --prefix zig-out-safe
python3 tests/e2e.py zig-out-safe/bin/jig
JIG_BIN=$PWD/zig-out-safe/bin/jig python3 -m unittest discover -s sdk/python/tests -v
make c-abi-smoke            # compile/run tests/c_abi_smoke.c against include/jig.h
python3 scripts/mutation_gate.py
make cross                  # five compile targets without installing
~~~

Use `make e2e` to build the ReleaseSafe binary and libjig into `zig-out-safe/` and run the
suite; `make e2e-sdk` also runs the Python SDK unittests (HTTP/SSE, RPC, and `FfiClient`).
E2E scans every child's stderr/PTY output for allocator leak reports; ReleaseFast builds
emit no leak report, so use the ReleaseSafe binary for leak coverage. Direct Python runs
use an existing executable. Start with the last RUN line to reproduce a failure.

~~~bash
python3 tests/e2e.py --list
python3 tests/e2e.py --only rpc --only acp
python3 tests/e2e.py ./zig-out/bin/jig --only server
~~~

Cases execute sequentially with separate temporary homes and workspaces. Child processes inherit only basic execution and locale settings. Keep Python assertions enabled. PTY timing and kernel sandbox support can affect results. Cross-target compilation gives no runtime coverage.

## Coverage map

Zig tests live alongside implementation and are collected by [root.zig](../src/root.zig); `zig build test-core` runs only the kernel closure. Property tests use `src/support/proptest.zig` (SSE chunking invariance, JSON quote/parse/value round-trips, regex match bounds, session arena bounds across random histories). `scripts/mutation_gate.py` mutates six core paths on a temp copy and requires the targeted test to fail; `scripts/check_arch_ratchet.py` ratchets frontend `workerMain`/`approval.Gate` debt (currently TUI only). The [runner](e2e.py) launches real processes against a [scripted provider](mock_provider.py) and a [stdio MCP server](mock_mcp.py). Unit coverage includes allocation-failure sweeps (`checkAllAllocationFailures`) for session parse/save and rewind planning/journal recovery, arena/ring byte bounds, approval-gate and EventLog concurrency tests (run under ThreadSanitizer in CI), and parser fuzz targets in [fuzz.zig](../src/fuzz.zig). See [CI](../docs/CI.md) for the full matrix.

| Area | Cases | What to check |
| --- | --- | --- |
| CLI and credentials | cli_basics, auth | Help, invalid options, file mode, masking, logout, environment fallback, hidden PTY input |
| Model and loop | headless, anthropic_adapter, goal_verifier, streaming_faults, multimodal_images, bench_optimizations | Output formats, Messages response, second turn after failed verification, shared Completions/Anthropic 429 retry, pre/post-delta stream drops, connect/idle/total timeouts, cancel shutdown, no duplicate side-effect tool, multimodal OpenAI/Anthropic/ACP images & degradation, test-failure gate, `HTTP_PROXY` |
| State and audit | tool_loop_and_session, session_rewind, compaction_and_rewind | Split tool arguments, file bytes, resume, tamper rejection, HTTP rewind preflight conflicts, dry-run, double compaction + fork + rewind. Zig tests cover conflict kinds, consecutive edits, binary bytes, partial-failure recovery across restart, unmapped legacy boundaries, and read-only loading |
| Policy | permissions, policy_rules_and_trust, sandbox_helper | Workspace writes in four headless modes, user/project policy rules, path aliases, deny-first precedence, non-interactive ask denial, audit secret redaction, canonical workspace trust & hook re-confirmation, sandbox write confinement |
| Extensions | mcp_deferred_and_hooks, http_mcp, python_sdk, c_abi | Stdio & Streamable HTTP MCP (direct JSON, deferred SSE, `Mcp-Session-Id`, degradation), hook denial in yolo, Python `JigClient` SDK (permissions, images, session lifecycle), libjig C ABI via `FfiClient` (status, prompt events, approval, rewind) |
| Stdio | rpc, acp | Error recovery, RPC busy rejection (`new_session`/`compact`/`set_mode`) and cancel, ACP rejection, cancel while waiting for approval, stale approvals, repeated cancel, busy errors, and immediate next turn |
| Browser transport | server | HTML shell, token and Origin checks, validation, SSE order and replay by header and query. No browser automation or replay overflow test |
| Terminal | tui, tui_approval | PTY rendering and approval. Zig tests cover terminal, Markdown and theme details |

Test transformations in Zig. For new tools and protocol changes, exercise a real request, observe the terminal event or error and verify side effects. Register new cases in CASES and update this table. Use synthetic fixtures and keep raw captures private.

See [planned regressions](../docs/PLAN.md).
