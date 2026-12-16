//! Shared wire-event schema for jig's session transports.
//!
//! Both `jig serve` (HTTP/SSE) and `jig --mode rpc` (stdio JSONL) expose the
//! same event objects to clients such as `jig-sdk` in Python. Building them
//! here keeps the dual-mode contract in one place instead of duplicating field
//! names in every frontend. This module is pure schema: it depends only on
//! `support/`, never on the agent runtime, transports, or terminal toolkit.

const std = @import("std");
const Allocator = std.mem.Allocator;
const json = @import("../support/json.zig");
const util = @import("../support/util.zig");

/// Protocol identifiers advertised by the stdio RPC handshake and the HTTP API.
pub const rpc_protocol = "jig-rpc/1";
pub const http_api = "jig-http/1";

/// Tool output is truncated to this many bytes inside streamed events so a
/// single large tool result cannot exhaust a client's memory.
pub const max_tool_content_bytes: usize = 40_000;

pub fn text(a: Allocator, s: []const u8) Allocator.Error!json.Value {
    return json.object(a, .{ .type = "text", .text = s });
}

pub fn thinking(a: Allocator, s: []const u8) Allocator.Error!json.Value {
    return json.object(a, .{ .type = "thinking", .text = s });
}

pub fn status(a: Allocator, message: []const u8) Allocator.Error!json.Value {
    return json.object(a, .{ .type = "status", .message = message });
}

pub fn toolStart(a: Allocator, id: []const u8, name: []const u8, input: json.Value) Allocator.Error!json.Value {
    return json.object(a, .{ .type = "tool_start", .toolCallId = id, .toolName = name, .input = input });
}

pub fn toolEnd(a: Allocator, id: []const u8, name: []const u8, content: []const u8, is_error: bool) Allocator.Error!json.Value {
    const shown = if (content.len > max_tool_content_bytes)
        util.truncateMiddle(a, content, max_tool_content_bytes) catch content
    else
        content;
    return json.object(a, .{ .type = "tool_end", .toolCallId = id, .toolName = name, .content = shown, .isError = is_error });
}

pub fn turnEnd(
    a: Allocator,
    stop_reason: []const u8,
    tokens_in: i64,
    tokens_out: i64,
    cache_read: i64,
    cost_usd: f64,
) Allocator.Error!json.Value {
    return json.object(a, .{
        .type = "turn_end",
        .stopReason = stop_reason,
        .tokensIn = tokens_in,
        .tokensOut = tokens_out,
        .cacheRead = cache_read,
        .costUsd = cost_usd,
    });
}

pub fn agentEnd(
    a: Allocator,
    stop_reason: []const u8,
    err_msg: []const u8,
    final_text: []const u8,
    steps: u32,
    tokens_in: i64,
    tokens_out: i64,
    cost_usd: f64,
) Allocator.Error!json.Value {
    const error_val: ?[]const u8 = if (err_msg.len > 0) err_msg else null;
    return json.object(a, .{
        .type = "agent_end",
        .stopReason = stop_reason,
        .@"error" = error_val,
        .finalText = final_text,
        .steps = steps,
        .tokensIn = tokens_in,
        .tokensOut = tokens_out,
        .costUsd = cost_usd,
    });
}

pub fn permission(a: Allocator, id: u64, tool: []const u8, input: json.Value) Allocator.Error!json.Value {
    return json.object(a, .{ .type = "permission", .id = id, .tool = tool, .input = input });
}

pub fn resync(a: Allocator, last_seq: u64) Allocator.Error!json.Value {
    return json.object(a, .{ .type = "resync", .lastSeq = last_seq });
}

test "shared event schema keeps transport field names stable" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const t = try text(a, "hello");
    try std.testing.expectEqualStrings("hello", json.str(t, "text"));
    try std.testing.expectEqualStrings("text", json.str(t, "type"));

    const ts = try toolStart(a, "call_1", "write", try json.object(a, .{ .path = "a.txt" }));
    try std.testing.expectEqualStrings("tool_start", json.str(ts, "type"));
    try std.testing.expectEqualStrings("call_1", json.str(ts, "toolCallId"));
    try std.testing.expectEqualStrings("write", json.str(ts, "toolName"));

    const te = try toolEnd(a, "call_1", "write", "done", false);
    try std.testing.expectEqualStrings("tool_end", json.str(te, "type"));
    try std.testing.expectEqualStrings("done", json.str(te, "content"));
    try std.testing.expect(!json.boolOr(te, "isError", true));

    const tr = try turnEnd(a, "end_turn", 10, 20, 3, 0.5);
    try std.testing.expectEqual(@as(i64, 10), json.int(tr, "tokensIn"));
    try std.testing.expectEqual(@as(i64, 20), json.int(tr, "tokensOut"));
    try std.testing.expectEqual(@as(i64, 3), json.int(tr, "cacheRead"));
    try std.testing.expectEqual(@as(f64, 0.5), json.float(tr, "costUsd"));

    const ae = try agentEnd(a, "end_turn", "", "final", 2, 10, 20, 0.5);
    try std.testing.expectEqualStrings("final", json.str(ae, "finalText"));
    try std.testing.expectEqual(@as(i64, 2), json.int(ae, "steps"));
    try std.testing.expect(json.get(ae, "error") == null);

    const ae_err = try agentEnd(a, "error", "boom", "", 1, 0, 0, 0);
    try std.testing.expectEqualStrings("boom", json.str(ae_err, "error"));

    const p = try permission(a, 7, "bash", try json.object(a, .{ .command = "ls" }));
    try std.testing.expectEqual(@as(i64, 7), p.object.get("id").?.integer);
    try std.testing.expectEqualStrings("bash", json.str(p, "tool"));

    const r = try resync(a, 42);
    try std.testing.expectEqual(@as(i64, 42), r.object.get("lastSeq").?.integer);
}

test "toolEnd truncates oversized content and keeps the marker" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const big = try a.alloc(u8, max_tool_content_bytes * 3);
    @memset(big, 'x');
    const te = try toolEnd(a, "c1", "read", big, false);
    const content = json.str(te, "content");
    try std.testing.expect(content.len < big.len);
    try std.testing.expect(std.mem.find(u8, content, "bytes elided") != null);
}
