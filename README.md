# jig

**A fast, single-binary coding agent in Zig 0.17.1 — with a native TUI, an embedded Web UI, and one shared runtime.**

`jig` layers a provider gateway, an agent runtime, a tool/policy plane, and thin interfaces (TUI, Web/HTTP/SSE, CLI, JSONL RPC, ACP). It stays a small, dependency-free codebase.

```
interfaces   TUI · Web UI + HTTP/SSE · headless CLI (text/JSON/JSONL) · RPC · ACP
                   │  all drive the same Agent runtime
runtime      agent loop · canonical JSON messages · compaction · goal verifier
             sessions + file rewind · sub-agents (nested/background) · background shells · hooks · audit
                   │
tools/policy core tools · skills · MCP (direct + deferred) · web_fetch
             permissions · protected paths · OS sandbox · secret redaction · untrusted frames
                   │
provider     OpenAI Chat Completions (DeepSeek/OpenAI) · Anthropic Messages
             OpenAI Responses API (custom provider / --wire responses)
             custom providers · SSE streaming · reasoning · retries · cancellation
```

## Quick start

```bash
# build (Zig 0.17.1)
zig build -Doptimize=ReleaseFast

# authenticate (interactive picker + hidden key prompt; saved to ~/.jig/auth.json, 0600)
./zig-out/bin/jig login
# scripts: pipe the key on stdin so it stays out of shell history and process args
printenv DEEPSEEK_API_KEY | ./zig-out/bin/jig login deepseek
./zig-out/bin/jig auth status
./zig-out/bin/jig auth check deepseek --json
./zig-out/bin/jig auth list
# When finished, remove the saved credential with jig auth logout deepseek
# Inside the TUI, use /login [provider] and /logout instead (no restart needed).

# custom provider (any OpenAI-compatible, Anthropic Messages, or Responses endpoint)
printenv MOONSHOT_API_KEY | ./zig-out/bin/jig login moonshot --base-url https://api.moonshot.cn/v1 \
  --model kimi-k2 --wire completions
./zig-out/bin/jig login other   # interactive: provider id, base URL, model, format, key

# interactive TUI
./zig-out/bin/jig

# one-shot headless (text, JSONL events, or one JSON object)
./zig-out/bin/jig -p "fix the failing test"
./zig-out/bin/jig -p "fix the failing test" --mode json
./zig-out/bin/jig -p "summarize this repo" --json

# local HTTP API + SSE + embedded Web UI
./zig-out/bin/jig serve --port 4096 --web

# scripting / editor integration
./zig-out/bin/jig --mode rpc          # bidirectional JSONL RPC
./zig-out/bin/jig --mode acp          # Agent Client Protocol v1
```

All build outputs live under `zig-out/`:

- `zig-out/bin/jig` (plus `zig-out/lib/`, `zig-out/include/`) — native default build (`zig build -Doptimize=ReleaseFast`)
- `zig-out/safe/` — ReleaseSafe binary + libjig used by E2E leak checks (`make e2e`)
- `zig-out/<target>/` — cross-target release binaries, e.g. `make dist TARGET=x86_64-windows` → `zig-out/x86_64-windows/bin/jig.exe`

Credentials are read from `<agent-dir>/auth.json` (pi-compatible shape), `credentials.json` (mote-compatible), or provider environment variables (`DEEPSEEK_API_KEY`, `OPENAI_API_KEY`, `ANTHROPIC_API_KEY`, plus configured custom-provider variables). Preset providers are `deepseek`, `openai`, and `anthropic`; custom providers support any base URL, API key, model ID, wire adapter (`completions`, `anthropic`, `responses`), and optional metadata (`context_window`, `max_output`, `reasoning`, `vision`, `env`) under `providers.<name>` in `<agent-dir>/config.json`:

```json
{
  "provider": "moonshot",
  "model": "moonshot/kimi-k2",
  "providers": {
    "moonshot": {
      "base_url": "https://api.moonshot.cn/v1",
      "model": "kimi-k2",
      "wire": "completions",
      "context_window": 128000,
      "max_output": 16384,
      "env": "MOONSHOT_API_KEY"
    }
  }
}
```

`--agent-dir` (or `JIG_AGENT_DIR`) isolates config, sessions, skills, MCP servers, hooks, and audit logs.

## Highlights

- **Terminal and Web UI** share the Agent runtime. The TUI supports streaming Markdown, collapsible thinking/tool groups with Agy-style activity summaries (consecutive explore/command/edit calls merge into expandable rows), live step checklist and session commands. The embedded Web UI provides a searchable session sidebar, live SSE updates, tool cards, rename, fork, Markdown export download, and rewind; `jig serve` also exposes `/api/health` and Prometheus `/api/metrics` for cloud monitoring.
- **Credential management**: `jig login [provider]` (also compatible as `jig auth login`; interactive picker for deepseek/openai/anthropic or configured custom providers with hidden key input, plus `other` for a new custom provider with base URL, model, wire format, and key; blank uses the provider env var; scripts should pipe the key on stdin, e.g. `printenv DEEPSEEK_API_KEY | jig login deepseek`; `--api-key` remains for compatibility; `--oauth` runs an OAuth 2.0 device-authorization flow or, with `--authorize-url` + `--redirect-uri`, an authorization-code + PKCE (S256) flow; it stores access+refresh tokens and renews expired access tokens automatically on credential load), TUI `/login [provider]` and `/logout` (applies credentials and model to the live agent without restart), plus `jig auth logout`, `check [--json]`, `status [--json]`, and `list` (masked keys). Login saves the key to `auth.json` (0600) and active provider/model/thinking/base URL plus custom `providers.<name>` settings to `config.json`; use `/model` in the TUI (or `-m/--model`) to switch models.
- **Built for accuracy and speed**: byte-exact `edit` with CRLF-aware fallback, invalid-UTF-8-safe `read` (with byte length + validity diagnostics), regex `grep`, `glob` file search, bounded ordered parallel execution for multi-file read-only steps and `explore` sub-agents, cancellable `bash`, skills routing, deferred MCP tool discovery, network-enabled TUI defaults (disable with `--no-web-tools`) for SSRF-safe `web_fetch`/`web_search`, empty-reply nudges, and a goal verifier that checks completion against evidence.
- **Safe by default, no ask mode**: exactly two permission modes — `auto` (safe autonomous; denies outside-workspace file writes, privileged commands, protected credential paths, and dangerous shell patterns, and runs shell tools inside the OS `workspace-write` sandbox on macOS/Linux when available) and `yolo` (explicit full access with hard safety denials still enforced). Plus deny-first user/project policy rules, untrusted-data framing, secret redaction, hash-chained audit log, API keys stripped from child environments, and a self-confining Seatbelt/Landlock sandbox helper with `--sandbox-net on|off|auto` network policy.
- **Fast and portable**: one native binary (~2.4 MB ReleaseFast, no runtime dependencies), ~3 ms median startup and ~2 MB RSS for `--version`, five cross-compiled targets (macOS/Linux/Windows, arm64/x86_64), and no external Zig packages (`scripts/bench.sh`, `scripts/compare.py`, `scripts/compare_tasks.py`; see [performance snapshot](docs/PERFORMANCE.md)).
- **Python and TypeScript SDKs**: zero-dependency [`jig_sdk`](sdk/python/README.md) (HTTP/SSE, stdio RPC, in-process `libjig` FFI) and zero-dependency [`jig-sdk`](sdk/typescript/README.md) (HTTP/SSE and stdio RPC for Node 22.18+), built on one versioned event contract.
- **Extensible**: Agent Skills (`SKILL.md`), sandboxed JavaScript orchestration (`--codemode`: `await tool(name, args)` under Node's permission model), JS/TS plugins (`<agent-dir>/plugins` exporting tool handlers), stdio/HTTP MCP servers (direct or deferred via `tool_search`, resources, prompt templates, sampling callbacks, OAuth token grants), config-driven LSP diagnostics after edits, opt-in headless browser automation (`--browser-tools`), lifecycle hooks (`user_prompt`, `before_tool`, `after_tool`, `stop`), sub-agents (`--subagents`, nested up to depth 2, background `task_output`/`task_kill`, git worktree isolation), background shell jobs, and Markdown session export.

## Commands

```
jig [options] [prompt...]          TUI on a terminal, or read stdin headlessly
jig -p "..."                       headless run
jig serve [--port 4096] [--web]    HTTP API + SSE + Web UI
jig --mode rpc | --acp             stdio protocols
jig login [provider]               save an API key or configure a custom provider
jig auth <logout|check|status|list>  manage credentials (login alias kept)
jig doctor                         diagnose config, auth, model, skills, MCP
jig mcp list | jig skills list     inspect extensions
jig sessions list|search|rename|export   inspect and manage saved sessions
jig audit verify [path]            verify the SHA-256 audit hash chain
jig help <command>                 per-command help (serve, auth, audit, rpc, acp, …)
jig __sandbox ...                  internal OS sandbox helper
```

The interactive TUI opens with a styled startup banner (version, model, mode, sandbox, workspace, and quick key hints) and `/help` lists every slash command and key binding. `jig --help` covers every flag, with per-command help via `jig help <command>` or `jig <command> --help`. See [`docs/FEATURES.md`](docs/FEATURES.md) for the full capability checklist.

## Development and documentation

Build with Zig 0.17.1. Run `zig build test` for unit tests and `make e2e` for a fresh ReleaseSafe build and the offline suite. See the [test matrix](tests/README.md) for prerequisites, selective runs, formatting, API scanning and cross-target checks.

- [Documentation index](docs/README.md) · [演进计划](docs/PLAN.md) · [Feature comparison](docs/FEATURES.md)
- [Architecture](docs/ARCHITECTURE.md) · [Security](docs/SECURITY.md) · [Zig notes](docs/ZIG-0.17.md)
- [HTTP and SSE](docs/HTTP-API.md) · [RPC and ACP](docs/STDIO.md)
- [Python SDK](sdk/python/README.md) · [TypeScript SDK](sdk/typescript/README.md)
