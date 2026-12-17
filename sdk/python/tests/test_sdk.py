"""Offline integration tests for jig_sdk against the real `jig` binary and a mock LLM."""

from __future__ import annotations

import asyncio
import json
import os
import secrets
import socket
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
SDK_DIR = ROOT / "sdk" / "python"
if str(SDK_DIR) not in sys.path:
    sys.path.insert(0, str(SDK_DIR))

from jig_sdk import (  # noqa: E402
    AgentEnd,
    AsyncJigClient,
    JigAuthError,
    JigClient,
    JigConflictError,
    JigForbiddenError,
    JigHttpError,
    JigProcessError,
    SessionOptions,
    SpawnOptions,
    TextDelta,
    ThinkingDelta,
    ToolEnd,
    ToolStart,
    async_query,
    run_once,
)

BIN = Path(os.environ.get("JIG_BIN", str(ROOT / "zig-out" / "bin" / "jig")))


def _content_text(content) -> str:
    if isinstance(content, str):
        return content
    if isinstance(content, list):
        return " ".join(str(b.get("text", "")) for b in content if isinstance(b, dict))
    return ""


class _MockLLM(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def _send_sse(self, events):
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Cache-Control", "no-cache")
        self.send_header("Connection", "close")
        self.end_headers()
        for ev in events:
            self.wfile.write(("data: " + json.dumps(ev) + "\n\n").encode())
            self.wfile.flush()
        self.wfile.write(b"data: [DONE]\n\n")
        self.wfile.flush()

    def do_POST(self):
        length = int(self.headers.get("Content-Length", "0"))
        body = json.loads(self.rfile.read(length) or b"{}")
        msgs = body.get("messages", [])
        last = msgs[-1] if msgs else {}
        sys_text = _content_text(msgs[0].get("content", "")) if msgs else ""
        text = _content_text(last.get("content", ""))
        usage = {"prompt_tokens": 90, "completion_tokens": 18}
        base = {"id": "cmpl-sdk", "object": "chat.completion.chunk", "model": body.get("model", "mock")}

        if last.get("role") == "tool":
            tool_out = _content_text(last.get("content", ""))
            reply = "DENIED_OK" if "denied" in tool_out.lower() else "WRITE_OK"
            self._send_sse([
                {**base, "choices": [{"index": 0, "delta": {"content": reply}, "finish_reason": None}]},
                {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]},
                {**base, "choices": [], "usage": usage},
            ])
            return

        if "sleep_task" in text:
            time.sleep(1.2)
            self._send_sse([
                {**base, "choices": [{"index": 0, "delta": {"content": "SLEPT"}, "finish_reason": None}]},
                {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]},
                {**base, "choices": [], "usage": usage},
            ])
            return

        if "write_task" in text:
            args = json.dumps({"path": "sdk_out.txt", "content": "from jig sdk\n"})
            self._send_sse([
                {**base, "choices": [{"index": 0, "delta": {"reasoning_content": "plan to write file"}, "finish_reason": None}]},
                {**base, "choices": [{"index": 0, "delta": {"tool_calls": [{"index": 0, "id": "call_sdk_1", "type": "function", "function": {"name": "write", "arguments": args}}]}, "finish_reason": None}]},
                {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "tool_calls"}]},
                {**base, "choices": [], "usage": usage},
            ])
            return

        if "escape_task" in text:
            args = json.dumps({"path": "../escape.txt", "content": "escaped\n"})
            self._send_sse([
                {**base, "choices": [{"index": 0, "delta": {"tool_calls": [{"index": 0, "id": "call_sdk_esc", "type": "function", "function": {"name": "write", "arguments": args}}]}, "finish_reason": None}]},
                {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "tool_calls"}]},
                {**base, "choices": [], "usage": usage},
            ])
            return

        if "sys_probe" in text:
            reply = "SYS_SEEN" if "WEB_TENANT_RULE_99" in sys_text else "SYS_MISSING"
            self._send_sse([
                {**base, "choices": [{"index": 0, "delta": {"content": reply}, "finish_reason": None}]},
                {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]},
                {**base, "choices": [], "usage": usage},
            ])
            return

        self._send_sse([
            {**base, "choices": [{"index": 0, "delta": {"reasoning_content": "quick thought"}, "finish_reason": None}]},
            {**base, "choices": [{"index": 0, "delta": {"content": "HELLO_"}, "finish_reason": None}]},
            {**base, "choices": [{"index": 0, "delta": {"content": "SDK"}, "finish_reason": None}]},
            {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]},
            {**base, "choices": [], "usage": usage},
        ])


def _free_port() -> int:
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


class TestJigSdk(unittest.TestCase):
    server: ThreadingHTTPServer
    llm_base: str

    @classmethod
    def setUpClass(cls) -> None:
        if not BIN.is_file():
            raise RuntimeError(f"jig binary not found at {BIN}; run `zig build -Doptimize=ReleaseFast`")
        cls.server = ThreadingHTTPServer(("127.0.0.1", 0), _MockLLM)
        threading.Thread(target=cls.server.serve_forever, daemon=True).start()
        cls.llm_base = f"http://127.0.0.1:{cls.server.server_port}/v1"

    @classmethod
    def tearDownClass(cls) -> None:
        cls.server.shutdown()
        cls.server.server_close()

    def _start_jig_serve(self, tmp: Path, *, mode: str = "auto") -> tuple[subprocess.Popen[str], str, str, Path]:
        ws = tmp / "workspaces"
        ws.mkdir()
        ad = tmp / "agent"
        ad.mkdir()
        token = secrets.token_hex(12)
        port = _free_port()
        env = os.environ.copy()
        env["JIG_SERVE_TOKEN"] = token
        env["NO_COLOR"] = "1"
        proc = subprocess.Popen(
            [
                str(BIN),
                "--agent-dir", str(ad),
                "--provider", "deepseek",
                "-m", "mock-model",
                "--base-url", self.llm_base,
                "--api-key", "test-key",
                "--permission", mode,
                "--no-mcp",
                "--no-skills",
                "serve",
                "--port", str(port),
                "--workspace-root", str(ws),
            ],
            cwd=ws,
            env=env,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        url = f"http://127.0.0.1:{port}"
        client = JigClient.connect(url, token=token)
        deadline = time.monotonic() + 8.0
        while time.monotonic() < deadline:
            try:
                if client.health().get("ok"):
                    return proc, url, token, ws
            except Exception:
                time.sleep(0.1)
        proc.kill()
        raise AssertionError("jig serve did not become healthy")

    def test_remote_http_sync_full_lifecycle(self) -> None:
        with tempfile.TemporaryDirectory(prefix="jig-sdk-http-") as d:
            tmp = Path(d)
            proc, url, token, ws = self._start_jig_serve(tmp, mode="auto")
            try:
                # Auth failure check.
                with self.assertRaises(JigAuthError):
                    JigClient.connect(url, token="wrong-token").list_sessions()

                client = JigClient.connect(url, token=token)
                self.assertTrue(client.health()["ok"])
                self.assertIn("models", client.models())

                # Workspace confinement check (403 on path outside workspace-root).
                with self.assertRaises(JigForbiddenError):
                    client.create_session(SessionOptions(cwd=str(tmp)))

                # Legacy modes are rejected by the server.
                with self.assertRaises(JigHttpError):
                    client.create_session(SessionOptions(cwd=str(ws), mode="ask"))  # type: ignore[arg-type]

                tenant_dir = ws / "tenant-1"
                tenant_dir.mkdir()
                session = client.create_session(
                    SessionOptions(
                        cwd=str(tenant_dir),
                        mode="auto",
                        effort="medium",
                        system_prompt="WEB_TENANT_RULE_99",
                    )
                )
                self.assertEqual(session.info.effort, "medium")

                # Verify custom per-session system_prompt reaches the model.
                sys_res = session.run("sys_probe")
                self.assertEqual(sys_res.final_text, "SYS_SEEN")

                # auto mode: workspace writes proceed without prompts.
                res = session.run("write_task")
                self.assertEqual(res.final_text, "WRITE_OK")
                self.assertTrue(any(isinstance(e, ThinkingDelta) for e in res.events))
                self.assertTrue(any(isinstance(e, ToolStart) and e.tool_name == "write" for e in res.events))
                self.assertTrue(any(isinstance(e, ToolEnd) and not e.is_error for e in res.events))
                self.assertTrue(any(isinstance(e, AgentEnd) for e in res.events))
                self.assertEqual((tenant_dir / "sdk_out.txt").read_text(), "from jig sdk\n")
                markdown = session.export()
                self.assertIn("# jig session", markdown)
                self.assertIn("tool `write`", markdown)
                self.assertIn("WRITE_OK", markdown)
                self.assertEqual(session.rename("SDK renamed session"), "SDK renamed session")
                self.assertEqual(session.info.title, "SDK renamed session")
                found = client.list_sessions("SDK renamed")
                self.assertTrue(any(s.id == session.id and s.title == "SDK renamed session" for s in found), found)
                found_msg = client.list_sessions("WRITE_OK")
                self.assertTrue(any(s.id == session.id for s in found_msg), found_msg)

                # auto mode: writes outside the session workspace are denied.
                esc = session.run("escape_task")
                self.assertEqual(esc.final_text, "DENIED_OK")
                self.assertFalse((ws / "escape.txt").exists())

                # Mid-turn steering: one follow-up queues while a turn is active;
                # a third prompt is rejected with 409 and the queue drains.
                start_seq = session.start_prompt("sleep_task")
                self.assertGreaterEqual(start_seq, 0)
                queued = session.steer("say hi")
                self.assertTrue(queued.get("queued"), queued)
                with self.assertRaises(JigConflictError):
                    session.steer("third")
                deadline = time.monotonic() + 8.0
                while time.monotonic() < deadline and session.refresh().running:
                    time.sleep(0.05)
                self.assertFalse(session.refresh().running)

                # Mode, thinking, fork, rewind. Legacy modes fail closed.
                self.assertEqual(session.set_thinking("low"), "low")
                self.assertEqual(session.set_mode("yolo"), "yolo")
                with self.assertRaises(JigHttpError):
                    session.set_mode("ask")  # type: ignore[arg-type]
                with self.assertRaises(JigHttpError):
                    session.set_mode("plan")  # type: ignore[arg-type]
                self.assertEqual(session.set_mode("auto"), "auto")
                forked = session.fork()
                self.assertNotEqual(forked.id, session.id)
                self.assertEqual(forked.info.messages, session.refresh().messages)

                rw = session.rewind(0)
                self.assertTrue(rw["ok"])
                self.assertFalse((tenant_dir / "sdk_out.txt").exists())

                forked.delete()
                session.delete()
            finally:
                proc.terminate()
                proc.wait(timeout=4)
                for pipe in (proc.stdout, proc.stderr):
                    if pipe:
                        pipe.close()

    def test_remote_http_async_stream_and_auto_denial(self) -> None:
        with tempfile.TemporaryDirectory(prefix="jig-sdk-async-") as d:
            tmp = Path(d)
            proc, url, token, ws = self._start_jig_serve(tmp, mode="auto")
            try:
                async def scenario() -> None:
                    async with AsyncJigClient.connect(url, token=token) as client:
                        sess = await client.create_session(SessionOptions(cwd=str(ws), mode="auto"))

                        res = await sess.run("escape_task")
                        self.assertEqual(res.final_text, "DENIED_OK")
                        self.assertFalse((tmp / "workspaces" / "escape.txt").exists())

                        # Async steering helper queues one follow-up.
                        await sess.start_prompt("sleep_task")
                        q = await sess.steer("say hi")
                        self.assertTrue(q.get("queued"), q)
                        deadline = time.monotonic() + 8.0
                        while time.monotonic() < deadline and (await sess.refresh()).running:
                            await asyncio.sleep(0.05)
                        self.assertFalse((await sess.refresh()).running)
                        self.assertEqual(await sess.rename("Async renamed"), "Async renamed")
                        self.assertEqual(sess.info.title, "Async renamed")
                        found = await client.list_sessions("Async renamed")
                        self.assertTrue(any(s.id == sess.id for s in found), found)
                        await sess.delete()

                    # Test async_query one-shot helper.
                    chunks: list[str] = []
                    async for ev in async_query(
                        "say hi",
                        base_url=url,
                        token=token,
                        session_options=SessionOptions(cwd=str(ws), mode="yolo"),
                    ):
                        if isinstance(ev, TextDelta):
                            chunks.append(ev.text)
                    self.assertEqual("".join(chunks), "HELLO_SDK")

                asyncio.run(scenario())
            finally:
                proc.terminate()
                proc.wait(timeout=4)
                for pipe in (proc.stdout, proc.stderr):
                    if pipe:
                        pipe.close()

    def test_rpc_subprocess_sync_and_async(self) -> None:
        with tempfile.TemporaryDirectory(prefix="jig-sdk-rpc-") as d:
            tmp = Path(d)
            ws = tmp / "ws"
            ws.mkdir()
            ad = tmp / "agent"
            ad.mkdir()
            opts = SpawnOptions(
                binary=str(BIN),
                cwd=str(ws),
                agent_dir=str(ad),
                provider="deepseek",
                model="mock-model",
                base_url=self.llm_base,
                api_key="test-key",
                permission="auto",
                no_session=True,
                no_mcp=True,
                no_skills=True,
            )

            # Legacy mode arguments are rejected client-side.
            wide = SpawnOptions(binary=str(BIN), permission="ask")  # type: ignore[arg-type]
            with self.assertRaises(ValueError):
                wide.build_argv()

            flag_argv = SpawnOptions(binary="jig", web_tools=True, browser_tools=True, codemode=True, sandbox_net="off", max_cost=0.5).build_argv()
            for flag in ("--web-tools", "--browser-tools", "--codemode", "--sandbox-net", "--max-cost"):
                self.assertIn(flag, flag_argv)

            # Sync RpcSession.
            with JigClient.spawn(opts) as rpc:
                self.assertEqual(rpc.server_info.get("name"), "jig")
                res = rpc.run("write_task")
                self.assertEqual(res.final_text, "WRITE_OK")
                self.assertEqual((ws / "sdk_out.txt").read_text(), "from jig sdk\n")
                self.assertEqual(rpc.set_mode("yolo"), "yolo")
                st = rpc.status()
                self.assertEqual(st.get("mode"), "yolo")
                self.assertEqual(rpc.set_mode("auto"), "auto")
                with self.assertRaises(JigProcessError):
                    rpc.set_mode("ask")  # type: ignore[arg-type]

            # One-shot sync helper.
            one = run_once("hi", spawn_options=opts)
            self.assertEqual(one.final_text, "HELLO_SDK")

            # Async RpcSession: auto denies outside-workspace writes without prompts.
            async def async_rpc() -> None:
                async with AsyncJigClient.spawn(opts) as rpc:
                    res = await rpc.run("escape_task")
                    self.assertEqual(res.final_text, "DENIED_OK")
                    self.assertFalse((tmp / "escape.txt").exists())

            asyncio.run(async_rpc())


if __name__ == "__main__":
    unittest.main()
