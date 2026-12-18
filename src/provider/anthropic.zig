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

fn buildMessages(a: Allocator, req: provider.Request) Allocator.Error!json.Value {
    var msgs = json.emptyArray(a);
    const cut = history.cutoffs(req.messages);
    for (req.messages, 0..) |msg, msg_idx| {
        const role = json.str(msg, "role");
        var content = json.emptyArray(a);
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
                // Opaque signatures are not portable between providers; replay
                // the visible reasoning as plain text only when non-empty.
                const th = json.str(b, "thinking");
                if (th.len > 0 and eql(u8, role, "assistant"))
                    try json.push(&content, try json.object(a, .{ .type = "text", .text = th }));
            }
        }
        if (json.items(content).len == 0) continue;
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
        .system = .{.{ .type = "text", .text = req.system, .cache_control = .{ .type = "ephemeral" } }},
    });
    const msgs = try buildMessages(a, req);
    // Cache the conversation prefix up to the latest user turn (second breakpoint;
    // the system block above is the first). Breakpoints are capped at four.
    var last_user: ?usize = null;
    for (msgs.array.items, 0..) |m, idx| {
        if (eql(u8, json.str(m, "role"), "user")) last_user = idx;
    }
    if (last_user) |ui| {
        if (msgs.array.items[ui] == .object) {
            if (json.get(msgs.array.items[ui], "content")) |c| {
                if (c == .array and c.array.items.len > 0) {
                    const last_idx = c.array.items.len - 1;
                    if (c.array.items[last_idx] == .object) {
                        json.put(a, &c.array.items[last_idx], "cache_control", .{ .object = blk: {
                            var o = json.emptyObject();
                            json.put(a, &o, "type", .{ .string = "ephemeral" }) catch {};
                            break :blk o.object;
                        } }) catch {};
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
                    try self.blocks.append(self.gpa, .{ .kind = "thinking", .text = .empty });
                    try self.blocks.items[self.blocks.items.len - 1].text.appendSlice(self.gpa, s);
                    if (s.len > 0) {
                        self.emitted_delta = true;
                        self.cb.thinking(s);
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
                if (s.len > 0) {
                    try b.text.appendSlice(self.gpa, s);
                    self.emitted_delta = true;
                    self.cb.thinking(s);
                }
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
            } else if (eql(u8, b.kind, "thinking") and b.text.items.len > 0) {
                json.push(&self.res.content, json.object(self.a, .{ .type = "thinking", .thinking = self.a.dupe(u8, b.text.items) catch "" }) catch continue) catch continue;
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
