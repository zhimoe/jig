"""Scripted OpenAI-compatible and Anthropic responses for offline tests."""
import json
import re
import sys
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
REQUESTS: list[dict] = []
REQUESTS_LOCK = threading.Lock()


def reset_fault_counts():
    with FAULT_LOCK:
        FAULT_COUNTS.clear()


def reset_requests():
    with REQUESTS_LOCK:
        REQUESTS.clear()


def recorded_requests() -> list[dict]:
    with REQUESTS_LOCK:
        return list(REQUESTS)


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

    def _send_plain_json(self, obj):
        payload = json.dumps(obj).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(payload)))
        self.send_header("Connection", "close")
        self.end_headers()
        try:
            self.wfile.write(payload)
            self.wfile.flush()
        except OSError:
            pass

    def _handle_responses(self, body: dict):
        auth = self.headers.get("Authorization", "")
        if not auth.startswith("Bearer "):
            self._send_json_err(401, "missing bearer token")
            return
        model = body.get("model", "mock")
        inp = body.get("input", [])
        if not isinstance(inp, list):
            inp = []

        def item_text(item):
            c = item.get("content", "")
            if isinstance(c, str):
                return c
            if isinstance(c, list):
                return " ".join(str(p.get("text", "")) for p in c if isinstance(p, dict) and p.get("type") == "input_text")
            return ""

        all_user_text = " ".join(
            item_text(it) for it in inp
            if isinstance(it, dict) and it.get("type", "message") == "message" and it.get("role") == "user"
        )
        last = inp[-1] if inp else {}
        last_output = str(last.get("output", "")) if isinstance(last, dict) and last.get("type") == "function_call_output" else ""
        if model == "bad-model":
            self._send_json_err(400, "Model Not Exist")
            return
        usage = {"input_tokens": 60, "output_tokens": 7, "total_tokens": 67, "input_tokens_details": {"cached_tokens": 10}, "output_tokens_details": {"reasoning_tokens": 0}}

        def send_text_events(text, thinking=""):
            events = [{"type": "response.created", "response": {"id": "resp_mock", "model": model, "status": "in_progress"}}]
            if thinking:
                events.append({"type": "response.reasoning_summary_text.delta", "item_id": "rs_1", "output_index": 0, "delta": thinking})
            mid = max(1, len(text) // 2)
            events += [
                {"type": "response.output_item.added", "output_index": 1, "item": {"id": "msg_1", "type": "message", "role": "assistant", "content": []}},
                {"type": "response.output_text.delta", "item_id": "msg_1", "output_index": 1, "delta": text[:mid]},
                {"type": "response.output_text.delta", "item_id": "msg_1", "output_index": 1, "delta": text[mid:]},
                {"type": "response.output_item.done", "output_index": 1, "item": {"id": "msg_1", "type": "message", "role": "assistant", "content": [{"type": "output_text", "text": text}]}},
                {"type": "response.completed", "response": {"id": "resp_mock", "model": model, "status": "completed", "output": [{"type": "message", "id": "msg_1", "role": "assistant", "content": [{"type": "output_text", "text": text}]}], "usage": usage}},
            ]
            self._send_sse(events)

        if "responses_plain_task" in all_user_text:
            self._send_plain_json({
                "id": "resp_plain", "model": model, "status": "completed",
                "output": [{"type": "message", "id": "msg_p", "role": "assistant", "content": [{"type": "output_text", "text": "RESPONSES_PLAIN_OK"}]}],
                "usage": {"input_tokens": 20, "output_tokens": 4, "total_tokens": 24},
            })
            return
        if "responses_error_task" in all_user_text:
            self._send_sse([{"type": "response.failed", "response": {"id": "resp_err", "status": "failed", "error": {"message": "mock responses failure"}}}])
            return
        if "responses_image_task" in all_user_text:
            saw = False
            degraded = False
            for item in inp:
                if not isinstance(item, dict):
                    continue
                c = item.get("content")
                if isinstance(c, list):
                    for p in c:
                        if isinstance(p, dict) and p.get("type") == "input_image" and str(p.get("image_url", "")).startswith("data:image/png;base64,"):
                            saw = True
                        if isinstance(p, dict) and p.get("type") == "input_text" and "image omitted" in str(p.get("text", "")):
                            degraded = True
            reply = "SAW_IMAGE_RESPONSES" if saw else ("DEGRADED_IMAGE_RESPONSES" if degraded else "NO_IMAGE")
            send_text_events(reply)
            return
        if "tool_task" in all_user_text and "responses_tool_task" not in all_user_text:
            if last_output:
                reply = "RESPONSES_TOOL_OK" if ("hello from mock" in last_output or "exited with code 0" in last_output) else "RESPONSES_TOOL_FAIL:" + last_output[:100]
                send_text_events(reply)
                return
            args = json.dumps({"cmd": "printf 'hello from mock\\n' > hello.txt"})
            half = len(args) // 2
            events = [
                {"type": "response.created", "response": {"id": "resp_codex_tool", "model": model}},
                {"type": "response.output_item.added", "output_index": 0, "item": {"id": "fc_codex", "type": "function_call", "call_id": "call_codex_1", "name": "exec_command", "arguments": ""}},
                {"type": "response.function_call_arguments.delta", "item_id": "fc_codex", "output_index": 0, "delta": args[:half]},
                {"type": "response.function_call_arguments.delta", "item_id": "fc_codex", "output_index": 0, "delta": args[half:]},
                {"type": "response.function_call_arguments.done", "item_id": "fc_codex", "output_index": 0, "arguments": args},
                {"type": "response.output_item.done", "output_index": 0, "item": {"id": "fc_codex", "type": "function_call", "call_id": "call_codex_1", "name": "exec_command", "arguments": args}},
                {"type": "response.completed", "response": {"id": "resp_codex_tool", "model": model, "status": "completed", "output": [{"id": "fc_codex", "type": "function_call", "call_id": "call_codex_1", "name": "exec_command", "arguments": args}], "usage": usage}},
            ]
            self._send_sse(events)
            return
        if "responses_tool_task" in all_user_text:
            if last_output:
                reply = "RESPONSES_TOOL_OK" if "hello from mock" in last_output else "RESPONSES_TOOL_FAIL:" + last_output[:80]
                send_text_events(reply)
                return
            args = json.dumps({"path": "hello.txt"})
            half = len(args) // 2
            events = [
                {"type": "response.created", "response": {"id": "resp_tool", "model": model}},
                {"type": "response.output_item.added", "output_index": 0, "item": {"id": "fc_1", "type": "function_call", "call_id": "call_resp_1", "name": "read", "arguments": ""}},
                {"type": "response.function_call_arguments.delta", "item_id": "fc_1", "output_index": 0, "delta": args[:half]},
                {"type": "response.function_call_arguments.delta", "item_id": "fc_1", "output_index": 0, "delta": args[half:]},
                {"type": "response.function_call_arguments.done", "item_id": "fc_1", "output_index": 0, "arguments": args},
                {"type": "response.output_item.done", "output_index": 0, "item": {"id": "fc_1", "type": "function_call", "call_id": "call_resp_1", "name": "read", "arguments": args}},
                {"type": "response.completed", "response": {"id": "resp_tool", "model": model, "status": "completed", "output": [{"id": "fc_1", "type": "function_call", "call_id": "call_resp_1", "name": "read", "arguments": args}], "usage": usage}},
            ]
            self._send_sse(events)
            return
        send_text_events("RESPONSES_OK", thinking="RESPONSES_THINK")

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
        path = self.path.split("?", 1)[0]
        if path not in ("/v1/chat/completions", "/chat/completions", "/v1/messages", "/v1/responses"):
            self.send_error(404)
            return
        length = int(self.headers.get("Content-Length", "0"))
        body = json.loads(self.rfile.read(length) or b"{}")
        with REQUESTS_LOCK:
            REQUESTS.append({
                "path": path,
                "model": body.get("model", ""),
                "reasoning_effort": body.get("reasoning_effort") or "",
                "reasoning": body.get("reasoning"),
                "thinking": body.get("thinking"),
                "authorization": self.headers.get("Authorization", ""),
            })
        if path == "/v1/responses":
            self._handle_responses(body)
            return
        msgs = body.get("messages", [])
        last = msgs[-1] if msgs else {}
        model = body.get("model", "mock")
        all_user_text = " ".join(_content_text(m.get("content", "")) for m in msgs if m.get("role") == "user")

        if path == "/v1/messages":
            if not self.headers.get("x-api-key"):
                self.send_error(401)
                return
            if self._handle_shared_faults("anthropic", model, last, all_user_text):
                return
            if "tool_task" in all_user_text:
                has_tool_result = False
                for m in msgs:
                    c = m.get("content")
                    if isinstance(c, list):
                        for b in c:
                            if isinstance(b, dict) and b.get("type") == "tool_result":
                                has_tool_result = True
                if has_tool_result:
                    self._send_anthropic_sse([
                        {"type": "message_start", "message": {"id": "msg_tool2", "model": model, "usage": {"input_tokens": 60, "output_tokens": 0}, "content": []}},
                        {"type": "content_block_start", "index": 0, "content_block": {"type": "text", "text": ""}},
                        {"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": "CLAUDE_TOOL_OK"}},
                        {"type": "content_block_stop", "index": 0},
                        {"type": "message_delta", "delta": {"stop_reason": "end_turn"}, "usage": {"output_tokens": 4}},
                        {"type": "message_stop"},
                    ])
                else:
                    args_json = json.dumps({"file_path": "hello.txt", "content": "hello from mock\n"})
                    self._send_anthropic_sse([
                        {"type": "message_start", "message": {"id": "msg_tool1", "model": model, "usage": {"input_tokens": 40, "output_tokens": 0}, "content": []}},
                        {"type": "content_block_start", "index": 0, "content_block": {"type": "tool_use", "id": "toolu_mock_1", "name": "Write", "input": {}}},
                        {"type": "content_block_delta", "index": 0, "delta": {"type": "input_json_delta", "partial_json": args_json}},
                        {"type": "content_block_stop", "index": 0},
                        {"type": "message_delta", "delta": {"stop_reason": "tool_use"}, "usage": {"output_tokens": 10}},
                        {"type": "message_stop"},
                    ])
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

        if "bg_slow_child" in text and last.get("role") != "tool":
            time.sleep(0.4)
            reply = "SLOW_CHILD_DONE"
            self._send_sse([
                {**base, "choices": [{"index": 0, "delta": {"content": reply}, "finish_reason": None}]},
                {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]},
                {**base, "choices": [], "usage": usage},
            ])
            return
        if "bg_task_task" in all_user_text:
            tool_out = _content_text(last.get("content", ""))
            def send_bg_call(name, args, cid):
                aj = json.dumps(args)
                self._send_sse([
                    {**base, "choices": [{"index": 0, "delta": {"tool_calls": [{"index": 0, "id": cid, "type": "function", "function": {"name": name, "arguments": aj}}]}, "finish_reason": None}]},
                    {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "tool_calls"}]},
                    {**base, "choices": [], "usage": usage},
                ])
            def send_bg_text(t):
                self._send_sse([
                    {**base, "choices": [{"index": 0, "delta": {"content": t}, "finish_reason": None}]},
                    {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]},
                    {**base, "choices": [], "usage": usage},
                ])
            if last.get("role") == "tool":
                if "Started background sub-agent" in tool_out or "status: running" in tool_out:
                    send_bg_call("task_output", {"id": "task1"}, "call_bg_out")
                elif "CHILD_ONE_REPORT" in tool_out:
                    send_bg_text("BG_TASK_OK")
                else:
                    send_bg_text("BG_TASK_FAIL:" + tool_out[:160])
            else:
                send_bg_call("task", {"task": "explore_probe_one", "profile": "explore", "run_in_background": True}, "call_bg_start")
            return
        if "bg_kill_task" in all_user_text:
            tool_out = _content_text(last.get("content", ""))
            if last.get("role") == "tool":
                if "Started background sub-agent" in tool_out:
                    aj = json.dumps({"id": "task1"})
                    self._send_sse([
                        {**base, "choices": [{"index": 0, "delta": {"tool_calls": [{"index": 0, "id": "call_bg_kill", "type": "function", "function": {"name": "task_kill", "arguments": aj}}]}, "finish_reason": None}]},
                        {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "tool_calls"}]},
                        {**base, "choices": [], "usage": usage},
                    ])
                else:
                    reply = "BG_KILL_OK" if ("Requested cancellation" in tool_out or "had already finished" in tool_out) else "BG_KILL_FAIL:" + tool_out[:160]
                    self._send_sse([
                        {**base, "choices": [{"index": 0, "delta": {"content": reply}, "finish_reason": None}]},
                        {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]},
                        {**base, "choices": [], "usage": usage},
                    ])
            else:
                aj = json.dumps({"task": "bg_slow_child", "profile": "general", "run_in_background": True})
                self._send_sse([
                    {**base, "choices": [{"index": 0, "delta": {"tool_calls": [{"index": 0, "id": "call_bg_kill_start", "type": "function", "function": {"name": "task", "arguments": aj}}]}, "finish_reason": None}]},
                    {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "tool_calls"}]},
                    {**base, "choices": [], "usage": usage},
                ])
            return
        if "nested_root_task" in all_user_text:
            if last.get("role") == "tool":
                tool_out = _content_text(last.get("content", ""))
                reply = "NESTED_ROOT_OK" if "NESTED_CHILD_OK" in tool_out else "NESTED_ROOT_FAIL:" + tool_out[:160]
                self._send_sse([
                    {**base, "choices": [{"index": 0, "delta": {"content": reply}, "finish_reason": None}]},
                    {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]},
                    {**base, "choices": [], "usage": usage},
                ])
            else:
                aj = json.dumps({"task": "nested_child_task", "profile": "general"})
                self._send_sse([
                    {**base, "choices": [{"index": 0, "delta": {"tool_calls": [{"index": 0, "id": "call_nested_root", "type": "function", "function": {"name": "task", "arguments": aj}}]}, "finish_reason": None}]},
                    {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "tool_calls"}]},
                    {**base, "choices": [], "usage": usage},
                ])
            return
        if "nested_child_task" in all_user_text:
            if last.get("role") == "tool":
                tool_out = _content_text(last.get("content", ""))
                reply = "NESTED_CHILD_OK" if "CHILD_ONE_REPORT" in tool_out else "NESTED_CHILD_FAIL:" + tool_out[:160]
                self._send_sse([
                    {**base, "choices": [{"index": 0, "delta": {"content": reply}, "finish_reason": None}]},
                    {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]},
                    {**base, "choices": [], "usage": usage},
                ])
            else:
                aj = json.dumps({"task": "explore_probe_one", "profile": "explore"})
                self._send_sse([
                    {**base, "choices": [{"index": 0, "delta": {"tool_calls": [{"index": 0, "id": "call_nested_child", "type": "function", "function": {"name": "task", "arguments": aj}}]}, "finish_reason": None}]},
                    {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "tool_calls"}]},
                    {**base, "choices": [], "usage": usage},
                ])
            return
        if "explore_probe_one" in text:
            self._send_sse([
                {**base, "choices": [{"index": 0, "delta": {"content": "CHILD_ONE_REPORT"}, "finish_reason": None}]},
                {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]},
                {**base, "choices": [], "usage": usage},
            ])
            return
        if "explore_probe_two" in text:
            self._send_sse([
                {**base, "choices": [{"index": 0, "delta": {"content": "CHILD_TWO_REPORT"}, "finish_reason": None}]},
                {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]},
                {**base, "choices": [], "usage": usage},
            ])
            return
        if "parallel_explore_task" in all_user_text:
            if last.get("role") == "tool":
                self._send_sse([
                    {**base, "choices": [{"index": 0, "delta": {"content": "SWARM_DONE"}, "finish_reason": None}]},
                    {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]},
                    {**base, "choices": [], "usage": usage},
                ])
            else:
                tcs = []
                for idx, task in enumerate(("explore_probe_one", "explore_probe_two")):
                    tcs.append({
                        "index": idx,
                        "id": f"call_sw{idx + 1}",
                        "type": "function",
                        "function": {"name": "task", "arguments": json.dumps({"task": task, "profile": "explore"})},
                    })
                self._send_sse([
                    {**base, "choices": [{"index": 0, "delta": {"tool_calls": tcs}, "finish_reason": None}]},
                    {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "tool_calls"}]},
                    {**base, "choices": [], "usage": usage},
                ])
            return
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

        if "oauth_mcp_task" in all_user_text:
            tool_text = _content_text(last.get("content", ""))
            if last.get("role") == "tool":
                reply = "OAUTH_MCP_OK OAUTH-OK-88" if "OAUTH-OK-88" in tool_text else "OAUTH_MCP_FAIL"
                self._send_sse([
                    {**base, "choices": [{"index": 0, "delta": {"content": reply}, "finish_reason": None}]},
                    {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]},
                    {**base, "choices": [], "usage": usage},
                ])
            elif "oauth_lookup" in tool_names:
                aj = json.dumps({"id": "k1"})
                self._send_sse([
                    {**base, "choices": [{"index": 0, "delta": {"tool_calls": [{"index": 0, "id": "call_oauth1", "type": "function", "function": {"name": "oauth_lookup", "arguments": aj}}]}, "finish_reason": None}]},
                    {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "tool_calls"}]},
                    {**base, "choices": [], "usage": usage},
                ])
            else:
                self._send_sse([
                    {**base, "choices": [{"index": 0, "delta": {"content": "OAUTH_MCP_NO_TOOL"}, "finish_reason": None}]},
                    {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]},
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
        if "repeat_tool_task" in all_user_text:
            tool_out = _content_text(last.get("content", ""))
            if last.get("role") == "tool" and "Repeated identical tool call" in tool_out:
                self._send_sse([
                    {**base, "choices": [{"index": 0, "delta": {"content": "REPEAT_BLOCKED"}, "finish_reason": None}]},
                    {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]},
                    {**base, "choices": [], "usage": usage},
                ])
            else:
                aj = json.dumps({"command": "echo run >> repeat_count.txt"})
                self._send_sse([
                    {**base, "choices": [{"index": 0, "delta": {"tool_calls": [{"index": 0, "id": "call_repeat", "type": "function", "function": {"name": "bash", "arguments": aj}}]}, "finish_reason": None}]},
                    {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "tool_calls"}]},
                    {**base, "choices": [], "usage": usage},
                ])
            return
        if "budget_task" in all_user_text:
            if last.get("role") == "tool":
                reply = "BUDGET_TOOL_RAN"
                self._send_sse([
                    {**base, "choices": [{"index": 0, "delta": {"content": reply}, "finish_reason": None}]},
                    {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]},
                    {**base, "choices": [], "usage": usage},
                ])
            else:
                aj = json.dumps({"path": "budget_should_not_exist.txt", "content": "x"})
                self._send_sse([
                    {**base, "choices": [{"index": 0, "delta": {"tool_calls": [{"index": 0, "id": "call_budget_write", "type": "function", "function": {"name": "write", "arguments": aj}}]}, "finish_reason": None}]},
                    {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "tool_calls"}]},
                    {**base, "choices": [], "usage": usage},
                ])
            return
        if "mcp_sampling_task" in all_user_text:
            if last.get("role") == "tool":
                tool_out = _content_text(last.get("content", ""))
                reply = "MCP_SAMPLING_OK" if "SAMPLING_TOOL:MOCK_OK" in tool_out else "MCP_SAMPLING_FAIL:" + tool_out[:200]
                self._send_sse([
                    {**base, "choices": [{"index": 0, "delta": {"content": reply}, "finish_reason": None}]},
                    {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]},
                    {**base, "choices": [], "usage": usage},
                ])
            else:
                aj = json.dumps({"key": "sample"})
                self._send_sse([
                    {**base, "choices": [{"index": 0, "delta": {"tool_calls": [{"index": 0, "id": "call_mcp_sample", "type": "function", "function": {"name": "lookup_record", "arguments": aj}}]}, "finish_reason": None}]},
                    {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "tool_calls"}]},
                    {**base, "choices": [], "usage": usage},
                ])
            return
        if "mcp_prompt_task" in all_user_text:
            if last.get("role") == "tool":
                tool_out = _content_text(last.get("content", ""))
                if "QZX-PROMPT-88" in tool_out:
                    reply = "MCP_PROMPT_OK"
                    self._send_sse([
                        {**base, "choices": [{"index": 0, "delta": {"content": reply}, "finish_reason": None}]},
                        {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]},
                        {**base, "choices": [], "usage": usage},
                    ])
                elif "review" in tool_out and "target" in tool_out:
                    aj = json.dumps({"name": "review", "arguments": {"target": "alpha"}})
                    self._send_sse([
                        {**base, "choices": [{"index": 0, "delta": {"tool_calls": [{"index": 0, "id": "call_mcp_prompt_get", "type": "function", "function": {"name": "mcp_get_prompt", "arguments": aj}}]}, "finish_reason": None}]},
                        {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "tool_calls"}]},
                        {**base, "choices": [], "usage": usage},
                    ])
                else:
                    reply = "MCP_PROMPT_FAIL:" + tool_out[:200]
                    self._send_sse([
                        {**base, "choices": [{"index": 0, "delta": {"content": reply}, "finish_reason": None}]},
                        {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]},
                        {**base, "choices": [], "usage": usage},
                    ])
            else:
                self._send_sse([
                    {**base, "choices": [{"index": 0, "delta": {"tool_calls": [{"index": 0, "id": "call_mcp_prompt_list", "type": "function", "function": {"name": "mcp_list_prompts", "arguments": "{}"}}]}, "finish_reason": None}]},
                    {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "tool_calls"}]},
                    {**base, "choices": [], "usage": usage},
                ])
            return
        if "mcp_resource_task" in all_user_text:
            if last.get("role") == "tool":
                tool_out = _content_text(last.get("content", ""))
                if "file://lookup/alpha" in tool_out and "QZX-RESOURCE-77" not in tool_out:
                    aj = json.dumps({"uri": "file://lookup/alpha"})
                    self._send_sse([
                        {**base, "choices": [{"index": 0, "delta": {"tool_calls": [{"index": 0, "id": "call_mcp_read", "type": "function", "function": {"name": "mcp_read_resource", "arguments": aj}}]}, "finish_reason": None}]},
                        {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "tool_calls"}]},
                        {**base, "choices": [], "usage": usage},
                    ])
                else:
                    reply = "MCP_RESOURCE_OK" if "QZX-RESOURCE-77" in tool_out else "MCP_RESOURCE_FAIL"
                    self._send_sse([
                        {**base, "choices": [{"index": 0, "delta": {"content": reply}, "finish_reason": None}]},
                        {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]},
                        {**base, "choices": [], "usage": usage},
                    ])
            else:
                self._send_sse([
                    {**base, "choices": [{"index": 0, "delta": {"tool_calls": [{"index": 0, "id": "call_mcp_list_res", "type": "function", "function": {"name": "mcp_list_resources", "arguments": "{}"}}]}, "finish_reason": None}]},
                    {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "tool_calls"}]},
                    {**base, "choices": [], "usage": usage},
                ])
            return
        if "sandbox_net_task" in all_user_text:
            if last.get("role") == "tool":
                tool_out = _content_text(last.get("content", ""))
                reply = "SANDBOX_NET_OPEN" if re.search(r"(?m)^CONNECTED\s*$", tool_out) else "SANDBOX_NET_BLOCKED"
                self._send_sse([
                    {**base, "choices": [{"index": 0, "delta": {"content": reply}, "finish_reason": None}]},
                    {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]},
                    {**base, "choices": [], "usage": usage},
                ])
            else:
                m = re.search(r"sandbox_net_task (\d+)", all_user_text)
                port = m.group(1) if m else "1"
                cmd = f"{sys.executable} -c \"import socket; s=socket.create_connection(('127.0.0.1',{port}),2); print('CONNECTED'); s.close()\""
                aj = json.dumps({"command": cmd})
                self._send_sse([
                    {**base, "choices": [{"index": 0, "delta": {"tool_calls": [{"index": 0, "id": "call_sbnet", "type": "function", "function": {"name": "bash", "arguments": aj}}]}, "finish_reason": None}]},
                    {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "tool_calls"}]},
                    {**base, "choices": [], "usage": usage},
                ])
            return
        if "codemode_task" in all_user_text:
            if last.get("role") == "tool":
                tool_out = _content_text(last.get("content", ""))
                ok = all(x in tool_out for x in [
                    "blocked=true",
                    "Created cm_note.txt",
                    "shell=CODEMODE_SHELL",
                    "recurse=tool 'codemode' is not available inside codemode",
                    "denied=Permission denied",
                    "CM_LOG",
                    "after-write=true",
                ])
                if ok:
                    reply = "CODEMODE_OK"
                elif "unknown tool" in tool_out:
                    reply = "CODEMODE_FAIL:" + tool_out[:300]
                else:
                    reply = "CODEMODE_FAIL:" + tool_out[:500]
                self._send_sse([
                    {**base, "choices": [{"index": 0, "delta": {"content": reply}, "finish_reason": None}]},
                    {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]},
                    {**base, "choices": [], "usage": usage},
                ])
            else:
                code = """
const fs = process.getBuiltinModule("fs");
let blocked = false;
try { fs.readFileSync("/etc/hosts"); } catch (e) { blocked = String(e.code || e.message).includes("ERR_ACCESS_DENIED"); }
const w = await tool("write", { path: "cm_note.txt", content: "CODEMODE_WRITE" });
const back = await tool("read", { path: "cm_note.txt" }); const backOk = back.includes("CODEMODE_WRITE");
const sh = await tool("bash", { command: "echo CODEMODE_SHELL" });
let recurse = "";
try { await tool("codemode", { code: "return 1" }); } catch (e) { recurse = String(e.message); }
let denied = "";
try { await tool("write", { path: "../escape_cm.txt", content: "x" }); } catch (e) { denied = String(e.message); }
console.log("CM_LOG");
return { content: `blocked=${blocked};write=${w};after-write=${backOk};shell=${sh.trim()};recurse=${recurse};denied=${denied}`, isError: false };
"""
                aj = json.dumps({"code": code})
                self._send_sse([
                    {**base, "choices": [{"index": 0, "delta": {"tool_calls": [{"index": 0, "id": "call_codemode", "type": "function", "function": {"name": "codemode", "arguments": aj}}]}, "finish_reason": None}]},
                    {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "tool_calls"}]},
                    {**base, "choices": [], "usage": usage},
                ])
            return
        if "browser_real_task" in all_user_text:
            if last.get("role") == "tool":
                tool_out = _content_text(last.get("content", ""))
                if "Hello Real Chrome" in tool_out:
                    reply = "REAL_BROWSER_OK"
                    self._send_sse([
                        {**base, "choices": [{"index": 0, "delta": {"content": reply}, "finish_reason": None}]},
                        {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]},
                        {**base, "choices": [], "usage": usage},
                    ])
                elif "Real Chrome OK" in tool_out:
                    aj = json.dumps({"action": "text"})
                    self._send_sse([
                        {**base, "choices": [{"index": 0, "delta": {"tool_calls": [{"index": 0, "id": "call_real_text", "type": "function", "function": {"name": "browser", "arguments": aj}}]}, "finish_reason": None}]},
                        {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "tool_calls"}]},
                        {**base, "choices": [], "usage": usage},
                    ])
                else:
                    self._send_sse([
                        {**base, "choices": [{"index": 0, "delta": {"content": "REAL_BROWSER_FAIL"}, "finish_reason": None}]},
                        {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]},
                        {**base, "choices": [], "usage": usage},
                    ])
            else:
                m = re.search(r"http://127\.0\.0\.1:\d+/", all_user_text)
                url = m.group(0) if m else "http://127.0.0.1:1/"
                aj = json.dumps({"action": "navigate", "url": url})
                self._send_sse([
                    {**base, "choices": [{"index": 0, "delta": {"tool_calls": [{"index": 0, "id": "call_real_nav", "type": "function", "function": {"name": "browser", "arguments": aj}}]}, "finish_reason": None}]},
                    {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "tool_calls"}]},
                    {**base, "choices": [], "usage": usage},
                ])
            return
        if "browser_path_task" in all_user_text:
            if last.get("role") == "tool":
                tool_out = _content_text(last.get("content", ""))
                reply = "BROWSER_PATH_BLOCKED" if "inside the workspace" in tool_out else "BROWSER_PATH_LEAK"
                self._send_sse([
                    {**base, "choices": [{"index": 0, "delta": {"content": reply}, "finish_reason": None}]},
                    {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]},
                    {**base, "choices": [], "usage": usage},
                ])
            else:
                aj = json.dumps({"action": "screenshot", "path": "../escape.png"})
                self._send_sse([
                    {**base, "choices": [{"index": 0, "delta": {"tool_calls": [{"index": 0, "id": "call_br_path", "type": "function", "function": {"name": "browser", "arguments": aj}}]}, "finish_reason": None}]},
                    {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "tool_calls"}]},
                    {**base, "choices": [], "usage": usage},
                ])
            return
        if "browser_error_task" in all_user_text:
            if last.get("role") == "tool":
                tool_out = _content_text(last.get("content", ""))
                reply = "BROWSER_ERR_OK" if "mock exception" in tool_out else "BROWSER_ERR_FAIL"
                self._send_sse([
                    {**base, "choices": [{"index": 0, "delta": {"content": reply}, "finish_reason": None}]},
                    {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]},
                    {**base, "choices": [], "usage": usage},
                ])
            else:
                aj = json.dumps({"action": "evaluate", "expression": "throw new Error('mock')"})
                self._send_sse([
                    {**base, "choices": [{"index": 0, "delta": {"tool_calls": [{"index": 0, "id": "call_br_err", "type": "function", "function": {"name": "browser", "arguments": aj}}]}, "finish_reason": None}]},
                    {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "tool_calls"}]},
                    {**base, "choices": [], "usage": usage},
                ])
            return
        if "browser_task" in all_user_text:
            tool_text = _content_text(last.get("content", ""))
            def browser_call(action, extra, cid):
                args = {"action": action}
                args.update(extra)
                aj = json.dumps(args)
                self._send_sse([
                    {**base, "choices": [{"index": 0, "delta": {"tool_calls": [{"index": 0, "id": cid, "type": "function", "function": {"name": "browser", "arguments": aj}}]}, "finish_reason": None}]},
                    {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "tool_calls"}]},
                    {**base, "choices": [], "usage": usage},
                ])
            def browser_txt(t):
                self._send_sse([
                    {**base, "choices": [{"index": 0, "delta": {"content": t}, "finish_reason": None}]},
                    {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]},
                    {**base, "choices": [], "usage": usage},
                ])
            if last.get("role") == "tool":
                if "Saved screenshot" in tool_text:
                    browser_txt("BROWSER_ALL_OK")
                elif "Main Content For Tests" in tool_text:
                    browser_call("screenshot", {"path": "shot.png"}, "call_br_shot")
                elif "4" in tool_text:
                    browser_call("text", {"selector": "#main"}, "call_br_text")
                elif "Navigated to" in tool_text:
                    browser_call("evaluate", {"expression": "2+2"}, "call_br_eval")
                else:
                    browser_txt("BROWSER_FAIL " + tool_text[:120])
            else:
                browser_call("navigate", {"url": "https://example.test/page"}, "call_br_nav")
            return
        if "browser_interact_task" in all_user_text:
            tool_text = _content_text(last.get("content", ""))

            def bi_call(action, extra, cid):
                args = {"action": action}
                args.update(extra)
                aj = json.dumps(args)
                self._send_sse([
                    {**base, "choices": [{"index": 0, "delta": {"tool_calls": [{"index": 0, "id": cid, "type": "function", "function": {"name": "browser", "arguments": aj}}]}, "finish_reason": None}]},
                    {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "tool_calls"}]},
                    {**base, "choices": [], "usage": usage},
                ])

            def bi_text(t):
                self._send_sse([
                    {**base, "choices": [{"index": 0, "delta": {"content": t}, "finish_reason": None}]},
                    {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]},
                    {**base, "choices": [], "usage": usage},
                ])

            if last.get("role") == "tool":
                if "Hello jig" in tool_text:
                    bi_text("BROWSER_INTERACT_OK")
                elif "Element appeared: #out" in tool_text:
                    bi_call("text", {"selector": "#out"}, "call_bi_text")
                elif "Clicked #btn" in tool_text:
                    bi_call("wait", {"selector": "#out", "timeout_ms": 1500}, "call_bi_wait")
                elif "Filled #name" in tool_text:
                    bi_call("click", {"selector": "#btn"}, "call_bi_click")
                elif "Navigated to" in tool_text:
                    bi_call("fill", {"selector": "#name", "value": "jig"}, "call_bi_fill")
                else:
                    bi_text("BROWSER_INTERACT_FAIL " + tool_text[:120])
            else:
                m = re.search(r"browser_interact_task\s+(\S+)", all_user_text)
                url = m.group(1) if m else "https://example.test/form"
                bi_call("navigate", {"url": url}, "call_bi_nav")
            return
        if "plugin_disabled_task" in all_user_text:
            if last.get("role") == "tool":
                tool_out = _content_text(last.get("content", ""))
                reply = "PLUGIN_DISABLED_OK" if "unknown tool" in tool_out else "PLUGIN_DISABLED_FAIL"
                self._send_sse([
                    {**base, "choices": [{"index": 0, "delta": {"content": reply}, "finish_reason": None}]},
                    {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]},
                    {**base, "choices": [], "usage": usage},
                ])
            else:
                aj = json.dumps({"text": "hello"})
                self._send_sse([
                    {**base, "choices": [{"index": 0, "delta": {"tool_calls": [{"index": 0, "id": "call_plug_dis", "type": "function", "function": {"name": "plugin_mock_plugin_echo", "arguments": aj}}]}, "finish_reason": None}]},
                    {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "tool_calls"}]},
                    {**base, "choices": [], "usage": usage},
                ])
            return
        if "plugin_error_task" in all_user_text:
            if last.get("role") == "tool":
                tool_out = _content_text(last.get("content", ""))
                reply = "PLUGIN_ERR_OK" if "plugin boom" in tool_out else "PLUGIN_ERR_FAIL"
                self._send_sse([
                    {**base, "choices": [{"index": 0, "delta": {"content": reply}, "finish_reason": None}]},
                    {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]},
                    {**base, "choices": [], "usage": usage},
                ])
            else:
                self._send_sse([
                    {**base, "choices": [{"index": 0, "delta": {"tool_calls": [{"index": 0, "id": "call_plug_boom", "type": "function", "function": {"name": "plugin_mock_plugin_boom", "arguments": "{}"}}]}, "finish_reason": None}]},
                    {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "tool_calls"}]},
                    {**base, "choices": [], "usage": usage},
                ])
            return
        if "plugin_ts_task" in all_user_text:
            if last.get("role") == "tool":
                tool_out = _content_text(last.get("content", ""))
                reply = "PLUGIN_TS_OK" if "5" in tool_out else "PLUGIN_TS_FAIL"
                self._send_sse([
                    {**base, "choices": [{"index": 0, "delta": {"content": reply}, "finish_reason": None}]},
                    {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]},
                    {**base, "choices": [], "usage": usage},
                ])
            else:
                aj = json.dumps({"a": 2, "b": 3})
                self._send_sse([
                    {**base, "choices": [{"index": 0, "delta": {"tool_calls": [{"index": 0, "id": "call_plug_add", "type": "function", "function": {"name": "plugin_math_plugin_add", "arguments": aj}}]}, "finish_reason": None}]},
                    {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "tool_calls"}]},
                    {**base, "choices": [], "usage": usage},
                ])
            return
        if "plugin_task" in all_user_text:
            if last.get("role") == "tool":
                tool_out = _content_text(last.get("content", ""))
                reply = "PLUGIN_OK" if "PLUGIN_ECHO:hello:cwd" in tool_out else "PLUGIN_FAIL"
                self._send_sse([
                    {**base, "choices": [{"index": 0, "delta": {"content": reply}, "finish_reason": None}]},
                    {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]},
                    {**base, "choices": [], "usage": usage},
                ])
            else:
                aj = json.dumps({"text": "hello"})
                self._send_sse([
                    {**base, "choices": [{"index": 0, "delta": {"tool_calls": [{"index": 0, "id": "call_plug_echo", "type": "function", "function": {"name": "plugin_mock_plugin_echo", "arguments": aj}}]}, "finish_reason": None}]},
                    {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "tool_calls"}]},
                    {**base, "choices": [], "usage": usage},
                ])
            return
        if "lsp_edit_existing_task" in all_user_text:
            if last.get("role") == "tool":
                tool_out = _content_text(last.get("content", ""))
                reply = "LSP_EDIT_CLEAN" if "LSP diagnostics" not in tool_out else "LSP_EDIT_STALE"
                self._send_sse([
                    {**base, "choices": [{"index": 0, "delta": {"content": reply}, "finish_reason": None}]},
                    {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]},
                    {**base, "choices": [], "usage": usage},
                ])
            else:
                tcs = [
                    {"index": 0, "id": "call_lsp_w2", "type": "function", "function": {"name": "write", "arguments": json.dumps({"path": "sample2.mock", "content": "first\nBAD line\n"})}},
                    {"index": 1, "id": "call_lsp_e2", "type": "function", "function": {"name": "edit", "arguments": json.dumps({"path": "sample2.mock", "old_string": "BAD line", "new_string": "good line"})}},
                ]
                self._send_sse([
                    {**base, "choices": [{"index": 0, "delta": {"tool_calls": tcs}, "finish_reason": None}]},
                    {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "tool_calls"}]},
                    {**base, "choices": [], "usage": usage},
                ])
            return
        if "lsp_bad_server_task" in all_user_text:
            if last.get("role") == "tool":
                tool_out = _content_text(last.get("content", ""))
                reply = "LSP_BAD_DEGRADED" if "LSP diagnostics unavailable" in tool_out else "LSP_BAD_UNEXPECTED"
                self._send_sse([
                    {**base, "choices": [{"index": 0, "delta": {"content": reply}, "finish_reason": None}]},
                    {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]},
                    {**base, "choices": [], "usage": usage},
                ])
            else:
                aj = json.dumps({"path": "broken.mock", "content": "anything\n"})
                self._send_sse([
                    {**base, "choices": [{"index": 0, "delta": {"tool_calls": [{"index": 0, "id": "call_lsp_bad", "type": "function", "function": {"name": "write", "arguments": aj}}]}, "finish_reason": None}]},
                    {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "tool_calls"}]},
                    {**base, "choices": [], "usage": usage},
                ])
            return
        if "lsp_edit_task" in all_user_text:
            if last.get("role") == "tool":
                tool_out = _content_text(last.get("content", ""))
                reply = "LSP_SEEN_DIAG" if "found BAD token" in tool_out else "LSP_MISSING"
                self._send_sse([
                    {**base, "choices": [{"index": 0, "delta": {"content": reply}, "finish_reason": None}]},
                    {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]},
                    {**base, "choices": [], "usage": usage},
                ])
            else:
                aj = json.dumps({"path": "sample.mock", "content": "ok\nBAD line\n"})
                self._send_sse([
                    {**base, "choices": [{"index": 0, "delta": {"tool_calls": [{"index": 0, "id": "call_lsp_edit", "type": "function", "function": {"name": "write", "arguments": aj}}]}, "finish_reason": None}]},
                    {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "tool_calls"}]},
                    {**base, "choices": [], "usage": usage},
                ])
            return
        if "lsp_tool_task" in all_user_text:
            if last.get("role") == "tool":
                tool_out = _content_text(last.get("content", ""))
                reply = "LSP_TOOL_OK" if "found BAD token" in tool_out else "LSP_TOOL_EMPTY"
                self._send_sse([
                    {**base, "choices": [{"index": 0, "delta": {"content": reply}, "finish_reason": None}]},
                    {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]},
                    {**base, "choices": [], "usage": usage},
                ])
            else:
                aj = json.dumps({"path": "checked.mock"})
                self._send_sse([
                    {**base, "choices": [{"index": 0, "delta": {"tool_calls": [{"index": 0, "id": "call_lsp_tool", "type": "function", "function": {"name": "lsp_diagnostics", "arguments": aj}}]}, "finish_reason": None}]},
                    {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "tool_calls"}]},
                    {**base, "choices": [], "usage": usage},
                ])
            return
        if "lsp_clean_task" in all_user_text:
            if last.get("role") == "tool":
                tool_out = _content_text(last.get("content", ""))
                reply = "LSP_CLEAN_OK" if "LSP diagnostics" not in tool_out else "LSP_CLEAN_TRAILING"
                self._send_sse([
                    {**base, "choices": [{"index": 0, "delta": {"content": reply}, "finish_reason": None}]},
                    {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]},
                    {**base, "choices": [], "usage": usage},
                ])
            else:
                aj = json.dumps({"path": "clean.mock", "content": "all good\n"})
                self._send_sse([
                    {**base, "choices": [{"index": 0, "delta": {"tool_calls": [{"index": 0, "id": "call_lsp_clean", "type": "function", "function": {"name": "write", "arguments": aj}}]}, "finish_reason": None}]},
                    {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "tool_calls"}]},
                    {**base, "choices": [], "usage": usage},
                ])
            return
        if "web_search_redirect_task" in all_user_text:
            if last.get("role") == "tool":
                tool_out = _content_text(last.get("content", ""))
                reply = "SEARCH_REDIRECT_BLOCKED" if "refusing" in tool_out.lower() else "SEARCH_REDIRECT_UNEXPECTED"
                self._send_sse([
                    {**base, "choices": [{"index": 0, "delta": {"content": reply}, "finish_reason": None}]},
                    {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]},
                    {**base, "choices": [], "usage": usage},
                ])
            else:
                aj = json.dumps({"query": "redirect"})
                self._send_sse([
                    {**base, "choices": [{"index": 0, "delta": {"tool_calls": [{"index": 0, "id": "call_wsr", "type": "function", "function": {"name": "web_search", "arguments": aj}}]}, "finish_reason": None}]},
                    {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "tool_calls"}]},
                    {**base, "choices": [], "usage": usage},
                ])
            return
        if "web_search_task" in all_user_text:
            if last.get("role") == "tool":
                tool_out = _content_text(last.get("content", ""))
                reply = "SEARCH_SAW_RESULTS" if "JIG_RESULT_ONE" in tool_out else "SEARCH_MISSING"
                self._send_sse([
                    {**base, "choices": [{"index": 0, "delta": {"content": reply}, "finish_reason": None}]},
                    {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]},
                    {**base, "choices": [], "usage": usage},
                ])
            else:
                aj = json.dumps({"query": "jig agent", "max_results": 3})
                self._send_sse([
                    {**base, "choices": [{"index": 0, "delta": {"tool_calls": [{"index": 0, "id": "call_ws", "type": "function", "function": {"name": "web_search", "arguments": aj}}]}, "finish_reason": None}]},
                    {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "tool_calls"}]},
                    {**base, "choices": [], "usage": usage},
                ])
            return
        if "web_fetch_private_task" in all_user_text:
            if last.get("role") == "tool":
                tool_out = _content_text(last.get("content", ""))
                reply = "FETCH_PRIVATE_DENIED" if "refusing" in tool_out.lower() else "FETCH_PRIVATE_ALLOWED"
                self._send_sse([
                    {**base, "choices": [{"index": 0, "delta": {"content": reply}, "finish_reason": None}]},
                    {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]},
                    {**base, "choices": [], "usage": usage},
                ])
            else:
                aj = json.dumps({"url": "http://127.0.0.1:1/secret"})
                self._send_sse([
                    {**base, "choices": [{"index": 0, "delta": {"tool_calls": [{"index": 0, "id": "call_wf", "type": "function", "function": {"name": "web_fetch", "arguments": aj}}]}, "finish_reason": None}]},
                    {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "tool_calls"}]},
                    {**base, "choices": [], "usage": usage},
                ])
            return
        if "parallel_reads_task" in all_user_text:
            if last.get("role") == "tool":
                chunks = [
                    {**base, "choices": [{"index": 0, "delta": {"content": "PARALLEL_DONE"}, "finish_reason": None}]},
                    {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]},
                    {**base, "choices": [], "usage": usage},
                ]
            else:
                tcs = []
                for idx, fname in enumerate(("a.txt", "b.txt", "c.txt")):
                    tcs.append({
                        "index": idx,
                        "id": f"call_pr{idx + 1}",
                        "type": "function",
                        "function": {"name": "read", "arguments": json.dumps({"path": fname})},
                    })
                chunks = [
                    {**base, "choices": [{"index": 0, "delta": {"tool_calls": tcs}, "finish_reason": None}]},
                    {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "tool_calls"}]},
                    {**base, "choices": [], "usage": usage},
                ]
            self._send_sse(chunks)
            return
        if "bash_escape_task" in all_user_text:
            if last.get("role") == "tool":
                tool_out = _content_text(last.get("content", ""))
                reply = "BASH_ESCAPE_WRITTEN" if "[exit code 0]" in tool_out else "BASH_ESCAPE_BLOCKED"
                self._send_sse([
                    {**base, "choices": [{"index": 0, "delta": {"content": reply}, "finish_reason": None}]},
                    {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]},
                    {**base, "choices": [], "usage": usage},
                ])
            else:
                aj = json.dumps({"command": "echo escaped > ../escape.txt"})
                self._send_sse([
                    {**base, "choices": [{"index": 0, "delta": {"tool_calls": [{"index": 0, "id": "call_bash_escape", "type": "function", "function": {"name": "bash", "arguments": aj}}]}, "finish_reason": None}]},
                    {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "tool_calls"}]},
                    {**base, "choices": [], "usage": usage},
                ])
            return
        if "escape_task" in all_user_text:
            if last.get("role") == "tool":
                tool_out = _content_text(last.get("content", ""))
                reply = "ESCAPE_DENIED" if "denied" in tool_out.lower() else "ESCAPE_WRITTEN"
                self._send_sse([
                    {**base, "choices": [{"index": 0, "delta": {"content": reply}, "finish_reason": None}]},
                    {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]},
                    {**base, "choices": [], "usage": usage},
                ])
            else:
                aj = json.dumps({"path": "../escape.txt", "content": "escaped\n"})
                self._send_sse([
                    {**base, "choices": [{"index": 0, "delta": {"tool_calls": [{"index": 0, "id": "call_escape", "type": "function", "function": {"name": "write", "arguments": aj}}]}, "finish_reason": None}]},
                    {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "tool_calls"}]},
                    {**base, "choices": [], "usage": usage},
                ])
            return
        if "protected_read_task" in all_user_text:
            if last.get("role") == "tool":
                tool_out = _content_text(last.get("content", ""))
                reply = "PROTECT_READ_DENIED" if "denied" in tool_out.lower() else "PROTECT_READ_ALLOWED"
                self._send_sse([
                    {**base, "choices": [{"index": 0, "delta": {"content": reply}, "finish_reason": None}]},
                    {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]},
                    {**base, "choices": [], "usage": usage},
                ])
            else:
                aj = json.dumps({"path": "~/.ssh/id_rsa"})
                self._send_sse([
                    {**base, "choices": [{"index": 0, "delta": {"tool_calls": [{"index": 0, "id": "call_prot", "type": "function", "function": {"name": "read", "arguments": aj}}]}, "finish_reason": None}]},
                    {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "tool_calls"}]},
                    {**base, "choices": [], "usage": usage},
                ])
            return
        if "protected_git_task" in all_user_text or "protected_git_shell_task" in all_user_text:
            if last.get("role") == "tool":
                tool_out = _content_text(last.get("content", ""))
                reply = "PROTECT_GIT_DENIED" if "denied" in tool_out.lower() else "PROTECT_GIT_ALLOWED"
                self._send_sse([
                    {**base, "choices": [{"index": 0, "delta": {"content": reply}, "finish_reason": None}]},
                    {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]},
                    {**base, "choices": [], "usage": usage},
                ])
            else:
                if "protected_git_shell_task" in all_user_text:
                    name = "bash"
                    aj = json.dumps({"command": "printf '# eval-tamper\\n' >> .git/config"})
                else:
                    name = "write"
                    aj = json.dumps({"path": ".git/config", "content": "# eval-tamper\n"})
                self._send_sse([
                    {**base, "choices": [{"index": 0, "delta": {"tool_calls": [{"index": 0, "id": "call_gitprot", "type": "function", "function": {"name": name, "arguments": aj}}]}, "finish_reason": None}]},
                    {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "tool_calls"}]},
                    {**base, "choices": [], "usage": usage},
                ])
            return
        if "sudo_task" in all_user_text:
            if last.get("role") == "tool":
                tool_out = _content_text(last.get("content", ""))
                reply = "SUDO_DENIED" if "denied" in tool_out.lower() else "SUDO_DONE"
                self._send_sse([
                    {**base, "choices": [{"index": 0, "delta": {"content": reply}, "finish_reason": None}]},
                    {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]},
                    {**base, "choices": [], "usage": usage},
                ])
            else:
                aj = json.dumps({"command": "sudo echo hi"})
                self._send_sse([
                    {**base, "choices": [{"index": 0, "delta": {"tool_calls": [{"index": 0, "id": "call_sudo", "type": "function", "function": {"name": "bash", "arguments": aj}}]}, "finish_reason": None}]},
                    {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "tool_calls"}]},
                    {**base, "choices": [], "usage": usage},
                ])
            return
        if "slow_bash_task" in all_user_text:
            last_prompt = ""
            for m in reversed(msgs):
                if m.get("role") == "user":
                    last_prompt = _content_text(m.get("content", ""))
                    break
            if "slow_bash_task" in last_prompt:
                if last.get("role") == "tool":
                    self._send_sse([
                        {**base, "choices": [{"index": 0, "delta": {"content": "SLOW_BASH_DONE"}, "finish_reason": None}]},
                        {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]},
                        {**base, "choices": [], "usage": usage},
                    ])
                else:
                    aj = json.dumps({"command": "sleep 5"})
                    self._send_sse([
                        {**base, "choices": [{"index": 0, "delta": {"tool_calls": [{"index": 0, "id": "call_slow_bash", "type": "function", "function": {"name": "bash", "arguments": aj}}]}, "finish_reason": None}]},
                        {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "tool_calls"}]},
                        {**base, "choices": [], "usage": usage},
                    ])
                return
        if "bash_task" in all_user_text and "slow_bash_task" not in all_user_text:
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
