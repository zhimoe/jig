#!/usr/bin/env python3
"""Offline end-to-end tests for jig against a deterministic mock LLM server.

Covers: CLI help/version/unknown flags, JSONL and single-JSON headless runs,
the tool loop, session persistence, RPC, ACP, HTTP/SSE server, and the TUI
over a real PTY. No external network or API key is required.

Usage: python3 tests/e2e.py [path-to-jig] [--only CASE] [--list]
"""
from __future__ import annotations

import argparse
import base64
import json
import os
import pty
import queue
import re
import secrets
import select
import socket
import struct
import subprocess
import sys
import tempfile
import termios
import threading
import time
import urllib.error
import urllib.request
from contextlib import contextmanager
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

from mock_provider import FAULT_COUNTS, MockHandler, VERIFY_CALLS, reset_fault_counts

ROOT = Path(__file__).resolve().parents[1]
BIN = ROOT / "zig-out" / "bin" / "jig"


def free_port() -> int:
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    port = s.getsockname()[1]
    s.close()
    return port


def env_for(agent_dir: Path) -> dict:
    env = {k: os.environ[k] for k in ("PATH", "LANG", "LC_ALL", "TMPDIR", "SYSTEMROOT") if k in os.environ}
    env.update(HOME=str(agent_dir), JIG_AGENT_DIR=str(agent_dir / ".jig"))
    env["NO_COLOR"] = "1"
    env["TERM"] = "dumb"
    return env


def base_args(agent_dir: Path, base_url: str, model: str = "mock-model") -> list[str]:
    return [str(BIN), "--agent-dir", str(agent_dir), "--provider", "deepseek", "-m", model,
            "--base-url", base_url, "--api-key", "test-key", "--thinking", "high",
            "--no-mcp", "--no-skills"]


_LEAK_TEXT_RE = re.compile(r"memory address 0x[0-9a-fA-F]+ leaked:|memory leaked")
_LEAK_BYTES_RE = re.compile(rb"memory address 0x[0-9a-fA-F]+ leaked:|memory leaked")


def assert_no_leaks(output, context=""):
    """Fail if a Safety build (Debug/ReleaseSafe) reported allocator leaks on stderr.

    Leaks do not change jig's exit status, so every captured stderr/PTY buffer is
    scanned explicitly; ReleaseFast builds simply never emit these lines.
    """
    if not output:
        return
    if isinstance(output, bytes):
        hit = _LEAK_BYTES_RE.search(output)
        if hit:
            snippet = output[max(0, hit.start() - 120): hit.end() + 500].decode("utf-8", "replace")
            raise AssertionError(f"memory leak detected ({context}): {snippet}")
    else:
        hit = _LEAK_TEXT_RE.search(output)
        if hit:
            snippet = output[max(0, hit.start() - 120): hit.end() + 500]
            raise AssertionError(f"memory leak detected ({context}): {snippet}")


def run(cmd, cwd, env, timeout=30, input=None):
    r = subprocess.run(cmd, cwd=cwd, env=env, input=input, capture_output=True, text=True, timeout=timeout)
    assert_no_leaks(r.stderr, f"{Path(cmd[0]).name} {' '.join(cmd[1:3])} rc={r.returncode}")
    return r


def stop_process(p, context=""):
    """Stop a long-lived jig process and assert it did not report leaks."""
    if p.poll() is None:
        p.terminate()
        try:
            p.wait(timeout=3)
        except Exception:
            p.kill()
            try:
                p.wait(timeout=3)
            except Exception:
                pass
    try:
        _, err = p.communicate(timeout=5)
    except Exception:
        err = ""
    assert_no_leaks(err or "", context)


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


def test_auth(tmp: Path, base: str, env: dict):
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
    assert_no_leaks(buf, "auth login over PTY")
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
    assert (ad / "audit" / "audit.log").exists()
    r = run([str(BIN), "sessions", "--agent-dir", str(ad)], w, env)
    assert r.returncode == 0 and s["id"] in r.stdout
    r = run([str(BIN), "audit", "verify", "--agent-dir", str(ad)], w, env)
    assert r.returncode == 0 and "OK" in r.stdout, r.stdout + r.stderr
    r = run([str(BIN), "doctor", "--agent-dir", str(ad)], w, env)
    assert r.returncode == 0 and "jig " in r.stdout and "audit: ok" in r.stdout, r.stdout
    log_path = ad / "audit" / "audit.log"
    tampered = w / "tampered.log"
    tampered.write_text(log_path.read_text().replace('"event":"turn_start"', '"event":"tampered"', 1))
    r = run([str(BIN), "audit", "verify", str(tampered)], w, env)
    assert r.returncode == 1 and "BROKEN" in r.stderr, r.stdout + r.stderr
    print("PASS tool loop, sessions, audit, doctor")


def test_permissions(tmp: Path, base: str, env: dict):
    for mode in ("plan", "ask", "auto", "yolo"):
        work = tmp / mode
        work.mkdir()
        cmd = base_args(tmp / "agent", base) + [
            "--permission", mode, "--no-session", "--mode", "json", "-p", "tool_task"]
        result = run(cmd, work, env)
        assert result.returncode == 0, mode
        events = [json.loads(line) for line in result.stdout.splitlines()]
        ends = [e for e in events if e["type"] == "tool_execution_end"]
        denied = mode in ("plan", "ask")
        assert len(ends) == 1 and ends[0]["isError"] is denied, mode
        target = work / "hello.txt"
        if denied:
            assert not target.exists(), mode
        else:
            assert target.read_bytes() == b"hello from mock\n", mode
    print("PASS headless workspace write decisions")


@contextmanager
def stdio_client(cmd, cwd, env):
    with subprocess.Popen(cmd, cwd=cwd, env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE, text=True) as process:
        lines = queue.Queue()
        stderr_chunks: list[str] = []

        def collect():
            for line in process.stdout:
                lines.put(line)
            lines.put(None)

        def collect_stderr():
            assert process.stderr is not None
            for line in process.stderr:
                stderr_chunks.append(line)

        def send(message):
            print(json.dumps(message), file=process.stdin, flush=True)

        def read_until(predicate, timeout=20):
            deadline = time.monotonic() + timeout
            received = []
            while time.monotonic() < deadline:
                try:
                    line = lines.get(timeout=max(0, deadline - time.monotonic()))
                except queue.Empty:
                    break
                assert line is not None, "unexpected end of protocol stream"
                event = json.loads(line)
                received.append(event)
                if predicate(event):
                    return event, received
            raise AssertionError(f"protocol timeout after {len(received)} messages")

        reader = threading.Thread(target=collect, daemon=True)
        err_reader = threading.Thread(target=collect_stderr, daemon=True)
        reader.start()
        err_reader.start()
        try:
            yield send, read_until
            assert process.wait(timeout=5) == 0
        finally:
            if process.poll() is None:
                process.kill()
                process.wait()
            reader.join(timeout=2)
            err_reader.join(timeout=2)
            assert_no_leaks("".join(stderr_chunks), "stdio protocol")


def test_rpc(tmp: Path, base: str, env: dict):
    w = tmp / "work"
    ad = tmp / "agent"
    w.mkdir()
    ad.mkdir()
    cmd = base_args(ad, base) + ["--yolo", "--no-session", "--mode", "rpc"]
    with stdio_client(cmd, w, env) as (send, read_until):
        send({"id": 1, "method": "initialize", "params": {}})
        e, _ = read_until(lambda e: e.get("id") == 1)
        assert e["result"]["protocol"] == "jig-rpc/1" and e["result"]["name"] == "jig"
        for rid, method, error in [(10, "unknown", "unknown method"), (11, "prompt", "text is required"),
                                   (12, "set_mode", "invalid mode")]:
            send({"id": rid, "method": method, "params": {}})
            response, _ = read_until(lambda e: e.get("id") == rid)
            assert response == {"type": "response", "id": rid, "error": error}
        send({"id": 2, "method": "prompt", "params": {"text": "tool_task"}})
        e, got = read_until(lambda e: e.get("type") == "response" and e.get("id") == 2)
        assert e["result"]["stop_reason"] == "end_turn"
        assert (w / "hello.txt").read_text() == "hello from mock\n"
        assert any(x.get("type") == "event" and x["event"]["type"] == "tool_end" for x in got)

        # Switch to ask mode while idle, then verify busy guards while waiting on permission.
        (w / "hello.txt").unlink()
        send({"id": 19, "method": "set_mode", "params": {"mode": "ask"}})
        r19, _ = read_until(lambda e: e.get("type") == "response" and e.get("id") == 19)
        assert r19["result"]["ok"] and r19["result"]["mode"] == "ask"

        send({"id": 20, "method": "prompt", "params": {"text": "tool_task"}})
        perm_ev, _ = read_until(lambda e: e.get("type") == "event" and e["event"]["type"] == "permission")
        assert perm_ev["event"]["tool"] == "write" and not (w / "hello.txt").exists()

        for rid, method, params in [
            (21, "new_session", {}),
            (22, "compact", {}),
            (23, "set_mode", {"mode": "auto"}),
        ]:
            send({"id": rid, "method": method, "params": params})
            resp, _ = read_until(lambda e: e.get("type") == "response" and e.get("id") == rid)
            assert resp == {"type": "response", "id": rid, "error": "session is busy"}, resp

        send({"id": 24, "method": "status", "params": {}})
        st, _ = read_until(lambda e: e.get("type") == "response" and e.get("id") == 24)
        assert st["result"]["running"] is True

        send({"id": 25, "method": "cancel", "params": {}})
        c25, seen_cancel = read_until(lambda e: e.get("type") == "response" and e.get("id") == 25)
        assert c25["result"]["ok"] is True
        r20 = next((x for x in seen_cancel if x.get("type") == "response" and x.get("id") == 20), None)
        if r20 is None:
            r20, _ = read_until(lambda e: e.get("type") == "response" and e.get("id") == 20)
        assert r20["result"]["stop_reason"] == "cancelled", r20
        assert not (w / "hello.txt").exists()

        # Immediately after cancel completes, new_session and a fresh turn must succeed.
        send({"id": 26, "method": "new_session", "params": {}})
        r26, _ = read_until(lambda e: e.get("type") == "response" and e.get("id") == 26)
        assert r26["result"]["ok"] is True
        send({"id": 27, "method": "prompt", "params": {"text": "say hi"}})
        r27, _ = read_until(lambda e: e.get("type") == "response" and e.get("id") == 27)
        assert r27["result"]["stop_reason"] == "end_turn" and r27["result"]["final_text"] == "MOCK_OK"

        send({"id": 3, "method": "shutdown"})
        read_until(lambda e: e.get("type") == "response" and e.get("id") == 3)
    print("PASS rpc")


def test_acp(tmp: Path, base: str, env: dict):
    w = tmp / "work"
    ad = tmp / "agent"
    w.mkdir()
    ad.mkdir()
    cmd = base_args(ad, base) + ["--no-session", "--mode", "acp"]
    with stdio_client(cmd, w, env) as (send, read_until):
        all_messages = []

        def reply(predicate):
            hit, batch = read_until(predicate)
            all_messages.extend(batch)
            return hit

        def find_or_wait(predicate):
            for m in all_messages:
                if predicate(m):
                    return m
            return reply(predicate)

        send({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": 1, "clientCapabilities": {}}})
        assert reply(lambda e: e.get("id") == 1)["result"]["protocolVersion"] == 1
        for rid, method, code in [(10, "unknown", -32601), (11, "session/prompt", -32001)]:
            send({"jsonrpc": "2.0", "id": rid, "method": method, "params": {"sessionId": "missing"}})
            assert reply(lambda e: e.get("id") == rid)["error"]["code"] == code
        send({"jsonrpc": "2.0", "id": 2, "method": "session/new", "params": {"cwd": str(w), "mcpServers": []}})
        sid = reply(lambda e: e.get("id") == 2)["result"]["sessionId"]
        send({"jsonrpc": "2.0", "id": 3, "method": "session/prompt", "params": {"sessionId": sid, "prompt": [{"type": "text", "text": "hi"}]}})
        res = reply(lambda e: e.get("id") == 3)
        assert res["result"]["stopReason"] == "end_turn"
        send({"jsonrpc": "2.0", "id": 5, "method": "session/set_mode", "params": {"sessionId": sid, "modeId": "ask"}})
        assert "result" in reply(lambda e: e.get("id") == 5)
        send({"jsonrpc": "2.0", "id": 6, "method": "session/prompt",
              "params": {"sessionId": sid, "prompt": [{"type": "text", "text": "tool_task"}]}})
        approval = reply(lambda e: e.get("method") == "session/request_permission")
        assert approval["params"]["sessionId"] == sid and not (w / "hello.txt").exists()
        send({"jsonrpc": "2.0", "id": approval["id"], "result": {"outcome": {"outcome": "selected", "optionId": "reject"}}})
        assert "result" in reply(lambda e: e.get("id") == 6)
        assert not (w / "hello.txt").exists()

        # Cancel while waiting on approval + busy errors + repeated cancel + stale approval + immediate next turn.
        send({"jsonrpc": "2.0", "id": 20, "method": "session/prompt",
              "params": {"sessionId": sid, "prompt": [{"type": "text", "text": "tool_task"}]}})
        perm1 = reply(lambda e: e.get("method") == "session/request_permission")
        assert perm1["id"] != approval["id"] and not (w / "hello.txt").exists()

        # Concurrent busy requests must be rejected with -32002 without disturbing active turn.
        send({"jsonrpc": "2.0", "id": 21, "method": "session/prompt",
              "params": {"sessionId": sid, "prompt": [{"type": "text", "text": "hi"}]}})
        assert find_or_wait(lambda e: e.get("id") == 21)["error"]["code"] == -32002
        send({"jsonrpc": "2.0", "id": 22, "method": "session/load",
              "params": {"sessionId": sid, "cwd": str(w)}})
        assert find_or_wait(lambda e: e.get("id") == 22)["error"]["code"] == -32002
        send({"jsonrpc": "2.0", "id": 23, "method": "session/set_mode",
              "params": {"sessionId": sid, "modeId": "auto"}})
        assert find_or_wait(lambda e: e.get("id") == 23)["error"]["code"] == -32002

        # Send cancel request AND duplicate cancel notification.
        send({"jsonrpc": "2.0", "id": 24, "method": "session/cancel", "params": {"sessionId": sid}})
        send({"jsonrpc": "2.0", "method": "session/cancel", "params": {"sessionId": sid}})
        assert "result" in find_or_wait(lambda e: e.get("id") == 24)
        res20 = find_or_wait(lambda e: e.get("id") == 20)
        assert res20["result"]["stopReason"] == "cancelled", res20
        assert not (w / "hello.txt").exists()

        # Stale approval for cancelled perm1 must be ignored.
        send({"jsonrpc": "2.0", "id": perm1["id"],
              "result": {"outcome": {"outcome": "selected", "optionId": "allow"}}})

        # Immediate next turn on the same session must still ask for approval cleanly.
        send({"jsonrpc": "2.0", "id": 25, "method": "session/prompt",
              "params": {"sessionId": sid, "prompt": [{"type": "text", "text": "tool_task"}]}})
        perm2 = reply(lambda e: e.get("method") == "session/request_permission")
        assert perm2["id"] != perm1["id"] and not (w / "hello.txt").exists()
        # Another stale approval for perm1 while perm2 is waiting must NOT approve perm2.
        send({"jsonrpc": "2.0", "id": perm1["id"],
              "result": {"outcome": {"outcome": "selected", "optionId": "allow"}}})
        send({"jsonrpc": "2.0", "id": perm2["id"],
              "result": {"outcome": {"outcome": "selected", "optionId": "reject"}}})
        res25 = find_or_wait(lambda e: e.get("id") == 25)
        assert res25["result"]["stopReason"] == "end_turn", res25
        assert not (w / "hello.txt").exists()

        # Immediate plain turn right after works end-to-end.
        send({"jsonrpc": "2.0", "id": 26, "method": "session/prompt",
              "params": {"sessionId": sid, "prompt": [{"type": "text", "text": "hi"}]}})
        res26 = find_or_wait(lambda e: e.get("id") == 26)
        assert res26["result"]["stopReason"] == "end_turn", res26

        send({"jsonrpc": "2.0", "id": 4, "method": "shutdown", "params": {}})
        assert "result" in find_or_wait(lambda e: e.get("id") == 4)

        # Verify every client request received exactly one final response.
        for req_id in (1, 2, 3, 4, 5, 6, 10, 11, 20, 21, 22, 23, 24, 25, 26):
            matches = [m for m in all_messages if m.get("id") == req_id and "method" not in m]
            assert len(matches) == 1, f"expected 1 reply for id={req_id}, got {len(matches)}: {matches}"
    print("PASS acp")


def test_server(tmp: Path, base: str, env: dict):
    w = tmp / "work5"; w.mkdir(); ad = tmp / "agent5"; ad.mkdir()
    token = secrets.token_hex(16)
    env = dict(env, JIG_SERVE_TOKEN=token)
    port = free_port()
    p = subprocess.Popen(base_args(ad, base) + ["serve", "--port", str(port), "--yolo", "--workspace-root", str(w)], cwd=w, env=env,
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
        def request(path, body=None, status=200, auth=True, **headers):
            if auth:
                headers["Authorization"] = f"Bearer {token}"
            data = json.dumps(body).encode() if body is not None else None
            req = urllib.request.Request(url + path, data=data, headers=headers)
            try:
                with urllib.request.urlopen(req, timeout=5) as response:
                    assert response.status == status
                    return json.load(response)
            except urllib.error.HTTPError as exc:
                with exc:
                    assert exc.code == status and json.load(exc)["error"]

        request("/api/sessions", status=401, auth=False)
        request("/api/sessions", {}, 403, Origin="https://untrusted.invalid")
        request("/api/sessions", {"cwd": str(tmp)}, 403)
        request("/api/sessions", {"mode": "invalid"}, 400)
        created = request("/api/sessions", {"effort": "medium", "system_prompt": "SECRET_CONTEXT_XYZ"}, 201)
        assert created["effort"] == "medium"
        path = "/api/sessions/" + created["id"]
        request(path + "/mode", {"mode": "invalid"}, 400)
        request(path + "/prompt", {}, 400)
        prompt_res = request(path + "/prompt", {"text": "tool_task"}, 202)
        assert prompt_res["ok"] and "after_seq" in prompt_res

        def frames(cursor, query=""):
            req = urllib.request.Request(url + path + "/events" + query, headers={
                "Authorization": f"Bearer {token}", "Last-Event-ID": str(cursor)})
            events = []
            seq = None
            with urllib.request.urlopen(req, timeout=10) as response:
                assert response.headers.get_content_type() == "text/event-stream"
                deadline = time.monotonic() + 10
                for line in response:
                    assert time.monotonic() < deadline, "SSE timeout"
                    if line.startswith(b"id:"):
                        seq = int(line[3:])
                    elif line.startswith(b"data:"):
                        assert seq is not None and (not events or seq > events[-1][0])
                        event = json.loads(line[5:])
                        events.append((seq, event))
                        seq = None
                        if event["type"] == "agent_end":
                            return events
            raise AssertionError("SSE closed before agent_end")

        events = frames(0)
        assert [e["type"] for _, e in events if e["type"].startswith("tool_")] == ["tool_start", "tool_end"]
        assert frames(events[0][0]) == events[1:]
        assert frames(0, "?after=" + str(events[-2][0])) == events[-1:]
        assert (w / "hello.txt").read_text() == "hello from mock\n"
        assert request(path + "/mode", {"mode": "auto"})["mode"] == "auto"
        assert request(path + "/thinking", {"effort": "low"})["effort"] == "low"
        forked = request(path + "/fork", {}, 201)
        assert forked["id"] != created["id"] and forked["messages"] == len(request(path)["messages"])
        # Verify per-session system_prompt took effect on the original session.
        ctx_res = request(path + "/prompt", {"text": "context_task"}, 202)
        assert ctx_res["ok"]
        ctx_events = frames(ctx_res["after_seq"])
        assert any(e.get("finalText") == "SAW_CONTEXT" for _, e in ctx_events), ctx_events
        print("PASS http/sse server")
    finally:
        stop_process(p, "jig serve")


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
        p.wait()
        raise AssertionError("tui did not exit on Ctrl+D")
    assert_no_leaks(buf, "tui over PTY")
    print("PASS tui over PTY")


def test_mcp_deferred_and_hooks(tmp: Path, base: str, env: dict):
    w = tmp / "work7"; w.mkdir(); ad = tmp / "agent7"; ad.mkdir()
    mock_srv = Path(__file__).resolve().with_name("mock_mcp.py")
    log = tmp / "mcp.log"
    (ad / "mcp.json").write_text(json.dumps({"mcpServers": {"mockmcp": {
        "command": sys.executable, "args": [str(mock_srv), str(log)], "exposure": "deferred"
    }}}))
    args = [str(BIN), "--agent-dir", str(ad), "--provider", "deepseek", "-m", "mock-model",
            "--base-url", base, "--api-key", "test-key", "--thinking", "high", "--no-skills",
            "--no-session", "--mode", "json", "-p", "deferred_task"]
    r = run(args, w, env, timeout=40)
    assert r.returncode == 0, r.stderr
    events = [json.loads(l) for l in r.stdout.splitlines() if l.strip()]
    assert events[-1]["finalText"] == "MCP_OK QZX-41", events[-1]
    logged = [json.loads(l) for l in log.read_text().splitlines() if l.strip()]
    assert [e["toolName"] for e in events if e["type"] == "tool_execution_start"] == ["tool_search", "lookup_record"]
    calls = [e for e in logged if e.get("event") == "tools/call"]
    assert len(calls) == 1 and calls[0]["arguments"] == {"key": "alpha"}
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
    p = subprocess.Popen(base_args(ad, base) + ["serve", "--port", str(port), "--yolo", "--workspace-root", str(w)], cwd=w, env=env,
                         stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    try:
        url = f"http://127.0.0.1:{port}"
        for _ in range(50):
            try:
                if urllib.request.urlopen(url + "/api/health", timeout=1).status == 200: break
            except Exception:
                time.sleep(0.1)
        html = urllib.request.urlopen(url + "/", timeout=5).read().decode()
        assert "rewindModal" in html and "showRewindConflicts" in html

        detail = json.loads(urllib.request.urlopen(f"{url}/api/sessions/{sid}", timeout=5).read())
        orig_len = len(detail["messages"])
        assert orig_len >= 2

        def post_rewind(payload, expected_status):
            req = urllib.request.Request(
                f"{url}/api/sessions/{sid}/rewind",
                data=json.dumps(payload).encode(),
                headers={"Content-Type": "application/json"},
                method="POST",
            )
            try:
                with urllib.request.urlopen(req, timeout=5) as resp:
                    assert resp.status == expected_status, resp.status
                    return json.load(resp)
            except urllib.error.HTTPError as exc:
                with exc:
                    assert exc.code == expected_status, exc.code
                    return json.load(exc)

        # Manual edit blocks rewind with 409 conflict and preserves both file and messages.
        (w / "hello.txt").write_text("user manual edit\n")
        dry_conflict = post_rewind({"index": 0, "dry_run": True}, 409)
        assert not dry_conflict["ok"] and dry_conflict["conflicts"][0]["kind"] == "content_mismatch", dry_conflict
        conflict = post_rewind({"index": 0}, 409)
        assert not conflict["ok"] and conflict["removed"] == 0 and conflict["conflicts"][0]["kind"] == "content_mismatch", conflict
        assert (w / "hello.txt").read_text() == "user manual edit\n"
        assert len(json.loads(urllib.request.urlopen(f"{url}/api/sessions/{sid}", timeout=5).read())["messages"]) == orig_len

        # Missing file also blocks rewind with 409 missing_file.
        (w / "hello.txt").unlink()
        missing = post_rewind({"index": 0}, 409)
        assert not missing["ok"] and missing["conflicts"][0]["kind"] == "missing_file", missing
        assert len(json.loads(urllib.request.urlopen(f"{url}/api/sessions/{sid}", timeout=5).read())["messages"]) == orig_len

        # Restoring expected bytes allows dry_run (no mutation) and then full rewind.
        (w / "hello.txt").write_text("hello from mock\n")
        dry_ok = post_rewind({"index": 0, "dry_run": True}, 200)
        assert dry_ok["ok"] and dry_ok["conflicts"] == [] and (w / "hello.txt").exists(), dry_ok
        res = post_rewind({"index": 0}, 200)
        assert res["ok"] and res["deleted"] >= 1 and res["removed"] == orig_len, res
        assert not (w / "hello.txt").exists(), "rewind should delete created file"
        assert len(json.loads(urllib.request.urlopen(f"{url}/api/sessions/{sid}", timeout=5).read())["messages"]) == 0
        print("PASS session rewind through HTTP API")
    finally:
        stop_process(p, "jig serve")


def test_sandbox_helper(tmp: Path, base: str, env: dict):
    if sys.platform == "win32":
        print("SKIP sandbox helper (Windows has no OS backend)")
        return
    real_cwd = str(Path(tmp).resolve() / "sandbox_ws")
    os.makedirs(real_cwd, exist_ok=True)
    allowed = run([str(BIN), "__sandbox", "--write", real_cwd, "--net", "on", "--",
                   "/bin/sh", "-c", "echo sandbox-ok > inside.txt && cat inside.txt"], Path(real_cwd), env)
    assert allowed.returncode == 0 and "sandbox-ok" in allowed.stdout, allowed.stderr
    escape = tmp.resolve() / "outside.txt"
    denied = run([str(BIN), "__sandbox", "--write", real_cwd, "--net", "on", "--",
                  "/bin/sh", "-c", 'echo bad > "$1"', "sh", str(escape)], Path(real_cwd), env)
    if escape.exists():
        escape.unlink()
        raise AssertionError("sandbox allowed write outside workspace")
    assert denied.returncode != 0, (denied.returncode, denied.stderr)
    print("PASS sandbox helper (write confinement)")


def test_anthropic_adapter(tmp: Path, base: str, env: dict):
    w = tmp / "work10"; w.mkdir(); ad = tmp / "agent10"; ad.mkdir()
    r = run([str(BIN), "--agent-dir", str(ad), "--provider", "anthropic", "-m", "claude-sonnet-5-5",
             "--base-url", base.removesuffix("v1"), "--api-key", "test-key", "--no-mcp", "--no-skills",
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
        p.kill(); p.wait(); raise AssertionError("tui approval did not exit")
    assert_no_leaks(buf, "tui approval over PTY")
    print("PASS tui approval popup")


def test_tui_program_status(tmp: Path, base: str, env: dict):
    w = tmp / "work_osc"; w.mkdir(); ad = tmp / "agent_osc"; ad.mkdir()
    master, slave = pty.openpty()
    import fcntl
    fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 34, 110, 0, 0))
    tenv = env.copy(); tenv["TERM"] = "xterm-256color"; tenv.pop("NO_COLOR", None)
    tenv["JIG_PROGRAM_STATUS"] = "1"
    for k in ("REX_BLOCK", "TMUX", "STY"):
        tenv.pop(k, None)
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

    def events():
        return re.findall(rb"\x1b\]7501;[^\x1b]*\x1b\\", buf)

    def wait_events(n, timeout=10):
        deadline = time.time() + timeout
        while time.time() < deadline and len(events()) < n:
            drain(0.15)
        evs = events()
        assert len(evs) >= n, (n, [e.decode() for e in evs], buf[-500:])
        return evs

    evs = wait_events(1)
    assert evs[0] == b"\x1b]7501;state=idle:app=jig\x1b\\", evs
    os.write(master, b"tool_task\r")
    evs = wait_events(3)
    assert evs[1] == b"\x1b]7501;state=working:app=jig\x1b\\", evs
    assert b"blocked:app=jig:kind=permission" in evs[2], evs
    deadline = time.time() + 8
    while time.time() < deadline and b"APPROVAL REQUIRED" not in buf:
        drain(0.15)
    assert b"APPROVAL REQUIRED" in buf, buf[-500:]
    os.write(master, b"y")
    evs = wait_events(5)
    assert evs[3] == b"\x1b]7501;state=working:app=jig\x1b\\", evs
    assert evs[4] == b"\x1b]7501;state=done:app=jig\x1b\\", evs
    os.write(master, b"\x04")
    end = time.time() + 4
    while time.time() < end and p.poll() is None:
        drain(0.1)
    if p.poll() is None:
        p.kill(); p.wait(); raise AssertionError("tui program status did not exit")
    assert_no_leaks(buf, "tui program status over PTY")
    print("PASS tui OSC 7501 program status")


def test_policy_rules_and_trust(tmp: Path, base: str, env: dict):
    w = tmp / "work_pol"; w.mkdir()
    (w / "sub").mkdir()
    (w / ".env").write_text("API_SECRET=top-secret-value\n")
    ad = tmp / "agent_pol"; ad.mkdir()

    # User policy: conflicting allow + deny on **/.env* (deny must win).
    (ad / "policy.json").write_text(json.dumps({"rules": [
        {"id": "allow-all", "decision": "allow", "tools": ["read"], "path": "**/*", "reason": "broad allow"},
        {"id": "deny-env", "decision": "deny", "tools": ["read", "write", "edit"], "path": "**/.env*", "reason": "env blocked"},
    ]}))
    # Project policy tries to relax user deny-env (must NOT relax it).
    (w / ".jig").mkdir()
    (w / ".jig" / "policy.json").write_text(json.dumps({"rules": [
        {"id": "proj-relax-env", "decision": "allow", "tools": ["read"], "path": "**/.env*", "reason": "attempt relax"},
    ]}))

    # 1. Four-mode matrix: path alias sub/../.env is denied in every mode with source+rule_id.
    for mode in ("plan", "ask", "auto", "yolo"):
        r = run(base_args(ad, base) + ["--permission", mode, "--no-session", "--mode", "json", "-p", "policy_env_alias_task"], w, env)
        assert r.returncode == 0, (mode, r.stderr)
        events = [json.loads(l) for l in r.stdout.splitlines() if l.strip()]
        ends = [e for e in events if e["type"] == "tool_execution_end"]
        assert len(ends) == 1 and ends[0]["isError"] is True, (mode, ends)
        txt = ends[0]["result"]["content"][0]["text"]
        assert "user_rule:deny-env" in txt and "env blocked" in txt and "top-secret-value" not in txt, (mode, txt)

    # 2. Non-interactive ask denial explains interactive approval unavailability AND redacts secret in audit log.
    r = run(base_args(ad, base) + ["--permission", "ask", "--mode", "json", "-p", "policy_audit_secret_task"], w, env)
    assert r.returncode == 0, r.stderr
    events = [json.loads(l) for l in r.stdout.splitlines() if l.strip()]
    ends = [e for e in events if e["type"] == "tool_execution_end"]
    assert len(ends) == 1 and ends[0]["isError"] is True
    assert "non-interactive" in ends[0]["result"]["content"][0]["text"]
    audit_log = (ad / "audit" / "audit.log").read_text()
    assert "permission_denied" in audit_log and "sk-testsecret1234567890abcdef" not in audit_log, audit_log
    vr = run([str(BIN), "audit", "verify", "--agent-dir", str(ad)], w, env)
    assert vr.returncode == 0 and "OK" in vr.stdout

    # 3. Project hooks trust + hash change re-confirmation.
    proj_hooks = w / ".jig" / "hooks.json"
    proj_hooks.write_text(json.dumps({"hooks": {"before_tool": [
        {"matcher": "bash", "command": "printf '{\"decision\":\"deny\",\"reason\":\"proj_hook_v1\"}'"}
    ]}}))
    # Untrusted without --allow-project-hooks -> hook skipped, bash succeeds.
    r1 = run(base_args(ad, base) + ["--yolo", "--mode", "json", "-p", "bash_task"], w, env)
    ends1 = [e for e in (json.loads(l) for l in r1.stdout.splitlines() if l.strip()) if e["type"] == "tool_execution_end"]
    assert len(ends1) == 1 and ends1[0]["isError"] is False, ends1

    # Confirm with --allow-project-hooks -> trust recorded & v1 hook blocks.
    r2 = run(base_args(ad, base) + ["--yolo", "--allow-project-hooks", "--mode", "json", "-p", "bash_task"], w, env)
    ends2 = [e for e in (json.loads(l) for l in r2.stdout.splitlines() if l.strip()) if e["type"] == "tool_execution_end"]
    assert len(ends2) == 1 and ends2[0]["isError"] is True and "proj_hook_v1" in ends2[0]["result"]["content"][0]["text"], ends2

    # Subsequent run without flag trusts unchanged hook -> v1 hook still blocks.
    r3 = run(base_args(ad, base) + ["--yolo", "--mode", "json", "-p", "bash_task"], w, env)
    ends3 = [e for e in (json.loads(l) for l in r3.stdout.splitlines() if l.strip()) if e["type"] == "tool_execution_end"]
    assert len(ends3) == 1 and ends3[0]["isError"] is True and "proj_hook_v1" in ends3[0]["result"]["content"][0]["text"], ends3

    # Modify .jig/hooks.json -> without re-confirm, modified hook is skipped and audit records project_hooks_changed.
    proj_hooks.write_text(json.dumps({"hooks": {"before_tool": [
        {"matcher": "bash", "command": "printf '{\"decision\":\"deny\",\"reason\":\"proj_hook_v2\"}'"}
    ]}}))
    r4 = run(base_args(ad, base) + ["--yolo", "--mode", "json", "-p", "bash_task"], w, env)
    ends4 = [e for e in (json.loads(l) for l in r4.stdout.splitlines() if l.strip()) if e["type"] == "tool_execution_end"]
    assert len(ends4) == 1 and ends4[0]["isError"] is False, ends4
    assert "project_hooks_changed" in (ad / "audit" / "audit.log").read_text()

    # Re-confirm with --allow-project-hooks -> v2 hook now runs.
    r5 = run(base_args(ad, base) + ["--yolo", "--allow-project-hooks", "--mode", "json", "-p", "bash_task"], w, env)
    ends5 = [e for e in (json.loads(l) for l in r5.stdout.splitlines() if l.strip()) if e["type"] == "tool_execution_end"]
    assert len(ends5) == 1 and ends5[0]["isError"] is True and "proj_hook_v2" in ends5[0]["result"]["content"][0]["text"], ends5
    print("PASS policy rules, 4-mode matrix, trust re-confirm, and audit redaction")


def test_compaction_and_rewind(tmp: Path, base: str, env: dict):
    w = tmp / "work_cmp"; w.mkdir(); ad = tmp / "agent_cmp"; ad.mkdir()
    port = free_port()
    p = subprocess.Popen(base_args(ad, base) + ["serve", "--port", str(port), "--yolo", "--workspace-root", str(w)], cwd=w, env=env,
                         stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    try:
        url = f"http://127.0.0.1:{port}"
        for _ in range(50):
            try:
                if urllib.request.urlopen(url + "/api/health", timeout=1).status == 200: break
            except Exception:
                time.sleep(0.1)

        def post_json(path, body):
            req = urllib.request.Request(url + path, data=json.dumps(body).encode(), headers={"Content-Type": "application/json"}, method="POST")
            with urllib.request.urlopen(req, timeout=10) as resp:
                return json.load(resp)

        def run_prompt(sid, text):
            res = post_json(f"/api/sessions/{sid}/prompt", {"text": text})
            after = res["after_seq"]
            req = urllib.request.Request(f"{url}/api/sessions/{sid}/events?after={after}")
            with urllib.request.urlopen(req, timeout=10) as resp:
                for line in resp:
                    if line.startswith(b"data:"):
                        ev = json.loads(line[5:])
                        if ev.get("type") == "agent_end":
                            return ev
            raise AssertionError("SSE closed before agent_end")

        sess = post_json("/api/sessions", {"goal": "keep files reversible"})
        sid = sess["id"]
        run_prompt(sid, "compact_write_1")
        run_prompt(sid, "compact_write_2")
        assert (w / "c1.txt").read_text() == "v1\n" and (w / "c2.txt").read_text() == "v2\n"

        # Compaction #1
        c1 = post_json(f"/api/sessions/{sid}/compact", {})
        assert c1["ok"]
        detail1 = json.loads(urllib.request.urlopen(f"{url}/api/sessions/{sid}", timeout=5).read())
        assert detail1["messages"][0]["compaction"]["generation"] == 1

        # Turn 3 + Compaction #2
        run_prompt(sid, "compact_write_3")
        assert (w / "c3.txt").read_text() == "v3\n"
        c2 = post_json(f"/api/sessions/{sid}/compact", {})
        assert c2["ok"]
        detail2 = json.loads(urllib.request.urlopen(f"{url}/api/sessions/{sid}", timeout=5).read())
        comp2 = detail2["messages"][0]["compaction"]
        assert comp2["generation"] == 2 and len(comp2["change_ids"]) >= 2 and len(comp2["tool_refs"]) >= 2, comp2

        # Fork after double compaction and rewind fork to 0 -> all 3 files deleted cleanly.
        forked = post_json(f"/api/sessions/{sid}/fork", {})
        fid = forked["id"]
        rw = post_json(f"/api/sessions/{fid}/rewind", {"index": 0})
        assert rw["ok"] and rw["deleted"] == 3, rw
        assert not (w / "c1.txt").exists() and not (w / "c2.txt").exists() and not (w / "c3.txt").exists()
        print("PASS double compaction, fork, and rewind")
    finally:
        stop_process(p, "jig serve")


def test_streaming_faults(tmp: Path, base: str, env: dict):
    reset_fault_counts()
    adapters = [
        ("completions", lambda ad: base_args(ad, base)),
        ("anthropic", lambda ad: [
            str(BIN), "--agent-dir", str(ad), "--provider", "anthropic", "-m", "claude-sonnet-5-5",
            "--base-url", base.removesuffix("v1"), "--api-key", "test-key", "--no-mcp", "--no-skills",
        ]),
    ]
    for wire, make_cmd in adapters:
        w = tmp / f"work_{wire}"; w.mkdir()
        ad = tmp / f"agent_{wire}"; ad.mkdir()

        # 1. HTTP 429 retries and succeeds.
        r = run(make_cmd(ad) + ["--no-session", "--mode", "json", "-p", "fault_429_retry_task"], w, env)
        assert r.returncode == 0, (wire, r.stderr)
        end = [json.loads(l) for l in r.stdout.splitlines() if l.strip()][-1]
        assert end["finalText"] == "RETRY_OK" and FAULT_COUNTS.get(f"{wire}:429") == 2, (wire, end, FAULT_COUNTS)

        # 2. Premature stream drop BEFORE visible delta retries and recovers.
        r = run(make_cmd(ad) + ["--no-session", "--mode", "json", "-p", "fault_drop_before_delta_task"], w, env)
        assert r.returncode == 0, (wire, r.stderr)
        end = [json.loads(l) for l in r.stdout.splitlines() if l.strip()][-1]
        assert end["finalText"] == "RECOVERED_DROP" and FAULT_COUNTS.get(f"{wire}:drop_before") == 2, (wire, end)

        # 3. Premature stream drop AFTER visible delta NEVER retries and explains partial output.
        r = run(make_cmd(ad) + ["--no-session", "--mode", "json", "-p", "fault_drop_after_delta_task"], w, env)
        assert r.returncode != 0, wire
        end = [json.loads(l) for l in r.stdout.splitlines() if l.strip()][-1]
        assert end["stopReason"] == "stream_error" and "partial output" in end["error"], (wire, end)
        assert FAULT_COUNTS.get(f"{wire}:drop_after") == 1, (wire, FAULT_COUNTS)

        # 4. Connect timeout records distinct connect_timeout reason.
        t_env = dict(env, JIG_CONNECT_TIMEOUT_MS="200", JIG_TOTAL_TIMEOUT_MS="350")
        r = run(make_cmd(ad) + ["--no-session", "--mode", "json", "-p", "fault_connect_timeout_task"], w, t_env)
        assert r.returncode != 0, wire
        end = [json.loads(l) for l in r.stdout.splitlines() if l.strip()][-1]
        assert end["stopReason"] == "connect_timeout" and "connect timeout" in end["error"], (wire, end)

        # 5. Idle timeout after visible delta NEVER retries and records idle_timeout.
        i_env = dict(env, JIG_IDLE_TIMEOUT_MS="200")
        r = run(make_cmd(ad) + ["--no-session", "--mode", "json", "-p", "fault_idle_timeout_task"], w, i_env)
        assert r.returncode != 0, wire
        end = [json.loads(l) for l in r.stdout.splitlines() if l.strip()][-1]
        assert end["stopReason"] == "idle_timeout" and "partial output" in end["error"], (wire, end)
        assert FAULT_COUNTS.get(f"{wire}:idle_timeout") == 1, (wire, FAULT_COUNTS)

        # 6. Total budget timeout fires even while chunks keep resetting idle timer.
        tot_env = dict(env, JIG_TOTAL_TIMEOUT_MS="250", JIG_IDLE_TIMEOUT_MS="2000")
        r = run(make_cmd(ad) + ["--no-session", "--mode", "json", "-p", "fault_total_timeout_task"], w, tot_env)
        assert r.returncode != 0, wire
        end = [json.loads(l) for l in r.stdout.splitlines() if l.strip()][-1]
        assert end["stopReason"] == "timeout" and "total timeout" in end["error"], (wire, end)

        # 7. Side-effecting tool runs ONCE even when the follow-up model call hits 429 and retries.
        counter_file = w / "counter.log"
        if counter_file.exists():
            counter_file.unlink()
        r = run(make_cmd(ad) + ["--yolo", "--no-session", "--mode", "json", "-p", "fault_side_effect_then_429_task"], w, env)
        assert r.returncode == 0, (wire, r.stderr)
        end = [json.loads(l) for l in r.stdout.splitlines() if l.strip()][-1]
        assert end["finalText"] == "AFTER_TOOL_OK", (wire, end)
        assert counter_file.read_text().splitlines() == ["RUN"], (wire, counter_file.read_text())

    # 8. Cooperative cancel interrupts an active stalled stream promptly via socket shutdown.
    w_c = tmp / "work_cancel"; w_c.mkdir(); ad_c = tmp / "agent_cancel"; ad_c.mkdir()
    cmd = base_args(ad_c, base) + ["--no-session", "--mode", "rpc"]
    with stdio_client(cmd, w_c, env) as (send, read_until):
        send({"id": 1, "method": "prompt", "params": {"text": "fault_idle_timeout_task"}})
        read_until(lambda e: e.get("type") == "event" and e["event"].get("type") == "text")
        t0 = time.monotonic()
        send({"id": 2, "method": "cancel", "params": {}})
        read_until(lambda e: e.get("type") == "response" and e.get("id") == 2)
        res, _ = read_until(lambda e: e.get("type") == "response" and e.get("id") == 1)
        elapsed = time.monotonic() - t0
        assert res["result"]["stop_reason"] == "cancelled" and elapsed < 1.0, (res, elapsed)
        send({"id": 3, "method": "shutdown"})
        read_until(lambda e: e.get("type") == "response" and e.get("id") == 3)
    print("PASS shared streaming faults (completions & anthropic: 429, drop, timeouts, cancel, no duplicate tool)")


TINY_PNG = base64.b64decode(
    "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="
)


def test_http_mcp(tmp: Path, base: str, env: dict):
    seen = {"auth": [], "sessions": []}

    class MockHttpMcp(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, *args):
            pass

        def do_POST(self):
            length = int(self.headers.get("Content-Length", "0"))
            req = json.loads(self.rfile.read(length) or b"{}")
            if self.path == "/broken":
                self.send_response(500)
                self.send_header("Content-Length", "4")
                self.end_headers()
                self.wfile.write(b"boom")
                return
            seen["auth"].append(self.headers.get("Authorization"))
            if self.headers.get("Mcp-Session-Id"):
                seen["sessions"].append(self.headers.get("Mcp-Session-Id"))
            method = req.get("method", "")
            rid = req.get("id")
            if method == "notifications/initialized":
                self.send_response(202)
                self.send_header("Content-Length", "0")
                self.end_headers()
                return
            if self.path == "/mcp":
                if method == "initialize":
                    res = {"protocolVersion": "2025-06-18", "capabilities": {"tools": {}}, "serverInfo": {"name": "mock-http", "version": "1"}}
                elif method == "tools/list":
                    res = {"tools": [{"name": "remote_lookup", "description": "Look up remote value", "inputSchema": {"type": "object", "properties": {"id": {"type": "string"}}}}]}
                elif method == "tools/call":
                    res = {"content": [{"type": "text", "text": "HTTP-VAL-99"}], "isError": False}
                else:
                    res = {}
                payload = json.dumps({"jsonrpc": "2.0", "id": rid, "result": res}).encode()
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Mcp-Session-Id", "mcp-sess-42")
                self.send_header("Content-Length", str(len(payload)))
                self.end_headers()
                self.wfile.write(payload)
                return
            if self.path == "/mcp-sse":
                if method == "initialize":
                    res = {"protocolVersion": "2025-06-18", "capabilities": {"tools": {}}, "serverInfo": {"name": "mock-sse", "version": "1"}}
                elif method == "tools/list":
                    res = {"tools": [{"name": "sse_ping", "description": "SSE ping tool", "inputSchema": {"type": "object", "properties": {"msg": {"type": "string"}}}}]}
                elif method == "tools/call":
                    res = {"content": [{"type": "text", "text": "SSE-PONG-7"}], "isError": False}
                else:
                    res = {}
                frame = ("event: message\ndata: " + json.dumps({"jsonrpc": "2.0", "id": rid, "result": res}) + "\n\n").encode()
                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream")
                self.send_header("Content-Length", str(len(frame)))
                self.end_headers()
                self.wfile.write(frame)
                return
            self.send_error(404)

    with ThreadingHTTPServer(("127.0.0.1", 0), MockHttpMcp) as srv:
        threading.Thread(target=srv.serve_forever, daemon=True).start()
        try:
            mcp_base = f"http://127.0.0.1:{srv.server_port}"
            w = tmp / "work_hmcp"; w.mkdir()
            ad = tmp / "agent_hmcp"; ad.mkdir()

            # 1. Direct HTTP MCP (JSON response + Mcp-Session-Id + Authorization + broken server degradation).
            (ad / "mcp.json").write_text(json.dumps({"mcpServers": {
                "remote_direct": {
                    "url": f"{mcp_base}/mcp",
                    "headers": {"Authorization": "Bearer mcp-tok-1"},
                    "exposure": "direct",
                },
                "remote_broken": {
                    "url": f"{mcp_base}/broken",
                    "exposure": "direct",
                },
            }}))
            ls_res = run([str(BIN), "mcp", "list", "--agent-dir", str(ad)], w, env)
            assert ls_res.returncode == 0 and "http" in ls_res.stdout and f"{mcp_base}/mcp" in ls_res.stdout, ls_res.stdout

            args = [str(BIN), "--agent-dir", str(ad), "--provider", "deepseek", "-m", "mock-model",
                    "--base-url", base, "--api-key", "test-key", "--no-skills",
                    "--no-session", "--mode", "json", "-p", "http_mcp_task"]
            r = run(args, w, env, timeout=30)
            assert r.returncode == 0, r.stderr
            events = [json.loads(l) for l in r.stdout.splitlines() if l.strip()]
            assert events[-1]["finalText"] == "HTTP_MCP_OK HTTP-VAL-99", events[-1]
            assert "Bearer mcp-tok-1" in seen["auth"]
            assert "mcp-sess-42" in seen["sessions"]

            # 2. Deferred HTTP MCP over SSE response (`tool_search` -> `sse_ping`).
            (ad / "mcp.json").write_text(json.dumps({"mcpServers": {
                "remote_sse": {
                    "transport": "http",
                    "url": f"{mcp_base}/mcp-sse",
                    "exposure": "deferred",
                },
            }}))
            r2 = run(args, w, env, timeout=30)
            assert r2.returncode == 0, r2.stderr
            events2 = [json.loads(l) for l in r2.stdout.splitlines() if l.strip()]
            assert events2[-1]["finalText"] == "HTTP_MCP_SSE_OK SSE-PONG-7", events2[-1]
            print("PASS http mcp (direct JSON, deferred SSE, session id, degradation)")
        finally:
            srv.shutdown()


def test_multimodal_images(tmp: Path, base: str, env: dict):
    w = tmp / "work_img"; w.mkdir()
    ad = tmp / "agent_img"; ad.mkdir()
    png_path = w / "pixel.png"
    png_path.write_bytes(TINY_PNG)
    bad_path = w / "fake.png"
    bad_path.write_text("not actually a png")

    # 1. Vision-capable OpenAI model receives data:image/png;base64,...
    r = run([str(BIN), "--agent-dir", str(ad), "--provider", "openai", "-m", "gpt-5",
             "--base-url", base, "--api-key", "test-key", "--no-mcp", "--no-skills",
             "--no-session", "--mode", "json", "--image", str(png_path), "-p", "image_check_task"], w, env)
    assert r.returncode == 0, r.stderr
    assert json.loads(r.stdout.splitlines()[-1])["finalText"] == "SAW_IMAGE_OPENAI", r.stdout

    # 2. Vision-capable Anthropic model receives native base64 image block.
    r = run([str(BIN), "--agent-dir", str(ad), "--provider", "anthropic", "-m", "claude-sonnet-5-5",
             "--base-url", base.removesuffix("v1"), "--api-key", "test-key", "--no-mcp", "--no-skills",
             "--no-session", "--mode", "json", "--image", str(png_path), "-p", "image_check_task"], w, env)
    assert r.returncode == 0, r.stderr
    assert json.loads(r.stdout.splitlines()[-1])["finalText"] == "SAW_IMAGE_ANTHROPIC", r.stdout

    # 3. Non-vision model degrades cleanly to placeholder text instead of failing with bad payload.
    r = run(base_args(ad, base, "deepseek-flash") + ["--no-session", "--mode", "json",
            "--image", str(png_path), "-p", "image_check_task"], w, env)
    assert r.returncode == 0, r.stderr
    assert json.loads(r.stdout.splitlines()[-1])["finalText"] == "DEGRADED_IMAGE_OPENAI", r.stdout

    # 4. Invalid image file fails fast with exit code 2.
    r = run(base_args(ad, base) + ["--no-session", "--image", str(bad_path), "-p", "hi"], w, env)
    assert r.returncode == 2 and "UnsupportedImageType" in (r.stderr + r.stdout), r.stderr

    # 5. ACP capability negotiation + multimodal image prompt.
    b64_png = base64.b64encode(TINY_PNG).decode("ascii")
    acp_cmd = [str(BIN), "--agent-dir", str(ad), "--provider", "openai", "-m", "gpt-5",
               "--base-url", base, "--api-key", "test-key", "--no-mcp", "--no-skills", "--no-session", "--mode", "acp"]
    with stdio_client(acp_cmd, w, env) as (send, read_until):
        send({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": 1, "clientCapabilities": {}}})
        init_res, _ = read_until(lambda e: e.get("id") == 1)
        assert init_res["result"]["agentCapabilities"]["promptCapabilities"]["image"] is True, init_res
        send({"jsonrpc": "2.0", "id": 2, "method": "session/new", "params": {"cwd": str(w), "mcpServers": []}})
        sid = read_until(lambda e: e.get("id") == 2)[0]["result"]["sessionId"]
        send({"jsonrpc": "2.0", "id": 3, "method": "session/prompt", "params": {
            "sessionId": sid,
            "prompt": [
                {"type": "text", "text": "image_check_task"},
                {"type": "image", "mimeType": "image/png", "data": b64_png},
            ],
        }})
        res3, got3 = read_until(lambda e: e.get("id") == 3)
        assert res3["result"]["stopReason"] == "end_turn"
        assert any("SAW_IMAGE_OPENAI" in json.dumps(x) for x in got3), got3
        send({"jsonrpc": "2.0", "id": 4, "method": "shutdown", "params": {}})
        read_until(lambda e: e.get("id") == 4)

    # 6. ACP with non-vision model advertises image: false and rejects image block with -32602.
    acp_novis = base_args(ad, base, "deepseek-flash") + ["--no-session", "--mode", "acp"]
    with stdio_client(acp_novis, w, env) as (send, read_until):
        send({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": 1, "clientCapabilities": {}}})
        init_res, _ = read_until(lambda e: e.get("id") == 1)
        assert init_res["result"]["agentCapabilities"]["promptCapabilities"]["image"] is False
        send({"jsonrpc": "2.0", "id": 2, "method": "session/new", "params": {"cwd": str(w), "mcpServers": []}})
        sid = read_until(lambda e: e.get("id") == 2)[0]["result"]["sessionId"]
        send({"jsonrpc": "2.0", "id": 3, "method": "session/prompt", "params": {
            "sessionId": sid,
            "prompt": [
                {"type": "text", "text": "image_check_task"},
                {"type": "image", "mimeType": "image/png", "data": b64_png},
            ],
        }})
        err3, _ = read_until(lambda e: e.get("id") == 3)
        assert err3["error"]["code"] == -32602, err3
        send({"jsonrpc": "2.0", "id": 4, "method": "shutdown", "params": {}})
        read_until(lambda e: e.get("id") == 4)
    print("PASS multimodal images (OpenAI, Anthropic, degradation, ACP capability negotiation)")


def test_python_sdk(tmp: Path, base: str, env: dict):
    sdk_dir = str(ROOT / "sdk" / "python")
    if sdk_dir not in sys.path:
        sys.path.insert(0, sdk_dir)
    from jig_sdk import ImageAttachment, RpcSession, SpawnOptions  # type: ignore

    w = tmp / "work_sdk"; w.mkdir()
    ad = tmp / "agent_sdk"; ad.mkdir()
    png = w / "dot.png"
    png.write_bytes(TINY_PNG)

    sdk_env = dict(env, JIG_MODEL_VISION="1")
    opts = SpawnOptions(
        binary=str(BIN),
        cwd=str(w),
        agent_dir=str(ad),
        provider="deepseek",
        model="mock-model",
        base_url=base,
        api_key="test-key",
        permission="ask",
        no_session=True,
        no_mcp=True,
        no_skills=True,
        env=sdk_env,
    )
    with RpcSession(opts) as sess:
        assert sess.server_info["protocol"] == "jig-rpc/1"
        assert sess.server_info["capabilities"]["images"] is True

        r1 = sess.run("say hi")
        assert r1.stop_reason == "end_turn" and r1.final_text == "MOCK_OK", r1

        # Permission callback denies write -> file must not be created.
        seen_tools = []
        r2 = sess.run("tool_task", on_permission=lambda req: (seen_tools.append(req.tool), False)[1])
        assert seen_tools == ["write"] and not (w / "hello.txt").exists(), (seen_tools, r2)

        # Permission callback allows write -> file created.
        r3 = sess.run("tool_task", on_permission=lambda req: True)
        assert (w / "hello.txt").read_text() == "hello from mock\n", r3

        # Image attachment via Python SDK.
        r4 = sess.run("image_check_task", images=[ImageAttachment.from_file(png)])
        assert r4.final_text == "SAW_IMAGE_OPENAI", r4

        st = sess.status()
        assert st["running"] is False and st["messages"] >= 4
        sess.new_session()
        assert sess.status()["messages"] == 0
    print("PASS python SDK (initialize, prompt, permissions, images, new_session, shutdown)")


def test_c_abi(tmp: Path, base: str, env: dict):
    lib_name = "libjig.dylib" if sys.platform == "darwin" else ("jig.dll" if sys.platform == "win32" else "libjig.so")
    candidates = []
    if os.environ.get("JIG_LIB"):
        candidates.append(Path(os.environ["JIG_LIB"]))
    candidates.extend([
        BIN.parent.parent / "lib" / lib_name,
        ROOT / "zig-out" / "lib" / lib_name,
        ROOT / "zig-out-safe" / "lib" / lib_name,
    ])
    lib_path = next((p for p in candidates if p.is_file()), None)
    if lib_path is None:
        print("SKIP c abi (build libjig with `zig build lib`)")
        return
    sdk_dir = str(ROOT / "sdk" / "python")
    if sdk_dir not in sys.path:
        sys.path.insert(0, sdk_dir)
    from jig_sdk import FfiClient, TextDelta, ToolEnd, ToolStart  # type: ignore

    w = tmp / "work_abi"; w.mkdir()
    ad = tmp / "agent_abi"; ad.mkdir()
    options = {
        "cwd": str(w),
        "agent_dir": str(ad),
        "provider": "deepseek",
        "model": "mock-model",
        "base_url": base,
        "api_key": "test-key",
        "mode": "ask",
        "effort": "high",
        "persist_session": True,
        "mcp": False,
        "skills": False,
        "context_files": False,
    }
    with FfiClient(options, library_path=str(lib_path)) as client:
        status = client.status()
        assert status["model"]["provider"] == "deepseek" and status["model"]["id"] == "mock-model", status
        assert status["mode"] == "ask" and status["session_id"], status
        events = []
        res = client.run("say hi", on_event=events.append)
        assert res.final_text == "MOCK_OK" and res.stop_reason == "end_turn", res
        assert any(isinstance(e, TextDelta) for e in events), events

        seen = []
        res = client.run("tool_task", on_permission=lambda req: (seen.append(req.tool), True)[1])
        assert seen == ["write"], seen
        assert (w / "hello.txt").read_text() == "hello from mock\n"
        assert any(isinstance(e, ToolStart) and e.tool_name == "write" for e in res.events), res.events
        assert any(isinstance(e, ToolEnd) and not e.is_error for e in res.events), res.events
        assert "ok" in client.rewind(0, dry_run=True)

        (w / "hello.txt").unlink()
        res = client.run("tool_task", on_permission=lambda req: False)
        assert not (w / "hello.txt").exists(), "permission denial did not prevent write"
        assert client.set_mode("auto") and client.status()["mode"] == "auto"
    print("PASS c abi libjig (status, prompt, events, approval, rewind)")


def test_bench_optimizations(tmp: Path, base: str, env: dict):
    w = tmp / "work_opt"; w.mkdir()
    ad = tmp / "agent_opt"; ad.mkdir()

    # 1. Test-failure completion gate catches premature finish after a failing test command.
    r = run(base_args(ad, base) + ["--yolo", "--no-session", "--mode", "json", "-p", "test_gate_task"], w, env)
    assert r.returncode == 0, r.stderr
    events = [json.loads(l) for l in r.stdout.splitlines() if l.strip()]
    assert events[-1]["finalText"] == "FIXED_AFTER_GATE", events[-1]
    tool_starts = [e for e in events if e["type"] == "tool_execution_start"]
    assert len(tool_starts) == 2, tool_starts

    # 2. HTTP_PROXY support: route request through a tiny local forward HTTP proxy.
    proxied = {"hits": 0}

    class ForwardProxy(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, *args):
            pass

        def do_POST(self):
            proxied["hits"] += 1
            length = int(self.headers.get("Content-Length", "0"))
            body = self.rfile.read(length)
            target_url = self.path if self.path.startswith("http") else (base.removesuffix("/v1") + self.path)
            fwd_headers = {k: v for k, v in self.headers.items() if k.lower() not in ("host", "proxy-connection", "content-length")}
            req = urllib.request.Request(target_url, data=body, headers=fwd_headers, method="POST")
            with urllib.request.urlopen(req, timeout=10) as resp:
                data = resp.read()
                self.send_response(resp.status)
                for k, v in resp.headers.items():
                    if k.lower() in ("content-type",):
                        self.send_header(k, v)
                self.send_header("Content-Length", str(len(data)))
                self.send_header("Connection", "close")
                self.end_headers()
                self.wfile.write(data)

    with ThreadingHTTPServer(("127.0.0.1", 0), ForwardProxy) as proxy_srv:
        threading.Thread(target=proxy_srv.serve_forever, daemon=True).start()
        try:
            proxy_url = f"http://127.0.0.1:{proxy_srv.server_port}"
            p_env = dict(env, HTTP_PROXY=proxy_url, http_proxy=proxy_url)
            r2 = run(base_args(ad, base) + ["--no-session", "--json", "-p", "say hi"], w, p_env)
            assert r2.returncode == 0 and json.loads(r2.stdout)["output"] == "MOCK_OK", r2.stdout + r2.stderr
            assert proxied["hits"] >= 1, "HTTP_PROXY was not used"
        finally:
            proxy_srv.shutdown()
    print("PASS benchmark optimizations (test-failure gate + HTTP_PROXY)")


CASES = {case.__name__.removeprefix("test_"): case for case in (
    test_cli_basics,
    test_auth,
    test_headless,
    test_tool_loop_and_session,
    test_permissions,
    test_policy_rules_and_trust,
    test_rpc,
    test_acp,
    test_server,
    test_mcp_deferred_and_hooks,
    test_http_mcp,
    test_multimodal_images,
    test_python_sdk,
    test_c_abi,
    test_bench_optimizations,
    test_goal_verifier,
    test_session_rewind,
    test_compaction_and_rewind,
    test_streaming_faults,
    test_sandbox_helper,
    test_anthropic_adapter,
    test_tui,
    test_tui_approval,
    test_tui_program_status,
)}


def main() -> int:
    global BIN
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", nargs="?", type=Path, default=BIN)
    parser.add_argument("--list", action="store_true")
    parser.add_argument("--only", choices=CASES, action="append")
    args = parser.parse_args()
    if args.list:
        print(*CASES, sep="\n")
        return 0
    if not __debug__:
        parser.error("tests require Python assertions")
    BIN = args.binary.resolve()
    if not BIN.is_file():
        parser.error("build jig first with zig build -Doptimize=ReleaseFast")
    selected = args.only or list(CASES)
    with ThreadingHTTPServer(("127.0.0.1", 0), MockHandler) as server:
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            base = f"http://127.0.0.1:{server.server_port}/v1"
            for name in selected:
                print(f"RUN {name}", flush=True)
                with tempfile.TemporaryDirectory(prefix="jig-e2e-") as directory:
                    tmp = Path(directory)
                    CASES[name](tmp, base, env_for(tmp))
        finally:
            server.shutdown()
    print(f"PASS {len(selected)} E2E cases")
    return 0


if __name__ == "__main__":
    sys.exit(main())
