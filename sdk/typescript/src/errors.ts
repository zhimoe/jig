/** Error hierarchy for jig-sdk. */

export class JigError extends Error {
  constructor(message: string) {
    super(message);
    this.name = "JigError";
  }
}

/** HTTP error returned by a remote `jig serve` instance. */
export class JigHttpError extends JigError {
  status: number;
  path: string;
  detail: string;

  constructor(status: number, message: string, path = "") {
    const prefix = path ? `HTTP ${status} (${path})` : `HTTP ${status}`;
    super(`${prefix}: ${message}`);
    this.name = "JigHttpError";
    this.status = status;
    this.path = path;
    this.detail = message;
  }
}

/** Authentication failure (HTTP 401). */
export class JigAuthError extends JigHttpError {
  constructor(message: string, path = "") {
    super(401, message, path);
    this.name = "JigAuthError";
  }
}

/** Forbidden request (HTTP 403 — e.g. workspace root escape or untrusted origin). */
export class JigForbiddenError extends JigHttpError {
  constructor(message: string, path = "") {
    super(403, message, path);
    this.name = "JigForbiddenError";
  }
}

/** Resource not found (HTTP 404). */
export class JigNotFoundError extends JigHttpError {
  constructor(message: string, path = "") {
    super(404, message, path);
    this.name = "JigNotFoundError";
  }
}

/** Session conflict (HTTP 409 — e.g. prompt submitted while session is busy). */
export class JigConflictError extends JigHttpError {
  constructor(message: string, path = "") {
    super(409, message, path);
    this.name = "JigConflictError";
  }
}

/** Error spawning, communicating with, or shutting down a `jig --mode rpc` subprocess. */
export class JigProcessError extends JigError {
  stderr: string;
  exitCode: number | null;

  constructor(message: string, options: { stderr?: string; exitCode?: number | null } = {}) {
    super(message);
    this.name = "JigProcessError";
    this.stderr = options.stderr ?? "";
    this.exitCode = options.exitCode ?? null;
  }
}
