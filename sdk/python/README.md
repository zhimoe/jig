# `jig-sdk` (Python)

Zero-dependency Python Agent SDK for [`jig`](../../README.md), supporting both:

1. **Remote Web / Server mode (`HttpTransport`)** — connects over HTTP + SSE to a remote `jig serve` daemon (with Bearer token auth, `--workspace-root` confinement, per-session options, streaming deltas, interactive tool approvals, `fork`, `rewind`, and `cancel`).
2. **Subprocess RPC mode (`RpcTransport`)** — spawns an isolated `jig --mode rpc` subprocess over bidirectional JSONL stdio (the same architecture as Claude Agent SDK).

## 3. In-process FFI mode (`FfiClient`, libjig C ABI)

Build the shared library (`zig build lib`, or install into `zig-out-safe/` with
`zig build lib -Doptimize=ReleaseSafe --prefix zig-out-safe`) and point
`JIG_LIB` at it (or pass `library_path=`). The same zero-dependency package loads
it with `ctypes`:

```python
from jig_sdk import FfiClient

with FfiClient({
    "cwd": ".",
    "provider": "deepseek",
    "model": "deepseek-flash",
    "api_key": "...",
    "mode": "ask",
    "persist_session": True,
}) as client:
    result = client.run("Fix the failing test", on_permission=lambda req: req.tool == "read")
    print(result.final_text)
```

`FfiClient` exposes `prompt` (raw JSON result + event callback), `run` (aggregated
`RunResult` with typed events), `stream` (generator), `cancel`, `status`,
`set_mode`, `compact`, `rewind(keep_len, dry_run=...)` and `session_id`. The C
contract is documented in [`include/jig.h`](../../include/jig.h).

## Install

```bash
pip install -e sdk/python
```

Requires Python 3.10+. No third-party runtime dependencies are required.

## 1. Remote Web Server Mode (`jig serve`)

Start the remote `jig` agent daemon:

```bash
JIG_SERVE_TOKEN=secret jig serve --host 0.0.0.0 --port 4096 \
  --workspace-root /srv/workspaces --permission ask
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
                mode="ask",
                effort="high",
                system_prompt="Keep replies concise and cite file paths.",
            )
        )
        async for ev in session.stream(
            "Summarize the repository layout",
            on_permission=lambda req: req.tool in {"read", "grep", "glob"},
        ):
            if isinstance(ev, ToolStart):
                print(f"[tool] {ev.tool_name} {ev.input}")
            elif isinstance(ev, TextDelta):
                print(ev.text, end="", flush=True)

asyncio.run(main())
```

See [examples/fastapi_web_bridge.py](examples/fastapi_web_bridge.py) for a complete FastAPI SSE + browser approval bridge.

## 2. Subprocess RPC Mode (`jig --mode rpc`, Claude Agent SDK style)

```python
from jig_sdk import JigClient, SpawnOptions

with JigClient.spawn(SpawnOptions(cwd=".", permission="ask")) as session:
    result = session.run(
        "Find all TODO comments in src/",
        on_permission=lambda req: req.tool != "bash",
    )
    print(result.final_text)
```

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

## Tests

```bash
python3 -m unittest discover -s sdk/python/tests -v
```
