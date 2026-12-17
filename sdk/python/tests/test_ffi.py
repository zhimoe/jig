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

    def _options(self, ws: Path, ad: Path, mode: str = "auto") -> dict:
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

    def test_prompt_events_modes_and_rewind(self) -> None:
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
                self.assertEqual(status["mode"], "auto")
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

                # auto mode: workspace writes proceed; outside-workspace writes are denied.
                res = client.run("write_task")
                self.assertEqual(res.final_text, "WRITE_OK")
                self.assertTrue(any(isinstance(e, ThinkingDelta) for e in res.events))
                self.assertTrue(any(isinstance(e, ToolStart) and e.tool_name == "write" for e in res.events))
                self.assertTrue(any(isinstance(e, ToolEnd) and not e.is_error for e in res.events))
                self.assertEqual((ws / "sdk_out.txt").read_text(), "from jig sdk\n")

                res = client.run("escape_task")
                self.assertEqual(res.final_text, "DENIED_OK")
                self.assertFalse((tmp / "escape.txt").exists())

                compacted = client.compact()
                self.assertIn("compacted", compacted)
                dry = client.rewind(0, dry_run=True)
                self.assertIn("ok", dry)

                # Mode switching: yolo allows outside-workspace writes, legacy modes rejected.
                self.assertTrue(client.set_mode("yolo"))
                self.assertFalse(client.set_mode("ask"))
                self.assertFalse(client.set_mode("plan"))
                self.assertEqual(client.status()["mode"], "yolo")
                res = client.run("escape_task")
                self.assertEqual(res.final_text, "WRITE_OK")
                self.assertTrue((tmp / "escape.txt").exists())
                self.assertTrue(client.set_mode("auto"))
                self.assertEqual(client.status()["mode"], "auto")
                self.assertGreaterEqual(client.status()["messages"], 4)

            with self.assertRaises(JigError):
                client.status()

    def test_open_rejects_invalid_json_and_modes(self) -> None:
        with self.assertRaises(JigError):
            FfiClient(options_json="{not json", library_path=str(self.lib_path))
        with self.assertRaises(JigError):
            FfiClient(options_json='{"mode":"ask"}', library_path=str(self.lib_path))


if __name__ == "__main__":
    unittest.main()
