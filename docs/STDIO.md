# Stdio integrations

Use UTF-8 JSON, one object per line. Keep stdout for protocol messages. Start a separate process per trusted client. Use distinct request IDs and match replies by ID. Both examples assume a configured model. Send each step after its prerequisite reply.

Permission modes are `auto` (default; safe autonomous, no prompts) and `yolo`
(full access with hard safety denials). Legacy `ask`/`plan` values return an
invalid-mode error. There are no interactive permission events or callbacks.

## jig RPC

Run `jig --mode rpc`. The `initialize` result identifies `jig-rpc/1`. This protocol uses its own envelopes.

```jsonl
{"id":1,"method":"initialize"}
{"id":2,"method":"set_mode","params":{"mode":"auto"}}
{"id":3,"method":"prompt","params":{"text":"Summarize README.md"}}
```

- Responses carry `type: "response"`, the request ID and either `result` or a string `error`. `initialize` reports `capabilities.images` for vision-enabled models and no permission capability. `prompt` accepts `params.text` and optional `params.images` (`[{media_type, data}]`, PNG/JPEG/GIF/WebP, max 5 MiB each, up to 4). Prompt results include `stop_reason`. Empty text (with no images), unknown methods, invalid images, invalid modes (including `ask`/`plan`), and missing provider credentials (with a `jig auth login <provider>` hint) return errors without closing the stream.
- Notifications carry `type: "event"` and an `event` object using the [shared SSE event schema](HTTP-API.md#sse-events). The `permission` method and event were removed.
- A second prompt during a turn can receive an `ack` with `queued: true`. Wait for its final response. A further prompt while that slot is occupied returns a busy error. Use `cancel` to signal cancellation of the active turn or a running tool.
- Inspect with `help` or `status` (alias `get_state`; reports `model`, `mode`, `effort`, `goal`, `auth_missing`, `messages`, `session_id`, `usage`). `load_session` (alias `resume`) takes `params.session_id` and opens a saved session on an idle host, restoring its provider/model/effort/mode/goal and repaired transcript without creating a new file (`cannot load session` error when missing). `compact`, `new_session`, `load_session`, and `set_mode` require an idle session (no active turn or queued follow-up) and return a `"session is busy"` error otherwise. `set_mode` persists the mode to the session. End with `shutdown` or `exit`.

## ACP

Run `jig --mode acp`. Use JSON-RPC 2.0 and protocol version 1. Replace SESSION with the returned `result.sessionId` and use the intended workspace as `cwd`.

```jsonl
{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":1,"clientCapabilities":{}}}
{"jsonrpc":"2.0","id":2,"method":"session/new","params":{"cwd":".","mcpServers":[]}}
{"jsonrpc":"2.0","id":3,"method":"session/set_mode","params":{"sessionId":"SESSION","modeId":"auto"}}
{"jsonrpc":"2.0","id":4,"method":"session/prompt","params":{"sessionId":"SESSION","prompt":[{"type":"text","text":"Summarize README.md"}]}}
```

- `session/new` advertises only `auto` and `yolo` in `result.modes.availableModes` with `currentModeId` set to the session's active mode (`auto` by default). `session/set_mode` rejects other values with `-32602` and persists the mode to the session (write failure returns `-32603`).
- `session/load` takes `sessionId` and `cwd`, loads the saved session (restoring provider/model/effort/mode/goal and repaired transcript), and returns the restored `modes`; unknown or invalid ids return `-32001` without creating a file. `initialize` advertises `promptCapabilities.image` according to the active model's vision capability. Prompt handling joins text blocks with newlines and accepts `{"type":"image","mimeType":"image/png","data":"<base64>"}` blocks (PNG/JPEG/GIF/WebP, max 5 MiB each, up to 4) on vision models (returning `-32602` when unsupported or invalid). Audio and embedded context are unsupported. A prompt without provider credentials returns `-32603` with a `jig auth login <provider>` hint.
- `session/update` carries message chunks, thought chunks, tool calls and tool updates. Each `session/prompt` runs on a per-session worker thread and emits one final reply with `result.stopReason` (`end_turn`, `cancelled`, `max_tokens`, or `refusal`). `session/request_permission` is no longer sent; `auto` policies deny unsafe tools directly and `yolo` allows them subject to hard denials. Unknown methods return `-32601`, missing sessions return `-32001`, invalid parameters return `-32602`, and busy session mutations (`session/prompt`, `session/load`, `session/set_mode`) return `-32002`.
- While a turn runs (including while a tool executes), the stdio reader loop stays active for `session/cancel` (request or notification). Repeated `session/cancel` calls are idempotent; cancelling a running tool terminates it and finishes the turn with `stopReason: "cancelled"`, after which the next `session/prompt` can start immediately. End with `shutdown` or `exit`.

See [HTTP and SSE](HTTP-API.md) for browser clients and [offline tests](../tests/README.md) for executable exchanges.
