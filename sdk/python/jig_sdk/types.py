"""Typed data models and unified event parsing for jig HTTP/SSE and RPC transports."""

from __future__ import annotations

import base64
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Literal, Sequence, Union

MAX_IMAGE_BYTES = 5 * 1024 * 1024
MAX_IMAGES_PER_PROMPT = 4
ALLOWED_IMAGE_MIMES = frozenset({"image/png", "image/jpeg", "image/gif", "image/webp"})


def sniff_image_mime(raw: bytes) -> str | None:
    if len(raw) >= 8 and raw[:8] == b"\x89PNG\r\n\x1a\n":
        return "image/png"
    if len(raw) >= 3 and raw[:3] == b"\xff\xd8\xff":
        return "image/jpeg"
    if len(raw) >= 6 and raw[:6] in (b"GIF87a", b"GIF89a"):
        return "image/gif"
    if len(raw) >= 12 and raw[:4] == b"RIFF" and raw[8:12] == b"WEBP":
        return "image/webp"
    return None


@dataclass(slots=True, frozen=True)
class ImageAttachment:
    """Validated base64 image attachment for multimodal prompts (PNG/JPEG/GIF/WebP, max 5 MiB)."""

    media_type: str
    data: str

    @classmethod
    def from_file(cls, path: str | Path) -> ImageAttachment:
        p = Path(path)
        raw = p.read_bytes()
        if len(raw) > MAX_IMAGE_BYTES:
            raise ValueError(f"image exceeds {MAX_IMAGE_BYTES} byte limit: {p}")
        mime = sniff_image_mime(raw)
        if mime is None or mime not in ALLOWED_IMAGE_MIMES:
            raise ValueError(f"unsupported image format (expected PNG/JPEG/GIF/WebP): {p}")
        return cls(media_type=mime, data=base64.b64encode(raw).decode("ascii"))

    def to_dict(self) -> dict[str, str]:
        return {"media_type": self.media_type, "data": self.data}

PermissionMode = Literal["auto", "yolo"]
ThinkingEffort = Literal["off", "low", "medium", "high"]


@dataclass(slots=True)
class SessionOptions:
    """Options passed when creating or opening a session on a remote `jig serve`."""

    cwd: str | None = None
    session_id: str | None = None
    model: str | None = None
    mode: PermissionMode | None = None
    effort: ThinkingEffort | str | None = None
    system_prompt: str | None = None
    goal: str | None = None
    max_turns: int | None = None
    max_cost: float | None = None

    def to_payload(self) -> dict[str, Any]:
        body: dict[str, Any] = {}
        if self.cwd is not None:
            body["cwd"] = self.cwd
        if self.session_id is not None:
            body["session_id"] = self.session_id
        if self.model is not None:
            body["model"] = self.model
        if self.mode is not None:
            body["mode"] = self.mode
        if self.effort is not None:
            body["effort"] = self.effort
        if self.system_prompt is not None:
            body["system_prompt"] = self.system_prompt
        if self.goal is not None:
            body["goal"] = self.goal
        if self.max_turns is not None:
            body["max_turns"] = self.max_turns
        if self.max_cost is not None:
            body["max_cost"] = self.max_cost
        return body


@dataclass(slots=True)
class SpawnOptions:
    """Options for launching a local/container `jig --mode rpc` subprocess."""

    binary: str = "jig"
    cwd: str | None = None
    agent_dir: str | None = None
    provider: str | None = None
    model: str | None = None
    base_url: str | None = None
    api_key: str | None = None
    thinking: str | None = None
    permission: PermissionMode | None = None
    yolo: bool = False
    sandbox: str | None = None
    sandbox_net: str | None = None
    no_session: bool = False
    no_mcp: bool = False
    no_skills: bool = False
    no_context_files: bool = False
    subagents: bool = False
    web_tools: bool = False
    browser_tools: bool = False
    codemode: bool = False
    max_turns: int | None = None
    max_cost: float | None = None
    goal: str | None = None
    extra_args: list[str] = field(default_factory=list)
    env: dict[str, str] | None = None

    def build_argv(self) -> list[str]:
        argv = [self.binary, "--mode", "rpc"]
        if self.agent_dir:
            argv += ["--agent-dir", self.agent_dir]
        if self.provider:
            argv += ["--provider", self.provider]
        if self.model:
            argv += ["-m", self.model]
        if self.base_url:
            argv += ["--base-url", self.base_url]
        if self.api_key:
            argv += ["--api-key", self.api_key]
        if self.thinking:
            argv += ["--thinking", self.thinking]
        if self.yolo:
            argv.append("--yolo")
        elif self.permission:
            if self.permission not in ("auto", "yolo"):
                raise ValueError(f"invalid permission mode: {self.permission!r} (use 'auto' or 'yolo')")
            argv += ["--permission", self.permission]
        if self.sandbox:
            argv += ["--sandbox", self.sandbox]
        if self.sandbox_net:
            argv += ["--sandbox-net", self.sandbox_net]
        if self.no_session:
            argv.append("--no-session")
        if self.no_mcp:
            argv.append("--no-mcp")
        if self.no_skills:
            argv.append("--no-skills")
        if self.no_context_files:
            argv.append("--no-context-files")
        if self.subagents:
            argv.append("--subagents")
        if self.web_tools:
            argv.append("--web-tools")
        if self.browser_tools:
            argv.append("--browser-tools")
        if self.codemode:
            argv.append("--codemode")
        if self.max_turns is not None:
            argv += ["--max-turns", str(self.max_turns)]
        if self.max_cost is not None:
            argv += ["--max-cost", str(self.max_cost)]
        if self.goal:
            argv += ["--goal", self.goal]
        argv.extend(self.extra_args)
        return argv


@dataclass(slots=True)
class SessionInfo:
    """Metadata for a live or persisted session on `jig serve`."""

    id: str
    title: str = ""
    cwd: str = ""
    model: str = ""
    mode: str = "auto"
    effort: str = "high"
    running: bool = False
    queued: bool = False
    messages: int = 0
    updated_ns: int = 0
    last_seq: int = 0
    read_only: bool = False
    pending_rewind_index: int | None = None
    vision: bool = False
    snippet: str = ""
    raw_messages: list[dict[str, Any]] | None = None

    @classmethod
    def from_dict(cls, d: dict[str, Any]) -> SessionInfo:
        msgs = d.get("messages")
        if isinstance(msgs, list):
            msg_count = len(msgs)
            raw_msgs: list[dict[str, Any]] | None = msgs
        else:
            msg_count = int(msgs or 0)
            raw_msgs = None
        pri = d.get("pending_rewind_index")
        return cls(
            id=str(d.get("id", "")),
            title=str(d.get("title", "")),
            cwd=str(d.get("cwd", "")),
            model=str(d.get("model", "")),
            mode=str(d.get("mode", "auto")),
            effort=str(d.get("effort", "high")),
            running=bool(d.get("running", False)),
            queued=bool(d.get("queued", False)),
            messages=msg_count,
            updated_ns=int(d.get("updated_ns", 0)),
            last_seq=int(d.get("last_seq", 0)),
            read_only=bool(d.get("read_only", False)),
            pending_rewind_index=int(pri) if isinstance(pri, int) else None,
            vision=bool(d.get("vision", False)),
            snippet=str(d.get("snippet", "")),
            raw_messages=raw_msgs,
        )


@dataclass(slots=True)
class TextDelta:
    text: str
    seq: int | None = None
    type: Literal["text"] = "text"


@dataclass(slots=True)
class ThinkingDelta:
    text: str
    seq: int | None = None
    type: Literal["thinking"] = "thinking"


@dataclass(slots=True)
class ToolStart:
    tool_call_id: str
    tool_name: str
    input: dict[str, Any]
    seq: int | None = None
    type: Literal["tool_start"] = "tool_start"


@dataclass(slots=True)
class ToolEnd:
    tool_call_id: str
    tool_name: str
    content: str
    is_error: bool = False
    seq: int | None = None
    type: Literal["tool_end"] = "tool_end"


@dataclass(slots=True)
class TurnEnd:
    stop_reason: str = ""
    tokens_in: int = 0
    tokens_out: int = 0
    cache_read: int = 0
    cost_usd: float = 0.0
    seq: int | None = None
    type: Literal["turn_end"] = "turn_end"


@dataclass(slots=True)
class AgentEnd:
    stop_reason: str = ""
    error: str | None = None
    final_text: str = ""
    steps: int = 0
    tokens_in: int = 0
    tokens_out: int = 0
    cost_usd: float = 0.0
    seq: int | None = None
    type: Literal["agent_end"] = "agent_end"


@dataclass(slots=True)
class StatusEvent:
    message: str
    seq: int | None = None
    type: Literal["status"] = "status"


@dataclass(slots=True)
class ResyncEvent:
    last_seq: int
    seq: int | None = None
    type: Literal["resync"] = "resync"


@dataclass(slots=True)
class RawEvent:
    raw: dict[str, Any]
    seq: int | None = None
    type: str = "raw"


AgentEvent = Union[
    TextDelta,
    ThinkingDelta,
    ToolStart,
    ToolEnd,
    TurnEnd,
    AgentEnd,
    StatusEvent,
    ResyncEvent,
    RawEvent,
]


@dataclass(slots=True)
class RunResult:
    """Aggregated outcome of a completed agent turn."""

    final_text: str = ""
    thinking: str = ""
    stop_reason: str = ""
    error: str | None = None
    steps: int = 0
    tokens_in: int = 0
    tokens_out: int = 0
    cost_usd: float = 0.0
    events: list[AgentEvent] = field(default_factory=list)


def parse_event(data: dict[str, Any], seq: int | None = None) -> AgentEvent:
    """Converts a raw JSON event payload from SSE or RPC into a typed event."""
    t = data.get("type", "")
    if t == "text":
        return TextDelta(text=str(data.get("text", "")), seq=seq)
    if t == "thinking":
        return ThinkingDelta(text=str(data.get("text", "")), seq=seq)
    if t == "tool_start":
        inp = data.get("input")
        return ToolStart(
            tool_call_id=str(data.get("toolCallId", "")),
            tool_name=str(data.get("toolName", "")),
            input=inp if isinstance(inp, dict) else {},
            seq=seq,
        )
    if t == "tool_end":
        return ToolEnd(
            tool_call_id=str(data.get("toolCallId", "")),
            tool_name=str(data.get("toolName", "")),
            content=str(data.get("content", "")),
            is_error=bool(data.get("isError", False)),
            seq=seq,
        )
    if t == "turn_end":
        return TurnEnd(
            stop_reason=str(data.get("stopReason", "")),
            tokens_in=int(data.get("tokensIn", 0)),
            tokens_out=int(data.get("tokensOut", 0)),
            cache_read=int(data.get("cacheRead", 0)),
            cost_usd=float(data.get("costUsd", 0.0)),
            seq=seq,
        )
    if t == "agent_end":
        err = data.get("error")
        return AgentEnd(
            stop_reason=str(data.get("stopReason", "")),
            error=str(err) if err else None,
            final_text=str(data.get("finalText", "")),
            steps=int(data.get("steps", 0)),
            tokens_in=int(data.get("tokensIn", 0)),
            tokens_out=int(data.get("tokensOut", 0)),
            cost_usd=float(data.get("costUsd", 0.0)),
            seq=seq,
        )
    if t == "status":
        return StatusEvent(message=str(data.get("message", "")), seq=seq)
    if t == "resync":
        return ResyncEvent(last_seq=int(data.get("lastSeq", 0)), seq=seq)
    return RawEvent(raw=data, seq=seq, type=str(t or "raw"))
