# Feature coverage

Products compared in this snapshot:
**mote 2.0.2** (Go), **niya 0.8.6** (Nim), **pi 1.10.0** (Node.js), plus **jig 0.3.0** (Zig 0.17.1).

Legend: ✅ available in the comparison snapshot; ◐ partial or opt-in; ❌ not built in (possible via shell/MCP/skills).

## 1. Interfaces and integration

| Capability | mote | niya | pi | jig |
| --- | --- | --- | --- | --- |
| Interactive TUI | ✅ | ✅ | ✅ | ✅ full-screen, Markdown and collapsible blocks (boxed code fences), streaming, tool cards, step checklist, CJK wrapping, fixed queued-prompt panel above the composer, `/resume` session picker with preview/metadata/filter, `/name` rename, `/login [provider]` and `/logout` with hidden key input, mote/Agy-style compact history (collapsed thinking summaries with tool activity counts + preview, consecutive explore/command/edit tools grouped into expandable activity rows) |
| Headless text output | ✅ | ✅ | ✅ | ✅ `-p` |
| Single-object JSON result | ✅ | ❌ | ❌ | ✅ `--json` |
| JSONL event stream | ✅ | ✅ | ✅ | ✅ `--mode json` (Pi-compatible subset with streamed `text_delta` / `thinking_delta` updates) |
| Bidirectional RPC | ✅ | ✅ | ✅ | ✅ `--mode rpc` (follow-up queueing, cancel, auto/yolo modes) |
| ACP editor protocol | ✅ | ✅ | ❌ | ✅ [v1 text sessions, async worker turns, concurrent cancel, busy checks](STDIO.md) |
| HTTP + SSE server | ✅ | ✅ | ❌ | ✅ `jig serve` |
| Embedded Web UI | ✅ | ❌ | ❌ | ✅ zero-dependency SPA at `/` with session search, rename, fork, Markdown export, rewind conflict modal, model/mode switching |
| In-process / client SDKs | ✅ Go/Python | ✅ Nim | ✅ TS | ✅ Zig (`jig.sdk.Client`) + zero-dep Python (`sdk/python/jig_sdk`: HTTP/SSE, RPC, libjig FFI) + zero-dep TypeScript (`sdk/typescript`: HTTP/SSE, RPC) |
| OpenAI-compatible provider | ✅ | ✅ | ✅ | ✅ DeepSeek/OpenAI presets plus custom OpenAI-compatible providers (configurable base URL, key, model, context/max-output, env) |
| Native OpenAI Responses API | ✅ | ◐ | ✅ | ✅ `--wire responses` or custom provider wire: `/v1/responses` streaming SSE + plain JSON fallback, streamed function-call arguments, reasoning summaries/effort, images |
| Native Anthropic provider | ✅ | ✅ | ✅ | ✅ Anthropic preset or custom provider with `wire: "anthropic"`: Messages API (streaming + thinking + prompt-caching breakpoints on system and latest user turn) |
| Subscription OAuth login | ◐ | ✅ | ✅ | ◐ generic OAuth 2.0 device-authorization login and authorization-code + PKCE (S256) login (`jig login <provider> --oauth --authorize-url URL --redirect-uri URL`, configurable endpoints, optional `--client-secret`, state verification) with refresh-token renewal on credential load; Bearer-token providers only, no bundled vendor subscription presets |
| Session resume / fork / compact | ✅ | ✅ | ✅ | ✅ all three, plus saved-session search (`jig sessions search`, `GET /api/sessions?q=`), rename (`jig sessions rename`, `POST /api/sessions/:id/title`), Markdown export (`jig sessions export`, `GET /api/sessions/:id/export`), persisted per-session provider/model/effort/mode/goal restored on resume across CLI/TUI/HTTP/RPC/ACP/SDK, transactional settings write-back, missing-credential history viewing, transcript repair, TUI `/resume` picker with prompt-preview fallback and metadata, and compact grouped history replay |
| Auth login / logout / check | ✅ | ✅ | ✅ | ✅ `jig login [provider]` (`jig auth login` alias kept; interactive TUI `/login [provider]` + `/logout` update the live agent), 3 presets + custom provider setup, stdin-piped key preferred (`--api-key` kept for compatibility), `jig auth logout`, `check [--json]`, `status`, `list` (masked keys, 0600); custom providers via flags or `providers.<name>` in config.json; non-TTY login requires a provider and lists available ones |
| File-level rewind | ✅ | ✅ | ❌ | ✅ preflight conflict detection, crash-safe recovery journal, Web UI conflict modal |
| Image input | ✅ | ✅ | ✅ | ✅ `--image`, HTTP/RPC/ACP base64 images (PNG/JPEG/GIF/WebP, 5 MiB cap, vision negotiation + degradation) |
| Program status (OSC 7501) | ✅ | ✅ | ? | ✅ TUI reports idle/working/blocked/done/error; Rex panes auto-detected, `JIG_PROGRAM_STATUS=1` override |
| Multi-platform | ✅ | ✅ | ✅ | ✅ macOS/Linux/Windows compile; runtime tested on macOS |

## 2. Agent and tools

| Capability | mote | niya | pi | jig |
| --- | --- | --- | --- | --- |
| Built-in file/search/shell/git | ✅ 31 tools | ✅ | ✅ 4 + extensions | ✅ read/write/edit/bash/grep/glob (+ git via bash) |
| Parallel tool scheduling | ✅ | ✅ | ✅ | ✅ bounded (≤4) ordered concurrency for read/grep/glob calls and read-only `explore` sub-agents in one step; writes, shell, MCP, non-explore sub-agents, and hooks stay serial |
| Sub-agents | ✅ sync/background | ✅ depth 2, worktree | ❌ | ✅ opt-in `--subagents`: explore/general/worker, nesting up to depth 2 (read-only explore cannot delegate), worktree isolation, parallel read-only `explore` tasks, and background tasks (`run_in_background`, `task_output`, `task_kill`) |
| Background shell | ✅ | ✅ | ◐ | ✅ `run_in_background`, `bash_output`, `bash_kill` |
| Plan mode | ✅ | ✅ | ❌ | ❌ (removed with ask mode; read-only `explore` sub-agent profile remains) |
| Goal verifier | ❌ | ✅ | ❌ | ✅ `--goal` / `/goal` (evidence + final answer, up to 3 rounds) |
| Mid-turn steering | ✅ | ✅ | ✅ RPC | ✅ one-deep follow-up queue in TUI/RPC and HTTP (`queued: true`; SDK `steer()`); TUI queue starts next turn |
| MCP | ✅ stdio/HTTP, deferred | ✅ stdio/HTTP/OAuth, deferred | ✅ extension | ✅ stdio + Streamable HTTP (JSON/SSE, `Mcp-Session-Id`), direct + deferred `tool_search`, resources (`mcp_list_resources`/`mcp_read_resource`), prompts (`mcp_list_prompts`/`mcp_get_prompt`), `roots/list` client capability, `sampling/createMessage` answered with the configured model, JSON-RPC error replies for unsupported server requests, OAuth token acquisition (client-credentials/refresh-token) + custom headers |
| Skills | ✅ | ✅ | ✅ | ✅ SKILL.md discovery, catalog, loader, references/scripts |
| JS/TS plugins | ✅ | ❌ | ✅ | ✅ zero-config `<agent_dir>/plugins/*.{js,mjs,cjs,ts}` exporting `tools` with `handler(args, ctx)`; exposed as `plugin_<name>_<tool>` via a Node harness (Node 22.18+), fresh process per call, stripped child env |
| Hooks | ✅ | ✅ 4 events | ✅ | ✅ `user_prompt`, `before_tool`, `after_tool`, `stop` |
| Codemode sandbox | ✅ | ❌ | ❌ | ✅ opt-in `codemode` tool (`--codemode`): model-written JavaScript runs under `node --permission` with only its script file readable and calls jig tools through a mediated stdio bridge (nested calls still go through policy/hooks/audit; recursion blocked; 32-call/tool-timeout caps) |
| LSP diagnostics | ❌ | ◐ | ◐ | ✅ config-driven stdio LSP client (`<agent-dir>/lsp.json`): automatic post-write/edit diagnostics appended to tool results + `lsp_diagnostics` tool, server-request handling |
| Web search / fetch | ✅ | ◐ MCP | ◐ extension | ✅ opt-in `web_fetch` + `web_search` (DuckDuckGo HTML or `JIG_SEARCH_URL`, HTML result parsing, SSRF guards) |
| Browser automation | ✅ | ◐ | ◐ | ✅ opt-in `browser` tool (`--browser-tools`): headless Chrome via CDP — navigate/evaluate/text/screenshot/click/fill/wait/close, auto-launch or `JIG_CDP_WS` attach, loopback-only WebSocket, workspace-confined screenshots |
| Live step checklist | ? | ? | ? | ✅ `update_steps`/`update_focus` tools drive a pinned checklist above the composer (≤12 steps, current focus phrase, auto-hides when finished) |
| Turn / cost / timeout budgets | ✅ | ✅ | ✅ | ✅ `--max-turns`, `--timeout`, and mid-run `--max-cost` (CLI flag, HTTP session `max_cost`, Python/TS/Zig SDKs, libjig); stops before executing tools once exceeded |

## 3. Security and governance

| Capability | mote | niya | pi | jig |
| --- | --- | --- | --- | --- |
| Permission modes | ✅ ask/auto/plan/yolo | ✅ auto/yolo + rules | ❌ | ✅ auto/yolo only (no ask prompts; auto defaults to OS workspace-write sandbox, yolo full access with hard denials) |
| Policy rules | ✅ | ✅ allow/ask/deny | ❌ | ✅ user/project `policy.json` allow/deny (deny-first, monotonic project rules; legacy `ask` resolves to deny), hard denies, explainable verdicts |
| OS sandbox | ✅ Seatbelt/bwrap | ✅ Seatbelt/bwrap | ❌ | ✅ Seatbelt/Landlock helper; `--sandbox-net on\|off\|auto` controls outbound network (Landlock ABI ≥ 4 / Seatbelt); ❌ Windows backend |
| Workspace trust | ✅ | ✅ | ✅ | ✅ canonical `<agent_dir>/trust.json` + `.jig/hooks.json` SHA-256 re-confirmation |
| Secret redaction | ✅ | ✅ | ? | ✅ token shapes + secret env values |
| Untrusted-content framing | ✅ | ✅ | ? | ✅ `<untrusted-data>` frames |
| Audit log | ✅ SQLite | ❌ | ❌ | ✅ append-only SHA-256 hash chain + verifier |
| Network isolation | ✅ | ✅ | ❌ | ◐ `--sandbox-net off` blocks outbound shell network on macOS Seatbelt and Linux Landlock ABI ≥ 4; `web_fetch`/`web_search` SSRF guards; no Windows backend — see [platform limits](SECURITY.md) |
| Dangerous command blocking | ✅ | ✅ | ❌ | ✅ catastrophic patterns; protected credential paths |

## 4. Engineering and ecosystem

| Capability | mote | niya | pi | jig |
| --- | --- | --- | --- | --- |
| Distribution | Go single binary | Nim single binary | Node 22+ | **Zig single binary, ~2.4 MB ReleaseFast** |
| Build dependencies | Go 1.27+ | Nim 2.4+, OpenSSL | npm | **Zig 0.17.1 only, zero packages** |
| Extensibility | plugins + MCP + skills | Pi-compatible + MCP | npm extensions | MCP + skills + hooks + subagents + custom providers |
| Config dir | `~/.config/mote` | `~/.pi/agent` | `~/.pi/agent` | `~/.jig` (reads pi/mote credential shapes) |

## Current limits and priorities

The table preserves the external product comparison as a dated snapshot. The [test matrix](../tests/README.md) identifies exercised behavior. See [security boundaries](SECURITY.md) for platform and permission caveats and the [evolution plan](PLAN.md) priorities and acceptance criteria.
