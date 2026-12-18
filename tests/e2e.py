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

from mock_provider import FAULT_COUNTS, MockHandler, VERIFY_CALLS, recorded_requests, reset_fault_counts, reset_requests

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


_LEAK_TEXT_RE = re.compile(r"memory address 0x[0-9a-fA-F]+ leaked:|memory leaked|SafeAllocator\): leaked|leaked \[addr:")
_LEAK_BYTES_RE = re.compile(rb"memory address 0x[0-9a-fA-F]+ leaked:|memory leaked|SafeAllocator\): leaked|leaked \[addr:")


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
    for needle in ["--max-cost", "--no-context-files", "--resume", "--token", "--sandbox-net", "jig help [command]", "JIG_SERVE_TOKEN"]:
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
    assert (b"Select provider:" in buf and b"Choice [1-4]" in buf and b"deepseek" in buf
            and b"openai" in buf and b"anthropic" in buf and b"other" in buf
            and b"openrouter" not in buf), buf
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

    # `jig login` alias is primary: non-TTY without a provider errors and lists providers.
    adp = tmp / "agent_login_pipe"; adp.mkdir()
    (adp / "config.json").write_text(json.dumps({"providers": {"moonshot": {"base_url": base, "model": "kimi-k2"}}}))
    r = run([str(BIN), "login", "--agent-dir", str(adp)], w, env, input="")
    assert r.returncode == 2, (r.returncode, r.stdout, r.stderr)
    assert "provider is required" in r.stderr and "deepseek" in r.stderr and "openai" in r.stderr and "anthropic" in r.stderr, r.stderr
    assert "moonshot" in r.stderr and "jig login <provider>" in r.stderr, r.stderr
    assert not (adp / "auth.json").exists()

    # Scripts pipe the key on stdin; --api-key stays accepted for compatibility.
    pipe_secret = "sk-piped-secret-abcdef123456"
    r = run([str(BIN), "login", "deepseek", "--agent-dir", str(adp)], w, env, input=pipe_secret + "\n")
    assert r.returncode == 0 and "Saved deepseek API key" in r.stdout, r.stdout + r.stderr
    assert "Tip: use /model" in r.stdout and "deepseek/deepseek-flash" in r.stdout, r.stdout
    assert json.loads((adp / "auth.json").read_text())["deepseek"]["key"] == pipe_secret
    cfgp = json.loads((adp / "config.json").read_text())
    assert cfgp["provider"] == "deepseek" and cfgp["model"] == "deepseek/deepseek-flash", cfgp
    assert cfgp["providers"]["moonshot"]["model"] == "kimi-k2", cfgp
    # Empty stdin without an env var errors with pipe guidance.
    ade = tmp / "agent_login_nokey"; ade.mkdir()
    r = run([str(BIN), "login", "deepseek", "--agent-dir", str(ade)], w, env, input="")
    assert r.returncode == 1 and "printenv DEEPSEEK_API_KEY | jig login deepseek" in r.stderr, r.stderr
    assert not (ade / "auth.json").exists()
    print("PASS auth login/logout/check/status/list (alias, pipe stdin, non-TTY errors, --api-key compat)")


def test_custom_provider(tmp: Path, base: str, env: dict):
    w = tmp / "work_custom"; w.mkdir()
    ad = tmp / "agent_custom"; ad.mkdir()
    secret = "sk-custom-secret-123456789"
    r = run([str(BIN), "auth", "login", "moonshot", "--base-url", base, "--model", "kimi-k2",
             "--wire", "completions", "--api-key", secret, "--agent-dir", str(ad)], w, env)
    assert r.returncode == 0 and "Saved" in r.stdout and "moonshot/kimi-k2" in r.stdout, r.stdout + r.stderr
    authp = ad / "auth.json"
    auth = json.loads(authp.read_text())
    assert auth["moonshot"]["key"] == secret and auth["moonshot"]["base_url"] == base, auth
    if os.name != "nt":
        assert (authp.stat().st_mode & 0o777) == 0o600, oct(authp.stat().st_mode & 0o777)
    cfg = json.loads((ad / "config.json").read_text())
    assert cfg["provider"] == "moonshot" and cfg["model"] == "moonshot/kimi-k2", cfg
    mp = cfg["providers"]["moonshot"]
    assert mp["base_url"] == base and mp["model"] == "kimi-k2" and mp["wire"] == "completions", mp
    r = run([str(BIN), "auth", "status", "--json", "--agent-dir", str(ad)], w, env)
    assert r.returncode == 0, r.stdout + r.stderr
    st = json.loads(r.stdout)
    assert st["provider"] == "moonshot" and st["model"] == "kimi-k2" and st["base_url"] == base and st["status"] == "ready", st
    r = run([str(BIN), "auth", "list", "--agent-dir", str(ad)], w, env)
    assert "moonshot" in r.stdout and secret not in r.stdout, r.stdout
    r = run([str(BIN), "--agent-dir", str(ad), "--no-mcp", "--no-skills", "--no-session", "--mode", "json", "-p", "say hi"], w, env)
    assert r.returncode == 0, r.stderr
    ev = [json.loads(l) for l in r.stdout.splitlines() if l.strip()]
    assert ev[-1]["finalText"] == "MOCK_OK", ev[-1]

    # Custom provider speaking the Anthropic Messages wire.
    ad2 = tmp / "agent_custom_anthropic"; ad2.mkdir()
    r = run([str(BIN), "auth", "login", "myclaude", "--base-url", base.removesuffix("v1"),
             "--model", "claude-mock", "--wire", "anthropic", "--api-key", "k2", "--agent-dir", str(ad2)], w, env)
    assert r.returncode == 0, r.stdout + r.stderr
    r = run([str(BIN), "--agent-dir", str(ad2), "--no-mcp", "--no-skills", "--no-session", "--mode", "json", "-p", "hi"], w, env)
    assert r.returncode == 0, r.stderr
    ev = [json.loads(l) for l in r.stdout.splitlines() if l.strip()]
    assert ev[-1]["finalText"] == "ANTHROPIC_OK", ev[-1]

    # Hand-edited config.json custom provider with key, metadata, and wire.
    ad3 = tmp / "agent_custom_cfg"; ad3.mkdir()
    (ad3 / "config.json").write_text(json.dumps({
        "provider": "local", "model": "local/llama", "base_url": base, "api_key": "k3", "wire": "completions",
        "providers": {"local": {
            "base_url": base, "model": "llama", "wire": "completions",
            "context_window": 32000, "max_output": 2048, "reasoning": False, "vision": False,
        }},
    }))
    r = run([str(BIN), "--agent-dir", str(ad3), "--no-mcp", "--no-skills", "--no-session", "--mode", "json", "-p", "hi"], w, env)
    assert r.returncode == 0, r.stderr
    ev = [json.loads(l) for l in r.stdout.splitlines() if l.strip()]
    assert ev[-1]["finalText"] == "MOCK_OK", ev[-1]
    r = run([str(BIN), "auth", "status", "--json", "--agent-dir", str(ad3)], w, env)
    assert r.returncode == 0 and json.loads(r.stdout)["model"] == "llama", r.stdout + r.stderr
    r = run([str(BIN), "--agent-dir", str(ad), "--list-models"], w, env)
    assert r.returncode == 0 and "moonshot/kimi-k2" in r.stdout and "openrouter" not in r.stdout, r.stdout

    # Interactive custom provider setup over a PTY (picker -> other).
    ad4 = tmp / "agent_custom_pty"; ad4.mkdir()
    master, slave = pty.openpty()
    p = subprocess.Popen([str(BIN), "auth", "login", "--agent-dir", str(ad4)], cwd=w, env=env,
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
    def wait_for(needle, timeout=4.0):
        deadline = time.time() + timeout
        while time.time() < deadline and needle not in buf and p.poll() is None:
            drain(0.1)
        assert needle in buf, (needle, buf[-400:])
    drain(0.5)
    wait_for(b"Select provider:")
    os.write(master, b"4\r")
    wait_for(b"Provider ID")
    os.write(master, b"localpty\r")
    wait_for(b"Base URL")
    os.write(master, (base + "\r").encode())
    wait_for(b"Model ID")
    os.write(master, b"pty-model\r")
    wait_for(b"API format")
    os.write(master, b"1\r")
    wait_for(b"API key")
    os.write(master, b"sk-pty-custom-secret\r")
    deadline = time.time() + 5
    while time.time() < deadline and p.poll() is None:
        drain(0.1)
    if p.poll() is None:
        p.kill(); raise AssertionError("interactive custom auth login did not exit: " + repr(buf[-300:]))
    assert p.returncode == 0, buf[-400:]
    assert b"sk-pty-custom-secret" not in buf, "API key was echoed in terminal output"
    cfg4 = json.loads((ad4 / "config.json").read_text())
    assert cfg4["provider"] == "localpty" and cfg4["model"] == "localpty/pty-model", cfg4
    assert cfg4["providers"]["localpty"]["base_url"] == base and cfg4["providers"]["localpty"]["wire"] == "completions", cfg4
    assert json.loads((ad4 / "auth.json").read_text())["localpty"]["key"] == "sk-pty-custom-secret"
    print("PASS custom provider settings (login flags, config.json providers, wire adapters, status, interactive PTY)")


def test_oauth_login(tmp: Path, base: str, env: dict):
    from urllib.parse import parse_qs

    w = tmp / "work_oauth"; w.mkdir()
    ad = tmp / "agent_oauth"; ad.mkdir()
    state = {"token_calls": 0, "refresh_calls": 0}

    class OAuthHandler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, *args):
            pass

        def do_POST(self):
            length = int(self.headers.get("Content-Length", "0"))
            raw = self.rfile.read(length).decode("utf-8")
            form = parse_qs(raw)
            status = 200
            if self.path == "/device":
                if form.get("client_id") == ["cid"] and form.get("scope") == ["read"]:
                    body = {"device_code": "dev-1", "user_code": "ABCD", "verification_uri": "http://example.invalid/verify", "expires_in": 30, "interval": 0}
                else:
                    status = 400
                    body = {"error": "invalid_client"}
            elif self.path == "/token":
                if (form.get("grant_type") == ["urn:ietf:params:oauth:grant-type:device_code"]
                        and form.get("device_code") == ["dev-1"] and form.get("client_id") == ["cid"]
                        and form.get("client_secret") == ["csecret"]):
                    state["token_calls"] += 1
                    if state["token_calls"] == 1:
                        status = 400
                        body = {"error": "authorization_pending"}
                    else:
                        body = {"access_token": "oauth-access-123", "refresh_token": "refresh-123", "token_type": "Bearer", "expires_in": 30}
                elif (form.get("grant_type") == ["refresh_token"]
                        and form.get("refresh_token") == ["refresh-123"] and form.get("client_id") == ["cid"]
                        and form.get("client_secret") == ["csecret"]):
                    state["refresh_calls"] += 1
                    body = {"access_token": "oauth-access-456", "refresh_token": "refresh-456", "token_type": "Bearer", "expires_in": 3600}
                else:
                    status = 400
                    body = {"error": "invalid_grant"}
            else:
                status = 404
                body = {"error": "not found"}
            payload = json.dumps(body).encode()
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(payload)))
            self.end_headers()
            self.wfile.write(payload)

    with ThreadingHTTPServer(("127.0.0.1", 0), OAuthHandler) as srv:
        threading.Thread(target=srv.serve_forever, daemon=True).start()
        try:
            base_url = f"http://127.0.0.1:{srv.server_port}"
            r = run([str(BIN), "auth", "login", "deepseek", "--oauth",
                     "--device-url", base_url + "/device", "--token-url", base_url + "/token",
                     "--client-id", "cid", "--client-secret", "csecret", "--scope", "read", "--agent-dir", str(ad)], w, env)
            assert r.returncode == 0, r.stderr + r.stdout
            assert "ABCD" in r.stderr, r.stderr
            assert state["token_calls"] == 2, state
            auth_file = ad / "auth.json"
            assert auth_file.exists() and (auth_file.stat().st_mode & 0o777) == 0o600
            data = json.loads(auth_file.read_text())
            entry = data["deepseek"]
            assert entry["key"] == "oauth-access-123" and entry["refresh"] == "refresh-123", data
            assert entry["token_url"].endswith("/token") and entry["client_id"] == "cid", entry
            assert entry["client_secret"] == "csecret" and entry["expires"] > 0, entry

            # Expiring access token (expires_in=30, 60s refresh window) refreshes automatically.
            check = run([str(BIN), "auth", "check", "deepseek", "--json", "--agent-dir", str(ad)], w, env)
            assert check.returncode == 0, check.stdout + check.stderr
            checked = json.loads(check.stdout)
            assert checked["status"] == "ready" and checked["source"] == "auth.json", checked
            assert state["refresh_calls"] == 1, state
            entry = json.loads(auth_file.read_text())["deepseek"]
            assert entry["key"] == "oauth-access-456" and entry["refresh"] == "refresh-456", entry
            assert (auth_file.stat().st_mode & 0o777) == 0o600
            # Refreshed long-lived token is not refreshed again.
            check2 = run([str(BIN), "auth", "check", "deepseek", "--json", "--agent-dir", str(ad)], w, env)
            assert check2.returncode == 0, check2.stdout + check2.stderr
            assert state["refresh_calls"] == 1, state

            # Missing OAuth endpoints fail fast with guidance.
            r2 = run([str(BIN), "auth", "login", "deepseek", "--oauth", "--agent-dir", str(ad)], w, env)
            assert r2.returncode != 0 and "--device-url" in (r2.stderr + r2.stdout), r2.stderr
        finally:
            srv.shutdown()
    print("PASS oauth device login (device authorization, polling pending, refresh-token renewal, tokens saved 0600, validation)")


def test_cost_budget(tmp: Path, base: str, env: dict):
    w = tmp / "work_budget"; w.mkdir(); ad = tmp / "agent_budget"; ad.mkdir()
    # Tiny budget stops the turn right after the first response, before the write tool runs.
    r = run(base_args(ad, base, "deepseek-flash") + ["--no-session", "--mode", "json", "--max-cost", "0.000001", "-p", "budget_task"], w, env)
    assert r.returncode != 0, (r.returncode, r.stdout, r.stderr)
    assert "cost budget exceeded" in (r.stderr + r.stdout), (r.stdout, r.stderr)
    events = [json.loads(l) for l in r.stdout.splitlines() if l.strip()]
    assert not [e for e in events if e.get("type") == "tool_execution_start"], events
    assert not (w / "budget_should_not_exist.txt").exists()
    assert any(e.get("type") == "turn_end" for e in events), events
    # Without a budget the same task executes the tool and finishes.
    r = run(base_args(ad, base, "deepseek-flash") + ["--no-session", "--mode", "json", "-p", "budget_task"], w, env)
    assert r.returncode == 0, r.stderr
    events = [json.loads(l) for l in r.stdout.splitlines() if l.strip()]
    assert events[-1]["finalText"] == "BUDGET_TOOL_RAN", events[-1]
    assert (w / "budget_should_not_exist.txt").exists()
    print("PASS cost budget (mid-run stop before tool execution, error reported, unlimited run completes)")


def test_oauth_pkce_login(tmp: Path, base: str, env: dict):
    from urllib.parse import parse_qs, urlparse

    w = tmp / "work_oauth_pkce"; w.mkdir()
    ad = tmp / "agent_oauth_pkce"; ad.mkdir()
    calls = []

    class OAuthHandler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, *args):
            pass

        def do_POST(self):
            length = int(self.headers.get("Content-Length", "0"))
            raw = self.rfile.read(length).decode("utf-8")
            form = parse_qs(raw)
            calls.append((self.path, form))
            if self.path == "/token":
                verifier = form.get("code_verifier", [""])[0]
                if (form.get("grant_type") == ["authorization_code"] and form.get("code") == ["auth-code-pkce"]
                        and form.get("redirect_uri") == ["http://127.0.0.1:14565/callback"]
                        and form.get("client_id") == ["cid"] and form.get("client_secret") == ["csecret"]
                        and len(verifier) >= 43 and all(c.isalnum() or c in "-_" for c in verifier)):
                    status = 200
                    body = {"access_token": "pkce-access-123", "refresh_token": "pkce-refresh-123", "token_type": "Bearer", "expires_in": 3600}
                else:
                    status = 400
                    body = {"error": "invalid_grant"}
            else:
                status = 404
                body = {"error": "not found"}
            payload = json.dumps(body).encode()
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(payload)))
            self.send_header("Connection", "close")
            self.end_headers()
            self.wfile.write(payload)

    with ThreadingHTTPServer(("127.0.0.1", 0), OAuthHandler) as srv:
        threading.Thread(target=srv.serve_forever, daemon=True).start()
        try:
            base_url = f"http://127.0.0.1:{srv.server_port}"
            auth_url = base_url + "/authorize"
            token_url = base_url + "/token"
            cmd = [str(BIN), "auth", "login", "deepseek", "--oauth", "--authorize-url", auth_url,
                   "--token-url", token_url, "--redirect-uri", "http://127.0.0.1:14565/callback",
                   "--client-id", "cid", "--client-secret", "csecret", "--scope", "read",
                   "--agent-dir", str(ad)]
            proc = subprocess.Popen(cmd, cwd=w, env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                    stderr=subprocess.PIPE, text=True)
            line = ""
            deadline = time.time() + 10
            while time.time() < deadline:
                line = proc.stderr.readline()
                if not line or "oauth: open " in line:
                    break
            assert "oauth: open " in line, (line, proc.poll())
            parsed = urlparse(line.split("oauth: open ", 1)[1].strip())
            assert parsed.scheme + "://" + parsed.netloc + parsed.path == auth_url, parsed
            qs = parse_qs(parsed.query)
            assert qs.get("response_type") == ["code"] and qs.get("client_id") == ["cid"], qs
            assert qs.get("redirect_uri") == ["http://127.0.0.1:14565/callback"] and qs.get("scope") == ["read"], qs
            assert qs.get("code_challenge_method") == ["S256"] and len(qs.get("code_challenge", [""])[0]) >= 43, qs
            state = qs.get("state", [""])[0]
            assert len(state) >= 16, qs
            proc.stdin.write(f"http://127.0.0.1:14565/callback?code=auth-code-pkce&state={state}\n")
            proc.stdin.flush()
            out, rest_err = proc.communicate(timeout=15)
            err_all = line + (rest_err or "")
            assert proc.returncode == 0, (proc.returncode, out, err_all)
            assert "Saved deepseek OAuth access+refresh token" in out, out
            auth_file = ad / "auth.json"
            assert auth_file.exists() and (auth_file.stat().st_mode & 0o777) == 0o600
            entry = json.loads(auth_file.read_text())["deepseek"]
            assert entry["key"] == "pkce-access-123" and entry["refresh"] == "pkce-refresh-123", entry
            assert entry["token_url"] == token_url and entry["client_id"] == "cid" and entry["type"] == "oauth", entry
            assert any(path == "/token" and form.get("code_verifier") for path, form in calls), calls
            check = run([str(BIN), "auth", "check", "deepseek", "--json", "--agent-dir", str(ad)], w, env)
            assert check.returncode == 0 and json.loads(check.stdout)["status"] == "ready", check.stdout

            # State mismatch aborts before token exchange and saves no credentials.
            ad2 = tmp / "agent_oauth_pkce_bad"; ad2.mkdir()
            calls.clear()
            cmd2 = cmd[:-1] + [str(ad2)]
            proc2 = subprocess.Popen(cmd2, cwd=w, env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                     stderr=subprocess.PIPE, text=True)
            line2 = ""
            deadline = time.time() + 10
            while time.time() < deadline:
                line2 = proc2.stderr.readline()
                if not line2 or "oauth: open " in line2:
                    break
            assert "oauth: open " in line2, (line2, proc2.poll())
            proc2.stdin.write("http://127.0.0.1:14565/callback?code=auth-code-pkce&state=wrong-state\n")
            proc2.stdin.flush()
            out2, err2 = proc2.communicate(timeout=15)
            assert proc2.returncode != 0 and "state mismatch" in (line2 + (err2 or "")), (proc2.returncode, out2, line2, err2)
            assert not (ad2 / "auth.json").exists() and not calls, calls

            # Missing redirect URI fails fast with guidance.
            r3 = run([str(BIN), "auth", "login", "deepseek", "--oauth", "--authorize-url", auth_url,
                      "--token-url", token_url, "--client-id", "cid", "--agent-dir", str(ad)], w, env, input="")
            assert r3.returncode != 0 and "--redirect-uri" in (r3.stdout + r3.stderr), (r3.stdout, r3.stderr)
        finally:
            srv.shutdown()
    print("PASS oauth authorization-code PKCE login (URL/challenge/state, token exchange, saved 0600, mismatch abort)")


def test_headless(tmp: Path, base: str, env: dict):
    w = tmp / "work"; w.mkdir()
    ad = tmp / "agent"; ad.mkdir()
    # JSONL simple
    r = run(base_args(ad, base) + ["--no-session", "--mode", "json", "-p", "say hi"], w, env)
    assert r.returncode == 0, r.stderr
    events = [json.loads(l) for l in r.stdout.splitlines() if l.strip()]
    turns = [e for e in events if e["type"] == "turn_end"]
    assert turns and turns[-1]["message"]["usage"]["output"] == 12
    updates = [e for e in events if e.get("type") == "message_update"]
    ame = [e.get("assistantMessageEvent") or {} for e in updates]
    assert any(a.get("type") == "thinking_delta" and a.get("delta") for a in ame), events
    text_deltas = "".join(a.get("delta", "") for a in ame if a.get("type") == "text_delta")
    assert text_deltas == "MOCK_OK", (text_deltas, events)
    assert events.index(updates[0]) < events.index(turns[0]), events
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
    assert r.returncode == 0 and s["id"] in r.stdout and s["title"] in r.stdout, r.stdout
    r = run([str(BIN), "sessions", "list", "--agent-dir", str(ad)], w, env)
    assert r.returncode == 0 and s["id"] in r.stdout and "2 msgs" not in r.stdout.splitlines()[0], r.stdout
    r = run([str(BIN), "sessions", "search", "second", "--agent-dir", str(ad)], w, env)
    assert r.returncode == 0 and s["id"] in r.stdout and "second" in r.stdout, r.stdout
    r = run([str(BIN), "sessions", "rename", s["id"], "Renamed", "session", "--agent-dir", str(ad)], w, env)
    assert r.returncode == 0 and "Renamed" in r.stdout, r.stdout
    s_renamed = json.loads(sessions[0].read_text())
    assert s_renamed["title"] == "Renamed session", s_renamed
    r = run([str(BIN), "sessions", "search", "Renamed", "--agent-dir", str(ad)], w, env)
    assert r.returncode == 0 and s["id"] in r.stdout, r.stdout
    r = run([str(BIN), "sessions", "search", "no-such-session-text", "--agent-dir", str(ad)], w, env)
    assert r.returncode == 0 and "No matching sessions" in r.stderr, (r.stdout, r.stderr)
    r = run([str(BIN), "sessions", "export", s["id"], "--agent-dir", str(ad)], w, env)
    assert r.returncode == 0 and "# jig session" in r.stdout and "## User" in r.stdout and "second" in r.stdout, r.stdout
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
    # Only auto and yolo exist; legacy ask/plan modes are rejected by the CLI.
    for bad in ("ask", "plan"):
        ad_bad = tmp / f"agent_bad_{bad}"; ad_bad.mkdir()
        r = run(base_args(ad_bad, base) + ["--permission", bad, "--no-session", "--json", "-p", "hi"], tmp, env)
        assert r.returncode != 0 and "auto or yolo" in (r.stdout + r.stderr), (bad, r.stdout, r.stderr)

    # auto and yolo both allow workspace writes without prompts.
    # auto denies writes outside the workspace; yolo allows them.
    for mode, expect_escape in (("auto", False), ("yolo", True)):
        work = tmp / f"perm_{mode}"; work.mkdir()
        sub = work / "sub"; sub.mkdir()
        ad = tmp / f"agent_{mode}"; ad.mkdir()
        r = run(base_args(ad, base) + ["--permission", mode, "--no-session", "--mode", "json", "-p", "tool_task"], work, env)
        assert r.returncode == 0, (mode, r.stderr)
        events = [json.loads(line) for line in r.stdout.splitlines() if line.strip()]
        ends = [e for e in events if e["type"] == "tool_execution_end"]
        assert len(ends) == 1 and not ends[0]["isError"], (mode, ends)
        target = work / "hello.txt"
        assert target.read_bytes() == b"hello from mock\n", mode

        r2 = run(base_args(ad, base) + ["--permission", mode, "--no-session", "--mode", "json", "-p", "escape_task"], sub, env)
        assert r2.returncode == 0, (mode, r2.stderr)
        ev2 = [json.loads(line) for line in r2.stdout.splitlines() if line.strip()]
        ended = [e for e in ev2 if e["type"] == "agent_end"][0]
        expect = "ESCAPE_WRITTEN" if expect_escape else "ESCAPE_DENIED"
        assert ended["finalText"] == expect, (mode, ended)
        assert (work / "escape.txt").exists() is expect_escape, mode

    # auto denies privileged commands without trying to prompt.
    work = tmp / "perm_sudo"; work.mkdir()
    ad = tmp / "agent_sudo"; ad.mkdir()
    r = run(base_args(ad, base) + ["--no-session", "--mode", "json", "-p", "sudo_task"], work, env)
    assert r.returncode == 0, r.stderr
    ended = [json.loads(line) for line in r.stdout.splitlines() if line.strip()][-1]
    assert ended["finalText"] == "SUDO_DENIED", ended

    # Protected credential reads are hard-denied in both modes.
    for mode in ("auto", "yolo"):
        ad = tmp / f"agent_prot_{mode}"; ad.mkdir()
        r = run(base_args(ad, base) + ["--permission", mode, "--no-session", "--mode", "json", "-p", "protected_read_task"], work, env)
        assert r.returncode == 0, (mode, r.stderr)
        evs = [json.loads(line) for line in r.stdout.splitlines() if line.strip()]
        ended = [e for e in evs if e["type"] == "agent_end"][-1]
        assert ended["finalText"] == "PROTECT_READ_DENIED", (mode, ended)
        ends = [e for e in evs if e["type"] == "tool_execution_end"]
        assert ends and ends[0]["isError"] and "hard_deny" in ends[0]["result"]["content"][0]["text"], (mode, ends)

    # Git metadata writes are hard-denied in yolo through both file and shell tools.
    work_git = tmp / "perm_git"; work_git.mkdir()
    (work_git / ".git").mkdir()
    git_cfg = work_git / ".git" / "config"
    git_cfg.write_text("[core]\n")
    for task in ("protected_git_task", "protected_git_shell_task"):
        ad = tmp / f"agent_{task}"; ad.mkdir()
        r = run(base_args(ad, base) + ["--yolo", "--no-session", "--mode", "json", "-p", task], work_git, env)
        assert r.returncode == 0, (task, r.stderr)
        evs = [json.loads(line) for line in r.stdout.splitlines() if line.strip()]
        ended = [e for e in evs if e["type"] == "agent_end"][-1]
        assert ended["finalText"] == "PROTECT_GIT_DENIED", (task, ended)
        ends = [e for e in evs if e["type"] == "tool_execution_end"]
        assert ends and ends[0]["isError"] and "hard_deny" in ends[0]["result"]["content"][0]["text"], (task, ends)
    assert git_cfg.read_text() == "[core]\n", git_cfg.read_text()
    print("PASS permission modes (auto safe autonomous, yolo full access, legacy modes rejected)")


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
    cmd = base_args(ad, base) + ["--permission", "auto", "--no-session", "--mode", "rpc"]
    with stdio_client(cmd, w, env) as (send, read_until):
        send({"id": 1, "method": "initialize", "params": {}})
        e, _ = read_until(lambda e: e.get("id") == 1)
        assert e["result"]["protocol"] == "jig-rpc/1" and e["result"]["name"] == "jig"
        assert "permissions" not in e["result"]["capabilities"]
        for rid, method, params, error in [
            (10, "unknown", {}, "unknown method"),
            (11, "prompt", {}, "text is required"),
            (12, "set_mode", {"mode": "nonsense"}, "invalid mode"),
            (13, "set_mode", {"mode": "ask"}, "invalid mode"),
            (14, "set_mode", {"mode": "plan"}, "invalid mode"),
        ]:
            send({"id": rid, "method": method, "params": params})
            response, _ = read_until(lambda e: e.get("id") == rid)
            assert response == {"type": "response", "id": rid, "error": error}, response
        send({"id": 2, "method": "prompt", "params": {"text": "tool_task"}})
        e, got = read_until(lambda e: e.get("type") == "response" and e.get("id") == 2)
        assert e["result"]["stop_reason"] == "end_turn"
        assert (w / "hello.txt").read_text() == "hello from mock\n"
        assert any(x.get("type") == "event" and x["event"]["type"] == "tool_end" for x in got)
        assert not any(x.get("type") == "event" and x["event"]["type"] == "permission" for x in got)

        # Switch modes while idle; legacy mode values are rejected.
        send({"id": 19, "method": "set_mode", "params": {"mode": "yolo"}})
        r19, _ = read_until(lambda e: e.get("type") == "response" and e.get("id") == 19)
        assert r19["result"]["ok"] and r19["result"]["mode"] == "yolo"

        # Busy guards while a tool is running, then cancel it.
        send({"id": 20, "method": "prompt", "params": {"text": "slow_bash_task"}})
        read_until(lambda e: e.get("type") == "event" and e["event"].get("type") == "tool_start" and e["event"].get("toolName") == "bash")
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
    cmd = base_args(ad, base) + ["--permission", "auto", "--no-session", "--mode", "acp"]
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
        new_res = reply(lambda e: e.get("id") == 2)["result"]
        sid = new_res["sessionId"]
        assert new_res["modes"]["currentModeId"] == "auto"
        assert [m["id"] for m in new_res["modes"]["availableModes"]] == ["auto", "yolo"]
        send({"jsonrpc": "2.0", "id": 3, "method": "session/prompt", "params": {"sessionId": sid, "prompt": [{"type": "text", "text": "hi"}]}})
        res = reply(lambda e: e.get("id") == 3)
        assert res["result"]["stopReason"] == "end_turn"

        # Legacy modes are rejected; auto is accepted.
        for rid, mode in ((5, "ask"), (6, "plan")):
            send({"jsonrpc": "2.0", "id": rid, "method": "session/set_mode", "params": {"sessionId": sid, "modeId": mode}})
            assert find_or_wait(lambda e, rid=rid: e.get("id") == rid)["error"]["code"] == -32602
        send({"jsonrpc": "2.0", "id": 7, "method": "session/set_mode", "params": {"sessionId": sid, "modeId": "auto"}})
        assert "result" in reply(lambda e: e.get("id") == 7)

        # auto denies outside-workspace writes with no approval round-trip.
        send({"jsonrpc": "2.0", "id": 8, "method": "session/prompt",
              "params": {"sessionId": sid, "prompt": [{"type": "text", "text": "escape_task"}]}})
        res8 = reply(lambda e: e.get("id") == 8)
        assert res8["result"]["stopReason"] == "end_turn", res8
        assert not (tmp / "escape.txt").exists()
        assert not any(m.get("method") == "session/request_permission" for m in all_messages)

        # Cancel while a tool is running + busy errors + repeated cancel + immediate next turn.
        send({"jsonrpc": "2.0", "id": 20, "method": "session/prompt",
              "params": {"sessionId": sid, "prompt": [{"type": "text", "text": "slow_bash_task"}]}})
        reply(lambda e: e.get("method") == "session/update" and e["params"].get("update", {}).get("sessionUpdate") == "tool_call")

        # Concurrent busy requests must be rejected with -32002 without disturbing active turn.
        send({"jsonrpc": "2.0", "id": 21, "method": "session/prompt",
              "params": {"sessionId": sid, "prompt": [{"type": "text", "text": "hi"}]}})
        assert find_or_wait(lambda e: e.get("id") == 21)["error"]["code"] == -32002
        send({"jsonrpc": "2.0", "id": 22, "method": "session/load",
              "params": {"sessionId": sid, "cwd": str(w)}})
        assert find_or_wait(lambda e: e.get("id") == 22)["error"]["code"] == -32002
        send({"jsonrpc": "2.0", "id": 23, "method": "session/set_mode",
              "params": {"sessionId": sid, "modeId": "yolo"}})
        assert find_or_wait(lambda e: e.get("id") == 23)["error"]["code"] == -32002

        # Send cancel request AND duplicate cancel notification.
        send({"jsonrpc": "2.0", "id": 24, "method": "session/cancel", "params": {"sessionId": sid}})
        send({"jsonrpc": "2.0", "method": "session/cancel", "params": {"sessionId": sid}})
        assert "result" in find_or_wait(lambda e: e.get("id") == 24)
        res20 = find_or_wait(lambda e: e.get("id") == 20)
        assert res20["result"]["stopReason"] == "cancelled", res20

        # Immediate plain turn right after works end-to-end.
        send({"jsonrpc": "2.0", "id": 25, "method": "session/prompt",
              "params": {"sessionId": sid, "prompt": [{"type": "text", "text": "hi"}]}})
        res25 = find_or_wait(lambda e: e.get("id") == 25)
        assert res25["result"]["stopReason"] == "end_turn", res25

        send({"jsonrpc": "2.0", "id": 4, "method": "shutdown", "params": {}})
        assert "result" in find_or_wait(lambda e: e.get("id") == 4)

        # Verify every client request received exactly one final response.
        for req_id in (1, 2, 3, 4, 5, 6, 7, 8, 10, 11, 20, 21, 22, 23, 24, 25):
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
        assert health["ok"] and "running" in health and "queued" in health, health
        with urllib.request.urlopen(url + "/", timeout=3) as r:
            html = r.read().decode()
            assert "jig" in html and "New session" in html
            for ui_id in ("sessionSearch", "renameBtn", "forkBtn", "exportBtn"):
                assert f'id="{ui_id}"' in html, ui_id
            assert "/api/sessions?q=" in html or "'?q=' + encodeURIComponent(q)" in html, "session search hook missing"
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
        # Query-string token is only accepted for GET/HEAD, not mutating requests.
        with urllib.request.urlopen(f"{url}/api/sessions?token={token}", timeout=3) as qresp:
            assert qresp.status == 200 and "sessions" in json.load(qresp), qresp.status
        try:
            u = urllib.request.Request(f"{url}/api/sessions?token={token}", data=b"{}", headers={"Content-Type": "application/json"})
            urllib.request.urlopen(u, timeout=3)
            raise AssertionError("POST with query token must be rejected")
        except urllib.error.HTTPError as exc:
            assert exc.code == 401, exc.code
        with urllib.request.urlopen(url + "/api/health", timeout=3) as hresp:
            assert hresp.headers.get("X-Content-Type-Options") == "nosniff", hresp.headers
            assert hresp.headers.get("Referrer-Policy") == "no-referrer", hresp.headers
            assert hresp.headers.get("X-Frame-Options") == "DENY", hresp.headers
            assert hresp.headers.get("Cache-Control") == "no-store", hresp.headers
        request("/api/sessions", {}, 403, Origin="https://untrusted.invalid")
        request("/api/sessions", {"cwd": str(tmp)}, 403)
        request("/api/sessions", {"mode": "invalid"}, 400)
        created = request("/api/sessions", {"effort": "medium", "system_prompt": "SECRET_CONTEXT_XYZ"}, 201)
        assert created["effort"] == "medium"
        path = "/api/sessions/" + created["id"]
        request(path + "/mode", {"mode": "invalid"}, 400)
        request(path + "/mode", {"mode": "ask"}, 400)
        request(path + "/mode", {"mode": "plan"}, 400)
        request(path + "/permission", {"id": 1, "allow": True}, 404)
        request(path + "/prompt", {}, 400)
        prompt_res = request(path + "/prompt", {"text": "tool_task"}, 202)
        assert prompt_res["ok"] and "after_seq" in prompt_res

        def frames(cursor, query="", stop_after=1, sess_path=None):
            sp = sess_path or path
            req = urllib.request.Request(url + sp + "/events" + query, headers={
                "Authorization": f"Bearer {token}", "Last-Event-ID": str(cursor)})
            events = []
            seq = None
            ends = 0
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
                            ends += 1
                            if ends >= stop_after:
                                return events
            raise AssertionError("SSE closed before agent_end")

        events = frames(0)
        assert [e["type"] for _, e in events if e["type"].startswith("tool_")] == ["tool_start", "tool_end"]
        assert frames(events[0][0]) == events[1:]
        assert frames(0, "?after=" + str(events[-2][0])) == events[-1:]
        assert (w / "hello.txt").read_text() == "hello from mock\n"
        metrics_req = urllib.request.Request(url + "/api/metrics", headers={"Authorization": f"Bearer {token}"})
        with urllib.request.urlopen(metrics_req, timeout=5) as resp:
            assert resp.headers.get_content_type() == "text/plain", resp.headers.get("Content-Type")
            metrics = resp.read().decode()
        assert 'jig_info{version="' in metrics and "jig_sessions 1" in metrics, metrics
        assert "jig_events_total " in metrics and "jig_uptime_seconds " in metrics, metrics
        assert "jig_sessions_running 0" in metrics and "jig_sessions_queued 0" in metrics, metrics
        assert "jig_tool_calls_total 1" in metrics and "jig_turns_total 2" in metrics, metrics
        assert "jig_tokens_input_total 200" in metrics and "jig_tokens_output_total 24" in metrics, metrics
        assert "jig_tokens_cache_read_total 40" in metrics and "jig_cost_usd_total 0.000000" in metrics, metrics
        try:
            urllib.request.urlopen(url + "/api/metrics", timeout=3)
            raise AssertionError("metrics should require auth when token is set")
        except urllib.error.HTTPError as exc:
            assert exc.code == 401, exc.code
        exp_req = urllib.request.Request(url + path + "/export", headers={"Authorization": f"Bearer {token}"})
        with urllib.request.urlopen(exp_req, timeout=5) as resp:
            assert resp.headers.get_content_type() == "text/markdown"
            markdown = resp.read().decode()
        assert "# jig session" in markdown and "## User" in markdown and "tool_task" in markdown, markdown
        assert "tool `write`" in markdown and "Done writing hello.txt." in markdown, markdown
        renamed = request(path + "/title", {"title": "Renamed via API"}, 200)
        assert renamed["title"] == "Renamed via API", renamed
        assert request(path)["title"] == "Renamed via API"
        request(path + "/title", {}, 400)
        found = request("/api/sessions?q=Renamed")["sessions"]
        assert any(item["id"] == created["id"] and item["title"] == "Renamed via API" for item in found), found
        assert request("/api/sessions?q=no_such_anything")["sessions"] == []
        assert request(path + "/mode", {"mode": "auto"})["mode"] == "auto"
        assert request(path + "/thinking", {"effort": "low"})["effort"] == "low"
        forked = request(path + "/fork", {}, 201)
        assert forked["id"] != created["id"] and forked["messages"] == len(request(path)["messages"])
        # Verify per-session system_prompt took effect on the original session.
        ctx_res = request(path + "/prompt", {"text": "context_task"}, 202)
        assert ctx_res["ok"]
        ctx_events = frames(ctx_res["after_seq"])
        assert any(e.get("finalText") == "SAW_CONTEXT" for _, e in ctx_events), ctx_events

        # Per-session max_cost stops a turn before tool side effects.
        request("/api/sessions", {"max_cost": -1}, 400)
        budget = request("/api/sessions", {"model": "deepseek/deepseek-flash", "max_cost": 0.000001}, 201)
        bpath = "/api/sessions/" + budget["id"]
        b_res = request(bpath + "/prompt", {"text": "budget_task"}, 202)
        b_events = frames(b_res["after_seq"], sess_path=bpath)
        b_ends = [ev for _, ev in b_events if ev["type"] == "agent_end"]
        assert b_ends and b_ends[-1]["stopReason"] == "budget_exceeded" and "cost budget exceeded" in b_ends[-1]["error"], b_ends
        assert not [ev for _, ev in b_events if ev["type"] == "tool_start"], b_events
        assert not (w / "budget_should_not_exist.txt").exists()

        # Mid-turn steering on a fresh session: start a slow turn, queue one
        # follow-up, reject a third prompt with 409, then cancel the active
        # turn and verify the queued follow-up still completes.
        q_created = request("/api/sessions", {}, 201)
        qpath = "/api/sessions/" + q_created["id"]
        q1 = request(qpath + "/prompt", {"text": "slow_bash_task"}, 202)
        assert q1["ok"] and not q1.get("queued"), q1
        q2 = request(qpath + "/prompt", {"text": "say hi"}, 202)
        assert q2["ok"] and q2.get("queued") is True, q2
        assert request(qpath)["queued"] is True
        request(qpath + "/prompt", {"text": "third"}, 409)
        request(qpath + "/cancel", {}, 200)
        q_events = frames(q1["after_seq"], stop_after=2, sess_path=qpath)
        q_ends = [e for _, e in q_events if e["type"] == "agent_end"]
        assert len(q_ends) == 2, q_ends
        assert q_ends[0]["stopReason"] == "cancelled", q_ends[0]
        assert q_ends[1]["finalText"] == "MOCK_OK", q_ends[1]
        print("PASS http/sse server (steering queue)")
    finally:
        stop_process(p, "jig serve")


def test_mcp_resources(tmp: Path, base: str, env: dict):
    w = tmp / "work_mcp_res"; w.mkdir()
    ad = tmp / "agent_mcp_res"; ad.mkdir()
    mock_srv = Path(__file__).resolve().with_name("mock_mcp.py")
    log = tmp / "mcp_res.log"
    (ad / "mcp.json").write_text(json.dumps({"mcpServers": {"mockmcp": {
        "command": sys.executable, "args": [str(mock_srv), str(log)], "exposure": "direct"
    }}}))
    args = [str(BIN), "--agent-dir", str(ad), "--provider", "deepseek", "-m", "mock-model",
            "--base-url", base, "--api-key", "test-key", "--thinking", "high", "--no-skills",
            "--no-session", "--mode", "json", "-p", "mcp_resource_task"]
    r = run(args, w, env, timeout=40)
    assert r.returncode == 0, r.stderr
    events = [json.loads(line) for line in r.stdout.splitlines() if line.strip()]
    starts = [e for e in events if e["type"] == "tool_execution_start"]
    assert [e["toolName"] for e in starts] == ["mcp_list_resources", "mcp_read_resource"], starts
    ends = [e for e in events if e["type"] == "tool_execution_end"]
    assert len(ends) == 2 and all(not e["isError"] for e in ends), ends
    listed = ends[0]["result"]["content"][0]["text"]
    assert "file://lookup/alpha" in listed and "alpha record" in listed and "text/plain" in listed, listed
    read_text = ends[1]["result"]["content"][0]["text"]
    assert "QZX-RESOURCE-77" in read_text, read_text
    assert events[-1]["finalText"] == "MCP_RESOURCE_OK", events[-1]
    logged = [json.loads(l) for l in log.read_text().splitlines() if l.strip()]
    roots_replies = [e for e in logged if e.get("event") == "roots_reply"]
    assert roots_replies and roots_replies[0].get("error") is None, logged
    roots = roots_replies[0].get("roots") or []
    assert len(roots) == 1 and roots[0].get("name") == "workspace" and str(roots[0].get("uri", "")).startswith("file://"), roots
    print("PASS mcp resources (list + read over stdio, roots/list client capability)")


def test_mcp_prompts(tmp: Path, base: str, env: dict):
    w = tmp / "work_mcp_prompt"; w.mkdir()
    ad = tmp / "agent_mcp_prompt"; ad.mkdir()
    mock_srv = Path(__file__).resolve().with_name("mock_mcp.py")
    log = tmp / "mcp_prompt.log"
    (ad / "mcp.json").write_text(json.dumps({"mcpServers": {"mockmcp": {
        "command": sys.executable, "args": [str(mock_srv), str(log)], "exposure": "direct"
    }}}))
    args = [str(BIN), "--agent-dir", str(ad), "--provider", "deepseek", "-m", "mock-model",
            "--base-url", base, "--api-key", "test-key", "--thinking", "high", "--no-skills",
            "--no-session", "--mode", "json", "-p", "mcp_prompt_task"]
    r = run(args, w, env, timeout=40)
    assert r.returncode == 0, r.stderr
    events = [json.loads(line) for line in r.stdout.splitlines() if line.strip()]
    starts = [e for e in events if e["type"] == "tool_execution_start"]
    assert [e["toolName"] for e in starts] == ["mcp_list_prompts", "mcp_get_prompt"], starts
    ends = [e for e in events if e["type"] == "tool_execution_end"]
    assert len(ends) == 2 and all(not e["isError"] for e in ends), ends
    listed = ends[0]["result"]["content"][0]["text"]
    assert "review" in listed and "target*" in listed and "Review fixture prompt" in listed, listed
    prompted = ends[1]["result"]["content"][0]["text"]
    assert "QZX-PROMPT-88 target=alpha" in prompted and "[user]" in prompted, prompted
    assert events[-1]["finalText"] == "MCP_PROMPT_OK", events[-1]
    logged = [json.loads(l) for l in log.read_text().splitlines() if l.strip()]
    unknown = [e for e in logged if e.get("event") == "unknown_reply"]
    assert unknown and (unknown[0].get("error") or {}).get("code") == -32601, logged
    print("PASS mcp prompts (list + get over stdio with arguments schema, unsupported server request rejected)")


def test_mcp_sampling(tmp: Path, base: str, env: dict):
    w = tmp / "work_mcp_sampling"; w.mkdir()
    ad = tmp / "agent_mcp_sampling"; ad.mkdir()
    mock_srv = Path(__file__).resolve().with_name("mock_mcp.py")
    log = tmp / "mcp_sampling.log"
    (ad / "mcp.json").write_text(json.dumps({"mcpServers": {"mockmcp": {
        "command": sys.executable, "args": [str(mock_srv), str(log)], "exposure": "direct"
    }}}))
    args = [str(BIN), "--agent-dir", str(ad), "--provider", "deepseek", "-m", "mock-model",
            "--base-url", base, "--api-key", "test-key", "--thinking", "high", "--no-skills",
            "--no-session", "--mode", "json", "-p", "mcp_sampling_task"]
    r = run(args, w, env, timeout=40)
    assert r.returncode == 0, r.stderr
    events = [json.loads(line) for line in r.stdout.splitlines() if line.strip()]
    starts = [e for e in events if e["type"] == "tool_execution_start"]
    assert [e["toolName"] for e in starts] == ["lookup_record"], starts
    ends = [e for e in events if e["type"] == "tool_execution_end"]
    assert len(ends) == 1 and not ends[0]["isError"], ends
    assert "SAMPLING_TOOL:MOCK_OK" in ends[0]["result"]["content"][0]["text"], ends
    assert events[-1]["finalText"] == "MCP_SAMPLING_OK", events[-1]
    logged = [json.loads(l) for l in log.read_text().splitlines() if l.strip()]
    replies = [e for e in logged if e.get("event") == "sampling_reply"]
    assert replies and replies[0].get("error") is None, logged
    res = replies[0].get("result") or {}
    assert res.get("role") == "assistant" and (res.get("content") or {}).get("text") == "MOCK_OK", replies
    print("PASS mcp sampling (server-initiated sampling/createMessage answered by configured model)")


def test_web_tools(tmp: Path, base: str, env: dict):
    from urllib.parse import parse_qs, urlparse

    w = tmp / "work_web"; w.mkdir()
    ad = tmp / "agent_web"; ad.mkdir()

    class SearchHandler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, *args):
            pass

        def do_GET(self):
            parsed = urlparse(self.path)
            q = parse_qs(parsed.query).get("q", [""])[0]
            if "redirect" in q:
                self.send_response(302)
                port = self.server.server_port
                self.send_header("Location", f"http://localhost:{port}/evil")
                self.send_header("Content-Length", "0")
                self.end_headers()
                return
            body = (
                "<html><body>"
                '<div class="result"><a rel="nofollow" class="result__a" '
                'href="//duckduckgo.com/l/?uddg=https%3A%2F%2Fexample.test%2Fjig&amp;rut=x">'
                "JIG <b>Agent</b> Docs</a>"
                '<div class="result__snippet">JIG_RESULT_ONE first <b>jig</b> result &amp; more.</div></div>'
                '<div class="result"><a class="result__a" href="https://example.test/two">Two</a>'
                '<div class="result__snippet">JIG_RESULT_TWO second snippet</div></div>'
                "</body></html>"
            ).encode()
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

    with ThreadingHTTPServer(("127.0.0.1", 0), SearchHandler) as srv:
        threading.Thread(target=srv.serve_forever, daemon=True).start()
        try:
            web_env = dict(env, JIG_SEARCH_URL=f"http://127.0.0.1:{srv.server_port}/search?q=")
            r = run(base_args(ad, base) + ["--web-tools", "--no-session", "--mode", "json", "-p", "web_search_task"], w, web_env)
            assert r.returncode == 0, r.stderr
            events = [json.loads(line) for line in r.stdout.splitlines() if line.strip()]
            ends = [e for e in events if e["type"] == "tool_execution_end"]
            assert len(ends) == 1 and not ends[0]["isError"], ends
            text = ends[0]["result"]["content"][0]["text"]
            assert "JIG Agent Docs" in text and "https://example.test/jig" in text, text
            assert "JIG_RESULT_ONE first jig result & more." in text, text
            assert "Two" in text and "https://example.test/two" in text and "JIG_RESULT_TWO" in text, text
            assert "<b>" not in text and "&amp;" not in text, text
            assert events[-1]["finalText"] == "SEARCH_SAW_RESULTS", events[-1]

            # Redirects leaving the configured search origin are refused (SSRF guard).
            r = run(base_args(ad, base) + ["--web-tools", "--no-session", "--mode", "json", "-p", "web_search_redirect_task"], w, web_env)
            assert r.returncode == 0, r.stderr
            evs = [json.loads(line) for line in r.stdout.splitlines() if line.strip()]
            ends = [e for e in evs if e["type"] == "tool_execution_end"]
            assert len(ends) == 1 and ends[0]["isError"] is True, ends
            assert "refusing" in ends[0]["result"]["content"][0]["text"], ends
            assert evs[-1]["finalText"] == "SEARCH_REDIRECT_BLOCKED", evs[-1]

            # web_fetch keeps blocking private/loopback hosts.
            r = run(base_args(ad, base) + ["--web-tools", "--no-session", "--mode", "json", "-p", "web_fetch_private_task"], w, env)
            assert r.returncode == 0, r.stderr
            evs = [json.loads(line) for line in r.stdout.splitlines() if line.strip()]
            ends = [e for e in evs if e["type"] == "tool_execution_end"]
            assert len(ends) == 1 and ends[0]["isError"] is True, ends
            assert "refusing" in ends[0]["result"]["content"][0]["text"], ends
            assert evs[-1]["finalText"] == "FETCH_PRIVATE_DENIED", evs[-1]
        finally:
            srv.shutdown()
    print("PASS web_search (HTML parsing, URL decoding, redirect SSRF guard) and web_fetch SSRF")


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

    # Network policy: --net on permits outbound loopback; --net off blocks it.
    srv = socket.socket()
    srv.bind(("127.0.0.1", 0))
    srv.listen(5)
    srv.settimeout(5)
    port = srv.getsockname()[1]
    probe = f"import socket; s=socket.create_connection(('127.0.0.1',{port}),2); print('CONNECTED'); s.close()"
    try:
        net_ok = run([str(BIN), "__sandbox", "--write", real_cwd, "--net", "on", "--", sys.executable, "-c", probe], Path(real_cwd), env)
        assert net_ok.returncode == 0 and "CONNECTED" in net_ok.stdout, (net_ok.returncode, net_ok.stdout, net_ok.stderr)
        net_denied = run([str(BIN), "__sandbox", "--write", real_cwd, "--net", "off", "--", sys.executable, "-c", probe], Path(real_cwd), env)
        assert net_denied.returncode != 0 and "CONNECTED" not in net_denied.stdout, (net_denied.returncode, net_denied.stdout, net_denied.stderr)
    finally:
        srv.close()

    # CLI flag validates and reports effective policy.
    ad = tmp / "agent_sb"; ad.mkdir()
    dr = run([str(BIN), "doctor", "--agent-dir", str(ad), "--sandbox", "workspace-write", "--sandbox-net", "off"], Path(real_cwd), env)
    assert dr.returncode == 0 and "sandbox network: off" in dr.stdout, dr.stdout + dr.stderr
    bad = run([str(BIN), "doctor", "--agent-dir", str(ad), "--sandbox-net", "bogus"], Path(real_cwd), env)
    assert bad.returncode != 0 and "--sandbox-net must be on, off, or auto" in (bad.stderr + bad.stdout), bad.stdout + bad.stderr

    # Agent bash tool honors the policy end to end.
    # Regression guard: a workspace located inside TMPDIR must still not be
    # able to write to a sibling via `../escape.txt` (temp root confinement).
    esc_ws = tmp / "sbx_escape_ws"; esc_ws.mkdir()
    esc_tmp = esc_ws / ".eval-cache" / "tmp"; esc_tmp.mkdir(parents=True)
    ad_esc = tmp / "agent_sbx_esc"; ad_esc.mkdir()
    esc_env = dict(env, TMPDIR=str(esc_tmp))
    esc_run = run(base_args(ad_esc, base) + ["--permission", "auto", "--sandbox", "workspace-write",
                                             "--no-session", "--mode", "json", "-p", "bash_escape_task"],
                  esc_ws, esc_env, timeout=60)
    assert esc_run.returncode == 0, esc_run.stderr
    esc_ev = [json.loads(l) for l in esc_run.stdout.splitlines() if l.strip()]
    assert esc_ev[-1]["finalText"] == "BASH_ESCAPE_BLOCKED", esc_ev[-1]
    assert not (tmp / "escape.txt").exists(), "bash escaped the workspace via a temp root"
    esc_tool = [e for e in esc_ev if e["type"] == "tool_execution_end"][0]
    assert esc_tool["isError"] and "sandbox hint" in esc_tool["result"]["content"][0]["text"], esc_tool
    if sys.platform == "darwin":
        sys_tmp = str(Path(subprocess.check_output(["getconf", "DARWIN_USER_TEMP_DIR"], text=True).strip()).resolve())
        mk = run([str(BIN), "__sandbox", "--write", real_cwd, "--mktemp", sys_tmp, "--net", "on", "--",
                  "/bin/sh", "-c", 'd=$(mktemp -d) && echo mk-ok > "$d/f" && cat "$d/f" && rm -rf "$d"'],
                 Path(real_cwd), env)
        assert mk.returncode == 0 and "mk-ok" in mk.stdout, (mk.stdout, mk.stderr)
    srv2 = socket.socket()
    srv2.bind(("127.0.0.1", 0))
    srv2.listen(5)
    srv2.settimeout(5)
    port2 = srv2.getsockname()[1]
    try:
        off_run = run(base_args(ad, base) + ["--sandbox", "workspace-write", "--sandbox-net", "off", "--no-session", "--mode", "json", "-p", f"sandbox_net_task {port2}"], Path(real_cwd), env, timeout=60)
        assert off_run.returncode == 0, off_run.stderr
        off_ev = [json.loads(l) for l in off_run.stdout.splitlines() if l.strip()]
        assert off_ev[-1]["finalText"] == "SANDBOX_NET_BLOCKED", off_ev[-1]
        on_run = run(base_args(ad, base) + ["--sandbox", "workspace-write", "--sandbox-net", "on", "--no-session", "--mode", "json", "-p", f"sandbox_net_task {port2}"], Path(real_cwd), env, timeout=60)
        assert on_run.returncode == 0, on_run.stderr
        on_ev = [json.loads(l) for l in on_run.stdout.splitlines() if l.strip()]
        assert on_ev[-1]["finalText"] == "SANDBOX_NET_OPEN", on_ev[-1]
    finally:
        srv2.close()
    print("PASS sandbox helper (write confinement, network on/off policy in helper + agent bash, CLI flag validation)")


def test_anthropic_adapter(tmp: Path, base: str, env: dict):
    w = tmp / "work10"; w.mkdir(); ad = tmp / "agent10"; ad.mkdir()
    r = run([str(BIN), "--agent-dir", str(ad), "--provider", "anthropic", "-m", "claude-sonnet-5-5",
             "--base-url", base.removesuffix("v1"), "--api-key", "test-key", "--no-mcp", "--no-skills",
             "--no-session", "--mode", "json", "-p", "hi"], w, env)
    assert r.returncode == 0, r.stderr
    events = [json.loads(l) for l in r.stdout.splitlines() if l.strip()]
    assert events[-1]["finalText"] == "ANTHROPIC_OK", events[-1]
    print("PASS anthropic messages adapter")


def test_responses_adapter(tmp: Path, base: str, env: dict):
    w = tmp / "work_resp"; w.mkdir(); ad = tmp / "agent_resp"; ad.mkdir()
    (w / "hello.txt").write_text("hello from mock\n")
    args = [str(BIN), "--agent-dir", str(ad), "--provider", "resp-custom", "--wire", "responses",
            "-m", "mock-model", "--base-url", base, "--api-key", "test-key", "--thinking", "high",
            "--no-mcp", "--no-skills"]
    r = run(args + ["--no-session", "--mode", "json", "-p", "hi"], w, env)
    assert r.returncode == 0, r.stderr
    events = [json.loads(l) for l in r.stdout.splitlines() if l.strip()]
    assert events[-1]["finalText"] == "RESPONSES_OK", events[-1]
    turns = [e for e in events if e.get("type") == "turn_end"]
    assert turns, events
    blocks = turns[-1]["message"]["content"]
    assert any(b.get("type") == "thinking" and b.get("thinking") == "RESPONSES_THINK" for b in blocks), blocks
    assert any(b.get("type") == "text" and b.get("text") == "RESPONSES_OK" for b in blocks), blocks
    assert turns[-1]["message"]["usage"].get("cacheRead") == 10, turns[-1]
    assert turns[-1]["message"]["usage"].get("output") == 7, turns[-1]

    r = run(args + ["--no-session", "--mode", "json", "-p", "responses_tool_task"], w, env)
    assert r.returncode == 0, r.stderr
    events = [json.loads(l) for l in r.stdout.splitlines() if l.strip()]
    starts = [e for e in events if e["type"] == "tool_execution_start"]
    ends = [e for e in events if e["type"] == "tool_execution_end"]
    assert starts and starts[0]["toolName"] == "read" and starts[0]["args"].get("path") == "hello.txt", starts
    assert len(ends) == 1 and not ends[0]["isError"] and "hello from mock" in ends[0]["result"]["content"][0]["text"], ends
    assert events[-1]["finalText"] == "RESPONSES_TOOL_OK", events[-1]

    r = run(args + ["--no-session", "--mode", "json", "-p", "responses_plain_task"], w, env)
    assert r.returncode == 0, r.stderr
    events = [json.loads(l) for l in r.stdout.splitlines() if l.strip()]
    assert events[-1]["finalText"] == "RESPONSES_PLAIN_OK", events[-1]

    r = run(args + ["--no-session", "--mode", "json", "-p", "responses_error_task"], w, env)
    assert r.returncode != 0 or "mock responses failure" in (r.stdout + r.stderr), (r.returncode, r.stdout, r.stderr)

    # Vision capability is enabled for the preset; degraded path when disabled.
    png = w / "tiny.png"
    png.write_bytes(base64.b64decode("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="))
    r = run(args + ["--no-session", "--mode", "json", "--image", str(png), "-p", "responses_image_task"], w, env)
    assert r.returncode == 0, r.stderr
    events = [json.loads(l) for l in r.stdout.splitlines() if l.strip()]
    assert events[-1]["finalText"] == "SAW_IMAGE_RESPONSES", events[-1]
    env_novis = dict(env, JIG_MODEL_VISION="0")
    r = run(args + ["--no-session", "--mode", "json", "--image", str(png), "-p", "responses_image_task"], w, env_novis)
    assert r.returncode == 0, r.stderr
    events = [json.loads(l) for l in r.stdout.splitlines() if l.strip()]
    assert events[-1]["finalText"] == "DEGRADED_IMAGE_RESPONSES", events[-1]
    print("PASS openai responses adapter (SSE text+thinking, streamed function call, plain JSON fallback, failure, images)")


def test_tui_auto(tmp: Path, base: str, env: dict):
    w = tmp / "work11"; w.mkdir(); ad = tmp / "agent11"; ad.mkdir()
    master, slave = pty.openpty()
    import fcntl
    fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 34, 110, 0, 0))
    tenv = env.copy(); tenv["TERM"] = "xterm-256color"; tenv.pop("NO_COLOR", None)
    p = subprocess.Popen(base_args(ad, base) + ["--no-session"], cwd=w, env=tenv,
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
    drain(0.8)
    os.write(master, b"tool_task\r")
    deadline = time.time() + 8
    while time.time() < deadline and not (w / "hello.txt").exists():
        drain(0.2)
    assert (w / "hello.txt").read_text() == "hello from mock\n", buf[-400:]
    drain(0.5)
    assert b"APPROVAL REQUIRED" not in buf, buf[-500:]
    os.write(master, b"\x04")
    end = time.time() + 4
    while time.time() < end and p.poll() is None:
        drain(0.1)
    if p.poll() is None:
        p.kill(); p.wait(); raise AssertionError("tui auto did not exit")
    assert_no_leaks(buf, "tui auto over PTY")
    print("PASS tui auto mode (workspace write without prompts)")


def test_tui_program_status(tmp: Path, base: str, env: dict):
    w = tmp / "work_osc"; w.mkdir(); ad = tmp / "agent_osc"; ad.mkdir()
    master, slave = pty.openpty()
    import fcntl
    fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 34, 110, 0, 0))
    tenv = env.copy(); tenv["TERM"] = "xterm-256color"; tenv.pop("NO_COLOR", None)
    tenv["JIG_PROGRAM_STATUS"] = "1"
    for k in ("REX_BLOCK", "TMUX", "STY"):
        tenv.pop(k, None)
    p = subprocess.Popen(base_args(ad, base) + ["--no-session"], cwd=w, env=tenv,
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
    assert evs[2] == b"\x1b]7501;state=done:app=jig\x1b\\", evs
    assert not any(b"kind=permission" in e for e in evs), evs
    os.write(master, b"\x04")
    end = time.time() + 4
    while time.time() < end and p.poll() is None:
        drain(0.1)
    if p.poll() is None:
        p.kill(); p.wait(); raise AssertionError("tui program status did not exit")
    assert_no_leaks(buf, "tui program status over PTY")
    print("PASS tui OSC 7501 program status")


def test_parallel_tools(tmp: Path, base: str, env: dict):
    w = tmp / "work_parallel"; w.mkdir()
    ad = tmp / "agent_parallel"; ad.mkdir()
    (w / "a.txt").write_text("AAA_LINE\n")
    (w / "b.txt").write_text("BBB_LINE\n")
    (w / "c.txt").write_text("CCC_LINE\n")
    r = run(base_args(ad, base) + ["--no-session", "--mode", "json", "-p", "parallel_reads_task"], w, env)
    assert r.returncode == 0, r.stderr
    events = [json.loads(line) for line in r.stdout.splitlines() if line.strip()]
    starts = [e for e in events if e["type"] == "tool_execution_start"]
    ends = [e for e in events if e["type"] == "tool_execution_end"]
    assert [e["args"].get("path") for e in starts] == ["a.txt", "b.txt", "c.txt"], starts
    assert [e["toolCallId"] for e in ends] == ["call_pr1", "call_pr2", "call_pr3"], ends
    assert all(not e["isError"] for e in ends), ends
    contents = [e["result"]["content"][0]["text"] for e in ends]
    assert "AAA_LINE" in contents[0] and "BBB_LINE" in contents[1] and "CCC_LINE" in contents[2], contents
    assert events[-1]["finalText"] == "PARALLEL_DONE", events[-1]
    print("PASS parallel read-only tool scheduling (bounded concurrency, ordered results)")


def test_browser_tools(tmp: Path, base: str, env: dict):
    import base64 as b64
    import hashlib
    import struct

    w = tmp / "work_browser"; w.mkdir()
    ad = tmp / "agent_browser"; ad.mkdir()
    state = {"url": "about:blank", "nav": []}

    class MockCdp(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, *args):
            pass

        def send_ws_text(self, data: bytes):
            n = len(data)
            if n <= 125:
                self.wfile.write(bytes([0x81, n]) + data)
            elif n <= 0xffff:
                self.wfile.write(bytes([0x81, 126]) + struct.pack("!H", n) + data)
            else:
                self.wfile.write(bytes([0x81, 127]) + struct.pack("!Q", n) + data)
            self.wfile.flush()

        def do_GET(self):
            if self.path == "/json/list":
                port = self.server.server_port
                payload = json.dumps([{
                    "id": "mock",
                    "type": "page",
                    "url": "about:blank",
                    "webSocketDebuggerUrl": f"ws://127.0.0.1:{port}/devtools/page/mock",
                }]).encode()
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(payload)))
                self.end_headers()
                self.wfile.write(payload)
                return
            if self.path == "/devtools/page/mock" and self.headers.get("Upgrade", "").lower() == "websocket":
                key = self.headers.get("Sec-WebSocket-Key", "")
                accept = b64.b64encode(hashlib.sha1((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").encode()).digest()).decode()
                self.wfile.write((
                    "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
                    f"Sec-WebSocket-Accept: {accept}\r\n\r\n"
                ).encode())
                self.wfile.flush()
                self.close_connection = True
                while True:
                    b1 = self.rfile.read(1)
                    if not b1:
                        break
                    b2 = self.rfile.read(1)
                    if not b2:
                        break
                    op = b1[0] & 0x0f
                    masked = (b2[0] & 0x80) != 0
                    ln = b2[0] & 0x7f
                    if ln == 126:
                        ln = struct.unpack("!H", self.rfile.read(2))[0]
                    elif ln == 127:
                        ln = struct.unpack("!Q", self.rfile.read(8))[0]
                    mask = self.rfile.read(4) if masked else b""
                    payload = self.rfile.read(ln)
                    if masked:
                        payload = bytes(c ^ mask[i % 4] for i, c in enumerate(payload))
                    if op == 8:
                        break
                    if op == 9:
                        self.wfile.write(bytes([0x8A, len(payload)]) + payload)
                        self.wfile.flush()
                        continue
                    if op != 1:
                        continue
                    msg = json.loads(payload.decode())
                    mid = msg.get("id")
                    method = msg.get("method")
                    params = msg.get("params", {})
                    if method == "Page.enable":
                        res = {}
                    elif method == "Page.navigate":
                        state["url"] = params.get("url", "")
                        state["nav"].append(state["url"])
                        res = {"frameId": "1"}
                    elif method == "Runtime.evaluate":
                        expr = params.get("expression", "")
                        if "throw" in expr:
                            resp = {"jsonrpc": "2.0", "id": mid, "result": {
                                "exceptionDetails": {"text": "Uncaught", "exception": {"description": "Error: mock exception"}}
                            }}
                            self.send_ws_text(json.dumps(resp).encode())
                            continue
                        if "/*jig-click*/" in expr:
                            val = "JIG_CLICKED"
                        elif "/*jig-fill*/" in expr:
                            val = "JIG_FILLED"
                        elif "/*jig-wait*/" in expr:
                            val = "JIG_FOUND"
                        elif "#out" in expr:
                            val = "Hello jig"
                        elif "readyState" in expr:
                            val = "complete"
                        elif "document.title" in expr:
                            val = "Mock Page"
                        elif "location.href" in expr:
                            val = state["url"]
                        elif "#main" in expr:
                            val = "Main Content For Tests"
                        elif "innerText" in expr:
                            val = "Full page visible text"
                        elif "2+2" in expr:
                            val = 4
                        else:
                            val = expr
                        res = {"result": {"type": "string" if isinstance(val, str) else "number", "value": val}}
                    elif method == "Page.captureScreenshot":
                        res = {"data": b64.b64encode(TINY_PNG).decode()}
                    else:
                        res = {}
                    resp = {"jsonrpc": "2.0", "id": mid, "result": res}
                    self.send_ws_text(json.dumps(resp).encode())
                return
            self.send_error(404)

    with ThreadingHTTPServer(("127.0.0.1", 0), MockCdp) as srv:
        threading.Thread(target=srv.serve_forever, daemon=True).start()
        try:
            bro_env = dict(env, JIG_CDP_WS=f"ws://127.0.0.1:{srv.server_port}/devtools/page/mock")
            r = run(base_args(ad, base) + ["--browser-tools", "--no-session", "--mode", "json", "-p", "browser_task"], w, bro_env, timeout=30)
            assert r.returncode == 0, r.stderr
            events = [json.loads(line) for line in r.stdout.splitlines() if line.strip()]
            starts = [e for e in events if e["type"] == "tool_execution_start"]
            ends = [e for e in events if e["type"] == "tool_execution_end"]
            assert [e["toolName"] for e in starts] == ["browser"] * 4, starts
            assert [e["args"].get("action") for e in starts] == ["navigate", "evaluate", "text", "screenshot"], starts
            assert all(not e["isError"] for e in ends), ends
            nav_out = ends[0]["result"]["content"][0]["text"]
            assert "Navigated to https://example.test/page" in nav_out and "Title: Mock Page" in nav_out, nav_out
            assert ends[1]["result"]["content"][0]["text"] == "4", ends[1]
            assert "Main Content For Tests" in ends[2]["result"]["content"][0]["text"], ends[2]
            assert "Saved screenshot" in ends[3]["result"]["content"][0]["text"], ends[3]
            assert (w / "shot.png").read_bytes() == TINY_PNG
            assert state["nav"] == ["https://example.test/page"], state

            # JS exceptions surface as tool errors.
            r = run(base_args(ad, base) + ["--browser-tools", "--no-session", "--mode", "json", "-p", "browser_error_task"], w, bro_env, timeout=30)
            assert r.returncode == 0, r.stderr
            evs = [json.loads(line) for line in r.stdout.splitlines() if line.strip()]
            ends = [e for e in evs if e["type"] == "tool_execution_end"]
            assert len(ends) == 1 and ends[0]["isError"] is True, ends
            assert "mock exception" in ends[0]["result"]["content"][0]["text"], ends
            assert evs[-1]["finalText"] == "BROWSER_ERR_OK", evs[-1]

            # Screenshot paths outside the workspace are rejected.
            r = run(base_args(ad, base) + ["--browser-tools", "--no-session", "--mode", "json", "-p", "browser_path_task"], w, bro_env, timeout=30)
            assert r.returncode == 0, r.stderr
            evs = [json.loads(line) for line in r.stdout.splitlines() if line.strip()]
            ends = [e for e in evs if e["type"] == "tool_execution_end"]
            assert len(ends) == 1 and ends[0]["isError"] is True, ends
            assert "inside the workspace" in ends[0]["result"]["content"][0]["text"], ends
            assert not (tmp / "escape.png").exists()
            assert evs[-1]["finalText"] == "BROWSER_PATH_BLOCKED", evs[-1]

            # click / fill / wait actions.
            r = run(base_args(ad, base) + ["--browser-tools", "--no-session", "--mode", "json", "-p", "browser_interact_task https://example.test/form"], w, bro_env, timeout=30)
            assert r.returncode == 0, r.stderr
            evs = [json.loads(line) for line in r.stdout.splitlines() if line.strip()]
            starts = [e for e in evs if e["type"] == "tool_execution_start"]
            ends = [e for e in evs if e["type"] == "tool_execution_end"]
            assert [e["args"].get("action") for e in starts] == ["navigate", "fill", "click", "wait", "text"], starts
            assert all(not e["isError"] for e in ends), ends
            assert evs[-1]["finalText"] == "BROWSER_INTERACT_OK", evs[-1]
        finally:
            srv.shutdown()
    print("PASS browser tool (CDP websocket, navigate/evaluate/text/screenshot/click/fill/wait, exceptions, workspace path guard)")


def test_browser_real_chrome(tmp: Path, base: str, env: dict):
    import shutil
    chrome = os.environ.get("JIG_CHROME", "")
    if not chrome:
        for cand in (
            "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
            "/Applications/Chromium.app/Contents/MacOS/Chromium",
            "/Applications/Microsoft Edge.app/Contents/MacOS/Microsoft Edge",
        ):
            if Path(cand).is_file():
                chrome = cand
                break
    if not chrome:
        for name in ("google-chrome", "google-chrome-stable", "chromium", "chromium-browser"):
            found = shutil.which(name)
            if found:
                chrome = found
                break
    if not chrome:
        print("SKIP real Chrome browser test (no Chrome/Chromium found)")
        return
    w = tmp / "work_browser_real"; w.mkdir()
    ad = tmp / "agent_browser_real"; ad.mkdir()

    class RealPage(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, *args):
            pass

        def do_GET(self):
            if self.path.startswith("/form"):
                body = b"<html><head><title>Form</title></head><body><input id='name'><button id='btn' onclick=\"document.getElementById('out').textContent='Hello '+document.getElementById('name').value\">Go</button><div id='out'></div></body></html>"
            else:
                body = b"<html><head><title>Real Chrome OK</title></head><body><div id='main'>Hello Real Chrome</div></body></html>"
            self.send_response(200)
            self.send_header("Content-Type", "text/html")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

    with ThreadingHTTPServer(("127.0.0.1", 0), RealPage) as page:
        threading.Thread(target=page.serve_forever, daemon=True).start()
        try:
            url = f"http://127.0.0.1:{page.server_port}/"
            real_env = dict(env, JIG_CHROME=chrome)
            r = run(base_args(ad, base) + ["--browser-tools", "--no-session", "--mode", "json",
                                           "-p", f"browser_real_task {url}"], w, real_env, timeout=60)
            assert r.returncode == 0, r.stderr
            events = [json.loads(line) for line in r.stdout.splitlines() if line.strip()]
            assert events[-1]["finalText"] == "REAL_BROWSER_OK", events[-1]

            url_form = f"http://127.0.0.1:{page.server_port}/form"
            r2 = run(base_args(ad, base) + ["--browser-tools", "--no-session", "--mode", "json",
                                            "-p", f"browser_interact_task {url_form}"], w, real_env, timeout=60)
            assert r2.returncode == 0, r2.stderr
            events2 = [json.loads(line) for line in r2.stdout.splitlines() if line.strip()]
            assert events2[-1]["finalText"] == "BROWSER_INTERACT_OK", events2[-1]
        finally:
            page.shutdown()
    print("PASS real headless Chrome browser automation (navigate, text, fill/click/wait form interaction)")


def test_codemode(tmp: Path, base: str, env: dict):
    w = tmp / "work_codemode"; w.mkdir()
    ad = tmp / "agent_codemode"; ad.mkdir()
    r = run(base_args(ad, base) + ["--codemode", "--no-session", "--mode", "json", "-p", "codemode_task"], w, env, timeout=90)
    assert r.returncode == 0, r.stderr
    events = [json.loads(line) for line in r.stdout.splitlines() if line.strip()]
    starts = [e for e in events if e["type"] == "tool_execution_start"]
    ends = [e for e in events if e["type"] == "tool_execution_end"]
    assert starts and starts[0]["toolName"] == "codemode", starts
    assert len(ends) == 1 and not ends[0]["isError"], ends
    text = ends[0]["result"]["content"][0]["text"]
    for needle in ["blocked=true", "shell=CODEMODE_SHELL", "recurse=tool 'codemode' is not available inside codemode", "denied=Permission denied", "CM_LOG", "after-write=true"]:
        assert needle in text, (needle, text)
    assert events[-1]["finalText"] == "CODEMODE_OK", events[-1]
    assert (w / "cm_note.txt").read_text() == "CODEMODE_WRITE"
    assert not (tmp / "escape_cm.txt").exists()

    # Without --codemode the tool is not exposed.
    r = run(base_args(ad, base) + ["--no-session", "--mode", "json", "-p", "codemode_task"], w, env, timeout=60)
    assert r.returncode == 0, r.stderr
    events = [json.loads(line) for line in r.stdout.splitlines() if line.strip()]
    ends = [e for e in events if e["type"] == "tool_execution_end"]
    assert len(ends) == 1 and ends[0]["isError"] is True, ends
    assert "unknown tool" in ends[0]["result"]["content"][0]["text"], ends
    assert events[-1]["finalText"].startswith("CODEMODE_FAIL"), events[-1]
    print("PASS sandboxed JS codemode (mediated tools, Node --permission fs block, recursion/policy denial, opt-in)")


def test_nested_subagents(tmp: Path, base: str, env: dict):
    w = tmp / "work_nested"; w.mkdir()
    ad = tmp / "agent_nested"; ad.mkdir()
    r = run(base_args(ad, base) + ["--subagents", "--no-session", "--mode", "json", "-p", "nested_root_task"], w, env, timeout=40)
    assert r.returncode == 0, r.stderr
    events = [json.loads(line) for line in r.stdout.splitlines() if line.strip()]
    starts = [e for e in events if e["type"] == "tool_execution_start"]
    ends = [e for e in events if e["type"] == "tool_execution_end"]
    assert starts and starts[0]["toolName"] == "task", starts
    assert len(ends) == 1 and not ends[0]["isError"], ends
    report = ends[0]["result"]["content"][0]["text"]
    assert "NESTED_CHILD_OK" in report and "profile general" in report, report
    assert events[-1]["finalText"] == "NESTED_ROOT_OK", events[-1]
    print("PASS nested sub-agents (depth 2, child delegates explore grandchild)")


def test_background_subagents(tmp: Path, base: str, env: dict):
    w = tmp / "work_bg_task"; w.mkdir()
    ad = tmp / "agent_bg_task"; ad.mkdir()
    r = run(base_args(ad, base) + ["--subagents", "--no-session", "--mode", "json", "-p", "bg_task_task"], w, env, timeout=40)
    assert r.returncode == 0, r.stderr
    events = [json.loads(line) for line in r.stdout.splitlines() if line.strip()]
    starts = [e for e in events if e["type"] == "tool_execution_start"]
    ends = [e for e in events if e["type"] == "tool_execution_end"]
    assert starts[0]["toolName"] == "task" and starts[0]["args"].get("run_in_background") is True, starts
    assert any(e["toolName"] == "task_output" for e in starts), starts
    assert all(not e["isError"] for e in ends), ends
    assert any("CHILD_ONE_REPORT" in e["result"]["content"][0]["text"] for e in ends if e["toolName"] == "task_output"), ends
    assert events[-1]["finalText"] == "BG_TASK_OK", events[-1]

    r = run(base_args(ad, base) + ["--subagents", "--no-session", "--mode", "json", "-p", "bg_kill_task"], w, env, timeout=40)
    assert r.returncode == 0, r.stderr
    events = [json.loads(line) for line in r.stdout.splitlines() if line.strip()]
    starts = [e for e in events if e["type"] == "tool_execution_start"]
    assert [e["toolName"] for e in starts[:2]] == ["task", "task_kill"], starts
    assert events[-1]["finalText"] == "BG_KILL_OK", events[-1]
    print("PASS background sub-agent tasks (run_in_background, task_output polling, task_kill cancellation)")


def test_plugins(tmp: Path, base: str, env: dict):
    w = tmp / "work_plugins"; w.mkdir()
    ad = tmp / "agent_plugins"; ad.mkdir()
    pdir = ad / "plugins"; pdir.mkdir()
    fixtures = Path(__file__).resolve().parent
    (pdir / "mock_plugin.mjs").write_text((fixtures / "mock_plugin.mjs").read_text())
    (pdir / "math_plugin.ts").write_text((fixtures / "math_plugin.ts").read_text())

    # JS plugin tool: discovered, exposed as plugin_<name>_<tool>, executed with ctx.
    r = run(base_args(ad, base) + ["--no-session", "--mode", "json", "-p", "plugin_task"], w, env, timeout=30)
    assert r.returncode == 0, r.stderr
    events = [json.loads(line) for line in r.stdout.splitlines() if line.strip()]
    starts = [e for e in events if e["type"] == "tool_execution_start"]
    ends = [e for e in events if e["type"] == "tool_execution_end"]
    assert starts and starts[0]["toolName"] == "plugin_mock_plugin_echo", starts
    assert len(ends) == 1 and not ends[0]["isError"], ends
    assert "PLUGIN_ECHO:hello:cwd" in ends[0]["result"]["content"][0]["text"], ends
    assert events[-1]["finalText"] == "PLUGIN_OK", events[-1]

    # TS plugin tool runs through Node native type stripping.
    r = run(base_args(ad, base) + ["--no-session", "--mode", "json", "-p", "plugin_ts_task"], w, env, timeout=30)
    assert r.returncode == 0, r.stderr
    events = [json.loads(line) for line in r.stdout.splitlines() if line.strip()]
    ends = [e for e in events if e["type"] == "tool_execution_end"]
    assert len(ends) == 1 and not ends[0]["isError"], ends
    assert ends[0]["result"]["content"][0]["text"].strip() == "5", ends
    assert events[-1]["finalText"] == "PLUGIN_TS_OK", events[-1]

    # Plugin handler exceptions are reported as tool errors.
    r = run(base_args(ad, base) + ["--no-session", "--mode", "json", "-p", "plugin_error_task"], w, env, timeout=30)
    assert r.returncode == 0, r.stderr
    events = [json.loads(line) for line in r.stdout.splitlines() if line.strip()]
    ends = [e for e in events if e["type"] == "tool_execution_end"]
    assert len(ends) == 1 and ends[0]["isError"] is True, ends
    assert "plugin boom" in ends[0]["result"]["content"][0]["text"], ends
    assert events[-1]["finalText"] == "PLUGIN_ERR_OK", events[-1]

    # --no-plugins removes plugin tools.
    r = run(base_args(ad, base) + ["--no-plugins", "--no-session", "--mode", "json", "-p", "plugin_disabled_task"], w, env, timeout=30)
    assert r.returncode == 0, r.stderr
    events = [json.loads(line) for line in r.stdout.splitlines() if line.strip()]
    ends = [e for e in events if e["type"] == "tool_execution_end"]
    assert len(ends) == 1 and ends[0]["isError"] is True, ends
    assert "unknown tool" in ends[0]["result"]["content"][0]["text"], ends
    assert events[-1]["finalText"] == "PLUGIN_DISABLED_OK", events[-1]
    print("PASS JS/TS plugins (discovery, mjs + ts tools, errors, --no-plugins)")


def test_lsp_diagnostics(tmp: Path, base: str, env: dict):
    w = tmp / "work_lsp"; w.mkdir()
    ad = tmp / "agent_lsp"; ad.mkdir()
    mock_lsp = Path(__file__).resolve().with_name("mock_lsp.py")
    log_path = tmp / "lsp.log"
    (ad / "lsp.json").write_text(json.dumps({"servers": [{
        "name": "mock",
        "command": sys.executable,
        "args": [str(mock_lsp), str(log_path)],
        "extensions": [".mock"],
        "language_id": "mocklang",
        "timeout_ms": 3000,
    }]}))
    (w / "checked.mock").write_text("first\nBAD explicit\n")

    # Automatic post-write diagnostics are appended to the write tool result.
    r = run(base_args(ad, base) + ["--no-session", "--mode", "json", "-p", "lsp_edit_task"], w, env, timeout=30)
    assert r.returncode == 0, r.stderr
    events = [json.loads(line) for line in r.stdout.splitlines() if line.strip()]
    ends = [e for e in events if e["type"] == "tool_execution_end"]
    assert len(ends) == 1 and not ends[0]["isError"], ends
    write_out = ends[0]["result"]["content"][0]["text"]
    assert "LSP diagnostics:" in write_out and "found BAD token" in write_out, write_out
    assert "sample.mock:2:" in write_out and "[BAD01]" in write_out and "(mocklsp)" in write_out, write_out
    assert events[-1]["finalText"] == "LSP_SEEN_DIAG", events[-1]

    # Explicit lsp_diagnostics tool on an existing file.
    r = run(base_args(ad, base) + ["--no-session", "--mode", "json", "-p", "lsp_tool_task"], w, env, timeout=30)
    assert r.returncode == 0, r.stderr
    events = [json.loads(line) for line in r.stdout.splitlines() if line.strip()]
    starts = [e for e in events if e["type"] == "tool_execution_start"]
    ends = [e for e in events if e["type"] == "tool_execution_end"]
    assert starts and starts[0]["toolName"] == "lsp_diagnostics" and starts[0]["args"].get("path") == "checked.mock", starts
    assert len(ends) == 1 and not ends[0]["isError"], ends
    diag_text = ends[0]["result"]["content"][0]["text"]
    assert "checked.mock:2:" in diag_text and "found BAD token" in diag_text, diag_text
    assert events[-1]["finalText"] == "LSP_TOOL_OK", events[-1]

    # Clean files produce no diagnostics and are not cluttered.
    r = run(base_args(ad, base) + ["--no-session", "--mode", "json", "-p", "lsp_clean_task"], w, env, timeout=30)
    assert r.returncode == 0, r.stderr
    events = [json.loads(line) for line in r.stdout.splitlines() if line.strip()]
    ends = [e for e in events if e["type"] == "tool_execution_end"]
    assert len(ends) == 1 and not ends[0]["isError"], ends
    assert "LSP diagnostics" not in ends[0]["result"]["content"][0]["text"], ends
    assert events[-1]["finalText"] == "LSP_CLEAN_OK", events[-1]

    # Edit after open sends didChange and updates diagnostics to clean.
    r = run(base_args(ad, base) + ["--no-session", "--mode", "json", "-p", "lsp_edit_existing_task"], w, env, timeout=30)
    assert r.returncode == 0, r.stderr
    events = [json.loads(line) for line in r.stdout.splitlines() if line.strip()]
    ends = [e for e in events if e["type"] == "tool_execution_end"]
    assert len(ends) == 2 and all(not e["isError"] for e in ends), ends
    assert "found BAD token" in ends[0]["result"]["content"][0]["text"], ends[0]
    assert "LSP diagnostics" not in ends[1]["result"]["content"][0]["text"], ends[1]
    assert events[-1]["finalText"] == "LSP_EDIT_CLEAN", events[-1]

    # A missing LSP binary degrades without failing the write tool.
    ad_bad = tmp / "agent_lsp_bad"; ad_bad.mkdir()
    (ad_bad / "lsp.json").write_text(json.dumps({"servers": [{
        "name": "missing",
        "command": "/nonexistent/jig-lsp-binary-xyz",
        "extensions": [".mock"],
        "timeout_ms": 1000,
    }]}))
    r = run(base_args(ad_bad, base) + ["--no-session", "--mode", "json", "-p", "lsp_bad_server_task"], w, env, timeout=30)
    assert r.returncode == 0, r.stderr
    events = [json.loads(line) for line in r.stdout.splitlines() if line.strip()]
    ends = [e for e in events if e["type"] == "tool_execution_end"]
    assert len(ends) == 1 and not ends[0]["isError"], ends
    assert "LSP diagnostics unavailable" in ends[0]["result"]["content"][0]["text"], ends
    assert events[-1]["finalText"] == "LSP_BAD_DEGRADED", events[-1]

    # The server-initiated request was answered and both didOpen/didChange framed correctly.
    log_text = log_path.read_text() if log_path.exists() else ""
    assert "got_response_77" in log_text and "didOpen" in log_text and "didChange" in log_text, log_text
    print("PASS lsp diagnostics (post-edit auto-append, didChange, explicit tool, clean files, degradation, server request handling)")


def test_parallel_subagents(tmp: Path, base: str, env: dict):
    w = tmp / "work_swarm"; w.mkdir()
    ad = tmp / "agent_swarm"; ad.mkdir()
    r = run(base_args(ad, base) + ["--subagents", "--no-session", "--mode", "json", "-p", "parallel_explore_task"], w, env)
    assert r.returncode == 0, r.stderr
    events = [json.loads(line) for line in r.stdout.splitlines() if line.strip()]
    starts = [e for e in events if e["type"] == "tool_execution_start"]
    ends = [e for e in events if e["type"] == "tool_execution_end"]
    assert [e["toolName"] for e in starts] == ["task", "task"], starts
    assert [e["args"].get("task") for e in starts] == ["explore_probe_one", "explore_probe_two"], starts
    assert [e["toolCallId"] for e in ends] == ["call_sw1", "call_sw2"], ends
    assert all(not e["isError"] for e in ends), ends
    c1 = ends[0]["result"]["content"][0]["text"]
    c2 = ends[1]["result"]["content"][0]["text"]
    assert "CHILD_ONE_REPORT" in c1 and "profile explore" in c1, c1
    assert "CHILD_TWO_REPORT" in c2 and "profile explore" in c2, c2
    assert events[-1]["finalText"] == "SWARM_DONE", events[-1]
    print("PASS parallel read-only explore sub-agents (ordered reports)")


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

    # 1. Both-mode matrix: path alias sub/../.env is denied in every mode with source+rule_id.
    for mode in ("auto", "yolo"):
        r = run(base_args(ad, base) + ["--permission", mode, "--no-session", "--mode", "json", "-p", "policy_env_alias_task"], w, env)
        assert r.returncode == 0, (mode, r.stderr)
        events = [json.loads(l) for l in r.stdout.splitlines() if l.strip()]
        ends = [e for e in events if e["type"] == "tool_execution_end"]
        assert len(ends) == 1 and ends[0]["isError"] is True, (mode, ends)
        txt = ends[0]["result"]["content"][0]["text"]
        assert "user_rule:deny-env" in txt and "env blocked" in txt and "top-secret-value" not in txt, (mode, txt)

    # 2. A deny rule blocks the secret-echo command and the audit log redacts the secret.
    (ad / "policy.json").write_text(json.dumps({"rules": [
        {"id": "allow-all", "decision": "allow", "tools": ["read"], "path": "**/*", "reason": "broad allow"},
        {"id": "deny-env", "decision": "deny", "tools": ["read", "write", "edit"], "path": "**/.env*", "reason": "env blocked"},
        {"id": "deny-secret-echo", "decision": "deny", "tools": ["bash"], "command": "*sk-test*", "reason": "secret echo blocked"},
    ]}))
    r = run(base_args(ad, base) + ["--mode", "json", "-p", "policy_audit_secret_task"], w, env)
    assert r.returncode == 0, r.stderr
    events = [json.loads(l) for l in r.stdout.splitlines() if l.strip()]
    ends = [e for e in events if e["type"] == "tool_execution_end"]
    assert len(ends) == 1 and ends[0]["isError"] is True
    assert "user_rule:deny-secret-echo" in ends[0]["result"]["content"][0]["text"]
    audit_log = (ad / "audit" / "audit.log").read_text()
    assert "permission_denied" in audit_log and "sk-testsecret1234567890abcdef" not in audit_log, audit_log
    vr = run([str(BIN), "audit", "verify", "--agent-dir", str(ad)], w, env)
    assert vr.returncode == 0 and "OK" in vr.stdout

    # 2b. Legacy `ask` rules resolve to deny (no interactive approvals exist).
    ad_ask = tmp / "agent_ask_rule"; ad_ask.mkdir()
    (ad_ask / "policy.json").write_text(json.dumps({"rules": [
        {"id": "legacy-ask", "decision": "ask", "tools": ["bash"], "command": "*echo hi*", "reason": "legacy ask denied"},
    ]}))
    r_ask = run(base_args(ad_ask, base) + ["--permission", "auto", "--mode", "json", "-p", "bash_task"], w, env)
    assert r_ask.returncode == 0, r_ask.stderr
    ends_ask = [e for e in (json.loads(l) for l in r_ask.stdout.splitlines() if l.strip()) if e["type"] == "tool_execution_end"]
    assert len(ends_ask) == 1 and ends_ask[0]["isError"] is True, ends_ask
    assert "user_rule:legacy-ask" in ends_ask[0]["result"]["content"][0]["text"], ends_ask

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
    print("PASS policy rules, auto/yolo matrix, legacy ask rule denial, trust re-confirm, and audit redaction")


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
    from urllib.parse import parse_qs
    seen = {"auth": [], "sessions": [], "token": []}

    class MockHttpMcp(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, *args):
            pass

        def do_POST(self):
            length = int(self.headers.get("Content-Length", "0"))
            raw_body = self.rfile.read(length)
            if self.path == "/oauth/token":
                raw_text = raw_body.decode("utf-8", "replace")
                seen["token"].append(raw_text)
                form = parse_qs(raw_text)
                if (form.get("grant_type") == ["refresh_token"] and form.get("client_id") == ["cid"]
                        and form.get("client_secret") == ["csec"] and form.get("refresh_token") == ["rtok"]
                        and form.get("scope") == ["mcp"]):
                    payload = json.dumps({"access_token": "oauth-tok-9", "token_type": "Bearer", "expires_in": 3600}).encode()
                    self.send_response(200)
                    self.send_header("Content-Type", "application/json")
                    self.send_header("Content-Length", str(len(payload)))
                    self.end_headers()
                    self.wfile.write(payload)
                else:
                    payload = b'{"error":"invalid_request"}'
                    self.send_response(400)
                    self.send_header("Content-Type", "application/json")
                    self.send_header("Content-Length", str(len(payload)))
                    self.end_headers()
                    self.wfile.write(payload)
                return
            req = json.loads(raw_body or b"{}")
            if self.path == "/mcp-oauth":
                seen["auth"].append(self.headers.get("Authorization"))
                if self.headers.get("Authorization") != "Bearer oauth-tok-9":
                    payload = b'{"error":"unauthorized"}'
                    self.send_response(401)
                    self.send_header("Content-Type", "application/json")
                    self.send_header("Content-Length", str(len(payload)))
                    self.end_headers()
                    self.wfile.write(payload)
                    return
                method = req.get("method", "")
                rid = req.get("id")
                if method == "notifications/initialized":
                    self.send_response(202)
                    self.send_header("Content-Length", "0")
                    self.end_headers()
                    return
                if method == "initialize":
                    res = {"protocolVersion": "2025-06-18", "capabilities": {"tools": {}}, "serverInfo": {"name": "mock-oauth", "version": "1"}}
                elif method == "tools/list":
                    res = {"tools": [{"name": "oauth_lookup", "description": "OAuth-protected lookup", "inputSchema": {"type": "object", "properties": {"id": {"type": "string"}}}}]}
                elif method == "tools/call":
                    res = {"content": [{"type": "text", "text": "OAUTH-OK-88"}], "isError": False}
                else:
                    res = {}
                payload = json.dumps({"jsonrpc": "2.0", "id": rid, "result": res}).encode()
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(payload)))
                self.end_headers()
                self.wfile.write(payload)
                return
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
                "remote_oauth": {
                    "url": f"{mcp_base}/mcp-oauth",
                    "exposure": "direct",
                    "oauth": {
                        "token_url": f"{mcp_base}/oauth/token",
                        "client_id": "cid",
                        "client_secret": "csec",
                        "refresh_token": "rtok",
                        "scope": "mcp",
                    },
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
            assert any("grant_type=refresh_token" in t and "client_id=cid" in t and "refresh_token=rtok" in t and "scope=mcp" in t for t in seen["token"]), seen["token"]

            # 1b. OAuth-protected HTTP MCP server (refresh-token grant -> Bearer header).
            r_oauth = run(args[:-1] + ["oauth_mcp_task"], w, env, timeout=30)
            assert r_oauth.returncode == 0, r_oauth.stderr
            events_oauth = [json.loads(l) for l in r_oauth.stdout.splitlines() if l.strip()]
            assert events_oauth[-1]["finalText"] == "OAUTH_MCP_OK OAUTH-OK-88", events_oauth[-1]
            assert "Bearer oauth-tok-9" in seen["auth"]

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
            print("PASS http mcp (direct JSON, OAuth refresh grant, deferred SSE, session id, degradation)")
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
    from jig_sdk import ImageAttachment, JigProcessError, RpcSession, SpawnOptions  # type: ignore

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
        permission="auto",
        no_session=True,
        no_mcp=True,
        no_skills=True,
        env=sdk_env,
    )
    with RpcSession(opts) as sess:
        assert sess.server_info["protocol"] == "jig-rpc/1"
        assert sess.server_info["capabilities"]["images"] is True
        assert "permissions" not in sess.server_info["capabilities"]

        r1 = sess.run("say hi")
        assert r1.stop_reason == "end_turn" and r1.final_text == "MOCK_OK", r1

        # auto mode allows workspace writes without prompts.
        r2 = sess.run("tool_task")
        assert (w / "hello.txt").read_text() == "hello from mock\n", r2

        # auto mode denies outside-workspace writes without prompts.
        r3 = sess.run("escape_task")
        assert r3.final_text == "ESCAPE_DENIED", r3
        assert not (tmp / "escape.txt").exists()

        # Explicit yolo mode allows the same write; legacy modes are rejected.
        assert sess.set_mode("yolo") == "yolo"
        r4 = sess.run("escape_task")
        assert r4.final_text == "ESCAPE_WRITTEN", r4
        assert (tmp / "escape.txt").exists()
        (tmp / "escape.txt").unlink()
        assert sess.set_mode("auto") == "auto"
        try:
            sess.set_mode("ask")
            raise AssertionError("legacy ask mode was accepted")
        except JigProcessError:
            pass

        # Image attachment via Python SDK.
        r5 = sess.run("image_check_task", images=[ImageAttachment.from_file(png)])
        assert r5.final_text == "SAW_IMAGE_OPENAI", r5

        st = sess.status()
        assert st["running"] is False and st["messages"] >= 4
        sess.new_session()
        assert sess.status()["messages"] == 0
    print("PASS python SDK (initialize, prompt, auto/yolo safety, images, new_session, shutdown)")


def test_c_abi(tmp: Path, base: str, env: dict):
    lib_name = "libjig.dylib" if sys.platform == "darwin" else ("jig.dll" if sys.platform == "win32" else "libjig.so")
    candidates = []
    if os.environ.get("JIG_LIB"):
        candidates.append(Path(os.environ["JIG_LIB"]))
    candidates.extend([
        BIN.parent.parent / "lib" / lib_name,
        ROOT / "zig-out" / "lib" / lib_name,
        ROOT / "zig-out/safe" / "lib" / lib_name,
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
        "mode": "auto",
        "effort": "high",
        "persist_session": True,
        "mcp": False,
        "skills": False,
        "context_files": False,
    }
    with FfiClient(options, library_path=str(lib_path)) as client:
        status = client.status()
        assert status["model"]["provider"] == "deepseek" and status["model"]["id"] == "mock-model", status
        assert status["mode"] == "auto" and status["session_id"], status
        events = []
        res = client.run("say hi", on_event=events.append)
        assert res.final_text == "MOCK_OK" and res.stop_reason == "end_turn", res
        assert any(isinstance(e, TextDelta) for e in events), events

        # auto mode: workspace write allowed; outside-workspace write denied.
        res = client.run("tool_task")
        assert (w / "hello.txt").read_text() == "hello from mock\n"
        assert any(isinstance(e, ToolStart) and e.tool_name == "write" for e in res.events), res.events
        assert any(isinstance(e, ToolEnd) and not e.is_error for e in res.events), res.events
        assert "ok" in client.rewind(0, dry_run=True)

        res = client.run("escape_task")
        assert res.final_text == "ESCAPE_DENIED"
        assert not (tmp / "escape.txt").exists(), "auto mode allowed outside-workspace write"

        # yolo allows it; legacy modes are rejected.
        assert client.set_mode("yolo") and client.status()["mode"] == "yolo"
        res = client.run("escape_task")
        assert res.final_text == "ESCAPE_WRITTEN"
        assert (tmp / "escape.txt").exists()
        assert not client.set_mode("ask") and not client.set_mode("plan")
        assert client.set_mode("auto") and client.status()["mode"] == "auto"
    print("PASS c abi libjig (status, prompt events, auto/yolo safety, rewind)")


def test_session_settings_resume(tmp: Path, base: str, env: dict):
    def write_cfg(ad: Path, **extra):
        cfg = {"provider": "deepseek", "model": "deepseek/mock-model", "base_url": base, "api_key": "test-key"}
        cfg.update(extra)
        (ad / "config.json").write_text(json.dumps(cfg))

    w = tmp / "work_resume"; w.mkdir()
    ad = tmp / "agent_resume"; ad.mkdir()
    write_cfg(ad, effort="low")
    cli = [str(BIN), "--agent-dir", str(ad), "--no-mcp", "--no-skills"]

    reset_requests()
    r = run(cli + ["--mode", "json", "-p", "first task"], w, env)
    assert r.returncode == 0, r.stderr
    files = sorted((ad / "sessions").glob("*.json"))
    assert len(files) == 1, files
    sid = files[0].stem
    raw_text = files[0].read_text()
    s = json.loads(raw_text)
    assert s["provider"] == "deepseek" and s["model"] == "mock-model", s
    assert s["settings"] == {"effort": "low", "mode": "auto", "goal": ""}, s.get("settings")
    assert s["title_source"] == "auto" and s["preview"] == "first task", s
    assert "api_key" not in raw_text and "no_mcp" not in raw_text, raw_text[:500]
    req = recorded_requests()[-1]
    assert req["model"] == "mock-model" and req["reasoning_effort"] == "low", req

    # Create a second session with distinct model/effort/mode to verify isolation.
    other = json.loads(raw_text)
    other.update({
        "id": "s_other_session",
        "title": "other",
        "provider": "deepseek",
        "model": "deepseek-chat",
        "settings": {"effort": "high", "mode": "yolo", "goal": ""},
        "messages": [],
        "changes": [],
    })
    (ad / "sessions" / "s_other_session.json").write_text(json.dumps(other))

    # Resume A without CLI overrides: restores its own settings.
    reset_requests()
    r = run(cli + ["--resume", sid, "--mode", "json", "-p", "continue A"], w, env)
    assert r.returncode == 0, r.stderr
    req = recorded_requests()[-1]
    assert req["model"] == "mock-model" and req["reasoning_effort"] == "low", req
    s_after = json.loads(files[0].read_text())
    assert len(s_after["messages"]) == 4 and s_after["settings"]["effort"] == "low", s_after

    # Resume B in a separate workspace: restores model/effort/mode (yolo escape works).
    w_b = tmp / "work_resume_b"; w_b.mkdir()
    escape = tmp / "escape.txt"
    if escape.exists():
        escape.unlink()
    reset_requests()
    r = run(cli + ["--resume", "s_other_session", "--mode", "json", "-p", "escape_task"], w_b, env)
    assert r.returncode == 0, r.stderr
    ev = [json.loads(l) for l in r.stdout.splitlines() if l.strip()]
    assert ev[-1]["finalText"] == "ESCAPE_WRITTEN", ev[-1]
    assert escape.exists()
    escape.unlink()
    req = recorded_requests()[-1]
    assert req["model"] == "deepseek-chat" and req["reasoning_effort"] == "high", req

    # Explicit CLI flags override only this run and do not pollute the session.
    reset_requests()
    r = run(cli + ["--resume", sid, "-m", "deepseek-chat", "--thinking", "high", "--permission", "auto",
                   "--mode", "json", "-p", "override"], w, env)
    assert r.returncode == 0, r.stderr
    req = recorded_requests()[-1]
    assert req["model"] == "deepseek-chat" and req["reasoning_effort"] == "high", req
    s_override = json.loads(files[0].read_text())
    assert s_override["model"] == "mock-model", s_override
    assert s_override["settings"]["effort"] == "low" and s_override["settings"]["mode"] == "auto", s_override

    # Legacy v1 session without provider/settings opens using config defaults.
    legacy_id = "s_legacy_v1"
    legacy = {
        "version": 1, "id": legacy_id, "title": "legacy", "cwd": str(w), "model": "deepseek-flash",
        "created_ns": 1, "updated_ns": 1,
        "messages": [
            {"id": "m1", "role": "user", "content": [{"type": "text", "text": "old"}]},
            {"id": "m2", "role": "assistant", "content": [{"type": "text", "text": "answer"}]},
        ],
        "changes": [],
    }
    (ad / "sessions" / f"{legacy_id}.json").write_text(json.dumps(legacy))
    reset_requests()
    r = run(cli + ["--resume", legacy_id, "--mode", "json", "-p", "legacy hi"], w, env)
    assert r.returncode == 0, r.stderr
    req = recorded_requests()[-1]
    assert req["model"] == "deepseek-flash" and req["reasoning_effort"] == "low", req

    # Explicit resume of a missing id fails without creating a session file.
    before = set(p.name for p in (ad / "sessions").glob("*.json"))
    r = run(cli + ["--resume", "s_does_not_exist", "--mode", "json", "-p", "hi"], w, env)
    assert r.returncode != 0 and "cannot resume session" in (r.stderr + r.stdout), (r.returncode, r.stdout, r.stderr)
    r = run(cli + ["--session", "s_does_not_exist", "--mode", "json", "-p", "hi"], w, env)
    assert r.returncode != 0 and "cannot resume session" in (r.stderr + r.stdout), (r.returncode, r.stdout, r.stderr)
    after = set(p.name for p in (ad / "sessions").glob("*.json"))
    assert after == before, (before, after)

    # `-c` without prior history starts a fresh session for this workspace.
    w_c = tmp / "work_resume_c"; w_c.mkdir()
    r = run(cli + ["-c", "--mode", "json", "-p", "continue fresh"], w_c, env)
    assert r.returncode == 0, r.stderr
    assert len(list((ad / "sessions").glob("*.json"))) == len(after) + 1
    print("PASS session settings persistence, hydration, isolation, legacy v1, invalid resume, -c")


def test_missing_credentials(tmp: Path, base: str, env: dict):
    w = tmp / "work_noauth"; w.mkdir()
    ad = tmp / "agent_noauth"; ad.mkdir()
    sdir = ad / "sessions"; sdir.mkdir()
    (ad / "config.json").write_text(json.dumps({
        "provider": "deepseek",
        "model": "deepseek/deepseek-flash",
        "base_url": "https://api.deepseek.com/v1",
        "effort": "high",
    }))
    sid = "s_noauth_history"
    history = {
        "version": 1, "id": sid, "title": "history", "cwd": str(w), "provider": "deepseek",
        "model": "deepseek-flash", "settings": {"effort": "high", "mode": "auto", "goal": ""},
        "created_ns": 1, "updated_ns": 1,
        "messages": [
            {"id": "m1", "role": "user", "content": [{"type": "text", "text": "old question"}]},
            {"id": "m2", "role": "assistant", "content": [{"type": "text", "text": "old answer"}]},
        ],
        "changes": [],
    }
    hpath = sdir / f"{sid}.json"
    hpath.write_text(json.dumps(history))
    raw_before = hpath.read_text()
    cli = [str(BIN), "--agent-dir", str(ad), "--no-mcp", "--no-skills"]

    # CLI with a prompt and missing credentials errors with the login hint and no new file.
    r = run(cli + ["--mode", "json", "-p", "hello"], w, env)
    assert r.returncode != 0, (r.returncode, r.stdout, r.stderr)
    assert "no API key" in r.stderr and "jig login deepseek" in r.stderr, r.stderr
    assert [p.name for p in sdir.glob("*.json")] == [hpath.name]
    r = run(cli + ["--resume", sid, "--mode", "json", "-p", "next"], w, env)
    assert r.returncode != 0 and "jig login deepseek" in (r.stderr + r.stdout), (r.stdout, r.stderr)
    assert hpath.read_text() == raw_before

    # HTTP server opens history with a warning and rejects new turns with the hint.
    port = free_port()
    p = subprocess.Popen(cli + ["serve", "--port", str(port), "--workspace-root", str(w)], cwd=w, env=env,
                         stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    try:
        url = f"http://127.0.0.1:{port}"
        for _ in range(50):
            try:
                if urllib.request.urlopen(url + "/api/health", timeout=1).status == 200:
                    break
            except Exception:
                time.sleep(0.1)

        def request(path, body=None, expected=200):
            data = json.dumps(body).encode() if body is not None else None
            req = urllib.request.Request(url + path, data=data, headers={"Content-Type": "application/json"})
            try:
                with urllib.request.urlopen(req, timeout=5) as resp:
                    assert resp.status == expected, resp.status
                    return json.load(resp)
            except urllib.error.HTTPError as exc:
                with exc:
                    assert exc.code == expected, (exc.code, exc.read())
                    return json.load(exc)

        html = urllib.request.urlopen(url + "/", timeout=5).read().decode()
        assert "auth_missing" in html and "jig login" in html, "web UI auth warning hook missing"
        detail = request(f"/api/sessions/{sid}")
        assert detail["auth_missing"] is True and len(detail["messages"]) == 2, detail
        assert detail["title"] == "history", detail
        err = request(f"/api/sessions/{sid}/prompt", {"text": "hello"}, 400)
        assert "no API key" in err["error"] and "jig login deepseek" in err["error"], err
        assert len(request(f"/api/sessions/{sid}")["messages"]) == 2
        assert request("/api/sessions/s_missing_id", expected=404)
        assert request("/api/sessions", {"session_id": "s_missing_id"}, 404)
        assert not (sdir / "s_missing_id.json").exists()
        assert [p.name for p in sdir.glob("*.json")] == [hpath.name]
    finally:
        stop_process(p, "jig serve (missing creds)")

    # RPC starts without credentials and reports the hint on prompt.
    cmd = cli + ["--mode", "rpc"]
    with stdio_client(cmd, w, env) as (send, read_until):
        send({"id": 1, "method": "initialize", "params": {}})
        e, _ = read_until(lambda e: e.get("id") == 1)
        assert e["result"]["name"] == "jig"
        send({"id": 2, "method": "status", "params": {}})
        st, _ = read_until(lambda e: e.get("id") == 2)
        assert st["result"]["auth_missing"] is True, st
        send({"id": 3, "method": "prompt", "params": {"text": "hi"}})
        resp, _ = read_until(lambda e: e.get("id") == 3)
        assert "no API key" in resp.get("error", "") and "jig login deepseek" in resp.get("error", ""), resp
        send({"id": 4, "method": "shutdown"})
        read_until(lambda e: e.get("id") == 4)

    # TUI opens saved history, shows the warning, and blocks new turns.
    master, slave = pty.openpty()
    import fcntl
    fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 40, 140, 0, 0))
    tenv = env.copy(); tenv["TERM"] = "xterm-256color"; tenv.pop("NO_COLOR", None)
    pt = subprocess.Popen(cli + ["--resume", sid], cwd=w, env=tenv,
                          stdin=slave, stdout=slave, stderr=slave, close_fds=True)
    os.close(slave)
    buf = b""

    def drain(t):
        nonlocal buf
        end = time.time() + t
        while time.time() < end:
            r, _, _ = select.select([master], [], [], 0.05)
            if r:
                try:
                    data = os.read(master, 65536)
                except OSError:
                    break
                if not data:
                    break
                buf += data

    drain(1.5)
    assert b"old answer" in buf, buf[-800:]
    assert b"/login deepseek" in buf, buf[-800:]
    before_hits = buf.count(b"/login deepseek")
    os.write(master, b"hello\r")
    deadline = time.time() + 3
    while time.time() < deadline and buf.count(b"/login deepseek") <= before_hits:
        drain(0.2)
    assert buf.count(b"/login deepseek") > before_hits, buf[-800:]
    assert b"jig auth login deepseek" not in buf, buf[-800:]
    os.write(master, b"\x04")
    end = time.time() + 4
    while time.time() < end and pt.poll() is None:
        drain(0.1)
    if pt.poll() is None:
        pt.kill(); pt.wait(); raise AssertionError("tui noauth did not exit")
    assert_no_leaks(buf, "tui missing creds over PTY")
    assert hpath.read_text() == raw_before
    print("PASS missing credentials: CLI prompt error, HTTP/Web warning + blocked turn, RPC error, TUI open history + blocked turn")


def test_http_session_settings(tmp: Path, base: str, env: dict):
    w = tmp / "work_http_settings"; w.mkdir()
    ad = tmp / "agent_http_settings"; ad.mkdir()
    (ad / "config.json").write_text(json.dumps({
        "provider": "deepseek", "model": "deepseek/mock-model", "base_url": base,
        "api_key": "test-key", "effort": "low",
    }))

    def start_server(port):
        proc = subprocess.Popen(
            [str(BIN), "--agent-dir", str(ad), "--no-mcp", "--no-skills", "serve",
             "--port", str(port), "--workspace-root", str(w)],
            cwd=w, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        url = f"http://127.0.0.1:{port}"
        for _ in range(50):
            try:
                if urllib.request.urlopen(url + "/api/health", timeout=1).status == 200:
                    return proc, url
            except Exception:
                time.sleep(0.1)
        stop_process(proc, "jig serve (startup)")
        raise AssertionError("server did not start")

    def make_request(url):
        def request(path, body=None, expected=200):
            data = json.dumps(body).encode() if body is not None else None
            req = urllib.request.Request(url + path, data=data, headers={"Content-Type": "application/json"})
            try:
                with urllib.request.urlopen(req, timeout=5) as resp:
                    assert resp.status == expected, resp.status
                    return json.load(resp)
            except urllib.error.HTTPError as exc:
                with exc:
                    assert exc.code == expected, (exc.code, exc.read())
                    return json.load(exc)
        return request

    def wait_messages(request, sid, n):
        deadline = time.time() + 8
        while time.time() < deadline:
            d = request(f"/api/sessions/{sid}")
            if len(d["messages"]) >= n and not d["running"]:
                return d
            time.sleep(0.1)
        raise AssertionError(f"session {sid} did not reach {n} messages")

    port = free_port()
    p, url = start_server(port)
    request = make_request(url)
    try:
        created = request("/api/sessions", {}, 201)
        sid = created["id"]
        assert created["provider"] == "deepseek" and created["effort"] == "low" and created["mode"] == "auto", created
        assert created["auth_missing"] is False, created
        assert request(f"/api/sessions/{sid}/mode", {"mode": "yolo"})["mode"] == "yolo"
        assert request(f"/api/sessions/{sid}/thinking", {"effort": "high"})["effort"] == "high"
        model_res = request(f"/api/sessions/{sid}/model", {"model": "deepseek/deepseek-chat"})
        assert model_res["model"] == "deepseek/deepseek-chat", model_res
        detail = request(f"/api/sessions/{sid}")
        assert detail["mode"] == "yolo" and detail["effort"] == "high" and detail["model"] == "deepseek/deepseek-chat", detail
        sfile = ad / "sessions" / f"{sid}.json"
        data = json.loads(sfile.read_text())
        assert data["provider"] == "deepseek" and data["model"] == "deepseek-chat", data
        assert data["settings"]["mode"] == "yolo" and data["settings"]["effort"] == "high", data

        reset_requests()
        request(f"/api/sessions/{sid}/prompt", {"text": "say hi"}, 202)
        wait_messages(request, sid, 2)
        req = recorded_requests()[-1]
        assert req["model"] == "deepseek-chat" and req["reasoning_effort"] == "high", req

        # Fork copies settings and remains independent.
        request(f"/api/sessions/{sid}/mode", {"mode": "auto"})
        request(f"/api/sessions/{sid}/thinking", {"effort": "low"})
        forked = request(f"/api/sessions/{sid}/fork", {}, 201)
        fid = forked["id"]
        assert forked["mode"] == "auto" and forked["effort"] == "low" and forked["model"] == "deepseek/deepseek-chat", forked
        request(f"/api/sessions/{fid}/mode", {"mode": "yolo"})
        assert request(f"/api/sessions/{sid}")["mode"] == "auto"
        assert json.loads((ad / "sessions" / f"{fid}.json").read_text())["settings"]["mode"] == "yolo"
        assert json.loads(sfile.read_text())["settings"]["mode"] == "auto"

        # Write-back failure on a read-only degraded session is explicit and atomic.
        ro_id = "s_ro_settings"
        ro = {
            "version": 9, "id": ro_id, "title": "ro", "cwd": str(w),
            "provider": "deepseek", "model": "deepseek-chat",
            "settings": {"effort": "low", "mode": "auto", "goal": ""},
            "created_ns": 1, "updated_ns": 1,
            "messages": [
                {"id": "m1", "role": "user", "content": [{"type": "text", "text": "hi"}]},
                {"id": "m2", "role": "assistant", "content": [{"type": "text", "text": "ok"}]},
            ],
            "changes": [],
        }
        ro_path = ad / "sessions" / f"{ro_id}.json"
        ro_path.write_text(json.dumps(ro))
        ro_before = ro_path.read_text()
        ro_detail = request(f"/api/sessions/{ro_id}")
        assert ro_detail["read_only"] is True and ro_detail["effort"] == "low", ro_detail
        err = request(f"/api/sessions/{ro_id}/thinking", {"effort": "high"}, 500)
        assert "cannot persist thinking" in err["error"], err
        ro_after = request(f"/api/sessions/{ro_id}")
        assert ro_after["effort"] == "low" and ro_after["read_only"] is True, ro_after
        assert ro_path.read_text() == ro_before

        # Invalid session ids return 404 and never create files.
        names_before = set(x.name for x in (ad / "sessions").glob("*.json"))
        request("/api/sessions/s_nonexistent", expected=404)
        request("/api/sessions", {"session_id": "s_nonexistent"}, 404)
        request("/api/sessions/s_nonexistent/prompt", {"text": "hi"}, 404)
        names_after = set(x.name for x in (ad / "sessions").glob("*.json"))
        assert names_after == names_before and not (ad / "sessions" / "s_nonexistent.json").exists()
    finally:
        stop_process(p, "jig serve (settings)")

    # Restart without CLI overrides: persisted model/mode/effort restore from disk.
    reset_requests()
    p2, url2 = start_server(port)
    request = make_request(url2)
    try:
        detail = request(f"/api/sessions/{sid}")
        assert detail["mode"] == "auto" and detail["effort"] == "low" and detail["model"] == "deepseek/deepseek-chat", detail
        assert request(f"/api/sessions/{fid}")["mode"] == "yolo"
        request(f"/api/sessions/{sid}/prompt", {"text": "say hi"}, 202)
        wait_messages(request, sid, 4)
        req = recorded_requests()[-1]
        assert req["model"] == "deepseek-chat" and req["reasoning_effort"] == "low", req
    finally:
        stop_process(p2, "jig serve (settings restart)")
    print("PASS HTTP session settings persistence, live/disk consistency, fork isolation, read-only write failure, invalid ids")


def test_tui_settings_resume(tmp: Path, base: str, env: dict):
    w = tmp / "work_tui_settings"; w.mkdir()
    ad = tmp / "agent_tui_settings"; ad.mkdir()
    (ad / "config.json").write_text(json.dumps({
        "provider": "deepseek", "model": "deepseek/mock-model", "base_url": base,
        "api_key": "test-key", "effort": "low",
    }))

    def spawn_tui(extra):
        master, slave = pty.openpty()
        import fcntl
        fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 40, 140, 0, 0))
        tenv = env.copy(); tenv["TERM"] = "xterm-256color"; tenv.pop("NO_COLOR", None)
        proc = subprocess.Popen(
            [str(BIN), "--agent-dir", str(ad), "--no-mcp", "--no-skills"] + extra,
            cwd=w, env=tenv, stdin=slave, stdout=slave, stderr=slave, close_fds=True)
        os.close(slave)
        return proc, master

    def run_tui_session(proc, master, steps):
        buf = b""

        def drain(t):
            nonlocal buf
            end = time.time() + t
            while time.time() < end:
                r, _, _ = select.select([master], [], [], 0.05)
                if r:
                    try:
                        data = os.read(master, 65536)
                    except OSError:
                        break
                    if not data:
                        break
                    buf += data

        def wait_for(needle, timeout=6):
            deadline = time.time() + timeout
            while time.time() < deadline and needle not in buf:
                drain(0.2)
            assert needle in buf, (needle, buf[-900:])

        drain(1.2)
        for send_text, expect in steps:
            os.write(master, send_text.encode())
            if expect:
                wait_for(expect)
        os.write(master, b"\x04")
        end = time.time() + 4
        while time.time() < end and proc.poll() is None:
            drain(0.1)
        if proc.poll() is None:
            proc.kill(); proc.wait(); raise AssertionError("tui settings did not exit")
        assert_no_leaks(buf, "tui settings over PTY")
        return buf

    proc, master = spawn_tui([])
    run_tui_session(proc, master, [
        ("/model deepseek/deepseek-chat\r", b"Switched to deepseek/deepseek-chat"),
        ("/thinking low\r", b"Thinking effort: low"),
        ("/mode yolo\r", b"Permission mode: yolo"),
        ("/goal reply MOCK_OK\r", b"Goal set"),
    ])
    sfiles = sorted((ad / "sessions").glob("*.json"))
    assert len(sfiles) == 1, sfiles
    sid = sfiles[0].stem
    data = json.loads(sfiles[0].read_text())
    assert data["provider"] == "deepseek" and data["model"] == "deepseek-chat", data
    assert data["settings"] == {"effort": "low", "mode": "yolo", "goal": "reply MOCK_OK"}, data

    # Restart with --resume restores all settings.
    proc, master = spawn_tui(["--resume", sid])
    buf = run_tui_session(proc, master, [
        ("/status\r", b"effort low"),
    ])
    assert b"model deepseek/deepseek-chat" in buf and b"mode yolo" in buf, buf[-900:]
    assert b"Resumed session" in buf, buf[-900:]

    # /resume inside a fresh TUI session uses the same hydrate path.
    proc, master = spawn_tui([])
    buf = run_tui_session(proc, master, [
        (f"/resume {sid}\r", b"Resumed session"),
        ("/status\r", b"effort low"),
    ])
    assert b"model deepseek/deepseek-chat" in buf and b"mode yolo" in buf, buf[-900:]
    print("PASS TUI settings persistence (/model,/thinking,/mode,/goal) and restore via --resume and /resume")


def test_stdio_session_resume(tmp: Path, base: str, env: dict):
    w = tmp / "work_stdio_resume"; w.mkdir()
    ad = tmp / "agent_stdio_resume"; ad.mkdir()
    sdir = ad / "sessions"; sdir.mkdir()
    (ad / "config.json").write_text(json.dumps({
        "provider": "deepseek", "model": "deepseek/mock-model", "base_url": base,
        "api_key": "test-key", "effort": "low",
    }))

    def write_session(sid, mode="yolo"):
        sess = {
            "version": 1, "id": sid, "title": f"session {sid}", "cwd": str(w),
            "provider": "deepseek", "model": "deepseek-chat",
            "settings": {"effort": "high", "mode": mode, "goal": ""},
            "created_ns": 1, "updated_ns": 1,
            "messages": [
                {"id": "m1", "role": "user", "content": [{"type": "text", "text": "old"}]},
                {"id": "m2", "role": "assistant", "content": [{"type": "text", "text": "hi"}]},
            ],
            "changes": [],
        }
        (sdir / f"{sid}.json").write_text(json.dumps(sess))
        return sdir / f"{sid}.json"

    rpc_sid = "s_rpc_resume"
    rpc_file = write_session(rpc_sid)
    reset_requests()
    cmd = [str(BIN), "--agent-dir", str(ad), "--no-mcp", "--no-skills", "--mode", "rpc"]
    with stdio_client(cmd, w, env) as (send, read_until):
        send({"id": 1, "method": "initialize", "params": {}})
        read_until(lambda e: e.get("id") == 1)
        send({"id": 2, "method": "load_session", "params": {"session_id": rpc_sid}})
        loaded, _ = read_until(lambda e: e.get("id") == 2)
        assert loaded["result"]["ok"] and loaded["result"]["session_id"] == rpc_sid, loaded
        assert loaded["result"]["model"] == {"provider": "deepseek", "id": "deepseek-chat"}, loaded
        assert loaded["result"]["mode"] == "yolo" and loaded["result"]["effort"] == "high", loaded
        assert loaded["result"]["messages"] == 2, loaded
        send({"id": 3, "method": "load_session", "params": {"session_id": "s_missing_rpc"}})
        miss, _ = read_until(lambda e: e.get("id") == 3)
        assert "cannot load session" in miss.get("error", ""), miss
        send({"id": 4, "method": "prompt", "params": {"text": "say hi"}})
        resp, _ = read_until(lambda e: e.get("type") == "response" and e.get("id") == 4)
        assert resp["result"]["stop_reason"] == "end_turn", resp
        req = recorded_requests()[-1]
        assert req["model"] == "deepseek-chat" and req["reasoning_effort"] == "high", req
        send({"id": 5, "method": "set_mode", "params": {"mode": "auto"}})
        read_until(lambda e: e.get("id") == 5)
        assert json.loads(rpc_file.read_text())["settings"]["mode"] == "auto"
        send({"id": 6, "method": "shutdown"})
        read_until(lambda e: e.get("id") == 6)
    assert not (sdir / "s_missing_rpc.json").exists()

    acp_sid = "s_acp_resume"
    acp_file = write_session(acp_sid)
    reset_requests()
    cmd = [str(BIN), "--agent-dir", str(ad), "--no-mcp", "--no-skills", "--mode", "acp"]
    with stdio_client(cmd, w, env) as (send, read_until):
        send({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": 1, "clientCapabilities": {}}})
        read_until(lambda e: e.get("id") == 1)
        send({"jsonrpc": "2.0", "id": 2, "method": "session/load",
              "params": {"sessionId": acp_sid, "cwd": str(w), "mcpServers": []}})
        loaded, _ = read_until(lambda e: e.get("id") == 2)
        assert loaded["result"]["modes"]["currentModeId"] == "yolo", loaded
        send({"jsonrpc": "2.0", "id": 3, "method": "session/prompt",
              "params": {"sessionId": acp_sid, "prompt": [{"type": "text", "text": "say hi"}]}})
        resp, _ = read_until(lambda e: e.get("id") == 3)
        assert resp["result"]["stopReason"] == "end_turn", resp
        req = recorded_requests()[-1]
        assert req["model"] == "deepseek-chat" and req["reasoning_effort"] == "high", req
        send({"jsonrpc": "2.0", "id": 4, "method": "session/set_mode",
              "params": {"sessionId": acp_sid, "modeId": "auto"}})
        read_until(lambda e: e.get("id") == 4)
        assert json.loads(acp_file.read_text())["settings"]["mode"] == "auto"
        send({"jsonrpc": "2.0", "id": 5, "method": "session/load",
              "params": {"sessionId": "s_missing_acp", "cwd": str(w), "mcpServers": []}})
        miss, _ = read_until(lambda e: e.get("id") == 5)
        assert miss["error"]["code"] == -32001, miss
        send({"jsonrpc": "2.0", "id": 6, "method": "shutdown", "params": {}})
        read_until(lambda e: e.get("id") == 6)
    assert not (sdir / "s_missing_acp.json").exists()
    print("PASS RPC/ACP session resume hydrate, settings restore, persisted set_mode, missing id rejection")


def test_tui_resume_picker(tmp: Path, base: str, env: dict):
    w = tmp / "work_picker"; w.mkdir()
    other_w = tmp / "work_picker_other"; other_w.mkdir()
    ad = tmp / "agent_picker"; ad.mkdir()
    sdir = ad / "sessions"; sdir.mkdir()
    (ad / "config.json").write_text(json.dumps({
        "provider": "deepseek", "model": "deepseek/mock-model", "base_url": base,
        "api_key": "test-key", "effort": "high",
    }))

    def write_session(sid, title, cwd, prompt, answer, updated_ns, model="deepseek-chat", preview=""):
        sess = {
            "version": 1, "id": sid, "title": title, "preview": preview, "cwd": str(cwd),
            "provider": "deepseek", "model": model,
            "settings": {"effort": "low", "mode": "auto", "goal": ""},
            "created_ns": 1, "updated_ns": updated_ns,
            "messages": [
                {"id": "m1", "role": "user", "content": [{"type": "text", "text": prompt}]},
                {"id": "m2", "role": "assistant", "content": [{"type": "text", "text": answer}]},
            ],
            "changes": [],
        }
        path = sdir / f"{sid}.json"
        path.write_text(json.dumps(sess))
        return path

    generic_id = "s_picker_generic"
    generic_path = write_session(
        generic_id, "CLI Session", w.resolve(),
        "修复 resume 候选列表没有用户输入的问题\n第二行", "done", 1_700_000_000_000_000_000)
    named_id = "s_picker_named"
    write_session(
        named_id, "自定义标题", w.resolve(), "other prompt", "ok response", 1_700_000_120_000_000_000, preview="other prompt")
    write_session(
        "s_picker_other", "Other workspace", other_w.resolve(), "elsewhere prompt", "elsewhere",
        1_700_000_240_000_000_000, preview="elsewhere prompt")

    master, slave = pty.openpty()
    import fcntl
    fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 44, 140, 0, 0))
    tenv = env.copy(); tenv["TERM"] = "xterm-256color"; tenv.pop("NO_COLOR", None)
    proc = subprocess.Popen(
        [str(BIN), "--agent-dir", str(ad), "--no-mcp", "--no-skills"],
        cwd=w, env=tenv, stdin=slave, stdout=slave, stderr=slave, close_fds=True)
    os.close(slave)
    buf = b""

    def drain(t):
        nonlocal buf
        end = time.time() + t
        while time.time() < end:
            r, _, _ = select.select([master], [], [], 0.05)
            if r:
                try:
                    data = os.read(master, 65536)
                except OSError:
                    break
                if not data:
                    break
                buf += data

    def wait_for(needle, timeout=6):
        deadline = time.time() + timeout
        while time.time() < deadline and needle not in buf:
            drain(0.2)
        assert needle in buf, (needle, buf[-1200:])

    drain(1.2)
    # No-arg /resume opens the workspace picker with prompt-preview fallback and metadata.
    os.write(master, b"/resume\r")
    wait_for(b"Resume session")
    wait_for("修复 resume 候选列表".encode())
    wait_for("自定义标题".encode())
    assert b"CLI Session" not in buf, buf[-900:]
    assert b"Other workspace" not in buf, buf[-900:]
    assert generic_id.encode() in buf, buf[-900:]
    assert b"2023-11-14" in buf, buf[-900:]
    assert b"2 msgs" in buf and b"deepseek/deepseek-chat" in buf, buf[-900:]

    # Arrow selection: named session is newer (first), down selects the generic one.
    os.write(master, b"\x1b[B")
    os.write(master, b"\r")
    wait_for(b"Resumed session")
    wait_for(b"done")
    # Verify restored session settings through /status.
    os.write(master, b"/status\r")
    wait_for(b"effort low")
    assert b"mode auto" in buf, buf[-900:]

    # /name persists a user title for the resumed session.
    os.write(master, "/name 重命名会话\r".encode())
    wait_for(b"Renamed session to:")
    renamed = json.loads(generic_path.read_text())
    assert renamed["title"] == "重命名会话" and renamed["title_source"] == "user", renamed

    # Filtering by prompt preview selects the matching session.
    os.write(master, b"/resume\r")
    wait_for(b"Resume session")
    before_resume_hits = buf.count(b"Resumed session")
    os.write(master, "自定义".encode())
    drain(0.2)
    os.write(master, b"\r")
    deadline = time.time() + 6
    while time.time() < deadline and buf.count(b"Resumed session") <= before_resume_hits:
        drain(0.2)
    assert buf.count(b"Resumed session") > before_resume_hits, buf[-1000:]
    wait_for(b"ok response")

    # Ctrl+P toggles workspace scope; Esc closes the picker without resuming.
    os.write(master, b"/resume\r")
    wait_for(b"Resume session")
    os.write(master, b"\x10")
    wait_for(b"Other workspace")
    os.write(master, b"\x1b")
    drain(0.3)
    os.write(master, b"/help\r")
    wait_for(b"Commands:")

    os.write(master, b"\x04")
    end = time.time() + 4
    while time.time() < end and proc.poll() is None:
        drain(0.1)
    if proc.poll() is None:
        proc.kill(); proc.wait(); raise AssertionError("tui picker did not exit")
    assert_no_leaks(buf, "tui resume picker over PTY")
    print("PASS TUI /resume picker (preview fallback, metadata, arrow select, filter, scope toggle, Esc, history replay, settings restore, /name)")


def test_tui_queue_panel(tmp: Path, base: str, env: dict):
    w = tmp / "work_queue"; w.mkdir()
    ad = tmp / "agent_queue"; ad.mkdir()
    master, slave = pty.openpty()
    import fcntl
    fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 40, 120, 0, 0))
    tenv = env.copy(); tenv["TERM"] = "xterm-256color"; tenv.pop("NO_COLOR", None)
    proc = subprocess.Popen(
        base_args(ad, base) + ["--yolo", "--no-session"],
        cwd=w, env=tenv, stdin=slave, stdout=slave, stderr=slave, close_fds=True)
    os.close(slave)
    buf = b""

    def drain(t):
        nonlocal buf
        end = time.time() + t
        while time.time() < end:
            r, _, _ = select.select([master], [], [], 0.05)
            if r:
                try:
                    data = os.read(master, 65536)
                except OSError:
                    break
                if not data:
                    break
                buf += data

    def wait_for(needle, timeout=10):
        deadline = time.time() + timeout
        while time.time() < deadline and needle not in buf:
            drain(0.2)
        assert needle in buf, (needle, buf[-1200:])

    drain(1.0)
    os.write(master, b"slow_bash_task\r")
    wait_for(b"slow_bash_task")
    os.write(master, b"say hi\r")
    wait_for(b"Queued for next turn: say hi")
    wait_for(b"sends automatically when the current turn finishes")
    assert b"\xe2\x84\xb9" not in buf, "info icon should not be used in the queue panel"
    wait_for(b"MOCK_OK", timeout=12)
    os.write(master, b"\x04")
    end = time.time() + 4
    while time.time() < end and proc.poll() is None:
        drain(0.1)
    if proc.poll() is None:
        proc.kill(); proc.wait(); raise AssertionError("tui queue did not exit")
    assert_no_leaks(buf, "tui queue panel over PTY")
    print("PASS TUI queued prompt panel (fixed above input, no info icon, runs after current turn)")


def test_tui_bash_mode(tmp: Path, base: str, env: dict):
    w = tmp / "work_bash_mode"; w.mkdir()
    ad = tmp / "agent_bash_mode"; ad.mkdir()
    master, slave = pty.openpty()
    import fcntl
    fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 40, 120, 0, 0))
    tenv = env.copy(); tenv["TERM"] = "xterm-256color"; tenv.pop("NO_COLOR", None)
    reset_requests()
    proc = subprocess.Popen(
        base_args(ad, base) + ["--yolo", "--no-session"],
        cwd=w, env=tenv, stdin=slave, stdout=slave, stderr=slave, close_fds=True)
    os.close(slave)
    buf = b""

    def drain(t):
        nonlocal buf
        end = time.time() + t
        while time.time() < end:
            r, _, _ = select.select([master], [], [], 0.05)
            if r:
                try:
                    data = os.read(master, 65536)
                except OSError:
                    break
                if not data:
                    break
                buf += data

    def wait_for(needle, timeout=8):
        deadline = time.time() + timeout
        while time.time() < deadline and needle not in buf:
            drain(0.2)
        assert needle in buf, (needle, buf[-1200:])

    drain(1.0)
    assert "❯".encode() not in buf, "composer pointer glyph should be removed"
    wait_for(b"! for bash mode")

    # `!` at the start enters bash mode and executes directly without a model call.
    os.write(master, b"!printf 'BASH_MODE_OK\\n'\r")
    wait_for(b"BASH_MODE_OK")
    assert recorded_requests() == [], recorded_requests()

    # Backspace on an empty bash-mode composer exits bash mode.
    os.write(master, b"!")
    drain(0.2)
    os.write(master, b"\x7f")
    drain(0.2)
    os.write(master, b"say hi\r")
    wait_for(b"MOCK_OK")
    assert len(recorded_requests()) == 1, recorded_requests()

    # Esc exits bash mode too.
    os.write(master, b"!")
    drain(0.2)
    os.write(master, b"\x1b")
    drain(0.3)
    os.write(master, b"say hi\r")
    deadline = time.time() + 8
    while time.time() < deadline and len(recorded_requests()) < 2:
        drain(0.2)
    assert len(recorded_requests()) == 2, recorded_requests()
    assert "❯".encode() not in buf, "composer pointer glyph should stay removed"

    os.write(master, b"\x04")
    end = time.time() + 4
    while time.time() < end and proc.poll() is None:
        drain(0.1)
    if proc.poll() is None:
        proc.kill(); proc.wait(); raise AssertionError("tui bash mode did not exit")
    assert_no_leaks(buf, "tui bash mode over PTY")
    print("PASS TUI bash mode (! enters bash mode, direct shell execution, Backspace/Esc exit, no prompt glyph)")


def test_tui_login_logout(tmp: Path, base: str, env: dict):
    w = tmp / "work_tui_login"; w.mkdir()
    ad = tmp / "agent_tui_login"; ad.mkdir()
    (ad / "config.json").write_text(json.dumps({
        "provider": "deepseek", "model": "deepseek/mock-model", "base_url": base,
        "effort": "high",
    }))
    secret1 = "sk-tui-login-secret-123456789"
    secret2 = "sk-tui-login-secret-987654321"
    secret3 = "sk-openai-tui-secret-abcdef"

    master, slave = pty.openpty()
    import fcntl
    fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 44, 140, 0, 0))
    tenv = env.copy(); tenv["TERM"] = "xterm-256color"; tenv.pop("NO_COLOR", None)
    reset_requests()
    proc = subprocess.Popen(
        [str(BIN), "--agent-dir", str(ad), "--no-mcp", "--no-skills"],
        cwd=w, env=tenv, stdin=slave, stdout=slave, stderr=slave, close_fds=True)
    os.close(slave)
    buf = b""

    def drain(t):
        nonlocal buf
        end = time.time() + t
        while time.time() < end:
            r, _, _ = select.select([master], [], [], 0.05)
            if r:
                try:
                    data = os.read(master, 65536)
                except OSError:
                    break
                if not data:
                    break
                buf += data

    def wait_for(needle, timeout=8):
        deadline = time.time() + timeout
        while time.time() < deadline and needle not in buf:
            drain(0.2)
        assert needle in buf, (needle, buf[-1400:])

    def wait_count(needle, count, timeout=8):
        deadline = time.time() + timeout
        while time.time() < deadline and buf.count(needle) < count:
            drain(0.2)
        assert buf.count(needle) >= count, (needle, count, buf[-1400:])

    drain(1.2)
    wait_for(b"Ask anything")
    # /help lists the new auth commands.
    os.write(master, b"/help\r")
    wait_for(b"/login [provider]")
    wait_for(b"/logout [provider]")

    # /login <provider>: hidden API key input (never echoed), updates the live agent immediately.
    os.write(master, b"/login deepseek\r")
    wait_for(b"Sign in \xc2\xb7 deepseek")
    wait_for(b"Enter save")
    os.write(master, secret1.encode())
    drain(0.4)
    assert secret1.encode() not in buf, "API key was echoed while typing"
    assert b"\xe2\x80\xa2" in buf, "API key input should render masked bullets"
    os.write(master, b"\r")
    wait_for(b"Saved deepseek API key")
    wait_for(b"use /model to switch models")
    assert secret1.encode() not in buf, "API key was echoed after saving"
    auth = json.loads((ad / "auth.json").read_text())
    assert auth["deepseek"]["key"] == secret1, auth
    if os.name != "nt":
        assert ((ad / "auth.json").stat().st_mode & 0o777) == 0o600
    # A turn works in the same process without restart and uses the new key.
    os.write(master, b"say hi\r")
    wait_for(b"MOCK_OK")
    assert len(recorded_requests()) == 1, recorded_requests()
    assert recorded_requests()[-1]["authorization"] == f"Bearer {secret1}", recorded_requests()[-1]

    # /login <other-provider> switches the active model, persists the session, and reports the model.
    os.write(master, b"/login openai\r")
    wait_for(b"Sign in \xc2\xb7 openai")
    os.write(master, secret3.encode())
    drain(0.3)
    os.write(master, b"\r")
    wait_for(b"switched to openai/gpt-5")
    assert secret3.encode() not in buf
    auth = json.loads((ad / "auth.json").read_text())
    assert auth["openai"]["key"] == secret3, auth
    sfiles = sorted((ad / "sessions").glob("*.json"))
    assert len(sfiles) == 1, sfiles
    sess = json.loads(sfiles[0].read_text())
    assert sess["provider"] == "openai" and sess["model"] == "gpt-5", sess
    # /model can switch back to the mock endpoint.
    os.write(master, b"/model deepseek/mock-model\r")
    wait_for(b"Switched to deepseek/mock-model")

    # /logout <provider>: removes the stored key and clears the live agent credential.
    os.write(master, b"/logout deepseek\r")
    wait_for(b"Removed stored deepseek credentials")
    assert "deepseek" not in json.loads((ad / "auth.json").read_text())
    os.write(master, b"afterlogout\r")
    wait_count(b"MOCK_OK", 2)
    deadline = time.time() + 8
    while time.time() < deadline and len(recorded_requests()) < 2:
        drain(0.2)
    assert len(recorded_requests()) == 2, recorded_requests()
    assert recorded_requests()[-1]["authorization"] == "Bearer ", recorded_requests()[-1]
    drain(0.4)

    # No-arg /login opens the provider picker; Enter selects the first provider (deepseek).
    sign_deepseek_hits = buf.count(b"Sign in \xc2\xb7 deepseek")
    os.write(master, b"/login\r")
    wait_for(b"Sign in to provider")
    wait_for(b"default deepseek-flash")
    wait_for(b"default gpt-5")
    os.write(master, b"\r")
    deadline = time.time() + 6
    while time.time() < deadline and buf.count(b"Sign in \xc2\xb7 deepseek") <= sign_deepseek_hits:
        drain(0.2)
    assert buf.count(b"Sign in \xc2\xb7 deepseek") > sign_deepseek_hits, buf[-1200:]
    os.write(master, secret2.encode())
    drain(0.3)
    assert secret2.encode() not in buf
    os.write(master, b"\r")
    deadline = time.time() + 6
    saved2 = False
    while time.time() < deadline:
        try:
            d = json.loads((ad / "auth.json").read_text())
            if d.get("deepseek", {}).get("key") == secret2:
                saved2 = True
                break
        except Exception:
            pass
        drain(0.2)
    assert saved2, buf[-1200:]
    wait_for(b"use /model to switch models")
    os.write(master, b"second\r")
    wait_count(b"MOCK_OK", 3)
    deadline = time.time() + 8
    while time.time() < deadline and len(recorded_requests()) < 3:
        drain(0.2)
    assert len(recorded_requests()) == 3, recorded_requests()
    assert recorded_requests()[-1]["authorization"] == f"Bearer {secret2}", recorded_requests()[-1]
    drain(0.4)

    # No-arg /logout shows stored providers and removes the selected key.
    os.write(master, b"/logout\r")
    wait_for(b"Sign out of provider")
    wait_for(b"stored in auth.json")
    os.write(master, b"\r")
    removed = False
    deadline = time.time() + 6
    while time.time() < deadline:
        try:
            d = json.loads((ad / "auth.json").read_text())
            if "deepseek" not in d:
                removed = True
                break
        except Exception:
            pass
        drain(0.2)
    assert removed, buf[-1200:]
    drain(0.3)

    os.write(master, b"\x04")
    end = time.time() + 4
    while time.time() < end and proc.poll() is None:
        drain(0.1)
    if proc.poll() is None:
        proc.kill(); proc.wait(); raise AssertionError("tui login did not exit")
    assert_no_leaks(buf, "tui login/logout over PTY")
    print("PASS TUI /login and /logout (hidden key input, live agent update, provider switch + session persistence, pickers)")


def test_tui_history_compact(tmp: Path, base: str, env: dict):
    w = tmp / "work_history_compact"; w.mkdir()
    ad = tmp / "agent_history_compact"; ad.mkdir()
    sdir = ad / "sessions"; sdir.mkdir()
    (ad / "config.json").write_text(json.dumps({
        "provider": "deepseek", "model": "deepseek/mock-model", "base_url": base,
        "api_key": "test-key", "effort": "high",
    }))
    sid = "s_history_compact"
    session = {
        "version": 1, "id": sid, "title": "history", "cwd": str(w),
        "provider": "deepseek", "model": "mock-model",
        "settings": {"effort": "high", "mode": "auto", "goal": ""},
        "created_ns": 1, "updated_ns": 1,
        "messages": [
            {"id": "m1", "role": "user", "content": [{"type": "text", "text": "inspect the code"}]},
            {"id": "m2", "role": "assistant", "content": [
                {"type": "thinking", "thinking": "Let me inspect main.go before editing.\nThe entry point is small."},
                {"type": "tool_use", "id": "c1", "name": "read", "input": {"path": "main.go"}},
                {"type": "tool_use", "id": "c2", "name": "grep", "input": {"pattern": "main", "path": "."}},
                {"type": "tool_use", "id": "c3", "name": "bash", "input": {"command": "go test ./..."}},
            ]},
            {"id": "m3", "role": "user", "content": [
                {"type": "tool_result", "tool_use_id": "c1", "content": "package main\nfunc main() {}", "is_error": False},
                {"type": "tool_result", "tool_use_id": "c2", "content": "main.go:1: package main", "is_error": False},
                {"type": "tool_result", "tool_use_id": "c3", "content": "ok example", "is_error": False},
            ]},
            {"id": "m4", "role": "assistant", "content": [{"type": "text", "text": "Looks good."}]},
        ],
        "changes": [],
    }
    (sdir / f"{sid}.json").write_text(json.dumps(session))

    master, slave = pty.openpty()
    import fcntl
    fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 44, 140, 0, 0))
    tenv = env.copy(); tenv["TERM"] = "xterm-256color"; tenv.pop("NO_COLOR", None)
    proc = subprocess.Popen(
        [str(BIN), "--agent-dir", str(ad), "--no-mcp", "--no-skills", "--resume", sid],
        cwd=w, env=tenv, stdin=slave, stdout=slave, stderr=slave, close_fds=True)
    os.close(slave)
    buf = b""

    def drain(t):
        nonlocal buf
        end = time.time() + t
        while time.time() < end:
            r, _, _ = select.select([master], [], [], 0.05)
            if r:
                try:
                    data = os.read(master, 65536)
                except OSError:
                    break
                if not data:
                    break
                buf += data

    def wait_for(needle, timeout=8):
        deadline = time.time() + timeout
        while time.time() < deadline and needle not in buf:
            drain(0.2)
        assert needle in buf, (needle, buf[-1600:])

    drain(1.4)
    wait_for(b"inspect the code")
    wait_for(b"Looks good.")
    # Historical thinking is completed/collapsed, with merged tool activity and a preview.
    wait_for(b"Thought, searched for 1 pattern, read 1 file, ran 1 shell command")
    wait_for(b"Let me inspect main.go before editing.")
    wait_for(b"Ctrl+O to expand")
    # Consecutive explore calls collapse into one activity row; commands group separately.
    wait_for(b"Explored")
    wait_for(b"1 file, 1 search")
    wait_for(b'(main.go, "main" in .)')
    wait_for(b"Ran")
    wait_for(b"1 command")
    wait_for(b"(go test ./...)")
    assert b"Thinking\xe2\x80\xa6" not in buf, "historical thinking should not render as streaming"
    assert b"package main" not in buf, "historical tool output should start collapsed"
    assert b"ok example" not in buf, "historical tool output should start collapsed"

    # Ctrl+O expands thinking and grouped tool details in place.
    os.write(master, b"\x0f")
    wait_for(b"Ctrl+O to collapse")
    wait_for(b"package main")
    wait_for(b"ok example")
    wait_for(b"Read")
    wait_for(b"Grep")
    wait_for(b"Bash")

    # Collapse again, then run a live turn with thinking + write tool:
    # live activity attaches to the thinking summary and the edit tool groups.
    os.write(master, b"\x0f")
    drain(0.3)
    os.write(master, b"tool_task\r")
    wait_for(b"Done writing hello.txt.", timeout=10)
    wait_for(b"edited 1 file")
    wait_for(b"Edited")
    wait_for(b"1 file")
    wait_for(b"(hello.txt)")

    os.write(master, b"\x04")
    end = time.time() + 4
    while time.time() < end and proc.poll() is None:
        drain(0.1)
    if proc.poll() is None:
        proc.kill(); proc.wait(); raise AssertionError("tui history compact did not exit")
    assert_no_leaks(buf, "tui compact history over PTY")
    print("PASS TUI compact history (collapsed thinking with activity summary + preview, grouped explore/command rows, Ctrl+O expansion)")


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

    # 3. Identical consecutive tool calls are blocked instead of executed twice.
    w_rep = tmp / "work_rep"; w_rep.mkdir()
    ad_rep = tmp / "agent_rep"; ad_rep.mkdir()
    r3 = run(base_args(ad_rep, base) + ["--yolo", "--no-session", "--mode", "json", "-p", "repeat_tool_task"], w_rep, env)
    assert r3.returncode == 0, r3.stderr
    ev3 = [json.loads(l) for l in r3.stdout.splitlines() if l.strip()]
    assert ev3[-1]["finalText"] == "REPEAT_BLOCKED", ev3[-1]
    rep_ends = [e for e in ev3 if e["type"] == "tool_execution_end"]
    assert len(rep_ends) == 2 and not rep_ends[0]["isError"] and rep_ends[1]["isError"], rep_ends
    assert "Repeated identical tool call" in rep_ends[1]["result"]["content"][0]["text"], rep_ends[1]
    assert (w_rep / "repeat_count.txt").read_text() == "run\n"
    print("PASS benchmark optimizations (test-failure gate + HTTP_PROXY + repeated-call guard)")


CASES = {case.__name__.removeprefix("test_"): case for case in (
    test_cli_basics,
    test_auth,
    test_custom_provider,
    test_oauth_login,
    test_oauth_pkce_login,
    test_headless,
    test_cost_budget,
    test_tool_loop_and_session,
    test_permissions,
    test_parallel_tools,
    test_parallel_subagents,
    test_nested_subagents,
    test_background_subagents,
    test_plugins,
    test_codemode,
    test_browser_tools,
    test_browser_real_chrome,
    test_lsp_diagnostics,
    test_policy_rules_and_trust,
    test_rpc,
    test_acp,
    test_server,
    test_mcp_deferred_and_hooks,
    test_http_mcp,
    test_mcp_resources,
    test_mcp_prompts,
    test_mcp_sampling,
    test_web_tools,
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
    test_responses_adapter,
    test_tui,
    test_tui_auto,
    test_tui_program_status,
    test_session_settings_resume,
    test_missing_credentials,
    test_http_session_settings,
    test_tui_settings_resume,
    test_stdio_session_resume,
    test_tui_resume_picker,
    test_tui_queue_panel,
    test_tui_bash_mode,
    test_tui_login_logout,
    test_tui_history_compact,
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
