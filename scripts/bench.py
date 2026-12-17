#!/usr/bin/env python3
"""Reproducible performance snapshot for a ReleaseFast jig binary.

Measures process startup, binary/help size, headless turn latency against the
offline scripted provider (`say hi`, a write tool loop, parallel read tool
calls), and `jig serve` health-ready + HTTP/SSE turn latency.

Usage: python3 scripts/bench.py <path-to-jig> [--runs N] [--json]
"""
from __future__ import annotations

import argparse
import json
import math
import os
import socket
import statistics
import subprocess
import sys
import tempfile
import threading
import time
import urllib.request
from http.server import ThreadingHTTPServer
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tests"))
from mock_provider import MockHandler  # noqa: E402


def env_for(tmp: Path) -> dict:
    env = {k: os.environ[k] for k in ("PATH", "LANG", "LC_ALL", "TMPDIR", "SYSTEMROOT") if k in os.environ}
    env.update(HOME=str(tmp), JIG_AGENT_DIR=str(tmp / ".jig"), NO_COLOR="1", TERM="dumb")
    return env


def timed(cmd: list[str], cwd: Path, env: dict, timeout: float = 30.0) -> float:
    t = time.perf_counter()
    r = subprocess.run(cmd, cwd=cwd, env=env, capture_output=True, text=True, timeout=timeout)
    dt = (time.perf_counter() - t) * 1000.0
    if r.returncode != 0:
        raise RuntimeError(f"benchmark command failed rc={r.returncode}: {cmd[:4]} stderr={r.stderr[:300]}")
    return dt


def summarize(vals: list[float]) -> dict:
    s = sorted(vals)
    p95_idx = min(len(s) - 1, max(0, math.ceil(0.95 * len(s)) - 1))
    return {
        "median_ms": round(statistics.median(s), 1),
        "p95_ms": round(s[p95_idx], 1),
        "min_ms": round(s[0], 1),
        "runs": len(s),
    }


def free_port() -> int:
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    port = s.getsockname()[1]
    s.close()
    return port


def http_json(url: str, body: dict | None = None) -> tuple[int, dict]:
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(url, data=data, headers={"Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=15) as resp:
        return resp.status, json.load(resp)


def wait_agent_end(url: str, after: int) -> float:
    start = time.perf_counter()
    req = urllib.request.Request(f"{url}?after={after}", headers={"Last-Event-ID": str(after)})
    with urllib.request.urlopen(req, timeout=20) as resp:
        seq = None
        for raw in resp:
            line = raw.decode("utf-8", "replace").strip()
            if line.startswith("id:"):
                seq = int(line[3:].strip())
            elif line.startswith("data:"):
                ev = json.loads(line[5:])
                if ev.get("type") == "agent_end":
                    return (time.perf_counter() - start) * 1000.0
    raise RuntimeError("SSE stream ended before agent_end")


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("binary", type=Path)
    ap.add_argument("--runs", type=int, default=int(os.environ.get("BENCH_RUNS", "5")))
    ap.add_argument("--json", action="store_true")
    args = ap.parse_args()
    binary = args.binary.resolve()
    if not binary.is_file():
        ap.error(f"binary not found: {binary}")
    runs = max(1, args.runs)
    out: dict = {"binary": str(binary.name), "size_bytes": binary.stat().st_size}

    with tempfile.TemporaryDirectory(prefix="jig-bench-") as d:
        tmp = Path(d)
        env = env_for(tmp)

        # Startup (--version).
        startup = []
        for _ in range(max(runs * 4, 20)):
            t = time.perf_counter()
            subprocess.run([str(binary), "--version"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=True)
            startup.append((time.perf_counter() - t) * 1000.0)
        out["startup_version"] = summarize(startup)
        out["help_bytes"] = len(subprocess.run([str(binary), "--help"], capture_output=True, text=True, check=True).stdout)

        with ThreadingHTTPServer(("127.0.0.1", 0), MockHandler) as server:
            threading.Thread(target=server.serve_forever, daemon=True).start()
            base = f"http://127.0.0.1:{server.server_port}/v1"
            w = tmp / "work"
            w.mkdir()
            ad = tmp / "agent"
            ad.mkdir()
            for name in ("a.txt", "b.txt", "c.txt"):
                (w / name).write_text(f"{name.upper()}_LINE\n" * 50)
            common = [
                str(binary), "--agent-dir", str(ad), "--provider", "deepseek", "-m", "mock-model",
                "--base-url", base, "--api-key", "test-key", "--thinking", "high",
                "--no-mcp", "--no-skills", "--no-session", "--mode", "json", "-p",
            ]
            simple, tool, parallel = [], [], []
            for _ in range(runs):
                simple.append(timed(common + ["say hi"], w, env))
                (w / "hello.txt").unlink(missing_ok=True)
                tool.append(timed(common + ["tool_task"], w, env))
                parallel.append(timed(common + ["parallel_reads_task"], w, env))
            out["headless_simple"] = summarize(simple)
            out["headless_tool_write"] = summarize(tool)
            out["headless_parallel_reads"] = summarize(parallel)

            # HTTP server: health readiness and prompt -> SSE agent_end latency.
            port = free_port()
            t0 = time.perf_counter()
            srv = subprocess.Popen(
                [str(binary), "--agent-dir", str(ad), "--provider", "deepseek", "-m", "mock-model",
                 "--base-url", base, "--api-key", "test-key", "--no-mcp", "--no-skills",
                 "serve", "--port", str(port), "--yolo", "--workspace-root", str(w)],
                cwd=w, env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
            )
            try:
                url = f"http://127.0.0.1:{port}"
                for _ in range(200):
                    try:
                        with urllib.request.urlopen(url + "/api/health", timeout=1) as r:
                            if r.status == 200:
                                break
                    except Exception:
                        time.sleep(0.02)
                out["http_health_ready_ms"] = round((time.perf_counter() - t0) * 1000.0, 1)
                _, created = http_json(url + "/api/sessions", {})
                sid = created["id"]
                shttp = http_json(url + "/api/sessions", {})[1]
                http_runs = []
                for i in range(max(2, min(runs, 5))):
                    target = sid if i == 0 else shttp["id"]
                    _, res = http_json(f"{url}/api/sessions/{target}/prompt", {"text": "say hi"})
                    http_runs.append(wait_agent_end(f"{url}/api/sessions/{target}/events", res["after_seq"]))
                out["http_turn_sse"] = summarize(http_runs)
            finally:
                srv.terminate()
                try:
                    srv.wait(timeout=3)
                except Exception:
                    srv.kill()
                    srv.wait(timeout=3)

    if args.json:
        print(json.dumps(out, indent=2))
    else:
        print(f"binary: {out['binary']} ({out['size_bytes']} bytes)")
        def line(key: str, label: str):
            s = out[key]
            print(f"{label}: median={s['median_ms']} ms p95={s['p95_ms']} ms min={s['min_ms']} ms (n={s['runs']})")
        line("startup_version", "startup --version")
        print(f"help_bytes: {out['help_bytes']}")
        line("headless_simple", "headless simple turn")
        line("headless_tool_write", "headless write tool loop")
        line("headless_parallel_reads", "headless parallel reads")
        print(f"http_health_ready_ms: {out['http_health_ready_ms']}")
        line("http_turn_sse", "http prompt -> SSE agent_end")
    return 0


if __name__ == "__main__":
    sys.exit(main())
