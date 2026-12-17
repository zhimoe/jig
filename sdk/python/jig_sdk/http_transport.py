"""HTTP + SSE transport for connecting to a remote `jig serve` daemon."""

from __future__ import annotations

import asyncio
import http.client
import json
import ssl
import threading
from typing import Any, AsyncIterator, Iterator, Sequence
from urllib.parse import quote, urlparse

from .errors import (
    JigAuthError,
    JigConflictError,
    JigError,
    JigForbiddenError,
    JigHttpError,
    JigNotFoundError,
)
from .types import (
    AgentEnd,
    AgentEvent,
    ImageAttachment,
    PermissionMode,
    RunResult,
    SessionInfo,
    SessionOptions,
    TextDelta,
    ThinkingDelta,
    parse_event,
)


def _raise_for_status(status: int, raw_body: bytes, path: str) -> None:
    msg = raw_body.decode("utf-8", errors="replace").strip()
    try:
        parsed = json.loads(msg)
        if isinstance(parsed, dict) and "error" in parsed:
            msg = str(parsed["error"])
    except ValueError:
        pass
    if status == 401:
        raise JigAuthError(status, msg, path)
    if status == 403:
        raise JigForbiddenError(status, msg, path)
    if status == 404:
        raise JigNotFoundError(status, msg, path)
    if status == 409:
        raise JigConflictError(status, msg, path)
    raise JigHttpError(status, msg, path)


class HttpTransport:
    """Synchronous HTTP + SSE transport targeting a `jig serve` URL."""

    def __init__(
        self,
        base_url: str,
        *,
        token: str | None = None,
        timeout: float = 30.0,
        stream_timeout: float = 300.0,
        ssl_context: ssl.SSLContext | None = None,
    ) -> None:
        parsed = urlparse(base_url.rstrip("/"))
        if parsed.scheme not in ("http", "https") or not parsed.hostname:
            raise JigError(f"invalid base_url: {base_url!r}")
        self.base_url = base_url.rstrip("/")
        self._scheme = parsed.scheme
        self._host = parsed.hostname
        self._port = parsed.port or (443 if parsed.scheme == "https" else 80)
        self._prefix = parsed.path.rstrip("/")
        self._token = token
        self._timeout = timeout
        self._stream_timeout = stream_timeout
        self._ssl_context = ssl_context

    def _connect(self, timeout: float) -> http.client.HTTPConnection:
        if self._scheme == "https":
            return http.client.HTTPSConnection(
                self._host,
                self._port,
                timeout=timeout,
                context=self._ssl_context,
            )
        return http.client.HTTPConnection(self._host, self._port, timeout=timeout)

    def _headers(self, extra: dict[str, str] | None = None) -> dict[str, str]:
        h: dict[str, str] = {"Accept": "application/json"}
        if self._token:
            h["Authorization"] = f"Bearer {self._token}"
        if extra:
            h.update(extra)
        return h

    def request_json(
        self,
        method: str,
        path: str,
        body: dict[str, Any] | None = None,
    ) -> dict[str, Any]:
        full_path = f"{self._prefix}{path}"
        headers = self._headers()
        payload: bytes | None = None
        if body is not None:
            payload = json.dumps(body).encode("utf-8")
            headers["Content-Type"] = "application/json"
        conn = self._connect(self._timeout)
        try:
            conn.request(method, full_path, body=payload, headers=headers)
            resp = conn.getresponse()
            raw = resp.read()
            if resp.status >= 400:
                _raise_for_status(resp.status, raw, path)
            if not raw:
                return {}
            data = json.loads(raw.decode("utf-8"))
            return data if isinstance(data, dict) else {"data": data}
        except JigError:
            raise
        except Exception as exc:
            raise JigError(f"HTTP {method} {path} failed: {exc}") from exc
        finally:
            conn.close()

    def health(self) -> dict[str, Any]:
        return self.request_json("GET", "/api/health")

    def models(self) -> dict[str, Any]:
        return self.request_json("GET", "/api/models")

    def list_sessions(self, query: str | None = None) -> list[SessionInfo]:
        path = "/api/sessions"
        if query:
            path += "?q=" + quote(query, safe="")
        res = self.request_json("GET", path)
        return [SessionInfo.from_dict(s) for s in res.get("sessions", [])]

    def create_session(self, options: SessionOptions | None = None) -> SessionInfo:
        payload = options.to_payload() if options else {}
        return SessionInfo.from_dict(self.request_json("POST", "/api/sessions", payload))

    def get_session(self, session_id: str) -> SessionInfo:
        return SessionInfo.from_dict(self.request_json("GET", f"/api/sessions/{session_id}"))

    def delete_session(self, session_id: str) -> None:
        self.request_json("DELETE", f"/api/sessions/{session_id}")

    def rename_session(self, session_id: str, title: str) -> str:
        res = self.request_json("POST", f"/api/sessions/{session_id}/title", {"title": title})
        return str(res.get("title", title))

    def submit_prompt(
        self,
        session_id: str,
        text: str,
        *,
        images: Sequence[ImageAttachment] = (),
    ) -> dict[str, Any]:
        """POSTs a prompt and returns the raw response (including ``queued`` when steered)."""
        body: dict[str, Any] = {"text": text}
        if images:
            body["images"] = [im.to_dict() for im in images]
        return self.request_json("POST", f"/api/sessions/{session_id}/prompt", body)

    def start_prompt(self, session_id: str, text: str, *, images: Sequence[ImageAttachment] = ()) -> int:
        res = self.submit_prompt(session_id, text, images=images)
        return int(res.get("after_seq", 0))

    def export_markdown(self, session_id: str) -> str:
        full_path = f"{self._prefix}/api/sessions/{session_id}/export"
        headers = self._headers({"Accept": "text/markdown"})
        conn = self._connect(self._timeout)
        try:
            conn.request("GET", full_path, headers=headers)
            resp = conn.getresponse()
            raw = resp.read()
            if resp.status >= 400:
                _raise_for_status(resp.status, raw, f"/api/sessions/{session_id}/export")
            return raw.decode("utf-8", errors="replace")
        except JigError:
            raise
        except Exception as exc:
            raise JigError(f"HTTP GET export failed: {exc}") from exc
        finally:
            conn.close()

    def cancel(self, session_id: str) -> None:
        self.request_json("POST", f"/api/sessions/{session_id}/cancel", {})

    def set_mode(self, session_id: str, mode: PermissionMode) -> str:
        res = self.request_json("POST", f"/api/sessions/{session_id}/mode", {"mode": mode})
        return str(res.get("mode", mode))

    def set_model(self, session_id: str, model: str) -> str:
        res = self.request_json("POST", f"/api/sessions/{session_id}/model", {"model": model})
        return str(res.get("model", model))

    def set_thinking(self, session_id: str, effort: str) -> str:
        res = self.request_json("POST", f"/api/sessions/{session_id}/thinking", {"effort": effort})
        return str(res.get("effort", effort))

    def compact(self, session_id: str) -> dict[str, Any]:
        return self.request_json("POST", f"/api/sessions/{session_id}/compact", {})

    def rewind(self, session_id: str, index: int, *, dry_run: bool = False) -> dict[str, Any]:
        payload: dict[str, Any] = {"index": index}
        if dry_run:
            payload["dry_run"] = True
        return self.request_json("POST", f"/api/sessions/{session_id}/rewind", payload)

    def fork(self, session_id: str) -> SessionInfo:
        return SessionInfo.from_dict(self.request_json("POST", f"/api/sessions/{session_id}/fork", {}))

    def iter_events(
        self,
        session_id: str,
        *,
        after: int = 0,
        stop_on_agent_end: bool = True,
    ) -> Iterator[AgentEvent]:
        """Streams SSE events from `/api/sessions/:id/events`."""
        full_path = f"{self._prefix}/api/sessions/{session_id}/events?after={after}"
        headers = self._headers({"Accept": "text/event-stream", "Last-Event-ID": str(after)})
        conn = self._connect(self._stream_timeout)
        try:
            conn.request("GET", full_path, headers=headers)
            resp = conn.getresponse()
            if resp.status >= 400:
                _raise_for_status(resp.status, resp.read(), f"/api/sessions/{session_id}/events")

            seq: int | None = None
            data_lines: list[str] = []
            while True:
                raw_line = resp.readline()
                if not raw_line:
                    break
                line = raw_line.decode("utf-8", errors="replace").rstrip("\r\n")
                if not line:
                    if data_lines:
                        raw_json = "\n".join(data_lines)
                        data_lines.clear()
                        try:
                            payload = json.loads(raw_json)
                        except ValueError:
                            seq = None
                            continue
                        ev = parse_event(payload, seq=seq)
                        seq = None
                        yield ev
                        if stop_on_agent_end and isinstance(ev, AgentEnd):
                            break
                    continue
                if line.startswith(":"):
                    continue
                if line.startswith("id:"):
                    try:
                        seq = int(line[3:].strip())
                    except ValueError:
                        seq = None
                elif line.startswith("data:"):
                    data_lines.append(line[5:].lstrip())
        except JigError:
            raise
        except Exception as exc:
            raise JigError(f"SSE stream for session {session_id} failed: {exc}") from exc
        finally:
            conn.close()


class HttpSession:
    """Synchronous handle to a session on a remote `jig serve`."""

    def __init__(self, transport: HttpTransport, info: SessionInfo) -> None:
        self._transport = transport
        self.info = info

    @property
    def id(self) -> str:
        return self.info.id

    def refresh(self) -> SessionInfo:
        self.info = self._transport.get_session(self.id)
        return self.info

    def start_prompt(self, prompt: str, *, images: Sequence[ImageAttachment] = ()) -> int:
        """Starts a turn without subscribing to events; returns the event cursor."""
        return self._transport.start_prompt(self.id, prompt, images=images)

    def steer(self, prompt: str, *, images: Sequence[ImageAttachment] = ()) -> dict[str, Any]:
        """Submits a follow-up prompt while a turn runs (queued response carries ``queued: true``)."""
        res = self._transport.submit_prompt(self.id, prompt, images=images)
        if res.get("queued"):
            self.info.queued = True
        return res

    def stream(
        self,
        prompt: str,
        *,
        images: Sequence[ImageAttachment] = (),
    ) -> Iterator[AgentEvent]:
        after_seq = self._transport.start_prompt(self.id, prompt, images=images)
        yield from self._transport.iter_events(
            self.id,
            after=after_seq,
            stop_on_agent_end=True,
        )

    def run(
        self,
        prompt: str,
        *,
        images: Sequence[ImageAttachment] = (),
    ) -> RunResult:
        res = RunResult()
        text_parts: list[str] = []
        think_parts: list[str] = []
        for ev in self.stream(prompt, images=images):
            res.events.append(ev)
            if isinstance(ev, TextDelta):
                text_parts.append(ev.text)
            elif isinstance(ev, ThinkingDelta):
                think_parts.append(ev.text)
            elif isinstance(ev, AgentEnd):
                res.final_text = ev.final_text or "".join(text_parts)
                res.thinking = "".join(think_parts)
                res.stop_reason = ev.stop_reason
                res.error = ev.error
                res.steps = ev.steps
                res.tokens_in = ev.tokens_in
                res.tokens_out = ev.tokens_out
                res.cost_usd = ev.cost_usd
        if not res.final_text and text_parts:
            res.final_text = "".join(text_parts)
        if not res.thinking and think_parts:
            res.thinking = "".join(think_parts)
        return res

    def cancel(self) -> None:
        self._transport.cancel(self.id)

    def export(self) -> str:
        """Returns the session transcript as Markdown."""
        return self._transport.export_markdown(self.id)

    def rename(self, title: str) -> str:
        """Renames the session and updates ``self.info.title``."""
        t = self._transport.rename_session(self.id, title)
        self.info.title = t
        return t

    def set_mode(self, mode: PermissionMode) -> str:
        m = self._transport.set_mode(self.id, mode)
        self.info.mode = m
        return m

    def set_model(self, model: str) -> str:
        m = self._transport.set_model(self.id, model)
        self.info.model = m
        return m

    def set_thinking(self, effort: str) -> str:
        e = self._transport.set_thinking(self.id, effort)
        self.info.effort = e
        return e

    def compact(self) -> dict[str, Any]:
        return self._transport.compact(self.id)

    def rewind(self, index: int, *, dry_run: bool = False) -> dict[str, Any]:
        return self._transport.rewind(self.id, index, dry_run=dry_run)

    def fork(self) -> HttpSession:
        return HttpSession(self._transport, self._transport.fork(self.id))

    def delete(self) -> None:
        self._transport.delete_session(self.id)


class AsyncHttpSession:
    """Asyncio handle to a session on a remote `jig serve` (ideal for FastAPI/Web backends)."""

    def __init__(self, transport: HttpTransport, info: SessionInfo) -> None:
        self._transport = transport
        self.info = info

    @property
    def id(self) -> str:
        return self.info.id

    async def refresh(self) -> SessionInfo:
        self.info = await asyncio.to_thread(self._transport.get_session, self.id)
        return self.info

    async def start_prompt(self, prompt: str, *, images: Sequence[ImageAttachment] = ()) -> int:
        return await asyncio.to_thread(self._transport.start_prompt, self.id, prompt, images=images)

    async def steer(self, prompt: str, *, images: Sequence[ImageAttachment] = ()) -> dict[str, Any]:
        res = await asyncio.to_thread(self._transport.submit_prompt, self.id, prompt, images=images)
        if res.get("queued"):
            self.info.queued = True
        return res

    async def stream(
        self,
        prompt: str,
        *,
        images: Sequence[ImageAttachment] = (),
    ) -> AsyncIterator[AgentEvent]:
        after_seq = await asyncio.to_thread(self._transport.start_prompt, self.id, prompt, images=images)
        async for ev in self.subscribe(after=after_seq, stop_on_agent_end=True):
            yield ev

    async def subscribe(
        self,
        *,
        after: int = 0,
        stop_on_agent_end: bool = True,
    ) -> AsyncIterator[AgentEvent]:
        """Subscribes to the session's SSE stream without blocking the asyncio loop."""
        loop = asyncio.get_running_loop()
        queue: asyncio.Queue[AgentEvent | BaseException | None] = asyncio.Queue()
        stop_flag = threading.Event()

        def reader() -> None:
            try:
                for ev in self._transport.iter_events(
                    self.id,
                    after=after,
                    stop_on_agent_end=stop_on_agent_end,
                ):
                    if stop_flag.is_set():
                        break
                    loop.call_soon_threadsafe(queue.put_nowait, ev)
            except BaseException as exc:  # noqa: BLE001
                loop.call_soon_threadsafe(queue.put_nowait, exc)
            finally:
                loop.call_soon_threadsafe(queue.put_nowait, None)

        thread = threading.Thread(target=reader, daemon=True)
        thread.start()
        try:
            while True:
                item = await queue.get()
                if item is None:
                    break
                if isinstance(item, BaseException):
                    raise item
                yield item
                if stop_on_agent_end and isinstance(item, AgentEnd):
                    break
        finally:
            stop_flag.set()

    async def run(
        self,
        prompt: str,
        *,
        images: Sequence[ImageAttachment] = (),
    ) -> RunResult:
        res = RunResult()
        text_parts: list[str] = []
        think_parts: list[str] = []
        async for ev in self.stream(prompt, images=images):
            res.events.append(ev)
            if isinstance(ev, TextDelta):
                text_parts.append(ev.text)
            elif isinstance(ev, ThinkingDelta):
                think_parts.append(ev.text)
            elif isinstance(ev, AgentEnd):
                res.final_text = ev.final_text or "".join(text_parts)
                res.thinking = "".join(think_parts)
                res.stop_reason = ev.stop_reason
                res.error = ev.error
                res.steps = ev.steps
                res.tokens_in = ev.tokens_in
                res.tokens_out = ev.tokens_out
                res.cost_usd = ev.cost_usd
        if not res.final_text and text_parts:
            res.final_text = "".join(text_parts)
        if not res.thinking and think_parts:
            res.thinking = "".join(think_parts)
        return res

    async def cancel(self) -> None:
        await asyncio.to_thread(self._transport.cancel, self.id)

    async def export(self) -> str:
        return await asyncio.to_thread(self._transport.export_markdown, self.id)

    async def rename(self, title: str) -> str:
        t = await asyncio.to_thread(self._transport.rename_session, self.id, title)
        self.info.title = t
        return t

    async def set_mode(self, mode: PermissionMode) -> str:
        m = await asyncio.to_thread(self._transport.set_mode, self.id, mode)
        self.info.mode = m
        return m

    async def set_model(self, model: str) -> str:
        m = await asyncio.to_thread(self._transport.set_model, self.id, model)
        self.info.model = m
        return m

    async def set_thinking(self, effort: str) -> str:
        e = await asyncio.to_thread(self._transport.set_thinking, self.id, effort)
        self.info.effort = e
        return e

    async def compact(self) -> dict[str, Any]:
        return await asyncio.to_thread(self._transport.compact, self.id)

    async def rewind(self, index: int) -> dict[str, Any]:
        return await asyncio.to_thread(self._transport.rewind, self.id, index)

    async def fork(self) -> AsyncHttpSession:
        forked = await asyncio.to_thread(self._transport.fork, self.id)
        return AsyncHttpSession(self._transport, forked)

    async def delete(self) -> None:
        await asyncio.to_thread(self._transport.delete_session, self.id)
