# CI and verification

CI runs the same commands you can run locally; nothing depends on a sibling checkout
(the deprecated-API scanner is vendored under `scripts/`).

## Local commands

```bash
make check                 # zig fmt --check, deprecated-API scan, architecture guard
zig build test             # unit tests (Debug, std.testing.allocator leak checks)
zig build test-core        # kernel-only tests (no TUI/frontends)
zig build test -Doptimize=ReleaseSafe
zig build -Doptimize=ReleaseSafe --prefix zig-out/safe
zig build lib -Doptimize=ReleaseSafe --prefix zig-out/safe
python3 tests/e2e.py zig-out/safe/bin/jig   # asserts stderr/PTY has no leak reports
JIG_BIN=$PWD/zig-out/safe/bin/jig python3 -m unittest discover -s sdk/python/tests -v
cd sdk/typescript && JIG_BIN=$PWD/../../zig-out/safe/bin/jig node --test test/*.test.ts
zig build test -Doptimize=ReleaseSafe -Dsanitize-thread=true --summary all
zig build fuzz             # replay inline fuzz seeds
zig build fuzz -Doptimize=ReleaseSafe --fuzz=20000   # search inputs
zig build lib              # build libjig shared library + include/jig.h
make c-abi-smoke           # compile/run tests/c_abi_smoke.c
python3 scripts/mutation_gate.py
./scripts/cross.sh         # cross-target compile check (never overwrites zig-out/bin/jig)
./scripts/bench.sh         # offline benchmark snapshot
make compare               # startup/footprint + full-task comparison harness
```

`make e2e` builds the ReleaseSafe binary into `zig-out/safe/` so `zig-out/bin/jig`
remains available for ReleaseFast benchmarks. All outputs stay under `zig-out/`;
cross-target release binaries go to `zig-out/<target>/` (for example
`make dist TARGET=x86_64-windows`). `make fuzz`, `make tsan`, `make arch`,
and `make e2e-sdk` wrap the commands above.

## CI matrix (`.github/workflows/ci.yml`)

| Job | What it runs |
| --- | --- |
| `checks` | `zig fmt --check src/ build.zig`, `scripts/check_deprecated.py src`, `scripts/check_arch.py`, `scripts/check_arch_ratchet.py`, `zig build test-core` |
| `unit` | Debug and ReleaseSafe `zig build test` on Linux, macOS, Windows |
| `e2e` | ReleaseSafe binary + libjig, `tests/e2e.py` with stderr/PTY leak assertions, C header smoke test, Python SDK unittests incl. `FfiClient` (Linux, macOS) |
| `typescript` | ReleaseFast binary + Node 24, `sdk/typescript` unit and RPC integration tests (`node --test test/*.ts`) |
| `tsan` | ReleaseSafe `zig build test -Dsanitize-thread=true` on Linux and macOS |
| `fuzz` | seed replay + `zig build fuzz -Doptimize=ReleaseSafe --fuzz=20000` |
| `mutation` | `scripts/mutation_gate.py` (six targeted mutations on a temp copy must be killed) |
| `binaries` | Builds ReleaseFast binaries for `aarch64-macos` (macOS arm64), `x86_64-linux` (Linux x64), and `x86_64-windows` (Windows x64), verifies each artifact, and uploads `jig-macos-arm64` / `jig-linux-x64` / `jig-windows-x64` |
| `cross` | `scripts/cross.sh` over five targets |

`.github/workflows/fuzz.yml` runs a longer fuzz pass nightly (default 500,000
iterations per target, overridable via `workflow_dispatch`). Zig 0.17.1's build
runner takes an iteration budget for `--fuzz=N`, not a duration; the PR run is
kept short and the nightly run long.

## Leak and memory checks

- **Unit tests**: `std.testing.allocator` catches leaks, double free, and UAF.
  `Session.parseStored`, `Session.save`, rewind planning, and rewind
  journal/recovery are exercised through `std.testing.checkAllAllocationFailures`
  (or a `FailingAllocator` sweep for the result-returning rewind API) so partial
  OOM paths free everything and do not mask `OutOfMemory` as `InvalidSession`.
- **Arena bounds**: `Session` keeps message history in a swappable `messages_arena`;
  `syncMessages` clones into a fresh arena and frees the previous snapshot, so
  long sessions do not grow quadratically. Tests assert repeated syncs keep capacity
  bounded across random histories, saves do not grow the session arena, loaded session
  capacity stays within a bound, and the server `EventLog` ring retains at most
  `max_events` frames with bounded payload bytes.
- **E2E leaks**: `tests/e2e.py` scans every captured stderr and PTY buffer for
  `memory address 0x… leaked:`, `memory leaked`, and Zig's
  `SafeAllocator): leaked [addr: …]` format, and fails the case; the Python
  `RpcSession` / `AsyncRpcSession` read child stderr on close and raise
  `JigProcessError` if a leak report appears. ReleaseFast emits no leak report,
  which is why CI runs E2E against ReleaseSafe.
- **TSan**: concurrency tests cover the SessionHost worker/queue lifecycle,
  the server EventLog publish/read/replay ring, and cross-thread cancellation.
- **Fuzzing** (`src/fuzz.zig`): provider SSE parser, JSON parse/clone/quote
  helpers, bounded regex engine, terminal escape/key/mouse/paste decoder, stored
  session loader (including migration/rewind journal fields), and MCP SSE/config
  parsers. Each target uses `std.testing.allocator` and bounded input sizes.
- **Property tests**: seeded generators in `src/support/proptest.zig` exercise SSE
  chunking invariance, JSON string/value round-trips, regex bounds/ordering, and
  random session histories in `zig build test`.
- **Architecture ratchet & mutation gate**: `scripts/check_arch_ratchet.py` caps
  frontend `workerMain` occurrences at the baseline; the mutation
  gate copies `src/` to a temp dir, applies six semantic mutations (SSE CRLF,
  rewind preflight, session OOM masking, policy deny-first, MCP non-object guard,
  regex findAll ranges), and requires the matching targeted test to fail.
- **C ABI / SDK FFI**: `zig build lib` produces `libjig` + `include/jig.h`;
  `tests/c_abi_smoke.c` compiles against the header, e2e covers `FfiClient`
  events/auto-yolo safety/rewind, and `sdk/python/tests/test_ffi.py` exercises the Python
  ctypes binding.
- **Plugins, codemode & LSP**: e2e exercises a mock stdio LSP server
  (didOpen/didChange, server requests, degradation), `.mjs`/`.ts` plugin
  harnesses, and the Node `--permission` codemode sandbox through Node 24
  (installed in the e2e CI job); `--no-plugins` disables plugin discovery and
  `--codemode` opts into the orchestration tool.
