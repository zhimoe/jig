# Changelog

## 0.2.0 — 2026-12-16

### Added
- Dual-mode kernel boundary (`src/kernel.zig`, `src/protocol/events.zig`) with the `jig-core` module, layer import guards, architecture ratchet, and kernel-only test target.
- `SessionHost` (`src/agent/host.zig`) unifying turn workers, cancellation, approval gates, and follow-up queueing across HTTP/SSE, stdio RPC, and ACP frontends.
- C ABI shared library `libjig` (`include/jig.h`, `src/lib.zig`, `zig build lib`) and zero-dependency Python SDK `FfiClient` transport.
- Swappable session message arena for bounded long-session memory, allocation-failure and arena-bound tests, parser fuzz targets, seeded property tests, and a targeted mutation gate.
- ReleaseSafe E2E leak assertions, ThreadSanitizer build option, and GitHub CI (Linux/macOS/Windows) plus nightly fuzz workflow.
- TUI: OSC 7501 program status, live step checklist/focus updates, drag selection copy, proxy tunnel fixes, and simplified startup banner.

### Changed
- Version bumped to 0.2.0.

## 0.1.0 — 2026-12-15

Initial release (renamed from the working title `zag` to `jig` across the binary, config dirs, env vars, docs, and Web UI).

### Added
- Provider layer: OpenAI Chat Completions (DeepSeek, OpenAI, OpenRouter, Gemini OpenAI-compatible, xAI, Groq) and Anthropic Messages, with SSE streaming, tool-call deltas, DeepSeek reasoning replay, usage/cache/cost accounting, retries, and request cancellation. Local Ollama/LM Studio presets were removed in favor of the DeepSeek default.
- Agent runtime: canonical JSON conversation, tool loop, empty-reply nudges, context compaction, max-turns/timeout/cost controls, goal verifier (`--goal`), lifecycle hooks, sub-agents (`--subagents`, worktree isolation), background shells, `--no-context-files`, secret redaction, hash-chained audit log with `jig audit verify`.
- Tools: `read` (invalid-UTF-8 diagnostics, CRLF-aware display), `write`, `edit` (byte-exact, CRLF fallback), `bash` (capture, timeout, sandbox, background), `grep` (built-in regex engine), `glob`, `skill`, `tool_search`, MCP stdio tools, `task`, `bash_output`/`bash_kill`, opt-in `web_fetch` with SSRF guards.
- Interfaces: full-screen TUI with a niya-style startup banner (dashed rules, brand tagline, Model / Resources / Shortcuts rows) and `/help`; embedded Web UI with HTTP API + SSE; headless text/JSON/JSONL; JSONL RPC; ACP v1; CLI utilities (`auth`, `doctor`, `mcp`, `skills`, `sessions`, `audit verify`, `--list-models`), comprehensive `--help` with per-command help (`jig help <command>`).
- Theme: agy-inspired dark palette with periwinkle `#5F87FF` accent, lavender `#AF87FF` secondary, and coral/gold/lime status colors across TUI and Web UI.
- Auth: `jig auth login` (numbered provider picker + hidden API-key prompt, env-var fallback, `$ENV_VAR` expansion), `logout`, `check [--json]`, `status [--json]`, `list` with masked keys; login persists active provider/model/thinking/base URL to `config.json`.
- Sessions: durable JSON storage, resume, fork, Markdown export, base64 file snapshots with rewind.
- Security: permission modes (`ask`/`auto`/`plan`/`yolo`), protected-path checks, catastrophic command blocking, macOS Seatbelt and Linux Landlock sandbox helper (`__sandbox`), untrusted-data framing, secret redaction, audit hash chain, server Origin/Host/token checks.
- Tests: 29 Zig unit tests (leak-clean), offline Python E2E suite covering CLI, tool loop, sessions, hooks, MCP deferred discovery, goal verifier, rewind, sandbox, Anthropic adapter, RPC, ACP, HTTP/SSE server, and TUI over PTY.
- Build: Zig 0.17.1, zero package dependencies, cross-compile checks for five targets, `scripts/bench.sh`, `scripts/cross.sh`, `Makefile`.
