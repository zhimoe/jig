# Stdio integrations

Use UTF-8 JSON, one object per line. Keep stdout for protocol messages. Start a separate process per trusted client. Use distinct request IDs and match replies by ID. Both examples assume a configured model. Send each step after its prerequisite reply.

## jig RPC

Run `jig --mode rpc`. The `initialize` result identifies `jig-rpc/1`. This protocol uses its own envelopes.

```jsonl
{"id":1,"method":"initialize"}
{"id":2,"method":"set_mode","params":{"mode":"ask"}}
{"id":3,"method":"prompt","params":{"text":"Summarize README.md"}}
```

- Responses carry `type: "response"`, the request ID and either `result` or a string `error`. `initialize` reports `capabilities.images` for vision-enabled models. `prompt` accepts `params.text` and optional `params.images` (`[{media_type, data}]`, PNG/JPEG/GIF/WebP, max 5 MiB each, up to 4). Prompt results include `stop_reason`. Empty text (with no images), unknown methods, invalid images, and invalid modes return errors without closing the stream.
- Notifications carry `type: "event"` and an `event` object. For a permission event, send `{"id":4,"method":"permission","params":{"id":1,"allow":false}}` with the actual event ID inside params. The outer ID identifies your reply request.
- A second prompt during a turn can receive an `ack` with `queued: true`. Wait for its final response. A further prompt while that slot is occupied returns a busy error. Use `cancel` to signal cancellation and deny a pending approval.
- Inspect with `help` or `status` (alias `get_state`). `compact`, `new_session`, and `set_mode` require an idle session (no active turn or queued follow-up) and return a `"session is busy"` error otherwise. End with `shutdown` or `exit`.

## ACP

Run `jig --mode acp`. Use JSON-RPC 2.0 and protocol version 1. Replace SESSION with the returned `result.sessionId` and use the intended workspace as `cwd`.

```jsonl
{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":1,"clientCapabilities":{}}}
{"jsonrpc":"2.0","id":2,"method":"session/new","params":{"cwd":".","mcpServers":[]}}
{"jsonrpc":"2.0","id":3,"method":"session/set_mode","params":{"sessionId":"SESSION","modeId":"ask"}}
{"jsonrpc":"2.0","id":4,"method":"session/prompt","params":{"sessionId":"SESSION","prompt":[{"type":"text","text":"Summarize README.md"}]}}
```

- `session/load` takes `sessionId` and `cwd`. `initialize` advertises `promptCapabilities.image` according to the active model's vision capability. Prompt handling joins text blocks with newlines and accepts `{"type":"image","mimeType":"image/png","data":"<base64>"}` blocks (PNG/JPEG/GIF/WebP, max 5 MiB each, up to 4) on vision models (returning `-32602` when unsupported or invalid). Audio and embedded context are unsupported.
- `session/update` carries message chunks, thought chunks, tool calls and tool updates. Each `session/prompt` runs on a per-session worker thread and emits one final reply with `result.stopReason` (`end_turn`, `cancelled`, `max_tokens`, or `refusal`). Unknown methods return `-32601`, missing sessions return `-32001`, invalid parameters return `-32602`, and busy session mutations (`session/prompt`, `session/load`, `session/set_mode`) return `-32002`.
- Respond to `session/request_permission` with its exact string ID. For example, `{"jsonrpc":"2.0","id":"jig-perm-1","result":{"outcome":{"outcome":"selected","optionId":"reject"}}}`. The other advertised choice is `allow` for one call. Stale, duplicate, or cancelled permission replies are ignored without affecting subsequent turns.
- While a turn runs or waits for approval, the stdio reader loop stays active for `session/cancel` (request or notification) and permission replies. Repeated `session/cancel` calls are idempotent; cancelling while waiting for approval denies the tool (leaving files unchanged) and finishes the turn with `stopReason: "cancelled"`, after which the next `session/prompt` can start immediately. End with `shutdown` or `exit`.

See [HTTP and SSE](HTTP-API.md) for browser clients and [offline tests](../tests/README.md) for executable exchanges.
