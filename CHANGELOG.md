# Changelog

## 0.1.0 — 2026-12-15

Initial release (renamed from the working title `zag` to `jig` across the binary, config dirs, env vars, docs, and Web UI).

### Added
- Provider layer: OpenAI Chat Completions (DeepSeek, OpenAI, OpenRouter, Gemini OpenAI-compatible, xAI, Groq, Ollama, LM Studio) and Anthropic Messages, with SSE streaming, tool-call deltas, DeepSeek reasoning replay, usage/cache/cost accounting, retries, and request cancellation.
- Agent runtime: canonical JSON conversation, tool loop, empty-reply nudges, context compaction, max-turns/timeout/cost controls, goal verifier (`--goal`), lifecycle hooks, sub-agents (`--subagents`, worktree isolation), background shells, `--no-context-files`, secret redaction, hash-chained audit log with `jig audit verify`.
- Tools: `read` (invalid-UTF-8 diagnostics, CRLF-aware display), `write`, `edit` (byte-exact, CRLF fallback), `bash` (capture, timeout, sandbox, background), `grep` (built-in regex engine), `glob`, `skill`, `tool_search`, MCP stdio tools, `task`, `bash_output`/`bash_kill`, opt-in `web_fetch` with SSRF guards.
- Interfaces: full-screen TUI with styled startup banner and `/help`, embedded Web UI with HTTP API + SSE, headless text/JSON/JSONL, JSONL RPC, ACP v1, CLI utilities (`auth`, `doctor`, `mcp`, `skills`, `sessions`, `audit verify`, `--list-models`), comprehensive `--help` with per-command help (`jig help <command>`).
- Sessions: durable JSON storage, resume, fork, Markdown export, base64 file snapshots with rewind.
- Security: permission modes (`ask`/`auto`/`plan`/`yolo`), protected-path checks, catastrophic command blocking, macOS Seatbelt and Linux Landlock sandbox helper (`__sandbox`), untrusted-data framing, secret redaction, audit hash chain, server Origin/Host/token checks.
- Tests: 29 Zig unit tests (leak-clean), offline Python E2E suite covering CLI, tool loop, sessions, hooks, MCP deferred discovery, goal verifier, rewind, sandbox, Anthropic adapter, RPC, ACP, HTTP/SSE server, and TUI over PTY.
- Build: Zig 0.17.1, zero package dependencies, cross-compile checks for five targets, `scripts/bench.sh`, `scripts/cross.sh`, `Makefile`.
