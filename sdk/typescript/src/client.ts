/** High-level client and one-shot helpers for jig (remote HTTP/SSE and local RPC). */

import { HttpSession, HttpTransport } from "./http.ts";
import type { HttpTransportOptions } from "./http.ts";
import { RpcSession } from "./rpc.ts";
import { RunResult } from "./types.ts";
import type { AgentEvent, ImageAttachment, SessionInfo, SessionOptions, SpawnOptions } from "./types.ts";

export interface JigClientOptions extends HttpTransportOptions {}

/** Client for a remote `jig serve` instance. */
export class JigClient {
  transport: HttpTransport;

  constructor(baseUrl: string, options: JigClientOptions = {}) {
    this.transport = new HttpTransport(baseUrl, options);
  }

  static connect(baseUrl: string, options: JigClientOptions = {}): JigClient {
    return new JigClient(baseUrl, options);
  }

  static spawn(
    options: SpawnOptions = {},
    timeout?: number | { timeout?: number },
  ): RpcSession {
    return new RpcSession(options, timeout);
  }

  health(): Promise<Record<string, any>> {
    return this.transport.health();
  }

  models(): Promise<Record<string, any>> {
    return this.transport.models();
  }

  listSessions(query?: string): Promise<SessionInfo[]> {
    return this.transport.listSessions(query);
  }

  async createSession(options?: SessionOptions): Promise<HttpSession> {
    const info = await this.transport.createSession(options);
    return new HttpSession(this.transport, info);
  }

  async getSession(sessionId: string): Promise<HttpSession> {
    const info = await this.transport.getSession(sessionId);
    return new HttpSession(this.transport, info);
  }

  deleteSession(sessionId: string): Promise<void> {
    return this.transport.deleteSession(sessionId);
  }
}

export interface QueryOptions {
  baseUrl?: string;
  token?: string;
  sessionOptions?: SessionOptions;
  spawnOptions?: SpawnOptions;
  images?: ImageAttachment[];
  signal?: AbortSignal;
  timeout?: number;
  streamTimeout?: number;
  spawnTimeout?: number;
}

/** One-shot streaming helper supporting either remote `baseUrl` or local RPC spawn. */
export async function* query(
  prompt: string,
  options: QueryOptions = {},
): AsyncGenerator<AgentEvent, void, unknown> {
  if (options.baseUrl !== undefined) {
    const client = new JigClient(options.baseUrl, {
      token: options.token,
      timeout: options.timeout,
      streamTimeout: options.streamTimeout,
    });
    const session = await client.createSession(options.sessionOptions);
    try {
      yield* session.stream(prompt, { images: options.images, signal: options.signal });
    } finally {
      try {
        await session.delete();
      } catch {
        // best-effort cleanup
      }
    }
    return;
  }
  const rpc = new RpcSession(options.spawnOptions ?? {}, options.spawnTimeout);
  await rpc.start();
  try {
    yield* rpc.stream(prompt, { images: options.images });
  } finally {
    await rpc.close();
  }
}

/** Runs a single prompt to completion and returns the aggregated `RunResult`. */
export async function runOnce(
  prompt: string,
  options: QueryOptions = {},
): Promise<RunResult> {
  if (options.baseUrl !== undefined) {
    const client = new JigClient(options.baseUrl, {
      token: options.token,
      timeout: options.timeout,
      streamTimeout: options.streamTimeout,
    });
    const session = await client.createSession(options.sessionOptions);
    try {
      return await session.run(prompt, { images: options.images, signal: options.signal });
    } finally {
      try {
        await session.delete();
      } catch {
        // best-effort cleanup
      }
    }
  }
  const rpc = new RpcSession(options.spawnOptions ?? {}, options.spawnTimeout);
  await rpc.start();
  try {
    return await rpc.run(prompt, { images: options.images });
  } finally {
    await rpc.close();
  }
}
