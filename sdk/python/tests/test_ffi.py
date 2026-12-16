"""Tests for the in-process libjig C ABI transport (FfiClient)."""

from __future__ import annotations

import sys
import tempfile
import threading
import unittest
from http.server import ThreadingHTTPServer
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
SDK_DIR = ROOT / "sdk" / "python"
TESTS_DIR = Path(__file__).resolve().parent
for entry in (str(SDK_DIR), str(TESTS_DIR)):
    if entry not in sys.path:
        sys.path.insert(0, entry)

from jig_sdk import (  # noqa: E402
    AgentEnd,
    FfiClient,
    JigError,
    PermissionRequest,
    TextDelta,
    ThinkingDelta,
    ToolEnd,
    ToolStart,
    TurnEnd,
)
from jig_sdk.ffi import find_library  # noqa: E402
from test_sdk import _MockLLM  # noqa: E402


class TestFfiClient(unittest.TestCase):
    server: ThreadingHTTPServer
    llm_base: str
    lib_path: Path

    @classmethod
    def setUpClass(cls) -> None:
        try:
            cls.lib_path = find_library()
        except JigError as exc:
            raise unittest.SkipTest(str(exc)) from exc
        cls.server = ThreadingHTTPServer(("127.0.0.1", 0), _MockLLM)
        threading.Thread(target=cls.server.serve_forever, daemon=True).start()
        cls.llm_base = f"http://127.0.0.1:{cls.server.server_port}/v1"

    @classmethod
    def tearDownClass(cls) -> None:
        cls.server.shutdown()
        cls.server.server_close()

    def _options(self, ws: Path, ad: Path, mode: str = "ask") -> dict:
        return {
            "cwd": str(ws),
            "agent_dir": str(ad),
            "provider": "deepseek",
            "model": "mock-model",
            "base_url": self.llm_base,
            "api_key": "test-key",
            "mode": mode,
            "effort": "high",
            "persist_session": True,
            "mcp": False,
            "skills": False,
            "context_files": False,
        }

    def test_prompt_events_permission_and_rewind(self) -> None:
        with tempfile.TemporaryDirectory(prefix="jig-ffi-") as d:
            tmp = Path(d)
            ws = tmp / "ws"
            ws.mkdir()
            ad = tmp / "agent"
            ad.mkdir()
            with FfiClient(self._options(ws, ad), library_path=str(self.lib_path)) as client:
                self.assertTrue(client.version)
                status = client.status()
                self.assertEqual(status["model"]["provider"], "deepseek")
                self.assertEqual(status["model"]["id"], "mock-model")
                self.assertEqual(status["mode"], "ask")
                self.assertTrue(status["session_id"])

                events = []
                res = client.run("say hi", on_event=events.append)
                self.assertEqual(res.final_text, "HELLO_SDK")
                self.assertEqual(res.stop_reason, "end_turn")
                self.assertTrue(any(isinstance(e, TextDelta) for e in events))
                self.assertTrue(any(isinstance(e, TurnEnd) for e in events))
                self.assertTrue(any(isinstance(e, AgentEnd) for e in events))
                self.assertEqual("".join(e.text for e in events if isinstance(e, TextDelta)), "HELLO_SDK")

                streamed = list(client.stream("say hi"))
                self.assertEqual("".join(e.text for e in streamed if isinstance(e, TextDelta)), "HELLO_SDK")

                seen: list[PermissionRequest] = []

                def approve(req: PermissionRequest) -> bool:
                    seen.append(req)
                    return req.tool == "write"

                res = client.run("write_task", on_permission=approve)
                self.assertEqual(res.final_text, "WRITE_OK")
                self.assertEqual(len(seen), 1)
                self.assertEqual(seen[0].tool, "write")
                self.assertTrue(any(isinstance(e, ThinkingDelta) for e in res.events))
                self.assertTrue(any(isinstance(e, ToolStart) and e.tool_name == "write" for e in res.events))
                self.assertTrue(any(isinstance(e, ToolEnd) and not e.is_error for e in res.events))
                self.assertEqual((ws / "sdk_out.txt").read_text(), "from jig sdk\n")

                compacted = client.compact()
                self.assertIn("compacted", compacted)
                dry = client.rewind(0, dry_run=True)
                self.assertIn("ok", dry)

                (ws / "sdk_out.txt").unlink()
                res = client.run("write_task", on_permission=lambda req: False)
                self.assertEqual(res.final_text, "DENIED_OK")
                self.assertFalse((ws / "sdk_out.txt").exists())
                self.assertTrue(client.set_mode("auto"))
                self.assertEqual(client.status()["mode"], "auto")
                self.assertGreaterEqual(client.status()["messages"], 4)

            with self.assertRaises(JigError):
                client.status()

    def test_open_rejects_invalid_json(self) -> None:
        with self.assertRaises(JigError):
            FfiClient(options_json="{not json", library_path=str(self.lib_path))


if __name__ == "__main__":
    unittest.main()
