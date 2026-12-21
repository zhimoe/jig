//! Headless observers: JSONL event stream (Pi-compatible subset) and single
//! JSON result, plus a quiet observer for tests.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const json = @import("../support/json.zig");
const util = @import("../support/util.zig");
const provider = @import("../provider/provider.zig");
const agent_mod = @import("agent.zig");

fn writeOut(io: Io, bytes: []const u8) void {
    Io.File.stdout().writeStreamingAll(io, bytes) catch {};
}

pub fn textBlocks(a: Allocator, content: json.Value) Allocator.Error!json.Value {
    var out = json.emptyArray(a);
    for (json.items(content)) |b| {
        const t = json.str(b, "type");
        if (std.mem.eql(u8, t, "text")) {
            try json.push(&out, try json.object(a, .{ .type = "text", .text = json.str(b, "text") }));
        } else if (std.mem.eql(u8, t, "thinking")) {
            try json.push(&out, try json.object(a, .{ .type = "thinking", .thinking = json.str(b, "thinking") }));
        }
    }
    return out;
}

fn usageJson(a: Allocator, res: *const provider.Response) Allocator.Error!json.Value {
    const non_cached = @max(res.tokens_in - res.cache_read - res.cache_write, 0);
    return json.object(a, .{
        .input = non_cached,
        .output = res.tokens_out,
        .cacheRead = res.cache_read,
        .cacheWrite = res.cache_write,
        .cost = .{ .total = res.cost_usd },
    });
}

/// Emits newline-delimited JSON events: message_update (text_delta /
/// thinking_delta when stream_deltas is enabled), tool_execution_start/end,
/// turn_end, agent_end.
pub const Jsonl = struct {
    gpa: Allocator,
    io: Io,
    stream_deltas: bool = false,
    turn_count: u32 = 0,
    tool_count: u32 = 0,
    tool_names: std.ArrayList([]const u8) = .empty,
    tool_errors: std.ArrayList(ToolError) = .empty,
    assistant_messages: std.ArrayList(json.Value) = .empty,
    arena: std.heap.ArenaAllocator,
    verbose: bool = false,
    quiet: bool = false,

    pub const ToolError = struct { tool: []const u8, @"error": []const u8 };

    pub fn init(gpa: Allocator, io: Io) Jsonl {
        return .{ .gpa = gpa, .io = io, .arena = .init(gpa) };
    }

    pub fn deinit(self: *Jsonl) void {
        self.tool_names.deinit(self.gpa);
        self.tool_errors.deinit(self.gpa);
        self.assistant_messages.deinit(self.gpa);
        self.arena.deinit();
    }

    fn emit(self: *Jsonl, a: Allocator, v: json.Value) void {
        if (self.quiet) return;
        const line = json.stringify(a, v) catch return;
        writeOut(self.io, line);
        writeOut(self.io, "\n");
    }

    pub fn emitters(self: *Jsonl) agent_mod.Observer {
        return .{
            .ctx = self,
            .on_text = if (self.stream_deltas) onText else null,
            .on_thinking = if (self.stream_deltas) onThinking else null,
            .on_tool_start = onToolStart,
            .on_tool_end = onToolEnd,
            .on_turn_end = onTurnEnd,
            .on_agent_end = onAgentEnd,
            .on_status = onStatus,
        };
    }

    fn onText(ctx: ?*anyopaque, s: []const u8) void {
        const self: *Jsonl = @ptrCast(@alignCast(ctx.?));
        if (s.len == 0) return;
        var tmp: std.heap.ArenaAllocator = .init(self.gpa);
        defer tmp.deinit();
        const a = tmp.allocator();
        self.emit(a, json.object(a, .{
            .type = "message_update",
            .assistantMessageEvent = .{ .type = "text_delta", .delta = s },
        }) catch return);
    }

    fn onThinking(ctx: ?*anyopaque, s: []const u8) void {
        const self: *Jsonl = @ptrCast(@alignCast(ctx.?));
        if (s.len == 0) return;
        var tmp: std.heap.ArenaAllocator = .init(self.gpa);
        defer tmp.deinit();
        const a = tmp.allocator();
        self.emit(a, json.object(a, .{
            .type = "message_update",
            .assistantMessageEvent = .{ .type = "thinking_delta", .delta = s },
        }) catch return);
    }

    fn onStatus(ctx: ?*anyopaque, s: []const u8) void {
        const self: *Jsonl = @ptrCast(@alignCast(ctx.?));
        if (!self.verbose) return;
        var tmp: std.heap.ArenaAllocator = .init(self.gpa);
        defer tmp.deinit();
        const a = tmp.allocator();
        self.emit(a, json.object(a, .{ .type = "status", .message = s }) catch return);
    }

    fn onToolStart(ctx: ?*anyopaque, id: []const u8, name: []const u8, input: json.Value) void {
        const self: *Jsonl = @ptrCast(@alignCast(ctx.?));
        self.tool_count += 1;
        self.tool_names.append(self.gpa, self.arena.allocator().dupe(u8, name) catch name) catch {};
        var tmp: std.heap.ArenaAllocator = .init(self.gpa);
        defer tmp.deinit();
        const a = tmp.allocator();
        self.emit(a, json.object(a, .{
            .type = "tool_execution_start",
            .toolCallId = id,
            .toolName = name,
            .args = input,
        }) catch return);
    }

    fn onToolEnd(ctx: ?*anyopaque, id: []const u8, name: []const u8, content: []const u8, is_error: bool) void {
        const self: *Jsonl = @ptrCast(@alignCast(ctx.?));
        if (is_error) self.tool_errors.append(self.gpa, .{ .tool = name, .@"error" = util.firstLine(content, 500) }) catch {};
        var tmp: std.heap.ArenaAllocator = .init(self.gpa);
        defer tmp.deinit();
        const a = tmp.allocator();
        var blocks = json.emptyArray(a);
        json.push(&blocks, json.object(a, .{ .type = "text", .text = content }) catch return) catch return;
        self.emit(a, json.object(a, .{
            .type = "tool_execution_end",
            .toolCallId = id,
            .toolName = name,
            .isError = is_error,
            .result = .{ .content = blocks },
        }) catch return);
    }

    fn onTurnEnd(ctx: ?*anyopaque, res: *const provider.Response) void {
        const self: *Jsonl = @ptrCast(@alignCast(ctx.?));
        self.turn_count += 1;
        var tmp: std.heap.ArenaAllocator = .init(self.gpa);
        defer tmp.deinit();
        const a = tmp.allocator();
        const blocks = textBlocks(a, res.content) catch return;
        const msg = json.object(a, .{
            .role = "assistant",
            .content = blocks,
            .usage = usageJson(a, res) catch return,
            .stopReason = if (std.mem.eql(u8, res.stop_reason, "tool_use")) "toolUse" else res.stop_reason,
            .errorMessage = if (res.err.len > 0) res.err else null,
        }) catch return;
        self.assistant_messages.append(self.gpa, json.clone(self.arena.allocator(), msg) catch json.Value.null) catch {};
        self.emit(a, json.object(a, .{
            .type = "turn_end",
            .message = msg,
            .toolResults = json.emptyArray(a),
        }) catch return);
    }

    fn onAgentEnd(ctx: ?*anyopaque, res: *const agent_mod.TurnResult) void {
        const self: *Jsonl = @ptrCast(@alignCast(ctx.?));
        var tmp: std.heap.ArenaAllocator = .init(self.gpa);
        defer tmp.deinit();
        const a = tmp.allocator();
        self.emit(a, json.object(a, .{
            .type = "agent_end",
            .stopReason = res.stop_reason,
            .@"error" = if (res.err.len > 0) res.err else null,
            .steps = res.steps,
            .finalText = res.final_text,
            .turns = self.turn_count,
            .toolCalls = self.tool_count,
            .metrics = .{
                .duration_ms = res.duration_ms,
                .time_to_first_token_ms = res.time_to_first_token_ms,
                .time_to_first_tool_ms = res.time_to_first_tool_ms,
                .time_to_first_useful_result_ms = res.time_to_first_useful_result_ms,
                .model_duration_ms = res.model_duration_ms,
                .tool_duration_ms = res.tool_duration_ms,
                .approval_wait_ms = res.approval_wait_ms,
                .model_rounds = res.model_rounds,
                .tool_calls = res.tool_calls,
                .cache_hit_tokens = res.cache_read,
            },
        }) catch return);
    }
};

/// Renders a single JSON result object (`--json`).
pub fn singleResult(gpa: Allocator, io: Io, result: agent_mod.TurnResult, obs: *Jsonl) void {
    var tmp: std.heap.ArenaAllocator = .init(gpa);
    defer tmp.deinit();
    const a = tmp.allocator();
    var tools = json.emptyArray(a);
    var errs = json.emptyArray(a);
    for (obs.tool_errors.items) |e| {
        json.push(&errs, json.object(a, .{ .tool = e.tool, .status = "error", .@"error" = e.@"error" }) catch continue) catch continue;
    }
    var n: usize = 0;
    for (obs.tool_names.items) |name| {
        const is_err = n < obs.tool_errors.items.len and std.mem.eql(u8, obs.tool_errors.items[n].tool, name);
        json.push(&tools, json.object(a, .{
            .tool_name = name,
            .status = if (is_err) "error" else "ok",
        }) catch continue) catch continue;
        n += 1;
    }
    const v = json.object(a, .{
        .output = result.final_text,
        .final_text = result.final_text,
        .stop_reason = result.stop_reason,
        .@"error" = if (result.err.len > 0) result.err else null,
        .trace = .{
            .steps = result.steps,
            .tool_calls = obs.tool_count,
            .tools = tools,
            .usage = .{
                .input_tokens = result.tokens_in,
                .output_tokens = result.tokens_out,
                .cache_read_tokens = result.cache_read,
                .cache_write_tokens = result.cache_write,
                .cost_usd = result.cost_usd,
            },
            .stop_reason = result.stop_reason,
            .errors = errs,
            .metrics = .{
                .duration_ms = result.duration_ms,
                .time_to_first_token_ms = result.time_to_first_token_ms,
                .time_to_first_tool_ms = result.time_to_first_tool_ms,
                .time_to_first_useful_result_ms = result.time_to_first_useful_result_ms,
                .model_duration_ms = result.model_duration_ms,
                .tool_duration_ms = result.tool_duration_ms,
                .approval_wait_ms = result.approval_wait_ms,
                .model_rounds = result.model_rounds,
                .tool_calls = result.tool_calls,
                .cache_hit_tokens = result.cache_read,
            },
        },
    }) catch return;
    const text = json.stringifyOpts(a, v, .{ .pretty = true }) catch return;
    writeOut(io, text);
    writeOut(io, "\n");
}

/// Plain text observer: streams assistant text to stdout, diagnostics to stderr.
pub const Text = struct {
    gpa: Allocator,
    io: Io,
    wrote_any: bool = false,
    last_char_newline: bool = true,
    quiet: bool = false,

    pub fn emitters(self: *Text) agent_mod.Observer {
        return .{
            .ctx = self,
            .on_text = onText,
            .on_tool_start = onToolStart,
            .on_tool_end = onToolEnd,
            .on_status = onStatus,
            .on_agent_end = onAgentEnd,
        };
    }

    fn onText(ctx: ?*anyopaque, s: []const u8) void {
        const self: *Text = @ptrCast(@alignCast(ctx.?));
        writeOut(self.io, s);
        self.wrote_any = true;
        self.last_char_newline = s.len > 0 and s[s.len - 1] == '\n';
    }

    fn onToolStart(ctx: ?*anyopaque, _: []const u8, name: []const u8, _: json.Value) void {
        const self: *Text = @ptrCast(@alignCast(ctx.?));
        if (self.quiet) return;
        var buf: [256]u8 = undefined;
        const msg = std.mem.print(&buf, "\n· {s}\n", .{name}) catch return;
        Io.File.stderr().writeStreamingAll(self.io, msg) catch {};
    }

    fn onToolEnd(ctx: ?*anyopaque, _: []const u8, name: []const u8, content: []const u8, is_error: bool) void {
        const self: *Text = @ptrCast(@alignCast(ctx.?));
        if (self.quiet) return;
        var buf: [320]u8 = undefined;
        const msg = std.mem.print(&buf, "  {s} {s}: {s}\n", .{ if (is_error) "✗" else "✓", name, util.firstLine(std.mem.trim(u8, content, " \t\r\n"), 120) }) catch return;
        Io.File.stderr().writeStreamingAll(self.io, msg) catch {};
    }

    fn onStatus(ctx: ?*anyopaque, s: []const u8) void {
        const self: *Text = @ptrCast(@alignCast(ctx.?));
        if (self.quiet) return;
        Io.File.stderr().writeStreamingAll(self.io, s) catch {};
        Io.File.stderr().writeStreamingAll(self.io, "\n") catch {};
    }

    fn onAgentEnd(ctx: ?*anyopaque, res: *const agent_mod.TurnResult) void {
        const self: *Text = @ptrCast(@alignCast(ctx.?));
        if (res.err.len > 0) {
            Io.File.stderr().writeStreamingAll(self.io, "error: ") catch {};
            Io.File.stderr().writeStreamingAll(self.io, res.err) catch {};
            Io.File.stderr().writeStreamingAll(self.io, "\n") catch {};
        }
        if (self.wrote_any and !self.last_char_newline) writeOut(self.io, "\n");
    }
};
