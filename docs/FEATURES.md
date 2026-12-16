# Feature coverage

Products compared in this snapshot:
**mote 2.0.2** (Go), **niya 0.8.6** (Nim), **pi 1.10.0** (Node.js), plus **jig 0.1.0** (Zig 0.17.1).

Legend: ✅ available in the comparison snapshot; ◐ partial or opt-in; ❌ not built in (possible via shell/MCP/skills).

## 1. Interfaces and integration

| Capability | mote | niya | pi | jig |
| --- | --- | --- | --- | --- |
| Interactive TUI | ✅ | ✅ | ✅ | ✅ full-screen, Markdown and collapsible blocks, streaming, tool cards, approvals, CJK wrapping |
| Headless text output | ✅ | ✅ | ✅ | ✅ `-p` |
| Single-object JSON result | ✅ | ❌ | ❌ | ✅ `--json` |
| JSONL event stream | ✅ | ✅ | ✅ | ✅ `--mode json` (Pi-compatible subset) |
| Bidirectional RPC | ✅ | ✅ | ✅ | ✅ `--mode rpc` (queueing, cancel, permissions) |
| ACP editor protocol | ✅ | ✅ | ❌ | ✅ [v1 text sessions, async worker turns, concurrent cancel/approval](STDIO.md) |
| HTTP + SSE server | ✅ | ✅ | ❌ | ✅ `jig serve` |
| Embedded Web UI | ✅ | ❌ | ❌ | ✅ zero-dependency SPA at `/` |
| In-process SDK | ✅ Go/Python | ✅ Nim | ✅ TS | ✅ Zig (`jig.sdk.Client`) + zero-dep Python (`sdk/python/jig_sdk`) |
| OpenAI-compatible provider | ✅ | ✅ | ✅ | ✅ DeepSeek/OpenAI/OpenRouter/Gemini/xAI/Groq |
| Native Anthropic provider | ✅ | ✅ | ✅ | ✅ Messages API (streaming + thinking) |
| Subscription OAuth login | ◐ | ✅ | ✅ | ❌ API keys/env only |
| Session resume / fork / compact | ✅ | ✅ | ✅ | ✅ all three |
| Auth login / logout / check | ✅ | ✅ | ✅ | ✅ interactive `auth login`, `logout`, `check [--json]`, `status`, `list` (masked keys, 0600) |
| File-level rewind | ✅ | ✅ | ❌ | ✅ preflight conflict detection, crash-safe recovery journal, Web UI conflict modal |
| Image input | ✅ | ✅ | ✅ | ✅ `--image`, HTTP/RPC/ACP base64 images (PNG/JPEG/GIF/WebP, 5 MiB cap, vision negotiation + degradation) |
| Program status (OSC 7501) | ✅ | ✅ | ? | ✅ TUI reports idle/working/blocked/done/error; Rex panes auto-detected, `JIG_PROGRAM_STATUS=1` override |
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
| MCP | ✅ stdio/HTTP, deferred | ✅ stdio/HTTP/OAuth, deferred | ✅ extension | ✅ stdio + Streamable HTTP (JSON/SSE, `Mcp-Session-Id`), direct + deferred `tool_search`; ❌ OAuth/resources |
| Skills | ✅ | ✅ | ✅ | ✅ SKILL.md discovery, catalog, loader, references/scripts |
| JS/TS plugins | ✅ | ❌ | ✅ | ❌ |
| Hooks | ✅ | ✅ 4 events | ✅ | ✅ `user_prompt`, `before_tool`, `after_tool`, `stop` |
| Codemode sandbox | ✅ | ❌ | ❌ | ❌ |
| LSP diagnostics | ❌ | ◐ | ◐ | ❌ |
| Web search / fetch | ✅ | ◐ MCP | ◐ extension | ◐ `web_fetch` (opt-in, SSRF guard); no built-in search |
| Browser automation | ✅ | ◐ | ◐ | ❌ (use shell/MCP/skills, e.g. agent-browser) |
| Live step checklist | ? | ? | ? | ✅ `update_steps`/`update_focus` tools drive a pinned checklist above the composer (≤12 steps, current focus phrase, auto-hides when finished) |
| Turn / cost / timeout budgets | ✅ | ✅ | ✅ | ✅ `--max-turns`, `--max-cost`, `--timeout` |

## 3. Security and governance

| Capability | mote | niya | pi | jig |
| --- | --- | --- | --- | --- |
| Permission modes | ✅ ask/auto/plan/yolo | ✅ auto/yolo + rules | ❌ | ✅ ask/auto/plan/yolo |
| Approval rules | ✅ | ✅ allow/ask/deny | ❌ | ✅ user/project `policy.json` (deny-first, monotonic project rules), hard denies, explainable verdicts |
| OS sandbox | ✅ Seatbelt/bwrap | ✅ Seatbelt/bwrap | ❌ | ✅ Seatbelt/Landlock helper; OS-dependent network limits; ❌ Windows backend |
| Workspace trust | ✅ | ✅ | ✅ | ✅ canonical `<agent_dir>/trust.json` + `.jig/hooks.json` SHA-256 re-confirmation |
| Secret redaction | ✅ | ✅ | ? | ✅ token shapes + secret env values |
| Untrusted-content framing | ✅ | ✅ | ? | ✅ `<untrusted-data>` frames |
| Audit log | ✅ SQLite | ❌ | ❌ | ✅ append-only SHA-256 hash chain + verifier |
| Network isolation | ✅ | ✅ | ❌ | ◐ see [platform limits](SECURITY.md), `web_fetch` SSRF guard |
| Dangerous command blocking | ✅ | ✅ | ❌ | ✅ catastrophic patterns; protected credential paths |

## 4. Engineering and ecosystem

| Capability | mote | niya | pi | jig |
| --- | --- | --- | --- | --- |
| Distribution | Go single binary | Nim single binary | Node 22+ | **Zig single binary, ~1.8 MB ReleaseFast** |
| Build dependencies | Go 1.27+ | Nim 2.4+, OpenSSL | npm | **Zig 0.17.1 only, zero packages** |
| Extensibility | plugins + MCP + skills | Pi-compatible + MCP | npm extensions | MCP + skills + hooks + subagents + custom providers |
| Config dir | `~/.config/mote` | `~/.pi/agent` | `~/.pi/agent` | `~/.jig` (reads pi/mote credential shapes) |

## Current limits and priorities

The table preserves the external product comparison as a dated snapshot. The [test matrix](../tests/README.md) identifies exercised behavior. See [security boundaries](SECURITY.md) for platform and permission caveats and the [evolution plan](PLAN.md) priorities and acceptance criteria.
