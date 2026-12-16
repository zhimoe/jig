"""In-process FFI client over the libjig C ABI shared library (ctypes, stdlib only).

Build the shared library first with `zig build lib` (or `-Doptimize=ReleaseSafe
--prefix zig-out-safe`). This avoids a subprocess/HTTP hop when Python and jig
run in the same process; the wire transports (`HttpTransport`, `RpcSession`)
remain the default for isolation and remote use.

Example::

    from jig_sdk import FfiClient

    with FfiClient({"cwd": ".", "provider": "deepseek", "model": "deepseek-flash",
                    "api_key": "...", "mode": "auto"}) as client:
        result = client.run("Summarize this repo", on_permission=lambda req: True)
        print(result.final_text)
"""

from __future__ import annotations

import ctypes
import json
import queue
import sys
import threading
from pathlib import Path
from typing import Any, Callable, Iterator, Sequence

from .errors import JigError
from .types import (
    AgentEnd,
    AgentEvent,
    ImageAttachment,
    PermissionCallback,
    PermissionRequest,
    RunResult,
    StatusEvent,
    TextDelta,
    ThinkingDelta,
    ToolEnd,
    ToolStart,
    TurnEnd,
)


def _library_filename() -> str:
    if sys.platform == "darwin":
        return "libjig.dylib"
    if sys.platform == "win32":
        return "jig.dll"
    return "libjig.so"


def find_library(path: str | None = None) -> Path:
    """Locate libjig using an explicit path, JIG_LIB, or standard build dirs."""
    if path:
        p = Path(path)
        if not p.is_file():
            raise JigError(f"libjig not found at {p}")
        return p
    import os

    env = os.environ.get("JIG_LIB")
    candidates: list[Path] = []
    if env:
        candidates.append(Path(env))
    name = _library_filename()
    pkg_dir = Path(__file__).resolve().parent
    candidates.extend([
        pkg_dir / name,
        pkg_dir / "lib" / name,
        Path.cwd() / "zig-out" / "lib" / name,
        Path.cwd() / "zig-out-safe" / "lib" / name,
        pkg_dir.parents[3] / "zig-out" / "lib" / name,
        pkg_dir.parents[3] / "zig-out-safe" / "lib" / name,
    ])
    for candidate in candidates:
        if candidate.is_file():
            return candidate
    raise JigError(
        "libjig shared library not found; build it with `zig build lib` "
        "or set JIG_LIB to the library path"
    )


class _CEvent(ctypes.Structure):
    _fields_ = [
        ("kind", ctypes.c_int),
        ("is_error", ctypes.c_int),
        ("session_id", ctypes.c_char_p),
        ("tool_id", ctypes.c_char_p),
        ("tool_name", ctypes.c_char_p),
        ("text", ctypes.c_char_p),
        ("input_json", ctypes.c_char_p),
        ("stop_reason", ctypes.c_char_p),
        ("error", ctypes.c_char_p),
        ("final_text", ctypes.c_char_p),
        ("tokens_in", ctypes.c_longlong),
        ("tokens_out", ctypes.c_longlong),
        ("cache_read", ctypes.c_longlong),
        ("cost_usd", ctypes.c_double),
        ("steps", ctypes.c_int),
    ]


_EVENT_KIND_TEXT = 0
_EVENT_KIND_THINKING = 1
_EVENT_KIND_TOOL_START = 2
_EVENT_KIND_TOOL_END = 3
_EVENT_KIND_TURN_END = 4
_EVENT_KIND_AGENT_END = 5
_EVENT_KIND_STATUS = 6

_EVENT_CB = ctypes.CFUNCTYPE(None, ctypes.c_void_p, ctypes.POINTER(_CEvent))
_PERMISSION_CB = ctypes.CFUNCTYPE(ctypes.c_int, ctypes.c_void_p, ctypes.c_char_p, ctypes.c_char_p)


def _s(value: bytes | None) -> str:
    return value.decode("utf-8", errors="replace") if value else ""


def _event_from_c(ev: _CEvent) -> AgentEvent:
    kind = ev.kind
    if kind == _EVENT_KIND_TEXT:
        return TextDelta(text=_s(ev.text))
    if kind == _EVENT_KIND_THINKING:
        return ThinkingDelta(text=_s(ev.text))
    if kind == _EVENT_KIND_TOOL_START:
        raw = _s(ev.input_json) or "{}"
        try:
            parsed = json.loads(raw)
        except ValueError:
            parsed = {}
        return ToolStart(
            tool_call_id=_s(ev.tool_id),
            tool_name=_s(ev.tool_name),
            input=parsed if isinstance(parsed, dict) else {},
        )
    if kind == _EVENT_KIND_TOOL_END:
        return ToolEnd(
            tool_call_id=_s(ev.tool_id),
            tool_name=_s(ev.tool_name),
            content=_s(ev.text),
            is_error=bool(ev.is_error),
        )
    if kind == _EVENT_KIND_TURN_END:
        return TurnEnd(
            stop_reason=_s(ev.stop_reason),
            tokens_in=int(ev.tokens_in),
            tokens_out=int(ev.tokens_out),
            cache_read=int(ev.cache_read),
            cost_usd=float(ev.cost_usd),
        )
    if kind == _EVENT_KIND_AGENT_END:
        err = _s(ev.error)
        return AgentEnd(
            stop_reason=_s(ev.stop_reason),
            error=err or None,
            final_text=_s(ev.final_text),
            steps=int(ev.steps),
            tokens_in=int(ev.tokens_in),
            tokens_out=int(ev.tokens_out),
            cost_usd=float(ev.cost_usd),
        )
    if kind == _EVENT_KIND_STATUS:
        return StatusEvent(message=_s(ev.text))
    return StatusEvent(message=_s(ev.text))


class FfiClient:
    """In-process client backed by `libjig` (see include/jig.h).

    A handle runs one prompt at a time; `cancel()` may be called from another
    thread to interrupt an active turn. Permission callbacks run synchronously
    on the prompt thread.
    """

    def __init__(
        self,
        options: dict[str, Any] | None = None,
        *,
        options_json: str | None = None,
        library_path: str | None = None,
        on_permission: PermissionCallback | None = None,
    ) -> None:
        self._lib = ctypes.CDLL(str(find_library(library_path)))
        self._configure_lib()
        self._handle: int | None = None
        self._closed = False
        self._permission = on_permission
        self._active_permission: PermissionCallback | None = on_permission
        self._permission_trampoline = _PERMISSION_CB(self._handle_permission)

        payload = options_json if options_json is not None else json.dumps(options or {})
        raw = payload.encode("utf-8")
        err = ctypes.c_void_p()
        handle = self._lib.jig_open(raw, ctypes.byref(err))
        if not handle:
            msg = "failed to open libjig client"
            if err.value:
                msg = _s(ctypes.string_at(err.value))
                self._lib.jig_free(err.value)
            raise JigError(msg)
        self._handle = handle
        self._lib.jig_set_approval(handle, ctypes.cast(self._permission_trampoline, ctypes.c_void_p), None)

    def _configure_lib(self) -> None:
        lib = self._lib
        lib.jig_version.restype = ctypes.c_char_p
        lib.jig_open.argtypes = [ctypes.c_char_p, ctypes.POINTER(ctypes.c_void_p)]
        lib.jig_open.restype = ctypes.c_void_p
        lib.jig_close.argtypes = [ctypes.c_void_p]
        lib.jig_close.restype = None
        lib.jig_free.argtypes = [ctypes.c_void_p]
        lib.jig_free.restype = None
        lib.jig_set_approval.argtypes = [ctypes.c_void_p, ctypes.c_void_p, ctypes.c_void_p]
        lib.jig_set_approval.restype = None
        lib.jig_prompt.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_void_p, ctypes.c_void_p]
        lib.jig_prompt.restype = ctypes.c_void_p
        lib.jig_prompt_with_images.argtypes = [
            ctypes.c_void_p,
            ctypes.c_char_p,
            ctypes.c_char_p,
            ctypes.c_void_p,
            ctypes.c_void_p,
        ]
        lib.jig_prompt_with_images.restype = ctypes.c_void_p
        lib.jig_cancel.argtypes = [ctypes.c_void_p]
        lib.jig_cancel.restype = None
        lib.jig_status.argtypes = [ctypes.c_void_p]
        lib.jig_status.restype = ctypes.c_void_p
        lib.jig_set_mode.argtypes = [ctypes.c_void_p, ctypes.c_char_p]
        lib.jig_set_mode.restype = ctypes.c_int
        lib.jig_compact.argtypes = [ctypes.c_void_p]
        lib.jig_compact.restype = ctypes.c_void_p
        lib.jig_rewind.argtypes = [ctypes.c_void_p, ctypes.c_size_t, ctypes.c_int]
        lib.jig_rewind.restype = ctypes.c_void_p
        lib.jig_session_id.argtypes = [ctypes.c_void_p]
        lib.jig_session_id.restype = ctypes.c_void_p

    def _require_open(self) -> int:
        if self._closed or self._handle is None:
            raise JigError("FfiClient is closed")
        return self._handle

    def _take_string(self, ptr: int | None) -> str | None:
        if not ptr:
            return None
        try:
            return _s(ctypes.string_at(ptr))
        finally:
            self._lib.jig_free(ptr)

    def _handle_permission(self, _user: int, tool: bytes | None, input_json: bytes | None) -> int:
        callback = self._active_permission
        if callback is None:
            return 0
        try:
            parsed = json.loads(_s(input_json) or "{}")
        except ValueError:
            parsed = {}
        request = PermissionRequest(
            id=0,
            tool=_s(tool),
            input=parsed if isinstance(parsed, dict) else {},
        )
        try:
            return 1 if callback(request) else 0
        except Exception:
            return 0

    @property
    def version(self) -> str:
        return _s(self._lib.jig_version())

    def set_permission_callback(self, callback: PermissionCallback | None) -> None:
        self._permission = callback
        self._active_permission = callback

    def prompt(
        self,
        text: str,
        *,
        images: Sequence[ImageAttachment] | None = None,
        on_event: Callable[[AgentEvent], None] | None = None,
        on_permission: PermissionCallback | None = None,
    ) -> dict[str, Any]:
        handle = self._require_open()
        previous = self._active_permission
        if on_permission is not None:
            self._active_permission = on_permission
        event_cb_ref = None
        cb_ptr = None
        if on_event is not None:
            def _on_event(_user: int, ev_ptr: Any) -> None:
                on_event(_event_from_c(ev_ptr.contents))

            event_cb_ref = _EVENT_CB(_on_event)
            cb_ptr = ctypes.cast(event_cb_ref, ctypes.c_void_p)
        try:
            if images:
                payload = json.dumps([img.to_dict() for img in images]).encode("utf-8")
                ptr = self._lib.jig_prompt_with_images(
                    handle, text.encode("utf-8"), payload, cb_ptr, None
                )
            else:
                ptr = self._lib.jig_prompt(handle, text.encode("utf-8"), cb_ptr, None)
        finally:
            self._active_permission = previous
            del event_cb_ref
        raw = self._take_string(ptr)
        if raw is None:
            raise JigError("prompt failed (out of memory or invalid images)")
        try:
            result = json.loads(raw)
        except ValueError as exc:
            raise JigError(f"invalid prompt result: {exc}") from exc
        return result if isinstance(result, dict) else {"result": result}

    def run(
        self,
        text: str,
        *,
        images: Sequence[ImageAttachment] | None = None,
        on_event: Callable[[AgentEvent], None] | None = None,
        on_permission: PermissionCallback | None = None,
    ) -> RunResult:
        events: list[AgentEvent] = []

        def collect(ev: AgentEvent) -> None:
            events.append(ev)
            if on_event is not None:
                on_event(ev)

        data = self.prompt(text, images=images, on_event=collect, on_permission=on_permission)
        thinking = "".join(ev.text for ev in events if isinstance(ev, ThinkingDelta))
        error = data.get("error")
        return RunResult(
            final_text=str(data.get("final_text", "")),
            thinking=thinking,
            stop_reason=str(data.get("stop_reason", "")),
            error=str(error) if error else None,
            steps=int(data.get("steps", 0)),
            tokens_in=int(data.get("tokens_in", 0)),
            tokens_out=int(data.get("tokens_out", 0)),
            cost_usd=float(data.get("cost_usd", 0.0)),
            events=events,
        )

    def stream(
        self,
        text: str,
        *,
        images: Sequence[ImageAttachment] | None = None,
        on_permission: PermissionCallback | None = None,
    ) -> Iterator[AgentEvent]:
        q: queue.Queue[AgentEvent | None] = queue.Queue()
        error_box: list[BaseException] = []

        def worker() -> None:
            try:
                self.prompt(
                    text,
                    images=images,
                    on_event=q.put,
                    on_permission=on_permission,
                )
            except BaseException as exc:  # noqa: BLE001 - re-raised on caller thread
                error_box.append(exc)
            finally:
                q.put(None)

        thread = threading.Thread(target=worker, daemon=True)
        thread.start()
        while True:
            item = q.get()
            if item is None:
                break
            yield item
        thread.join()
        if error_box:
            raise error_box[0]

    def cancel(self) -> None:
        handle = self._handle
        if handle and not self._closed:
            self._lib.jig_cancel(handle)

    def status(self) -> dict[str, Any]:
        raw = self._take_string(self._lib.jig_status(self._require_open()))
        if raw is None:
            raise JigError("status failed")
        return json.loads(raw)

    def set_mode(self, mode: str) -> bool:
        return self._lib.jig_set_mode(self._require_open(), mode.encode("utf-8")) == 0

    def compact(self) -> dict[str, Any]:
        raw = self._take_string(self._lib.jig_compact(self._require_open()))
        if raw is None:
            raise JigError("compact failed")
        return json.loads(raw)

    def rewind(self, keep_len: int, *, dry_run: bool = False) -> dict[str, Any]:
        raw = self._take_string(self._lib.jig_rewind(self._require_open(), keep_len, 1 if dry_run else 0))
        if raw is None:
            raise JigError("rewind failed")
        return json.loads(raw)

    def session_id(self) -> str:
        return self._take_string(self._lib.jig_session_id(self._require_open())) or ""

    def close(self) -> None:
        if self._closed:
            return
        self._closed = True
        handle = self._handle
        self._handle = None
        if handle:
            self._lib.jig_close(handle)

    def __enter__(self) -> FfiClient:
        return self

    def __exit__(self, *_: Any) -> None:
        self.close()

    def __del__(self) -> None:
        try:
            self.close()
        except Exception:
            pass
