//! OpenAI Chat Completions wire adapter (DeepSeek, OpenAI, OpenRouter,
//! Gemini OpenAI-compatible, and other compatible servers). Streaming SSE with
//! tool calls, reasoning deltas, and a plain-JSON fallback.

const std = @import("std");
const Allocator = std.mem.Allocator;
const json = @import("../support/json.zig");
const util = @import("../support/util.zig");
const sse = @import("sse.zig");
const provider = @import("provider.zig");
const history = @import("history.zig");
const http_mod = @import("http.zig");

const eql = std.mem.eql;

fn effectiveEffort(effort: []const u8, provider_name: []const u8) []const u8 {
    if (effort.len == 0) return "";
    if (eql(u8, provider_name, "deepseek")) {
        if (eql(u8, effort, "off") or eql(u8, effort, "none")) return "off";
        if (eql(u8, effort, "minimal") or eql(u8, effort, "low")) return "low";
        if (eql(u8, effort, "xhigh") or eql(u8, effort, "max")) return "max";
        if (eql(u8, effort, "medium")) return "high";
        return "high";
    }
    if (eql(u8, effort, "xhigh") or eql(u8, effort, "max")) return "high";
    return effort;
}

fn buildMessages(a: Allocator, req: provider.Request) Allocator.Error!json.Value {
    var msgs = json.emptyArray(a);
    try json.push(&msgs, try json.object(a, .{ .role = "system", .content = req.system }));
    const cut = history.resolveCutoffs(req.messages, req.history_policy);
    // DeepSeek Chat Completions requires reasoning_content on tool-calling assistant turns.
    const replay = req.tools.len > 0 and eql(u8, req.model.provider, "deepseek");
    const eff = effectiveEffort(req.effort, req.model.provider);
    const deepseek_thinking_on = replay and eff.len > 0 and !eql(u8, eff, "off");
    for (req.messages, 0..) |msg, msg_idx| {
        const role = json.str(msg, "role");
        const blocks = json.arr(msg, "content");
        if (eql(u8, role, "assistant")) {
            var text: std.ArrayList(u8) = .empty;
            var reasoning: std.ArrayList(u8) = .empty;
            var calls = json.emptyArray(a);
            const is_deepseek_msg = eql(u8, json.str(msg, "provider"), "deepseek");
            for (blocks) |b| {
                const t = json.str(b, "type");
                if (eql(u8, t, "text")) {
                    try text.appendSlice(a, json.str(b, "text"));
                } else if (replay and eql(u8, t, "thinking") and is_deepseek_msg) {
                    try reasoning.appendSlice(a, json.str(b, "thinking"));
                } else if (eql(u8, t, "tool_use")) {
                    const raw_input = json.get(b, "input") orelse json.emptyObject();
                    const input = if (msg_idx < cut.tool_args_before)
                        try history.compactToolInput(a, json.str(b, "name"), raw_input)
                    else
                        raw_input;
                    try json.push(&calls, try json.object(a, .{
                        .id = json.str(b, "id"),
                        .type = "function",
                        .function = .{
                            .name = json.str(b, "name"),
                            .arguments = try json.stringify(a, input),
                        },
                    }));
                }
            }
            const has_calls = json.items(calls).len > 0;
            if (text.items.len == 0 and !has_calls) continue;
            var o = try json.object(a, .{ .role = "assistant" });
            if (text.items.len > 0)
                try o.object.put(a, "content", .{ .string = text.items })
            else
                try o.object.put(a, "content", .null);
            if (has_calls) {
                try o.object.put(a, "tool_calls", calls);
                if (reasoning.items.len > 0) {
                    try o.object.put(a, "reasoning_content", .{ .string = reasoning.items });
                } else if (deepseek_thinking_on and is_deepseek_msg) {
                    try o.object.put(a, "reasoning_content", .{ .string = "" });
                }
            }
            try json.push(&msgs, o);
        } else {
            // User turn: tool results become role=tool messages, then text + optional images.
            var text: std.ArrayList(u8) = .empty;
            var parts = json.emptyArray(a);
            var has_vision_image = false;
            for (blocks) |b| {
                const t = json.str(b, "type");
                if (eql(u8, t, "tool_result")) {
                    var content = json.str(b, "content");
                    if (msg_idx < cut.tool_results_before)
                        content = try history.compactToolResult(a, content);
                    if (json.boolean(b, "is_error")) content = try a.print("[tool error]\n{s}", .{content});
                    try json.push(&msgs, try json.object(a, .{
                        .role = "tool",
                        .tool_call_id = json.str(b, "tool_use_id"),
                        .content = content,
                    }));
                } else if (eql(u8, t, "text")) {
                    if (text.items.len > 0) try text.appendSlice(a, "\n\n");
                    try text.appendSlice(a, json.str(b, "text"));
                } else if (eql(u8, t, "image")) {
                    const mime = json.strOr(b, "media_type", "image/png");
                    const data = json.str(b, "data");
                    if (req.model.vision and data.len > 0) {
                        has_vision_image = true;
                        const data_url = try a.print("data:{s};base64,{s}", .{ mime, data });
                        try json.push(&parts, try json.object(a, .{
                            .type = "image_url",
                            .image_url = .{ .url = data_url },
                        }));
                    } else {
                        if (text.items.len > 0) try text.appendSlice(a, "\n\n");
                        try text.print(a, "[image omitted: model {s} does not support image input ({s})]", .{ req.model.id, mime });
                    }
                }
            }
            if (has_vision_image) {
                var multi = json.emptyArray(a);
                if (text.items.len > 0) {
                    try json.push(&multi, try json.object(a, .{ .type = "text", .text = text.items }));
                }
                for (json.items(parts)) |p| try json.push(&multi, p);
                try json.push(&msgs, try json.object(a, .{ .role = "user", .content = multi }));
            } else if (text.items.len > 0) {
                try json.push(&msgs, try json.object(a, .{ .role = "user", .content = text.items }));
            }
        }
    }
    return msgs;
}

pub fn buildBody(a: Allocator, req: provider.Request) Allocator.Error![]u8 {
    const model = req.model;
    var body = try json.object(a, .{ .model = model.id, .stream = true });
    try body.object.put(a, "stream_options", try json.object(a, .{ .include_usage = true }));
    try body.object.put(a, "messages", try buildMessages(a, req));
    const max_tok: u32 = if (req.max_tokens > 0) req.max_tokens else model.max_output;
    const cap_tok: u32 = if (model.max_output > 0) @min(max_tok, model.max_output) else max_tok;
    if (cap_tok > 0) try body.object.put(a, "max_tokens", .{ .integer = cap_tok });

    if (req.tools.len > 0) {
        var tools = json.emptyArray(a);
        for (req.tools) |t| {
            try json.push(&tools, try json.object(a, .{
                .type = "function",
                .function = .{
                    .name = json.str(t, "name"),
                    .description = json.str(t, "description"),
                    .parameters = json.get(t, "input_schema") orelse try json.object(a, .{ .type = "object", .properties = json.emptyObject() }),
                },
            }));
        }
        try body.object.put(a, "tools", tools);
    }

    const eff = effectiveEffort(req.effort, model.provider);
    if (eql(u8, model.provider, "deepseek")) {
        if (eql(u8, eff, "off")) {
            try body.object.put(a, "thinking", try json.object(a, .{ .type = "disabled" }));
        } else if (eff.len > 0) {
            try body.object.put(a, "thinking", try json.object(a, .{ .type = "enabled" }));
            try body.object.put(a, "reasoning_effort", .{ .string = eff });
        }
    } else if (eql(u8, model.provider, "openrouter")) {
        if (eff.len > 0 and !eql(u8, eff, "off")) try body.object.put(a, "reasoning", try json.object(a, .{ .effort = eff }));
    } else if (model.reasoning and eff.len > 0 and !eql(u8, eff, "off")) {
        try body.object.put(a, "reasoning_effort", .{ .string = eff });
    }
    if (eql(u8, model.provider, "openai")) {
        try body.object.put(a, "store", .{ .bool = false });
    }
    return json.stringify(a, body);
}

const PendingCall = struct {
    id: []const u8 = "",
    name: []const u8 = "",
    args: std.ArrayList(u8) = .empty,
};

const State = struct {
    gpa: Allocator,
    a: Allocator,
    model: @import("config.zig").Model,
    cb: provider.Callbacks,
    res: provider.Response = .{},
    text: std.ArrayList(u8) = .empty,
    reasoning: std.ArrayList(u8) = .empty,
    rfield: []const u8 = "",
    calls: std.ArrayList(PendingCall) = .empty,
    finish_reason: []const u8 = "",
    done: bool = false,
    failed: bool = false,
    emitted_delta: bool = false,
    raw_fallback: bool = false,

    fn deinit(self: *State) void {
        self.text.deinit(self.gpa);
        self.reasoning.deinit(self.gpa);
        for (self.calls.items) |*c| c.args.deinit(self.gpa);
        self.calls.deinit(self.gpa);
    }

    fn setErr(self: *State, msg: []const u8) void {
        if (self.failed) return;
        self.failed = true;
        self.res.err = self.a.dupe(u8, msg) catch "provider error";
    }

    fn onEvent(self: *State, event: []const u8, data: []const u8) void {
        _ = event;
        self.handle(data) catch self.setErr("out of memory");
    }

    fn handle(self: *State, data: []const u8) !void {
        if (self.failed) return;
        const trimmed = util.trimSpace(data);
        if (trimmed.len == 0) return;
        if (eql(u8, trimmed, "[DONE]")) {
            self.done = true;
            return;
        }
        var fba_buf: [64 * 1024]u8 = undefined;
        var fba: std.heap.FixedBufferAllocator = .init(&fba_buf);
        const v = json.parseBorrowedOrNull(fba.allocator(), trimmed) orelse
            (json.parseBorrowedOrNull(self.a, trimmed) orelse {
                // Keep the first bytes for diagnostics; non-JSON noise is ignored.
                return;
            });
        if (json.get(v, "error")) |e| if (e != .null) {
            const msg = json.strOr(e, "message", if (json.asStr(e)) |s| s else "provider error");
            self.setErr(try self.a.print("provider error: {s}", .{msg}));
            return;
        };
        if (self.res.id.len == 0) if (json.str(v, "id").len > 0) {
            self.res.id = try self.a.dupe(u8, json.str(v, "id"));
        };
        if (self.res.model.len == 0) if (json.str(v, "model").len > 0) {
            self.res.model = try self.a.dupe(u8, json.str(v, "model"));
        };
        if (json.get(v, "usage")) |u| if (u == .object) self.readUsage(u);
        for (json.arr(v, "choices")) |ch| {
            const d = if (json.get(ch, "delta")) |x| (if (x == .object) x else json.Value.null) else if (json.get(ch, "message")) |x| (if (x == .object) x else json.Value.null) else json.Value.null;
            if (d != .null) {
                for ([_][]const u8{ "reasoning_content", "reasoning", "reasoning_text" }) |field| {
                    const s = json.str(d, field);
                    if (s.len == 0) continue;
                    try self.reasoning.appendSlice(self.gpa, s);
                    self.rfield = field;
                    self.emitted_delta = true;
                    self.cb.thinking(s);
                    break;
                }
                const s = json.str(d, "content");
                if (s.len > 0) {
                    try self.text.appendSlice(self.gpa, s);
                    self.emitted_delta = true;
                    self.cb.text(s);
                }
                for (json.arr(d, "tool_calls")) |tc| {
                    const raw_idx = json.intOr(tc, "index", @intCast(self.calls.items.len));
                    if (raw_idx < 0 or raw_idx > 256 or self.calls.items.len > 256) {
                        self.setErr("too many tool calls in one response");
                        return;
                    }
                    const idx: usize = @intCast(raw_idx);
                    while (self.calls.items.len <= idx) try self.calls.append(self.gpa, .{});
                    const pc = &self.calls.items[idx];
                    if (pc.id.len == 0 and json.str(tc, "id").len > 0) pc.id = try self.a.dupe(u8, json.str(tc, "id"));
                    const f = json.get(tc, "function") orelse json.Value.null;
                    if (pc.name.len == 0 and json.str(f, "name").len > 0) pc.name = try self.a.dupe(u8, json.str(f, "name"));
                    const frag = json.str(f, "arguments");
                    if (frag.len > 0) {
                        if (pc.args.items.len + frag.len > (8 << 20)) {
                            self.setErr("tool call arguments exceed 8 MiB");
                            return;
                        }
                        try pc.args.appendSlice(self.gpa, frag);
                    }
                }
            }
            const fr = json.str(ch, "finish_reason");
            if (fr.len > 0) self.finish_reason = try self.a.dupe(u8, fr);
            if (json.get(ch, "usage")) |u| if (u == .object) self.readUsage(u);
        }
    }

    fn readUsage(self: *State, u: json.Value) void {
        const prompt = json.int(u, "prompt_tokens");
        const completion = json.int(u, "completion_tokens");
        if (prompt == 0 and completion == 0) return;
        var cached: i64 = 0;
        if (json.get(u, "prompt_tokens_details")) |d| if (d == .object) {
            cached = json.int(d, "cached_tokens");
            if (json.int(d, "cache_write_tokens") > 0) self.res.cache_write = json.int(d, "cache_write_tokens");
        };
        if (cached == 0) cached = json.int(u, "prompt_cache_hit_tokens");
        self.res.cache_read = cached;
        self.res.tokens_in = prompt;
        self.res.tokens_out = completion;
        if (json.get(u, "cost")) |cv| switch (cv) {
            .float => |x| self.res.cost_usd = x,
            .integer => |x| self.res.cost_usd = @floatFromInt(x),
            else => {},
        };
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
        if (!is_plain and !self.done and self.finish_reason.len == 0) {
            self.res.content = json.emptyArray(self.a);
            self.res.termination = .stream_error;
            self.res.retryable = !self.emitted_delta;
            self.res.err = if (self.emitted_delta)
                "stream interrupted after partial output (stream_error): upstream closed stream before completion"
            else
                "upstream closed stream before completion";
            return;
        }
        self.res.content = json.emptyArray(self.a);
        if (self.reasoning.items.len > 0) {
            const think_block = json.object(self.a, .{
                .type = "thinking",
                .thinking = self.a.dupe(u8, self.reasoning.items) catch "",
            }) catch return;
            json.push(&self.res.content, think_block) catch {};
        }
        if (self.text.items.len > 0) {
            json.push(&self.res.content, provider.textBlock(self.a, self.a.dupe(u8, self.text.items) catch "") catch return) catch return;
        }
        var n_calls: usize = 0;
        for (self.calls.items, 0..) |pc, i| {
            if (pc.name.len == 0) continue;
            const id = if (pc.id.len > 0) pc.id else (self.a.print("call_{d}", .{i}) catch continue);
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
        const fr = self.finish_reason;
        self.res.stop_reason = if (eql(u8, fr, "tool_calls") or eql(u8, fr, "function_call"))
            "tool_use"
        else if (eql(u8, fr, "length"))
            "max_tokens"
        else if (eql(u8, fr, "content_filter"))
            "refusal"
        else
            "end_turn";
        if (eql(u8, self.res.stop_reason, "end_turn") and n_calls > 0) self.res.stop_reason = "tool_use";
        if (self.res.cost_usd == 0) {
            self.res.cost_usd = self.model.cost(self.res.tokens_in, self.res.cache_read, self.res.tokens_out);
        }
    }
};

pub fn complete(http: *http_mod.Http, a: Allocator, req: provider.Request, cb: provider.Callbacks) provider.Response {
    const body = buildBody(a, req) catch return .{ .err = "out of memory" };
    const url = a.print("{s}/chat/completions", .{req.model.base_url}) catch return .{ .err = "out of memory" };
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

test "build request carries thinking, tools, tool results" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var msgs = json.emptyArray(a);
    try json.push(&msgs, try json.object(a, .{ .role = "user", .content = .{.{ .type = "text", .text = "hi" }} }));
    try json.push(&msgs, try json.object(a, .{ .role = "assistant", .provider = "deepseek", .content = .{
        .{ .type = "thinking", .thinking = "why" },
        .{ .type = "tool_use", .id = "c1", .name = "read", .input = .{ .path = "a.txt" } },
    } }));
    try json.push(&msgs, try json.object(a, .{ .role = "user", .content = .{
        .{ .type = "tool_result", .tool_use_id = "c1", .content = "file", .is_error = false },
    } }));
    const model: @import("config.zig").Model = .{
        .provider = "deepseek",
        .id = "deepseek-flash",
        .base_url = "https://api.deepseek.com/v1",
        .api_key = "k",
        .reasoning = true,
        .max_output = 32768,
    };
    const req: provider.Request = .{
        .model = model,
        .system = "sys",
        .messages = msgs.array.items,
        .tools = &.{try json.object(a, .{ .name = "read", .description = "Read", .input_schema = .{ .type = "object" } })},
        .effort = "high",
    };
    const body = try buildBody(a, req);
    const v = try json.parse(a, body);
    try std.testing.expectEqualStrings("enabled", json.str(json.get(v, "thinking").?, "type"));
    try std.testing.expectEqualStrings("high", json.str(v, "reasoning_effort"));
    try std.testing.expectEqual(@as(usize, 4), json.arr(v, "messages").len);
    try std.testing.expectEqualStrings("tool", json.str(json.arr(v, "messages")[3], "role"));
    try std.testing.expectEqualStrings("why", json.str(json.arr(v, "messages")[2], "reasoning_content"));
    var plain = req;
    plain.tools = &.{};
    try std.testing.expect(std.mem.find(u8, try buildBody(a, plain), "reasoning_content") == null);
    try json.push(&msgs, try json.object(a, .{ .role = "user", .content = .{.{ .type = "text", .text = "next" }} }));
    var next = req;
    next.messages = msgs.array.items;
    const replayed = try json.parse(a, try buildBody(a, next));
    try std.testing.expectEqualStrings("why", json.str(json.arr(replayed, "messages")[2], "reasoning_content"));
    try msgs.array.items[1].object.put(a, "provider", .{ .string = "other" });
    try std.testing.expect(std.mem.find(u8, try buildBody(a, next), "reasoning_content") == null);

    // Completed non-tool-call assistant turns omit reasoning_content instead of replaying stale CoT.
    try msgs.array.items[1].object.put(a, "provider", .{ .string = "deepseek" });
    try json.push(&msgs, try json.object(a, .{ .role = "assistant", .provider = "deepseek", .content = .{
        .{ .type = "thinking", .thinking = "FINAL_TURN_COT_OMITTED" },
        .{ .type = "text", .text = "done" },
    } }));
    try json.push(&msgs, try json.object(a, .{ .role = "user", .content = .{.{ .type = "text", .text = "follow up" }} }));
    next.messages = msgs.array.items;
    const body_after_final = try buildBody(a, next);
    try std.testing.expect(std.mem.find(u8, body_after_final, "FINAL_TURN_COT_OMITTED") == null);
    try std.testing.expect(std.mem.find(u8, body_after_final, "\"reasoning_content\":\"why\"") != null);
}

test "historical tool arguments and results are compacted in requests" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var msgs = json.emptyArray(a);
    try json.push(&msgs, try json.object(a, .{ .role = "user", .content = .{.{ .type = "text", .text = "go" }} }));
    const old_body = try a.alloc(u8, 900);
    @memset(old_body, 'O');
    const new_body = try a.alloc(u8, 900);
    @memset(new_body, 'N');
    const old_out = try a.alloc(u8, 4000);
    @memset(old_out, 'R');
    const new_out = try a.alloc(u8, 4000);
    @memset(new_out, 'S');
    for ([_]usize{ 0, 1, 2 }) |round| {
        const cid = try a.print("c{d}", .{round});
        const body_s = if (round == 0) old_body else new_body;
        const out_s = if (round == 0) old_out else new_out;
        try json.push(&msgs, try json.object(a, .{ .role = "assistant", .content = .{
            .{ .type = "tool_use", .id = cid, .name = "write", .input = .{ .path = try a.print("f{d}.txt", .{round}), .content = body_s } },
        } }));
        try json.push(&msgs, try json.object(a, .{ .role = "user", .content = .{
            .{ .type = "tool_result", .tool_use_id = cid, .content = out_s, .is_error = false },
        } }));
    }
    const model: @import("config.zig").Model = .{
        .provider = "deepseek",
        .id = "deepseek-flash",
        .base_url = "https://api.deepseek.com/v1",
        .api_key = "k",
        .reasoning = true,
    };
    const req: provider.Request = .{ .model = model, .system = "sys", .messages = msgs.array.items };
    const body = try buildBody(a, req);
    try std.testing.expect(std.mem.find(u8, body, "_compacted") != null);
    try std.testing.expect(std.mem.find(u8, body, "write content elided from history") != null);
    // The two most recent turns stay verbatim; the oldest turn is elided.
    try std.testing.expect(std.mem.find(u8, body, old_body) == null);
    try std.testing.expect(std.mem.find(u8, body, new_body) != null);
    try std.testing.expect(std.mem.find(u8, body, old_out) == null);
    try std.testing.expect(std.mem.find(u8, body, new_out) != null);
    try std.testing.expect(std.mem.find(u8, body, "bytes elided") != null);
}

test "completions serializes image_url when vision enabled and degrades when disabled" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var msgs = json.emptyArray(a);
    try json.push(&msgs, try json.object(a, .{ .role = "user", .content = .{
        .{ .type = "text", .text = "describe this" },
        .{ .type = "image", .media_type = "image/png", .data = "iVBORw0KGgo=" },
    } }));
    const m_vis: @import("config.zig").Model = .{ .provider = "openai", .id = "gpt-5", .base_url = "https://api.openai.com/v1", .api_key = "k", .vision = true };
    const b1 = try buildBody(a, .{ .model = m_vis, .system = "s", .messages = msgs.array.items });
    try std.testing.expect(std.mem.find(u8, b1, "data:image/png;base64,iVBORw0KGgo=") != null);

    const m_novis: @import("config.zig").Model = .{ .provider = "deepseek", .id = "deepseek-flash", .base_url = "https://api.deepseek.com/v1", .api_key = "k", .vision = false };
    const b2 = try buildBody(a, .{ .model = m_novis, .system = "s", .messages = msgs.array.items });
    try std.testing.expect(std.mem.find(u8, b2, "image_url") == null);
    try std.testing.expect(std.mem.find(u8, b2, "image omitted") != null);
}
