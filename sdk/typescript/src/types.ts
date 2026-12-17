/** Typed data models and unified event parsing for jig HTTP/SSE and RPC transports. */

import { Buffer } from "node:buffer";
import { readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";

import { JigError } from "./errors.ts";

export const MAX_IMAGE_BYTES = 5 * 1024 * 1024;
export const MAX_IMAGES_PER_PROMPT = 4;
export const ALLOWED_IMAGE_MIMES = ["image/png", "image/jpeg", "image/gif", "image/webp"] as const;

export function sniffImageMime(raw: Uint8Array): string | null {
  if (
    raw.length >= 8 &&
    raw[0] === 0x89 &&
    raw[1] === 0x50 &&
    raw[2] === 0x4e &&
    raw[3] === 0x47 &&
    raw[4] === 0x0d &&
    raw[5] === 0x0a &&
    raw[6] === 0x1a &&
    raw[7] === 0x0a
  ) {
    return "image/png";
  }
  if (raw.length >= 3 && raw[0] === 0xff && raw[1] === 0xd8 && raw[2] === 0xff) {
    return "image/jpeg";
  }
  if (
    raw.length >= 6 &&
    raw[0] === 0x47 &&
    raw[1] === 0x49 &&
    raw[2] === 0x46 &&
    raw[3] === 0x38 &&
    (raw[4] === 0x37 || raw[4] === 0x39) &&
    raw[5] === 0x61
  ) {
    return "image/gif";
  }
  if (
    raw.length >= 12 &&
    raw[0] === 0x52 &&
    raw[1] === 0x49 &&
    raw[2] === 0x46 &&
    raw[3] === 0x46 &&
    raw[8] === 0x57 &&
    raw[9] === 0x45 &&
    raw[10] === 0x42 &&
    raw[11] === 0x50
  ) {
    return "image/webp";
  }
  return null;
}

/** Validated base64 image attachment for multimodal prompts (PNG/JPEG/GIF/WebP, max 5 MiB). */
export class ImageAttachment {
  mediaType: string;
  data: string;

  constructor(mediaType: string, data: string) {
    this.mediaType = mediaType;
    this.data = data;
  }

  static fromFile(path: string | URL): ImageAttachment {
    const filePath = typeof path === "string" ? path : fileURLToPath(path);
    const raw = readFileSync(filePath);
    if (raw.length > MAX_IMAGE_BYTES) {
      throw new JigError(`image exceeds ${MAX_IMAGE_BYTES} byte limit: ${filePath}`);
    }
    const mime = sniffImageMime(raw);
    if (mime === null) {
      throw new JigError(`unsupported image format (expected PNG/JPEG/GIF/WebP): ${filePath}`);
    }
    return new ImageAttachment(mime, Buffer.from(raw).toString("base64"));
  }

  toJSON(): { media_type: string; data: string } {
    return { media_type: this.mediaType, data: this.data };
  }
}

export type PermissionMode = "auto" | "yolo";
export type ThinkingEffort = "off" | "low" | "medium" | "high" | (string & {});

export function isPermissionMode(value: unknown): value is PermissionMode {
  return value === "auto" || value === "yolo";
}

function assertPermissionMode(value: unknown, context: string): PermissionMode {
  if (!isPermissionMode(value)) {
    throw new JigError(
      `${context}: invalid permission mode ${JSON.stringify(value)} (allowed: "auto", "yolo")`,
    );
  }
  return value;
}

/** Options passed when creating or opening a session on a remote `jig serve`. */
export interface SessionOptions {
  cwd?: string;
  sessionId?: string;
  model?: string;
  mode?: PermissionMode;
  effort?: ThinkingEffort;
  systemPrompt?: string;
  goal?: string;
  maxTurns?: number;
  maxCost?: number;
}

export function sessionOptionsToPayload(options: SessionOptions): Record<string, unknown> {
  const body: Record<string, unknown> = {};
  if (options.cwd !== undefined && options.cwd !== null) body.cwd = options.cwd;
  if (options.sessionId !== undefined && options.sessionId !== null) {
    body.session_id = options.sessionId;
  }
  if (options.model !== undefined && options.model !== null) body.model = options.model;
  if (options.mode !== undefined && options.mode !== null) {
    body.mode = assertPermissionMode(options.mode, "sessionOptionsToPayload");
  }
  if (options.effort !== undefined && options.effort !== null) body.effort = options.effort;
  if (options.systemPrompt !== undefined && options.systemPrompt !== null) {
    body.system_prompt = options.systemPrompt;
  }
  if (options.goal !== undefined && options.goal !== null) body.goal = options.goal;
  if (options.maxTurns !== undefined && options.maxTurns !== null) {
    body.max_turns = options.maxTurns;
  }
  if (options.maxCost !== undefined && options.maxCost !== null) {
    body.max_cost = options.maxCost;
  }
  return body;
}

/** Options for launching a local/container `jig --mode rpc` subprocess. */
export interface SpawnOptions {
  binary?: string;
  cwd?: string;
  agentDir?: string;
  provider?: string;
  model?: string;
  baseUrl?: string;
  apiKey?: string;
  thinking?: ThinkingEffort;
  permission?: PermissionMode;
  yolo?: boolean;
  sandbox?: string;
  sandboxNet?: "on" | "off" | "auto";
  noSession?: boolean;
  noMcp?: boolean;
  noSkills?: boolean;
  noContextFiles?: boolean;
  subagents?: boolean;
  webTools?: boolean;
  browserTools?: boolean;
  codemode?: boolean;
  maxTurns?: number;
  maxCost?: number;
  goal?: string;
  extraArgs?: string[];
  env?: Record<string, string>;
}

export function buildSpawnArgs(options: SpawnOptions = {}): string[] {
  const argv: string[] = [options.binary ?? "jig", "--mode", "rpc"];
  if (options.agentDir) argv.push("--agent-dir", options.agentDir);
  if (options.provider) argv.push("--provider", options.provider);
  if (options.model) argv.push("-m", options.model);
  if (options.baseUrl) argv.push("--base-url", options.baseUrl);
  if (options.apiKey) argv.push("--api-key", options.apiKey);
  if (options.thinking) argv.push("--thinking", options.thinking);
  let permission: PermissionMode | undefined;
  if (options.permission !== undefined && options.permission !== null) {
    permission = assertPermissionMode(options.permission, "buildSpawnArgs");
  }
  if (options.yolo) {
    argv.push("--yolo");
  } else if (permission) {
    argv.push("--permission", permission);
  }
  if (options.sandbox) argv.push("--sandbox", options.sandbox);
  if (options.sandboxNet) argv.push("--sandbox-net", options.sandboxNet);
  if (options.noSession) argv.push("--no-session");
  if (options.noMcp) argv.push("--no-mcp");
  if (options.noSkills) argv.push("--no-skills");
  if (options.noContextFiles) argv.push("--no-context-files");
  if (options.subagents) argv.push("--subagents");
  if (options.webTools) argv.push("--web-tools");
  if (options.browserTools) argv.push("--browser-tools");
  if (options.codemode) argv.push("--codemode");
  if (options.maxTurns !== undefined && options.maxTurns !== null) {
    argv.push("--max-turns", String(options.maxTurns));
  }
  if (options.maxCost !== undefined && options.maxCost !== null) {
    argv.push("--max-cost", String(options.maxCost));
  }
  if (options.goal) argv.push("--goal", options.goal);
  if (options.extraArgs && options.extraArgs.length > 0) argv.push(...options.extraArgs);
  return argv;
}

/** Raw acknowledgement returned when submitting a prompt (may queue a follow-up). */
export interface PromptSubmitResult {
  afterSeq: number;
  queued: boolean;
  raw: Record<string, any>;
}

/** Metadata for a live or persisted session on `jig serve`. */
export interface SessionInfo {
  id: string;
  title: string;
  cwd: string;
  model: string;
  mode: string;
  effort: string;
  running: boolean;
  queued: boolean;
  messages: number;
  updatedNs: number;
  lastSeq: number;
  readOnly: boolean;
  pendingRewindIndex: number | null;
  vision: boolean;
  snippet?: string;
  rawMessages: Array<Record<string, unknown>> | null;
}

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

function pick(d: Record<string, unknown>, camel: string, snake: string): unknown {
  const v = d[camel];
  if (v !== undefined && v !== null) return v;
  const s = d[snake];
  return s !== undefined && s !== null ? s : undefined;
}

function strField(d: Record<string, unknown>, camel: string, snake: string, fallback = ""): string {
  const v = pick(d, camel, snake);
  return v === undefined ? fallback : String(v);
}

function intField(d: Record<string, unknown>, camel: string, snake: string, fallback = 0): number {
  const v = pick(d, camel, snake);
  if (v === undefined) return fallback;
  const n = typeof v === "number" ? v : Number(v);
  if (!Number.isFinite(n)) return fallback;
  return Math.trunc(n);
}

function numField(d: Record<string, unknown>, camel: string, snake: string, fallback = 0): number {
  const v = pick(d, camel, snake);
  if (v === undefined) return fallback;
  const n = typeof v === "number" ? v : Number(v);
  return Number.isFinite(n) ? n : fallback;
}

function boolField(d: Record<string, unknown>, camel: string, snake: string): boolean {
  const v = pick(d, camel, snake);
  return Boolean(v);
}

export function parseSessionInfo(d: Record<string, unknown>): SessionInfo {
  const rawMsgs = d.messages;
  let messageCount = 0;
  let rawMessages: Array<Record<string, unknown>> | null = null;
  if (Array.isArray(rawMsgs)) {
    messageCount = rawMsgs.length;
    rawMessages = rawMsgs as Array<Record<string, unknown>>;
  } else {
    messageCount = intField(d, "messages", "messages", 0);
  }
  const priRaw = pick(d, "pendingRewindIndex", "pending_rewind_index");
  const pendingRewindIndex =
    typeof priRaw === "number" && Number.isInteger(priRaw) ? priRaw : null;
  return {
    id: strField(d, "id", "id"),
    title: strField(d, "title", "title"),
    cwd: strField(d, "cwd", "cwd"),
    model: strField(d, "model", "model"),
    mode: strField(d, "mode", "mode", "auto"),
    effort: strField(d, "effort", "effort", "high"),
    running: boolField(d, "running", "running"),
    queued: boolField(d, "queued", "queued"),
    messages: messageCount,
    updatedNs: intField(d, "updatedNs", "updated_ns"),
    lastSeq: intField(d, "lastSeq", "last_seq"),
    readOnly: boolField(d, "readOnly", "read_only"),
    pendingRewindIndex,
    vision: boolField(d, "vision", "vision"),
    snippet: strField(d, "snippet", "snippet"),
    rawMessages,
  };
}

export interface TextDelta {
  type: "text";
  text: string;
  seq: number | null;
}

export interface ThinkingDelta {
  type: "thinking";
  text: string;
  seq: number | null;
}

export interface ToolStart {
  type: "tool_start";
  toolCallId: string;
  toolName: string;
  input: Record<string, unknown>;
  seq: number | null;
}

export interface ToolEnd {
  type: "tool_end";
  toolCallId: string;
  toolName: string;
  content: string;
  isError: boolean;
  seq: number | null;
}

export interface TurnEnd {
  type: "turn_end";
  stopReason: string;
  tokensIn: number;
  tokensOut: number;
  cacheRead: number;
  costUsd: number;
  seq: number | null;
}

export interface AgentEnd {
  type: "agent_end";
  stopReason: string;
  error: string | null;
  finalText: string;
  steps: number;
  tokensIn: number;
  tokensOut: number;
  costUsd: number;
  seq: number | null;
}

export interface StatusEvent {
  type: "status";
  message: string;
  seq: number | null;
}

export interface ResyncEvent {
  type: "resync";
  lastSeq: number;
  seq: number | null;
}

export interface RawEvent {
  type: "raw";
  raw: Record<string, unknown>;
  seq: number | null;
}

export type AgentEvent =
  | TextDelta
  | ThinkingDelta
  | ToolStart
  | ToolEnd
  | TurnEnd
  | AgentEnd
  | StatusEvent
  | ResyncEvent
  | RawEvent;

/** Converts a raw JSON event payload from SSE or RPC into a typed event. */
export function parseEvent(data: unknown, seq: number | null = null): AgentEvent {
  const d: Record<string, unknown> = isRecord(data) ? data : {};
  const t = typeof d.type === "string" ? d.type : "";
  if (t === "text") {
    return { type: "text", text: strField(d, "text", "text"), seq };
  }
  if (t === "thinking") {
    return { type: "thinking", text: strField(d, "text", "text"), seq };
  }
  if (t === "tool_start") {
    const inp = d.input;
    return {
      type: "tool_start",
      toolCallId: strField(d, "toolCallId", "tool_call_id"),
      toolName: strField(d, "toolName", "tool_name"),
      input: isRecord(inp) ? inp : {},
      seq,
    };
  }
  if (t === "tool_end") {
    return {
      type: "tool_end",
      toolCallId: strField(d, "toolCallId", "tool_call_id"),
      toolName: strField(d, "toolName", "tool_name"),
      content: strField(d, "content", "content"),
      isError: boolField(d, "isError", "is_error"),
      seq,
    };
  }
  if (t === "turn_end") {
    return {
      type: "turn_end",
      stopReason: strField(d, "stopReason", "stop_reason"),
      tokensIn: intField(d, "tokensIn", "tokens_in"),
      tokensOut: intField(d, "tokensOut", "tokens_out"),
      cacheRead: intField(d, "cacheRead", "cache_read"),
      costUsd: numField(d, "costUsd", "cost_usd"),
      seq,
    };
  }
  if (t === "agent_end") {
    const rawErr = d.error;
    return {
      type: "agent_end",
      stopReason: strField(d, "stopReason", "stop_reason"),
      error: rawErr ? String(rawErr) : null,
      finalText: strField(d, "finalText", "final_text"),
      steps: intField(d, "steps", "steps"),
      tokensIn: intField(d, "tokensIn", "tokens_in"),
      tokensOut: intField(d, "tokensOut", "tokens_out"),
      costUsd: numField(d, "costUsd", "cost_usd"),
      seq,
    };
  }
  if (t === "status") {
    return { type: "status", message: strField(d, "message", "message"), seq };
  }
  if (t === "resync") {
    return { type: "resync", lastSeq: intField(d, "lastSeq", "last_seq"), seq };
  }
  return { type: "raw", raw: d, seq };
}

/** Aggregated outcome of a completed agent turn. */
export class RunResult {
  finalText = "";
  thinking = "";
  stopReason = "";
  error: string | null = null;
  steps = 0;
  tokensIn = 0;
  tokensOut = 0;
  costUsd = 0;
  events: AgentEvent[] = [];

  static fromEvents(events: AgentEvent[]): RunResult {
    const res = new RunResult();
    res.events = [...events];
    const textParts: string[] = [];
    const thinkParts: string[] = [];
    for (const ev of events) {
      if (ev.type === "text") {
        textParts.push(ev.text);
      } else if (ev.type === "thinking") {
        thinkParts.push(ev.text);
      } else if (ev.type === "agent_end") {
        res.finalText = ev.finalText || textParts.join("");
        res.thinking = thinkParts.join("");
        res.stopReason = ev.stopReason;
        res.error = ev.error;
        res.steps = ev.steps;
        res.tokensIn = ev.tokensIn;
        res.tokensOut = ev.tokensOut;
        res.costUsd = ev.costUsd;
      }
    }
    if (!res.finalText && textParts.length > 0) res.finalText = textParts.join("");
    if (!res.thinking && thinkParts.length > 0) res.thinking = thinkParts.join("");
    return res;
  }
}
