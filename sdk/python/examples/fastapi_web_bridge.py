"""Example FastAPI Web bridge forwarding remote `jig serve` sessions to browser clients.

Start the remote jig agent daemon (e.g. on a worker host or inside a sandbox container):

    JIG_SERVE_TOKEN=dev-secret jig serve --host 0.0.0.0 --port 4096 \
        --workspace-root /srv/workspaces --permission ask

Then start this Python Web backend:

    JIG_SERVER_URL=http://127.0.0.1:4096 JIG_SERVE_TOKEN=dev-secret \
        uvicorn fastapi_web_bridge:app --port 8000
"""

from __future__ import annotations

import json
import os
from dataclasses import asdict
from typing import AsyncIterator

from fastapi import FastAPI, HTTPException
from fastapi.responses import StreamingResponse
from pydantic import BaseModel

from jig_sdk import AsyncJigClient, JigHttpError, SessionOptions

JIG_URL = os.environ.get("JIG_SERVER_URL", "http://127.0.0.1:4096")
JIG_TOKEN = os.environ.get("JIG_SERVE_TOKEN")

app = FastAPI(title="jig Web Bridge")
client = AsyncJigClient.connect(JIG_URL, token=JIG_TOKEN)


class CreateSessionBody(BaseModel):
    cwd: str | None = None
    mode: str | None = "ask"
    effort: str | None = "high"
    system_prompt: str | None = None


class PromptBody(BaseModel):
    text: str


class ApprovalBody(BaseModel):
    id: int
    allow: bool


@app.post("/sessions")
async def create_session(body: CreateSessionBody) -> dict:
    try:
        session = await client.create_session(
            SessionOptions(
                cwd=body.cwd,
                mode=body.mode,  # type: ignore[arg-type]
                effort=body.effort,
                system_prompt=body.system_prompt,
            )
        )
        return {"id": session.id, "cwd": session.info.cwd, "mode": session.info.mode}
    except JigHttpError as exc:
        raise HTTPException(status_code=exc.status, detail=exc.message) from exc


@app.post("/sessions/{session_id}/stream")
async def stream_turn(session_id: str, body: PromptBody) -> StreamingResponse:
    """Streams jig agent events to the browser as SSE while keeping approvals interactive."""
    try:
        session = await client.get_session(session_id)
    except JigHttpError as exc:
        raise HTTPException(status_code=exc.status, detail=exc.message) from exc

    async def event_generator() -> AsyncIterator[str]:
        async for ev in session.stream(body.text):
            yield f"data: {json.dumps(asdict(ev), ensure_ascii=False)}\n\n"

    return StreamingResponse(event_generator(), media_type="text/event-stream")


@app.post("/sessions/{session_id}/approve")
async def approve_tool(session_id: str, body: ApprovalBody) -> dict:
    """Forwards a browser user's Approve/Deny click to the waiting tool execution."""
    session = await client.get_session(session_id)
    ok = await session.answer_permission(body.id, body.allow)
    return {"ok": ok}


@app.post("/sessions/{session_id}/cancel")
async def cancel_turn(session_id: str) -> dict:
    session = await client.get_session(session_id)
    await session.cancel()
    return {"ok": True}
