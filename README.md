# jig

**A fast, single-binary coding agent in Zig 0.17.1 — with a native TUI, an embedded Web UI, and one shared runtime.**

`jig` layers a provider gateway, an agent runtime, a tool/policy plane, and thin interfaces (TUI, Web/HTTP/SSE, CLI, JSONL RPC, ACP). It stays a small, dependency-free codebase.

```
interfaces   TUI · Web UI + HTTP/SSE · headless CLI (text/JSON/JSONL) · RPC · ACP
                   │  all drive the same Agent runtime
runtime      agent loop · canonical JSON messages · compaction · goal verifier
             sessions + file rewind · sub-agents · background shells · hooks · audit
                   │
tools/policy core tools · skills · MCP (direct + deferred) · web_fetch
             permissions · protected paths · OS sandbox · secret redaction · untrusted frames
                   │
provider     OpenAI Chat Completions (DeepSeek/OpenAI/OpenRouter/Gemini/xAI/Groq)
             Anthropic Messages · SSE streaming · reasoning · retries · cancellation
```

## Quick start

```bash
# build (Zig 0.17.1)
zig build -Doptimize=ReleaseFast

# authenticate (interactive picker + hidden key prompt; saved to ~/.jig/auth.json, 0600)
./zig-out/bin/jig auth login
./zig-out/bin/jig auth login deepseek --api-key "$DEEPSEEK_API_KEY"
./zig-out/bin/jig auth status
./zig-out/bin/jig auth check deepseek --json
./zig-out/bin/jig auth list
# When finished, remove the saved credential with jig auth logout deepseek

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

Credentials are read from `<agent-dir>/auth.json` (pi-compatible shape), `credentials.json` (mote-compatible), or provider environment variables (`DEEPSEEK_API_KEY`, `OPENAI_API_KEY`, `ANTHROPIC_API_KEY`, …). `--agent-dir` (or `JIG_AGENT_DIR`) isolates config, sessions, skills, MCP servers, hooks, and audit logs.

## Highlights

- **Terminal and Web UI** share the Agent runtime. The TUI supports streaming Markdown, collapsible blocks, approvals and session commands. The embedded Web UI provides a session sidebar, live SSE updates, tool cards and approval dialogs.
- **Credential management**: `jig auth login` (numbered provider picker, hidden API-key input, blank uses the provider env var), `logout`, `check [--json]`, `status [--json]`, and `list` (masked keys). Login saves the key to `auth.json` (0600) and active provider/model/thinking/base URL defaults to `config.json`.
- **Built for accuracy**: byte-exact `edit` with CRLF-aware fallback, invalid-UTF-8-safe `read` (with byte length + validity diagnostics), regex `grep`, `glob` file search, cancellable `bash`, skills routing, deferred MCP tool discovery, empty-reply nudges, and a goal verifier that checks completion against evidence.
- **Security in the runtime, not just prompts**: permission modes (`ask`/`auto`/`plan`/`yolo`), protected-path denial, catastrophic-command blocking, untrusted-data framing, secret redaction, hash-chained audit log, API keys stripped from child environments, and an OS sandbox helper (Seatbelt on macOS, Landlock on Linux) that self-confines and re-execs.
- **Fast and portable**: one native binary (~1.8 MB ReleaseFast, no runtime dependencies), ~3 ms median startup and ~2 MB RSS for `--version`, five cross-compiled targets (macOS/Linux/Windows, arm64/x86_64), and no external Zig packages (`scripts/bench.sh`, `scripts/cross.sh`).
- **Extensible**: Agent Skills (`SKILL.md`), stdio MCP servers (direct or deferred via `tool_search`), lifecycle hooks (`user_prompt`, `before_tool`, `after_tool`, `stop`), sub-agents (`--subagents`, including git worktree isolation), background shell jobs, and Markdown session export.

## Commands

```
jig [options] [prompt...]          TUI on a terminal, or read stdin headlessly
jig -p "..."                       headless run
jig serve [--port 4096] [--web]    HTTP API + SSE + Web UI
jig --mode rpc | --acp             stdio protocols
jig auth login <provider>          save an API key
jig doctor                         diagnose config, auth, model, skills, MCP
jig mcp list | jig skills list     inspect extensions
jig sessions                       list saved sessions
jig audit verify [path]            verify the SHA-256 audit hash chain
jig help <command>                 per-command help (serve, auth, audit, rpc, acp, …)
jig __sandbox ...                  internal OS sandbox helper
```

The interactive TUI opens with a styled startup banner (version, model, mode, sandbox, workspace, and quick key hints) and `/help` lists every slash command and key binding. `jig --help` covers every flag, with per-command help via `jig help <command>` or `jig <command> --help`. See [`docs/FEATURES.md`](docs/FEATURES.md) for the full capability checklist.

## Development and documentation

Build with Zig 0.17.1. Run `zig build test` for unit tests and `make e2e` for a fresh ReleaseFast build and the offline suite. See the [test matrix](tests/README.md) for prerequisites, selective runs, formatting, API scanning and cross-target checks.

- [Documentation index](docs/README.md) · [演进计划](docs/PLAN.md) · [Feature comparison](docs/FEATURES.md)
- [Architecture](docs/ARCHITECTURE.md) · [Security](docs/SECURITY.md) · [Zig notes](docs/ZIG-0.17.md)
- [HTTP and SSE](docs/HTTP-API.md) · [RPC and ACP](docs/STDIO.md)
