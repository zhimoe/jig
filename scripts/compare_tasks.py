#!/usr/bin/env python3
"""Offline full-task comparison: one-shot prompt and write-tool loop.

Runs jig, pi, and claude (when installed) in isolated temporary HOME/agent
directories against the same loopback scripted provider from
tests/mock_provider.py. No API keys or external network are used. Verifies
each run's result (expected text; for the tool task, the written file bytes)
and reports median/p95 wall time.

Usage: python3 scripts/compare_tasks.py [jig-binary] [--runs N] [--json]
"""
from __future__ import annotations

import argparse
import json
import math
import os
import shutil
import statistics
import subprocess
import sys
import tempfile
import threading
import time
from http.server import ThreadingHTTPServer
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tests"))
from mock_provider import MockHandler  # noqa: E402

BASE_ENV_KEYS = ("PATH", "LANG", "LC_ALL", "TMPDIR", "SYSTEMROOT")


def base_env(tmp: Path) -> dict:
    env = {k: os.environ[k] for k in BASE_ENV_KEYS if k in os.environ}
    env.update(HOME=str(tmp), NO_COLOR="1", TERM="dumb")
    return env


class Runner:
    name: str
    expected_simple: str

    def __init__(self, tmp_root: Path, base_url: str):
        self.tmp = tmp_root
        self.base_url = base_url
        self.origin = base_url.rsplit("/v1", 1)[0]
        self.work = tmp_root / "work"
        self.work.mkdir(parents=True, exist_ok=True)
        self.agent = tmp_root / "agent"
        self.agent.mkdir(parents=True, exist_ok=True)

    def run(self, prompt: str, timeout: float = 30.0) -> tuple[float, str]:
        raise NotImplementedError

    def check(self, prompt: str) -> tuple[bool, float, str]:
        hello = self.work / "hello.txt"
        hello.unlink(missing_ok=True)
        started = time.perf_counter()
        out = self.run(prompt)
        ms = (time.perf_counter() - started) * 1000.0
        if prompt == "say hi":
            ok = self.expected_simple in out
        else:
            ok = hello.exists() and hello.read_text() == "hello from mock\n"
        return ok, ms, out


class JigRunner(Runner):
    name = "jig"
    expected_simple = "MOCK_OK"

    def __init__(self, tmp_root: Path, base_url: str, binary: Path):
        super().__init__(tmp_root, base_url)
        self.binary = binary

    def run(self, prompt: str, timeout: float = 30.0) -> str:
        env = base_env(self.tmp)
        env["JIG_AGENT_DIR"] = str(self.agent)
        cmd = [
            str(self.binary), "--agent-dir", str(self.agent), "--provider", "deepseek",
            "-m", "mock-model", "--base-url", self.base_url, "--api-key", "test-key",
            "--thinking", "high", "--no-mcp", "--no-skills", "--no-session",
            "--mode", "json", "-p", prompt,
        ]
        r = subprocess.run(cmd, cwd=self.work, env=env, capture_output=True, text=True, timeout=timeout)
        if r.returncode != 0:
            raise RuntimeError(f"jig rc={r.returncode}: {r.stderr[:200]}")
        return r.stdout


class PiRunner(Runner):
    name = "pi"
    expected_simple = "MOCK_OK"

    def __init__(self, tmp_root: Path, base_url: str, binary: str):
        super().__init__(tmp_root, base_url)
        self.binary = binary
        (self.agent / "models.json").write_text(json.dumps({
            "providers": {
                "mock": {
                    "baseUrl": base_url,
                    "api": "openai-completions",
                    "apiKey": "test-key",
                    "models": [{"id": "mock-model"}],
                }
            }
        }))

    def run(self, prompt: str, timeout: float = 30.0) -> str:
        env = base_env(self.tmp)
        env["PI_CODING_AGENT_DIR"] = str(self.agent)
        cmd = [
            self.binary, "--agent-dir", str(self.agent), "--provider", "mock",
            "--model", "mock-model", "--no-session", "-p", prompt,
        ]
        r = subprocess.run(cmd, cwd=self.work, env=env, capture_output=True, text=True, timeout=timeout)
        if r.returncode != 0:
            raise RuntimeError(f"pi rc={r.returncode}: {r.stderr[:200]}")
        return r.stdout


class CodexRunner(Runner):
    name = "codex"
    expected_simple = "RESPONSES_OK"

    def __init__(self, tmp_root: Path, base_url: str, binary: str):
        super().__init__(tmp_root, base_url)
        self.binary = binary
        self.codex_home = tmp_root / "codex_home"
        self.codex_home.mkdir(parents=True, exist_ok=True)
        (self.codex_home / "config.toml").write_text(
            f'model = "mock-model"\n'
            f'model_provider = "mock"\n'
            f'approval_policy = "never"\n'
            f'sandbox_mode = "workspace-write"\n'
            f'[model_providers.mock]\n'
            f'name = "mock"\n'
            f'base_url = "{base_url}"\n'
            f'wire_api = "responses"\n'
            f'env_key = "MOCK_API_KEY"\n'
            f'requires_openai_auth = false\n'
        )

    def run(self, prompt: str, timeout: float = 30.0) -> str:
        env = base_env(self.tmp)
        env.update({
            "CODEX_HOME": str(self.codex_home),
            "MOCK_API_KEY": "test-key",
            "NO_PROXY": "127.0.0.1,localhost",
            "no_proxy": "127.0.0.1,localhost",
        })
        cmd = [self.binary, "exec", "--skip-git-repo-check", "-C", str(self.work), prompt]
        r = subprocess.run(cmd, cwd=self.work, env=env, capture_output=True, text=True, timeout=timeout, stdin=subprocess.DEVNULL)
        if r.returncode != 0:
            raise RuntimeError(f"codex rc={r.returncode}: {r.stderr[:200]}")
        return r.stdout


class ClaudeRunner(Runner):
    name = "claude"
    expected_simple = "ANTHROPIC_OK"

    def __init__(self, tmp_root: Path, base_url: str, binary: str):
        super().__init__(tmp_root, base_url)
        self.binary = binary

    def run(self, prompt: str, timeout: float = 30.0) -> str:
        env = base_env(self.tmp)
        env.update({
            "ANTHROPIC_BASE_URL": self.origin,
            "ANTHROPIC_API_KEY": "test-key",
            "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC": "1",
            "DISABLE_AUTOUPDATER": "1",
        })
        cmd = [self.binary, "-p"]
        if prompt != "say hi":
            # The isolated temp workspace + scripted mock only emit a Write tool call.
            cmd.append("--dangerously-skip-permissions")
        cmd.append(prompt)
        r = subprocess.run(cmd, cwd=self.work, env=env, capture_output=True, text=True, timeout=timeout, stdin=subprocess.DEVNULL)
        if r.returncode != 0:
            raise RuntimeError(f"claude rc={r.returncode}: {r.stderr[:200]}")
        return r.stdout


def summarize(vals: list[float]) -> dict:
    s = sorted(vals)
    p95_idx = min(len(s) - 1, max(0, math.ceil(0.95 * len(s)) - 1))
    return {
        "median_ms": round(statistics.median(s), 1),
        "p95_ms": round(s[p95_idx], 1),
        "min_ms": round(s[0], 1),
        "runs": len(s),
    }


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("jig", nargs="?", type=Path, default=ROOT / "zig-out" / "bin" / "jig")
    ap.add_argument("--runs", type=int, default=int(os.environ.get("COMPARE_RUNS", "3")))
    ap.add_argument("--json", action="store_true")
    args = ap.parse_args()
    if not args.jig.is_file():
        ap.error(f"jig binary not found: {args.jig}")
    runs = max(1, args.runs)

    results: list[dict] = []
    with ThreadingHTTPServer(("127.0.0.1", 0), MockHandler) as server:
        threading.Thread(target=server.serve_forever, daemon=True).start()
        base_url = f"http://127.0.0.1:{server.server_port}/v1"
        with tempfile.TemporaryDirectory(prefix="jig-compare-tasks-") as d:
            root = Path(d)
            runners: list[Runner] = []
            for maker in (
                lambda: JigRunner(root / "jig", base_url, args.jig.resolve()),
                lambda: PiRunner(root / "pi", base_url, shutil.which("pi")) if shutil.which("pi") else None,
                lambda: ClaudeRunner(root / "claude", base_url, shutil.which("claude")) if shutil.which("claude") else None,
                lambda: CodexRunner(root / "codex", base_url, shutil.which("codex")) if shutil.which("codex") else None,
            ):
                r = maker()
                if r is not None:
                    runners.append(r)
            for runner in runners:
                simple_ms, tool_ms = [], []
                failed = None
                for _ in range(runs):
                    for prompt, bucket in (("say hi", simple_ms), ("tool_task", tool_ms)):
                        try:
                            ok, ms, out = runner.check(prompt)
                        except Exception as exc:
                            failed = str(exc)
                            break
                        if not ok:
                            failed = f"verification failed for {prompt}: {out[:160]!r}"
                            break
                        bucket.append(ms)
                    if failed:
                        break
                entry: dict = {"tool": runner.name}
                if failed:
                    entry["error"] = failed
                else:
                    entry["simple"] = summarize(simple_ms)
                    entry["tool_write"] = summarize(tool_ms)
                results.append(entry)

    if args.json:
        print(json.dumps(results, indent=2))
        return 0
    print(f"{'tool':<8} {'simple_median_ms':>17} {'tool_median_ms':>15} {'tool_p95_ms':>12}")
    for r in results:
        if "error" in r:
            print(f"{r['tool']:<8} FAILED: {r['error']}")
        else:
            print(f"{r['tool']:<8} {r['simple']['median_ms']:>17} {r['tool_write']['median_ms']:>15} {r['tool_write']['p95_ms']:>12}")
    print(f"(n={runs} runs per workload; isolated temp HOME/workspace; offline scripted provider; verified output/file)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
