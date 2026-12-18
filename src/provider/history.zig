//! Request-time history compaction. Stored conversation messages stay intact
//! (sessions, audits, rewind and forks keep full fidelity); each wire adapter
//! uses these helpers to send lightweight summaries for older tool calls and
//! tool results so large `write`/`edit` payloads and outputs are not replayed
//! in every subsequent request.

const std = @import("std");
const Allocator = std.mem.Allocator;
const json = @import("../support/json.zig");
const util = @import("../support/util.zig");

/// Number of recent tool-calling assistant turns whose tool arguments are sent
/// verbatim. Older tool calls keep their id/name for pairing but their large
/// payloads are replaced with compact summaries.
pub const keep_recent_tool_turns: usize = 2;
/// Number of recent tool-result user messages whose outputs are sent verbatim.
pub const keep_recent_tool_result_turns: usize = 2;
/// Inputs smaller than this are always left untouched.
pub const small_input_bytes: usize = 512;
/// Tool results larger than this are middle-truncated when from older turns.
pub const old_result_bytes: usize = 2_000;

pub const Cutoffs = struct {
    /// Assistant message indices below this have their tool_use inputs compacted.
    tool_args_before: usize = 0,
    /// User message indices below this have their tool_result outputs compacted.
    tool_results_before: usize = 0,
};

fn isAssistantWithToolUse(msg: json.Value) bool {
    if (!std.mem.eql(u8, json.str(msg, "role"), "assistant")) return false;
    for (json.arr(msg, "content")) |b| {
        if (std.mem.eql(u8, json.str(b, "type"), "tool_use")) return true;
    }
    return false;
}

fn isUserWithToolResult(msg: json.Value) bool {
    if (!std.mem.eql(u8, json.str(msg, "role"), "user")) return false;
    for (json.arr(msg, "content")) |b| {
        if (std.mem.eql(u8, json.str(b, "type"), "tool_result")) return true;
    }
    return false;
}

pub fn cutoffs(messages: []const json.Value) Cutoffs {
    // Walk backwards: with 3 tool-bearing turns, keep the last 2 and compact
    // everything strictly before the second-to-last one, i.e. compact when
    // index < its index. With <= keep turns, nothing is compacted.
    return .{
        .tool_args_before = keepCutoff(messages, keep_recent_tool_turns, isAssistantWithToolUse),
        .tool_results_before = keepCutoff(messages, keep_recent_tool_result_turns, isUserWithToolResult),
    };
}

fn keepCutoff(messages: []const json.Value, keep: usize, pred: *const fn (json.Value) bool) usize {
    var seen: usize = 0;
    var i = messages.len;
    while (i > 0) {
        i -= 1;
        if (!pred(messages[i])) continue;
        seen += 1;
        if (seen == keep) return i;
    }
    return 0;
}

fn truncateCommand(a: Allocator, command: []const u8) Allocator.Error![]const u8 {
    if (command.len <= 300) return command;
    const head = util.cutUtf8(command, 300);
    return a.print("{s} … [truncated; {d} chars total]", .{ head, command.len });
}

/// Replaces a large historical tool input with an equivalent compact object
/// that keeps the identifying fields (path / command snippet) and a summary.
/// Small inputs are returned unchanged.
pub fn compactToolInput(a: Allocator, name: []const u8, input: json.Value) Allocator.Error!json.Value {
    const size = json.encodedLen(input);
    if (size <= small_input_bytes) return input;

    if (std.ascii.eqlIgnoreCase(name, "write")) {
        const path = json.str(input, "path");
        const content = json.str(input, "content");
        const lines = if (content.len == 0) 0 else std.mem.countScalar(u8, content, '\n') + @intFromBool(content[content.len - 1] != '\n');
        return json.object(a, .{
            .path = path,
            ._compacted = try a.print("write content elided from history ({d} bytes, {d} lines)", .{ content.len, lines }),
        });
    }
    if (std.ascii.eqlIgnoreCase(name, "edit")) {
        const path = json.str(input, "path");
        const old = json.str(input, "old_string");
        const new = json.str(input, "new_string");
        return json.object(a, .{
            .path = path,
            ._compacted = try a.print("edit strings elided from history (old {d} chars, new {d} chars)", .{ old.len, new.len }),
        });
    }
    if (std.ascii.eqlIgnoreCase(name, "bash")) {
        const cmd = json.str(input, "command");
        return json.object(a, .{
            .command = try truncateCommand(a, cmd),
            ._compacted = try a.print("earlier shell command compacted ({d} bytes originally)", .{size}),
        });
    }

    // Generic fallback: keep short identifying string fields, summarize the rest.
    var o = json.emptyObject();
    const keep_keys = [_][]const u8{ "path", "file_path", "command", "pattern", "query", "url", "id", "name" };
    for (keep_keys) |key| {
        const raw = json.get(input, key) orelse continue;
        if (raw != .string) continue;
        const s = raw.string;
        if (s.len == 0) continue;
        const clipped = if (s.len > 300) try truncateCommand(a, s) else s;
        try o.object.put(a, key, .{ .string = clipped });
    }
    try o.object.put(a, "_compacted", .{ .string = try a.print("{s} arguments elided from history ({d} bytes)", .{ name, size }) });
    return o;
}

/// Middle-truncates large historical tool outputs, preserving head and tail.
pub fn compactToolResult(a: Allocator, content: []const u8) Allocator.Error![]const u8 {
    if (content.len <= old_result_bytes) return content;
    return util.truncateMiddle(a, content, old_result_bytes);
}

test "history cuts off only older tool turns and results" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var msgs = json.emptyArray(a);
    try json.push(&msgs, try json.object(a, .{ .role = "user", .content = .{.{ .type = "text", .text = "hi" }} }));
    var round: usize = 0;
    while (round < 3) : (round += 1) {
        try json.push(&msgs, try json.object(a, .{ .role = "assistant", .content = .{
            .{ .type = "tool_use", .id = "c", .name = "write", .input = .{ .path = "a.txt", .content = "x" } },
        } }));
        try json.push(&msgs, try json.object(a, .{ .role = "user", .content = .{
            .{ .type = "tool_result", .tool_use_id = "c", .content = "out", .is_error = false },
        } }));
    }
    const c = cutoffs(msgs.array.items);
    try std.testing.expectEqual(@as(usize, 3), c.tool_args_before);
    try std.testing.expectEqual(@as(usize, 4), c.tool_results_before);

    const big = try a.alloc(u8, 600);
    @memset(big, 'x');
    const compacted = try compactToolInput(a, "write", try json.object(a, .{ .path = "big.py", .content = big }));
    try std.testing.expectEqualStrings("big.py", json.str(compacted, "path"));
    try std.testing.expect(std.mem.find(u8, json.str(compacted, "_compacted"), "600 bytes") != null);
    const small = try json.object(a, .{ .path = "a.txt" });
    const kept = try compactToolInput(a, "read", small);
    try std.testing.expectEqualStrings("a.txt", json.str(kept, "path"));
}
