# Architecture

`jig` follows the provider → runtime → tools/policy → interfaces split used by pi and the sibling Zig agents, with one composition root (`src/cli.zig`) and one agent core shared by every interface.

```
src/main.zig            entry point → cli.run(init)
src/cli.zig             argument parsing, composition, headless modes, utility subcommands
src/root.zig            library surface and test aggregation

Provider layer
  src/config.zig        agent dir, auth loading (pi/mote shapes + env), presets, model resolution
  src/http.zig          std.http client: streaming POST/SSE, plain fetch, cancellation, redirects
  src/sse.zig           incremental SSE parser
  src/provider.zig      provider-neutral Request/Response/Callbacks contract
  src/completions.zig   OpenAI Chat Completions wire adapter (DeepSeek, OpenAI, OpenRouter, …)
  src/anthropic.zig     Anthropic Messages wire adapter

Agent runtime
  src/agent.zig         Agent: canonical messages, loop, tools, compaction, goal verifier, hooks,
                        sub-agents, background shells, audit, redaction, usage/cost accounting
  src/prompt.zig        system prompt, AGENTS.md project instructions, skills catalog, tool guidance
  src/session.zig       durable sessions, file-change snapshots, rewind, fork, list
  src/observer.zig      JSONL event stream, single-JSON result, plain-text observer
  src/cancel.zig        cooperative cancellation flag
  src/skills.zig        SKILL.md discovery, frontmatter parsing, catalog + skill loader
  src/mcp.zig           stdio MCP client, direct/deferred exposure, tool_search activation
  src/hooks.zig         shell lifecycle hooks with JSON stdin and structured decisions
  src/audit.zig         append-only SHA-256 hash-chained audit log + verifier
  src/redact.zig        secret token patterns + environment secret values

Tools and policy
  src/tools.zig         read, write, edit, bash, grep, glob, schema, bash capture/timeout
  src/search.zig        recursive walker, glob matcher, grep
  src/regex.zig         bounded backtracking regex engine (classes, anchors, groups, quantifiers)
  src/policy.zig        permission modes, protected paths, dangerous command checks
  src/sandbox.zig       `__sandbox` helper: macOS Seatbelt, Linux Landlock, re-exec wrapper
  src/platform.zig      POSIX/Windows shell and process primitives
  src/term.zig          terminal raw mode, size, key/mouse/paste decoder

Interfaces
  src/tui.zig           full-screen TUI + slash commands + approval popup
  src/server.zig        HTTP API, SSE event log, worker-thread sessions, embedded Web UI
  src/web/index.html    single-page Web UI
  src/rpc.zig           JSONL RPC over stdio (queueing, permissions, cancel)
  src/acp.zig           Agent Client Protocol v1 server over stdio
  src/observer.zig      headless observers

Support
  src/json.zig          std.json.Value helpers
  src/util.zig          ids, clocks, UTF-8 shaping, canonical paths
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
- `std.process.Init.gpa` (SafeAllocator in Debug/ReleaseSafe) reports leaks at exit; unit and E2E tests run leak-clean.

## Concurrency

- **TUI**: main thread owns input/rendering; each turn runs on one worker thread. Observer callbacks update transcript blocks under `Io.Mutex`; approval requests are serviced by the main loop with a blocking worker wait loop. Cancellation uses `std.atomic.Value(bool)` and is checked by the HTTP stream loop between chunks.
- **Server**: one accept thread; each connection is handled by a detached thread. Each live session has a `LiveSession` worker thread (one turn at a time), an `EventLog` ring (2048 SSE frames) with per-event sequence IDs and replay, and a `resync` frame when a client falls behind. SSE connections poll the log every 80 ms and send keepalives.
- **RPC**: main thread parses stdin; the turn runs on a worker; follow-ups queue one deep and run in the same worker; events and responses are serialized under an output mutex.
- **ACP**: synchronous prompt handling per connection; permission requests round-trip with the client.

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

## Extending

- **MCP**: add servers under `mcpServers` in `<agent_dir>/mcp.json`; set `"exposure":"deferred"` to hide tools until `tool_search`.
- **Skills**: drop `<name>/SKILL.md` under `<agent_dir>/skills` or project `.jig/skills`.
- **Hooks**: `<agent_dir>/hooks.json` (user) or `.jig/hooks.json` (requires `--allow-project-hooks`).
- **Providers**: add a `ProviderPreset` in `config.zig`; both wire adapters are small and independent.
