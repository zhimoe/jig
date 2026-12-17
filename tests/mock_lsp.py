#!/usr/bin/env python3
"""Minimal stdio Language Server Protocol mock for jig e2e tests.

Flags lines containing the literal token BAD as an error diagnostic and
records when the client answers the server-initiated workspace/configuration
request (id 77).
"""
from __future__ import annotations

import json
import sys


def read_message():
    headers: dict[str, str] = {}
    while True:
        line = sys.stdin.buffer.readline()
        if not line:
            return None
        if line in (b"\r\n", b"\n"):
            break
        try:
            k, v = line.decode("utf-8", "replace").split(":", 1)
            headers[k.strip().lower()] = v.strip()
        except ValueError:
            pass
    try:
        length = int(headers.get("content-length", "0"))
    except ValueError:
        return None
    if length <= 0:
        return None
    body = sys.stdin.buffer.read(length)
    if len(body) < length:
        return None
    return json.loads(body.decode("utf-8"))


def send(obj) -> None:
    data = json.dumps(obj).encode("utf-8")
    sys.stdout.buffer.write(f"Content-Length: {len(data)}\r\n\r\n".encode() + data)
    sys.stdout.buffer.flush()


def diagnostics_for(uri: str, text: str) -> dict:
    diags = []
    for idx, line in enumerate(text.splitlines()):
        pos = line.find("BAD")
        if pos >= 0:
            diags.append({
                "range": {
                    "start": {"line": idx, "character": pos},
                    "end": {"line": idx, "character": pos + 3},
                },
                "severity": 1,
                "message": "found BAD token",
                "code": "BAD01",
                "source": "mocklsp",
            })
    return {
        "jsonrpc": "2.0",
        "method": "textDocument/publishDiagnostics",
        "params": {"uri": uri, "diagnostics": diags},
    }


def main() -> int:
    log_path = sys.argv[1] if len(sys.argv) > 1 else ""
    docs: dict[str, str] = {}

    def log(msg: str) -> None:
        if log_path:
            with open(log_path, "a", encoding="utf-8") as fh:
                fh.write(msg + "\n")

    while True:
        msg = read_message()
        if msg is None:
            break
        method = msg.get("method")
        mid = msg.get("id")
        if method == "initialize":
            send({"jsonrpc": "2.0", "id": mid, "result": {"capabilities": {"textDocumentSync": 1}}})
        elif method == "initialized":
            # Server-initiated request; the client must answer so we do not stall.
            send({"jsonrpc": "2.0", "id": 77, "method": "workspace/configuration", "params": {"items": []}})
        elif method == "textDocument/didOpen":
            td = msg["params"]["textDocument"]
            docs[td["uri"]] = td.get("text", "")
            log("didOpen")
            send(diagnostics_for(td["uri"], docs[td["uri"]]))
        elif method == "textDocument/didChange":
            td = msg["params"]["textDocument"]
            uri = td["uri"]
            changes = msg["params"].get("contentChanges") or []
            if changes:
                docs[uri] = changes[-1].get("text", "")
            log("didChange")
            send(diagnostics_for(uri, docs.get(uri, "")))
        elif method == "shutdown":
            send({"jsonrpc": "2.0", "id": mid, "result": None})
        elif method == "exit":
            break
        elif mid is not None:
            if mid == 77:
                log("got_response_77")
            elif "error" in msg:
                log(f"error_response_{mid}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
