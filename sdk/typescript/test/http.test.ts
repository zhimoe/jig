import test from "node:test";
import assert from "node:assert/strict";
import http from "node:http";
import type { IncomingMessage, ServerResponse } from "node:http";

import {
  HttpTransport,
  ImageAttachment,
  JigAuthError,
  JigConflictError,
  JigForbiddenError,
  JigHttpError,
  JigNotFoundError,
  JigClient,
  query,
  runOnce,
} from "../src/index.ts";
import type {
  AgentEvent,
  ResyncEvent,
  StatusEvent,
  TextDelta,
  ThinkingDelta,
  ToolEnd,
  ToolStart,
  TurnEnd,
  AgentEnd,
} from "../src/index.ts";

type JsonObj = Record<string, any>;

interface FakeSession {
  id: string;
  title: string;
  cwd: string;
  model: string;
  mode: string;
  effort: string;
  running: boolean;
  queued: boolean;
  messages: number;
  updated_ns: number;
  last_seq: number;
  read_only: boolean;
  pending_rewind_index: number | null;
  vision: boolean;
  history: Array<{ seq: number; event: JsonObj }>;
  resyncAt: number | null;
  slow: boolean;
  nextSeq: number;
}

interface RecordedRequest {
  method: string;
  url: string;
  headers: Record<string, any>;
  body?: any;
}

interface FakeState {
  sessions: Map<string, FakeSession>;
  requests: RecordedRequest[];
  promptBodies: JsonObj[];
}

function delay(ms: number): Promise<void> {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

function splitJsonData(json: string): string[] {
  let inString = false;
  let escaped = false;
  for (let i = 1; i < json.length - 1; i += 1) {
    const ch = json[i];
    if (inString) {
      if (escaped) escaped = false;
      else if (ch === "\\") escaped = true;
      else if (ch === '"') inString = false;
    } else if (ch === '"') {
      inString = true;
    } else if (ch === ",") {
      return [json.slice(0, i + 1), json.slice(i + 1)];
    }
  }
  return [json];
}

async function readBody(req: IncomingMessage): Promise<string> {
  let raw = "";
  req.setEncoding("utf8");
  for await (const chunk of req) raw += chunk;
  return raw;
}

function sendJson(res: ServerResponse, status: number, body: unknown): void {
  const payload = JSON.stringify(body);
  res.writeHead(status, {
    "Content-Type": "application/json",
    "Content-Length": Buffer.byteLength(payload),
  });
  res.end(payload);
}

function sessionMeta(s: FakeSession): JsonObj {
  return {
    id: s.id,
    title: s.title,
    cwd: s.cwd,
    model: s.model,
    mode: s.mode,
    effort: s.effort,
    running: s.running,
    queued: s.queued,
    messages: s.messages,
    updated_ns: s.updated_ns,
    last_seq: s.last_seq,
    read_only: s.read_only,
    pending_rewind_index: s.pending_rewind_index,
    vision: s.vision,
  };
}

async function startFakeServe(token: string | null = "secret-token"): Promise<{
  url: string;
  state: FakeState;
  close: () => Promise<void>;
}> {
  const sessions = new Map<string, FakeSession>();
  const requests: RecordedRequest[] = [];
  const promptBodies: JsonObj[] = [];
  let nextId = 1;

  const server = http.createServer(async (req: IncomingMessage, res: ServerResponse) => {
    res.on("error", () => {});
    const method = req.method ?? "GET";
    const urlObj = new URL(req.url ?? "/", "http://127.0.0.1");
    const pathname = urlObj.pathname;
    const segs = pathname
      .split("/")
      .filter((s) => s.length > 0)
      .map((s) => decodeURIComponent(s));

    let body: any = undefined;
    if (method === "POST" || method === "PUT" || method === "DELETE") {
      const raw = await readBody(req);
      if (raw.length > 0) {
        try {
          body = JSON.parse(raw);
        } catch {
          return sendJson(res, 400, { error: "invalid JSON body" });
        }
      } else if (method === "POST") {
        body = {};
      }
    }
    requests.push({ method, url: req.url ?? "", headers: { ...req.headers }, body });

    if (token && pathname !== "/api/health") {
      const auth = req.headers["authorization"];
      const qtoken = urlObj.searchParams.get("token");
      if (auth !== `Bearer ${token}` && qtoken !== token) {
        return sendJson(res, 401, {
          error: "unauthorized: provide Authorization: Bearer <token>",
        });
      }
    }

    if (pathname === "/api/health" && method === "GET") {
      return sendJson(res, 200, { ok: true, version: "test", sessions: sessions.size });
    }
    if (pathname === "/api/models" && method === "GET") {
      return sendJson(res, 200, {
        current: { provider: "mock", id: "model", ref: "mock/model" },
        models: [{ ref: "mock/model", provider: "mock", id: "model", configured: true }],
      });
    }

    if (segs[0] !== "api" || segs[1] !== "sessions") {
      return sendJson(res, 404, { error: "not found" });
    }

    if (segs.length === 2) {
      if (method === "GET") {
        const q = (urlObj.searchParams.get("q") ?? "").toLowerCase();
        const rows = Array.from(sessions.values()).filter((s) =>
          !q || s.title.toLowerCase().includes(q) || s.id.toLowerCase().includes(q) || s.cwd.toLowerCase().includes(q),
        );
        return sendJson(res, 200, {
          sessions: rows.map(sessionMeta),
        });
      }
      if (method === "POST") {
        const opts: JsonObj = body && typeof body === "object" ? body : {};
        if (opts.cwd === "/forbidden") {
          return sendJson(res, 403, { error: "cwd outside workspace root" });
        }
        if (opts.mode !== undefined && opts.mode !== "auto" && opts.mode !== "yolo") {
          return sendJson(res, 400, { error: "invalid permission mode" });
        }
        const id =
          typeof opts.session_id === "string" && opts.session_id
            ? opts.session_id
            : `sess_${nextId++}`;
        const s: FakeSession = {
          id,
          title: "fake session",
          cwd: typeof opts.cwd === "string" ? opts.cwd : "/workspace",
          model: typeof opts.model === "string" ? opts.model : "mock/model",
          mode: typeof opts.mode === "string" ? opts.mode : "auto",
          effort: typeof opts.effort === "string" ? opts.effort : "high",
          running: false,
          queued: false,
          messages: 0,
          updated_ns: Date.now(),
          last_seq: 0,
          read_only: false,
          pending_rewind_index: null,
          vision: false,
          history: [],
          resyncAt: null,
          slow: false,
          nextSeq: 1,
        };
        sessions.set(s.id, s);
        return sendJson(res, 201, sessionMeta(s));
      }
      return sendJson(res, 405, { error: "method not allowed" });
    }

    const sid = segs[2];
    const s = sessions.get(sid);
    if (!s) return sendJson(res, 404, { error: "session not found" });
    const action = segs[3] ?? "";

    if (action === "") {
      if (method === "GET") {
        return sendJson(res, 200, {
          ...sessionMeta(s),
          messages: Array.from({ length: s.messages }, (_, i) => ({
            role: "user",
            content: `m${i}`,
          })),
        });
      }
      if (method === "DELETE") {
        sessions.delete(sid);
        return sendJson(res, 200, { ok: true });
      }
      return sendJson(res, 405, { error: "method not allowed" });
    }

    if (action === "title") {
      if (method !== "POST") return sendJson(res, 405, { error: "POST required" });
      const title = body && typeof body.title === "string" ? body.title.trim() : "";
      if (!title) return sendJson(res, 400, { error: "title is required" });
      s.title = title;
      return sendJson(res, 200, { ok: true, title });
    }
    if (action === "prompt") {
      if (method !== "POST") return sendJson(res, 405, { error: "POST required" });
      const b: JsonObj = body && typeof body === "object" ? body : {};
      promptBodies.push(b);
      const text = typeof b.text === "string" ? b.text : "";
      const images = Array.isArray(b.images) ? b.images : [];
      if (text.length === 0 && images.length === 0) {
        return sendJson(res, 400, { error: "text is required" });
      }
      if (text === "busy") {
        return sendJson(res, 409, {
          error: "a turn is already running on this session",
        });
      }
      const afterSeq = s.last_seq;
      if (text === "steer-queue") {
        s.queued = true;
        s.messages += 1;
        return sendJson(res, 202, { ok: true, queued: true, id: s.id, after_seq: afterSeq });
      }
      s.queued = false;
      s.slow = text.includes("slow");
      s.resyncAt = text.includes("resync") ? afterSeq : null;
      const push = (event: JsonObj): void => {
        const seq = s.nextSeq++;
        s.history.push({ seq, event });
        s.last_seq = seq;
      };
      if (s.slow) {
        push({ type: "text", text: "slow-start" });
      } else if (text.includes("afterend")) {
        push({ type: "text", text: "before" });
        push({
          type: "agent_end",
          stopReason: "end_turn",
          error: null,
          finalText: "before",
          steps: 1,
          tokensIn: 1,
          tokensOut: 1,
          costUsd: 0,
        });
        push({ type: "text", text: "after" });
      } else {
        push({ type: "thinking", text: "pondering " });
        push({ type: "text", text: "Hello" });
        push({ type: "text", text: ", 🌍" });
        push({
          type: "tool_start",
          toolCallId: "call_1",
          toolName: "write",
          input: { path: "a.txt" },
        });
        push({
          type: "tool_end",
          toolCallId: "call_1",
          toolName: "write",
          content: "ok",
          isError: false,
        });
        push({ type: "status", message: "working" });
        push({
          type: "turn_end",
          stopReason: "tool_calls",
          tokensIn: 10,
          tokensOut: 5,
          cacheRead: 2,
          costUsd: 0.01,
        });
        push({
          type: "agent_end",
          stopReason: "end_turn",
          error: null,
          finalText: "Hello, 🌍",
          steps: 2,
          tokensIn: 25,
          tokensOut: 8,
          costUsd: 0.02,
        });
      }
      s.messages += 2;
      return sendJson(res, 202, { ok: true, id: s.id, after_seq: afterSeq });
    }

    if (action === "export") {
      if (method !== "GET") return sendJson(res, 405, { error: "GET required" });
      const md = "# jig session\n\n## User\n\nhello\n";
      res.writeHead(200, {
        "Content-Type": "text/markdown; charset=utf-8",
        "Content-Length": Buffer.byteLength(md),
      });
      res.end(md);
      return;
    }

    if (action === "events") {
      if (method !== "GET") return sendJson(res, 405, { error: "GET required" });
      let cursor = 0;
      const headerVal = req.headers["last-event-id"];
      if (typeof headerVal === "string" && /^\d+$/.test(headerVal.trim())) {
        cursor = Number.parseInt(headerVal.trim(), 10);
      }
      const qAfter = urlObj.searchParams.get("after");
      if (qAfter !== null && /^\d+$/.test(qAfter.trim())) {
        cursor = Number.parseInt(qAfter.trim(), 10);
      }
      res.writeHead(200, {
        "Content-Type": "text/event-stream",
        "Cache-Control": "no-cache",
        Connection: "keep-alive",
      });
      res.flushHeaders();
      const closeState = { closed: false };
      const markClosed = () => {
        closeState.closed = true;
      };
      req.on("close", markClosed);
      res.on("close", markClosed);
      const writeSlow = async (text: string): Promise<void> => {
        const buf = Buffer.from(text, "utf8");
        const chunkSize = 9;
        for (let i = 0; i < buf.length && !closeState.closed && !res.destroyed; i += chunkSize) {
          try {
            res.write(buf.subarray(i, Math.min(i + chunkSize, buf.length)));
          } catch {
            break;
          }
          await delay(1);
        }
      };

      await writeSlow(": jig event stream\r\n\r\n");
      if (s.resyncAt !== null && cursor <= s.resyncAt) {
        await writeSlow(
          'event: resync\r\ndata: {"type":"resync","lastSeq":999}\r\n\r\n',
        );
      }
      const entries = s.history.filter((e) => e.seq > cursor);
      for (const entry of entries) {
        if (closeState.closed || res.destroyed) break;
        const json = JSON.stringify(entry.event);
        const parts = splitJsonData(json);
        const frame =
          `: keepalive\r\nid: ${entry.seq}\r\n` +
          parts.map((p) => `data: ${p}\r\n`).join("") +
          "\r\n";
        await writeSlow(frame);
      }
      if (closeState.closed || res.destroyed) return;
      if (s.slow) {
        await new Promise<void>((resolve) => {
          let timer: ReturnType<typeof setTimeout> | null = null;
          const done = () => {
            if (timer !== null) clearTimeout(timer);
            req.off("close", done);
            res.off("close", done);
            resolve();
          };
          timer = setTimeout(done, 10000);
          req.on("close", done);
          res.on("close", done);
          if (closeState.closed) done();
        });
      }
      if (!res.destroyed && !res.writableEnded) res.end();
      return;
    }

    if (action === "cancel") {
      return sendJson(res, 200, { ok: true });
    }
    if (action === "mode") {
      const mode = body?.mode;
      if (mode !== "auto" && mode !== "yolo") {
        return sendJson(res, 400, { error: "invalid permission mode" });
      }
      s.mode = mode;
      return sendJson(res, 200, { ok: true, mode: s.mode });
    }
    if (action === "model") {
      if (typeof body?.model !== "string" || body.model.length === 0) {
        return sendJson(res, 400, { error: "model is required" });
      }
      s.model = body.model;
      return sendJson(res, 200, { ok: true, model: s.model });
    }
    if (action === "thinking") {
      const effort = body?.effort;
      if (typeof effort !== "string" || effort.length === 0) {
        return sendJson(res, 400, { error: "effort is required" });
      }
      s.effort = effort;
      return sendJson(res, 200, { ok: true, effort: s.effort });
    }
    if (action === "compact") {
      return sendJson(res, 200, { ok: true, messages: s.messages });
    }
    if (action === "rewind") {
      if (typeof body?.index !== "number") {
        return sendJson(res, 400, { error: "index is required" });
      }
      return sendJson(res, 200, {
        ok: true,
        dry_run: Boolean(body.dry_run),
        target_index: body.index,
        removed: body.index,
        restored: [],
        deleted: [],
        messages: s.messages,
        conflicts: [],
        failures: [],
      });
    }
    if (action === "fork") {
      const forked: FakeSession = {
        ...s,
        id: `sess_${nextId++}`,
        title: `fork of ${s.title}`,
        history: [],
        resyncAt: null,
        slow: false,
        nextSeq: 1,
        last_seq: 0,
        updated_ns: Date.now(),
      };
      sessions.set(forked.id, forked);
      return sendJson(res, 201, sessionMeta(forked));
    }

    return sendJson(res, 404, { error: "unknown session route" });
  });

  await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", () => resolve()));
  const addr = server.address();
  const port = typeof addr === "object" && addr ? addr.port : 0;
  const url = `http://127.0.0.1:${port}`;
  const close = async (): Promise<void> => {
    await new Promise<void>((resolve) => {
      server.close(() => resolve());
      if (typeof server.closeAllConnections === "function") server.closeAllConnections();
    });
  };
  return { url, state: { sessions, requests, promptBodies }, close };
}

test("JigClient remote lifecycle, auth, status errors and session controls", async () => {
  const fake = await startFakeServe("secret-token");
  try {
    const anon = new JigClient(fake.url);
    const health = await anon.health();
    assert.equal(health.ok, true);
    await assert.rejects(
      () => anon.listSessions(),
      (err: any) =>
        err instanceof JigAuthError &&
        err.status === 401 &&
        err.path === "/api/sessions",
    );

    const client = new JigClient(fake.url, { token: "secret-token" });
    const models = await client.models();
    assert.ok(models.current);
    assert.ok(Array.isArray(models.models));
    assert.ok(
      fake.state.requests.some(
        (r) => r.headers.authorization === "Bearer secret-token",
      ),
    );
    await assert.rejects(
      () => client.getSession("missing"),
      (err: any) => err instanceof JigNotFoundError && err.status === 404,
    );
    await assert.rejects(
      () => client.createSession({ cwd: "/forbidden" }),
      (err: any) => err instanceof JigForbiddenError && err.status === 403,
    );
    await assert.rejects(
      () => client.createSession({ mode: "ask" as any }),
      /invalid permission mode/,
    );
    // Raw transport still maps a server-side 400 invalid mode response.
    await assert.rejects(
      () =>
        client.transport.requestJson("POST", "/api/sessions", { mode: "ask" }),
      (err: any) => err instanceof JigHttpError && err.status === 400,
    );

    const session = await client.createSession({
      cwd: "/work",
      mode: "auto",
      effort: "medium",
      systemPrompt: "sys prompt",
      goal: "goal",
      maxTurns: 5,
    });
    assert.ok(session.id.startsWith("sess_"));
    assert.equal(session.info.cwd, "/work");
    assert.equal(session.info.mode, "auto");
    assert.equal(session.info.effort, "medium");
    const createReq = fake.state.requests
      .filter((r) => r.method === "POST" && r.url === "/api/sessions")
      .at(-1);
    assert.ok(createReq);
    assert.deepEqual(createReq.body, {
      cwd: "/work",
      mode: "auto",
      effort: "medium",
      system_prompt: "sys prompt",
      goal: "goal",
      max_turns: 5,
    });

    const listed = await client.listSessions();
    assert.ok(listed.some((s) => s.id === session.id));
    assert.equal(await session.rename("Renamed from TS"), "Renamed from TS");
    assert.equal(session.info.title, "Renamed from TS");
    const searched = await client.listSessions("Renamed");
    assert.ok(searched.some((s) => s.id === session.id && s.title === "Renamed from TS"));
    assert.ok(fake.state.requests.some((r) => r.url.includes("?q=Renamed")));

    await assert.rejects(
      () => session.setMode("ask" as any),
      (err: any) =>
        err instanceof JigHttpError &&
        !(err instanceof JigAuthError) &&
        err.status === 400,
    );
    assert.equal(await session.setMode("yolo"), "yolo");
    assert.equal(session.info.mode, "yolo");
    assert.equal(await session.setMode("auto"), "auto");
    assert.equal(await session.setThinking("low"), "low");
    assert.equal(session.info.effort, "low");
    assert.equal(await session.setModel("deepseek/other"), "deepseek/other");
    assert.equal(session.info.model, "deepseek/other");

    const dry = await session.rewind(0, true);
    assert.equal(dry.ok, true);
    const rewindReqs = fake.state.requests.filter((r) => r.url.endsWith("/rewind"));
    assert.deepEqual(rewindReqs.at(-1)?.body, { index: 0, dry_run: true });
    const wet = await session.rewind(2);
    assert.equal(wet.ok, true);
    assert.deepEqual(
      fake.state.requests.filter((r) => r.url.endsWith("/rewind")).at(-1)?.body,
      { index: 2 },
    );

    const compact = await session.compact();
    assert.equal(compact.ok, true);

    const afterSeq = await session.startPrompt("hello");
    assert.equal(afterSeq, 0);
    const refreshed = await session.refresh();
    assert.equal(refreshed.messages, 2);

    const markdown = await session.export();
    assert.equal(markdown, "# jig session\n\n## User\n\nhello\n");

    const steerRes = await session.steer("steer-queue");
    assert.equal(steerRes.queued, true);
    assert.equal(steerRes.raw.ok, true);
    assert.equal(session.info.queued, true);
    const afterSteer = await session.refresh();
    assert.equal(afterSteer.queued, true);
    const promptReq = fake.state.requests.filter((r) => r.url.endsWith("/prompt")).at(-1);
    assert.deepEqual(promptReq?.body, { text: "steer-queue" });

    const forked = await session.fork();
    assert.notEqual(forked.id, session.id);
    assert.equal(forked.info.messages, afterSteer.messages);
    await forked.delete();
    await assert.rejects(
      () => client.getSession(forked.id),
      (err: any) => err instanceof JigNotFoundError,
    );

    await session.cancel();
    assert.ok(
      fake.state.requests.some(
        (r) => r.method === "POST" && r.url.endsWith(`${session.id}/cancel`),
      ),
    );

    await assert.rejects(
      () => session.startPrompt("busy"),
      (err: any) => err instanceof JigConflictError && err.status === 409,
    );

    await session.delete();
    await assert.rejects(
      () => client.getSession(session.id),
      (err: any) => err instanceof JigNotFoundError,
    );
  } finally {
    await fake.close();
  }
});

test("HttpSession run/stream parse chunked SSE, aggregate events and send images", async () => {
  const fake = await startFakeServe("tok");
  try {
    const client = new JigClient(fake.url, { token: "tok" });
    const session = await client.createSession({ cwd: "/work" });
    const image = new ImageAttachment("image/png", "QUJD");

    const result = await session.run("hello", { images: [image] });
    assert.equal(result.finalText, "Hello, 🌍");
    assert.equal(result.thinking, "pondering ");
    assert.equal(result.stopReason, "end_turn");
    assert.equal(result.error, null);
    assert.equal(result.steps, 2);
    assert.equal(result.tokensIn, 25);
    assert.equal(result.tokensOut, 8);
    assert.equal(result.costUsd, 0.02);
    assert.deepEqual(
      result.events.map((e) => e.type),
      [
        "thinking",
        "text",
        "text",
        "tool_start",
        "tool_end",
        "status",
        "turn_end",
        "agent_end",
      ],
    );
    assert.deepEqual(
      result.events.map((e) => e.seq),
      [1, 2, 3, 4, 5, 6, 7, 8],
    );
    assert.equal((result.events[0] as ThinkingDelta).text, "pondering ");
    assert.equal((result.events[1] as TextDelta).text, "Hello");
    assert.equal((result.events[2] as TextDelta).text, ", 🌍");
    const toolStart = result.events[3] as ToolStart;
    assert.equal(toolStart.toolCallId, "call_1");
    assert.equal(toolStart.toolName, "write");
    assert.deepEqual(toolStart.input, { path: "a.txt" });
    const toolEnd = result.events[4] as ToolEnd;
    assert.equal(toolEnd.toolCallId, "call_1");
    assert.equal(toolEnd.toolName, "write");
    assert.equal(toolEnd.content, "ok");
    assert.equal(toolEnd.isError, false);
    assert.equal((result.events[5] as StatusEvent).message, "working");
    const turnEnd = result.events[6] as TurnEnd;
    assert.equal(turnEnd.stopReason, "tool_calls");
    assert.equal(turnEnd.tokensIn, 10);
    assert.equal(turnEnd.tokensOut, 5);
    assert.equal(turnEnd.cacheRead, 2);
    assert.equal(turnEnd.costUsd, 0.01);
    const agentEnd = result.events[7] as AgentEnd;
    assert.equal(agentEnd.finalText, "Hello, 🌍");
    assert.equal(agentEnd.error, null);

    const promptBody = fake.state.promptBodies.at(-1);
    assert.ok(promptBody);
    assert.equal(promptBody.text, "hello");
    assert.deepEqual(promptBody.images, [
      { media_type: "image/png", data: "QUJD" },
    ]);

    const stopped: string[] = [];
    for await (const ev of session.stream("afterend")) stopped.push(ev.type);
    assert.deepEqual(stopped, ["text", "agent_end"]);

    const rawTypes: string[] = [];
    for await (const ev of session.stream("afterend", { includeRaw: true })) {
      rawTypes.push(ev.type);
    }
    assert.deepEqual(rawTypes, ["text", "agent_end", "text"]);

    // Resync frame handling.
    const resyncSession = await client.createSession({ cwd: "/work" });
    const resyncEvents: AgentEvent[] = [];
    for await (const ev of resyncSession.stream("please resync")) {
      resyncEvents.push(ev);
    }
    assert.equal(resyncEvents[0].type, "resync");
    assert.equal((resyncEvents[0] as ResyncEvent).lastSeq, 999);
    assert.equal((resyncEvents[0] as ResyncEvent).seq, null);
    assert.deepEqual(
      resyncEvents.map((e) => e.type),
      [
        "resync",
        "thinking",
        "text",
        "text",
        "tool_start",
        "tool_end",
        "status",
        "turn_end",
        "agent_end",
      ],
    );

    // Replay via ?after= query.
    const replayAfter: AgentEvent[] = [];
    for await (const ev of client.transport.iterEvents(resyncSession.id, {
      after: 2,
    })) {
      replayAfter.push(ev);
    }
    assert.deepEqual(
      replayAfter.map((e) => e.seq),
      [3, 4, 5, 6, 7, 8],
    );
    const afterReq = fake.state.requests
      .filter((r) => r.url.includes(`/api/sessions/${resyncSession.id}/events`))
      .at(-1);
    assert.ok(afterReq?.url.includes("after=2"));
    assert.equal(afterReq?.headers["last-event-id"], "2");

    // Replay via Last-Event-ID header only.
    const replayHeader: AgentEvent[] = [];
    for await (const ev of client.transport.iterEvents(resyncSession.id, {
      lastEventId: 5,
    })) {
      replayHeader.push(ev);
    }
    assert.deepEqual(
      replayHeader.map((e) => e.seq),
      [6, 7, 8],
    );
    const headerReq = fake.state.requests
      .filter((r) => r.url.includes(`/api/sessions/${resyncSession.id}/events`))
      .at(-1);
    assert.ok(headerReq);
    assert.ok(!headerReq.url.includes("after="));
    assert.equal(headerReq.headers["last-event-id"], "5");

    // Replay through HttpSession.subscribe and stream's explicit after cursor.
    const subscribed: number[] = [];
    for await (const ev of resyncSession.subscribe({ after: 6 })) {
      if (ev.seq !== null) subscribed.push(ev.seq);
    }
    assert.deepEqual(subscribed, [7, 8]);

    await resyncSession.delete();
    await session.delete();
  } finally {
    await fake.close();
  }
});

test("SSE abort signal stops streaming promptly", async () => {
  const fake = await startFakeServe("tok");
  try {
    const client = new JigClient(fake.url, { token: "tok" });
    const session = await client.createSession({ cwd: "/work" });
    const ac = new AbortController();
    const seen: string[] = [];
    const start = Date.now();
    for await (const ev of session.stream("slow prompt", { signal: ac.signal })) {
      seen.push(ev.type);
      if (ev.type === "text") ac.abort();
    }
    assert.deepEqual(seen, ["text"]);
    assert.ok(Date.now() - start < 2000, "abort should end stream promptly");
    await session.delete();
  } finally {
    await fake.close();
  }
});

test("query and runOnce helpers work against a remote baseUrl", async () => {
  const fake = await startFakeServe("tok");
  try {
    const events: string[] = [];
    const textParts: string[] = [];
    for await (const ev of query("hello", {
      baseUrl: fake.url,
      token: "tok",
      sessionOptions: { cwd: "/work" },
    })) {
      events.push(ev.type);
      if (ev.type === "text") textParts.push(ev.text);
    }
    assert.equal(textParts.join(""), "Hello, 🌍");
    assert.equal(events.at(-1), "agent_end");

    const res = await runOnce("hello", {
      baseUrl: fake.url,
      token: "tok",
      sessionOptions: { cwd: "/work" },
    });
    assert.equal(res.finalText, "Hello, 🌍");
    assert.equal(res.stopReason, "end_turn");
    assert.equal(fake.state.sessions.size, 0);
  } finally {
    await fake.close();
  }
});

test("HttpTransport request timeout rejects with a readable JigError", async () => {
  const server = http.createServer(() => {
    // Intentionally never respond.
  });
  await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", () => resolve()));
  const addr = server.address();
  const port = typeof addr === "object" && addr ? addr.port : 0;
  try {
    const transport = new HttpTransport(`http://127.0.0.1:${port}`, { timeout: 60 });
    await assert.rejects(
      () => transport.health(),
      (err: any) => err.name === "JigError" && /timed out/.test(err.message),
    );
  } finally {
    await new Promise<void>((resolve) => {
      server.close(() => resolve());
      if (typeof server.closeAllConnections === "function") server.closeAllConnections();
    });
  }
});
