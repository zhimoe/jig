# `jig serve` HTTP API and SSE

`jig serve [--port 4096] [--host 127.0.0.1] [--web] [--token] [--workspace-root <dir>]`

Binds `127.0.0.1` by default. A non-loopback `--host` or `--token` (or
`JIG_SERVE_TOKEN`) requires a bearer token on every `/api/*` route except `/api/health` (`Authorization: Bearer
<token>`; `?token=` is accepted only on `GET`/`HEAD` requests such as SSE and
export downloads); the Web UI shell at `/` is public and reads the `#token=`
fragment. The startup line prints the URL. Requests validate the `Host` header
(loopback or explicit IP literal / exposed mode) and mutating requests validate
`Origin` (same host or localhost). Token comparison is constant-time, and all
responses send `Cache-Control: no-store`, `X-Content-Type-Options: nosniff`,
`Referrer-Policy: no-referrer`, and `X-Frame-Options: DENY`.

When `--workspace-root <dir>` (or `JIG_WORKSPACE_ROOT`) is set, new sessions
default to that directory and reject any `cwd` resolving outside it with
HTTP `403`.

Permission modes are `auto` (safe autonomous; the default) and `yolo` (full
access with hard safety denials). Legacy `ask`/`plan` values are rejected with
`400`. There are no interactive approval events or routes: `auto` denies
outside-workspace writes, privileged commands, protected credential paths, and
dangerous commands outright.

## Routes

| Method | Path | Description |
| --- | --- | --- |
| GET | `/` | Embedded single-page Web UI |
| GET | `/api/health` | `{ok, version, sessions, running, queued}` (public) |
| GET | `/api/metrics` | Prometheus text metrics (`jig_info`, `jig_sessions`, `jig_sessions_running`, `jig_sessions_queued`, `jig_retired_sessions`, `jig_events_total`, `jig_turns_total`, `jig_tool_calls_total`, `jig_tokens_input_total`, `jig_tokens_output_total`, `jig_tokens_cache_read_total`, `jig_cost_usd_total`, `jig_uptime_seconds`); follows API auth |
| GET | `/api/models` | Current model + preset and custom-provider model list with `configured` flags |
| GET | `/api/sessions` | Live sessions merged with saved sessions on disk (`provider`, `preview`, `title_source`, `parent_session_id` included); optional `?q=<query>` searches titles, ids, cwd, model, and saved message text (returns matching sessions with `snippet`) |
| POST | `/api/sessions` | 201 Create or open a live session: `{cwd?, session_id?, model?, mode?, effort?, system_prompt?, goal?, max_turns?, max_cost?}` (`max_cost` is a per-session USD budget enforced mid-turn; negative values return `400`; a missing `session_id` returns `404` and never creates a file). Reopening a saved session restores its persisted provider/model/effort/mode/goal unless explicit fields are supplied (`explicit request > session settings > config/env defaults`) |
| GET | `/api/sessions/:id` | Session metadata (`provider`, `model`, `mode`, `effort`, `goal`, `settings`, `auth_missing`, `title_source`, `preview`, `parent_session_id`, `read_only`, `queued`, `pending_rewind_index`, `vision`) + `messages` array + `last_seq`; saved sessions auto-load without requiring provider credentials |
| DELETE | `/api/sessions/:id` | Stop turn, remove from live map (retired until exit) |
| POST | `/api/sessions/:id/prompt` | 202 Start a turn (or queue one follow-up while busy) `{text, images?: [{media_type, data}]}` → `{ok, id, after_seq, queued?}` (PNG/JPEG/GIF/WebP, max 5 MiB each, up to 4); `409` when a follow-up is already queued |
| POST | `/api/sessions/:id/cancel` | Cooperative cancel of the active turn (a queued follow-up still runs) |
| GET | `/api/sessions/:id/events` | SSE event stream (`Last-Event-ID` / `?after=N`) |
| GET | `/api/sessions/:id/export` | Session transcript as `text/markdown` (auto-loads saved sessions) |
| POST | `/api/sessions/:id/title` | Rename a live or saved session `{title}` (1–200 bytes); persists the title with `title_source: "user"` and returns `{ok, title}` |
| POST | `/api/sessions/:id/mode` | Set mode `{mode: auto\|yolo}`; legacy modes return `400`; persisted to the session atomically (`500` on write failure, live state unchanged) |
| POST | `/api/sessions/:id/model` | Switch model `{model: "provider/id"}`; resolves credentials fresh from auth/env, persists provider/model to the session, returns `{ok, model, provider, auth_missing}` (`500` on write failure, live state unchanged) |
| POST | `/api/sessions/:id/thinking` | Set reasoning effort `{effort: "low"\|"medium"\|"high"\|"off"}`; persisted to the session atomically (`500` on write failure, live state unchanged) |
| POST | `/api/sessions/:id/compact` | Compact history (idle sessions only) |
| POST | `/api/sessions/:id/rewind` | Preflight (`dry_run?`) and crash-safe [file rewind](ARCHITECTURE.md#persistence-and-rewind) to `{index}`: `200` on success, `409` with `conflicts[]` when blocked or busy, `500` with `failures[]` and `pending: true` on partial I/O failure |
| POST | `/api/sessions/:id/fork` | 201 Fork an idle session into a new live session |

Errors carry `{"error":"..."}`. Invalid mode or empty prompt returns 400, missing provider credentials on a new turn returns `400` with a `jig auth login <provider>` hint (`auth_missing: true` remains readable on session detail so history can be viewed), missing API bearer token on a protected route returns 401, rejected Host or Origin returns 403, missing sessions return 404, and a full follow-up queue or rewind conflict returns 409 (rewind responses also carry `ok`, `pending`, `target_index`, `removed`, `restored`, `deleted`, `messages`, `conflicts`, and `failures`). Settings write failures return 500 without partially updating live state or disk. See the [server test](../tests/README.md) for a complete exchange.

## SSE events

Replay returns frames strictly after the supplied `ID`. A valid `after` query overrides
the `Last-Event-ID` header. Reconnect with the last processed frame ID. On resync, discard stale buffered frames and rebuild from the session detail.

Each frame has an `id` (monotonic sequence) and a JSON `data` object with `type`:

- `thinking` `{text}` and `text` `{text}` — streamed deltas.
- `tool_start` `{toolCallId, toolName, input}`
- `tool_end` `{toolCallId, toolName, content, isError}`
- `turn_end` `{stopReason, tokensIn, tokensOut, cacheRead, costUsd}`
- `agent_end` `{stopReason, error, finalText, steps, tokensIn, tokensOut, costUsd}` (`stopReason: "budget_exceeded"` with a `cost budget exceeded` error when the session budget is hit)
- `status` `{message}`
- `event: resync` — the client fell behind the 2,048-frame replay window; refetch the session and reconnect with the current `last_seq`.

The session worker thread publishes events; SSE readers poll the ring every
80 ms and emit a `: keepalive` comment after 10 s of silence.

### Mid-turn steering

While a turn is running, `POST /api/sessions/:id/prompt` queues exactly one
follow-up and responds `202 {"ok":true,"queued":true,"id":...,"after_seq":...}`;
a further prompt returns `409` until the queue drains. The queued turn starts
automatically when the active turn ends (or is cancelled), on the same session
and SSE stream. The Python and TypeScript SDKs expose this as `session.steer(...)`
alongside `start_prompt`/`startPrompt` subscription helpers.

## Example

```bash
curl -s localhost:4096/api/health
SID=$(curl -s -X POST localhost:4096/api/sessions -d '{}' | jq -r .id)
curl -sN localhost:4096/api/sessions/$SID/events?after=0 &
curl -s -X POST localhost:4096/api/sessions/$SID/prompt -d '{"text":"fix the failing test"}'
```

The zero-dependency Python client lives in [`sdk/python`](../sdk/python/README.md)
and the zero-dependency TypeScript client in [`sdk/typescript`](../sdk/typescript/README.md).
