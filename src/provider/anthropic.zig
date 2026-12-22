//! Anthropic Messages wire adapter (streaming SSE + non-stream fallback).

const std = @import("std");
const Allocator = std.mem.Allocator;
const json = @import("../support/json.zig");
const util = @import("../support/util.zig");
const provider = @import("provider.zig");
const history = @import("history.zig");
const http_mod = @import("http.zig");
const config = @import("config.zig");

const eql = std.mem.eql;

fn ephemeralCacheControl(a: Allocator) Allocator.Error!json.Value {
    return json.object(a, .{ .type = "ephemeral" });
}

fn canReplayThinking(msg: json.Value, model: config.Model) bool {
    const prov = json.str(msg, "provider");
    if (prov.len > 0 and !eql(u8, prov, model.provider)) return false;
    const mid = json.str(msg, "model");
    if (mid.len > 0 and !eql(u8, mid, model.id)) return false;
    return true;
}

fn buildMessages(a: Allocator, req: provider.Request) Allocator.Error!json.Value {
    var msgs = json.emptyArray(a);
    const cut = history.resolveCutoffs(req.messages, req.history_policy);
    for (req.messages, 0..) |msg, msg_idx| {
        const role = json.str(msg, "role");
        var content = json.emptyArray(a);
        const same_origin = eql(u8, role, "assistant") and canReplayThinking(msg, req.model);
        for (json.arr(msg, "content")) |b| {
            const t = json.str(b, "type");
            if (eql(u8, t, "text")) {
                try json.push(&content, try json.object(a, .{ .type = "text", .text = json.str(b, "text") }));
            } else if (eql(u8, t, "image")) {
                const mime = json.strOr(b, "media_type", "image/png");
                const data = json.str(b, "data");
                if (req.model.vision and data.len > 0) {
                    try json.push(&content, try json.object(a, .{
                        .type = "image",
                        .source = .{ .type = "base64", .media_type = mime, .data = data },
                    }));
                } else {
                    const note = try a.print("[image omitted: model {s} does not support image input ({s})]", .{ req.model.id, mime });
                    try json.push(&content, try json.object(a, .{ .type = "text", .text = note }));
                }
            } else if (eql(u8, t, "tool_use")) {
                const raw_input = json.get(b, "input") orelse json.emptyObject();
                const input = if (msg_idx < cut.tool_args_before)
                    try history.compactToolInput(a, json.str(b, "name"), raw_input)
                else
                    raw_input;
                try json.push(&content, try json.object(a, .{ .type = "tool_use", .id = json.str(b, "id"), .name = json.str(b, "name"), .input = input }));
            } else if (eql(u8, t, "tool_result")) {
                var result_content = json.str(b, "content");
                if (msg_idx < cut.tool_results_before)
                    result_content = try history.compactToolResult(a, result_content);
                try json.push(&content, try json.object(a, .{
                    .type = "tool_result",
                    .tool_use_id = json.str(b, "tool_use_id"),
                    .content = result_content,
                    .is_error = json.boolean(b, "is_error"),
                }));
            } else if (eql(u8, t, "thinking")) {
                // Only replay authentic signed thinking blocks from the same provider/model.
                // Never inject raw internal chain-of-thought as visible `type: "text"`.
                if (same_origin) {
                    const sig_a = json.str(b, "signature");
                    const sig = if (sig_a.len > 0) sig_a else json.str(b, "thinking_signature");
                    if (sig.len > 0) {
                        try json.push(&content, try json.object(a, .{
                            .type = "thinking",
                            .thinking = json.str(b, "thinking"),
                            .signature = sig,
                        }));
                    }
                }
            } else if (eql(u8, t, "redacted_thinking")) {
                const rdata = json.str(b, "data");
                if (same_origin and rdata.len > 0) {
                    try json.push(&content, try json.object(a, .{
                        .type = "redacted_thinking",
                        .data = rdata,
                    }));
                }
            }
        }
        if (json.items(content).len == 0) continue;
        // Guard against consecutive same-role messages if an intermediate assistant
        // message contained only unsigned thinking and was safely omitted.
        if (msgs.array.items.len > 0) {
            const prev_idx = msgs.array.items.len - 1;
            if (eql(u8, json.str(msgs.array.items[prev_idx], "role"), role)) {
                if (msgs.array.items[prev_idx].object.getPtr("content")) |prev_content| {
                    if (prev_content.* == .array) {
                        for (json.items(content)) |item| try json.push(prev_content, item);
                        continue;
                    }
                }
            }
        }
        try json.push(&msgs, try json.object(a, .{ .role = role, .content = content }));
    }
    return msgs;
}

fn buildBody(a: Allocator, req: provider.Request) Allocator.Error![]u8 {
    const model = req.model;
    const max_tok: u32 = if (req.max_tokens > 0) req.max_tokens else @min(model.max_output, 32_000);
    var body = try json.object(a, .{
        .model = model.id,
        .max_tokens = max_tok,
        .stream = true,
    });
    if (req.system.len > 0) {
        var sys_arr = json.emptyArray(a);
        try json.push(&sys_arr, try json.object(a, .{
            .type = "text",
            .text = req.system,
            .cache_control = .{ .type = "ephemeral" },
        }));
        try body.object.put(a, "system", sys_arr);
    }
    const msgs = try buildMessages(a, req);
    // Breakpoints (max 3 <= Anthropic's 4-breakpoint cap):
    // 1. Last static/base tool schema (below)
    // 2. System prompt block (above)
    // 3. Latest user / tool_result content block (here)
    var last_user: ?usize = null;
    for (msgs.array.items, 0..) |m, idx| {
        if (eql(u8, json.str(m, "role"), "user")) last_user = idx;
    }
    if (last_user) |ui| {
        if (msgs.array.items[ui] == .object) {
            if (msgs.array.items[ui].object.getPtr("content")) |c| {
                if (c.* == .array and c.array.items.len > 0) {
                    const last_idx = c.array.items.len - 1;
                    if (c.array.items[last_idx] == .object) {
                        try json.put(a, &c.array.items[last_idx], "cache_control", try ephemeralCacheControl(a));
                    }
                }
            }
        }
    }
    try body.object.put(a, "messages", msgs);
    if (req.tools.len > 0) {
        var tools = json.emptyArray(a);
        for (req.tools) |t| {
            try json.push(&tools, try json.object(a, .{
                .name = json.str(t, "name"),
                .description = json.str(t, "description"),
                .input_schema = json.get(t, "input_schema") orelse try json.object(a, .{ .type = "object", .properties = json.emptyObject() }),
            }));
        }
        const cache_tool_idx = if (req.static_tool_count > 0 and req.static_tool_count <= tools.array.items.len)
            req.static_tool_count - 1
        else
            tools.array.items.len - 1;
        if (tools.array.items[cache_tool_idx] == .object) {
            try json.put(a, &tools.array.items[cache_tool_idx], "cache_control", try ephemeralCacheControl(a));
        }
        try body.object.put(a, "tools", tools);
    }
    if (model.reasoning and req.effort.len > 0 and !eql(u8, req.effort, "off") and !eql(u8, req.effort, "none")) {
        const budget: i64 = if (eql(u8, req.effort, "low") or eql(u8, req.effort, "minimal")) 4096 else if (eql(u8, req.effort, "medium")) 8192 else if (eql(u8, req.effort, "max") or eql(u8, req.effort, "xhigh")) 24000 else 16000;
        const capped = @min(budget, @as(i64, max_tok) - 1024);
        if (capped >= 1024)
            try body.object.put(a, "thinking", try json.object(a, .{ .type = "enabled", .budget_tokens = capped }));
    }
    return json.stringify(a, body);
}

const Block = struct {
    kind: []const u8,
    id: []const u8 = "",
    name: []const u8 = "",
    text: std.ArrayList(u8) = .empty,
    args: std.ArrayList(u8) = .empty,
    signature: std.ArrayList(u8) = .empty,
};

const State = struct {
    gpa: Allocator,
    a: Allocator,
    model: config.Model,
    cb: provider.Callbacks,
    res: provider.Response = .{},
    blocks: std.ArrayList(Block) = .empty,
    stop_reason: []const u8 = "",
    message_stopped: bool = false,
    emitted_delta: bool = false,
    failed: bool = false,

    fn deinit(self: *State) void {
        for (self.blocks.items) |*b| {
            b.text.deinit(self.gpa);
            b.args.deinit(self.gpa);
            b.signature.deinit(self.gpa);
        }
        self.blocks.deinit(self.gpa);
    }

    fn setErr(self: *State, msg: []const u8) void {
        if (self.failed) return;
        self.failed = true;
        self.res.err = self.a.dupe(u8, msg) catch "provider error";
    }

    fn onEvent(self: *State, event: []const u8, data: []const u8) void {
        self.handle(event, data) catch self.setErr("out of memory");
    }

    fn usage(self: *State, u: json.Value) void {
        const ti = json.int(u, "input_tokens");
        const to = json.int(u, "output_tokens");
        if (ti > 0) self.res.tokens_in = ti;
        if (to > 0) self.res.tokens_out = to;
        if (json.int(u, "cache_read_input_tokens") > 0) self.res.cache_read = json.int(u, "cache_read_input_tokens");
        if (json.int(u, "cache_creation_input_tokens") > 0) self.res.cache_write = json.int(u, "cache_creation_input_tokens");
    }

    fn blockAt(self: *State, idx: usize, kind: []const u8, id: []const u8, name: []const u8) !*Block {
        while (self.blocks.items.len <= idx) try self.blocks.append(self.gpa, .{ .kind = "" });
        const b = &self.blocks.items[idx];
        // `kind` may point into the per-event stack buffer; always copy.
        if (b.kind.len == 0 and kind.len > 0) b.kind = try self.a.dupe(u8, kind);
        if (b.id.len == 0 and id.len > 0) b.id = try self.a.dupe(u8, id);
        if (b.name.len == 0 and name.len > 0) b.name = try self.a.dupe(u8, name);
        return b;
    }

    fn handle(self: *State, event: []const u8, data: []const u8) !void {
        if (self.failed) return;
        const trimmed = util.trimSpace(data);
        if (trimmed.len == 0) return;
        var fba_buf: [64 * 1024]u8 = undefined;
        var fba: std.heap.FixedBufferAllocator = .init(&fba_buf);
        const v = json.parseBorrowedOrNull(fba.allocator(), trimmed) orelse (json.parseBorrowedOrNull(self.a, trimmed) orelse return);
        const typ = if (event.len > 0 and !eql(u8, event, "message")) event else json.str(v, "type");
        if (eql(u8, typ, "error")) {
            const err = json.get(v, "error") orelse json.emptyObject();
            self.setErr(try self.a.print("provider error: {s}", .{json.strOr(err, "message", "unknown")}));
            return;
        }
        if (eql(u8, typ, "message_start")) {
            const m = json.get(v, "message") orelse return;
            if (json.str(m, "id").len > 0) self.res.id = try self.a.dupe(u8, json.str(m, "id"));
            if (json.str(m, "model").len > 0) self.res.model = try self.a.dupe(u8, json.str(m, "model"));
            if (json.get(m, "usage")) |u| if (u == .object) self.usage(u);
            // Non-stream body: message with content array.
            for (json.arr(m, "content")) |b| {
                const t = json.str(b, "type");
                if (eql(u8, t, "text")) {
                    const s = json.str(b, "text");
                    try self.blocks.append(self.gpa, .{ .kind = "text", .text = .empty });
                    try self.blocks.items[self.blocks.items.len - 1].text.appendSlice(self.gpa, s);
                    if (s.len > 0) {
                        self.emitted_delta = true;
                        self.cb.text(s);
                    }
                } else if (eql(u8, t, "thinking")) {
                    const s = json.str(b, "thinking");
                    const sig = json.str(b, "signature");
                    try self.blocks.append(self.gpa, .{ .kind = "thinking", .text = .empty, .signature = .empty });
                    try self.blocks.items[self.blocks.items.len - 1].text.appendSlice(self.gpa, s);
                    if (sig.len > 0) try self.blocks.items[self.blocks.items.len - 1].signature.appendSlice(self.gpa, sig);
                    if (s.len > 0) {
                        self.emitted_delta = true;
                        self.cb.thinking(s);
                    }
                } else if (eql(u8, t, "redacted_thinking")) {
                    const rdata = json.str(b, "data");
                    if (rdata.len > 0) {
                        try self.blocks.append(self.gpa, .{ .kind = "redacted_thinking", .signature = .empty });
                        try self.blocks.items[self.blocks.items.len - 1].signature.appendSlice(self.gpa, rdata);
                    }
                } else if (eql(u8, t, "tool_use")) {
                    var bb: Block = .{ .kind = "tool_use", .id = try self.a.dupe(u8, json.str(b, "id")), .name = try self.a.dupe(u8, json.str(b, "name")) };
                    try bb.args.appendSlice(self.gpa, try json.stringify(self.a, json.get(b, "input") orelse json.emptyObject()));
                    try self.blocks.append(self.gpa, bb);
                }
            }
            if (json.str(m, "stop_reason").len > 0) self.stop_reason = try self.a.dupe(u8, json.str(m, "stop_reason"));
            return;
        }
        if (eql(u8, typ, "content_block_start")) {
            const idx: usize = @intCast(@max(json.intOr(v, "index", 0), 0));
            const cb = json.get(v, "content_block") orelse return;
            const t = json.str(cb, "type");
            const b = try self.blockAt(idx, t, json.str(cb, "id"), json.str(cb, "name"));
            if (eql(u8, t, "text")) {
                const s = json.str(cb, "text");
                if (s.len > 0) {
                    try b.text.appendSlice(self.gpa, s);
                    self.emitted_delta = true;
                    self.cb.text(s);
                }
            } else if (eql(u8, t, "thinking")) {
                const s = json.str(cb, "thinking");
                const sig = json.str(cb, "signature");
                if (sig.len > 0) try b.signature.appendSlice(self.gpa, sig);
                if (s.len > 0) {
                    try b.text.appendSlice(self.gpa, s);
                    self.emitted_delta = true;
                    self.cb.thinking(s);
                }
            } else if (eql(u8, t, "redacted_thinking")) {
                const rdata = json.str(cb, "data");
                if (rdata.len > 0) try b.signature.appendSlice(self.gpa, rdata);
            } else if (eql(u8, t, "tool_use")) {
                const init_input = json.get(cb, "input") orelse json.Value.null;
                if (init_input == .object and init_input.object.count() > 0) try b.args.appendSlice(self.gpa, try json.stringify(self.a, init_input));
            }
            return;
        }
        if (eql(u8, typ, "content_block_delta")) {
            const idx: usize = @intCast(@max(json.intOr(v, "index", 0), 0));
            const d = json.get(v, "delta") orelse return;
            const dt = json.str(d, "type");
            const b = try self.blockAt(idx, "", "", "");
            if (eql(u8, dt, "text_delta")) {
                const s = json.str(d, "text");
                try b.text.appendSlice(self.gpa, s);
                if (s.len > 0) {
                    self.emitted_delta = true;
                    self.cb.text(s);
                }
            } else if (eql(u8, dt, "thinking_delta")) {
                const s = json.str(d, "thinking");
                try b.text.appendSlice(self.gpa, s);
                if (s.len > 0) {
                    self.emitted_delta = true;
                    self.cb.thinking(s);
                }
            } else if (eql(u8, dt, "signature_delta")) {
                const sig = json.str(d, "signature");
                if (sig.len > 0) try b.signature.appendSlice(self.gpa, sig);
            } else if (eql(u8, dt, "input_json_delta")) {
                try b.args.appendSlice(self.gpa, json.str(d, "partial_json"));
            }
            return;
        }
        if (eql(u8, typ, "message_delta")) {
            const d = json.get(v, "delta") orelse json.emptyObject();
            if (json.str(d, "stop_reason").len > 0) self.stop_reason = try self.a.dupe(u8, json.str(d, "stop_reason"));
            if (json.get(v, "usage")) |u| if (u == .object) self.usage(u);
            return;
        }
        if (eql(u8, typ, "message_stop")) {
            self.message_stopped = true;
            return;
        }
    }

    fn finish(self: *State, is_plain: bool) void {
        self.res.content = json.emptyArray(self.a);
        self.res.emitted_delta = self.emitted_delta;
        if (self.failed) {
            self.res.termination = .stream_error;
            self.res.retryable = !self.emitted_delta;
            if (self.emitted_delta) {
                self.res.err = self.a.print("stream interrupted after partial output (stream_error): {s}", .{self.res.err}) catch self.res.err;
            }
            return;
        }
        if (!is_plain and !self.message_stopped and self.stop_reason.len == 0) {
            self.res.termination = .stream_error;
            self.res.retryable = !self.emitted_delta;
            self.res.err = if (self.emitted_delta)
                "stream interrupted after partial output (stream_error): upstream closed stream before message_stop"
            else
                "upstream closed stream before message_stop";
            return;
        }
        for (self.blocks.items) |b| {
            if (eql(u8, b.kind, "text") and b.text.items.len > 0) {
                json.push(&self.res.content, provider.textBlock(self.a, self.a.dupe(u8, b.text.items) catch "") catch continue) catch continue;
            } else if (eql(u8, b.kind, "thinking") and (b.text.items.len > 0 or b.signature.items.len > 0)) {
                const th_copy = self.a.dupe(u8, b.text.items) catch "";
                const blk_val = if (b.signature.items.len > 0)
                    (json.object(self.a, .{
                        .type = "thinking",
                        .thinking = th_copy,
                        .signature = self.a.dupe(u8, b.signature.items) catch "",
                    }) catch continue)
                else
                    (json.object(self.a, .{ .type = "thinking", .thinking = th_copy }) catch continue);
                json.push(&self.res.content, blk_val) catch continue;
            } else if (eql(u8, b.kind, "redacted_thinking") and b.signature.items.len > 0) {
                json.push(&self.res.content, json.object(self.a, .{
                    .type = "redacted_thinking",
                    .data = self.a.dupe(u8, b.signature.items) catch "",
                }) catch continue) catch continue;
            } else if (eql(u8, b.kind, "tool_use")) {
                var input: json.Value = json.emptyObject();
                if (b.args.items.len > 0) input = json.parse(self.a, b.args.items) catch json.emptyObject();
                json.push(&self.res.content, provider.toolUseBlock(self.a, b.id, b.name, input) catch continue) catch continue;
            }
        }
        const sr = self.stop_reason;
        self.res.stop_reason = if (eql(u8, sr, "tool_use")) "tool_use" else if (eql(u8, sr, "max_tokens")) "max_tokens" else if (eql(u8, sr, "refusal")) "refusal" else "end_turn";
        if (self.res.cost_usd == 0) self.res.cost_usd = self.model.cost(self.res.tokens_in, self.res.cache_read, self.res.tokens_out);
    }
};

pub fn complete(http: *http_mod.Http, a: Allocator, req: provider.Request, cb: provider.Callbacks) provider.Response {
    const body = buildBody(a, req) catch return .{ .err = "out of memory" };
    const base = std.mem.trimEnd(u8, req.model.base_url, "/");
    const url = a.print("{s}/v1/messages", .{base}) catch return .{ .err = "out of memory" };
    const headers = [_]http_mod.Header{
        .{ .name = "content-type", .value = "application/json" },
        .{ .name = "accept", .value = "text/event-stream" },
        .{ .name = "x-api-key", .value = req.model.api_key },
        .{ .name = "anthropic-version", .value = "2023-06-01" },
    };
    var st: State = .{ .gpa = std.heap.c_allocator, .a = a, .model = req.model, .cb = cb };
    defer st.deinit();
    const stream = http.postSseWithTimeouts(a, url, &headers, body, .init(&st, State.onEvent), req.cancel, req.timeouts);
    if (!stream.ok()) {
        const base_err = http_mod.Stream.errorMessage(a, stream) catch "request failed";
        st.res.status = stream.status;
        st.res.termination = stream.termination;
        st.res.emitted_delta = st.emitted_delta;
        if (st.emitted_delta and !stream.cancelled and stream.termination != .cancelled) {
            st.res.retryable = false;
            st.res.err = a.print("stream interrupted after partial output ({s}): {s}", .{ @tagName(stream.termination), base_err }) catch base_err;
        } else {
            st.res.retryable = stream.retryable();
            st.res.err = base_err;
        }
        st.res.content = json.emptyArray(a);
        return st.res;
    }
    st.finish(stream.plain);
    return st.res;
}

test "anthropic serializes base64 image block when vision enabled and degrades when disabled" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var msgs = json.emptyArray(a);
    try json.push(&msgs, try json.object(a, .{ .role = "user", .content = .{
        .{ .type = "text", .text = "inspect" },
        .{ .type = "image", .media_type = "image/png", .data = "iVBORw0KGgo=" },
    } }));
    const m_vis: config.Model = .{ .provider = "anthropic", .id = "claude-sonnet-5-5", .base_url = "https://api.anthropic.com", .wire = .anthropic, .api_key = "k", .vision = true };
    const b1 = try buildBody(a, .{ .model = m_vis, .system = "s", .messages = msgs.array.items });
    try std.testing.expect(std.mem.find(u8, b1, "\"type\":\"image\"") != null);
    try std.testing.expect(std.mem.find(u8, b1, "\"media_type\":\"image/png\"") != null);
    try std.testing.expect(std.mem.find(u8, b1, "\"cache_control\":{\"type\":\"ephemeral\"}") != null);

    const m_novis: config.Model = .{ .provider = "anthropic", .id = "text-only", .base_url = "https://api.anthropic.com", .wire = .anthropic, .api_key = "k", .vision = false };
    const b2 = try buildBody(a, .{ .model = m_novis, .system = "s", .messages = msgs.array.items });
    try std.testing.expect(std.mem.find(u8, b2, "\"type\":\"image\"") == null);
    try std.testing.expect(std.mem.find(u8, b2, "image omitted") != null);
}

test "anthropic replays signed thinking, omits unsigned thinking without text leak, and places cache_control on static tools" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const model: config.Model = .{
        .provider = "anthropic",
        .id = "claude-sonnet-5-5",
        .base_url = "https://api.anthropic.com",
        .wire = .anthropic,
        .api_key = "k",
        .reasoning = true,
    };

    // Stream signature_delta + thinking_delta and verify State preserves signature.
    var st: State = .{ .gpa = std.testing.allocator, .a = a, .model = model, .cb = .{} };
    defer st.deinit();
    st.onEvent("message_start", "{\"type\":\"message_start\",\"message\":{\"id\":\"m1\",\"model\":\"claude-sonnet-5-5\"}}");
    st.onEvent("content_block_start", "{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"thinking\",\"thinking\":\"\"}}");
    st.onEvent("content_block_delta", "{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"thinking_delta\",\"thinking\":\"secret plan\"}}");
    st.onEvent("content_block_delta", "{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"signature_delta\",\"signature\":\"sig_abc123\"}}");
    st.onEvent("content_block_start", "{\"type\":\"content_block_start\",\"index\":1,\"content_block\":{\"type\":\"text\",\"text\":\"visible answer\"}}");
    st.onEvent("message_delta", "{\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"}}");
    st.onEvent("message_stop", "{\"type\":\"message_stop\"}");
    st.finish(false);
    const streamed_blocks = st.res.blocks();
    try std.testing.expectEqual(@as(usize, 2), streamed_blocks.len);
    try std.testing.expectEqualStrings("thinking", json.str(streamed_blocks[0], "type"));
    try std.testing.expectEqualStrings("sig_abc123", json.str(streamed_blocks[0], "signature"));

    // Build messages with:
    // 1. User prompt
    // 2. Assistant with ONLY unsigned thinking (must NOT leak as text AND must not leave adjacent user roles unmerged)
    // 3. Follow-up user prompt
    // 4. Signed assistant thinking + tool_use from same provider/model (MUST replay as type="thinking" with signature)
    // 5. Foreign-provider assistant thinking (MUST NOT replay)
    // 6. Tool result
    var msgs = json.emptyArray(a);
    try json.push(&msgs, try json.object(a, .{ .role = "user", .content = .{.{ .type = "text", .text = "u1" }} }));
    try json.push(&msgs, try json.object(a, .{ .role = "assistant", .content = .{
        .{ .type = "thinking", .thinking = "UNSIGNED_INTERNAL_COT" },
    } }));
    try json.push(&msgs, try json.object(a, .{ .role = "user", .content = .{.{ .type = "text", .text = "u2" }} }));
    try json.push(&msgs, try json.object(a, .{ .role = "assistant", .provider = "anthropic", .model = "claude-sonnet-5-5", .content = .{
        .{ .type = "thinking", .thinking = "SIGNED_COT", .signature = "sig_valid" },
        .{ .type = "thinking", .thinking = "UNSIGNED_SIBLING_COT" },
        .{ .type = "tool_use", .id = "t1", .name = "read", .input = .{ .path = "a.zig" } },
    } }));
    try json.push(&msgs, try json.object(a, .{ .role = "user", .content = .{
        .{ .type = "tool_result", .tool_use_id = "t1", .content = "ok", .is_error = false },
    } }));

    const tools_list = [_]json.Value{
        try json.object(a, .{ .name = "read", .description = "Read", .input_schema = .{ .type = "object" } }),
        try json.object(a, .{ .name = "write", .description = "Write", .input_schema = .{ .type = "object" } }),
        try json.object(a, .{ .name = "bash_output", .description = "Dynamic bg", .input_schema = .{ .type = "object" } }),
    };
    const body = try buildBody(a, .{
        .model = model,
        .system = "system prompt",
        .messages = msgs.array.items,
        .tools = &tools_list,
        .static_tool_count = 2,
        .effort = "high",
    });
    // Raw unsigned CoT never leaks into the request!
    try std.testing.expect(std.mem.find(u8, body, "UNSIGNED_INTERNAL_COT") == null);
    try std.testing.expect(std.mem.find(u8, body, "UNSIGNED_SIBLING_COT") == null);

    const parsed = try json.parse(a, body);
    const wire_msgs = json.arr(parsed, "messages");
    // u1 and u2 were merged into one user turn when the unsigned-thinking-only assistant turn was dropped.
    try std.testing.expectEqual(@as(usize, 3), wire_msgs.len);
    try std.testing.expectEqualStrings("user", json.str(wire_msgs[0], "role"));
    try std.testing.expectEqual(@as(usize, 2), json.arr(wire_msgs[0], "content").len);
    try std.testing.expectEqualStrings("assistant", json.str(wire_msgs[1], "role"));
    const asst_c = json.arr(wire_msgs[1], "content");
    try std.testing.expectEqual(@as(usize, 2), asst_c.len);
    try std.testing.expectEqualStrings("thinking", json.str(asst_c[0], "type"));
    try std.testing.expectEqualStrings("SIGNED_COT", json.str(asst_c[0], "thinking"));
    try std.testing.expectEqualStrings("sig_valid", json.str(asst_c[0], "signature"));

    // Cache control breakpoints: system[0], tools[1] (last static tool, index 1), and last user block (wire_msgs[2]).
    const wire_tools = json.arr(parsed, "tools");
    try std.testing.expect(json.get(wire_tools[0], "cache_control") == null);
    try std.testing.expect(json.get(wire_tools[1], "cache_control") != null);
    try std.testing.expect(json.get(wire_tools[2], "cache_control") == null);
    const last_u_c = json.arr(wire_msgs[2], "content");
    try std.testing.expect(json.get(last_u_c[last_u_c.len - 1], "cache_control") != null);
}
