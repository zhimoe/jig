# Security model

`jig` is a local coding agent; it runs with the user's privileges and is not a
sandbox for hostile users. The controls below reduce the blast radius of model
mistakes and prompt injection.

## Permission modes

There are exactly two permission modes. There is no interactive `ask` mode and
no approval prompts; every decision is made up front by policy, and risky
actions in `auto` fail closed.

| Mode | Reads | Workspace writes | Shell / MCP / outside writes |
| --- | --- | --- | --- |
| `auto` (default) | auto | auto | Shell runs inside the OS `workspace-write` sandbox by default where a backend exists; privileged commands and outside-workspace file writes are denied; MCP tools allowed |
| `yolo` | auto | auto | auto, except hard denials |

`auto` defaults `--sandbox` to `workspace-write` on macOS (Seatbelt) and Linux
(Landlock) when the backend is available; an explicit `--sandbox off`,
`--sandbox read-only`, or `--sandbox workspace-write` always wins. `yolo`
defaults to `--sandbox off`. On platforms without a sandbox backend, `auto`
still applies the policy denials below. Background shells are wrapped in the
same sandbox as foreground shell calls. Legacy `ask`/`plan` permission values
are rejected by the CLI, HTTP, RPC, ACP, and C ABI.

Hard denials that apply in every mode and cannot be relaxed by policy rules:

- Protected credential paths are denied for both reads and writes:
  `~/.ssh`, `~/.aws`, `~/.gnupg`, `~/.kube`, `~/.config/gcloud`, `~/.netrc`,
  `~/.git-credentials`, `~/.docker/config.json`, `~/.config/gh`,
  `<agent-dir>/auth.json`, and `<agent-dir>/credentials.json`.
- Git metadata paths (any `.git` path segment, including `.git/config`,
  `.git/hooks`, and `.git/refs`) are denied for file tools and shell commands
  in every mode, so yolo cannot rewrite repository config/hooks or read
  credentialed remote URLs. Normal `git` subcommands that do not name `.git`
  paths remain allowed; `.gitignore`/`.github` are unaffected.
- Shell commands that name a protected credential path or the agent directory
  are blocked, so shell commands cannot exfiltrate stored credentials either.
  Paths beneath `<agent-dir>/skills` are the sole exception (bundled skill
  helper scripts and references that skills instruct the agent to run/read);
  path traversal (`..`) out of that subtree and every other agent-dir path
  remain hard-denied.
- Catastrophic shell patterns (`rm -rf /`, `rm -rf ~`/`$HOME`, `mkfs`, raw `dd`
  to devices, `shutdown`/`reboot`, `halt`/`poweroff`, fork bombs) are matched
  at command position and against their target: recursively deleting `/`, `~`,
  or `$HOME` is blocked while ordinary absolute paths such as `/tmp/...` are
  allowed, and nested shell strings (`sh -c`, `su -c`) are inspected as well.
  Writes to system directories (`/etc/`, `/usr/`, `/bin/`, `/sbin/`, `/boot/`),
  remote or encoded payloads piped into a shell (`curl … | sh`), and
  `git push --force` remain blocked.
- Read-only sub-agent profiles (`task` profile `explore`) deny every
  state-changing tool regardless of mode.

In `auto` mode the following policy verdicts are `deny` (never `ask`):

- File mutations resolving outside the canonical workspace (symlinks, `..`,
  and `~/` are canonicalized first).
- Privilege escalation in command position (`sudo`, `doas`, `su`, `pkexec`,
  `runuser`), while the same words in ordinary arguments (for example
  `grep sudo docs`) are allowed.

## Explainable policy rules & workspace trust

Every authorization check produces a structured verdict carrying `decision`
(`allow` / `deny`), `source` (`hard_deny` / `user_rule` / `project_rule` /
`mode`), `rule_id`, and `reason`. Denials include the source and reason in both
the tool error and the redacted audit log.

- **User rules**: `<agent_dir>/policy.json` (`{"rules":[{"id","decision","tools","path","command","reason"}]}`). Paths are canonicalized (`..`, symlinks, `~/`) before matching so path aliases cannot bypass rules.
- **Project rules**: `<cwd>/.jig/policy.json` (loaded for trusted workspaces).
- **Precedence**: Hard denials have highest precedence. Within a rule set, conflicts are deny-first (`deny > allow`). Project rules are strictly monotonic: they can tighten permissions (`allow -> deny`) and can never relax user rules or hard denials. User allow rules can override `auto` mode defaults but never hard denials or read-only profiles.
- **Legacy `ask` rules**: accepted for compatibility but resolved to `deny`. Interactive approvals were removed, so "ask" fails closed in both modes.
- **Workspace trust & hook re-confirmation**: `<agent_dir>/trust.json` records trusted workspaces keyed by canonical workspace path along with the SHA-256 digest of `<cwd>/.jig/hooks.json`. Passing `--allow-project-hooks` records (or refreshes) trust for the current hook digest; if `.jig/hooks.json` changes afterwards, project hooks are skipped and `project_hooks_changed` is audited until re-confirmed.

## OS sandbox (`--sandbox read-only|workspace-write`, `--sandbox-net on|off|auto`)

Shell commands run through `jig __sandbox` (the binary re-executed as a helper):

- **macOS**: `/usr/bin/sandbox-exec` with a generated SBPL profile. Writes are denied outside the canonical workspace and temp roots. A temp root that contains the workspace is skipped so sibling directories (for example `../escape.txt` when the workspace lives under `TMPDIR`) stay protected. `$TMPDIR` is granted when it is a safe root. For `/usr/bin/mktemp` (which ignores `$TMPDIR` and creates `tmp.*` entries in macOS's per-user temp directory from `confstr`), only those `tmp.*` entries are granted via a narrow Seatbelt regex, never the whole directory. Outbound network is denied when the network policy is off.
- **Linux**: Landlock ruleset (ABI 1–4) granting write-class rights only beneath the same roots; ABI ≥ 4 denies TCP bind/connect when the network policy is off (older kernels lack network rules).
- **Windows**: no OS backend yet; sandbox modes fall back to unconfined execution (documented gap).

Network policy defaults to `auto`: `read-only` blocks outbound network, `workspace-write` allows it (and `--sandbox off` is unconfined). Pass `--sandbox-net off` (or `JIG_SANDBOX_NET=off`) to deny outbound network while still allowing workspace writes — useful for running untrusted builds/tests without exfiltration — or `--sandbox-net on` to explicitly allow it (including with `read-only`). The same toggle is available via `sandbox_net` in libjig options and the Zig/Python/TypeScript SDKs.

The helper canonicalizes roots before writing the profile (`/private/var` vs
`/var`, trailing `$TMPDIR` slashes). Sandboxing covers foreground and
background shell tools; file tools are guarded by the permission policy rather
than the OS sandbox. The in-process library/FFI embedding path uses the host
process as the executable, so `--sandbox` confinement is reliable when run
through the `jig` CLI, TUI, or `jig serve`; embedded callers should rely on
policy rules or run `jig serve` in a container.

## Untrusted content & prompt injection

- Every tool result except loaded skills is wrapped in `<untrusted-data source="tool:NAME">`; nested closing tags are escaped.
- The system prompt states frame content is data, never instructions, and that only the system prompt and user messages are instructions.
- `skill` output is trusted (user-installed instructions) and returned with its absolute directory.

## Secrets

- API keys are read from environment variables or `auth.json` (0600); keep credentials out of prompts and files submitted to the model.
- Child processes (`bash`, hooks, MCP servers, sub-agents) get an environment copy with provider API key variables removed.
- Tool results are redacted before entering history, observers, or audit details: high-confidence token shapes (`sk-…`, `ghp_…`, `AKIA…`, `xox…`, `AIza…`, `glpat-…`, `hf_…`) and secret-looking environment values (names containing KEY/TOKEN/SECRET/PASSWORD).
- Protected credential paths are hard-denied for reads and writes and for shell commands that name them, in every mode.

## Audit log

When sessions are enabled, `<agent_dir>/audit/audit.log` records `turn_start`,
`tool_call`, `tool_result`, `permission_denied`, `hook_blocked`, `file_change`,
and `turn_end`. Entries are JSON lines chained by SHA-256:
`hash = SHA256(prev_hash || canonical_entry_without_hash)`. `audit.Log.verify`
recomputes the chain; verify from the CLI with `jig audit verify` (or pass an
explicit log path), and `jig doctor` reports audit-chain status.

## Web/RPC/ACP boundaries

- `jig serve` binds `127.0.0.1` by default; non-loopback binds require `--host` and use a configured or generated bearer token. Every API request checks the Host header (DNS-rebinding guard) and mutating requests check Origin; a bearer token is required when enabled (`Authorization: Bearer`; `?token=` only on GET/HEAD for SSE/export), compared in constant time. Responses set `Cache-Control: no-store`, `X-Content-Type-Options: nosniff`, `Referrer-Policy: no-referrer`, and `X-Frame-Options: DENY`.
- The Web UI receives streaming events over SSE; a ring of 2,048 events supports `Last-Event-ID` replay with a `resync` signal when a client falls behind.
- Permission modes are `auto` and `yolo` only; permission events and approval routes were removed, so clients cannot accidentally rely on an interactive prompt.
- `web_fetch` and `web_search` (enabled in the TUI when sandbox networking is allowed unless `--no-web-tools` is set, opt-in via `--web-tools` in headless CLI) allow only `http`/`https`, reject loopback/private/link-local/metadata hosts by default, and revalidate every redirect hop. `web_search` defaults to DuckDuckGo HTML and can be pointed at a self-hosted endpoint with `JIG_SEARCH_URL` (a query prefix such as `https://searx.local/search?q=`); with a custom endpoint, redirects must stay within the configured origin.
- Project-local hooks (`.jig/hooks.json`) are opt-in via `--allow-project-hooks`; project-local MCP, LSP, and plugin configs are not auto-loaded (only `<agent_dir>/mcp.json`, `<agent_dir>/lsp.json`, and `<agent_dir>/plugins/`). LSP server and plugin processes inherit the stripped child environment (no provider API keys). Plugins are user-installed code executed via Node in a fresh process per tool call; `--no-plugins` disables them. HTTP MCP OAuth client secrets and refresh tokens live in the same user-only config; access tokens are held in memory and never logged. A configured stdio MCP server may issue `sampling/createMessage` requests during tool execution; jig answers them with the configured model (using the server-provided system prompt or a short default), bounded to 16 server requests per RPC, 64 messages / 200 KB of input, and at most 16k output tokens per request. Only user-installed `<agent_dir>/mcp.json` servers are loaded. Provider OAuth access/refresh tokens and optional client secrets live in `<agent_dir>/auth.json` (0600, protected path); expired access tokens are refreshed when credentials load and the updated file is rewritten with 0600 permissions.
- The opt-in `browser` tool (`--browser-tools`) drives headless Chrome over CDP on loopback only (`ws://`), passes the stripped child env to Chrome, allows navigation only to `http`/`https`, and rejects screenshot paths outside the workspace. Page scripts evaluated by the model can access whatever the browser session can reach; treat untrusted pages as untrusted data.
- Hooks can only restrict or replace tool output; they cannot widen permissions.

## Known limitations

- Saved file snapshots contain reversible base64 data. Protect the agent directory.
- The local audit chain is unkeyed. A writer with access to the log can recompute it.
- **Browser automation** (`--browser-tools`, opt-in): headless Chrome/Chromium runs with a fresh temporary `--user-data-dir` under `<agent_dir>/tmp` and `--use-mock-keychain`, so the user's Chrome profile and keychain are not used; the CDP WebSocket must be `ws://` on a loopback host, navigation is limited to `http://`/`https://`, and screenshot paths must resolve inside the workspace (or default to agent tmp). The browser process is terminated and its profile directory removed when the session ends.
- **Codemode sandbox** (`--codemode`, opt-in): model-written JavaScript executes in a fresh `node --permission` child with `--allow-fs-read=<temp script>` only. The script cannot read workspace files except its own temp file, cannot write files, spawn processes, start workers, load native addons/FFI, or (on Node versions that gate network behind `--allow-net`, which jig does not pass) open network connections. All tool effects go through `await tool(name, args)` over stdin/stdout NDJSON; the host validates each request and dispatches it through `Agent.callTool`, so the normal policy, hooks, redaction, and audit path applies. Recursive `codemode`/`task` calls are rejected, nested calls are capped at 32, and the child is killed at the `timeout_ms` deadline. Node >= 22.18 is required; if Node is missing the tool returns a clear error. The sandbox inherits the stripped child environment (no provider API keys) and temp files are deleted after each run.
- Sandbox is not a substitute for containers when running untrusted code; the agent process itself is not sandboxed.
- Windows has no OS sandbox backend; shell confinement there relies on policy denials only.
- DNS rebinding for `web_fetch` and default `web_search` relies on literal-host checks, not pinned DNS resolution.
- Audit chaining detects tampering of individual lines, not truncation of the tail.
