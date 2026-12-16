"""Bidirectional JSONL stdio RPC transport for `jig --mode rpc` (Claude Agent SDK style)."""

from __future__ import annotations

import asyncio
import inspect
import json
import os
import queue
import re
import subprocess
import threading
from typing import Any, AsyncIterator, Iterator, Sequence

from .errors import JigProcessError
from .types import (
    AgentEnd,
    AgentEvent,
    AsyncPermissionCallback,
    ImageAttachment,
    PermissionCallback,
    PermissionMode,
    PermissionRequest,
    RunResult,
    SpawnOptions,
    TextDelta,
    ThinkingDelta,
    parse_event,
)

_LEAK_RE = re.compile(r"memory address 0x[0-9a-fA-F]+ leaked:|memory leaked")


def _raise_if_leaked(stderr_text: str) -> None:
    """Surface allocator leak reports from Safety builds (Debug/ReleaseSafe)."""
    if not stderr_text:
        return
    match = _LEAK_RE.search(stderr_text)
    if match:
        snippet = stderr_text[max(0, match.start() - 80): match.end() + 240].strip()
        raise JigProcessError(f"jig subprocess reported a memory leak: {snippet}")


class RpcSession:
    """Synchronous bidirectional JSONL RPC session backed by a `jig --mode rpc` subprocess."""

    def __init__(self, options: SpawnOptions | None = None, *, timeout: float = 30.0) -> None:
        self._options = options or SpawnOptions()
        self._timeout = timeout
        self._next_id = 1
        self._write_lock = threading.Lock()
        self._pending: dict[int, queue.Queue[dict[str, Any]]] = {}
        self._events: queue.Queue[AgentEvent | BaseException | None] = queue.Queue()
        self._proc: subprocess.Popen[str] | None = None
        self._reader: threading.Thread | None = None
        self._closed = False
        self.server_info: dict[str, Any] = {}

    def start(self) -> RpcSession:
        if self._proc is not None:
            return self
        env = os.environ.copy()
        if self._options.env:
            env.update(self._options.env)
        argv = self._options.build_argv()
        try:
            self._proc = subprocess.Popen(
                argv,
                cwd=self._options.cwd,
                env=env,
                stdin=subprocess.PIPE,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
                bufsize=1,
            )
        except OSError as exc:
            raise JigProcessError(f"failed to start {argv[0]!r}: {exc}") from exc
        self._reader = threading.Thread(target=self._read_loop, daemon=True)
        self._reader.start()
        self.server_info = self.call("initialize", {})
        return self

    def _read_loop(self) -> None:
        assert self._proc is not None and self._proc.stdout is not None
        try:
            for raw in self._proc.stdout:
                line = raw.strip()
                if not line:
                    continue
                try:
                    msg = json.loads(line)
                except ValueError:
                    continue
                mtype = msg.get("type")
                if mtype == "event":
                    ev_data = msg.get("event")
                    if isinstance(ev_data, dict):
                        self._events.put(parse_event(ev_data))
                elif mtype in ("response", "ack"):
                    rid = msg.get("id")
                    if isinstance(rid, int) and rid in self._pending:
                        self._pending[rid].put(msg)
        except BaseException as exc:  # noqa: BLE001
            self._events.put(exc)
        finally:
            self._events.put(None)
            for q in list(self._pending.values()):
                q.put({"type": "response", "error": "rpc process exited"})

    def _send(self, payload: dict[str, Any]) -> None:
        if self._proc is None or self._proc.stdin is None or self._closed:
            raise JigProcessError("RPC session is not running")
        data = json.dumps(payload) + "\n"
        with self._write_lock:
            try:
                self._proc.stdin.write(data)
                self._proc.stdin.flush()
            except OSError as exc:
                raise JigProcessError(f"failed writing to jig rpc stdin: {exc}") from exc

    def _alloc_id(self) -> int:
        with self._write_lock:
            rid = self._next_id
            self._next_id += 1
            return rid

    def call(self, method: str, params: dict[str, Any] | None = None, *, timeout: float | None = None) -> dict[str, Any]:
        rid = self._alloc_id()
        waiter: queue.Queue[dict[str, Any]] = queue.Queue()
        self._pending[rid] = waiter
        try:
            self._send({"id": rid, "method": method, "params": params or {}})
            resp = waiter.get(timeout=timeout or self._timeout)
        except queue.Empty as exc:
            raise JigProcessError(f"RPC call {method!r} timed out") from exc
        finally:
            self._pending.pop(rid, None)
        if resp.get("error"):
            raise JigProcessError(f"RPC {method!r} error: {resp['error']}")
        result = resp.get("result")
        return result if isinstance(result, dict) else {"result": result}

    def stream(
        self,
        prompt: str,
        *,
        images: Sequence[ImageAttachment] = (),
        on_permission: PermissionCallback | None = None,
    ) -> Iterator[AgentEvent]:
        if self._proc is None:
            self.start()
        # Drain stale events before sending the new prompt.
        while not self._events.empty():
            try:
                self._events.get_nowait()
            except queue.Empty:
                break
        rid = self._alloc_id()
        waiter: queue.Queue[dict[str, Any]] = queue.Queue()
        self._pending[rid] = waiter
        try:
            params: dict[str, Any] = {"text": prompt}
            if images:
                params["images"] = [im.to_dict() for im in images]
            self._send({"id": rid, "method": "prompt", "params": params})
            while True:
                item = self._events.get()
                if item is None:
                    break
                if isinstance(item, BaseException):
                    raise item
                if isinstance(item, PermissionRequest) and on_permission is not None:
                    allow = bool(on_permission(item))
                    self.answer_permission(item.id, allow)
                yield item
                if isinstance(item, AgentEnd):
                    break
            try:
                resp = waiter.get(timeout=5.0)
                if resp.get("error"):
                    raise JigProcessError(f"RPC prompt error: {resp['error']}")
            except queue.Empty:
                pass
        finally:
            self._pending.pop(rid, None)

    def run(
        self,
        prompt: str,
        *,
        images: Sequence[ImageAttachment] = (),
        on_permission: PermissionCallback | None = None,
    ) -> RunResult:
        res = RunResult()
        text_parts: list[str] = []
        think_parts: list[str] = []
        for ev in self.stream(prompt, images=images, on_permission=on_permission):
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

    def answer_permission(self, perm_id: int, allow: bool) -> bool:
        res = self.call("permission", {"id": perm_id, "allow": bool(allow)})
        return bool(res.get("ok", False))

    def cancel(self) -> None:
        self.call("cancel", {})

    def set_mode(self, mode: PermissionMode) -> str:
        res = self.call("set_mode", {"mode": mode})
        return str(res.get("mode", mode))

    def status(self) -> dict[str, Any]:
        return self.call("status", {})

    def compact(self) -> dict[str, Any]:
        return self.call("compact", {})

    def new_session(self) -> dict[str, Any]:
        return self.call("new_session", {})

    def close(self) -> None:
        if self._closed:
            return
        self._closed = True
        proc = self._proc
        if proc is None:
            return
        try:
            if proc.stdin and not proc.stdin.closed:
                proc.stdin.write(json.dumps({"id": self._alloc_id(), "method": "shutdown", "params": {}}) + "\n")
                proc.stdin.flush()
                proc.stdin.close()
        except OSError:
            pass
        try:
            proc.wait(timeout=3.0)
        except subprocess.TimeoutExpired:
            proc.terminate()
            try:
                proc.wait(timeout=2.0)
            except subprocess.TimeoutExpired:
                proc.kill()
                try:
                    proc.wait(timeout=2.0)
                except subprocess.TimeoutExpired:
                    pass
        stderr_text = ""
        if proc.stderr is not None:
            try:
                stderr_text = proc.stderr.read()
            except (OSError, ValueError):
                stderr_text = ""
        for pipe in (proc.stdin, proc.stdout, proc.stderr):
            if pipe is not None and not pipe.closed:
                try:
                    pipe.close()
                except OSError:
                    pass
        self._proc = None
        _raise_if_leaked(stderr_text)

    def __enter__(self) -> RpcSession:
        return self.start()

    def __exit__(self, *_: Any) -> None:
        self.close()


class AsyncRpcSession:
    """Native asyncio bidirectional JSONL RPC session backed by `jig --mode rpc`."""

    def __init__(self, options: SpawnOptions | None = None, *, timeout: float = 30.0) -> None:
        self._options = options or SpawnOptions()
        self._timeout = timeout
        self._next_id = 1
        self._write_lock = asyncio.Lock()
        self._pending: dict[int, asyncio.Future[dict[str, Any]]] = {}
        self._events: asyncio.Queue[AgentEvent | BaseException | None] = asyncio.Queue()
        self._proc: asyncio.subprocess.Process | None = None
        self._reader_task: asyncio.Task[None] | None = None
        self._closed = False
        self.server_info: dict[str, Any] = {}

    async def start(self) -> AsyncRpcSession:
        if self._proc is not None:
            return self
        env = os.environ.copy()
        if self._options.env:
            env.update(self._options.env)
        argv = self._options.build_argv()
        try:
            self._proc = await asyncio.create_subprocess_exec(
                *argv,
                cwd=self._options.cwd,
                env=env,
                stdin=asyncio.subprocess.PIPE,
                stdout=asyncio.subprocess.PIPE,
                stderr=asyncio.subprocess.PIPE,
            )
        except OSError as exc:
            raise JigProcessError(f"failed to start {argv[0]!r}: {exc}") from exc
        self._reader_task = asyncio.create_task(self._read_loop())
        self.server_info = await self.call("initialize", {})
        return self

    async def _read_loop(self) -> None:
        assert self._proc is not None and self._proc.stdout is not None
        try:
            while True:
                raw = await self._proc.stdout.readline()
                if not raw:
                    break
                line = raw.decode("utf-8", errors="replace").strip()
                if not line:
                    continue
                try:
                    msg = json.loads(line)
                except ValueError:
                    continue
                mtype = msg.get("type")
                if mtype == "event":
                    ev_data = msg.get("event")
                    if isinstance(ev_data, dict):
                        await self._events.put(parse_event(ev_data))
                elif mtype in ("response", "ack"):
                    rid = msg.get("id")
                    fut = self._pending.get(rid) if isinstance(rid, int) else None
                    if fut is not None and not fut.done():
                        fut.set_result(msg)
        except BaseException as exc:  # noqa: BLE001
            await self._events.put(exc)
        finally:
            await self._events.put(None)
            for fut in list(self._pending.values()):
                if not fut.done():
                    fut.set_result({"type": "response", "error": "rpc process exited"})

    async def _send(self, payload: dict[str, Any]) -> None:
        if self._proc is None or self._proc.stdin is None or self._closed:
            raise JigProcessError("RPC session is not running")
        data = (json.dumps(payload) + "\n").encode("utf-8")
        async with self._write_lock:
            self._proc.stdin.write(data)
            await self._proc.stdin.drain()

    def _alloc_id(self) -> int:
        rid = self._next_id
        self._next_id += 1
        return rid

    async def call(
        self,
        method: str,
        params: dict[str, Any] | None = None,
        *,
        timeout: float | None = None,
    ) -> dict[str, Any]:
        rid = self._alloc_id()
        fut: asyncio.Future[dict[str, Any]] = asyncio.get_running_loop().create_future()
        self._pending[rid] = fut
        try:
            await self._send({"id": rid, "method": method, "params": params or {}})
            resp = await asyncio.wait_for(fut, timeout=timeout or self._timeout)
        except asyncio.TimeoutError as exc:
            raise JigProcessError(f"RPC call {method!r} timed out") from exc
        finally:
            self._pending.pop(rid, None)
        if resp.get("error"):
            raise JigProcessError(f"RPC {method!r} error: {resp['error']}")
        result = resp.get("result")
        return result if isinstance(result, dict) else {"result": result}

    async def stream(
        self,
        prompt: str,
        *,
        images: Sequence[ImageAttachment] = (),
        on_permission: AsyncPermissionCallback | None = None,
    ) -> AsyncIterator[AgentEvent]:
        if self._proc is None:
            await self.start()
        while not self._events.empty():
            try:
                self._events.get_nowait()
            except asyncio.QueueEmpty:
                break
        rid = self._alloc_id()
        fut: asyncio.Future[dict[str, Any]] = asyncio.get_running_loop().create_future()
        self._pending[rid] = fut
        try:
            params: dict[str, Any] = {"text": prompt}
            if images:
                params["images"] = [im.to_dict() for im in images]
            await self._send({"id": rid, "method": "prompt", "params": params})
            while True:
                item = await self._events.get()
                if item is None:
                    break
                if isinstance(item, BaseException):
                    raise item
                if isinstance(item, PermissionRequest) and on_permission is not None:
                    decision = on_permission(item)
                    allow = bool(await decision) if inspect.isawaitable(decision) else bool(decision)
                    await self.answer_permission(item.id, allow)
                yield item
                if isinstance(item, AgentEnd):
                    break
            try:
                resp = await asyncio.wait_for(fut, timeout=5.0)
                if resp.get("error"):
                    raise JigProcessError(f"RPC prompt error: {resp['error']}")
            except asyncio.TimeoutError:
                pass
        finally:
            self._pending.pop(rid, None)

    async def run(
        self,
        prompt: str,
        *,
        images: Sequence[ImageAttachment] = (),
        on_permission: AsyncPermissionCallback | None = None,
    ) -> RunResult:
        res = RunResult()
        text_parts: list[str] = []
        think_parts: list[str] = []
        async for ev in self.stream(prompt, images=images, on_permission=on_permission):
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

    async def answer_permission(self, perm_id: int, allow: bool) -> bool:
        res = await self.call("permission", {"id": perm_id, "allow": bool(allow)})
        return bool(res.get("ok", False))

    async def cancel(self) -> None:
        await self.call("cancel", {})

    async def set_mode(self, mode: PermissionMode) -> str:
        res = await self.call("set_mode", {"mode": mode})
        return str(res.get("mode", mode))

    async def status(self) -> dict[str, Any]:
        return await self.call("status", {})

    async def compact(self) -> dict[str, Any]:
        return await self.call("compact", {})

    async def new_session(self) -> dict[str, Any]:
        return await self.call("new_session", {})

    async def close(self) -> None:
        if self._closed:
            return
        self._closed = True
        proc = self._proc
        if proc is None:
            return
        try:
            if proc.stdin and not proc.stdin.is_closing():
                proc.stdin.write((json.dumps({"id": self._alloc_id(), "method": "shutdown", "params": {}}) + "\n").encode("utf-8"))
                await proc.stdin.drain()
                proc.stdin.close()
        except OSError:
            pass
        try:
            await asyncio.wait_for(proc.wait(), timeout=3.0)
        except asyncio.TimeoutError:
            proc.terminate()
            try:
                await asyncio.wait_for(proc.wait(), timeout=2.0)
            except asyncio.TimeoutError:
                proc.kill()
                try:
                    await asyncio.wait_for(proc.wait(), timeout=2.0)
                except asyncio.TimeoutError:
                    pass
        stderr_text = ""
        if proc.stderr is not None:
            try:
                raw_err = await asyncio.wait_for(proc.stderr.read(), timeout=2.0)
                stderr_text = raw_err.decode("utf-8", errors="replace")
            except Exception:
                stderr_text = ""
        if self._reader_task is not None:
            self._reader_task.cancel()
        self._proc = None
        _raise_if_leaked(stderr_text)

    async def __aenter__(self) -> AsyncRpcSession:
        return await self.start()

    async def __aexit__(self, *_: Any) -> None:
        await self.close()
