"""High-level sync and async clients for jig (remote HTTP/SSE and stdio RPC)."""

from __future__ import annotations

import asyncio
import ssl
from typing import Any, AsyncIterator, Iterator

from .http_transport import AsyncHttpSession, HttpSession, HttpTransport
from .rpc_transport import AsyncRpcSession, RpcSession
from .types import (
    AgentEvent,
    AsyncPermissionCallback,
    PermissionCallback,
    RunResult,
    SessionInfo,
    SessionOptions,
    SpawnOptions,
)


class JigClient:
    """Synchronous client for a remote `jig serve` instance.

    For local or container-isolated subprocess usage (Claude Agent SDK style),
    use `JigClient.spawn(...)`, which returns a context-managed `RpcSession`.
    """

    def __init__(
        self,
        base_url: str,
        *,
        token: str | None = None,
        timeout: float = 30.0,
        stream_timeout: float = 300.0,
        ssl_context: ssl.SSLContext | None = None,
    ) -> None:
        self._transport = HttpTransport(
            base_url,
            token=token,
            timeout=timeout,
            stream_timeout=stream_timeout,
            ssl_context=ssl_context,
        )

    @classmethod
    def connect(
        cls,
        base_url: str,
        *,
        token: str | None = None,
        timeout: float = 30.0,
        stream_timeout: float = 300.0,
        ssl_context: ssl.SSLContext | None = None,
    ) -> JigClient:
        return cls(
            base_url,
            token=token,
            timeout=timeout,
            stream_timeout=stream_timeout,
            ssl_context=ssl_context,
        )

    @staticmethod
    def spawn(options: SpawnOptions | None = None, *, timeout: float = 30.0, **kwargs: Any) -> RpcSession:
        """Spawns a `jig --mode rpc` subprocess and returns an `RpcSession`."""
        opts = options or SpawnOptions(**kwargs)
        return RpcSession(opts, timeout=timeout)

    def health(self) -> dict[str, Any]:
        return self._transport.health()

    def models(self) -> dict[str, Any]:
        return self._transport.models()

    def list_sessions(self) -> list[SessionInfo]:
        return self._transport.list_sessions()

    def create_session(self, options: SessionOptions | None = None) -> HttpSession:
        info = self._transport.create_session(options)
        return HttpSession(self._transport, info)

    def get_session(self, session_id: str) -> HttpSession:
        info = self._transport.get_session(session_id)
        return HttpSession(self._transport, info)

    def delete_session(self, session_id: str) -> None:
        self._transport.delete_session(session_id)

    def __enter__(self) -> JigClient:
        return self

    def __exit__(self, *_: Any) -> None:
        return None


class AsyncJigClient:
    """Asyncio client for a remote `jig serve` instance (FastAPI / Starlette / Web backends).

    For local or container-isolated subprocess usage, use `AsyncJigClient.spawn(...)`.
    """

    def __init__(
        self,
        base_url: str,
        *,
        token: str | None = None,
        timeout: float = 30.0,
        stream_timeout: float = 300.0,
        ssl_context: ssl.SSLContext | None = None,
    ) -> None:
        self._transport = HttpTransport(
            base_url,
            token=token,
            timeout=timeout,
            stream_timeout=stream_timeout,
            ssl_context=ssl_context,
        )

    @classmethod
    def connect(
        cls,
        base_url: str,
        *,
        token: str | None = None,
        timeout: float = 30.0,
        stream_timeout: float = 300.0,
        ssl_context: ssl.SSLContext | None = None,
    ) -> AsyncJigClient:
        return cls(
            base_url,
            token=token,
            timeout=timeout,
            stream_timeout=stream_timeout,
            ssl_context=ssl_context,
        )

    @staticmethod
    def spawn(options: SpawnOptions | None = None, *, timeout: float = 30.0, **kwargs: Any) -> AsyncRpcSession:
        """Spawns an async `jig --mode rpc` subprocess and returns an `AsyncRpcSession`."""
        opts = options or SpawnOptions(**kwargs)
        return AsyncRpcSession(opts, timeout=timeout)

    async def health(self) -> dict[str, Any]:
        return await asyncio.to_thread(self._transport.health)

    async def models(self) -> dict[str, Any]:
        return await asyncio.to_thread(self._transport.models)

    async def list_sessions(self) -> list[SessionInfo]:
        return await asyncio.to_thread(self._transport.list_sessions)

    async def create_session(self, options: SessionOptions | None = None) -> AsyncHttpSession:
        info = await asyncio.to_thread(self._transport.create_session, options)
        return AsyncHttpSession(self._transport, info)

    async def get_session(self, session_id: str) -> AsyncHttpSession:
        info = await asyncio.to_thread(self._transport.get_session, session_id)
        return AsyncHttpSession(self._transport, info)

    async def delete_session(self, session_id: str) -> None:
        await asyncio.to_thread(self._transport.delete_session, session_id)

    async def __aenter__(self) -> AsyncJigClient:
        return self

    async def __aexit__(self, *_: Any) -> None:
        return None


def query(
    prompt: str,
    *,
    base_url: str | None = None,
    token: str | None = None,
    session_options: SessionOptions | None = None,
    spawn_options: SpawnOptions | None = None,
    on_permission: PermissionCallback | None = None,
) -> Iterator[AgentEvent]:
    """One-shot streaming helper supporting either remote `base_url` or local RPC spawn."""
    if base_url is not None:
        client = JigClient.connect(base_url, token=token)
        session = client.create_session(session_options)
        try:
            yield from session.stream(prompt, on_permission=on_permission)
        finally:
            session.delete()
        return
    with JigClient.spawn(spawn_options) as rpc:
        yield from rpc.stream(prompt, on_permission=on_permission)


async def async_query(
    prompt: str,
    *,
    base_url: str | None = None,
    token: str | None = None,
    session_options: SessionOptions | None = None,
    spawn_options: SpawnOptions | None = None,
    on_permission: AsyncPermissionCallback | None = None,
) -> AsyncIterator[AgentEvent]:
    """Async one-shot streaming helper (remote `jig serve` or local `jig --mode rpc`)."""
    if base_url is not None:
        async with AsyncJigClient.connect(base_url, token=token) as client:
            session = await client.create_session(session_options)
            try:
                async for ev in session.stream(prompt, on_permission=on_permission):
                    yield ev
            finally:
                await session.delete()
        return
    async with AsyncJigClient.spawn(spawn_options) as rpc:
        async for ev in rpc.stream(prompt, on_permission=on_permission):
            yield ev


def run_once(
    prompt: str,
    *,
    base_url: str | None = None,
    token: str | None = None,
    session_options: SessionOptions | None = None,
    spawn_options: SpawnOptions | None = None,
    on_permission: PermissionCallback | None = None,
) -> RunResult:
    """Runs a single prompt to completion and returns the aggregated `RunResult`."""
    if base_url is not None:
        client = JigClient.connect(base_url, token=token)
        session = client.create_session(session_options)
        try:
            return session.run(prompt, on_permission=on_permission)
        finally:
            session.delete()
    with JigClient.spawn(spawn_options) as rpc:
        return rpc.run(prompt, on_permission=on_permission)
