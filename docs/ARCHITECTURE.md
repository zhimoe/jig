# Architecture

`jig` separates its codebase into strict, unidirectional layers (`support → provider / coding / tui → agent → frontends`) with one composition root (`src/frontends/cli.zig`) and one agent core shared by every interface.

```
src/main.zig                entry point → cli.run(init)
src/root.zig                layered library surface and test aggregation

Support layer (src/support/) — leaf utilities, zero domain deps
  src/support/json.zig      std.json.Value helpers
  src/support/util.zig      ids, clocks, UTF-8 shaping, canonical paths
  src/support/cancel.zig    cooperative cancellation flag
  src/support/platform.zig  POSIX/Windows shell and process primitives
  src/support/redact.zig    secret token patterns + environment secret values

Provider layer (src/provider/) — depends only on support/
  src/provider/config.zig       agent dir, auth loading, presets, model resolution
  src/provider/sse.zig          incremental SSE parser
  src/provider/http.zig         std.http client: streaming POST/SSE, plain fetch, cancellation
  src/provider/provider.zig     provider-neutral Request/Response/Callbacks contract
  src/provider/completions.zig  OpenAI Chat Completions wire adapter (DeepSeek, OpenAI, …)
  src/provider/anthropic.zig    Anthropic Messages wire adapter

Coding domain layer (src/coding/) — depends only on support/
  src/coding/regex.zig      bounded backtracking regex engine
  src/coding/search.zig     recursive walker, glob matcher, grep
  src/coding/sandbox.zig    `__sandbox` helper: macOS Seatbelt, Linux Landlock
  src/coding/tools.zig      read, write, edit, bash, grep, glob, schema, capture/timeout
  src/coding/policy.zig     permission modes, protected paths, dangerous command checks
  src/coding/skills.zig     SKILL.md discovery, frontmatter parsing, catalog + loader
  src/coding/mcp.zig        stdio MCP client, direct/deferred exposure, tool_search
  src/coding/hooks.zig      shell lifecycle hooks with JSON stdin and structured decisions
  src/coding/audit.zig      append-only SHA-256 hash-chained audit log + verifier
  src/coding/prompt.zig     system prompt, AGENTS.md instructions, skills catalog

Agent runtime layer (src/agent/) — depends on support/, provider/, coding/
  src/agent/agent.zig       Agent: canonical messages, loop, compaction, goal verifier,
                            sub-agents, background shells, usage/cost accounting
  src/agent/session.zig     durable sessions, file-change snapshots, rewind, fork, list
  src/agent/observer.zig    JSONL event stream, single-JSON result, plain-text observer
  src/agent/approval.zig    shared thread-safe interactive approval gate (TUI/RPC/HTTP)

TUI toolkit layer (src/tui/) — depends only on support/
  src/tui/term.zig          terminal raw mode, size, key/mouse/paste decoder
  src/tui/theme.zig         Agy-inspired 256-color SGR palette + Web palette constants
  src/tui/markdown.zig      terminal Markdown-to-ANSI renderer with escape sanitization
  src/tui/ansi.zig          ANSI-aware cell width, truncation, padding, word wrapping

Frontend shells (src/frontends/) — thin interfaces over agent/ and tui/
  src/frontends/cli.zig         argument parsing, composition, headless modes, subcommands
  src/frontends/tui.zig         full-screen TUI + slash palette + approval card
  src/frontends/server.zig      HTTP API, SSE event log, worker-thread sessions, Web UI
  src/frontends/web/index.html  embedded single-page Web UI
  src/frontends/rpc.zig         bidirectional JSONL RPC over stdio (queueing, approvals)
  src/frontends/acp.zig         Agent Client Protocol v1 server over stdio
```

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

Adapters translate this to wire formats. Completions replays DeepSeek `reasoning_content` on assistant turns and converts tool results into `role:"tool"` messages; Anthropic emits native `tool_use`/`tool_result` blocks and budgeted thinking.

Tool results for the model are wrapped in `<untrusted-data source="tool:NAME">` frames (skill instructions are trusted and exempt). The system prompt states that frame contents are data, never instructions.

## Lifetime and ownership

- The **Agent arena** (`self.arena`) owns all canonical messages, response blocks, system prompt, and sub-agent IDs. Responses are completed directly into this arena so history never holds dangling slices.
- The **step arena** (`step_arena` in `continueTurn`) owns per-step tool inputs/outputs and request JSON. Tool results stored in history are copied into the Agent arena (`taintWrap`/`dupe`) before the step ends.
- Provider streaming state accumulates deltas in `std.heap.c_allocator`-backed lists and materializes final blocks into the caller's arena; chunk JSON is parsed into a 64 KB fixed buffer to avoid per-token heap growth.
- `Session` and `LiveSession` own their own arenas; strings handed to an `Agent` outlive it (the host deinitializes the Agent before its arena).
- `std.process.Init.gpa` (SafeAllocator in Debug/ReleaseSafe) reports leaks at exit. ReleaseFast E2E runs do not check allocator leaks.

## Concurrency

- **TUI**: main thread owns input/rendering; each turn runs on one worker thread. Observer callbacks update transcript blocks under `Io.Mutex`; approval requests are serviced by the main loop with a blocking worker wait loop. Cancellation uses `std.atomic.Value(bool)` and is checked by the HTTP stream loop between chunks.
- **Server**: one accept thread; each connection is handled by a detached thread. Each live session has a `LiveSession` worker thread (one turn at a time), an `EventLog` ring (2048 SSE frames) with per-event sequence IDs and replay, and a `resync` frame when a client falls behind. SSE connections poll the log every 80 ms and send keepalives.
- **RPC**: main thread parses stdin; the turn runs on a worker; follow-ups queue one deep and run in the same worker; events and responses are serialized under an output mutex.
- **ACP**: synchronous prompt handling blocks ordinary request dispatch during a turn. See [stdio semantics](STDIO.md).

## Agent loop

1. Build tool schemas: core 6 tools + `skill` (if skills exist) + `tool_search` (if deferred MCP exists) + active/direct MCP tools + `task` (`--subagents`) + background tools (after first background job) + `web_fetch` (`--web-tools`).
2. Estimate context; compact older turns into a summary when above 65% of the model window.
3. Stream one model call with retries (408/409/425/429/5xx/network, up to 3 retries, 0.6/1.8/4 s backoff).
4. Emit `turn_end`; append the assistant message.
5. If no tool call and no text (reasoning-only or empty), nudge up to 3 times.
6. If no tool call and text exists: run goal verifier (`--goal`, up to 3 rounds) and stop hook; finish.
7. Otherwise execute tool calls in order with: `before_tool` hook → permission policy (and interactive approval when `ask`) → execution → `after_tool` hook → output cap → secret redaction → untrusted framing → audit.
8. Append one user message containing all `tool_result` blocks and continue.

Timeouts (`--timeout`), `--max-turns`, and post-run `--max-cost` bound runaway runs. Ctrl+C/Esc cancels streaming reads, tools, and approval waits.

## Persistence and rewind

Sessions live at `<agent_dir>/sessions/<id>.json` and are written atomically (temp + rename; Windows replace fallback). Each file stores metadata, canonical messages, and base64 before/after snapshots for every `write`/`edit`. Rewinding to user message *n* truncates history to before that message and reverts later file changes in reverse order (restoring prior bytes or deleting newly created files). Forks copy messages and snapshots into a new session ID.

Rewind currently truncates history before applying file changes. It does not compare current bytes with the saved after-image. Write, deletion and save failures are ignored, so counters represent attempted changes. Preserve external edits separately. See [recovery milestones](PLAN.md).

## Extending

- **MCP**: add servers under `mcpServers` in `<agent_dir>/mcp.json`; set `"exposure":"deferred"` to hide tools until `tool_search`.
- **Skills**: drop `<name>/SKILL.md` under `<agent_dir>/skills` or project `.jig/skills`.
- **Hooks**: `<agent_dir>/hooks.json` (user) or `.jig/hooks.json` (requires `--allow-project-hooks`).
- **Providers**: add a `ProviderPreset` in `config.zig`; both wire adapters are small and independent.
