# Changelog

## Unreleased

### Added
- Custom providers: `jig auth login <name> --base-url URL --model MODEL --api-key KEY [--wire completions|anthropic|responses]`, interactive `other` setup (provider id, base URL, model, API format, key), and `providers.<name>` entries in `<agent-dir>/config.json` with `base_url`, `model`, `wire`, `context_window`, `max_output`, `reasoning`, `vision`, `api_key`, and `env`. Custom providers appear in `auth status`/`list`, `--list-models`, and `GET /api/models`; custom provider env keys are stripped from child environments.
- Windows console support for interactive CLI/TUI detection (`GetConsoleMode` on stdin/stdout) and line prompts (`ReadConsoleW`), fixing `jig auth login` hanging with no prompt on Windows.

### Changed
- Built-in provider presets reduced to `openai`, `deepseek`, and `anthropic`; the OpenAI Responses adapter is selected with `--wire responses` or a custom provider (`wire: "responses"`).
- `jig auth login` now saves the wire and custom provider definition to `config.json`.

## 0.3.0 — 2026-12-16

### Added
- Python and TypeScript SDK session helpers: `list_sessions(query)` / `listSessions(query)` search, `rename_session` / `renameSession`, and `HttpSession.rename()` (with `SessionInfo.snippet` for search hits).
- CLI session export: `jig sessions export <id>` prints a saved session as a Markdown transcript (same formatter as HTTP export).
- HTTP server hardening: constant-time bearer token comparison; query-string `?token=` accepted only for GET/HEAD (SSE/export), never mutating requests; all responses send `Cache-Control: no-store`, `X-Content-Type-Options: nosniff`, `Referrer-Policy: no-referrer`, and `X-Frame-Options: DENY`.
- Background sub-agent tasks: `task` accepts `run_in_background: true`, returning `task1`-style ids immediately; new `task_output` polls status/final report and `task_kill` requests cancellation. Background children run in isolated threads with their own cancel token and depth/profile enforcement, are joined on Agent deinit, and reject worktree isolation.
- Nested sub-agents up to depth 2: `task` is exposed to sub-agents one level deep (depth < 2) so a general/worker child can delegate a read-only `explore` grandchild; read-only profiles remain forbidden from delegating.
- OAuth 2.0 authorization-code flow with PKCE (S256): `jig auth login <provider> --oauth --authorize-url URL --redirect-uri URL --token-url URL --client-id ID [--client-secret SECRET] [--scope SCOPE]` prints the authorization URL, reads the pasted redirect URL or code from stdin, verifies `state`, exchanges the code with a S256 `code_verifier`, and stores access/refresh tokens in `auth.json` (0600) with the existing refresh-token renewal.
- Offline full-task comparison harness (`scripts/compare_tasks.py`): runs jig, pi, claude, and codex (when installed) in isolated temp HOME/agent/workspace directories against the same loopback scripted provider for a simple turn and a verified write-tool loop; `docs/PERFORMANCE.md` records the snapshot and scope caveats.
- Web UI session controls: sidebar session search (`GET /api/sessions?q=`), rename button (`POST /api/sessions/:id/title`), fork button (`POST /api/sessions/:id/fork`), and Markdown export download link, while keeping the zero-dependency embedded SPA.
- Local startup/footprint comparison harness (`scripts/compare.py`, `make compare`): measures `--version` median/p95 latency and resolved executable size for jig plus any installed `niya`, `mote`, `pi`, `codex`, and `claude` CLIs without prompts/network; `docs/PERFORMANCE.md` records a dated snapshot and scope caveats.
- Session search and rename: `jig sessions list` shows id/title/message count/model/cwd, `jig sessions search <query>` matches titles/cwd/model/message text (with snippets), `jig sessions rename <id> <title>` updates saved sessions atomically; HTTP adds `GET /api/sessions?q=` filtering and `POST /api/sessions/:id/title`.
- Expanded reproducible benchmark suite (`scripts/bench.py` via `scripts/bench.sh`): startup, binary/help size, headless simple turns, write tool loops, parallel reads, HTTP health readiness, HTTP prompt → SSE `agent_end` latency, and RSS, with a documented reference snapshot in `docs/PERFORMANCE.md`.
- Per-session cost budgets over HTTP and SDKs: `POST /api/sessions` accepts `max_cost` (negative values rejected with `400`), Python `SessionOptions.max_cost` / `SpawnOptions.max_cost`, TypeScript `SessionOptions.maxCost` / `SpawnOptions.maxCost`, Zig `ClientOptions.max_cost`, and libjig option `max_cost`.
- MCP sampling: jig advertises the `sampling` capability and answers server-initiated `sampling/createMessage` requests during stdio tool calls by calling the configured model (bounded to 16 server requests per RPC, 64 messages / 200 KB input, and 16k output tokens).
- Mid-run cost budget enforcement: `--max-cost` is passed into the agent runtime, checked after every model response before tool execution, and stops the turn with `budget_exceeded` plus a clear error (instead of only checking after the run).
- MCP client protocol completeness: advertises the `roots` capability, answers server-initiated `roots/list` requests with the workspace root (`file://` URI), and rejects unsupported server requests with JSON-RPC `-32601` instead of leaving them waiting until timeout.
- HTTP server observability: `GET /api/metrics` exposes Prometheus text metrics (`jig_info`, `jig_sessions`, `jig_sessions_running`, `jig_sessions_queued`, `jig_retired_sessions`, `jig_events_total`, `jig_uptime_seconds`), protected by the normal API token when configured. Runtime counters also expose `jig_turns_total`, `jig_tool_calls_total`, `jig_tokens_input_total`, `jig_tokens_output_total`, `jig_tokens_cache_read_total`, and `jig_cost_usd_total`, aggregated atomically across live sessions.
- Anthropic prompt caching: requests place ephemeral `cache_control` breakpoints on the system block and the final content block of the latest user turn, and usage accounting records `cache_read_input_tokens` / `cache_creation_input_tokens`.
- MCP prompts: servers advertising the `prompts` capability now expose `mcp_list_prompts` (names, argument schemas, descriptions) and `mcp_get_prompt` (renders a template with `arguments` and returns its messages), including text/image/resource content blocks.
- Native OpenAI Responses API adapter (`--provider openai-responses` or `-m openai-responses/<model>`): `POST /v1/responses` with streaming SSE (`response.output_text.delta`, reasoning-summary deltas, streamed `function_call_arguments.delta`), plain-JSON fallback, images with vision degradation, reasoning effort mapping, and accumulated usage/cache tokens.
- Sandboxed JavaScript `codemode` tool (`--codemode`): model-written JavaScript runs in a `node --permission` child whose only readable file is the temporary script; tools are called through `await tool(name, args)` over an NDJSON stdio bridge back to the host so policy, hooks, redaction, and audit still apply to every nested call. `codemode`/`task` recursion is blocked, nested tool calls are capped at 32, execution is bounded by `timeout_ms` (default 60 s), and Node's permission model blocks filesystem access, child processes, workers, FFI, and network where supported.
- Built-in browser automation (`--browser-tools`): a `browser` tool with `navigate`/`evaluate`/`text`/`screenshot`/`click`/`fill`/`wait`/`close` actions over the Chrome DevTools Protocol, implemented with a minimal masked WebSocket client; auto-launches headless Chrome/Chromium (`JIG_CHROME`) or attaches to `JIG_CDP_WS`, with loopback-only endpoints, http/https navigation only, workspace-confined screenshot paths, and a fresh profile using `--use-mock-keychain` so the user profile/keychain is never touched.
- OAuth 2.0 device-authorization login: `jig auth login <provider> --oauth --device-url URL --token-url URL --client-id ID [--client-secret SECRET] [--scope S]` (or `JIG_OAUTH_*` env vars) polls the token endpoint and stores the access token plus refresh metadata in `auth.json` (0600) for Bearer-token providers. Expiring access tokens are renewed automatically via the `refresh_token` grant when credentials load, rewriting `auth.json` (0600) with the new access/refresh tokens.
- JS/TS plugin tools: `<agent_dir>/plugins/*.{js,mjs,cjs,ts}` exporting `tools` with `handler(input, ctx)` are discovered at startup and exposed as `plugin_<plugin>_<tool>` via a Node harness (Node >= 22.18, `JIG_NODE` override, fresh process per call, stripped child env, `--no-plugins` to disable).
- Config-driven LSP diagnostics (`<agent-dir>/lsp.json`): lazy stdio language-server clients, automatic diagnostics appended after `write`/`edit`, an explicit `lsp_diagnostics` tool, server-request replies, and bounded timeouts.
- MCP resources: servers advertising `resources` capability expose `mcp_list_resources` and `mcp_read_resource` tools (text and binary-resource handling).
- MCP HTTP OAuth: optional per-server `oauth` config fetches a Bearer access token via refresh-token or client-credentials grant before connecting (custom headers still take precedence when explicitly set).
- Built-in `web_search` tool (opt-in with `--web-tools`): DuckDuckGo HTML by default or a `JIG_SEARCH_URL` query prefix (e.g. self-hosted SearXNG), ranked titles/URLs/snippets with HTML/entity stripping and redirect-URL decoding, private-host blocking on the default endpoint, and origin-pinned redirects for custom endpoints.
- HTTP/SSE mid-turn steering: `POST /api/sessions/:id/prompt` queues one follow-up while a turn runs (`202 {queued: true}`) and rejects a third prompt with `409`, matching RPC/TUI queueing; session metadata exposes `queued`, and the Python SDK (`start_prompt`/`steer`) and TypeScript SDK (`startPrompt`/`steer`/`submitPrompt`) expose steering helpers.
- HTTP session export (`GET /api/sessions/:id/export`, `text/markdown`) with Python `HttpSession.export()` / TypeScript `HttpSession.export()` helpers, plus `running`/`queued` counts in `/api/health`.
- Bounded parallel scheduling for independent read-only work: when one assistant step emits two or more `read`/`grep`/`glob` calls and/or read-only `explore` `task` calls, they run concurrently in waves of at most 4 with per-task arenas and ordered result assembly; hooks, policy, writes, shell, MCP, and non-explore sub-agents stay strictly serial.
- Zero-dependency TypeScript SDK (`sdk/typescript`, `jig-sdk`): typed events, `JigClient`/`HttpSession` over HTTP/SSE, `RpcSession` over stdio JSONL, image attachments, one-shot helpers, and Node test suites covering types, SSE framing, and real `jig --mode rpc` integration.
- Hardened `auto` policy: protected credential paths are denied for reads as well as writes; shell commands naming protected paths or the agent directory are hard-denied; expanded destructive-command patterns (home/system-dir deletion and writes, remote payloads piped to a shell, force pushes); command-position privilege escalation detection (`sudo`/`doas`/`su`/`pkexec`/`runuser`).
- `auto` mode now defaults to the OS `workspace-write` sandbox (Seatbelt/Landlock) when a backend is available; `--sandbox` overrides explicitly; background shells are sandboxed too.
- Read-only sub-agent profile flag (`read_only`) replaces the old plan-mode enforcement for `explore` sub-agents.

- Sandbox network policy flag: `--sandbox-net on|off|auto` (or `JIG_SANDBOX_NET`; `Settings.sandbox_net`, libjig option `sandbox_net`, Zig/Python/TypeScript SDK spawn options) controls outbound network for sandboxed shell commands. `auto` preserves prior defaults (`read-only` blocks network, `workspace-write` allows it); `off` denies outbound network while keeping workspace writes, enforced by Seatbelt on macOS and Landlock ABI ≥ 4 on Linux. `jig doctor` reports the effective policy.

### Changed
- **Breaking**: permission modes are now only `auto` (safe autonomous, default) and `yolo` (full access with hard denials). `ask` and `plan` modes, interactive approval gates/UI/cards, `permission` events/routes/RPC methods, ACP `session/request_permission`, libjig `jig_set_approval`, and SDK `on_permission` callbacks were removed. In `auto`, outside-workspace writes and privileged commands are denied rather than prompted. Legacy `ask` policy rules resolve to `deny`.
- Python SDK (`jig_sdk`), C ABI (`include/jig.h`), Web UI, docs, and all test suites updated for the two-mode contract and the TS SDK.
- Version bumped to 0.3.0.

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
