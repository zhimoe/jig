#!/usr/bin/env python3
"""Offline end-to-end tests for jig against a deterministic mock LLM server.

Covers: CLI help/version/unknown flags, JSONL and single-JSON headless runs,
the tool loop, session persistence, RPC, ACP, HTTP/SSE server, and the TUI
over a real PTY. No network or API key is required.

Usage: python3 tests/e2e.py [path-to-jig]
"""
from __future__ import annotations

import json
import os
import pty
import re
import select
import shutil
import signal
import socket
import struct
import subprocess
import sys
import tempfile
import termios
import threading
import queue
import time
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
BIN = Path(sys.argv[1]) if len(sys.argv) > 1 else ROOT / "zig-out" / "bin" / "jig"


def _content_text(content) -> str:
    if isinstance(content, str):
        return content
    if isinstance(content, list):
        return " ".join(str(b.get("text", "")) for b in content if isinstance(b, dict))
    return ""


VERIFY_CALLS = {"n": 0}
PORT = 0


class MockHandler(BaseHTTPRequestHandler):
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
            if self.wfile.closed:
                return
            try:
                self.wfile.write(("data: " + json.dumps(ev) + "\n\n").encode())
                self.wfile.flush()
            except (BrokenPipeError, ConnectionResetError, OSError):
                return
        try:
            self.wfile.write(b"data: [DONE]\n\n")
            self.wfile.flush()
        except OSError:
            pass

    def do_POST(self):
        if self.path not in ("/v1/chat/completions", "/chat/completions", "/v1/messages"):
            self.send_error(404)
            return
        length = int(self.headers.get("Content-Length", "0"))
        body = json.loads(self.rfile.read(length) or b"{}")
        if self.path == "/v1/messages":
            if not self.headers.get("x-api-key"):
                self.send_error(401)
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
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Connection", "close")
            self.end_headers()
            for ev in events:
                self.wfile.write(("event: " + ev["type"] + "\ndata: " + json.dumps(ev) + "\n\n").encode())
                self.wfile.flush()
            return
        msgs = body.get("messages", [])
        last = msgs[-1] if msgs else {}
        text = _content_text(last.get("content", ""))
        model = body.get("model", "mock")
        if model == "bad-model":
            payload = json.dumps({"error": {"message": "Model Not Exist"}}).encode()
            self.send_response(400)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(payload)))
            self.end_headers()
            self.wfile.write(payload)
            return
        usage = {"prompt_tokens": 100, "completion_tokens": 12, "prompt_tokens_details": {"cached_tokens": 20}}
        base = {"id": "chatcmpl-mock", "object": "chat.completion.chunk", "model": model}
        sys_text = _content_text(msgs[0].get("content", "")) if msgs else ""
        all_user_text = " ".join(_content_text(m.get("content", "")) for m in msgs if m.get("role") == "user")
        tool_names = {t.get("function", {}).get("name") for t in body.get("tools", []) if isinstance(t, dict)}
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


def free_port() -> int:
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    port = s.getsockname()[1]
    s.close()
    return port


def env_for(agent_dir: Path) -> dict:
    env = os.environ.copy()
    env.pop("DEEPSEEK_API_KEY", None)
    env["NO_COLOR"] = "1"
    env["TERM"] = "dumb"
    return env


def base_args(agent_dir: Path, base_url: str, model: str = "mock-model") -> list[str]:
    return [str(BIN), "--agent-dir", str(agent_dir), "--provider", "deepseek", "-m", model,
            "--base-url", base_url, "--api-key", "test-key", "--thinking", "high",
            "--no-mcp", "--no-skills"]


def run(cmd, cwd, env, timeout=30, input=None):
    return subprocess.run(cmd, cwd=cwd, env=env, input=input, capture_output=True, text=True, timeout=timeout)


def test_cli_basics(tmp: Path, base: str, env: dict):
    r = run([str(BIN), "--version"], tmp, env)
    assert r.returncode == 0 and "jig" in (r.stdout + r.stderr), r.stderr
    r = run([str(BIN), "--help"], tmp, env)
    assert r.returncode == 0 and "Usage:" in r.stdout and len(r.stdout) > 200
    for needle in ["--max-cost", "--no-context-files", "--resume", "--token", "jig help [command]", "JIG_SERVE_TOKEN"]:
        assert needle in r.stdout, f"help missing {needle}"
    r = run([str(BIN), "help", "serve"], tmp, env)
    assert r.returncode == 0 and "HTTP API" in r.stdout and "--token" in r.stdout, r.stdout
    r = run([str(BIN), "serve", "--help"], tmp, env)
    assert r.returncode == 0 and "HTTP API" in r.stdout, r.stdout
    r = run([str(BIN), "help", "audit"], tmp, env)
    assert r.returncode == 0 and "audit" in r.stdout.lower(), r.stdout
    r = run([str(BIN), "-p", "hi", "--nope"], tmp, env)
    assert r.returncode == 2 and "unknown" in (r.stdout + r.stderr).lower()
    print("PASS cli basics")


def test_auth(tmp: Path, env: dict):
    ad = tmp / "agent_auth"; ad.mkdir()
    w = tmp / "work_auth"; w.mkdir()
    secret = "sk-unit-test-secret-0123456789"
    r = run([str(BIN), "auth", "login", "deepseek", "--api-key", secret, "--model", "deepseek/deepseek-flash",
             "--thinking", "high", "--agent-dir", str(ad)], w, env)
    assert r.returncode == 0 and "Saved" in r.stdout, r.stdout + r.stderr
    authp = ad / "auth.json"
    data = json.loads(authp.read_text())
    assert data["deepseek"]["key"] == secret, data
    if os.name != "nt":
        assert (authp.stat().st_mode & 0o777) == 0o600, oct(authp.stat().st_mode & 0o777)
    cfg = json.loads((ad / "config.json").read_text())
    assert cfg["provider"] == "deepseek" and cfg["model"] == "deepseek/deepseek-flash" and cfg["effort"] == "high", cfg
    r = run([str(BIN), "auth", "check", "deepseek", "--json", "--agent-dir", str(ad)], w, env)
    assert r.returncode == 0, r.stdout + r.stderr
    obj = json.loads(r.stdout)
    assert obj["provider"] == "deepseek" and obj["status"] == "ready" and obj["source"] == "auth.json", obj
    r = run([str(BIN), "auth", "status", "--agent-dir", str(ad)], w, env)
    assert r.returncode == 0 and "deepseek/deepseek-flash" in r.stdout and "ready" in r.stdout, r.stdout
    r = run([str(BIN), "auth", "list", "--agent-dir", str(ad)], w, env)
    assert r.returncode == 0 and "deepseek" in r.stdout and secret not in r.stdout, r.stdout
    r = run([str(BIN), "auth", "logout", "deepseek", "--agent-dir", str(ad)], w, env)
    assert r.returncode == 0 and "Removed" in r.stdout, r.stdout
    r = run([str(BIN), "auth", "check", "deepseek", "--agent-dir", str(ad)], w, env)
    assert r.returncode == 1 and "not_ready" in r.stdout, r.stdout
    env2 = env.copy(); env2["DEEPSEEK_API_KEY"] = "sk-env-key-abcdefghij"
    r = run([str(BIN), "auth", "check", "deepseek", "--json", "--agent-dir", str(ad)], w, env2)
    assert r.returncode == 0 and "environment" in json.loads(r.stdout)["source"], r.stdout
    # Interactive login over a PTY: default provider, hidden API key prompt.
    master, slave = pty.openpty()
    p = subprocess.Popen([str(BIN), "auth", "login", "--agent-dir", str(ad)], cwd=w, env=env,
                         stdin=slave, stdout=slave, stderr=slave, close_fds=True)
    os.close(slave)
    buf = b""
    def drain(t):
        nonlocal buf
        end = time.time() + t
        while time.time() < end:
            rdy, _, _ = select.select([master], [], [], 0.05)
            if rdy:
                try: chunk = os.read(master, 65536)
                except OSError: break
                if not chunk: break
                buf += chunk
    drain(0.8)
    assert b"Select provider:" in buf and b"Choice [1-8]" in buf, buf
    os.write(master, b"\r")
    deadline = time.time() + 4
    while time.time() < deadline and b"API key" not in buf:
        drain(0.2)
    assert b"API key" in buf, buf
    os.write(master, b"sk-interactive-secret-987654321\r")
    deadline = time.time() + 4
    while time.time() < deadline and p.poll() is None:
        drain(0.2)
    if p.poll() is None:
        p.kill(); raise AssertionError("interactive auth login did not exit: " + repr(buf[-300:]))
    assert p.returncode == 0, buf[-400:]
    assert b"sk-interactive-secret-987654321" not in buf, "API key was echoed in terminal output"
    d = json.loads((ad / "auth.json").read_text())
    assert d["deepseek"]["key"] == "sk-interactive-secret-987654321", d
    print("PASS auth login/logout/check/status/list")


def test_headless(tmp: Path, base: str, env: dict):
    w = tmp / "work"; w.mkdir()
    ad = tmp / "agent"; ad.mkdir()
    # JSONL simple
    r = run(base_args(ad, base) + ["--no-session", "--mode", "json", "-p", "say hi"], w, env)
    assert r.returncode == 0, r.stderr
    events = [json.loads(l) for l in r.stdout.splitlines() if l.strip()]
    turns = [e for e in events if e["type"] == "turn_end"]
    assert turns and turns[-1]["message"]["usage"]["output"] == 12
    ends = [e for e in events if e["type"] == "agent_end"]
    assert ends and ends[-1]["finalText"] == "MOCK_OK"
    # single JSON
    r = run(base_args(ad, base) + ["--no-session", "--json", "-p", "say hi"], w, env)
    assert r.returncode == 0, r.stderr
    obj = json.loads(r.stdout)
    assert obj["output"] == "MOCK_OK" and obj["trace"]["steps"] == 1
    # bad model
    r = run(base_args(ad, base, "bad-model") + ["--no-session", "--mode", "json", "-p", "hi"], w, env)
    assert r.returncode != 0 and ("400" in (r.stderr + r.stdout) or "model" in (r.stderr + r.stdout).lower())
    # workspace context files load by default and can be disabled
    (w / "AGENTS.md").write_text("SECRET_CONTEXT_XYZ\n")
    r = run(base_args(ad, base) + ["--no-session", "--json", "-p", "context_task"], w, env)
    assert r.returncode == 0 and json.loads(r.stdout)["output"] == "SAW_CONTEXT", r.stdout
    r = run(base_args(ad, base) + ["--no-session", "--json", "--no-context-files", "-p", "context_task"], w, env)
    assert r.returncode == 0 and json.loads(r.stdout)["output"] == "NO_CONTEXT", r.stdout
    print("PASS headless text/json/error")


def test_tool_loop_and_session(tmp: Path, base: str, env: dict):
    w = tmp / "work2"; w.mkdir()
    ad = tmp / "agent2"; ad.mkdir()
    r = run(base_args(ad, base) + ["--no-session", "--mode", "json", "-p", "tool_task"], w, env)
    assert r.returncode == 0, r.stderr
    assert (w / "hello.txt").read_text() == "hello from mock\n"
    events = [json.loads(l) for l in r.stdout.splitlines() if l.strip()]
    assert [e["type"] for e in events if e["type"].startswith("tool_")] == ["tool_execution_start", "tool_execution_end"]
    assert events[-1]["finalText"].startswith("Done writing")
    # Session persistence + resume
    r = run(base_args(ad, base) + ["--mode", "json", "-p", "first"], w, env)
    assert r.returncode == 0, r.stderr
    sessions = list((ad / "sessions").glob("*.json"))
    assert len(sessions) == 1
    s = json.loads(sessions[0].read_text())
    assert len(s["messages"]) == 2 and s["title"] == "first"
    r = run(base_args(ad, base) + ["-c", "--mode", "json", "-p", "second"], w, env)
    assert r.returncode == 0, r.stderr
    events = [json.loads(l) for l in r.stdout.splitlines() if l.strip()]
    assert [e["type"] for e in events].count("turn_end") == 1
    s2 = json.loads(sessions[0].read_text())
    assert len(s2["messages"]) == 4
    # Audit log written for non-ephemeral runs
    assert (ad / "audit" / "audit.log").exists() or (ad / "audit.log").exists()
    r = run([str(BIN), "sessions", "--agent-dir", str(ad)], w, env)
    assert r.returncode == 0 and s["id"] in r.stdout
    r = run([str(BIN), "audit", "verify", "--agent-dir", str(ad)], w, env)
    assert r.returncode == 0 and "OK" in r.stdout, r.stdout + r.stderr
    r = run([str(BIN), "doctor", "--agent-dir", str(ad)], w, env)
    assert r.returncode == 0 and "jig 0.1.0" in r.stdout and "audit: ok" in r.stdout, r.stdout
    log_path = ad / "audit" / "audit.log"
    tampered = w / "tampered.log"
    tampered.write_text(log_path.read_text().replace('"event":"turn_start"', '"event":"tampered"', 1))
    r = run([str(BIN), "audit", "verify", str(tampered)], w, env)
    assert r.returncode == 1 and "BROKEN" in r.stderr, r.stdout + r.stderr
    print("PASS tool loop, sessions, audit, doctor")


def test_rpc(tmp: Path, base: str, env: dict):
    w = tmp / "work3"; w.mkdir(); ad = tmp / "agent3"; ad.mkdir()
    p = subprocess.Popen(base_args(ad, base) + ["--yolo", "--no-session", "--mode", "rpc"], cwd=w, env=env,
                         stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    def send(o):
        p.stdin.write(json.dumps(o) + "\n"); p.stdin.flush()
    q = queue.Queue()
    threading.Thread(target=lambda: [q.put(l) for l in p.stdout], daemon=True).start()
    def read_until(pred, timeout=20):
        end = time.time() + timeout
        got = []
        while time.time() < end:
            try:
                line = q.get(timeout=max(0.05, end - time.time()))
            except queue.Empty:
                break
            e = json.loads(line); got.append(e)
            if pred(e): return e, got
        raise AssertionError(f"rpc timeout; got {got[-3:]}")
    send({"id": 1, "method": "initialize", "params": {}})
    e, _ = read_until(lambda e: e.get("id") == 1)
    assert e["result"]["name"] == "jig"
    send({"id": 2, "method": "prompt", "params": {"text": "tool_task"}})
    e, got = read_until(lambda e: e.get("type") == "response" and e.get("id") == 2)
    assert e["result"]["stop_reason"] == "end_turn"
    assert (w / "hello.txt").read_text() == "hello from mock\n"
    assert any(x.get("type") == "event" and x["event"]["type"] == "tool_end" for x in got)
    send({"id": 3, "method": "shutdown"}); p.wait(timeout=5)
    assert p.returncode == 0
    print("PASS rpc")


def test_acp(tmp: Path, base: str, env: dict):
    w = tmp / "work4"; w.mkdir(); ad = tmp / "agent4"; ad.mkdir()
    p = subprocess.Popen(base_args(ad, base) + ["--no-session", "--mode", "acp"], cwd=w, env=env,
                         stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    def send(o): p.stdin.write(json.dumps(o) + "\n"); p.stdin.flush()
    q = queue.Queue()
    threading.Thread(target=lambda: [q.put(l) for l in p.stdout], daemon=True).start()
    def read_until(pred, timeout=20):
        end = time.time() + timeout
        while time.time() < end:
            try:
                line = q.get(timeout=max(0.05, end - time.time()))
            except queue.Empty:
                break
            e = json.loads(line)
            if pred(e): return e
        raise AssertionError("acp timeout")
    send({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": 1, "clientCapabilities": {}}})
    read_until(lambda e: e.get("id") == 1)
    send({"jsonrpc": "2.0", "id": 2, "method": "session/new", "params": {"cwd": str(w), "mcpServers": []}})
    sid = read_until(lambda e: e.get("id") == 2)["result"]["sessionId"]
    send({"jsonrpc": "2.0", "id": 3, "method": "session/prompt", "params": {"sessionId": sid, "prompt": [{"type": "text", "text": "hi"}]}})
    res = read_until(lambda e: e.get("id") == 3)
    assert res["result"]["stopReason"] == "end_turn"
    send({"jsonrpc": "2.0", "id": 4, "method": "shutdown", "params": {}}); p.wait(timeout=5)
    print("PASS acp")


def test_server(tmp: Path, base: str, env: dict):
    w = tmp / "work5"; w.mkdir(); ad = tmp / "agent5"; ad.mkdir()
    port = free_port()
    p = subprocess.Popen(base_args(ad, base) + ["serve", "--port", str(port), "--yolo"], cwd=w, env=env,
                         stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    try:
        url = f"http://127.0.0.1:{port}"
        for _ in range(50):
            try:
                with urllib.request.urlopen(url + "/api/health", timeout=1) as r:
                    if r.status == 200: break
            except Exception:
                time.sleep(0.1)
        health = json.loads(urllib.request.urlopen(url + "/api/health", timeout=3).read())
        assert health["ok"]
        with urllib.request.urlopen(url + "/", timeout=3) as r:
            html = r.read().decode()
            assert "jig" in html and "New session" in html
        req = urllib.request.Request(url + "/api/sessions", data=b"{}", headers={"Content-Type": "application/json"}, method="POST")
        sess = json.loads(urllib.request.urlopen(req, timeout=5).read())
        sid = sess["id"]
        req = urllib.request.Request(f"{url}/api/sessions/{sid}/prompt", data=json.dumps({"text": "tool_task"}).encode(), headers={"Content-Type": "application/json"}, method="POST")
        assert json.loads(urllib.request.urlopen(req, timeout=5).read())["ok"]
        # Read SSE until agent_end or timeout.
        sreq = urllib.request.Request(f"{url}/api/sessions/{sid}/events?after=0")
        done = False
        with urllib.request.urlopen(sreq, timeout=15) as r:
            deadline = time.time() + 10
            buf = b""
            while time.time() < deadline and not done:
                chunk = r.read1(4096) if hasattr(r, "read1") else r.read(1024)
                if not chunk: break
                buf += chunk
                if b'"agent_end"' in buf:
                    done = True
        assert done, buf[-500:]
        assert '"tool_end"' in buf.decode() and "hello.txt" in buf.decode() + (w / "hello.txt").read_text()
        assert (w / "hello.txt").read_text() == "hello from mock\n"
        # permission/mode endpoints
        req = urllib.request.Request(f"{url}/api/sessions/{sid}/mode", data=b'{"mode":"auto"}', headers={"Content-Type": "application/json"}, method="POST")
        assert json.loads(urllib.request.urlopen(req, timeout=5).read())["mode"] == "auto"
        print("PASS http/sse server")
    finally:
        p.terminate()
        try: p.wait(timeout=3)
        except Exception: p.kill()


def test_tui(tmp: Path, base: str, env: dict):
    w = tmp / "work6"; w.mkdir(); ad = tmp / "agent6"; ad.mkdir()
    master, slave = pty.openpty()
    import fcntl
    fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 44, 100, 0, 0))
    tenv = env.copy(); tenv["TERM"] = "xterm-256color"; tenv.pop("NO_COLOR", None)
    p = subprocess.Popen(base_args(ad, base) + ["--yolo", "--no-session"], cwd=w, env=tenv,
                         stdin=slave, stdout=slave, stderr=slave, close_fds=True)
    os.close(slave)
    buf = b""
    def drain(t):
        nonlocal buf
        end = time.time() + t
        while time.time() < end:
            r, _, _ = select.select([master], [], [], 0.05)
            if r:
                try: data = os.read(master, 65536)
                except OSError: break
                if not data: break
                buf += data
    drain(1.2)
    assert b"jig" in buf
    assert b"Shortcuts" in buf and "◈ jig".encode() in buf and b"native coding agent" in buf, buf[-700:]
    os.write(master, b"/help\r")
    deadline = time.time() + 4
    while time.time() < deadline and b"Commands:" not in buf:
        drain(0.2)
    assert b"Commands:" in buf, buf[-600:]
    os.write(master, b"say hi\r")
    deadline = time.time() + 10
    while time.time() < deadline and b"MOCK_OK" not in buf:
        drain(0.3)
    assert b"MOCK_OK" in buf, buf[-400:]
    os.write(master, b"\x04")
    end = time.time() + 4
    while time.time() < end and p.poll() is None:
        drain(0.1)
    if p.poll() is None:
        p.kill()
        raise AssertionError("tui did not exit on Ctrl+D")
    print("PASS tui over PTY")


def test_mcp_deferred_and_hooks(tmp: Path, base: str, env: dict):
    w = tmp / "work7"; w.mkdir(); ad = tmp / "agent7"; ad.mkdir()
    mock_srv = Path(__file__).resolve().with_name("mock_mcp.py")
    log = tmp / "mcp.log"
    (ad / "mcp.json").write_text(json.dumps({"mcpServers": {"mockmcp": {
        "command": sys.executable, "args": [str(mock_srv), "--log", str(log)], "exposure": "deferred"
    }}}))
    args = [str(BIN), "--agent-dir", str(ad), "--provider", "deepseek", "-m", "mock-model",
            "--base-url", base, "--api-key", "test-key", "--thinking", "high", "--no-skills",
            "--no-session", "--mode", "json", "-p", "deferred_task"]
    r = run(args, w, env, timeout=40)
    assert r.returncode == 0, r.stderr
    events = [json.loads(l) for l in r.stdout.splitlines() if l.strip()]
    assert events[-1]["finalText"] == "MCP_OK QZX-41", events[-1]
    logged = [json.loads(l) for l in log.read_text().splitlines() if l.strip()]
    calls = [e for e in logged if e.get("event") == "tools/call"]
    assert any(c["name"] == "lookup_record" and c["arguments"].get("key") == "alpha" for c in calls), calls
    # Hooks: before_tool blocks bash.
    (ad / "hooks.json").write_text(json.dumps({"hooks": {"before_tool": [
        {"matcher": "bash", "command": "printf '{\"decision\":\"deny\",\"reason\":\"hook says no\"}'"}
    ]}}))
    args = [str(BIN), "--agent-dir", str(ad), "--provider", "deepseek", "-m", "mock-model",
            "--base-url", base, "--api-key", "test-key", "--thinking", "high", "--no-mcp", "--no-skills",
            "--yolo", "--no-session", "--mode", "json", "-p", "bash_task"]
    r = run(args, w, env, timeout=40)
    assert r.returncode == 0, r.stderr
    events = [json.loads(l) for l in r.stdout.splitlines() if l.strip()]
    ends = [e for e in events if e["type"] == "tool_execution_end"]
    assert ends and ends[0]["isError"] and "hook says no" in ends[0]["result"]["content"][0]["text"], ends
    print("PASS mcp deferred + tool_search + hooks")


def test_goal_verifier(tmp: Path, base: str, env: dict):
    w = tmp / "work8"; w.mkdir(); ad = tmp / "agent8"; ad.mkdir()
    VERIFY_CALLS["n"] = 0
    r = run(base_args(ad, base) + ["--no-session", "--mode", "json", "--goal", "reply MOCK_OK", "-p", "goal_task"], w, env, timeout=40)
    assert r.returncode == 0, r.stderr
    events = [json.loads(l) for l in r.stdout.splitlines() if l.strip()]
    turns = [e for e in events if e["type"] == "turn_end"]
    assert len(turns) == 2, len(turns)
    assert events[-1]["finalText"] == "MOCK_OK"
    assert VERIFY_CALLS["n"] >= 2
    print("PASS goal verifier loop")


def test_session_rewind(tmp: Path, base: str, env: dict):
    w = tmp / "work9"; w.mkdir(); ad = tmp / "agent9"; ad.mkdir()
    # First turn writes hello.txt via tool_task.
    r = run(base_args(ad, base) + ["--mode", "json", "-p", "tool_task"], w, env)
    assert r.returncode == 0 and (w / "hello.txt").read_text() == "hello from mock\n"
    sid = next((ad / "sessions").glob("*.json")).stem
    # Rewind the live session via the HTTP API (starts a live session on demand).
    port = free_port()
    p = subprocess.Popen(base_args(ad, base) + ["serve", "--port", str(port), "--yolo"], cwd=w, env=env,
                         stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    try:
        url = f"http://127.0.0.1:{port}"
        for _ in range(50):
            try:
                if urllib.request.urlopen(url + "/api/health", timeout=1).status == 200: break
            except Exception:
                time.sleep(0.1)
        detail = json.loads(urllib.request.urlopen(f"{url}/api/sessions/{sid}", timeout=5).read())
        assert len(detail["messages"]) >= 2
        req = urllib.request.Request(f"{url}/api/sessions/{sid}/rewind", data=b'{"index":0}', headers={"Content-Type": "application/json"}, method="POST")
        res = json.loads(urllib.request.urlopen(req, timeout=5).read())
        assert res["ok"] and res["deleted"] >= 1, res
        assert not (w / "hello.txt").exists(), "rewind should delete created file"
        print("PASS session rewind through HTTP API")
    finally:
        p.terminate()
        try: p.wait(timeout=3)
        except Exception: p.kill()


def test_sandbox_helper(tmp: Path, env: dict):
    if sys.platform == "win32":
        print("SKIP sandbox helper (Windows has no OS backend)")
        return
    real_cwd = str(Path(tmp).resolve() / "sandbox_ws")
    os.makedirs(real_cwd, exist_ok=True)
    real_tmp = str(Path(tempfile.gettempdir()).resolve())
    allowed = run([str(BIN), "__sandbox", "--write", real_cwd, "--write", real_tmp, "--net", "on", "--",
                   "/bin/sh", "-c", "echo sandbox-ok > inside.txt && cat inside.txt"], Path(real_cwd), env)
    assert allowed.returncode == 0 and "sandbox-ok" in allowed.stdout, allowed.stderr
    escape = Path(ROOT).resolve() / ".sandbox_escape_marker_test.txt"
    denied = run([str(BIN), "__sandbox", "--write", real_cwd, "--write", real_tmp, "--net", "on", "--",
                  "/bin/sh", "-c", f"echo bad > '{escape}'"], Path(real_cwd), env)
    if escape.exists():
        escape.unlink()
        raise AssertionError("sandbox allowed write to project root")
    assert denied.returncode != 0, (denied.returncode, denied.stderr)
    print("PASS sandbox helper (write confinement)")


def test_anthropic_adapter(tmp: Path, env: dict):
    w = tmp / "work10"; w.mkdir(); ad = tmp / "agent10"; ad.mkdir()
    r = run([str(BIN), "--agent-dir", str(ad), "--provider", "anthropic", "-m", "claude-sonnet-5-5",
             "--base-url", f"http://127.0.0.1:{PORT}/", "--api-key", "test-key", "--no-mcp", "--no-skills",
             "--no-session", "--mode", "json", "-p", "hi"], w, env)
    assert r.returncode == 0, r.stderr
    events = [json.loads(l) for l in r.stdout.splitlines() if l.strip()]
    assert events[-1]["finalText"] == "ANTHROPIC_OK", events[-1]
    print("PASS anthropic messages adapter")


def test_tui_approval(tmp: Path, base: str, env: dict):
    w = tmp / "work11"; w.mkdir(); ad = tmp / "agent11"; ad.mkdir()
    master, slave = pty.openpty()
    import fcntl
    fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 34, 110, 0, 0))
    tenv = env.copy(); tenv["TERM"] = "xterm-256color"; tenv.pop("NO_COLOR", None)
    p = subprocess.Popen(base_args(ad, base) + ["--permission", "ask", "--no-session"], cwd=w, env=tenv,
                         stdin=slave, stdout=slave, stderr=slave, close_fds=True)
    os.close(slave)
    buf = b""
    def drain(t):
        nonlocal buf
        end = time.time() + t
        while time.time() < end:
            r, _, _ = select.select([master], [], [], 0.05)
            if r:
                try: data = os.read(master, 65536)
                except OSError: break
                if not data: break
                buf += data
    drain(1.0)
    os.write(master, b"tool_task\r")
    deadline = time.time() + 8
    while time.time() < deadline and b"APPROVAL REQUIRED" not in buf:
        drain(0.2)
    assert b"APPROVAL REQUIRED" in buf, buf[-400:]
    os.write(master, b"y")
    deadline = time.time() + 8
    while time.time() < deadline and b"Done writing hello.txt." not in buf:
        drain(0.2)
    assert b"Done writing hello.txt." in buf or (w / "hello.txt").exists(), buf[-500:]
    assert (w / "hello.txt").read_text() == "hello from mock\n"
    os.write(master, b"\x04")
    end = time.time() + 4
    while time.time() < end and p.poll() is None:
        drain(0.1)
    if p.poll() is None:
        p.kill(); raise AssertionError("tui approval did not exit")
    print("PASS tui approval popup")


def main() -> int:
    assert BIN.exists(), f"binary not found: {BIN}"
    global PORT
    port = free_port()
    PORT = port
    server = ThreadingHTTPServer(("127.0.0.1", port), MockHandler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    base = f"http://127.0.0.1:{port}/v1"
    tmp = Path(tempfile.mkdtemp(prefix="jig-e2e-"))
    try:
        env = env_for(tmp)
        test_cli_basics(tmp, base, env)
        test_auth(tmp, env)
        test_headless(tmp, base, env)
        test_tool_loop_and_session(tmp, base, env)
        test_rpc(tmp, base, env)
        test_acp(tmp, base, env)
        test_server(tmp, base, env)
        test_mcp_deferred_and_hooks(tmp, base, env)
        test_goal_verifier(tmp, base, env)
        test_session_rewind(tmp, base, env)
        test_sandbox_helper(tmp, env)
        test_anthropic_adapter(tmp, env)
        test_tui(tmp, base, env)
        test_tui_approval(tmp, base, env)
        print("ALL E2E TESTS PASSED")
        return 0
    finally:
        server.shutdown()
        shutil.rmtree(tmp, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main())
