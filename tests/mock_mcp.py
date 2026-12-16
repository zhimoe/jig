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
            reply["result"] = {"protocolVersion": params["protocolVersion"], "capabilities": {"tools": {}},
                               "serverInfo": {"name": "fixture", "version": "1"}}
        elif method == "tools/list":
            reply["result"] = {"tools": [tool]}
        elif method == "tools/call" and params.get("name") == tool["name"]:
            print(json.dumps({"event": method, "name": tool["name"], "arguments": params["arguments"]}), file=log, flush=True)
            value = "QZX-41" if params["arguments"].get("key") == "alpha" else "unknown"
            reply["result"] = {"content": [{"type": "text", "text": value}]}
        else:
            reply["error"] = {"code": -32601, "message": "unsupported method"}
        print(json.dumps(reply), flush=True)
