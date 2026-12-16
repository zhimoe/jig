# Feature coverage

Products compared in this snapshot:
**mote 2.0.2** (Go), **niya 0.8.6** (Nim), **pi 1.10.0** (Node.js), plus **jig 0.1.0** (Zig 0.17.1).

Legend: ✅ built in and exercised; ◐ partial or opt-in; ❌ not built in (possible via shell/MCP/skills).

## 1. Interfaces and integration

| Capability | mote | niya | pi | jig |
| --- | --- | --- | --- | --- |
| Interactive TUI | ✅ | ✅ | ✅ | ✅ full-screen, niya-style startup banner, streaming, tool cards, approvals, CJK wrapping |
| Headless text output | ✅ | ✅ | ✅ | ✅ `-p` |
| Single-object JSON result | ✅ | ❌ | ❌ | ✅ `--json` |
| JSONL event stream | ✅ | ✅ | ✅ | ✅ `--mode json` (Pi-compatible subset) |
| Bidirectional RPC | ✅ | ✅ | ✅ | ✅ `--mode rpc` (queueing, cancel, permissions) |
| ACP editor protocol | ✅ | ✅ | ❌ | ✅ `--mode acp` (v1: sessions, updates, permissions) |
| HTTP + SSE server | ✅ | ✅ | ❌ | ✅ `jig serve` |
| Embedded Web UI | ✅ | ❌ | ❌ | ✅ zero-dependency SPA at `/` |
| In-process SDK | ✅ Go/Python | ✅ Nim | ✅ TS | ❌ (HTTP/RPC/ACP/JSONL instead) |
| OpenAI-compatible provider | ✅ | ✅ | ✅ | ✅ DeepSeek/OpenAI/OpenRouter/Gemini/xAI/Groq |
| Native Anthropic provider | ✅ | ✅ | ✅ | ✅ Messages API (streaming + thinking) |
| Subscription OAuth login | ◐ | ✅ | ✅ | ❌ API keys/env only |
| Session resume / fork / compact | ✅ | ✅ | ✅ | ✅ all three |
| Auth login / logout / check | ✅ | ✅ | ✅ | ✅ interactive `auth login`, `logout`, `check [--json]`, `status`, `list` (masked keys, 0600) |
| File-level rewind | ✅ | ✅ | ❌ | ✅ snapshots + restore + delete created files |
| Image input | ✅ | ✅ | ✅ | ❌ |
| Multi-platform | ✅ | ✅ | ✅ | ✅ macOS/Linux/Windows compile; runtime tested on macOS |

## 2. Agent and tools

| Capability | mote | niya | pi | jig |
| --- | --- | --- | --- | --- |
| Built-in file/search/shell/git | ✅ 31 tools | ✅ | ✅ 4 + extensions | ✅ read/write/edit/bash/grep/glob (+ git via bash) |
| Parallel tool scheduling | ✅ | ✅ | ✅ | ❌ sequential per step (parallel sessions/subagents) |
| Sub-agents | ✅ sync/background | ✅ depth 2, worktree | ❌ | ✅ opt-in `--subagents`: explore/general/worker, worktree isolation |
| Background shell | ✅ | ✅ | ◐ | ✅ `run_in_background`, `bash_output`, `bash_kill` |
| Plan mode | ✅ | ✅ | ❌ | ✅ `/plan`, `--permission plan` |
| Goal verifier | ❌ | ✅ | ❌ | ✅ `--goal` / `/goal` (evidence + final answer, up to 3 rounds) |
| Mid-turn steering | ✅ | ✅ | ✅ RPC | ◐ next-turn queue in TUI/RPC |
| MCP | ✅ stdio/HTTP, deferred | ✅ stdio/HTTP/OAuth, deferred | ✅ extension | ✅ stdio, direct + deferred `tool_search`; ❌ HTTP/OAuth/resources |
| Skills | ✅ | ✅ | ✅ | ✅ SKILL.md discovery, catalog, loader, references/scripts |
| JS/TS plugins | ✅ | ❌ | ✅ | ❌ |
| Hooks | ✅ | ✅ 4 events | ✅ | ✅ `user_prompt`, `before_tool`, `after_tool`, `stop` |
| Codemode sandbox | ✅ | ❌ | ❌ | ❌ |
| LSP diagnostics | ❌ | ◐ | ◐ | ❌ |
| Web search / fetch | ✅ | ◐ MCP | ◐ extension | ◐ `web_fetch` (opt-in, SSRF guard); no built-in search |
| Browser automation | ✅ | ◐ | ◐ | ❌ (use shell/MCP/skills, e.g. agent-browser) |
| Turn / cost / timeout budgets | ✅ | ✅ | ✅ | ✅ `--max-turns`, `--max-cost`, `--timeout` |

## 3. Security and governance

| Capability | mote | niya | pi | jig |
| --- | --- | --- | --- | --- |
| Permission modes | ✅ ask/auto/plan/yolo | ✅ auto/yolo + rules | ❌ | ✅ ask/auto/plan/yolo |
| Approval rules | ✅ | ✅ allow/ask/deny | ❌ | ◐ modes + hooks + protected paths; no pattern-rule file yet |
| OS sandbox | ✅ Seatbelt/bwrap | ✅ Seatbelt/bwrap | ❌ | ✅ Seatbelt/Landlock helper; read-only network deny; ❌ Windows backend |
| Workspace trust | ✅ | ✅ | ✅ | ❌ |
| Secret redaction | ✅ | ✅ | ? | ✅ token shapes + secret env values |
| Untrusted-content framing | ✅ | ✅ | ? | ✅ `<untrusted-data>` frames |
| Audit log | ✅ SQLite | ❌ | ❌ | ✅ append-only SHA-256 hash chain + verifier |
| Network isolation | ✅ | ✅ | ❌ | ✅ sandbox read-only denies network; `web_fetch` SSRF guard |
| Dangerous command blocking | ✅ | ✅ | ❌ | ✅ catastrophic patterns; protected credential paths |

## 4. Engineering and ecosystem

| Capability | mote | niya | pi | jig |
| --- | --- | --- | --- | --- |
| Distribution | Go single binary | Nim single binary | Node 22+ | **Zig single binary, ~1.8 MB ReleaseFast** |
| Build dependencies | Go 1.27+ | Nim 2.4+, OpenSSL | npm | **Zig 0.17.1 only, zero packages** |
| Extensibility | plugins + MCP + skills | Pi-compatible + MCP | npm extensions | MCP + skills + hooks + subagents + custom providers |
| Config dir | `~/.config/mote` | `~/.pi/agent` | `~/.pi/agent` | `~/.jig` (reads pi/mote credential shapes) |

## Notable advantages over mote and niya

- **Both native TUI and embedded Web UI in one dependency-free binary** (niya has no Web UI; mote's UI/server stack is Go + heavier prompts).
- **Protocol breadth in one runtime**: text, JSON, JSONL, RPC, ACP, HTTP+SSE, and Web UI all drive the same `Agent`.
- **Goal verifier and hash-chained audit log in the core**, not add-ons.
- **Worktree-isolated sub-agents** and **checkpointed file rewind** with base64 before/after snapshots.
- **Zig 0.17.1 native performance and binary size** with a clean provider/runtime/tool/interface split and leak-clean tests under `SafeAllocator`.
- **Discoverability built in**: niya-style TUI startup banner (rules, brand tagline, Model / Resources / Shortcuts rows), agy-inspired theme shared with the Web UI, comprehensive `jig --help` covering every flag, per-command help (`jig help serve|auth|doctor|mcp|skills|sessions|audit|rpc|acp` or `jig <cmd> --help`), TUI `/help` with all commands and keys, `jig doctor` including credential source and audit-chain status, and a CLI audit verifier (`jig audit verify`).

## Known gaps and roadmap

1. HTTP/OAuth MCP transport, MCP resources/prompts, and subscription OAuth logins (ChatGPT/Grok/Google).
2. Parallel read-only tool execution inside one model step (currently sequential; concurrent sessions and subagents exist).
3. Pattern-based `permissions.allow/ask/deny` config and workspace trust flow.
4. Image/attachment input and multimodal tool results.
5. JS/TS plugin runtime or Codemode; LSP diagnostics; built-in browser automation.
6. Windows OS sandbox backend (tools, TUI, server, and cross-compilation work on Windows; sandbox confinement is POSIX-only).
7. In-process SDK/C ABI and background sub-agent reporting.
