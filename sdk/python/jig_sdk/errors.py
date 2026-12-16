"""Exception hierarchy for jig-sdk."""

from __future__ import annotations


class JigError(Exception):
    """Base error raised by jig-sdk."""


class JigHttpError(JigError):
    """HTTP error returned by a remote `jig serve` instance."""

    def __init__(self, status: int, message: str, path: str = "") -> None:
        self.status = status
        self.message = message
        self.path = path
        prefix = f"HTTP {status}" + (f" ({path})" if path else "")
        super().__init__(f"{prefix}: {message}")


class JigAuthError(JigHttpError):
    """Authentication failure (HTTP 401)."""


class JigForbiddenError(JigHttpError):
    """Forbidden request (HTTP 403 — e.g. workspace root escape or untrusted origin)."""


class JigNotFoundError(JigHttpError):
    """Resource not found (HTTP 404)."""


class JigConflictError(JigHttpError):
    """Session conflict (HTTP 409 — e.g. prompt submitted while session is busy)."""


class JigProcessError(JigError):
    """Error spawning, communicating with, or shutting down a `jig --mode rpc` subprocess."""
