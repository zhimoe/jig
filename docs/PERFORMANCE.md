# Performance snapshot

`scripts/bench.sh` (backed by `scripts/bench.py`) measures a ReleaseFast `jig` binary with no network access and no API key. It starts the offline scripted provider from [tests/mock_provider.py](../tests/mock_provider.py) on loopback, so timings cover jig's own startup, request building, streaming, tool scheduling, session persistence, and HTTP/SSE plumbing rather than model latency.

```bash
./scripts/bench.sh zig-out/bin/jig
BENCH_RUNS=10 ./scripts/bench.sh zig-out/bin/jig
python3 scripts/bench.py zig-out/bin/jig --runs 5 --json
```

## Workloads

| Metric | What it measures |
| --- | --- |
| `startup --version` | Process spawn to exit for `jig --version` (`max(runs * 4, 20)` samples; median/p95/min) |
| `help_bytes` | Size of `jig --help` output |
| `headless simple turn` | `--mode json -p "say hi"`: one streamed model call, canonical message persistence in memory, event emission |
| `headless write tool loop` | `tool_task`: model tool call → `write` tool execution → second model turn |
| `headless parallel reads` | `parallel_reads_task`: three `read` calls scheduled in one step with ordered results |
| `http_health_ready_ms` | `jig serve` spawn to `GET /api/health` returning 200 |
| `http prompt → SSE agent_end` | `POST /api/sessions/:id/prompt` through SSE stream until `agent_end` |
| `version_max_rss_bytes` / `_kb` | Peak RSS for `--version` via `/usr/bin/time` |

## Reference snapshot

Measured on macOS arm64 (`zig build -Doptimize=ReleaseFast`, 2026-12-17, 5 runs unless noted):

```text
binary: jig (2555776 bytes)
startup --version: median=3.2 ms p95=3.7 ms min=3.0 ms (n=20)
help_bytes: 5157
headless simple turn: median=24.4 ms p95=26.0 ms min=21.5 ms (n=5)
headless write tool loop: median=42.7 ms p95=45.4 ms min=41.4 ms (n=5)
headless parallel reads: median=44.6 ms p95=45.6 ms min=43.0 ms (n=5)
http_health_ready_ms: 18.1
http prompt -> SSE agent_end: median=86.2 ms p95=86.9 ms min=85.2 ms (n=5)
version_max_rss_bytes: 1998848
```

Numbers vary with machine load and filesystem. Re-run the script on the target host before making decisions.

## Local startup / footprint comparison

`scripts/compare.py` measures only `<tool> --version` spawn-to-exit latency and the resolved executable's file size (no prompts, no network, no API keys). It auto-discovers installed `niya`, `mote`, `pi`, `codex`, and `claude` commands on `PATH` and skips missing ones.

```bash
python3 scripts/compare.py zig-out/bin/jig --runs 20
make compare
```

Snapshot on macOS arm64, 2026-12-17 (n=20 sequential runs per tool):

| tool | version | median ms | p95 ms | executable bytes | notes |
| --- | --- | ---: | ---: | ---: | --- |
| jig | 0.3.0 | 3.14 | 3.66 | 2,555,776 | single native binary |
| pi | 1.10.0 | 198.49 | 203.00 | 1,467 | shell launcher; external Node.js runtime not counted |
| codex | codex-cli 0.174.0 | 12.75 | 13.39 | 279,061,520 | standalone executable |
| claude | 2.1.347 (Claude Code) | 13.39 | 14.73 | 325,017,088 | standalone executable |

`niya` and `mote` were not installed on the measurement host and were skipped. In this sample jig has the lowest `--version` startup median and the smallest self-contained executable; pi's launcher delegates to an external Node.js runtime whose size is not included above.

## Offline full-task comparison (jig, pi, claude, codex)

`scripts/compare_tasks.py` runs actual agent CLI tasks against the same loopback scripted provider (`tests/mock_provider.py`) in isolated temporary `HOME`, agent config, and workspace directories, with no API keys or external network calls.

```bash
python3 scripts/compare_tasks.py zig-out/bin/jig --runs 5
```

Workloads:

1. **Simple turn** (`say hi`): one streamed model call, verified by the scripted response (`MOCK_OK` for jig/pi, `ANTHROPIC_OK` for claude, `RESPONSES_OK` for codex).
2. **Write tool loop** (`tool_task`): the provider emits a tool call (jig/pi `write`, claude `Write`, codex `exec_command` running a fixed `printf ... > hello.txt` in its workspace-write sandbox) then a second turn after the tool result; each run deletes the target file first and verifies `hello.txt` contains exactly `hello from mock\n`.

Snapshot on macOS arm64, 2026-12-17 (n=5 runs per workload):

| tool | simple median ms | tool-loop median ms | tool-loop p95 ms |
| --- | ---: | ---: | ---: |
| jig | 24.1 | 42.8 | 43.9 |
| pi | 263.3 | 290.2 | 304.5 |
| claude | 100.0 | 114.2 | 123.7 |
| codex | 791.9 | 791.7 | 1045.3 |

In this offline harness jig had the lowest median wall time on both workloads among the four measured tools. Notes on scope:

- `niya` and `mote` were not installed on the measurement host and are skipped (the script auto-discovers tools on `PATH`; `scripts/compare.py --tool name=/path` accepts explicit binaries). A web search on 2026-12-17 did not surface installable packages or releases matching the `niya 0.8.6` (Nim) / `mote 2.0.2` (Go) snapshot entries in [FEATURES.md](FEATURES.md), so no comparison numbers are claimed for them.
- Codex is configured with a temporary `CODEX_HOME/config.toml` custom `responses` provider (`requires_openai_auth = false`, loopback `NO_PROXY`), `approval_policy = "never"`, and `sandbox_mode = "workspace-write"` inside the temporary workspace.
- The provider is local and zero-latency, so these numbers reflect agent CLI overhead (runtime startup, request/streaming handling, tool loop) rather than model latency, token efficiency, or output quality. Each product uses its own default system prompt/tool schema; the scripted provider answers them deterministically.
