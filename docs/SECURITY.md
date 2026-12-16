# Security model

`jig` is a local coding agent; it runs with the user's privileges and is not a
sandbox for hostile users. The controls below reduce the blast radius of model
mistakes and prompt injection.

## Permission modes

| Mode | Reads | Workspace writes | Shell / MCP / outside writes |
| --- | --- | --- | --- |
| `ask` | auto | prompt | prompt |
| `auto` (default) | auto | auto | ordinary shell and MCP auto, `sudo ` prompts, outside file writes ask, protected writes denied |
| `plan` | auto | denied | foreground bash denied, MCP may prompt |
| `yolo` | auto | auto | auto, except hard denials |

Hard denials that apply in every mode:

- Writes to protected credential paths: `~/.ssh`, `~/.aws`, `~/.gnupg`, `~/.kube`, `~/.config/gcloud`, `~/.netrc`, `<agent-dir>/auth.json`, `<agent-dir>/credentials.json`.
- Catastrophic shell patterns (`rm -rf /`, `mkfs`, raw `dd` to devices, `shutdown`/`reboot`, `halt`/`poweroff`, fork bombs).

Plan mode permits the explore task profile and blocks foreground/background bash, file changes and `bash_kill`. Read-only classification also includes enabled web fetches and `bash_output`. Do not rely on plan mode for OS isolation.

## Explainable policy rules & workspace trust

Every authorization check produces a structured verdict carrying `decision` (`allow` / `ask` / `deny`), `source` (`hard_deny` / `user_rule` / `project_rule` / `mode`), `rule_id`, and `reason`. Denials include the source and reason in both the tool error and the redacted audit log.

- **User rules**: `<agent_dir>/policy.json` (`{"rules":[{"id","decision","tools","path","command","reason"}]}`). Paths are canonicalized (`..`, symlinks, `~/`) before matching so path aliases cannot bypass rules.
- **Project rules**: `<cwd>/.jig/policy.json` (loaded for trusted workspaces).
- **Precedence**: Hard denials have highest precedence. Within a rule set, conflicts are deny-first (`deny > ask > allow`). Project rules are strictly monotonic: they can tighten permissions (`allow -> ask -> deny`) and can never relax user rules, hard denials, or `plan` mode.
- **Workspace trust & hook re-confirmation**: `<agent_dir>/trust.json` records trusted workspaces keyed by canonical workspace path along with the SHA-256 digest of `<cwd>/.jig/hooks.json`. Passing `--allow-project-hooks` records (or refreshes) trust for the current hook digest; if `.jig/hooks.json` changes afterwards, project hooks are skipped and `project_hooks_changed` is audited until re-confirmed.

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

- API keys are read from environment variables or `auth.json` (0600); keep credentials out of prompts and files submitted to the model.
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

- `jig serve` binds `127.0.0.1` by default; non-loopback binds require `--host` and use a configured or generated bearer token. Every API request checks the Host header (DNS-rebinding guard) and mutating requests check Origin; a bearer token (or `?token=`) is required when enabled.
- The Web UI receives streaming events over SSE; a ring of 2,048 events supports `Last-Event-ID` replay with a `resync` signal when a client falls behind.
- `web_fetch` (opt-in) allows only `http`/`https`, rejects loopback/private/link-local/metadata hosts, and revalidates every redirect hop.
- Project-local hooks (`.jig/hooks.json`) are opt-in via `--allow-project-hooks`; project-local MCP configs are not auto-loaded (only `<agent-dir>/mcp.json`).
- Hooks can only restrict or replace tool output; they cannot widen permissions.

## Known limitations

- Saved file snapshots contain reversible base64 data. Protect the agent directory.
- The local audit chain is unkeyed. A writer with access to the log can recompute it.
- Sandbox is not a substitute for containers when running untrusted code; the agent process itself is not sandboxed.
- DNS rebinding for `web_fetch` relies on literal-host checks, not pinned DNS resolution.
- Audit chaining detects tampering of individual lines, not truncation of the tail.
