# Security model

`jig` is a local coding agent; it runs with the user's privileges and is not a
sandbox for hostile users. The controls below reduce the blast radius of model
mistakes and prompt injection.

## Permission modes

| Mode | Reads | Workspace writes | Shell / MCP / outside writes |
| --- | --- | --- | --- |
| `ask` | auto | prompt | prompt |
| `auto` (default) | auto | auto | shell auto except `sudo`/catastrophic; outside or protected writes ask |
| `plan` | auto | denied | denied (read-only planning) |
| `yolo` | auto | auto | auto, except hard denials |

Hard denials that apply in every mode:

- Writes to protected credential paths: `~/.ssh`, `~/.aws`, `~/.gnupg`, `~/.kube`, `~/.config/gcloud`, `~/.netrc`, `<agent-dir>/auth.json`, `<agent-dir>/credentials.json`.
- Catastrophic shell patterns (`rm -rf /`, `mkfs`, raw `dd` to devices, `shutdown`/`reboot`, `halt`/`poweroff`, fork bombs).
- Plan mode blocks `write`, `edit`, non-explore `bash`, and background jobs.

Interactive modes (`ask`) surface an approval UI in the TUI and Web UI; RPC
and ACP round-trip `permission` requests to the client. Headless runs without an
approval channel deny `ask` decisions.

## OS sandbox (`--sandbox read-only|workspace-write`)

Shell commands run through `jig __sandbox` (the binary re-executed as a helper):

- **macOS**: `/usr/bin/sandbox-exec` with a generated SBPL profile. Writes are denied outside the canonical workspace and temp roots; `read-only` also denies outbound network.
- **Linux**: Landlock ruleset (ABI 1–4) granting write-class rights only beneath the same roots; ABI ≥ 4 denies TCP bind/connect when network is off.
- **Windows**: no OS backend yet; sandbox modes fall back to unconfined execution (documented gap).

The helper canonicalizes roots before writing the profile (`/private/var` vs
`/var`, trailing `$TMPDIR` slashes). Sandboxing covers the shell tool; file tools
are guarded by the permission policy rather than the OS sandbox.

## Untrusted content & prompt injection

- Every tool result except loaded skills is wrapped in `<untrusted-data source="tool:NAME">`; nested closing tags are escaped.
- The system prompt states frame content is data, never instructions, and that only the system prompt and user messages are instructions.
- `skill` output is trusted (user-installed instructions) and returned with its absolute directory.

## Secrets

- API keys are read from environment variables or `auth.json` (0600); they are never written into prompts, logs, or child environments.
- Child processes (`bash`, hooks, MCP servers, sub-agents) get an environment copy with provider API key variables removed.
- Tool results are redacted before entering history, observers, or audit details: high-confidence token shapes (`sk-…`, `ghp_…`, `AKIA…`, `xox…`, `AIza…`, `glpat-…`, `hf_…`) and secret-looking environment values (names containing KEY/TOKEN/SECRET/PASSWORD).

## Audit log

When sessions are enabled, `<agent_dir>/audit/audit.log` records `turn_start`,
`tool_call`, `tool_result`, `permission_denied`, `hook_blocked`, `file_change`,
and `turn_end`. Entries are JSON lines chained by SHA-256:
`hash = SHA256(prev_hash || canonical_entry_without_hash)`. `audit.Log.verify`
recomputes the chain; verify from the CLI with `jig audit verify` (or pass an
explicit log path), and `jig doctor` reports audit-chain status.

## Web/RPC/ACP boundaries

- `jig serve` binds `127.0.0.1` by default; non-loopback binds require `--host` and always generate a bearer token. Every API request checks the Host header (DNS-rebinding guard) and mutating requests check Origin; a bearer token (or `?token=`) is required when enabled.
- The Web UI receives streaming events over SSE; a ring of 2,048 events supports `Last-Event-ID` replay with a `resync` signal when a client falls behind.
- `web_fetch` (opt-in) allows only `http`/`https`, rejects loopback/private/link-local/metadata hosts, and revalidates every redirect hop.
- Project-local hooks (`.jig/hooks.json`) are opt-in via `--allow-project-hooks`; project-local MCP configs are not auto-loaded (only `<agent-dir>/mcp.json`).
- Hooks can only restrict or replace tool output; they cannot widen permissions.

## Known limitations

- No workspace-trust prompt; the user is expected to choose the agent directory and flags.
- Pattern-based allow/ask/deny rule files are not implemented yet (modes + hooks + protected paths only).
- Sandbox is not a substitute for containers when running untrusted code; the agent process itself is not sandboxed.
- DNS rebinding for `web_fetch` relies on literal-host checks, not pinned DNS resolution.
- Audit chaining detects tampering of individual lines, not truncation of the tail.
