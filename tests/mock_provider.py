"""Scripted OpenAI-compatible and Anthropic responses for offline tests."""
import json
import threading
import time
from http.server import BaseHTTPRequestHandler


def _content_text(content) -> str:
    if isinstance(content, str):
        return content
    if isinstance(content, list):
        return " ".join(str(b.get("text", "")) for b in content if isinstance(b, dict))
    return ""


VERIFY_CALLS = {"n": 0}
FAULT_LOCK = threading.Lock()
FAULT_COUNTS: dict[str, int] = {}


def reset_fault_counts():
    with FAULT_LOCK:
        FAULT_COUNTS.clear()


def _bump(key: str) -> int:
    with FAULT_LOCK:
        n = FAULT_COUNTS.get(key, 0) + 1
        FAULT_COUNTS[key] = n
        return n


class MockHandler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def _send_json_err(self, status: int, msg: str):
        payload = json.dumps({"error": {"message": msg}}).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(payload)))
        self.send_header("Connection", "close")
        self.end_headers()
        try:
            self.wfile.write(payload)
            self.wfile.flush()
        except OSError:
            pass

    def _send_sse(self, events, *, done: bool = True, delay_each: float = 0.0):
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Cache-Control", "no-cache")
        self.send_header("Connection", "close")
        self.end_headers()
        for ev in events:
            if self.wfile.closed:
                return
            if delay_each > 0:
                time.sleep(delay_each)
            try:
                self.wfile.write(("data: " + json.dumps(ev) + "\n\n").encode())
                self.wfile.flush()
            except (BrokenPipeError, ConnectionResetError, OSError):
                return
        if done:
            try:
                self.wfile.write(b"data: [DONE]\n\n")
                self.wfile.flush()
            except OSError:
                pass

    def _send_anthropic_sse(self, events, *, delay_each: float = 0.0):
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Cache-Control", "no-cache")
        self.send_header("Connection", "close")
        self.end_headers()
        for ev in events:
            if self.wfile.closed:
                return
            if delay_each > 0:
                time.sleep(delay_each)
            try:
                self.wfile.write(("event: " + ev["type"] + "\ndata: " + json.dumps(ev) + "\n\n").encode())
                self.wfile.flush()
            except (BrokenPipeError, ConnectionResetError, OSError):
                return

    def _handle_shared_faults(self, wire: str, model: str, last: dict, all_user_text: str) -> bool:
        """Shared fault-injection scenarios executed identically for completions & anthropic."""
        base = {"id": "chatcmpl-mock", "object": "chat.completion.chunk", "model": model}
        usage = {"prompt_tokens": 60, "completion_tokens": 8}

        def send_text(out_text: str):
            if wire == "anthropic":
                self._send_anthropic_sse([
                    {"type": "message_start", "message": {"id": "msg_mock", "model": model, "usage": {"input_tokens": 50, "output_tokens": 0}, "content": []}},
                    {"type": "content_block_start", "index": 0, "content_block": {"type": "text", "text": ""}},
                    {"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": out_text}},
                    {"type": "content_block_stop", "index": 0},
                    {"type": "message_delta", "delta": {"stop_reason": "end_turn"}, "usage": {"output_tokens": 6}},
                    {"type": "message_stop"},
                ])
            else:
                self._send_sse([
                    {**base, "choices": [{"index": 0, "delta": {"content": out_text}, "finish_reason": None}]},
                    {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]},
                    {**base, "choices": [], "usage": usage},
                ])

        def send_tool(call_id: str, name: str, args: dict):
            if wire == "anthropic":
                self._send_anthropic_sse([
                    {"type": "message_start", "message": {"id": "msg_mock", "model": model, "usage": {"input_tokens": 50, "output_tokens": 0}, "content": []}},
                    {"type": "content_block_start", "index": 0, "content_block": {"type": "tool_use", "id": call_id, "name": name, "input": {}}},
                    {"type": "content_block_delta", "index": 0, "delta": {"type": "input_json_delta", "partial_json": json.dumps(args)}},
                    {"type": "content_block_stop", "index": 0},
                    {"type": "message_delta", "delta": {"stop_reason": "tool_use"}, "usage": {"output_tokens": 6}},
                    {"type": "message_stop"},
                ])
            else:
                self._send_sse([
                    {**base, "choices": [{"index": 0, "delta": {"tool_calls": [{"index": 0, "id": call_id, "type": "function", "function": {"name": name, "arguments": json.dumps(args)}}]}, "finish_reason": None}]},
                    {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "tool_calls"}]},
                    {**base, "choices": [], "usage": usage},
                ])

        def has_tool_result() -> bool:
            if wire == "anthropic":
                content = last.get("content", [])
                return isinstance(content, list) and any(isinstance(b, dict) and b.get("type") == "tool_result" for b in content)
            return last.get("role") == "tool"

        if "fault_429_retry_task" in all_user_text:
            n = _bump(f"{wire}:429")
            if n == 1:
                self._send_json_err(429, "rate limit exceeded")
            else:
                send_text("RETRY_OK")
            return True

        if "fault_drop_before_delta_task" in all_user_text:
            n = _bump(f"{wire}:drop_before")
            if n == 1:
                # Open SSE stream and close immediately before any visible delta or completion marker.
                if wire == "anthropic":
                    self._send_anthropic_sse([
                        {"type": "message_start", "message": {"id": "msg_drop", "model": model, "usage": {"input_tokens": 10, "output_tokens": 0}, "content": []}},
                    ])
                else:
                    self._send_sse([
                        {**base, "choices": [{"index": 0, "delta": {"role": "assistant"}, "finish_reason": None}]},
                    ], done=False)
            else:
                send_text("RECOVERED_DROP")
            return True

        if "fault_drop_after_delta_task" in all_user_text:
            _bump(f"{wire}:drop_after")
            if wire == "anthropic":
                self._send_anthropic_sse([
                    {"type": "message_start", "message": {"id": "msg_drop2", "model": model, "usage": {"input_tokens": 10, "output_tokens": 0}, "content": []}},
                    {"type": "content_block_start", "index": 0, "content_block": {"type": "text", "text": ""}},
                    {"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": "PARTIAL_CHUNK"}},
                ])
            else:
                self._send_sse([
                    {**base, "choices": [{"index": 0, "delta": {"content": "PARTIAL_CHUNK"}, "finish_reason": None}]},
                ], done=False)
            return True

        if "fault_connect_timeout_task" in all_user_text:
            _bump(f"{wire}:connect_timeout")
            time.sleep(1.2)
            send_text("LATE_CONNECT")
            return True

        if "fault_idle_timeout_task" in all_user_text:
            _bump(f"{wire}:idle_timeout")
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Cache-Control", "no-cache")
            self.send_header("Connection", "close")
            self.end_headers()
            try:
                if wire == "anthropic":
                    for ev in (
                        {"type": "message_start", "message": {"id": "msg_idle", "model": model, "usage": {"input_tokens": 10, "output_tokens": 0}, "content": []}},
                        {"type": "content_block_start", "index": 0, "content_block": {"type": "text", "text": ""}},
                        {"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": "FIRST_CHUNK"}},
                    ):
                        self.wfile.write(("event: " + ev["type"] + "\ndata: " + json.dumps(ev) + "\n\n").encode())
                    self.wfile.flush()
                else:
                    ev = {**base, "choices": [{"index": 0, "delta": {"content": "FIRST_CHUNK"}, "finish_reason": None}]}
                    self.wfile.write(("data: " + json.dumps(ev) + "\n\n").encode())
                    self.wfile.flush()
                time.sleep(1.5)
            except OSError:
                pass
            return True

        if "fault_total_timeout_task" in all_user_text:
            _bump(f"{wire}:total_timeout")
            if wire == "anthropic":
                events = [
                    {"type": "message_start", "message": {"id": "msg_tot", "model": model, "usage": {"input_tokens": 10, "output_tokens": 0}, "content": []}},
                    {"type": "content_block_start", "index": 0, "content_block": {"type": "text", "text": ""}},
                ] + [
                    {"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": "."}}
                    for _ in range(30)
                ] + [
                    {"type": "content_block_stop", "index": 0},
                    {"type": "message_delta", "delta": {"stop_reason": "end_turn"}, "usage": {"output_tokens": 30}},
                    {"type": "message_stop"},
                ]
                self._send_anthropic_sse(events, delay_each=0.05)
            else:
                events = [
                    {**base, "choices": [{"index": 0, "delta": {"content": "."}, "finish_reason": None}]}
                    for _ in range(30)
                ] + [
                    {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]},
                ]
                self._send_sse(events, delay_each=0.05)
            return True

        if "fault_side_effect_then_429_task" in all_user_text:
            if not has_tool_result():
                _bump(f"{wire}:side_effect_step1")
                send_tool("call_se_1", "bash", {"command": "echo RUN >> counter.log"})
            else:
                n = _bump(f"{wire}:side_effect_step2")
                if n == 1:
                    self._send_json_err(429, "rate limit after tool")
                else:
                    send_text("AFTER_TOOL_OK")
            return True

        return False

    def do_POST(self):
        if self.path not in ("/v1/chat/completions", "/chat/completions", "/v1/messages"):
            self.send_error(404)
            return
        length = int(self.headers.get("Content-Length", "0"))
        body = json.loads(self.rfile.read(length) or b"{}")
        msgs = body.get("messages", [])
        last = msgs[-1] if msgs else {}
        model = body.get("model", "mock")
        all_user_text = " ".join(_content_text(m.get("content", "")) for m in msgs if m.get("role") == "user")

        if self.path == "/v1/messages":
            if not self.headers.get("x-api-key"):
                self.send_error(401)
                return
            if self._handle_shared_faults("anthropic", model, last, all_user_text):
                return
            if "image_check_task" in all_user_text:
                saw_img = False
                saw_deg = False
                for m in msgs:
                    if m.get("role") != "user":
                        continue
                    c = m.get("content", [])
                    if isinstance(c, list):
                        for b in c:
                            if isinstance(b, dict) and b.get("type") == "image":
                                src = b.get("source", {})
                                if src.get("type") == "base64" and src.get("media_type") == "image/png" and src.get("data"):
                                    saw_img = True
                            if isinstance(b, dict) and b.get("type") == "text" and "image omitted" in str(b.get("text", "")):
                                saw_deg = True
                reply = "SAW_IMAGE_ANTHROPIC" if saw_img else ("DEGRADED_IMAGE_ANTHROPIC" if saw_deg else "NO_IMAGE")
                self._send_anthropic_sse([
                    {"type": "message_start", "message": {"id": "msg_img", "model": model, "usage": {"input_tokens": 50, "output_tokens": 0}, "content": []}},
                    {"type": "content_block_start", "index": 0, "content_block": {"type": "text", "text": ""}},
                    {"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": reply}},
                    {"type": "content_block_stop", "index": 0},
                    {"type": "message_delta", "delta": {"stop_reason": "end_turn"}, "usage": {"output_tokens": 6}},
                    {"type": "message_stop"},
                ])
                return
            events = [
                {"type": "message_start", "message": {"id": "msg_mock", "model": body.get("model", "claude-mock"), "usage": {"input_tokens": 50, "output_tokens": 0}, "content": []}},
                {"type": "content_block_start", "index": 0, "content_block": {"type": "text", "text": ""}},
                {"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": "ANTHROPIC_"}},
                {"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": "OK"}},
                {"type": "content_block_stop", "index": 0},
                {"type": "message_delta", "delta": {"stop_reason": "end_turn"}, "usage": {"output_tokens": 6}},
                {"type": "message_stop"},
            ]
            self._send_anthropic_sse(events)
            return

        text = _content_text(last.get("content", ""))
        if model == "bad-model":
            self._send_json_err(400, "Model Not Exist")
            return
        if self._handle_shared_faults("completions", model, last, all_user_text):
            return

        usage = {"prompt_tokens": 100, "completion_tokens": 12, "prompt_tokens_details": {"cached_tokens": 20}}
        base = {"id": "chatcmpl-mock", "object": "chat.completion.chunk", "model": model}
        sys_text = _content_text(msgs[0].get("content", "")) if msgs else ""
        tool_names = {t.get("function", {}).get("name") for t in body.get("tools", []) if isinstance(t, dict)}

        if "summarizing an ongoing coding session" in sys_text.lower():
            chunks = [
                {**base, "choices": [{"index": 0, "delta": {"content": "MOCK_SUMMARY_OK"}, "finish_reason": None}]},
                {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]},
                {**base, "choices": [], "usage": usage},
            ]
            self._send_sse(chunks)
            return

        if "image_check_task" in all_user_text:
            saw_img = False
            saw_deg = False
            for m in msgs:
                if m.get("role") != "user":
                    continue
                c = m.get("content")
                if isinstance(c, list):
                    for b in c:
                        if isinstance(b, dict) and b.get("type") == "image_url":
                            url = str((b.get("image_url") or {}).get("url", ""))
                            if url.startswith("data:image/png;base64,"):
                                saw_img = True
                elif isinstance(c, str) and "image omitted" in c:
                    saw_deg = True
            reply = "SAW_IMAGE_OPENAI" if saw_img else ("DEGRADED_IMAGE_OPENAI" if saw_deg else "NO_IMAGE")
            self._send_sse([
                {**base, "choices": [{"index": 0, "delta": {"content": reply}, "finish_reason": None}]},
                {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]},
                {**base, "choices": [], "usage": usage},
            ])
            return

        if "test_gate_task" in all_user_text:
            saw_nudge = any("The last test command failed" in _content_text(m.get("content", "")) for m in msgs if m.get("role") == "user")
            if last.get("role") == "tool":
                tool_out = _content_text(last.get("content", ""))
                if saw_nudge and "[exit code 0]" in tool_out:
                    reply = "FIXED_AFTER_GATE"
                else:
                    # Prematurely claim done after failing test — gate should nudge!
                    reply = "I am done."
                self._send_sse([
                    {**base, "choices": [{"index": 0, "delta": {"content": reply}, "finish_reason": None}]},
                    {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]},
                    {**base, "choices": [], "usage": usage},
                ])
            elif saw_nudge:
                aj = json.dumps({"command": "python3 -c 'print(1)' # pytest"})
                self._send_sse([
                    {**base, "choices": [{"index": 0, "delta": {"tool_calls": [{"index": 0, "id": "call_tg2", "type": "function", "function": {"name": "bash", "arguments": aj}}]}, "finish_reason": None}]},
                    {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "tool_calls"}]},
                    {**base, "choices": [], "usage": usage},
                ])
            else:
                aj = json.dumps({"command": "python3 -c 'import sys; sys.exit(1)' # pytest"})
                self._send_sse([
                    {**base, "choices": [{"index": 0, "delta": {"tool_calls": [{"index": 0, "id": "call_tg1", "type": "function", "function": {"name": "bash", "arguments": aj}}]}, "finish_reason": None}]},
                    {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "tool_calls"}]},
                    {**base, "choices": [], "usage": usage},
                ])
            return

        if "http_mcp_task" in all_user_text:
            tool_text = _content_text(last.get("content", ""))
            def mcp_tc(name, args, cid):
                return [
                    {**base, "choices": [{"index": 0, "delta": {"tool_calls": [{"index": 0, "id": cid, "type": "function", "function": {"name": name, "arguments": json.dumps(args)}}]}, "finish_reason": None}]},
                    {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "tool_calls"}]},
                    {**base, "choices": [], "usage": usage},
                ]
            def mcp_txt(t):
                return [
                    {**base, "choices": [{"index": 0, "delta": {"content": t}, "finish_reason": None}]},
                    {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]},
                    {**base, "choices": [], "usage": usage},
                ]
            if last.get("role") == "tool":
                if "HTTP-VAL-99" in tool_text:
                    self._send_sse(mcp_txt("HTTP_MCP_OK HTTP-VAL-99"))
                elif "sse_ping" in tool_names and "SSE-PONG-7" not in tool_text:
                    self._send_sse(mcp_tc("sse_ping", {"msg": "hi"}, "call_hm2"))
                elif "SSE-PONG-7" in tool_text:
                    self._send_sse(mcp_txt("HTTP_MCP_SSE_OK SSE-PONG-7"))
                else:
                    self._send_sse(mcp_txt("HTTP_MCP_ERR " + tool_text))
            elif "remote_lookup" in tool_names:
                self._send_sse(mcp_tc("remote_lookup", {"id": "k1"}, "call_hm1"))
            elif "tool_search" in tool_names:
                self._send_sse(mcp_tc("tool_search", {"query": "sse_ping"}, "call_hm0"))
            else:
                self._send_sse(mcp_txt("HTTP_MCP_NO_TOOLS"))
            return

        if "context_task" in all_user_text:
            out_text = "SAW_CONTEXT" if "SECRET_CONTEXT_XYZ" in sys_text else "NO_CONTEXT"
            chunks = [
                {**base, "choices": [{"index": 0, "delta": {"content": out_text}, "finish_reason": None}]},
                {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]},
                {**base, "choices": [], "usage": usage},
            ]
            self._send_sse(chunks)
            return
        if "goal verifier" in sys_text.lower():
            VERIFY_CALLS["n"] += 1
            verdict = '{"met": false, "reason": "missing proof"}' if VERIFY_CALLS["n"] == 1 else '{"met": true, "reason": "ok"}'
            chunks = [
                {**base, "choices": [{"index": 0, "delta": {"content": verdict}, "finish_reason": None}]},
                {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]},
                {**base, "choices": [], "usage": usage},
            ]
            self._send_sse(chunks)
            return
        if "deferred_task" in all_user_text:
            tool_text = _content_text(last.get("content", ""))
            def tool_call(name, args):
                aj = json.dumps(args)
                return [
                    {**base, "choices": [{"index": 0, "delta": {"tool_calls": [{"index": 0, "id": "call_mcp", "type": "function", "function": {"name": name, "arguments": aj}}]}, "finish_reason": None}]},
                    {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "tool_calls"}]},
                    {**base, "choices": [], "usage": usage},
                ]
            def text_reply(t):
                return [
                    {**base, "choices": [{"index": 0, "delta": {"content": t}, "finish_reason": None}]},
                    {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]},
                    {**base, "choices": [], "usage": usage},
                ]
            if last.get("role") == "tool":
                if "QZX-41" in tool_text:
                    self._send_sse(text_reply("MCP_OK QZX-41"))
                elif "lookup_record" in tool_names:
                    self._send_sse(tool_call("lookup_record", {"key": "alpha"}))
                else:
                    self._send_sse(text_reply("MCP_FAIL " + tool_text))
            elif "lookup_record" in tool_names:
                self._send_sse(tool_call("lookup_record", {"key": "alpha"}))
            elif "tool_search" in tool_names:
                self._send_sse(tool_call("tool_search", {"query": "lookup_record"}))
            else:
                self._send_sse(text_reply("MCP_NO_TOOLS"))
            return
        if "policy_env_alias_task" in text:
            if last.get("role") == "tool":
                chunks = [
                    {**base, "choices": [{"index": 0, "delta": {"content": "ALIAS_DONE"}, "finish_reason": None}]},
                    {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]},
                    {**base, "choices": [], "usage": usage},
                ]
            else:
                aj = json.dumps({"path": "sub/../.env"})
                chunks = [
                    {**base, "choices": [{"index": 0, "delta": {"tool_calls": [{"index": 0, "id": "call_env", "type": "function", "function": {"name": "read", "arguments": aj}}]}, "finish_reason": None}]},
                    {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "tool_calls"}]},
                    {**base, "choices": [], "usage": usage},
                ]
            self._send_sse(chunks)
            return
        if "policy_audit_secret_task" in text:
            if last.get("role") == "tool":
                chunks = [
                    {**base, "choices": [{"index": 0, "delta": {"content": "AUDIT_SECRET_DONE"}, "finish_reason": None}]},
                    {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]},
                    {**base, "choices": [], "usage": usage},
                ]
            else:
                aj = json.dumps({"command": "echo sk-testsecret1234567890abcdef"})
                chunks = [
                    {**base, "choices": [{"index": 0, "delta": {"tool_calls": [{"index": 0, "id": "call_sec", "type": "function", "function": {"name": "bash", "arguments": aj}}]}, "finish_reason": None}]},
                    {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "tool_calls"}]},
                    {**base, "choices": [], "usage": usage},
                ]
            self._send_sse(chunks)
            return
        for tag, fname, fbody, cid in (
            ("compact_write_1", "c1.txt", "v1\n", "call_cw1"),
            ("compact_write_2", "c2.txt", "v2\n", "call_cw2"),
            ("compact_write_3", "c3.txt", "v3\n", "call_cw3"),
        ):
            if tag in text:
                if last.get("role") == "tool":
                    chunks = [
                        {**base, "choices": [{"index": 0, "delta": {"content": f"WROTE {fname}"}, "finish_reason": None}]},
                        {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]},
                        {**base, "choices": [], "usage": usage},
                    ]
                else:
                    aj = json.dumps({"path": fname, "content": fbody})
                    chunks = [
                        {**base, "choices": [{"index": 0, "delta": {"tool_calls": [{"index": 0, "id": cid, "type": "function", "function": {"name": "write", "arguments": aj}}]}, "finish_reason": None}]},
                        {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "tool_calls"}]},
                        {**base, "choices": [], "usage": usage},
                    ]
                self._send_sse(chunks)
                return
        if "bash_task" in all_user_text:
            if last.get("role") == "tool":
                chunks = [
                    {**base, "choices": [{"index": 0, "delta": {"content": "BASH_DONE"}, "finish_reason": None}]},
                    {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]},
                    {**base, "choices": [], "usage": usage},
                ]
            else:
                aj = json.dumps({"command": "echo hi"})
                chunks = [
                    {**base, "choices": [{"index": 0, "delta": {"tool_calls": [{"index": 0, "id": "call_bash", "type": "function", "function": {"name": "bash", "arguments": aj}}]}, "finish_reason": None}]},
                    {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "tool_calls"}]},
                    {**base, "choices": [], "usage": usage},
                ]
            self._send_sse(chunks)
            return
        if last.get("role") == "tool":
            chunks = [
                {**base, "choices": [{"index": 0, "delta": {"content": "Done writing hello.txt."}, "finish_reason": None}]},
                {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]},
                {**base, "choices": [], "usage": usage},
            ]
        elif "tool_task" in text:
            args = json.dumps({"path": "hello.txt", "content": "hello from mock\n"})
            chunks = [
                {**base, "choices": [{"index": 0, "delta": {"reasoning_content": "I will write the file."}, "finish_reason": None}]},
                {**base, "choices": [{"index": 0, "delta": {"tool_calls": [{"index": 0, "id": "call_mock_1", "type": "function", "function": {"name": "write", "arguments": args[:20]}}]}, "finish_reason": None}]},
                {**base, "choices": [{"index": 0, "delta": {"tool_calls": [{"index": 0, "function": {"arguments": args[20:]}}]}, "finish_reason": None}]},
                {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "tool_calls"}]},
                {**base, "choices": [], "usage": usage},
            ]
        elif "slow_task" in text:
            time.sleep(8)
            chunks = [
                {**base, "choices": [{"index": 0, "delta": {"content": "SLOW_DONE"}, "finish_reason": None}]},
                {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]},
                {**base, "choices": [], "usage": usage},
            ]
        else:
            chunks = [
                {**base, "choices": [{"index": 0, "delta": {"reasoning_content": "brief thought"}, "finish_reason": None}]},
                {**base, "choices": [{"index": 0, "delta": {"content": "MOCK_"}, "finish_reason": None}]},
                {**base, "choices": [{"index": 0, "delta": {"content": "OK"}, "finish_reason": None}]},
                {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]},
                {**base, "choices": [], "usage": usage},
            ]
        if body.get("stream", True):
            self._send_sse(chunks)
        else:
            payload = json.dumps({"id": "x", "model": model, "choices": [{"index": 0, "message": {"role": "assistant", "content": "MOCK_OK"}, "finish_reason": "stop"}], "usage": usage}).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(payload)))
            self.end_headers()
            self.wfile.write(payload)
