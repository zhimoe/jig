import test from "node:test";
import assert from "node:assert/strict";
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

import {
  ImageAttachment,
  RunResult,
  buildSpawnArgs,
  parseEvent,
  parseSessionInfo,
  sessionOptionsToPayload,
} from "../src/index.ts";

const TINY_PNG = Buffer.from(
  "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=",
  "base64",
);

test("parseEvent converts wire fields for every event type", () => {
  assert.deepEqual(parseEvent({ type: "text", text: "hi" }, 3), {
    type: "text",
    text: "hi",
    seq: 3,
  });
  assert.deepEqual(parseEvent({ type: "thinking", text: "hmm" }), {
    type: "thinking",
    text: "hmm",
    seq: null,
  });
  assert.deepEqual(
    parseEvent({
      type: "tool_start",
      toolCallId: "call_1",
      toolName: "write",
      input: { path: "a.txt" },
    }, 11),
    {
      type: "tool_start",
      toolCallId: "call_1",
      toolName: "write",
      input: { path: "a.txt" },
      seq: 11,
    },
  );
  assert.deepEqual(
    parseEvent({
      type: "tool_start",
      tool_call_id: "call_2",
      tool_name: "read",
      input: "not-a-dict",
    }),
    {
      type: "tool_start",
      toolCallId: "call_2",
      toolName: "read",
      input: {},
      seq: null,
    },
  );
  assert.deepEqual(
    parseEvent({
      type: "tool_end",
      toolCallId: "call_1",
      toolName: "write",
      content: "failed",
      isError: true,
    }, 12),
    {
      type: "tool_end",
      toolCallId: "call_1",
      toolName: "write",
      content: "failed",
      isError: true,
      seq: 12,
    },
  );
  assert.deepEqual(
    parseEvent({
      type: "tool_end",
      tool_call_id: "call_2",
      tool_name: "read",
      content: "ok",
      is_error: false,
    }),
    {
      type: "tool_end",
      toolCallId: "call_2",
      toolName: "read",
      content: "ok",
      isError: false,
      seq: null,
    },
  );
  assert.deepEqual(
    parseEvent({
      type: "turn_end",
      stopReason: "tool_calls",
      tokensIn: 10,
      tokensOut: 20,
      cacheRead: 3,
      costUsd: 0.25,
    }, 13),
    {
      type: "turn_end",
      stopReason: "tool_calls",
      tokensIn: 10,
      tokensOut: 20,
      cacheRead: 3,
      costUsd: 0.25,
      seq: 13,
    },
  );
  assert.deepEqual(
    parseEvent({
      type: "turn_end",
      stop_reason: "end_turn",
      tokens_in: 1,
      tokens_out: 2,
      cache_read: 0,
      cost_usd: 0.5,
    }),
    {
      type: "turn_end",
      stopReason: "end_turn",
      tokensIn: 1,
      tokensOut: 2,
      cacheRead: 0,
      costUsd: 0.5,
      seq: null,
    },
  );
  assert.deepEqual(
    parseEvent({
      type: "agent_end",
      stopReason: "end_turn",
      error: null,
      finalText: "done",
      steps: 2,
      tokensIn: 100,
      tokensOut: 12,
      costUsd: 0.03,
    }, 14),
    {
      type: "agent_end",
      stopReason: "end_turn",
      error: null,
      finalText: "done",
      steps: 2,
      tokensIn: 100,
      tokensOut: 12,
      costUsd: 0.03,
      seq: 14,
    },
  );
  assert.deepEqual(
    parseEvent({
      type: "agent_end",
      stop_reason: "error",
      error: "boom",
      final_text: "",
      steps: 1,
      tokens_in: 1,
      tokens_out: 0,
      cost_usd: 0,
    }),
    {
      type: "agent_end",
      stopReason: "error",
      error: "boom",
      finalText: "",
      steps: 1,
      tokensIn: 1,
      tokensOut: 0,
      costUsd: 0,
      seq: null,
    },
  );
  assert.deepEqual(parseEvent({ type: "status", message: "working" }, 15), {
    type: "status",
    message: "working",
    seq: 15,
  });
  assert.deepEqual(parseEvent({ type: "resync", lastSeq: 42 }, 16), {
    type: "resync",
    lastSeq: 42,
    seq: 16,
  });
  assert.deepEqual(parseEvent({ type: "resync", last_seq: 43 }), {
    type: "resync",
    lastSeq: 43,
    seq: null,
  });
  const rawPayload = { type: "mystery", detail: 7 };
  assert.deepEqual(parseEvent(rawPayload), {
    type: "raw",
    raw: rawPayload,
    seq: null,
  });
});

test("RunResult.fromEvents aggregates text, thinking and agent_end fields", () => {
  const events = [
    parseEvent({ type: "thinking", text: "think " }),
    parseEvent({ type: "text", text: "Hel" }),
    parseEvent({ type: "text", text: "lo" }),
    parseEvent({
      type: "agent_end",
      stopReason: "end_turn",
      error: null,
      finalText: "",
      steps: 2,
      tokensIn: 11,
      tokensOut: 4,
      costUsd: 0.02,
    }),
  ];
  const result = RunResult.fromEvents(events);
  assert.equal(result.finalText, "Hello");
  assert.equal(result.thinking, "think ");
  assert.equal(result.stopReason, "end_turn");
  assert.equal(result.error, null);
  assert.equal(result.steps, 2);
  assert.equal(result.tokensIn, 11);
  assert.equal(result.tokensOut, 4);
  assert.equal(result.costUsd, 0.02);
  assert.equal(result.events.length, 4);
});

test("parseSessionInfo accepts snake_case metadata and message arrays", () => {
  const info = parseSessionInfo({
    id: "sess_1",
    title: "hello",
    cwd: "/tmp/work",
    model: "mock/model",
    mode: "yolo",
    effort: "low",
    running: true,
    messages: [{ role: "user" }, { role: "assistant" }],
    updated_ns: 1234,
    last_seq: 9,
    read_only: true,
    pending_rewind_index: 4,
    vision: true,
  });
  assert.equal(info.id, "sess_1");
  assert.equal(info.mode, "yolo");
  assert.equal(info.effort, "low");
  assert.equal(info.running, true);
  assert.equal(info.messages, 2);
  assert.deepEqual(info.rawMessages?.length, 2);
  assert.equal(info.updatedNs, 1234);
  assert.equal(info.lastSeq, 9);
  assert.equal(info.readOnly, true);
  assert.equal(info.pendingRewindIndex, 4);
  assert.equal(info.vision, true);

  const minimal = parseSessionInfo({ id: "s2", messages: 5 });
  assert.equal(minimal.mode, "auto");
  assert.equal(minimal.effort, "high");
  assert.equal(minimal.messages, 5);
  assert.equal(minimal.rawMessages, null);
  assert.equal(minimal.pendingRewindIndex, null);
});

test("ImageAttachment.fromFile sniffs formats and base64-encodes", () => {
  const dir = mkdtempSync(join(tmpdir(), "jig-ts-types-"));
  try {
    const pngPath = join(dir, "dot.png");
    writeFileSync(pngPath, TINY_PNG);
    const png = ImageAttachment.fromFile(pngPath);
    assert.equal(png.mediaType, "image/png");
    assert.equal(png.data, TINY_PNG.toString("base64"));
    assert.deepEqual(png.toJSON(), {
      media_type: "image/png",
      data: TINY_PNG.toString("base64"),
    });

    const cases: Array<[string, Buffer, string]> = [
      ["a.jpg", Buffer.from([0xff, 0xd8, 0xff, 0xe0, 0x00, 0x10]), "image/jpeg"],
      ["a.gif", Buffer.from("GIF89a\x01\x00\x01\x00", "binary"), "image/gif"],
      ["a.webp", Buffer.from("RIFF\x24\x00\x00\x00WEBPVP8 ", "binary"), "image/webp"],
    ];
    for (const [name, bytes, expected] of cases) {
      const p = join(dir, name);
      writeFileSync(p, bytes);
      assert.equal(ImageAttachment.fromFile(p).mediaType, expected);
    }

    const badPath = join(dir, "notes.txt");
    writeFileSync(badPath, "not an image");
    assert.throws(() => ImageAttachment.fromFile(badPath), /unsupported image format/);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("sessionOptionsToPayload maps camelCase to wire snake_case", () => {
  assert.deepEqual(
    sessionOptionsToPayload({
      cwd: "/work",
      sessionId: "sess_9",
      model: "deepseek/mock-model",
      mode: "yolo",
      effort: "medium",
      systemPrompt: "be brief",
      goal: "finish",
      maxTurns: 4,
    }),
    {
      cwd: "/work",
      session_id: "sess_9",
      model: "deepseek/mock-model",
      mode: "yolo",
      effort: "medium",
      system_prompt: "be brief",
      goal: "finish",
      max_turns: 4,
    },
  );
  assert.deepEqual(sessionOptionsToPayload({}), {});
  assert.deepEqual(sessionOptionsToPayload({ mode: "auto", maxTurns: 0 }), {
    mode: "auto",
    max_turns: 0,
  });
  assert.throws(
    () => sessionOptionsToPayload({ mode: "ask" as any }),
    /invalid permission mode/,
  );
  assert.throws(
    () => sessionOptionsToPayload({ mode: "plan" as any }),
    /invalid permission mode/,
  );
});

test("buildSpawnArgs builds the rpc argv and validates permissions", () => {
  assert.deepEqual(buildSpawnArgs({}), ["jig", "--mode", "rpc"]);

  const argv = buildSpawnArgs({
    binary: "/bin/jig",
    cwd: "/work",
    agentDir: "/agent",
    provider: "deepseek",
    model: "mock-model",
    baseUrl: "http://127.0.0.1:1234/v1",
    apiKey: "test-key",
    thinking: "low",
    permission: "auto",
    sandbox: "workspace",
    sandboxNet: "off",
    noSession: true,
    noMcp: true,
    noSkills: true,
    noContextFiles: true,
    subagents: true,
    webTools: true,
    browserTools: true,
    codemode: true,
    maxTurns: 7,
    maxCost: 0.25,
    goal: "ship it",
    extraArgs: ["--verbose", "x"],
    env: { NO_COLOR: "1" },
  });
  assert.deepEqual(argv, [
    "/bin/jig",
    "--mode",
    "rpc",
    "--agent-dir",
    "/agent",
    "--provider",
    "deepseek",
    "-m",
    "mock-model",
    "--base-url",
    "http://127.0.0.1:1234/v1",
    "--api-key",
    "test-key",
    "--thinking",
    "low",
    "--permission",
    "auto",
    "--sandbox",
    "workspace",
    "--sandbox-net",
    "off",
    "--no-session",
    "--no-mcp",
    "--no-skills",
    "--no-context-files",
    "--subagents",
    "--web-tools",
    "--browser-tools",
    "--codemode",
    "--max-turns",
    "7",
    "--max-cost",
    "0.25",
    "--goal",
    "ship it",
    "--verbose",
    "x",
  ]);

  const yolo = buildSpawnArgs({ binary: "jig", yolo: true, permission: "auto" });
  assert.ok(yolo.includes("--yolo"));
  assert.ok(!yolo.includes("--permission"));

  const yoloPermission = buildSpawnArgs({ binary: "jig", permission: "yolo" });
  assert.ok(yoloPermission.includes("--permission"));
  assert.equal(yoloPermission[yoloPermission.indexOf("--permission") + 1], "yolo");

  for (const bad of ["ask", "plan", "nonsense", ""]) {
    assert.throws(
      () => buildSpawnArgs({ binary: "jig", permission: bad as any }),
      /invalid permission mode/,
    );
  }
});
