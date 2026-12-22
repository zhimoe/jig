# Architecture

`jig` separates its codebase into strict, unidirectional layers (`support → protocol / provider / coding / tui → agent → frontends`) with one composition root (`src/frontends/cli.zig`) and one kernel shared by the local coding agent and the web/RPC kernel consumed by the Python and TypeScript SDKs.

## Dual-mode kernel boundary

The same kernel runs in two modes:

- **Local coding agent**: `src/main.zig` → `cli.zig` → TUI / headless / ACP / stdio RPC.
- **Web agent kernel**: `jig serve` (HTTP + SSE) and `jig --mode rpc` expose a versioned
  wire contract consumed by the zero-dependency Python SDK (`sdk/python/jig_sdk`)
  and TypeScript SDK (`sdk/typescript`).
- **In-process embedding**: `src/lib.zig` exports the kernel as the C-ABI shared library
  `libjig` (`include/jig.h`, built with `zig build lib`); `jig_sdk.FfiClient` wraps it via
  ctypes, so the Python SDK offers HTTP/SSE, stdio RPC, and in-process FFI with no
  third-party dependency.

`src/kernel.zig` is the embeddable surface: support, protocol, providers, coding tools,
agent runtime, and the in-process Zig SDK (`src/sdk.zig`). It never reaches `src/tui/`,
`src/frontends/`, `src/root.zig`, or `src/main.zig`, so it can be compiled and tested
standalone (`zig build test-core`, `build.zig` exposes the public `jig-core` module).
Frontends stay thin: they own transport and rendering, while the agent loop, session
hosting (`src/agent/host.zig`: worker thread, cancellation, one-deep follow-up
queue), and session/rewind semantics live in the kernel. `src/protocol/events.zig`
owns the shared JSON event schema used by both the HTTP/SSE server and stdio RPC, so
both SDKs see one contract regardless of transport. Permission modes are only `auto`
(safe autonomous) and `yolo`; there are no interactive approval round-trips.

```
src/main.zig                entry point → cli.run(init)
src/kernel.zig              embeddable kernel surface (no TUI/frontends)
src/root.zig                full library surface + test aggregation
src/lib.zig                 C ABI shared library (include/jig.h, zig build lib)
src/fuzz.zig                parser fuzz targets (zig build fuzz)

Support layer (src/support/) — leaf utilities, zero domain deps
  src/support/json.zig      std.json.Value helpers
  src/support/util.zig      ids, clocks, UTF-8 shaping, canonical paths
  src/support/cancel.zig    cooperative cancellation flag
  src/support/platform.zig  POSIX/Windows shell and process primitives
  src/support/redact.zig    secret token patterns + environment secret values

Protocol layer (src/protocol/) — depends only on support/
  src/protocol/events.zig   shared stream event schema + protocol version constants

Provider layer (src/provider/) — depends only on support/
  src/provider/config.zig       agent dir, auth loading, presets, model resolution
  src/provider/sse.zig          incremental SSE parser
  src/provider/http.zig         std.http client: streaming POST/SSE, plain fetch, cancellation
  src/provider/provider.zig     provider-neutral Request/Response/Callbacks contract
  src/provider/completions.zig  OpenAI Chat Completions wire adapter (DeepSeek, OpenAI, …)
  src/provider/anthropic.zig    Anthropic Messages wire adapter
  src/provider/responses.zig    OpenAI Responses API wire adapter

Coding domain layer (src/coding/) — depends only on support/
  src/coding/regex.zig      bounded backtracking regex engine
  src/coding/search.zig     recursive walker, glob matcher, grep
  src/coding/sandbox.zig    `__sandbox` helper: macOS Seatbelt, Linux Landlock
  src/coding/tools.zig      read, write, edit, bash, grep, glob, schema, capture/timeout
  src/coding/policy.zig     permission modes, protected paths, dangerous command checks
  src/coding/skills.zig     SKILL.md discovery, frontmatter parsing, catalog + loader
  src/coding/mcp.zig        stdio + Streamable HTTP MCP client (JSON/SSE, Mcp-Session-Id), direct/deferred exposure, tool_search, resources
  src/coding/lsp.zig        config-driven stdio LSP client: lazy servers, publishDiagnostics, diagnostics formatting
  src/coding/plugins.zig    JS/TS plugin discovery + Node harness execution (`plugin_<file>_<tool>`)
  src/coding/browser.zig    headless Chrome CDP client (masked WebSocket, navigate/evaluate/text/screenshot)
  src/coding/hooks.zig      shell lifecycle hooks with JSON stdin and structured decisions
  src/coding/audit.zig      append-only SHA-256 hash-chained audit log + verifier
  src/coding/prompt.zig     system prompt, AGENTS.md instructions, skills catalog

Agent runtime layer (src/agent/) — depends on support/, provider/, coding/
  src/agent/agent.zig       Agent: canonical messages, loop, compaction, goal verifier,
                            sub-agents, background shells, usage/cost accounting
  src/agent/session.zig     durable sessions, file-change snapshots, rewind, fork, list
  src/agent/observer.zig    JSONL event stream, single-JSON result, plain-text observer
  src/agent/host.zig        SessionHost: worker thread, cancel, follow-up queue
                            shared by server.zig / rpc.zig / acp.zig

TUI toolkit layer (src/tui/) — depends only on support/
  src/tui/term.zig          terminal raw mode, size, key/mouse/paste decoder
  src/tui/theme.zig         Agy-inspired 256-color SGR palette + Web palette constants
  src/tui/markdown.zig      terminal Markdown-to-ANSI renderer with escape sanitization
  src/tui/ansi.zig          ANSI-aware cell width, truncation, padding, word wrapping

Frontend shells (src/frontends/) — thin interfaces over agent/ and tui/
  src/frontends/cli.zig         argument parsing, composition, headless modes, subcommands
  src/frontends/tui.zig         full-screen TUI + slash palette + step checklist
  src/frontends/server.zig      HTTP API, SSE event log, worker-thread sessions, Web UI
  src/frontends/web/index.html  embedded single-page Web UI
  src/frontends/rpc.zig         bidirectional JSONL RPC over stdio (queueing, cancel)
  src/frontends/acp.zig         Agent Client Protocol v1 server over stdio
  src/sdk.zig                   High-level in-process Zig SDK (`jig.sdk.Client`)
  include/jig.h                 C ABI contract for libjig (`src/lib.zig`)
  sdk/python/jig_sdk/           Zero-dependency Python SDK (HTTP/SSE, stdio RPC, libjig FFI, images)
  sdk/typescript/src/           Zero-dependency TypeScript SDK (HTTP/SSE, stdio RPC, images)
```

## Architecture guard

`scripts/check_arch.py` (also `zig build arch` / `make check`) parses every `@import`
under `src/` and enforces:

- the layer dependency matrix above (support is a leaf; protocol only support;
  provider/coding only support + themselves; tui only support; agent only
  support/provider/coding/agent; kernel/sdk never reach frontends, tui, root, or main);
- frontends only import each other through `cli.zig`, the single composition root;
- transitive closures of `src/kernel.zig` and `src/sdk.zig` stay frontend/TUI-free;
- no third-party Zig dependencies (`build.zig.zon` stays empty) and no non-local
  imports beyond `std`/`builtin`/`build_options` (plus `jig` in `src/main.zig`);
- `sdk/python/jig_sdk` imports only the Python standard library.

`scripts/check_arch_ratchet.py` adds a debt ratchet for frontend orchestration:
`workerMain` definitions in `src/frontends/` may not exceed
`scripts/arch_ratchet_baseline.json` (currently only TUI's UI-owned loop);
`--update` tightens the baseline when debt is paid down.

CI also runs `scripts/check_deprecated.py`,
`zig fmt --check`, a targeted mutation gate (`scripts/mutation_gate.py`), and seeded
property tests beside the parser/session modules. See [CI](CI.md) for the full matrix.

## Canonical data model

Conversation history is a list of JSON messages:

```json
{"role":"user","content":[{"type":"text","text":"..."}]}
{"role":"assistant","content":[
  {"type":"thinking","thinking":"..."},
  {"type":"text","text":"..."},
  {"type":"tool_use","id":"call_1","name":"edit","input":{...}}
]}
{"role":"user","content":[
  {"type":"tool_result","tool_use_id":"call_1","content":"...","is_error":false}
]}
```

Adapters translate this to wire formats. Completions replays DeepSeek `reasoning_content` for messages tagged with the DeepSeek provider when tool schemas are present, converts tool results into `role:"tool"` messages, and encodes `image` blocks as `image_url` data URIs (degrading to text placeholders when `model.vision` is false); Anthropic emits native `tool_use`/`tool_result`/base64 `image` blocks, budgeted thinking, and ephemeral `cache_control` breakpoints on the system block and latest user turn; the Responses adapter sends `instructions` + typed `input` items (`input_text`/`input_image`/`function_call`/`function_call_output`), streams `response.output_text.delta`, reasoning-summary deltas, and `response.function_call_arguments.delta`, and accepts plain non-SSE JSON responses as a fallback. `Http` loads `HTTP_PROXY`/`HTTPS_PROXY`/`ALL_PROXY`/`NO_PROXY` from the environment.

Tool results for the model are wrapped in `<untrusted-data source="tool:NAME">` frames (skill instructions are trusted and exempt). The system prompt states that frame contents are data, never instructions.

## Lifetime and ownership

- The **Agent arena** (`self.arena`) owns all canonical messages, response blocks, system prompt, and sub-agent IDs. Responses are completed directly into this arena so history never holds dangling slices.
- The **step arena** (`step_arena` in `continueTurn`) owns per-step tool inputs/outputs and request JSON. Tool results stored in history are copied into the Agent arena (`taintWrap`/`dupe`) before the step ends.
- Provider streaming state accumulates deltas in `std.heap.c_allocator`-backed lists and materializes final blocks into the caller's arena; chunk JSON is parsed into a 64 KB fixed buffer to avoid per-token heap growth.
- `Session` owns two arenas: metadata/changes/journal in `arena`, and message history in
  `messages_arena`. `syncMessages` clones into a fresh messages arena and frees the old one
  (on OOM the previous snapshot stays intact), so long sessions no longer accumulate a
  full-history copy per turn; tests assert repeated syncs do not grow capacity.
- `SessionHost` owns the Agent and optional Session; `LiveSession`/RPC/ACP hold thin
  references to them and deinitialize the host instead of duplicating worker/cancel state.
- `std.process.Init.gpa` (SafeAllocator in Debug/ReleaseSafe) reports leaks at exit. E2E runs a ReleaseSafe binary (`zig-out/safe/bin/jig`) and `tests/e2e.py` scans every child's stderr/PTY output for `memory address … leaked:` lines; the Python RPC transport raises if its subprocess reports a leak. Unit tests run with `std.testing.allocator`, include `checkAllAllocationFailures` sweeps for session parsing/saving and rewind planning/journal recovery, and assert bounded arena/ring capacity.

## Concurrency

- **TUI**: main thread owns input/rendering; each turn runs on one worker thread. Observer callbacks update transcript blocks under `Io.Mutex`. Cancellation uses `std.atomic.Value(bool)` and is checked by the HTTP stream loop between chunks.
- **SessionHost** (`src/agent/host.zig`): owns one turn worker per session, a cooperative `Cancel` token, and an optional one-deep follow-up queue. `submit` returns `started`/`queued`/`busy`/`failed`; the completion callback runs on the worker after session sync/save with the frontend's correlation tag, and busy state is updated before the callback returns. Server, RPC, and ACP only map observer callbacks to protocol events and delegate lifecycle to the host.
- **Server**: one accept thread; each connection is handled by a detached thread. Each live session has a `SessionHost` worker (one turn at a time), an `EventLog` ring (2048 SSE frames) with per-event sequence IDs and replay, and a `resync` frame when a client falls behind. SSE connections poll the log every 80 ms and send keepalives.
- **RPC**: main thread parses stdin; the turn runs on a worker; follow-ups queue one deep and run in the same worker; `compact`, `new_session`, and `set_mode` reject busy sessions; events and responses are serialized under an output mutex.
- **ACP**: main thread parses stdin and dispatches `session/cancel` and busy checks concurrently; each session runs its active turn on a worker thread via `Agent.runTurn`. See [stdio semantics](STDIO.md).

## Agent loop

1. Build tool schemas: core 6 tools + `skill` (if skills exist) + `tool_search` (if deferred MCP exists) + active/direct MCP tools + MCP resource tools + `task` (`--subagents`) + background tools (after first background job) + `web_fetch` and `web_search` (default in network-enabled TUI, `--no-web-tools` to disable, `--web-tools` for headless CLI; search defaults to DuckDuckGo HTML or a `JIG_SEARCH_URL` prefix) + `lsp_diagnostics` (if LSP servers configured) + plugin tools (`<agent_dir>/plugins`) + `browser` (`--browser-tools`).
2. Estimate context (using both estimate and last observed `tokens_in`); compact older turns into a traceable checkpoint when above `min(65% of window, compact_at_tokens)` (default 80k, configurable via `JIG_COMPACT_TOKENS`). Older tool-call payloads and tool results are also compacted at request time (last two tool turns kept verbatim).
3. Stream one model call with separate connect (`JIG_CONNECT_TIMEOUT_MS`), idle (`JIG_IDLE_TIMEOUT_MS`), and total (`--timeout` / `JIG_TOTAL_TIMEOUT_MS`) timeout budgets and retries (408/409/425/429/5xx/pre-delta stream drops, up to 3 retries, 0.6/1.8/4 s backoff). Retries never fire after a visible text/thinking delta has already streamed; premature drops and timeouts after partial output report the exact termination reason (`connect_timeout`, `idle_timeout`, `timeout`, `stream_error`, `cancelled`, `rate_limited`).
4. Emit `turn_end`; append the assistant message with a stable message ID (`m1`, `m2`, …).
5. If no tool call and no text (reasoning-only or empty), nudge up to 3 times.
6. If no tool call and text exists: run test-failure completion gate (nudging once if the last test command exited non-zero), goal verifier (`--goal`, up to 3 rounds), and stop hook; finish.
7. Otherwise execute unique tool calls in order (guarding against duplicate tool call IDs within a turn) with: `before_tool` hook → explainable permission policy (`hard_deny` > user rules > mode > monotonic project rules; `auto` denies risky operations, `yolo` allows them subject to hard denials, legacy `ask` rules resolve to deny) → execution → `after_tool` hook → output cap → secret redaction → untrusted framing → audit.
8. **Parallel read-only batching**: when a step contains two or more `read`/`grep`/`glob` calls or read-only `explore` `task` calls and nothing else, hooks and authorization run serially first, the calls execute in waves of at most 4 on worker threads with one arena per task, and results are copied out in original call order before each task arena is freed. Any write, shell, MCP, skill, worktree/general sub-agent, or mixed step stays strictly sequential.
9. Append one user message containing all `tool_result` blocks and continue.

Timeouts (`--timeout`), `--max-turns`, and `--max-cost` (checked after each model response, before tool execution) bound runaway runs; exceeding the cost budget stops with `budget_exceeded` and a non-zero exit. Ctrl+C/Esc cancels streaming reads and running tools.

## Persistence and rewind

Sessions live at `<agent_dir>/sessions/<id>.json` and are written atomically (temp + rename; Windows replace fallback). Each file stores metadata (`provider`, `model`, `settings:{effort,mode,goal}`, `title_source`, `preview`, `parent_session_id`), canonical messages with stable IDs (`m*`, `mc*`), and base64 before/after snapshots with stable change IDs (`c*`) linked to `msg_id`. Legacy v1 files missing new fields load with defaults; API keys and process-level capability/safety switches are never persisted. Fork copies messages/changes/provider/model/settings and clears parent/scope fields. Every frontend restores sessions through the shared `host.hydrate` path: explicit CLI/request flags beat session settings, which beat config/env defaults; credentials are re-resolved from auth.json/env; `auth_missing` still opens history and only new turns fail with a `jig login <provider>` hint (TUI shows `/login <provider>`, which updates credentials and the live agent without restart). Setting changes (`/model`, `/mode`, `/thinking`, `/goal`, HTTP routes, RPC/ACP/SDK set_mode) use transactional `updateAndSave` so write failures leave live state and disk unchanged. On load/import, transcripts are repaired in memory: thinking-only/blank assistant messages are dropped, unfinished `tool_use` calls get explicit error results, orphan `tool_result` blocks are removed, and a trailing unanswered user turn is marked `interrupted` with a continuation assistant message; message IDs are preserved so change mappings and rewind preflight still work. Read-only degraded sessions (unsupported versions or corrupt recovery records) repair in memory but never overwrite the original file. Legacy index-only sessions are migrated to stable IDs on load. Compaction checkpoints (`mc*`) preserve user constraints, open goals, tool references, transitively folded message IDs, and linked change IDs across consecutive compactions without splitting `tool_use`/`tool_result` pairs.

Rewind runs a preflight pass before touching any file or message history: edits to the same path are deduced in reverse order, workspace bounds and base64 snapshot integrity are checked, and current on-disk bytes are verified against the recorded after-image. Any conflict (`outside_workspace`, `corrupt_snapshot`, `missing_file`, `content_mismatch`, `unreadable_file`, `pending_rewind`, `read_only_session`, `unmapped_history`) aborts rewind with a structured conflict list while leaving history and files untouched; unmapped legacy changes forbid rewinding across the unmapped compaction boundary. Before mutating files, rewind persists a `pending_rewind` recovery journal to the session file, re-checks each file before writing/deleting, records per-file progress, and commits history truncation only after all file operations succeed. Sessions with unsupported future versions or corrupt recovery records open read-only so `save()` never overwrites the original file. TUI, HTTP (`409`/`500`), and the Web UI conflict modal share the same structured result. See [evolution plan](PLAN.md).

## Extending

- **MCP**: add stdio (`command`/`args`) or Streamable HTTP (`url`, optional `headers`/`timeout_ms`) servers under `mcpServers` in `<agent_dir>/mcp.json`; set `"exposure":"deferred"` to hide tools until `tool_search`. HTTP servers may provide `"oauth":{"token_url","client_id","client_secret","refresh_token","scope"}` (refresh-token or client-credentials grant). Servers advertising `resources` get `mcp_list_resources` and `mcp_read_resource` tools; servers advertising `prompts` get `mcp_list_prompts` and `mcp_get_prompt` tools. The client advertises `roots` and `sampling`, answers `ping`/`roots/list` and `sampling/createMessage` server requests (sampling calls the configured model with bounded inputs/outputs), and returns JSON-RPC `-32601` for unsupported requests.
- **LSP**: configure stdio language servers in `<agent_dir>/lsp.json` (`{"servers":[{"name","command","args","extensions","language_id","timeout_ms","env"}]}`); matching `write`/`edit` results include diagnostics automatically and `lsp_diagnostics {path}` queries any file.
- **Plugins**: drop a `.js`/`.mjs`/`.cjs`/`.ts` file in `<agent_dir>/plugins/` exporting `tools = [{name, description?, inputSchema?, handler(input, ctx)}]`; each runs via Node (`JIG_NODE` overrides `node`) as `plugin_<plugin>_<tool>`. Disable with `--no-plugins`.
- **Browser**: enable with `--browser-tools`; the `browser` tool auto-launches headless Chrome/Chromium (`JIG_CHROME` override) or attaches to `JIG_CDP_WS=ws://127.0.0.1:...` with actions `navigate`, `evaluate`, `text`, `screenshot`, `click`, `fill`, `wait`, `close`.
- **Sub-agents**: enable with `--subagents`; `task` supports `general`, read-only `explore`, and `worker` profiles, optional git worktree isolation, and `run_in_background` (runs the child Agent on a background thread; `task_output` polls status/final report and `task_kill` cancels via the child cancel token; background tasks are joined/cancelled on Agent deinit). Sub-agents may delegate further up to depth 2; `explore` sessions are read-only and cannot spawn tasks. Multiple `explore` tasks emitted in one step run concurrently (waves of ≤4).
- **Codemode**: enable with `--codemode`; model-written JavaScript runs in a `node --permission --allow-fs-read=<script>` child (`JIG_NODE` overrides `node`) and calls `await tool(name, args)` over an NDJSON stdio bridge. The host dispatches each nested call through the normal `callTool` pipeline so policy, hooks, secret redaction, and audit apply; `codemode`/`task` are blocked for recursion, tool calls are capped at 32, and `timeout_ms` (default 60 s, max 300 s) bounds the run. Writes, shell, and MCP still execute serially because nested calls are synchronous.
- **SDK**: embed in-process from Zig via `jig.sdk.Client` ([sdk.zig](../src/sdk.zig)), or from Python with zero external dependencies via `jig_sdk` ([sdk/python/jig_sdk](../sdk/python/jig_sdk/__init__.py)) or TypeScript via `jig-sdk` ([sdk/typescript](../sdk/typescript/src/index.ts)).
- **Skills**: drop `<name>/SKILL.md` under `<agent_dir>/skills` or project `.jig/skills`.
- **Hooks**: `<agent_dir>/hooks.json` (user) or `.jig/hooks.json` (requires `--allow-project-hooks`).
- **Providers**: add a `ProviderPreset` in `config.zig`; both wire adapters are small and independent.
