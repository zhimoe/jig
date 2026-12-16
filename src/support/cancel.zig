//! Cooperative cancellation flag shared by a turn, its tools, and sub-agents.

const std = @import("std");

pub const Cancel = struct {
    flag: std.atomic.Value(bool) = .init(false),

    pub fn requested(self: *const Cancel) bool {
        return self.flag.load(.acquire);
    }

    pub fn cancel(self: *Cancel) void {
        self.flag.store(true, .release);
    }

    pub fn reset(self: *Cancel) void {
        self.flag.store(false, .release);
    }
};

test "cancellation flag is visible across threads" {
    var cancel: Cancel = .{};
    var acquired: std.atomic.Value(bool) = .init(false);
    const Worker = struct {
        fn run(c: *Cancel, ready: *std.atomic.Value(bool)) void {
            ready.store(true, .release);
            while (!c.requested()) std.atomic.spinLoopHint();
        }
    };
    const worker = try std.Thread.spawn(.{}, Worker.run, .{ &cancel, &acquired });
    while (!acquired.load(.acquire)) std.atomic.spinLoopHint();
    cancel.cancel();
    worker.join();
    try std.testing.expect(cancel.requested());
    cancel.reset();
    try std.testing.expect(!cancel.requested());
}
