//! OpenAI Responses API wire adapter (streaming SSE + plain-JSON fallback).
//! Selected via `--wire responses` or `wire: "responses"` on a custom provider (or any provider/URL
//! with `wire = .responses`). Supports function-call argument streaming,
//! output-text and reasoning-summary deltas, images, and reasoning effort.

const std = @import("std");
const Allocator = std.mem.Allocator;
const json = @import("../support/json.zig");
const util = @import("../support/util.zig");
const provider = @import("provider.zig");
const history = @import("history.zig");
const http_mod = @import("http.zig");
const config = @import("config.zig");

const eql = std.mem.eql;
const max_tool_calls: usize = 256;
const max_args_bytes: usize = 8 << 20;

fn buildInput(a: Allocator, req: provider.Request) Allocator.Error!json.Value {
    var input = json.emptyArray(a);
    const cut = history.resolveCutoffs(req.messages, req.history_policy);
    for (req.messages, 0..) |msg, msg_idx| {
        const role = json.str(msg, "role");
        const blocks = json.arr(msg, "content");
        if (eql(u8, role, "assistant")) {
            var text: std.ArrayList(u8) = .empty;
            var saw_text = false;
            for (blocks) |b| {
                const t = json.str(b, "type");
                if (eql(u8, t, "text")) {
                    if (saw_text) try text.appendSlice(a, "\n\n");
                    try text.appendSlice(a, json.str(b, "text"));
                    saw_text = true;
                }
            }
            if (text.items.len > 0) {
                var content = json.emptyArray(a);
                try json.push(&content, try json.object(a, .{ .type = "output_text", .text = try a.dupe(u8, text.items) }));
                try json.push(&input, try json.object(a, .{
                    .type = "message",
                    .role = "assistant",
                    .content = content,
                }));
            }
            for (blocks) |b| {
                if (!eql(u8, json.str(b, "type"), "tool_use")) continue;
                const raw_inp = json.get(b, "input") orelse json.emptyObject();
                const inp = if (msg_idx < cut.tool_args_before)
                    try history.compactToolInput(a, json.str(b, "name"), raw_inp)
                else
                    raw_inp;
                try json.push(&input, try json.object(a, .{
                    .type = "function_call",
                    .call_id = json.str(b, "id"),
                    .name = json.str(b, "name"),
                    .arguments = try json.stringify(a, inp),
                }));
            }
        } else {
            // Tool results become function_call_output items; text/images form a user message.
            var parts = json.emptyArray(a);
            for (blocks) |b| {
                const t = json.str(b, "type");
                if (eql(u8, t, "tool_result")) {
                    var content = json.str(b, "content");
                    if (msg_idx < cut.tool_results_before)
                        content = try history.compactToolResult(a, content);
                    if (json.boolean(b, "is_error")) content = try a.print("[tool error]\n{s}", .{content});
                    try json.push(&input, try json.object(a, .{
                        .type = "function_call_output",
                        .call_id = json.str(b, "tool_use_id"),
                        .output = content,
                    }));
                } else if (eql(u8, t, "text")) {
                    const s = json.str(b, "text");
                    if (s.len > 0) {
                        try json.push(&parts, try json.object(a, .{ .type = "input_text", .text = s }));
                    }
                } else if (eql(u8, t, "image")) {
                    const mime = json.strOr(b, "media_type", "image/png");
                    const data = json.str(b, "data");
                    if (req.model.vision and data.len > 0) {
                        const data_url = try a.print("data:{s};base64,{s}", .{ mime, data });
                        try json.push(&parts, try json.object(a, .{
                            .type = "input_image",
                            .image_url = data_url,
                        }));
                    } else {
                        try json.push(&parts, try json.object(a, .{
                            .type = "input_text",
                            .text = try a.print("[image omitted: model {s} does not support image input ({s})]", .{ req.model.id, mime }),
                        }));
                    }
                }
            }
            if (json.items(parts).len > 0) {
                try json.push(&input, try json.object(a, .{
                    .type = "message",
                    .role = "user",
                    .content = parts,
                }));
            }
        }
    }
    return input;
}

fn buildBody(a: Allocator, req: provider.Request) Allocator.Error![]u8 {
    const model = req.model;
    var body = try json.object(a, .{ .model = model.id, .stream = true });
    if (req.system.len > 0) try body.object.put(a, "instructions", .{ .string = req.system });
    try body.object.put(a, "input", try buildInput(a, req));
    const max_tok: u32 = if (req.max_tokens > 0) req.max_tokens else model.max_output;
    const cap_tok: u32 = if (model.max_output > 0) @min(max_tok, model.max_output) else max_tok;
    if (cap_tok > 0) try body.object.put(a, "max_output_tokens", .{ .integer = cap_tok });
    if (req.tools.len > 0) {
        var tools = json.emptyArray(a);
        for (req.tools) |t| {
            try json.push(&tools, try json.object(a, .{
                .type = "function",
                .name = json.str(t, "name"),
                .description = json.str(t, "description"),
                .parameters = json.get(t, "input_schema") orelse try json.object(a, .{ .type = "object", .properties = json.emptyObject() }),
            }));
        }
        try body.object.put(a, "tools", tools);
    }
    if (model.reasoning and req.effort.len > 0 and !eql(u8, req.effort, "off") and !eql(u8, req.effort, "none")) {
        const mapped: []const u8 = if (eql(u8, req.effort, "minimal"))
            "minimal"
        else if (eql(u8, req.effort, "low"))
            "low"
        else if (eql(u8, req.effort, "medium"))
            "medium"
        else
            "high";
        try body.object.put(a, "reasoning", try json.object(a, .{ .effort = mapped }));
    }
    return json.stringify(a, body);
}

const PendingCall = struct {
    item_id: []const u8 = "",
    call_id: []const u8 = "",
    name: []const u8 = "",
    out_index: i64 = -1,
    args: std.ArrayList(u8) = .empty,

    fn deinit(self: *PendingCall, gpa: Allocator) void {
        self.args.deinit(gpa);
    }
};

const State = struct {
    gpa: Allocator,
    a: Allocator,
    model: config.Model,
    cb: provider.Callbacks,
    res: provider.Response = .{},
    text: std.ArrayList(u8) = .empty,
    thinking: std.ArrayList(u8) = .empty,
    calls: std.ArrayList(PendingCall) = .empty,
    status: []const u8 = "",
    incomplete_reason: []const u8 = "",
    completed: bool = false,
    failed: bool = false,
    emitted_delta: bool = false,

    fn deinit(self: *State) void {
        self.text.deinit(self.gpa);
        self.thinking.deinit(self.gpa);
        for (self.calls.items) |*c| c.deinit(self.gpa);
        self.calls.deinit(self.gpa);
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
        if (json.get(u, "input_tokens_details")) |d| {
            if (d == .object) {
                const c = json.int(d, "cached_tokens");
                if (c > 0) self.res.cache_read = c;
            }
        }
    }

    fn findCall(self: *State, item_id: []const u8, out_index: i64) ?*PendingCall {
        if (item_id.len > 0) {
            for (self.calls.items) |*c| if (eql(u8, c.item_id, item_id)) return c;
        }
        if (out_index >= 0) {
            for (self.calls.items) |*c| if (c.out_index == out_index) return c;
        }
        return null;
    }

    fn upsertCall(self: *State, item_id: []const u8, call_id: []const u8, name: []const u8, out_index: i64) !*PendingCall {
        if (self.calls.items.len >= max_tool_calls) {
            self.setErr("too many tool calls in one response");
            return error.TooManyCalls;
        }
        if (self.findCall(item_id, out_index)) |c| {
            if (c.item_id.len == 0 and item_id.len > 0) c.item_id = try self.a.dupe(u8, item_id);
            if (c.call_id.len == 0 and call_id.len > 0) c.call_id = try self.a.dupe(u8, call_id);
            if (c.name.len == 0 and name.len > 0) c.name = try self.a.dupe(u8, name);
            if (c.out_index < 0 and out_index >= 0) c.out_index = out_index;
            return c;
        }
        try self.calls.append(self.gpa, .{
            .item_id = try self.a.dupe(u8, item_id),
            .call_id = try self.a.dupe(u8, call_id),
            .name = try self.a.dupe(u8, name),
            .out_index = out_index,
        });
        return &self.calls.items[self.calls.items.len - 1];
    }

    fn appendArgs(self: *State, call: *PendingCall, frag: []const u8) !void {
        if (frag.len == 0) return;
        if (call.args.items.len + frag.len > max_args_bytes) {
            self.setErr("tool call arguments exceed 8 MiB");
            return error.ArgsTooLarge;
        }
        try call.args.appendSlice(self.gpa, frag);
    }

    /// Applies a response object (from `response.completed`, `response.incomplete`,
    /// or a plain non-SSE JSON body). When `emit_fallback` is true and no text /
    /// thinking deltas were streamed, emits the complete text/thinking once.
    fn applyResponse(self: *State, r: json.Value, emit_fallback: bool) !void {
        if (json.str(r, "id").len > 0) self.res.id = try self.a.dupe(u8, json.str(r, "id"));
        if (json.str(r, "model").len > 0) self.res.model = try self.a.dupe(u8, json.str(r, "model"));
        const st = json.str(r, "status");
        if (st.len > 0) self.status = try self.a.dupe(u8, st);
        if (json.get(r, "incomplete_details")) |inc| {
            if (inc == .object and json.str(inc, "reason").len > 0) {
                self.incomplete_reason = try self.a.dupe(u8, json.str(inc, "reason"));
            }
        }
        if (json.get(r, "usage")) |u| if (u == .object) self.usage(u);

        var fallback_text: std.ArrayList(u8) = .empty;
        defer fallback_text.deinit(self.gpa);
        var fallback_think: std.ArrayList(u8) = .empty;
        defer fallback_think.deinit(self.gpa);

        for (json.arr(r, "output"), 0..) |item, idx| {
            const it = json.str(item, "type");
            if (eql(u8, it, "message")) {
                for (json.arr(item, "content")) |part| {
                    const pt = json.str(part, "type");
                    if (eql(u8, pt, "output_text")) {
                        const s = json.str(part, "text");
                        if (s.len > 0) try fallback_text.appendSlice(self.gpa, s);
                    } else if (eql(u8, pt, "refusal")) {
                        const s = json.str(part, "refusal");
                        if (s.len > 0) try fallback_text.appendSlice(self.gpa, s);
                    }
                }
            } else if (eql(u8, it, "reasoning")) {
                for (json.arr(item, "summary")) |part| {
                    const s = json.str(part, "text");
                    if (s.len > 0) try fallback_think.appendSlice(self.gpa, s);
                }
                for (json.arr(item, "content")) |part| {
                    const s = json.str(part, "text");
                    if (s.len > 0) try fallback_think.appendSlice(self.gpa, s);
                }
            } else if (eql(u8, it, "function_call")) {
                const out_idx: i64 = @intCast(idx);
                const call = self.upsertCall(json.str(item, "id"), json.str(item, "call_id"), json.str(item, "name"), out_idx) catch |e| switch (e) {
                    error.TooManyCalls => return,
                    error.OutOfMemory => return error.OutOfMemory,
                };
                if (call.args.items.len == 0) try self.appendArgs(call, json.str(item, "arguments"));
            }
        }
        if (fallback_think.items.len > 0 and self.thinking.items.len == 0) {
            try self.thinking.appendSlice(self.gpa, fallback_think.items);
            if (emit_fallback) {
                self.emitted_delta = true;
                self.cb.thinking(self.a.dupe(u8, fallback_think.items) catch "");
            }
        }
        if (fallback_text.items.len > 0 and self.text.items.len == 0) {
            try self.text.appendSlice(self.gpa, fallback_text.items);
            if (emit_fallback) {
                self.emitted_delta = true;
                self.cb.text(self.a.dupe(u8, fallback_text.items) catch "");
            }
        }
    }

    fn handle(self: *State, event: []const u8, data: []const u8) !void {
        if (self.failed) return;
        const trimmed = util.trimSpace(data);
        if (trimmed.len == 0) return;
        if (eql(u8, trimmed, "[DONE]")) return;
        var fba_buf: [64 * 1024]u8 = undefined;
        var fba: std.heap.FixedBufferAllocator = .init(&fba_buf);
        const v = json.parseBorrowedOrNull(fba.allocator(), trimmed) orelse
            (json.parseBorrowedOrNull(self.a, trimmed) orelse return);
        const typ0 = if (event.len > 0 and !eql(u8, event, "message")) event else json.str(v, "type");
        const typ = if (typ0.len > 0) typ0 else "response.completed";

        if (eql(u8, typ, "error") or eql(u8, typ, "response.error")) {
            const e = json.get(v, "error") orelse v;
            const msg = json.strOr(e, "message", json.strOr(v, "message", "unknown"));
            self.setErr(try self.a.print("provider error: {s}", .{msg}));
            return;
        }
        if (eql(u8, typ, "response.failed")) {
            const r = json.get(v, "response") orelse json.emptyObject();
            const e = json.get(r, "error") orelse json.emptyObject();
            const msg = json.strOr(e, "message", "response failed");
            try self.applyResponse(r, true);
            self.setErr(try self.a.print("provider error: {s}", .{msg}));
            return;
        }
        if (eql(u8, typ, "response.created") or eql(u8, typ, "response.in_progress") or eql(u8, typ, "response.queued")) {
            if (json.get(v, "response")) |r| {
                if (r == .object) {
                    if (json.str(r, "id").len > 0) self.res.id = try self.a.dupe(u8, json.str(r, "id"));
                    if (json.str(r, "model").len > 0) self.res.model = try self.a.dupe(u8, json.str(r, "model"));
                }
            }
            return;
        }
        if (eql(u8, typ, "response.output_item.added") or eql(u8, typ, "response.output_item.done")) {
            const item = json.get(v, "item") orelse return;
            if (!eql(u8, json.str(item, "type"), "function_call")) return;
            const out_idx = json.intOr(v, "output_index", -1);
            const call = self.upsertCall(json.str(item, "id"), json.str(item, "call_id"), json.str(item, "name"), out_idx) catch |e| switch (e) {
                error.TooManyCalls => return,
                error.OutOfMemory => return error.OutOfMemory,
            };
            if (call.args.items.len == 0) {
                const a_str = json.str(item, "arguments");
                if (a_str.len > 0) try self.appendArgs(call, a_str);
            }
            return;
        }
        if (eql(u8, typ, "response.output_text.delta")) {
            const s = json.str(v, "delta");
            if (s.len > 0) {
                try self.text.appendSlice(self.gpa, s);
                self.emitted_delta = true;
                self.cb.text(s);
            }
            return;
        }
        if (eql(u8, typ, "response.reasoning_summary_text.delta") or eql(u8, typ, "response.reasoning_text.delta")) {
            const s = json.str(v, "delta");
            if (s.len > 0) {
                try self.thinking.appendSlice(self.gpa, s);
                self.emitted_delta = true;
                self.cb.thinking(s);
            }
            return;
        }
        if (eql(u8, typ, "response.function_call_arguments.delta")) {
            const item_id = json.str(v, "item_id");
            const out_idx = json.intOr(v, "output_index", -1);
            var call: ?*PendingCall = self.findCall(item_id, out_idx);
            if (call == null and item_id.len > 0) {
                call = self.upsertCall(item_id, "", "", out_idx) catch |e| switch (e) {
                    error.TooManyCalls => return,
                    error.OutOfMemory => return error.OutOfMemory,
                };
            }
            if (call == null and item_id.len == 0 and out_idx < 0 and self.calls.items.len > 0) {
                call = &self.calls.items[self.calls.items.len - 1];
            }
            if (call) |c| try self.appendArgs(c, json.str(v, "delta"));
            return;
        }
        if (eql(u8, typ, "response.function_call_arguments.done")) {
            const item_id = json.str(v, "item_id");
            const out_idx = json.intOr(v, "output_index", -1);
            const call = self.findCall(item_id, out_idx) orelse return;
            if (call.args.items.len == 0) try self.appendArgs(call, json.str(v, "arguments"));
            return;
        }
        if (eql(u8, typ, "response.completed") or eql(u8, typ, "response.incomplete") or eql(u8, typ, "response.done")) {
            const r = json.get(v, "response") orelse v;
            if (r == .object) try self.applyResponse(r, true);
            self.completed = true;
            return;
        }
    }

    fn finish(self: *State, is_plain: bool) void {
        self.res.emitted_delta = self.emitted_delta;
        if (self.failed) {
            self.res.content = json.emptyArray(self.a);
            self.res.termination = .stream_error;
            self.res.retryable = !self.emitted_delta;
            if (self.emitted_delta) {
                self.res.err = self.a.print("stream interrupted after partial output (stream_error): {s}", .{self.res.err}) catch self.res.err;
            }
            return;
        }
        if (!is_plain and !self.completed) {
            self.res.content = json.emptyArray(self.a);
            self.res.termination = .stream_error;
            self.res.retryable = !self.emitted_delta;
            self.res.err = if (self.emitted_delta)
                "stream interrupted after partial output (stream_error): upstream closed stream before response.completed"
            else
                "upstream closed stream before response.completed";
            return;
        }
        self.res.content = json.emptyArray(self.a);
        if (self.thinking.items.len > 0) {
            json.push(&self.res.content, json.object(self.a, .{
                .type = "thinking",
                .thinking = self.a.dupe(u8, self.thinking.items) catch "",
            }) catch return) catch {};
        }
        if (self.text.items.len > 0) {
            json.push(&self.res.content, provider.textBlock(self.a, self.a.dupe(u8, self.text.items) catch "") catch return) catch return;
        }
        var n_calls: usize = 0;
        for (self.calls.items, 0..) |pc, i| {
            if (pc.name.len == 0) continue;
            const id = if (pc.call_id.len > 0) pc.call_id else (self.a.print("call_{d}", .{i}) catch continue);
            var input: json.Value = json.emptyObject();
            if (pc.args.items.len > 0) {
                input = json.parse(self.a, pc.args.items) catch blk: {
                    break :blk json.object(self.a, .{ ._parse_error = "tool arguments were not valid JSON", ._raw = self.a.dupe(u8, pc.args.items) catch "" }) catch json.emptyObject();
                };
                if (input != .object) {
                    input = json.object(self.a, .{ ._parse_error = "tool arguments must be a JSON object", ._raw = pc.args.items }) catch json.emptyObject();
                }
            }
            json.push(&self.res.content, provider.toolUseBlock(self.a, id, pc.name, input) catch continue) catch continue;
            n_calls += 1;
        }
        if (n_calls > 0) {
            self.res.stop_reason = "tool_use";
        } else if (eql(u8, self.status, "incomplete") or eql(u8, self.incomplete_reason, "max_output_tokens")) {
            self.res.stop_reason = "max_tokens";
        } else {
            self.res.stop_reason = "end_turn";
        }
        if (self.res.cost_usd == 0) self.res.cost_usd = self.model.cost(self.res.tokens_in, self.res.cache_read, self.res.tokens_out);
    }
};

pub fn complete(http: *http_mod.Http, a: Allocator, req: provider.Request, cb: provider.Callbacks) provider.Response {
    const body = buildBody(a, req) catch return .{ .err = "out of memory" };
    const base = std.mem.trimEnd(u8, req.model.base_url, "/");
    const url = a.print("{s}/responses", .{base}) catch return .{ .err = "out of memory" };
    const auth = a.print("Bearer {s}", .{req.model.api_key}) catch return .{ .err = "out of memory" };
    const headers = [_]http_mod.Header{
        .{ .name = "content-type", .value = "application/json" },
        .{ .name = "accept", .value = "text/event-stream" },
        .{ .name = "authorization", .value = auth },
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

test "responses serializes input items, tools, images, and reasoning effort" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var msgs = json.emptyArray(a);
    try json.push(&msgs, try json.object(a, .{ .role = "user", .content = .{
        .{ .type = "text", .text = "look" },
        .{ .type = "image", .media_type = "image/png", .data = "iVBORw0KGgo=" },
    } }));
    try json.push(&msgs, try json.object(a, .{ .role = "assistant", .content = .{
        .{ .type = "text", .text = "calling" },
        .{ .type = "tool_use", .id = "call_1", .name = "read", .input = .{ .path = "a.txt" } },
    } }));
    try json.push(&msgs, try json.object(a, .{ .role = "user", .content = .{
        .{ .type = "tool_result", .tool_use_id = "call_1", .content = "file text", .is_error = false },
    } }));
    const m_vis: config.Model = .{ .provider = "openai-responses", .id = "gpt-5", .base_url = "https://api.openai.com/v1", .wire = .responses, .api_key = "k", .vision = true, .reasoning = true, .max_output = 32768 };
    const req: provider.Request = .{
        .model = m_vis,
        .system = "sys",
        .messages = msgs.array.items,
        .tools = &.{try json.object(a, .{ .name = "read", .description = "Read", .input_schema = .{ .type = "object" } })},
        .effort = "high",
    };
    const body = try buildBody(a, req);
    const v = try json.parse(a, body);
    try std.testing.expectEqualStrings("sys", json.str(v, "instructions"));
    try std.testing.expectEqualStrings("high", json.str(json.get(v, "reasoning").?, "effort"));
    const input = json.arr(v, "input");
    try std.testing.expectEqual(@as(usize, 4), input.len);
    try std.testing.expectEqualStrings("message", json.str(input[0], "type"));
    try std.testing.expectEqualStrings("input_image", json.str(json.arr(input[0], "content")[1], "type"));
    try std.testing.expectEqualStrings("message", json.str(input[1], "type"));
    try std.testing.expectEqualStrings("output_text", json.str(json.arr(input[1], "content")[0], "type"));
    try std.testing.expectEqualStrings("function_call", json.str(input[2], "type"));
    try std.testing.expectEqualStrings("call_1", json.str(input[2], "call_id"));
    try std.testing.expectEqualStrings("function_call_output", json.str(input[3], "type"));
    try std.testing.expectEqualStrings("function", json.str(json.arr(v, "tools")[0], "type"));

    const m_novis: config.Model = .{ .provider = "openai-responses", .id = "text-only", .base_url = "https://api.openai.com/v1", .wire = .responses, .api_key = "k", .vision = false };
    const b2 = try buildBody(a, .{ .model = m_novis, .system = "s", .messages = msgs.array.items[0..1] });
    try std.testing.expect(std.mem.find(u8, b2, "\"input_image\"") == null);
    try std.testing.expect(std.mem.find(u8, b2, "image omitted") != null);
}
