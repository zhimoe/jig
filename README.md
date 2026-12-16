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
./zig-out/bin/jig auth logout deepseek

# interactive TUI
./zig-out/bin/jig

# one-shot headless (text, JSONL events, or one JSON object)
./zig-out/bin/jig -p "fix the failing test" --yolo
./zig-out/bin/jig -p "fix the failing test" --yolo --mode json
./zig-out/bin/jig -p "summarize this repo" --yolo --json

# local HTTP API + SSE + embedded Web UI
./zig-out/bin/jig serve --port 4096 --web

# scripting / editor integration
./zig-out/bin/jig --mode rpc          # bidirectional JSONL RPC
./zig-out/bin/jig --mode acp          # Agent Client Protocol v1
```

Credentials are read from `<agent-dir>/auth.json` (pi-compatible shape), `credentials.json` (mote-compatible), or provider environment variables (`DEEPSEEK_API_KEY`, `OPENAI_API_KEY`, `ANTHROPIC_API_KEY`, …). `--agent-dir` (or `JIG_AGENT_DIR`) isolates config, sessions, skills, MCP servers, hooks, and audit logs.

## Highlights

- **Two first-class interfaces, one runtime**: full-screen terminal UI with a niya-style startup banner (dashed rules, brand tagline, Model / Resources / Shortcuts rows), streaming transcript, thinking, tool cards, approvals, multiline editor, history, slash commands, rewind/fork/resume; and a web app (session sidebar, live SSE streaming, tool cards, approval modal, model/mode switching). Both use an agy-inspired palette: dark neutral surfaces, periwinkle `#5F87FF` accent, lavender `#AF87FF`, and coral/gold/lime status hues.
- **Credential management**: `jig auth login` (numbered provider picker, hidden API-key input, blank uses the provider env var), `logout`, `check [--json]`, `status [--json]`, and `list` (masked keys). Login saves the key to `auth.json` (0600) and active provider/model/thinking/base URL defaults to `config.json`.
- **Built for accuracy**: byte-exact `edit` with CRLF-aware fallback, invalid-UTF-8-safe `read` (with byte length + validity diagnostics), regex `grep`, glob `find`, cancellable `bash`, skills routing, deferred MCP tool discovery, empty-reply nudges, and a goal verifier that checks completion against evidence.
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

## Development

```bash
zig build test                     # unit tests (session, tools, regex, MCP, policy, hooks, audit…)
python3 tests/e2e.py               # offline end-to-end tests against a mock LLM server
zig fmt --check src/               # formatting gate
zig build check -Dtarget=x86_64-windows
zig build check -Dtarget=x86_64-linux
zig build check -Dtarget=aarch64-linux
zig build check -Dtarget=aarch64-macos
zig build check -Dtarget=x86_64-macos
python3 scripts/check_deprecated.py src  # Zig 0.17 deprecated-API scan
```

Zig 0.17.1 rules used in this codebase are documented in [`docs/ZIG-0.17.md`](docs/ZIG-0.17.md).

## Documentation

- [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md) — layers, data model, threading, ownership rules
- [`docs/FEATURES.md`](docs/FEATURES.md) — feature matrix against mote 2.0.2, niya 0.8.6, pi 1.10.0, and known gaps
- [`docs/HTTP-API.md`](docs/HTTP-API.md) — `jig serve` routes and SSE event format
- [`docs/SECURITY.md`](docs/SECURITY.md) — permission modes, sandbox, redaction, audit, web/RPC boundaries, limitations
- [`docs/ZIG-0.17.md`](docs/ZIG-0.17.md) — Zig 0.17.1 idioms, pitfalls, and verification gates
