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
