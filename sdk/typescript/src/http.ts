/** HTTP + SSE transport for connecting to a remote `jig serve` daemon. */

import {
  JigAuthError,
  JigConflictError,
  JigError,
  JigForbiddenError,
  JigHttpError,
  JigNotFoundError,
} from "./errors.ts";
import {
  ImageAttachment,
  RunResult,
  parseEvent,
  parseSessionInfo,
  sessionOptionsToPayload,
} from "./types.ts";
import type {
  AgentEvent,
  PermissionMode,
  PromptSubmitResult,
  ResyncEvent,
  SessionInfo,
  SessionOptions,
  ThinkingEffort,
} from "./types.ts";

export interface HttpTransportOptions {
  token?: string;
  timeout?: number;
  streamTimeout?: number;
  headers?: Record<string, string>;
}

export interface IterEventsOptions {
  after?: number;
  lastEventId?: number;
  signal?: AbortSignal;
  stopOnAgentEnd?: boolean;
}

export interface StreamOptions {
  images?: ImageAttachment[];
  after?: number;
  signal?: AbortSignal;
  includeRaw?: boolean;
  stopOnAgentEnd?: boolean;
}

export interface SubscribeOptions {
  after?: number;
  lastEventId?: number;
  signal?: AbortSignal;
  includeRaw?: boolean;
  stopOnAgentEnd?: boolean;
}

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

function errorMessage(err: unknown): string {
  if (err instanceof Error) return err.message;
  return String(err);
}

function isAbortError(err: unknown): boolean {
  return isRecord(err) && err.name === "AbortError";
}

function extractErrorMessage(rawBody: string, status: number, statusText?: string): string {
  const trimmed = rawBody.trim();
  if (!trimmed) {
    if (statusText) return statusText;
    return `HTTP ${status}`;
  }
  try {
    const parsed: unknown = JSON.parse(trimmed);
    if (isRecord(parsed)) {
      if ("error" in parsed) {
        const errVal = parsed.error;
        if (typeof errVal === "string") return errVal;
        if (isRecord(errVal) && typeof errVal.message === "string") return errVal.message;
        if (errVal !== undefined && errVal !== null) {
          try {
            return JSON.stringify(errVal);
          } catch {
            return String(errVal);
          }
        }
      }
      if (typeof parsed.message === "string") return parsed.message;
    }
  } catch {
    // fall through to raw body
  }
  return trimmed;
}

function throwForStatus(status: number, rawBody: string, path: string, statusText?: string): never {
  const msg = extractErrorMessage(rawBody, status, statusText);
  if (status === 401) throw new JigAuthError(msg, path);
  if (status === 403) throw new JigForbiddenError(msg, path);
  if (status === 404) throw new JigNotFoundError(msg, path);
  if (status === 409) throw new JigConflictError(msg, path);
  throw new JigHttpError(status, msg, path);
}

interface SseFrame {
  event: string;
  data: string;
  id: number | null;
}

/** Incremental SSE frame parser handling chunk boundaries, CRLF/LF, comments and multi-line data. */
class SseParser {
  _buffer = "";
  _dataLines: string[] = [];
  _eventName = "";
  _frameId: number | null = null;

  feed(chunk: string): SseFrame[] {
    const frames: SseFrame[] = [];
    if (!chunk) return frames;
    this._buffer += chunk;
    const buf = this._buffer;
    let start = 0;
    let i = 0;
    while (i < buf.length) {
      const code = buf.charCodeAt(i);
      if (code === 10) {
        const line = buf.slice(start, i);
        this._processLine(line, frames);
        i += 1;
        start = i;
      } else if (code === 13) {
        if (i + 1 >= buf.length) break; // may be split CRLF; wait for next chunk
        const line = buf.slice(start, i);
        if (buf.charCodeAt(i + 1) === 10) i += 2;
        else i += 1;
        this._processLine(line, frames);
        start = i;
      } else {
        i += 1;
      }
    }
    this._buffer = buf.slice(start);
    return frames;
  }

  end(): SseFrame[] {
    const frames: SseFrame[] = [];
    if (this._buffer.length > 0) {
      let line = this._buffer;
      this._buffer = "";
      if (line.endsWith("\r")) line = line.slice(0, -1);
      this._processLine(line, frames);
    }
    if (this._dataLines.length > 0) this._dispatch(frames);
    return frames;
  }

  _processLine(line: string, frames: SseFrame[]): void {
    if (line === "") {
      this._dispatch(frames);
      return;
    }
    if (line.charCodeAt(0) === 58) return; // comment (": ...")
    const colon = line.indexOf(":");
    let field: string;
    let value: string;
    if (colon === -1) {
      field = line;
      value = "";
    } else {
      field = line.slice(0, colon);
      value = line.slice(colon + 1);
      if (value.startsWith(" ")) value = value.slice(1);
    }
    if (field === "id") {
      const trimmed = value.trim();
      if (/^\d+$/.test(trimmed)) this._frameId = Number.parseInt(trimmed, 10);
      else this._frameId = null;
    } else if (field === "event") {
      this._eventName = value.trim();
    } else if (field === "data") {
      this._dataLines.push(value);
    }
  }

  _dispatch(frames: SseFrame[]): void {
    const dataLines = this._dataLines;
    const eventName = this._eventName;
    const id = this._frameId;
    this._dataLines = [];
    this._eventName = "";
    this._frameId = null;
    if (dataLines.length === 0) return;
    frames.push({ event: eventName, data: dataLines.join("\n"), id });
  }
}

function frameToEvent(frame: SseFrame): AgentEvent | null {
  let parsed: unknown;
  try {
    parsed = JSON.parse(frame.data);
  } catch {
    if (frame.event === "resync") {
      const ev: ResyncEvent = { type: "resync", lastSeq: 0, seq: frame.id };
      return ev;
    }
    return null;
  }
  if (frame.event === "resync") {
    const d = isRecord(parsed) ? parsed : {};
    return parseEvent({ ...d, type: "resync" }, frame.id);
  }
  if (!isRecord(parsed)) return null;
  return parseEvent(parsed, frame.id);
}

export class HttpTransport {
  baseUrl: string;
  timeout: number;
  streamTimeout: number;
  token: string | undefined;
  defaultHeaders: Record<string, string>;
  _prefix: string;

  constructor(baseUrl: string, options: HttpTransportOptions = {}) {
    let parsed: URL;
    try {
      parsed = new URL(baseUrl);
    } catch {
      throw new JigError(`invalid baseUrl: ${JSON.stringify(baseUrl)}`);
    }
    if ((parsed.protocol !== "http:" && parsed.protocol !== "https:") || !parsed.hostname) {
      throw new JigError(`invalid baseUrl: ${JSON.stringify(baseUrl)}`);
    }
    this.baseUrl = baseUrl.replace(/\/+$/, "");
    this._prefix = parsed.pathname.replace(/\/+$/, "");
    if (this._prefix === "/") this._prefix = "";
    this.token = options.token;
    this.timeout = options.timeout ?? 30_000;
    this.streamTimeout = options.streamTimeout ?? 300_000;
    this.defaultHeaders = { ...(options.headers ?? {}) };
  }

  _headers(extra?: Record<string, string>): Record<string, string> {
    const h: Record<string, string> = { Accept: "application/json", ...this.defaultHeaders };
    if (this.token) h.Authorization = `Bearer ${this.token}`;
    if (extra) Object.assign(h, extra);
    return h;
  }

  async requestJson(
    method: string,
    path: string,
    body?: unknown,
  ): Promise<Record<string, any>> {
    const headers = this._headers();
    let payload: string | undefined;
    if (body !== undefined) {
      payload = JSON.stringify(body);
      headers["Content-Type"] = "application/json";
    }
    const controller = new AbortController();
    let timedOut = false;
    let timer: ReturnType<typeof setTimeout> | null = null;
    if (this.timeout > 0 && Number.isFinite(this.timeout)) {
      timer = setTimeout(() => {
        timedOut = true;
        controller.abort();
      }, this.timeout);
    }
    try {
      const resp = await fetch(`${this.baseUrl}${path}`, {
        method,
        headers,
        body: payload,
        signal: controller.signal,
      });
      const raw = await resp.text();
      if (resp.status >= 400) {
        throwForStatus(resp.status, raw, path, resp.statusText);
      }
      if (!raw) return {};
      let data: unknown;
      try {
        data = JSON.parse(raw);
      } catch (err) {
        throw new JigError(`HTTP ${method} ${path}: invalid JSON response: ${errorMessage(err)}`);
      }
      if (isRecord(data)) return data;
      return { data };
    } catch (err) {
      if (err instanceof JigError) throw err;
      if (timedOut) {
        throw new JigError(`HTTP ${method} ${path} timed out after ${this.timeout}ms`);
      }
      if (isAbortError(err)) {
        throw new JigError(`HTTP ${method} ${path} aborted`);
      }
      throw new JigError(`HTTP ${method} ${path} failed: ${errorMessage(err)}`);
    } finally {
      if (timer !== null) clearTimeout(timer);
    }
  }

  health(): Promise<Record<string, any>> {
    return this.requestJson("GET", "/api/health");
  }

  models(): Promise<Record<string, any>> {
    return this.requestJson("GET", "/api/models");
  }

  async listSessions(query?: string): Promise<SessionInfo[]> {
    const suffix = query ? `?q=${encodeURIComponent(query)}` : "";
    const res = await this.requestJson("GET", `/api/sessions${suffix}`);
    const raw = res.sessions;
    if (!Array.isArray(raw)) return [];
    return raw.map((s) => parseSessionInfo(isRecord(s) ? s : {}));
  }

  async createSession(options?: SessionOptions): Promise<SessionInfo> {
    const payload = options ? sessionOptionsToPayload(options) : {};
    const res = await this.requestJson("POST", "/api/sessions", payload);
    return parseSessionInfo(res);
  }

  async getSession(sessionId: string): Promise<SessionInfo> {
    const res = await this.requestJson(
      "GET",
      `/api/sessions/${encodeURIComponent(sessionId)}`,
    );
    return parseSessionInfo(res);
  }

  async deleteSession(sessionId: string): Promise<void> {
    await this.requestJson("DELETE", `/api/sessions/${encodeURIComponent(sessionId)}`);
  }

  async renameSession(sessionId: string, title: string): Promise<string> {
    const res = await this.requestJson(
      "POST",
      `/api/sessions/${encodeURIComponent(sessionId)}/title`,
      { title },
    );
    return typeof res.title === "string" ? res.title : title;
  }

  async exportMarkdown(sessionId: string): Promise<string> {
    const path = `/api/sessions/${encodeURIComponent(sessionId)}/export`;
    const controller = new AbortController();
    let timedOut = false;
    let timer: ReturnType<typeof setTimeout> | null = null;
    if (this.timeout > 0 && Number.isFinite(this.timeout)) {
      timer = setTimeout(() => {
        timedOut = true;
        controller.abort();
      }, this.timeout);
    }
    try {
      const resp = await fetch(`${this.baseUrl}${path}`, {
        method: "GET",
        headers: this._headers({ Accept: "text/markdown" }),
        signal: controller.signal,
      });
      const raw = await resp.text();
      if (resp.status >= 400) {
        throwForStatus(resp.status, raw, path, resp.statusText);
      }
      return raw;
    } catch (err) {
      if (err instanceof JigError) throw err;
      if (timedOut) throw new JigError(`HTTP GET ${path} timed out after ${this.timeout}ms`);
      throw new JigError(`HTTP GET ${path} failed: ${errorMessage(err)}`);
    } finally {
      if (timer !== null) clearTimeout(timer);
    }
  }

  async submitPrompt(
    sessionId: string,
    text: string,
    images: ImageAttachment[] = [],
  ): Promise<PromptSubmitResult> {
    const body: Record<string, unknown> = { text };
    if (images && images.length > 0) {
      body.images = images.map((im) =>
        im && typeof im.toJSON === "function" ? im.toJSON() : { media_type: im.mediaType, data: im.data },
      );
    }
    const res = await this.requestJson(
      "POST",
      `/api/sessions/${encodeURIComponent(sessionId)}/prompt`,
      body,
    );
    return {
      afterSeq: Number(res.after_seq ?? res.afterSeq ?? 0),
      queued: Boolean(res.queued),
      raw: res,
    };
  }

  async startPrompt(
    sessionId: string,
    text: string,
    images: ImageAttachment[] = [],
  ): Promise<number> {
    return (await this.submitPrompt(sessionId, text, images)).afterSeq;
  }

  async cancel(sessionId: string): Promise<void> {
    await this.requestJson("POST", `/api/sessions/${encodeURIComponent(sessionId)}/cancel`, {});
  }

  async setMode(sessionId: string, mode: PermissionMode): Promise<string> {
    const res = await this.requestJson(
      "POST",
      `/api/sessions/${encodeURIComponent(sessionId)}/mode`,
      { mode },
    );
    return String(res.mode ?? mode);
  }

  async setModel(sessionId: string, model: string): Promise<string> {
    const res = await this.requestJson(
      "POST",
      `/api/sessions/${encodeURIComponent(sessionId)}/model`,
      { model },
    );
    return String(res.model ?? model);
  }

  async setThinking(sessionId: string, effort: ThinkingEffort): Promise<string> {
    const res = await this.requestJson(
      "POST",
      `/api/sessions/${encodeURIComponent(sessionId)}/thinking`,
      { effort },
    );
    return String(res.effort ?? effort);
  }

  compact(sessionId: string): Promise<Record<string, any>> {
    return this.requestJson(
      "POST",
      `/api/sessions/${encodeURIComponent(sessionId)}/compact`,
      {},
    );
  }

  rewind(
    sessionId: string,
    index: number,
    dryRun = false,
  ): Promise<Record<string, any>> {
    const payload: Record<string, unknown> = { index };
    if (dryRun) payload.dry_run = true;
    return this.requestJson(
      "POST",
      `/api/sessions/${encodeURIComponent(sessionId)}/rewind`,
      payload,
    );
  }

  async fork(sessionId: string): Promise<SessionInfo> {
    const res = await this.requestJson(
      "POST",
      `/api/sessions/${encodeURIComponent(sessionId)}/fork`,
      {},
    );
    return parseSessionInfo(res);
  }

  async *iterEvents(
    sessionId: string,
    options: IterEventsOptions = {},
  ): AsyncGenerator<AgentEvent, void, unknown> {
    const { after, lastEventId, signal } = options;
    const stopOnAgentEnd = options.stopOnAgentEnd ?? true;
    if (signal?.aborted) return;

    const path = `/api/sessions/${encodeURIComponent(sessionId)}/events`;
    let query = "";
    const headers = this._headers({ Accept: "text/event-stream" });
    let headerCursor: number | undefined;
    if (after !== undefined && after !== null) {
      query = `?after=${encodeURIComponent(String(after))}`;
      headerCursor = after;
    } else if (lastEventId !== undefined && lastEventId !== null) {
      headerCursor = lastEventId;
    }
    if (headerCursor !== undefined) headers["Last-Event-ID"] = String(headerCursor);

    const url = `${this.baseUrl}${path}${query}`;
    const controller = new AbortController();
    let headersTimedOut = false;
    let streamTimedOut = false;
    let headerTimer: ReturnType<typeof setTimeout> | null = null;
    let idleTimer: ReturnType<typeof setTimeout> | null = null;

    const clearHeaderTimer = () => {
      if (headerTimer !== null) {
        clearTimeout(headerTimer);
        headerTimer = null;
      }
    };
    const clearIdleTimer = () => {
      if (idleTimer !== null) {
        clearTimeout(idleTimer);
        idleTimer = null;
      }
    };
    const resetIdleTimer = () => {
      clearIdleTimer();
      if (this.streamTimeout > 0 && Number.isFinite(this.streamTimeout)) {
        idleTimer = setTimeout(() => {
          streamTimedOut = true;
          controller.abort();
        }, this.streamTimeout);
      }
    };
    const onUserAbort = () => controller.abort();
    if (signal) {
      signal.addEventListener("abort", onUserAbort, { once: true });
      if (signal.aborted) {
        signal.removeEventListener("abort", onUserAbort);
        return;
      }
    }

    let reader: ReadableStreamDefaultReader<Uint8Array> | null = null;
    try {
      if (this.timeout > 0 && Number.isFinite(this.timeout)) {
        headerTimer = setTimeout(() => {
          headersTimedOut = true;
          controller.abort();
        }, this.timeout);
      }
      let resp: Response;
      try {
        resp = await fetch(url, { method: "GET", headers, signal: controller.signal });
      } catch (err) {
        if (headersTimedOut) {
          throw new JigError(
            `SSE connection for session ${sessionId} timed out after ${this.timeout}ms`,
          );
        }
        if (signal?.aborted) return;
        throw new JigError(`SSE stream for session ${sessionId} failed: ${errorMessage(err)}`);
      }
      clearHeaderTimer();
      if (signal?.aborted) {
        try {
          await resp.body?.cancel();
        } catch {
          // ignore cancel errors
        }
        return;
      }
      resetIdleTimer();
      if (resp.status >= 400) {
        const raw = await resp.text().catch(() => "");
        throwForStatus(resp.status, raw, path, resp.statusText);
      }
      if (!resp.body) return;
      reader = resp.body.getReader();
      const decoder = new TextDecoder("utf-8");
      const parser = new SseParser();
      while (true) {
        let chunk: ReadableStreamReadResult<Uint8Array>;
        try {
          chunk = await reader.read();
        } catch (err) {
          if (streamTimedOut) {
            throw new JigError(
              `SSE stream for session ${sessionId} timed out after ${this.streamTimeout}ms`,
            );
          }
          if (signal?.aborted) return;
          throw new JigError(`SSE stream for session ${sessionId} failed: ${errorMessage(err)}`);
        }
        let frames: SseFrame[];
        if (chunk.done) {
          const tail = decoder.decode();
          frames = parser.feed(tail);
          frames.push(...parser.end());
          for (const frame of frames) {
            if (signal?.aborted) return;
            const ev = frameToEvent(frame);
            if (!ev) continue;
            yield ev;
            if (signal?.aborted) return;
            if (stopOnAgentEnd && ev.type === "agent_end") return;
          }
          break;
        }
        resetIdleTimer();
        const text = decoder.decode(chunk.value, { stream: true });
        frames = parser.feed(text);
        for (const frame of frames) {
          if (signal?.aborted) return;
          const ev = frameToEvent(frame);
          if (!ev) continue;
          yield ev;
          if (signal?.aborted) return;
          if (stopOnAgentEnd && ev.type === "agent_end") return;
        }
      }
    } catch (err) {
      if (err instanceof JigError) throw err;
      if (signal?.aborted) return;
      if (streamTimedOut) {
        throw new JigError(
          `SSE stream for session ${sessionId} timed out after ${this.streamTimeout}ms`,
        );
      }
      if (headersTimedOut) {
        throw new JigError(
          `SSE connection for session ${sessionId} timed out after ${this.timeout}ms`,
        );
      }
      throw new JigError(`SSE stream for session ${sessionId} failed: ${errorMessage(err)}`);
    } finally {
      clearHeaderTimer();
      clearIdleTimer();
      if (signal) signal.removeEventListener("abort", onUserAbort);
      try {
        controller.abort();
      } catch {
        // ignore abort errors
      }
      if (reader) {
        try {
          await reader.cancel();
        } catch {
          // ignore cancel errors
        }
      }
    }
  }
}

/** Handle to a session on a remote `jig serve`. */
export class HttpSession {
  _transport: HttpTransport;
  _info: SessionInfo;

  constructor(transport: HttpTransport, info: SessionInfo) {
    this._transport = transport;
    this._info = info;
  }

  get id(): string {
    return this._info.id;
  }

  get info(): SessionInfo {
    return this._info;
  }

  async refresh(): Promise<SessionInfo> {
    this._info = await this._transport.getSession(this.id);
    return this._info;
  }

  startPrompt(text: string, images: ImageAttachment[] = []): Promise<number> {
    return this._transport.startPrompt(this.id, text, images);
  }

  async steer(
    prompt: string,
    options: { images?: ImageAttachment[] } = {},
  ): Promise<PromptSubmitResult> {
    const res = await this._transport.submitPrompt(this.id, prompt, options.images ?? []);
    if (res.queued) this._info.queued = true;
    return res;
  }

  async *subscribe(options: SubscribeOptions = {}): AsyncGenerator<AgentEvent, void, unknown> {
    const stopOn = options.stopOnAgentEnd ?? !(options.includeRaw ?? false);
    yield* this._transport.iterEvents(this.id, {
      after: options.after,
      lastEventId: options.lastEventId,
      signal: options.signal,
      stopOnAgentEnd: stopOn,
    });
  }

  async *stream(
    prompt: string,
    options: StreamOptions = {},
  ): AsyncGenerator<AgentEvent, void, unknown> {
    const afterSeq =
      options.after !== undefined
        ? options.after
        : await this._transport.startPrompt(this.id, prompt, options.images ?? []);
    const stopOn = options.stopOnAgentEnd ?? !(options.includeRaw ?? false);
    yield* this._transport.iterEvents(this.id, {
      after: afterSeq,
      signal: options.signal,
      stopOnAgentEnd: stopOn,
    });
  }

  async run(prompt: string, options: StreamOptions = {}): Promise<RunResult> {
    const events: AgentEvent[] = [];
    for await (const ev of this.stream(prompt, { ...options, includeRaw: false })) {
      events.push(ev);
    }
    return RunResult.fromEvents(events);
  }

  async cancel(): Promise<void> {
    await this._transport.cancel(this.id);
  }

  async setMode(mode: PermissionMode): Promise<string> {
    const m = await this._transport.setMode(this.id, mode);
    this._info.mode = m;
    return m;
  }

  async setModel(model: string): Promise<string> {
    const m = await this._transport.setModel(this.id, model);
    this._info.model = m;
    return m;
  }

  async setThinking(effort: ThinkingEffort): Promise<string> {
    const e = await this._transport.setThinking(this.id, effort);
    this._info.effort = e;
    return e;
  }

  compact(): Promise<Record<string, any>> {
    return this._transport.compact(this.id);
  }

  rewind(index: number, dryRun = false): Promise<Record<string, any>> {
    return this._transport.rewind(this.id, index, dryRun);
  }

  async fork(): Promise<HttpSession> {
    const info = await this._transport.fork(this.id);
    return new HttpSession(this._transport, info);
  }

  async delete(): Promise<void> {
    await this._transport.deleteSession(this.id);
  }

  export(): Promise<string> {
    return this._transport.exportMarkdown(this.id);
  }

  async rename(title: string): Promise<string> {
    const t = await this._transport.renameSession(this.id, title);
    this._info.title = t;
    return t;
  }
}
