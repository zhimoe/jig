//! Thread-safe interactive tool-approval gate shared across TUI, RPC, and HTTP/SSE
//! frontends. A worker thread blocks in `request()` until the UI or protocol thread
//! calls `resolve()` or cancels via `Cancel`.

const std = @import("std");
const Io = std.Io;
const Cancel = @import("../support/cancel.zig").Cancel;

pub const Snapshot = struct {
    waiting: bool = false,
    id: u64 = 0,
    tool: [64]u8 = undefined,
    tool_len: usize = 0,
    summary: [256]u8 = undefined,
    summary_len: usize = 0,
    input: [1024]u8 = undefined,
    input_len: usize = 0,

    pub fn toolSlice(self: *const Snapshot) []const u8 {
        return self.tool[0..self.tool_len];
    }
    pub fn summarySlice(self: *const Snapshot) []const u8 {
        return self.summary[0..self.summary_len];
    }
    pub fn inputSlice(self: *const Snapshot) []const u8 {
        return self.input[0..self.input_len];
    }
};

pub const Gate = struct {
    mutex: Io.Mutex = .init,
    waiting: bool = false,
    decided: bool = false,
    answer: ?bool = null,
    id: u64 = 0,
    tool: [64]u8 = undefined,
    tool_len: usize = 0,
    summary: [256]u8 = undefined,
    summary_len: usize = 0,
    input: [1024]u8 = undefined,
    input_len: usize = 0,

    /// Arms the gate for an approval decision before waiting.
    pub fn arm(self: *Gate, io: Io, id: u64, tool: []const u8, summary: []const u8, input: []const u8) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.id = id;
        const tl = @min(tool.len, self.tool.len);
        @memcpy(self.tool[0..tl], tool[0..tl]);
        self.tool_len = tl;
        const sl = @min(summary.len, self.summary.len);
        @memcpy(self.summary[0..sl], summary[0..sl]);
        self.summary_len = sl;
        const il = @min(input.len, self.input.len);
        @memcpy(self.input[0..il], input[0..il]);
        self.input_len = il;
        self.answer = null;
        self.decided = false;
        self.waiting = true;
    }

    /// Blocks until `resolve` or `denyPending` is called, or `cancel` is triggered.
    pub fn waitDecision(self: *Gate, io: Io, cancel: ?*const Cancel) bool {
        while (true) {
            self.mutex.lockUncancelable(io);
            if (self.decided) {
                const ans = self.answer orelse false;
                self.decided = false;
                self.answer = null;
                self.waiting = false;
                self.mutex.unlock(io);
                return ans;
            }
            self.mutex.unlock(io);
            if (cancel) |c| {
                if (c.requested()) {
                    self.mutex.lockUncancelable(io);
                    self.waiting = false;
                    self.decided = false;
                    self.answer = null;
                    self.mutex.unlock(io);
                    return false;
                }
            }
            Io.sleep(io, Io.Duration.fromMilliseconds(25), .awake) catch {};
        }
    }

    /// Resolves a waiting approval. `id == 0` matches any waiting request.
    pub fn resolve(self: *Gate, io: Io, id: u64, allow: bool) bool {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.waiting and (id == 0 or self.id == id)) {
            self.answer = allow;
            self.decided = true;
            return true;
        }
        return false;
    }

    /// Denies any currently waiting approval (used during cancel/shutdown).
    pub fn denyPending(self: *Gate, io: Io) void {
        _ = self.resolve(io, 0, false);
    }

    pub fn isWaiting(self: *Gate, io: Io) bool {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.waiting;
    }

    pub fn snapshot(self: *Gate, io: Io) ?Snapshot {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (!self.waiting) return null;
        var out: Snapshot = .{
            .waiting = true,
            .id = self.id,
            .tool_len = self.tool_len,
            .summary_len = self.summary_len,
            .input_len = self.input_len,
        };
        @memcpy(out.tool[0..self.tool_len], self.tool[0..self.tool_len]);
        @memcpy(out.summary[0..self.summary_len], self.summary[0..self.summary_len]);
        @memcpy(out.input[0..self.input_len], self.input[0..self.input_len]);
        return out;
    }
};

test "approval gate arm, snapshot, resolve, and cancel" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var gate: Gate = .{};
    try std.testing.expect(!gate.isWaiting(io));
    gate.arm(io, 7, "bash", "echo hi", "{\"command\":\"echo hi\"}");
    try std.testing.expect(gate.isWaiting(io));

    const snap = gate.snapshot(io).?;
    try std.testing.expectEqual(@as(u64, 7), snap.id);
    try std.testing.expectEqualStrings("bash", snap.toolSlice());
    try std.testing.expectEqualStrings("echo hi", snap.summarySlice());

    try std.testing.expect(!gate.resolve(io, 99, true));
    try std.testing.expect(gate.resolve(io, 7, true));
    try std.testing.expect(gate.waitDecision(io, null));
    try std.testing.expect(!gate.isWaiting(io));

    var cancel: Cancel = .{};
    gate.arm(io, 8, "write", "a.txt", "{}");
    cancel.cancel();
    try std.testing.expect(!gate.waitDecision(io, &cancel));
    try std.testing.expect(!gate.isWaiting(io));
}

test "approval gate handles concurrent waiter and resolver" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var gate: Gate = .{};

    const Shared = struct {
        gate: *Gate,
        io: Io,
        results: []bool,
        fn waiter(self: @This()) void {
            for (self.results, 0..) |*out, idx| {
                const id: u64 = @intCast(idx + 1);
                self.gate.arm(self.io, id, "write", "file.txt", "{\"path\":\"file.txt\"}");
                out.* = self.gate.waitDecision(self.io, null);
            }
        }
        fn resolver(self: @This()) void {
            for (self.results, 0..) |_, idx| {
                const id: u64 = @intCast(idx + 1);
                while (true) {
                    if (self.gate.snapshot(self.io)) |snap| {
                        if (snap.id == id) {
                            if (std.mem.eql(u8, snap.toolSlice(), "write") and
                                std.mem.eql(u8, snap.inputSlice(), "{\"path\":\"file.txt\"}"))
                            {
                                _ = self.gate.resolve(self.io, id, idx % 2 == 0);
                                break;
                            }
                        }
                    }
                    Io.sleep(self.io, Io.Duration.fromMilliseconds(1), .awake) catch {};
                }
            }
        }
    };
    var results: [6]bool = @splat(false);
    const shared: Shared = .{ .gate = &gate, .io = io, .results = &results };
    const resolver_thread = try std.Thread.spawn(.{}, Shared.resolver, .{shared});
    const waiter_thread = try std.Thread.spawn(.{}, Shared.waiter, .{shared});
    waiter_thread.join();
    resolver_thread.join();
    for (results, 0..) |got, idx| try std.testing.expectEqual(idx % 2 == 0, got);
    try std.testing.expect(!gate.isWaiting(io));

    // Cancellation racing a resolver: the waiter must wake up and report deny.
    var cancel: Cancel = .{};
    const CancelShared = struct {
        gate: *Gate,
        io: Io,
        cancel: *Cancel,
        fn waiter(self: @This()) bool {
            self.gate.arm(self.io, 99, "bash", "echo hi", "{}");
            return self.gate.waitDecision(self.io, self.cancel);
        }
        fn canceller(self: @This()) void {
            self.cancel.cancel();
            _ = self.gate.denyPending(self.io);
        }
    };
    const cancel_shared: CancelShared = .{ .gate = &gate, .io = io, .cancel = &cancel };
    const cancel_thread = try std.Thread.spawn(.{}, CancelShared.canceller, .{cancel_shared});
    const allowed = cancel_shared.waiter();
    cancel_thread.join();
    try std.testing.expect(!allowed);
    try std.testing.expect(!gate.isWaiting(io));
    try std.testing.expect(cancel.requested());
    cancel.reset();
}
