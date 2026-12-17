/** Bidirectional JSONL stdio RPC transport for `jig --mode rpc`. */

import { spawn } from "node:child_process";
import type { ChildProcessWithoutNullStreams } from "node:child_process";

import { JigProcessError } from "./errors.ts";
import { ImageAttachment, RunResult, buildSpawnArgs, parseEvent } from "./types.ts";
import type { AgentEvent, PermissionMode, SpawnOptions } from "./types.ts";

const LEAK_RE = /memory address 0x[0-9a-fA-F]+ leaked:|memory leaked/i;

function findLeak(stderr: string): string | null {
  if (!stderr) return null;
  const match = LEAK_RE.exec(stderr);
  if (!match) return null;
  const start = Math.max(0, match.index - 80);
  const end = Math.min(stderr.length, match.index + match[0].length + 240);
  return stderr.slice(start, end).trim();
}

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

function errorMessage(err: unknown): string {
  if (err instanceof Error) return err.message;
  return String(err);
}

function normalizeResult(result: unknown): Record<string, any> {
  if (isRecord(result)) return result;
  return { result };
}

type QueueItem =
  | { type: "event"; event: AgentEvent }
  | { type: "error"; error: Error }
  | { type: "end" };

class AsyncEventQueue {
  _items: QueueItem[] = [];
  _waiters: Array<(item: QueueItem) => void> = [];

  pushEvent(event: AgentEvent): void {
    this._push({ type: "event", event });
  }

  pushError(error: Error): void {
    this._push({ type: "error", error });
  }

  pushEnd(): void {
    this._push({ type: "end" });
  }

  _push(item: QueueItem): void {
    const waiter = this._waiters.shift();
    if (waiter) waiter(item);
    else this._items.push(item);
  }

  next(): Promise<QueueItem> {
    const item = this._items.shift();
    if (item) return Promise.resolve(item);
    return new Promise((resolve) => {
      this._waiters.push(resolve);
    });
  }

  drain(): void {
    this._items = [];
  }
}

interface PendingCall {
  method: string;
  resolve: (result: Record<string, any>) => void;
  reject: (error: Error) => void;
  timer: ReturnType<typeof setTimeout> | null;
}

function imagePayload(im: ImageAttachment): { media_type: string; data: string } {
  if (im && typeof im.toJSON === "function") return im.toJSON();
  return { media_type: im.mediaType, data: im.data };
}

function waitForPromise(promise: Promise<void>, timeoutMs: number): Promise<boolean> {
  return new Promise<boolean>((resolve) => {
    let done = false;
    const timer = setTimeout(() => {
      if (!done) {
        done = true;
        resolve(false);
      }
    }, timeoutMs);
    promise.then(() => {
      if (!done) {
        done = true;
        clearTimeout(timer);
        resolve(true);
      }
    });
  });
}

/** Bidirectional JSONL RPC session backed by a `jig --mode rpc` subprocess. */
export class RpcSession {
  _options: SpawnOptions;
  _timeout: number;
  _nextId = 1;
  _pending = new Map<number, PendingCall>();
  _events = new AsyncEventQueue();
  _proc: ChildProcessWithoutNullStreams | null = null;
  _stdoutBuffer = "";
  _stderr = "";
  _started = false;
  _startPromise: Promise<this> | null = null;
  _closing = false;
  _closed = false;
  _shuttingDown = false;
  _exited = false;
  _exitPromise: Promise<void> | null = null;
  _resolveExit: (() => void) | null = null;
  _exitError: JigProcessError | null = null;
  _leakError: JigProcessError | null = null;
  _closePromise: Promise<void> | null = null;
  serverInfo: Record<string, any> = {};

  constructor(
    options: SpawnOptions = {},
    timeoutOrOptions: number | { timeout?: number } = {},
  ) {
    this._options = options;
    if (typeof timeoutOrOptions === "number") {
      this._timeout = timeoutOrOptions;
    } else if (timeoutOrOptions && typeof timeoutOrOptions.timeout === "number") {
      this._timeout = timeoutOrOptions.timeout;
    } else {
      this._timeout = 30_000;
    }
  }

  get stderr(): string {
    return this._stderr;
  }

  async start(): Promise<this> {
    if (this._started) return this;
    if (this._closed) throw new JigProcessError("RPC session is closed");
    if (!this._startPromise) {
      this._startPromise = this._doStart();
    }
    try {
      return await this._startPromise;
    } catch (err) {
      this._startPromise = null;
      throw err;
    }
  }

  async _doStart(): Promise<this> {
    const argv = buildSpawnArgs(this._options);
    const binary = argv[0];
    const args = argv.slice(1);
    const env = { ...process.env, ...(this._options.env ?? {}) };
    let proc: ChildProcessWithoutNullStreams;
    try {
      proc = spawn(binary, args, {
        cwd: this._options.cwd,
        env,
        stdio: ["pipe", "pipe", "pipe"],
      });
    } catch (err) {
      throw new JigProcessError(`failed to start '${binary}': ${errorMessage(err)}`);
    }
    this._proc = proc;
    this._attachProcess(proc, binary);
    try {
      const info = await this.call("initialize", {});
      this.serverInfo = info;
      this._started = true;
      return this;
    } catch (err) {
      if (!this._exited) {
        try {
          proc.kill();
        } catch {
          // ignore kill errors
        }
      }
      throw err;
    }
  }

  _attachProcess(proc: ChildProcessWithoutNullStreams, binary: string): void {
    this._exitPromise = new Promise<void>((resolve) => {
      this._resolveExit = resolve;
    });
    proc.stdout.setEncoding("utf8");
    proc.stderr.setEncoding("utf8");
    proc.stdout.on("data", (chunk: string) => this._onStdoutChunk(chunk));
    proc.stdout.on("end", () => this._flushStdoutTail());
    proc.stderr.on("data", (chunk: string) => {
      this._stderr += chunk;
    });
    proc.stdin.on("error", () => {
      // EPIPE or similar; process lifecycle listeners surface the real error.
    });
    proc.on("error", (err: Error) => this._handleProcessError(proc, binary, err));
    proc.on("close", (code: number | null, signal: NodeJS.Signals | null) => {
      this._flushStdoutTail();
      this._handleProcessClose(code, signal);
    });
  }

  _flushStdoutTail(): void {
    if (this._stdoutBuffer.length > 0) {
      const rest = this._stdoutBuffer;
      this._stdoutBuffer = "";
      for (const rawLine of rest.split(/\r?\n/)) {
        this._processLine(rawLine);
      }
    }
  }

  _onStdoutChunk(chunk: string): void {
    this._stdoutBuffer += chunk;
    let idx = this._stdoutBuffer.indexOf("\n");
    while (idx >= 0) {
      const line = this._stdoutBuffer.slice(0, idx);
      this._stdoutBuffer = this._stdoutBuffer.slice(idx + 1);
      this._processLine(line);
      idx = this._stdoutBuffer.indexOf("\n");
    }
  }

  _processLine(rawLine: string): void {
    const line = rawLine.trim();
    if (!line) return;
    let msg: unknown;
    try {
      msg = JSON.parse(line);
    } catch {
      return;
    }
    if (isRecord(msg)) this._handleMessage(msg);
  }

  _handleMessage(msg: Record<string, unknown>): void {
    const mtype = msg.type;
    if (mtype === "event") {
      const evData = msg.event;
      if (isRecord(evData)) this._events.pushEvent(parseEvent(evData));
      return;
    }
    if (mtype === "response" || mtype === "ack") {
      const rawId = msg.id;
      let id: number | null = null;
      if (typeof rawId === "number" && Number.isInteger(rawId)) id = rawId;
      else if (typeof rawId === "string" && /^\d+$/.test(rawId)) id = Number(rawId);
      if (id === null) return;
      const pending = this._pending.get(id);
      if (!pending) return;
      if (mtype === "ack") {
        // Acks only acknowledge acceptance/queueing; the response settles the call.
        return;
      }
      this._pending.delete(id);
      if (pending.timer !== null) {
        clearTimeout(pending.timer);
        pending.timer = null;
      }
      if (msg.error) {
        pending.reject(new JigProcessError(`RPC '${pending.method}' error: ${String(msg.error)}`));
      } else {
        pending.resolve(normalizeResult(msg.result));
      }
    }
  }

  _allocId(): number {
    const id = this._nextId;
    this._nextId += 1;
    return id;
  }

  _requireRunning(): void {
    if (this._closed) throw new JigProcessError("RPC session is closed");
    if (this._exited) {
      if (this._exitError) throw this._exitError;
      throw new JigProcessError("RPC session is not running");
    }
    const proc = this._proc;
    if (!proc || !proc.stdin || proc.stdin.destroyed) {
      throw this._exitError ?? new JigProcessError("RPC session is not running");
    }
  }

  _sendRaw(payload: Record<string, unknown>): void {
    this._requireRunning();
    const proc = this._proc;
    if (!proc) throw new JigProcessError("RPC session is not running");
    const data = `${JSON.stringify(payload)}\n`;
    try {
      proc.stdin.write(data);
    } catch (err) {
      throw new JigProcessError(`failed writing to jig rpc stdin: ${errorMessage(err)}`);
    }
  }

  async call(
    method: string,
    params: Record<string, unknown> = {},
    options: { timeout?: number } = {},
  ): Promise<Record<string, any>> {
    this._requireRunning();
    const id = this._allocId();
    let resolveCall: (result: Record<string, any>) => void = () => {};
    let rejectCall: (error: Error) => void = () => {};
    const promise = new Promise<Record<string, any>>((resolve, reject) => {
      resolveCall = resolve;
      rejectCall = reject;
    });
    const pending: PendingCall = {
      method,
      resolve: resolveCall,
      reject: rejectCall,
      timer: null,
    };
    const timeout = options.timeout ?? this._timeout;
    if (Number.isFinite(timeout) && timeout > 0) {
      pending.timer = setTimeout(() => {
        if (this._pending.get(id) === pending) {
          this._pending.delete(id);
          pending.timer = null;
          rejectCall(new JigProcessError(`RPC call '${method}' timed out`));
        }
      }, timeout);
    }
    this._pending.set(id, pending);
    try {
      this._sendRaw({ id, method, params: params ?? {} });
    } catch (err) {
      this._pending.delete(id);
      if (pending.timer !== null) clearTimeout(pending.timer);
      throw err;
    }
    try {
      return await promise;
    } finally {
      if (pending.timer !== null) {
        clearTimeout(pending.timer);
        pending.timer = null;
      }
      if (this._pending.get(id) === pending) this._pending.delete(id);
    }
  }

  _failPending(error: JigProcessError): void {
    const pending = Array.from(this._pending.values());
    this._pending.clear();
    for (const p of pending) {
      if (p.timer !== null) {
        clearTimeout(p.timer);
        p.timer = null;
      }
      p.reject(error);
    }
  }

  _finishExit(): void {
    if (this._exited) return;
    this._exited = true;
    const resolve = this._resolveExit;
    this._resolveExit = null;
    if (resolve) resolve();
  }

  _handleProcessError(
    _proc: ChildProcessWithoutNullStreams,
    binary: string,
    err: Error,
  ): void {
    if (this._exited) return;
    const stderr = this._stderr;
    const message = `failed to start '${binary}': ${err.message}`;
    const error = new JigProcessError(message, { stderr });
    this._exitError = error;
    this._failPending(error);
    this._events.pushError(error);
    this._events.pushEnd();
    this._finishExit();
  }

  _handleProcessClose(code: number | null, signal: NodeJS.Signals | null): void {
    if (this._exited) return;
    const stderr = this._stderr;
    const leak = findLeak(stderr);
    const exitCode = code ?? null;
    let error: JigProcessError;
    if (leak) {
      this._leakError = new JigProcessError(
        `jig subprocess reported a memory leak: ${leak}`,
        { stderr, exitCode },
      );
    }
    const expected = (this._shuttingDown || this._closing) && (code === 0 || code === null);
    if (expected) {
      error = new JigProcessError("jig rpc process exited", { stderr, exitCode });
      this._exitError = error;
      this._failPending(error);
      this._events.pushEnd();
    } else {
      const parts = [
        `jig rpc process exited unexpectedly (code ${exitCode === null ? "null" : exitCode}${signal ? `, signal ${signal}` : ""})`,
      ];
      if (leak) parts.push(`jig subprocess reported a memory leak: ${leak}`);
      if (stderr.trim()) parts.push(`stderr:\n${stderr.trim()}`);
      error = new JigProcessError(parts.join("\n"), { stderr, exitCode });
      this._exitError = error;
      this._failPending(error);
      this._events.pushError(error);
      this._events.pushEnd();
    }
    this._finishExit();
  }

  async *stream(
    prompt: string,
    options: { images?: ImageAttachment[] } = {},
  ): AsyncGenerator<AgentEvent, void, unknown> {
    if (this._closed) throw new JigProcessError("RPC session is closed");
    if (!this._started) await this.start();
    this._requireRunning();
    // Discard stale events from any previous turn before starting the new one.
    this._events.drain();
    const id = this._allocId();
    let promptSettled = false;
    let promptError: Error | null = null;
    let notifyPrompt: (() => void) | null = null;
    const promptDone = new Promise<void>((resolve) => {
      notifyPrompt = resolve;
    });
    const markPromptSettled = () => {
      if (promptSettled) return;
      promptSettled = true;
      const notify = notifyPrompt;
      notifyPrompt = null;
      if (notify) notify();
    };
    const pending: PendingCall = {
      method: "prompt",
      resolve: () => {
        // Success is observed through streamed events (ending with agent_end).
        markPromptSettled();
      },
      reject: (error: Error) => {
        // Surface an error response/early exit through the event loop.
        promptError = error;
        markPromptSettled();
        this._events.pushError(error);
      },
      timer: null,
    };
    this._pending.set(id, pending);
    const params: Record<string, unknown> = { text: prompt };
    if (options.images && options.images.length > 0) {
      params.images = options.images.map(imagePayload);
    }
    try {
      this._sendRaw({ id, method: "prompt", params });
      while (true) {
        const item = await this._events.next();
        if (item.type === "error") throw item.error;
        if (item.type === "end") break;
        const ev = item.event;
        yield ev;
        if (ev.type === "agent_end") break;
      }
      if (!promptSettled) {
        await waitForPromise(promptDone, 5000);
      }
      if (promptError) throw promptError;
    } finally {
      if (this._pending.get(id) === pending) this._pending.delete(id);
    }
  }

  async run(
    prompt: string,
    options: { images?: ImageAttachment[] } = {},
  ): Promise<RunResult> {
    const events: AgentEvent[] = [];
    for await (const ev of this.stream(prompt, options)) {
      events.push(ev);
    }
    return RunResult.fromEvents(events);
  }

  status(): Promise<Record<string, any>> {
    return this.call("status", {});
  }

  getState(): Promise<Record<string, any>> {
    return this.call("get_state", {});
  }

  async setMode(mode: PermissionMode): Promise<string> {
    const res = await this.call("set_mode", { mode });
    return String(res.mode ?? mode);
  }

  compact(): Promise<Record<string, any>> {
    return this.call("compact", {});
  }

  newSession(): Promise<Record<string, any>> {
    return this.call("new_session", {});
  }

  cancel(): Promise<Record<string, any>> {
    return this.call("cancel", {});
  }

  async shutdown(): Promise<Record<string, any>> {
    if (!this._proc || this._exited) return { ok: true };
    this._shuttingDown = true;
    return this.call("shutdown", {});
  }

  _waitExit(timeoutMs: number): Promise<boolean> {
    if (this._exited) return Promise.resolve(true);
    const exitPromise = this._exitPromise;
    if (!exitPromise) return Promise.resolve(true);
    return new Promise<boolean>((resolve) => {
      let done = false;
      const timer = setTimeout(() => {
        if (!done) {
          done = true;
          resolve(false);
        }
      }, timeoutMs);
      exitPromise.then(() => {
        if (!done) {
          done = true;
          clearTimeout(timer);
          resolve(true);
        }
      });
    });
  }

  async close(): Promise<void> {
    if (!this._closePromise) this._closePromise = this._doClose();
    return this._closePromise;
  }

  async _doClose(): Promise<void> {
    this._closing = true;
    const proc = this._proc;
    if (!proc) {
      this._closed = true;
      return;
    }
    if (!this._shuttingDown && !this._exited && proc.stdin && !proc.stdin.destroyed) {
      this._shuttingDown = true;
      try {
        this._sendRaw({ id: this._allocId(), method: "shutdown", params: {} });
      } catch {
        // process may already be exiting
      }
    }
    try {
      if (proc.stdin && !proc.stdin.destroyed) proc.stdin.end();
    } catch {
      // ignore stdin close errors
    }
    if (!this._exited) {
      let exited = await this._waitExit(3000);
      if (!exited) {
        try {
          proc.kill("SIGTERM");
        } catch {
          // ignore
        }
        exited = await this._waitExit(2000);
      }
      if (!exited) {
        try {
          proc.kill("SIGKILL");
        } catch {
          // ignore
        }
        await this._waitExit(2000);
      }
    }
    this._closed = true;
    this._proc = null;
    if (this._pending.size > 0) {
      this._failPending(
        new JigProcessError("RPC session closed", { stderr: this._stderr }),
      );
    }
    if (this._leakError) throw this._leakError;
  }

  async [Symbol.asyncDispose](): Promise<void> {
    await this.close();
  }
}
