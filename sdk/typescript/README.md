# `jig-sdk` (TypeScript)

Zero-dependency TypeScript SDK for [`jig`](../../README.md). It supports both:

1. **Remote HTTP/SSE** — connects to a `jig serve` daemon with optional Bearer token auth.
2. **Stdio JSONL RPC** — spawns an isolated `jig --mode rpc` subprocess.

Requires Node.js >= 22.18. The SDK runs directly from TypeScript source using
Node's native type stripping; there is no build step and no runtime dependency.

## Quick start: remote `jig serve`

```bash
JIG_SERVE_TOKEN=secret jig serve --port 4096 --permission auto
```

```ts
import { JigClient } from "jig-sdk";

const client = new JigClient("http://127.0.0.1:4096", { token: "secret" });
const session = await client.createSession({
  cwd: "/srv/workspaces/tenant-a",
  mode: "auto",
  effort: "high",
  systemPrompt: "Keep replies concise and cite file paths.",
});

for await (const ev of session.stream("Summarize the repository layout")) {
  if (ev.type === "text") console.log(ev.text);
  else if (ev.type === "tool_start") console.log("tool:", ev.toolName, ev.input);
}

const result = await session.run("Fix the failing test");
console.log(result.finalText, result.tokensIn, result.tokensOut, result.costUsd);
await session.delete();
```

`client.transport` exposes the lower-level `HttpTransport` (`health`, `models`,
`listSessions(query?)`, `createSession`, `getSession`, `deleteSession`, `renameSession`, `startPrompt`,
`submitPrompt`, `exportMarkdown`, `cancel`, `setMode`, `setModel`, `setThinking`,
`compact`, `rewind`, `fork`, and `iterEvents`). `HttpSession` also supports
`refresh`, `startPrompt`, `steer`, `export`, `rename`, `cancel`, `setMode`, `setModel`,
`setThinking`, `compact`, `rewind`, `fork`, `delete`, and
`subscribe({ after, lastEventId, signal })`. Session metadata includes
`running` and `queued`; `/api/health` reports counts.

`session.steer(prompt)` queues one follow-up while a turn is running and
returns `{ afterSeq, queued, raw }`; `session.startPrompt(prompt)` starts a turn
without subscribing, and a third prompt while the queue is full rejects with
`JigConflictError` (HTTP 409). Session metadata includes `queued`.

`stream` accepts `{ images, after, signal, includeRaw }`. It starts a prompt
when `after` is omitted and stops when `agent_end` is emitted unless
`includeRaw: true`. Supplying `after` replays events strictly after that
sequence number without starting a new turn. Pass `ImageAttachment.fromFile`
(5 MiB max, PNG/JPEG/GIF/WebP) in `images`.

## Quick start: spawned RPC

```ts
import { JigClient } from "jig-sdk";

const rpc = JigClient.spawn({
  cwd: ".",
  provider: "deepseek",
  model: "deepseek-flash",
  permission: "auto",
  noSession: true,
});
await rpc.start(); // runs initialize; serverInfo.protocol === "jig-rpc/1"
try {
  const result = await rpc.run("Find all TODO comments in src/");
  console.log(result.finalText);
  await rpc.setMode("auto");
  console.log(await rpc.status());
} finally {
  await rpc.close(); // or await rpc.shutdown()
}
```

`RpcSession` exposes `start`, `call`, `stream`, `run`, `status`, `getState`,
`setMode`, `compact`, `newSession`, `cancel`, `shutdown`, `close`, and
`Symbol.asyncDispose`. Spawn options map to CLI flags via `buildSpawnArgs`
(including `--mode rpc`, `--agent-dir`, `--provider`, `-m`, `--base-url`,
`--api-key`, `--thinking`, `--yolo` or `--permission`, sandbox, feature flags,
`--max-turns`, `--goal`, and `extraArgs`).

## One-shot helpers

`query` (async generator) and `runOnce` (aggregated `RunResult`) support either
a remote `baseUrl` or a local spawned RPC session:

```ts
import { query, runOnce } from "jig-sdk";

for await (const ev of query("Explain this repo", { spawnOptions: { cwd: "." } })) {
  if (ev.type === "text") process.stdout.write(ev.text);
}

const result = await runOnce("Summarize README.md", {
  baseUrl: "http://127.0.0.1:4096",
  token: "secret",
  sessionOptions: { mode: "auto" },
});
```

## Events

Every transport emits the same typed discriminated union (`AgentEvent`) with
exact wire `type` strings:

| `type` | Fields |
| --- | --- |
| `text` | `text`, `seq` |
| `thinking` | `text`, `seq` |
| `tool_start` | `toolCallId`, `toolName`, `input`, `seq` |
| `tool_end` | `toolCallId`, `toolName`, `content`, `isError`, `seq` |
| `turn_end` | `stopReason`, `tokensIn`, `tokensOut`, `cacheRead`, `costUsd`, `seq` |
| `agent_end` | `stopReason`, `error`, `finalText`, `steps`, `tokensIn`, `tokensOut`, `costUsd`, `seq` |
| `status` | `message`, `seq` |
| `resync` | `lastSeq`, `seq` (SSE `event: resync` fallback) |
| `raw` | `raw`, `seq` (unknown event payload) |

`parseEvent(data, seq?)` accepts camelCase and snake_case wire fields and
normalizes them (`toolCallId`, `toolName`, `isError`, `stopReason`, `tokensIn`,
`tokensOut`, `cacheRead`, `costUsd`, `finalText`, `lastSeq`). `RunResult`
aggregates `finalText`, `thinking`, `stopReason`, `error`, `steps`, `tokensIn`,
`tokensOut`, `costUsd`, and `events`.

## Permissions

Permission modes are only `"auto"` and `"yolo"`. There is no interactive `ask`
or `plan` mode, no permission event, and no approval callback. Mode values
outside `auto`/`yolo` are rejected: `sessionOptionsToPayload` and
`buildSpawnArgs` throw locally, while the HTTP server returns `400` and RPC
returns an error response. `auto` runs autonomously, denying writes outside the
workspace and privileged commands; `yolo` allows all tools except hard safety
denials.

## Errors

- `JigError` — base error
- `JigHttpError` (`status`, `path`, `detail`)
- `JigAuthError` (401), `JigForbiddenError` (403), `JigNotFoundError` (404),
  `JigConflictError` (409)
- `JigProcessError` — RPC spawn/exit/timeout failures; includes captured
  `stderr` and surfaces allocator leak reports

## Tests

```bash
cd sdk/typescript
node --test test/*.test.ts
```

Set `JIG_BIN` to point at a `jig` binary for the RPC end-to-end tests; the test
also checks `../../zig-out/bin/jig` and `../../zig-out/safe/bin/jig` and skips
the end-to-end tests when no binary is available.
