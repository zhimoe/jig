//! Tiny deterministic property-test generator (zero dependencies).
//!
//! Property tests live beside the modules they exercise and use
//! `std.testing.allocator`, so a failing case still reports leaks/UAF. Each
//! test runs a fixed number of seeded cases; print/keep the seed in the
//! assertion message to reproduce a failure.

const std = @import("std");

pub const Rng = struct {
    state: u64,

    pub fn init(seed: u64) Rng {
        return .{ .state = if (seed == 0) 0x9e3779b97f4a7c15 else seed };
    }

    pub fn next(self: *Rng) u64 {
        var x = self.state;
        x ^= x >> 12;
        x ^= x << 25;
        x ^= x >> 27;
        self.state = x;
        return x *% 0x2545F4914F6CDD1D;
    }

    /// Uniform in [0, n). Returns 0 for n <= 1.
    pub fn below(self: *Rng, n: usize) usize {
        if (n <= 1) return 0;
        return @intCast(self.next() % @as(u64, @intCast(n)));
    }

    pub fn range(self: *Rng, min: usize, max_inclusive: usize) usize {
        if (max_inclusive <= min) return min;
        return min + self.below(max_inclusive - min + 1);
    }

    pub fn boolean(self: *Rng) bool {
        return (self.next() & 1) != 0;
    }

    pub fn fill(self: *Rng, out: []u8, alphabet: []const u8) void {
        if (alphabet.len == 0) {
            @memset(out, 0);
            return;
        }
        for (out) |*b| b.* = alphabet[self.below(alphabet.len)];
    }

    pub fn bytes(self: *Rng, out: []u8) void {
        for (out) |*b| b.* = @truncate(self.next());
    }
};

test "proptest rng is deterministic and covers ranges" {
    var a = Rng.init(42);
    var b = Rng.init(42);
    try std.testing.expectEqual(a.next(), b.next());
    var r = Rng.init(7);
    for (0..200) |_| {
        const v = r.range(3, 7);
        try std.testing.expect(v >= 3 and v <= 7);
    }
}
