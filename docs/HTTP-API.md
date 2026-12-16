# `jig serve` HTTP API and SSE

`jig serve [--port 4096] [--host 127.0.0.1] [--web] [--token] [--workspace-root <dir>]`

Binds `127.0.0.1` by default. A non-loopback `--host` or `--token` (or
`JIG_SERVE_TOKEN`) requires a bearer token on every `/api/*` route except `/api/health` (`Authorization: Bearer
<token>` or `?token=`); the Web UI shell at `/` is public and reads the
`#token=` fragment. The startup line prints the URL. Requests validate the
`Host` header (loopback or explicit IP literal / exposed mode) and mutating
requests validate `Origin` (same host or localhost).

When `--workspace-root <dir>` (or `JIG_WORKSPACE_ROOT`) is set, new sessions
default to that directory and reject any `cwd` resolving outside it with
HTTP `403`.

## Routes

| Method | Path | Description |
| --- | --- | --- |
| GET | `/` | Embedded single-page Web UI |
| GET | `/api/health` | `{ok, version, sessions}` |
| GET | `/api/models` | Current model + preset list with `configured` flags |
| GET | `/api/sessions` | Live sessions merged with saved sessions on disk |
| POST | `/api/sessions` | 201 Create or open a live session: `{cwd?, session_id?, model?, mode?, effort?, system_prompt?, goal?, max_turns?}` |
| GET | `/api/sessions/:id` | Session metadata (`read_only`, `pending_rewind_index`, `vision`) + `messages` array + `last_seq` |
| DELETE | `/api/sessions/:id` | Stop turn, remove from live map (retired until exit) |
| POST | `/api/sessions/:id/prompt` | 202 Start a turn `{text, images?: [{media_type, data}]}` → `{ok, id, after_seq}` (PNG/JPEG/GIF/WebP, max 5 MiB each, up to 4); `409` when busy |
| POST | `/api/sessions/:id/cancel` | Cooperative cancel/deny pending approval |
| GET | `/api/sessions/:id/events` | SSE event stream (`Last-Event-ID` / `?after=N`) |
| POST | `/api/sessions/:id/permission` | Answer approval `{id, allow}` |
| POST | `/api/sessions/:id/mode` | Set mode `{mode: ask\|auto\|plan\|yolo}` |
| POST | `/api/sessions/:id/model` | Switch model `{model: "provider/id"}` |
| POST | `/api/sessions/:id/thinking` | Set reasoning effort `{effort: "low"\|"medium"\|"high"\|"off"}` |
| POST | `/api/sessions/:id/compact` | Compact history (idle sessions only) |
| POST | `/api/sessions/:id/rewind` | Preflight (`dry_run?`) and crash-safe [file rewind](ARCHITECTURE.md#persistence-and-rewind) to `{index}`: `200` on success, `409` with `conflicts[]` when blocked or busy, `500` with `failures[]` and `pending: true` on partial I/O failure |
| POST | `/api/sessions/:id/fork` | 201 Fork an idle session into a new live session |

Errors carry `{"error":"..."}`. Invalid mode or empty prompt returns 400, missing credentials on a protected route returns 401, rejected Host or Origin returns 403, missing sessions return 404, and busy sessions or rewind conflicts return 409 (rewind responses also carry `ok`, `pending`, `target_index`, `removed`, `restored`, `deleted`, `messages`, `conflicts`, and `failures`). See the [server test](../tests/README.md) for a complete exchange.

## SSE events

Replay returns frames strictly after the supplied ID. A valid `after` query overrides the `Last-Event-ID` header. Reconnect with the last processed frame ID. On resync, discard stale buffered frames and rebuild from the session detail.

Each frame has an `id` (monotonic sequence) and a JSON `data` object with `type`:

- `thinking` `{text}` and `text` `{text}` — streamed deltas.
- `tool_start` `{toolCallId, toolName, input}`
- `tool_end` `{toolCallId, toolName, content, isError}`
- `turn_end` `{stopReason, tokensIn, tokensOut, cacheRead, costUsd}`
- `agent_end` `{stopReason, error, finalText, steps, tokensIn, tokensOut, costUsd}`
- `status` `{message}`
- `permission` `{id, tool, input}` — answer with `POST .../permission {id, allow}`
- `event: resync` — the client fell behind the 2,048-frame replay window; refetch the session and reconnect with the current `last_seq`.

The session worker thread publishes events; SSE readers poll the ring every
80 ms and emit a `: keepalive` comment after 10 s of silence.

## Example

```bash
curl -s localhost:4096/api/health
SID=$(curl -s -X POST localhost:4096/api/sessions -d '{}' | jq -r .id)
curl -sN localhost:4096/api/sessions/$SID/events?after=0 &
curl -s -X POST localhost:4096/api/sessions/$SID/prompt -d '{"text":"fix the failing test"}'
```
