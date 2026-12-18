# Verification

Run from the repository root with Zig 0.17.1, Python 3.9+, Node.js 22.18+ (plugin + codemode e2e, TypeScript SDK) and a POSIX host with PTYs, loopback sockets and sandbox support; the real-Chrome browser case is optional and skips when no Chrome/Chromium is found. The deprecated API scanner is vendored under `scripts/`, so no sibling checkout is required.

~~~bash
make check                  # formatting, deprecated API scan, architecture guard
zig build test --summary all
zig build test-core --summary all
zig build test -Doptimize=ReleaseSafe --summary all
zig build test -Doptimize=ReleaseSafe -Dsanitize-thread=true --summary all
zig build fuzz               # replay parser fuzz seeds
zig build fuzz -Doptimize=ReleaseSafe --fuzz=20000
zig build lib -Doptimize=ReleaseSafe --prefix zig-out/safe
zig build -Doptimize=ReleaseSafe --prefix zig-out/safe
python3 tests/e2e.py zig-out/safe/bin/jig
JIG_BIN=$PWD/zig-out/safe/bin/jig python3 -m unittest discover -s sdk/python/tests -v
JIG_BIN=$PWD/zig-out/safe/bin/jig node --test sdk/typescript/test/*.ts
make c-abi-smoke            # compile/run tests/c_abi_smoke.c against include/jig.h
python3 scripts/mutation_gate.py
make cross                  # five compile targets without installing
~~~

Use `make e2e` to build the ReleaseSafe binary and libjig into `zig-out/safe/` and run the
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

Zig tests live alongside implementation and are collected by [root.zig](../src/root.zig); `zig build test-core` runs only the kernel closure. Property tests use `src/support/proptest.zig` (SSE chunking invariance, JSON quote/parse/value round-trips, regex match bounds, session arena bounds across random histories). `scripts/mutation_gate.py` mutates six core paths on a temp copy and requires the targeted test to fail; `scripts/check_arch_ratchet.py` ratchets frontend `workerMain` debt (currently TUI only). The [runner](e2e.py) launches real processes against a [scripted provider](mock_provider.py) and a [stdio MCP server](mock_mcp.py). Unit coverage includes allocation-failure sweeps (`checkAllAllocationFailures`) for session parse/save and rewind planning/journal recovery, arena/ring byte bounds, SessionHost and EventLog concurrency tests (run under ThreadSanitizer in CI), and parser fuzz targets in [fuzz.zig](../src/fuzz.zig). See [CI](../docs/CI.md) for the full matrix.

| Area | Cases | What to check |
| --- | --- | --- |
| CLI and credentials | cli_basics, auth, custom_provider, oauth_login, oauth_pkce_login | Help, invalid options, file mode, masking, logout, environment fallback, hidden PTY input, `jig login` alias with stdin-piped key, non-TTY provider-required errors listing presets and configured custom providers, `--api-key` compatibility, custom provider login/config (`--base-url`, `--model`, `--api-key`, `--wire`, `providers.<name>` in config.json, Completions/Anthropic wire adapters), OAuth device flow (pending polling, token storage 0600, validation), OAuth authorization-code PKCE (S256 challenge, state verification, mismatch abort, token exchange, 0600 storage) |
| Model and loop | headless, cost_budget, anthropic_adapter, responses_adapter, goal_verifier, streaming_faults, multimodal_images, parallel_tools, parallel_subagents, nested_subagents, background_subagents, bench_optimizations | Output formats (including JSONL streamed `text_delta`/`thinking_delta` updates before `turn_end`), mid-run cost-budget stop before tool side effects, Messages response, OpenAI Responses API (SSE text+thinking, streamed function calls, plain JSON fallback, failure, image + degraded image), second turn after failed verification, shared Completions/Anthropic 429 retry, pre/post-delta stream drops, connect/idle/total timeouts, cancel shutdown, no duplicate side-effect tool, parallel read-only tool batching and explore sub-agents with ordered results, nested sub-agents to depth 2, background task start/poll/kill, multimodal OpenAI/Anthropic/ACP images & degradation, test-failure gate, `HTTP_PROXY`, repeated identical tool-call guard |
| State and audit | tool_loop_and_session, session_rewind, compaction_and_rewind, session_settings_resume, missing_credentials, http_session_settings, tui_settings_resume | Split tool arguments, file bytes, resume, CLI session list/search/rename/export, tamper rejection, HTTP rewind preflight conflicts, dry-run, double compaction + fork + rewind, session schema/settings hydration and isolation (A/B models/effort/mode, legacy v1, explicit flags one-shot), missing-credential history viewing and blocked turns (CLI/HTTP/TUI/RPC), HTTP settings persistence/restart/fork/read-only write failure/invalid ids, TUI settings persistence and restore. Zig tests cover conflict kinds, consecutive edits, binary bytes, partial-failure recovery across restart, unmapped legacy boundaries, read-only loading, hydrate precedence, transactional rollback, and transcript repair |
| Policy | permissions, policy_rules_and_trust, sandbox_helper | auto/yolo only (legacy modes rejected), auto workspace writes allowed and outside-workspace writes/privileged commands denied, yolo full access, protected credential read denial, `.git` metadata hard-denied for file and shell tools in every mode (file writes and shell redirection; harmless `--exclude-dir=.git`, `find -name .git -prune`, and `[ -d .git ]` allowed), target-aware catastrophic shell matching (allows `/tmp` cleanup, blocks root/home deletion, inspects `sh -c`), skill helper exception under `<agent-dir>/skills` with traversal/credential denial, user/project policy rules, legacy ask rule denial, path aliases, deny-first precedence, audit secret redaction, canonical workspace trust & hook re-confirmation, sandbox write confinement (temp roots containing the workspace are skipped; macOS grants only `mktemp` `tmp.*` entries via a narrow regex) and `--net on/off` network policy (Seatbelt/Landlock ABI ≥ 4), `--sandbox-net` flag validation |
| Extensions | mcp_deferred_and_hooks, http_mcp, mcp_resources, mcp_prompts, mcp_sampling, lsp_diagnostics, plugins, codemode, browser_tools, browser_real_chrome, web_tools, python_sdk, c_abi | Stdio & Streamable HTTP MCP (direct JSON, deferred SSE, `Mcp-Session-Id`, degradation, resources list/read, prompts list/get with argument schema, roots/list client reply, sampling/createMessage answered by the configured model, unsupported server request error, OAuth refresh grant), LSP diagnostics over a mock stdio server (auto-append after write/didChange, explicit tool, clean files, degradation, server request replies), JS/TS plugins (`.mjs` + `.ts`, errors, `--no-plugins`), sandboxed JS codemode (mediated multi-tool orchestration, Node `--permission` fs read block, recursion/policy denial, `--codemode` opt-in), browser automation over a mock CDP WebSocket server plus optional real headless Chrome (navigate/evaluate/text/screenshot/click/fill/wait form interaction, exceptions, path guard), hook denial in yolo, opt-in `web_search`/`web_fetch` (HTML parsing, URL decoding, SSRF redirect/private-host guards), Python `JigClient` SDK (auto/yolo safety, steering, images, session lifecycle), libjig C ABI via `FfiClient` (status, prompt events, auto/yolo safety, rewind) |
| Stdio | rpc, acp | Error recovery, invalid/legacy mode rejection, RPC busy rejection (`new_session`/`compact`/`set_mode`) and cancel, ACP rejection, cancel while a tool runs, repeated cancel, busy errors, and immediate next turn |
| Browser transport | server | HTML shell (search/rename/fork/export controls), token and Origin checks, validation, session search/title rename, per-session `max_cost` budget stop before tool side effects, SSE order and replay by header and query, health counters, Prometheus metrics + auth (sessions, turns, tool calls, tokens, cost), Markdown export, mid-turn steering queue (`queued: true`, 409 when full, cancel + queued follow-up completion). No browser automation or replay overflow test |
| Terminal | tui, tui_auto, tui_program_status, tui_settings_resume, tui_resume_picker, tui_queue_panel, tui_bash_mode, tui_login_logout, tui_history_compact | PTY rendering, prompt-free auto workspace write, OSC 7501 idle/working/done states, settings restore, `/resume` picker (preview fallback, metadata, filtering, arrow selection, workspace scope toggle, history replay, `/name`), fixed queued-prompt panel, `!` bash mode (direct shell execution, Backspace/Esc exit, no prompt glyph), `/login [provider]` and `/logout [provider]` (masked hidden key input, provider pickers, live agent credential/model update without restart, provider switch session persistence), compact resumed/live history (collapsed thinking with merged tool activity summary + preview, grouped explore/command/edit activity rows, Ctrl+O expansion). Zig tests cover terminal, Markdown (including closed/adaptive code fences), grouped tool rows, activity summaries, live tool attribution, and theme details |
| SDKs | python_sdk, c_abi, sdk/typescript | Python HTTP/SSE + RPC + FFI end-to-end, Node `node:test` unit + HTTP mock + RPC integration tests |

Test transformations in Zig. For new tools and protocol changes, exercise a real request, observe the terminal event or error and verify side effects. Register new cases in CASES and update this table. Use synthetic fixtures and keep raw captures private.

Performance snapshots use `./scripts/bench.sh` (`scripts/bench.py`) against the offline provider; see [performance](../docs/PERFORMANCE.md). See [planned regressions](../docs/PLAN.md).
