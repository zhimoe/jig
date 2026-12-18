import test from "node:test";
import assert from "node:assert/strict";
import http from "node:http";
import type { IncomingMessage, ServerResponse } from "node:http";
import {
  chmodSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  rmSync,
  statSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

import { JigProcessError, RpcSession, query, runOnce } from "../src/index.ts";
import type { SpawnOptions } from "../src/index.ts";

const TEST_DIR = dirname(fileURLToPath(import.meta.url));
const SDK_DIR = resolve(TEST_DIR, "..");
const REPO_ROOT = resolve(SDK_DIR, "../..");

function findJigBinary(): string | null {
  const candidates: string[] = [];
  if (process.env.JIG_BIN) candidates.push(process.env.JIG_BIN);
  candidates.push(join(REPO_ROOT, "zig-out", "bin", "jig"));
  candidates.push(join(REPO_ROOT, "zig-out/safe", "bin", "jig"));
  for (const candidate of candidates) {
    try {
      if (statSync(candidate).isFile()) return candidate;
    } catch {
      // keep looking
    }
  }
  return null;
}

function contentText(content: unknown): string {
  if (typeof content === "string") return content;
  if (Array.isArray(content)) {
    return content
      .map((b) => (b && typeof b === "object" ? String((b as any).text ?? "") : ""))
      .join(" ");
  }
  return "";
}

async function startMockLlm(): Promise<{
  url: string;
  requests: Array<{ url: string; body: any }>;
  close: () => Promise<void>;
}> {
  const requests: Array<{ url: string; body: any }> = [];
  const server = http.createServer(async (req: IncomingMessage, res: ServerResponse) => {
    res.on("error", () => {});
    const method = req.method ?? "POST";
    const chunks: Buffer[] = [];
    for await (const chunk of req) {
      chunks.push(Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk));
    }
    let body: any = {};
    try {
      body = JSON.parse(Buffer.concat(chunks).toString("utf8") || "{}");
    } catch {
      body = {};
    }
    requests.push({ url: req.url ?? "", body });

    if (
      method !== "POST" ||
      !(
        req.url === "/v1/chat/completions" ||
        req.url === "/chat/completions" ||
        req.url === "/v1/messages"
      )
    ) {
      res.writeHead(404);
      res.end();
      return;
    }

    const msgs: any[] = Array.isArray(body.messages) ? body.messages : [];
    const last = msgs.length > 0 ? msgs[msgs.length - 1] : {};
    const sysText = contentText(msgs.length > 0 ? msgs[0].content : "");
    const allUserText = msgs
      .filter((m) => m && m.role === "user")
      .map((m) => contentText(m.content))
      .join(" ");
    const model = body.model ?? "mock-model";
    const base = { id: "chatcmpl-ts", object: "chat.completion.chunk", model };
    const usage = { prompt_tokens: 90, completion_tokens: 18 };

    const sendChunks = (events: any[]): void => {
      res.writeHead(200, {
        "Content-Type": "text/event-stream",
        "Cache-Control": "no-cache",
        Connection: "close",
      });
      for (const ev of events) {
        res.write(`data: ${JSON.stringify(ev)}\n\n`);
      }
      res.write("data: [DONE]\n\n");
      res.end();
    };
    const sendText = (text: string): void => {
      const mid = Math.max(1, Math.floor(text.length / 2));
      const parts = text.length > 1 ? [text.slice(0, mid), text.slice(mid)] : [text];
      const events: any[] = parts.map((part) => ({
        ...base,
        choices: [{ index: 0, delta: { content: part }, finish_reason: null }],
      }));
      events.push({ ...base, choices: [{ index: 0, delta: {}, finish_reason: "stop" }] });
      events.push({ ...base, choices: [], usage });
      sendChunks(events);
    };

    if (sysText.toLowerCase().includes("summarizing an ongoing coding session")) {
      sendText("TS_SUMMARY_OK");
      return;
    }
    if (last.role === "tool") {
      sendText("TS_E2E_DONE");
      return;
    }
    if (allUserText.toLowerCase().includes("write")) {
      const args = JSON.stringify({ path: "hello.txt", content: "hi from ts\n" });
      const splitAt = 20;
      const events = [
        {
          ...base,
          choices: [
            {
              index: 0,
              delta: {
                tool_calls: [
                  {
                    index: 0,
                    id: "call_ts_1",
                    type: "function",
                    function: { name: "write", arguments: args.slice(0, splitAt) },
                  },
                ],
              },
              finish_reason: null,
            },
          ],
        },
        {
          ...base,
          choices: [
            {
              index: 0,
              delta: {
                tool_calls: [
                  {
                    index: 0,
                    function: { arguments: args.slice(splitAt) },
                  },
                ],
              },
              finish_reason: null,
            },
          ],
        },
        { ...base, choices: [{ index: 0, delta: {}, finish_reason: "tool_calls" }] },
        { ...base, choices: [], usage },
      ];
      sendChunks(events);
      return;
    }
    sendText("MOCK_OK");
  });

  await new Promise<void>((resolveListen) =>
    server.listen(0, "127.0.0.1", () => resolveListen()),
  );
  const addr = server.address();
  const port = typeof addr === "object" && addr ? addr.port : 0;
  return {
    url: `http://127.0.0.1:${port}/v1`,
    requests,
    close: async () => {
      await new Promise<void>((resolveClose) => {
        server.close(() => resolveClose());
        if (typeof server.closeAllConnections === "function") server.closeAllConnections();
      });
    },
  };
}

function makeWorkspace(): { root: string; ws: string; agentDir: string } {
  const root = mkdtempSync(join(tmpdir(), "jig-ts-rpc-"));
  const ws = join(root, "work");
  const agentDir = join(root, "agent");
  mkdirSync(ws, { recursive: true });
  mkdirSync(agentDir, { recursive: true });
  return { root, ws, agentDir };
}

test("RpcSession end-to-end against real jig binary and mock LLM", async (t) => {
  const bin = findJigBinary();
  if (!bin) {
    t.skip("jig binary not found; set JIG_BIN or build zig-out/bin/jig");
    return;
  }
  const mock = await startMockLlm();
  const dirs = makeWorkspace();
  const options: SpawnOptions = {
    binary: bin,
    cwd: dirs.ws,
    agentDir: dirs.agentDir,
    provider: "deepseek",
    model: "mock-model",
    baseUrl: mock.url,
    apiKey: "test-key",
    noMcp: true,
    noSkills: true,
    noSession: true,
    env: { NO_COLOR: "1" },
  };
  const rpc = new RpcSession(options);
  try {
    await rpc.start();
    assert.equal(rpc.serverInfo.protocol, "jig-rpc/1");
    assert.equal(rpc.serverInfo.name, "jig");

    const hi = await rpc.run("say hi");
    assert.equal(hi.finalText, "MOCK_OK");
    assert.equal(hi.stopReason, "end_turn");
    assert.ok(hi.events.some((e) => e.type === "text"));
    assert.ok(hi.events.some((e) => e.type === "agent_end"));
    assert.ok(hi.steps >= 1);

    const wrote = await rpc.run("please write hello.txt");
    assert.equal(wrote.finalText, "TS_E2E_DONE");
    assert.equal(wrote.stopReason, "end_turn");
    assert.equal(readFileSync(join(dirs.ws, "hello.txt"), "utf8"), "hi from ts\n");
    assert.ok(
      wrote.events.some((e) => e.type === "tool_start" && e.toolName === "write"),
    );
    assert.ok(
      wrote.events.some(
        (e) => e.type === "tool_end" && e.toolName === "write" && e.isError === false,
      ),
    );
    assert.ok(wrote.events.some((e) => e.type === "agent_end"));

    const st = await rpc.status();
    assert.equal(st.running, false);
    assert.equal(st.mode, "auto");

    assert.equal(await rpc.setMode("yolo"), "yolo");
    assert.equal((await rpc.status()).mode, "yolo");
    assert.equal(await rpc.setMode("auto"), "auto");
    assert.equal((await rpc.status()).mode, "auto");

    await assert.rejects(
      () => rpc.setMode("nonsense" as any),
      (err: any) => err instanceof JigProcessError && /invalid mode/i.test(err.message),
    );

    const compacted = await rpc.compact();
    assert.ok(compacted && typeof compacted === "object");

    const fresh = await rpc.newSession();
    assert.equal(fresh.ok, true);
    assert.equal((await rpc.status()).messages, 0);
    assert.equal((await rpc.getState()).mode, "auto");

    const shutdownRes = await rpc.shutdown();
    assert.equal(shutdownRes.ok, true);
    await rpc.close();
  } finally {
    try {
      await rpc.close();
    } catch {
      // cleanup best effort when test already failed
    }
    await mock.close();
    rmSync(dirs.root, { recursive: true, force: true });
  }
});

test("query and runOnce helpers spawn jig rpc subprocesses", async (t) => {
  const bin = findJigBinary();
  if (!bin) {
    t.skip("jig binary not found; set JIG_BIN or build zig-out/bin/jig");
    return;
  }
  const mock = await startMockLlm();
  const dirs = makeWorkspace();
  const spawnOptions: SpawnOptions = {
    binary: bin,
    cwd: dirs.ws,
    agentDir: dirs.agentDir,
    provider: "deepseek",
    model: "mock-model",
    baseUrl: mock.url,
    apiKey: "test-key",
    noMcp: true,
    noSkills: true,
    noSession: true,
    env: { NO_COLOR: "1" },
  };
  try {
    const result = await runOnce("say hi", { spawnOptions });
    assert.equal(result.finalText, "MOCK_OK");
    assert.equal(result.stopReason, "end_turn");

    const types: string[] = [];
    const textParts: string[] = [];
    for await (const ev of query("say hi", { spawnOptions })) {
      types.push(ev.type);
      if (ev.type === "text") textParts.push(ev.text);
    }
    assert.equal(textParts.join(""), "MOCK_OK");
    assert.ok(types.includes("agent_end"));
  } finally {
    await mock.close();
    rmSync(dirs.root, { recursive: true, force: true });
  }
});

test("RpcSession reports early exit stderr and allocator leaks", async (t) => {
  if (process.platform === "win32") {
    t.skip("shell-script subprocess test is POSIX-only");
    return;
  }
  const dir = mkdtempSync(join(tmpdir(), "jig-ts-fake-"));
  try {
    const plain = join(dir, "fake-plain.sh");
    writeFileSync(plain, "#!/bin/sh\necho 'boom from fake jig' >&2\nexit 3\n");
    chmodSync(plain, 0o755);
    const rpc1 = new RpcSession({ binary: plain });
    await assert.rejects(
      () => rpc1.start(),
      (err: any) =>
        err instanceof JigProcessError &&
        /boom from fake jig/.test(err.message) &&
        /boom from fake jig/.test(err.stderr),
    );
    await rpc1.close();

    const leaky = join(dir, "fake-leak.sh");
    writeFileSync(
      leaky,
      "#!/bin/sh\necho 'error: memory address 0x1234abcd leaked: 64 bytes' >&2\nexit 2\n",
    );
    chmodSync(leaky, 0o755);
    const rpc2 = new RpcSession({ binary: leaky });
    await assert.rejects(
      () => rpc2.start(),
      (err: any) =>
        err instanceof JigProcessError && /memory leak/i.test(err.message),
    );
    await assert.rejects(
      () => rpc2.close(),
      (err: any) => err instanceof JigProcessError && /memory leak/i.test(err.message),
    );
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});
