//! OSC 7501 Program Status Protocol (Rex) reports for the interactive TUI.
//! Keeps status messages local and minimal; the terminal decides how to surface them.

const std = @import("std");
const Allocator = std.mem.Allocator;
const util = @import("../support/util.zig");

pub const app_name = "jig";

pub const Status = enum {
    unreported,
    idle,
    working,
    wait_permission,
    wait_question,
    wait_auth,
    done,
    failed,
    timeout,
    budget_limit,
    turn_limit,
    output_limit,
};

pub const Fields = struct {
    state: []const u8 = "",
    kind: []const u8 = "",
    msg: []const u8 = "",
};

pub fn fields(status: Status) Fields {
    return switch (status) {
        .unreported => .{},
        .idle => .{ .state = "idle" },
        .working => .{ .state = "working" },
        .wait_permission => .{ .state = "blocked", .kind = "permission", .msg = "Waiting for tool approval" },
        .wait_question => .{ .state = "blocked", .kind = "question", .msg = "Waiting for an answer" },
        .wait_auth => .{ .state = "blocked", .kind = "auth", .msg = "Waiting for a credential" },
        .done => .{ .state = "done" },
        .failed => .{ .state = "error", .msg = "Work failed" },
        .timeout => .{ .state = "error", .msg = "Run timed out" },
        .budget_limit => .{ .state = "error", .msg = "Run reached its cost budget" },
        .turn_limit => .{ .state = "error", .msg = "Run reached its turn limit" },
        .output_limit => .{ .state = "error", .msg = "Model reached its output limit" },
    };
}

/// Enabled by `JIG_PROGRAM_STATUS=1`, disabled by `0`, and auto-enabled inside
/// direct Rex terminal blocks (`REX_BLOCK=block:*`) outside tmux/screen.
pub fn enabledFromEnv(env: *const std.process.Environ.Map) bool {
    const setting = std.mem.trim(u8, util.getenv(env, "JIG_PROGRAM_STATUS"), " \t\r\n");
    if (std.mem.eql(u8, setting, "0")) return false;
    if (std.mem.eql(u8, setting, "1")) return true;
    if (setting.len > 0) return false;
    if (util.getenv(env, "TMUX").len > 0 or util.getenv(env, "STY").len > 0) return false;
    return std.mem.startsWith(u8, util.getenv(env, "REX_BLOCK"), "block:");
}

pub fn buildSequence(a: Allocator, status: Status) Allocator.Error!?[]const u8 {
    const f = fields(status);
    if (f.state.len == 0) return null;
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "\x1b]7501;state={s}:app={s}", .{ f.state, app_name });
    if (f.kind.len > 0) try out.print(a, ":kind={s}", .{f.kind});
    if (f.msg.len > 0) {
        const enc_len = std.base64.standard.Encoder.calcSize(f.msg.len);
        const b64 = try a.alloc(u8, enc_len);
        _ = std.base64.standard.Encoder.encode(b64, f.msg);
        try out.print(a, ":msg={s}", .{b64});
    }
    try out.appendSlice(a, "\x1b\\");
    const seq: []const u8 = try out.toOwnedSlice(a);
    return seq;
}

/// Maps a completed turn to the terminal record state.
pub fn completedStatus(stop_reason: []const u8, had_err: bool) Status {
    if (std.mem.eql(u8, stop_reason, "cancelled")) return .idle;
    if (std.mem.eql(u8, stop_reason, "timeout") or std.mem.eql(u8, stop_reason, "connect_timeout") or std.mem.eql(u8, stop_reason, "idle_timeout")) return .timeout;
    if (std.mem.eql(u8, stop_reason, "max_turns")) return .turn_limit;
    if (std.mem.eql(u8, stop_reason, "max_cost") or std.mem.eql(u8, stop_reason, "cost_limit") or std.mem.eql(u8, stop_reason, "budget")) return .budget_limit;
    if (std.mem.eql(u8, stop_reason, "max_tokens") or std.mem.eql(u8, stop_reason, "length")) return .output_limit;
    if (had_err) return .failed;
    if (std.mem.eql(u8, stop_reason, "end_turn") or std.mem.eql(u8, stop_reason, "stop") or stop_reason.len == 0) return .done;
    return .failed;
}

test "OSC 7501 sequence encodes state, app, kind, and base64 msg" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("\x1b]7501;state=idle:app=jig\x1b\\", (try buildSequence(a, .idle)).?);
    try std.testing.expectEqualStrings(
        "\x1b]7501;state=blocked:app=jig:kind=permission:msg=V2FpdGluZyBmb3IgdG9vbCBhcHByb3ZhbA==\x1b\\",
        (try buildSequence(a, .wait_permission)).?,
    );
    try std.testing.expectEqualStrings(
        "\x1b]7501;state=error:app=jig:msg=V29yayBmYWlsZWQ=\x1b\\",
        (try buildSequence(a, .failed)).?,
    );
    try std.testing.expect((try buildSequence(a, .unreported)) == null);
}

test "program status env gating" {
    const gpa = std.testing.allocator;
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    try std.testing.expect(!enabledFromEnv(&env));
    try env.put("REX_BLOCK", "block:test");
    try std.testing.expect(enabledFromEnv(&env));
    try env.put("TMUX", "1");
    try std.testing.expect(!enabledFromEnv(&env));
    try env.put("JIG_PROGRAM_STATUS", "1");
    try std.testing.expect(enabledFromEnv(&env));
    try env.put("JIG_PROGRAM_STATUS", "0");
    try std.testing.expect(!enabledFromEnv(&env));
}

test "completed turn stop reasons map to OSC 7501 states" {
    try std.testing.expectEqual(Status.done, completedStatus("end_turn", false));
    try std.testing.expectEqual(Status.idle, completedStatus("cancelled", true));
    try std.testing.expectEqual(Status.timeout, completedStatus("timeout", true));
    try std.testing.expectEqual(Status.turn_limit, completedStatus("max_turns", true));
    try std.testing.expectEqual(Status.output_limit, completedStatus("max_tokens", false));
    try std.testing.expectEqual(Status.failed, completedStatus("error", true));
}
