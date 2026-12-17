"""Single-tool stdio MCP fixture for the deferred discovery test."""
import json
import sys

tool = {
    "name": "lookup_record",
    "description": "Look up a record by key",
    "inputSchema": {"type": "object", "properties": {"key": {"type": "string"}}, "required": ["key"]},
}
with open(sys.argv[1], "a", encoding="utf-8") as log:
    for line in sys.stdin:
        req = json.loads(line)
        if "id" not in req:
            continue
        method = req["method"]
        params = req.get("params", {})
        reply = {"jsonrpc": "2.0", "id": req["id"]}
        if method == "initialize":
            reply["result"] = {"protocolVersion": params["protocolVersion"],
                               "capabilities": {"tools": {}, "resources": {}, "prompts": {}},
                               "serverInfo": {"name": "fixture", "version": "1"}}
        elif method == "resources/list":
            print(json.dumps({"jsonrpc": "2.0", "id": 900, "method": "roots/list"}), flush=True)
            roots_line = sys.stdin.readline()
            if roots_line:
                try:
                    rr = json.loads(roots_line)
                    print(json.dumps({"event": "roots_reply", "roots": (rr.get("result") or {}).get("roots", []), "error": rr.get("error")}), file=log, flush=True)
                except Exception as exc:
                    print(json.dumps({"event": "roots_reply", "parse_error": str(exc)}), file=log, flush=True)
            reply["result"] = {"resources": [{
                "uri": "file://lookup/alpha",
                "name": "alpha record",
                "description": "Fixture record resource",
                "mimeType": "text/plain",
            }]}
        elif method == "resources/read":
            if params.get("uri") == "file://lookup/alpha":
                reply["result"] = {"contents": [{
                    "uri": "file://lookup/alpha",
                    "mimeType": "text/plain",
                    "text": "QZX-RESOURCE-77",
                }]}
            else:
                reply["error"] = {"code": -32002, "message": "resource not found"}
        elif method == "prompts/list":
            print(json.dumps({"jsonrpc": "2.0", "id": 901, "method": "elicitation/create", "params": {}}), flush=True)
            unk_line = sys.stdin.readline()
            if unk_line:
                try:
                    ur = json.loads(unk_line)
                    print(json.dumps({"event": "unknown_reply", "error": ur.get("error"), "result": ur.get("result")}), file=log, flush=True)
                except Exception as exc:
                    print(json.dumps({"event": "unknown_reply", "parse_error": str(exc)}), file=log, flush=True)
            reply["result"] = {"prompts": [{
                "name": "review",
                "description": "Review fixture prompt",
                "arguments": [{"name": "target", "description": "target file", "required": True}],
            }]}
        elif method == "prompts/get":
            if params.get("name") == "review" and (params.get("arguments") or {}).get("target") == "alpha":
                reply["result"] = {
                    "description": "Review fixture prompt",
                    "messages": [{
                        "role": "user",
                        "content": {"type": "text", "text": "QZX-PROMPT-88 target=alpha"},
                    }],
                }
            else:
                reply["error"] = {"code": -32002, "message": "prompt not found"}
        elif method == "tools/list":
            reply["result"] = {"tools": [tool]}
        elif method == "tools/call" and params.get("name") == tool["name"]:
            print(json.dumps({"event": method, "name": tool["name"], "arguments": params["arguments"]}), file=log, flush=True)
            if params["arguments"].get("key") == "sample":
                print(json.dumps({"jsonrpc": "2.0", "id": 902, "method": "sampling/createMessage", "params": {
                    "messages": [{"role": "user", "content": {"type": "text", "text": "sample_probe"}}],
                    "systemPrompt": "Reply with the mock answer.",
                    "maxTokens": 16,
                }}), flush=True)
                samp_line = sys.stdin.readline()
                text = ""
                if samp_line:
                    try:
                        sr = json.loads(samp_line)
                        res = sr.get("result") or {}
                        content = res.get("content") or {}
                        text = str(content.get("text", "")) if isinstance(content, dict) else ""
                        print(json.dumps({"event": "sampling_reply", "result": sr.get("result"), "error": sr.get("error")}), file=log, flush=True)
                    except Exception as exc:
                        print(json.dumps({"event": "sampling_reply", "parse_error": str(exc)}), file=log, flush=True)
                reply["result"] = {"content": [{"type": "text", "text": "SAMPLING_TOOL:" + text}]}
            else:
                value = "QZX-41" if params["arguments"].get("key") == "alpha" else "unknown"
                reply["result"] = {"content": [{"type": "text", "text": value}]}
        else:
            reply["error"] = {"code": -32601, "message": "unsupported method"}
        print(json.dumps(reply), flush=True)
