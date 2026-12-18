# `jig-sdk` (Python)

Zero-dependency Python Agent SDK for [`jig`](../../README.md), supporting three transports:

1. **Remote Web / Server mode (`HttpTransport`)** — connects over HTTP + SSE to a remote `jig serve` daemon (Bearer token auth, `--workspace-root` confinement, per-session options, streaming deltas, `fork`, `rewind`, and `cancel`).
2. **Subprocess RPC mode (`RpcSession` / `AsyncRpcSession`)** — spawns an isolated `jig --mode rpc` subprocess over bidirectional JSONL stdio (Claude Agent SDK style).
3. **In-process FFI mode (`FfiClient`, libjig C ABI)** — loads the shared library with `ctypes`.

Permission modes are `auto` (default; safe autonomous: denies outside-workspace writes, privileged commands, protected credential paths, dangerous commands, and runs shell tools in the OS `workspace-write` sandbox when available) and `yolo` (full access with hard safety denials). There is no interactive `ask` mode or approval callback; legacy `ask`/`plan` values are rejected.

## Install

```bash
pip install -e sdk/python
```

Requires Python 3.10+. No third-party runtime dependencies are required.

## Remote Web Server Mode (`jig serve`)

Start the remote `jig` agent daemon:

```bash
JIG_SERVE_TOKEN=secret jig serve --host 0.0.0.0 --port 4096 \
  --workspace-root /srv/workspaces --permission auto
```

Connect from your Python Web backend (FastAPI / Starlette / Django / Celery):

```python
import asyncio
import os
from jig_sdk import AsyncJigClient, SessionOptions, TextDelta, ToolStart

async def main() -> None:
    async with AsyncJigClient.connect(
        "http://127.0.0.1:4096",
        token=os.environ["JIG_SERVE_TOKEN"],
    ) as client:
        session = await client.create_session(
            SessionOptions(
                cwd="/srv/workspaces/tenant-a",
                mode="auto",
                effort="high",
                system_prompt="Keep replies concise and cite file paths.",
            )
        )
        async for ev in session.stream("Summarize the repository layout"):
            if isinstance(ev, ToolStart):
                print(f"[tool] {ev.tool_name} {ev.input}")
            elif isinstance(ev, TextDelta):
                print(ev.text, end="", flush=True)
        # Mid-turn steering: queue one follow-up while a turn is running.
        # await session.start_prompt("..."); queued = await session.steer("also check tests")
        # queued["queued"] is True; a third prompt raises JigConflictError.
        # Transcript export / rename / search:
        # markdown = await session.export(); title = await session.rename("New title")
        # found = await client.list_sessions("query")

asyncio.run(main())
```

See [examples/fastapi_web_bridge.py](examples/fastapi_web_bridge.py) for a complete FastAPI SSE bridge.

## Subprocess RPC Mode (`jig --mode rpc`)

```python
from jig_sdk import JigClient, SpawnOptions

with JigClient.spawn(SpawnOptions(cwd=".", permission="auto")) as session:
    result = session.run("Find all TODO comments in src/")
    print(result.final_text)
```

## In-process FFI Mode (`FfiClient`, libjig C ABI)

Build the shared library (`zig build lib`, or install into `zig-out/safe/` with
`zig build lib -Doptimize=ReleaseSafe --prefix zig-out/safe`) and point
`JIG_LIB` at it (or pass `library_path=`):

```python
from jig_sdk import FfiClient

with FfiClient({
    "cwd": ".",
    "provider": "deepseek",
    "model": "deepseek-flash",
    "api_key": "...",
    "mode": "auto",
    "persist_session": True,
}) as client:
    result = client.run("Fix the failing test")
    print(result.final_text)
```

`FfiClient` exposes `prompt` (raw JSON result + event callback), `run` (aggregated
`RunResult` with typed events), `stream` (generator), `cancel`, `status`,
`set_mode`, `compact`, `rewind(keep_len, dry_run=...)` and `session_id`. The C
contract is documented in [`include/jig.h`](../../include/jig.h).

## One-shot helper

```python
from jig_sdk import async_query, SessionOptions

async for ev in async_query(
    "Fix the failing test",
    base_url="http://127.0.0.1:4096",
    token="secret",
    session_options=SessionOptions(mode="auto"),
):
    ...
```

A zero-dependency TypeScript SDK with the same HTTP/SSE and stdio RPC contract
lives in [`sdk/typescript`](../typescript/README.md).

## Tests

```bash
JIG_BIN=$PWD/zig-out/safe/bin/jig python3 -m unittest discover -s sdk/python/tests -v
```
