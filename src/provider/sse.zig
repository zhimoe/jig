//! Incremental Server-Sent Events parser (WHATWG event-stream subset):
//! `event:` and `data:` fields, multi-line data, CRLF tolerance, comments.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Handler = struct {
    ctx: *anyopaque,
    func: *const fn (ctx: *anyopaque, event: []const u8, data: []const u8) void,
    /// Optional callback invoked after a full network chunk is parsed (e.g. to
    /// flush coalesced token deltas with zero added latency).
    flush_fn: ?*const fn (ctx: *anyopaque) void = null,

    pub fn init(ptr: anytype, comptime f: fn (@TypeOf(ptr), []const u8, []const u8) void) Handler {
        const P = @TypeOf(ptr);
        return .{ .ctx = @ptrCast(ptr), .func = struct {
            fn call(ctx: *anyopaque, event: []const u8, data: []const u8) void {
                f(@as(P, @ptrCast(@alignCast(ctx))), event, data);
            }
        }.call };
    }

    pub fn initWithFlush(ptr: anytype, comptime f: fn (@TypeOf(ptr), []const u8, []const u8) void, comptime fl: fn (@TypeOf(ptr)) void) Handler {
        const P = @TypeOf(ptr);
        return .{
            .ctx = @ptrCast(ptr),
            .func = struct {
                fn call(ctx: *anyopaque, event: []const u8, data: []const u8) void {
                    f(@as(P, @ptrCast(@alignCast(ctx))), event, data);
                }
            }.call,
            .flush_fn = struct {
                fn call(ctx: *anyopaque) void {
                    fl(@as(P, @ptrCast(@alignCast(ctx))));
                }
            }.call,
        };
    }

    pub fn flush(h: Handler) void {
        if (h.flush_fn) |fl| fl(h.ctx);
    }
};

pub const Parser = struct {
    gpa: Allocator,
    handler: Handler,
    line: std.ArrayList(u8) = .empty,
    event: std.ArrayList(u8) = .empty,
    data: std.ArrayList(u8) = .empty,
    n_data: usize = 0,

    pub fn init(gpa: Allocator, handler: Handler) Parser {
        return .{ .gpa = gpa, .handler = handler };
    }

    pub fn deinit(p: *Parser) void {
        p.line.deinit(p.gpa);
        p.event.deinit(p.gpa);
        p.data.deinit(p.gpa);
    }

    pub fn feed(p: *Parser, chunk: []const u8) Allocator.Error!void {
        var rest = chunk;
        while (std.mem.findScalar(u8, rest, '\n')) |i| {
            if (p.line.items.len == 0) {
                const line = std.mem.trimEnd(u8, rest[0..i], "\r");
                rest = rest[i + 1 ..];
                try p.processLine(line);
            } else {
                try p.line.appendSlice(p.gpa, rest[0..i]);
                rest = rest[i + 1 ..];
                const line = std.mem.trimEnd(u8, p.line.items, "\r");
                try p.processLine(line);
                p.line.clearRetainingCapacity();
            }
        }
        if (rest.len > 0) try p.line.appendSlice(p.gpa, rest);
    }

    /// Flushes a trailing event that was not terminated by a blank line.
    pub fn finish(p: *Parser) Allocator.Error!void {
        if (p.line.items.len > 0) {
            try p.processLine(p.line.items);
            p.line.clearRetainingCapacity();
        }
        try p.processLine("");
    }

    fn processLine(p: *Parser, line: []const u8) Allocator.Error!void {
        if (line.len == 0) {
            if (p.n_data > 0) {
                const ev = if (p.event.items.len > 0) p.event.items else "message";
                p.handler.func(p.handler.ctx, ev, p.data.items);
            }
            p.event.clearRetainingCapacity();
            p.data.clearRetainingCapacity();
            p.n_data = 0;
            return;
        }
        if (line[0] == ':') return;
        var field = line;
        var value: []const u8 = "";
        if (std.mem.findScalar(u8, line, ':')) |i| {
            field = line[0..i];
            value = line[i + 1 ..];
            if (std.mem.startsWith(u8, value, " ")) value = value[1..];
        }
        if (std.mem.eql(u8, field, "event")) {
            p.event.clearRetainingCapacity();
            try p.event.appendSlice(p.gpa, value);
        } else if (std.mem.eql(u8, field, "data")) {
            if (p.n_data > 0) try p.data.append(p.gpa, '\n');
            try p.data.appendSlice(p.gpa, value);
            p.n_data += 1;
        }
    }
};

test Parser {
    const Collect = struct {
        buf: std.ArrayList(u8) = .empty,
        fn on(self: *@This(), event: []const u8, data: []const u8) void {
            self.buf.print(std.testing.allocator, "[{s}|{s}]", .{ event, data }) catch {};
        }
    };
    var c: Collect = .{};
    defer c.buf.deinit(std.testing.allocator);
    var p: Parser = .init(std.testing.allocator, .init(&c, Collect.on));
    defer p.deinit();
    try p.feed("event: a\r\ndata: 1\ndata: 2\n\n: comment\nda");
    try p.feed("ta: x\n\ndata: tail");
    try p.finish();
    try std.testing.expectEqualStrings("[a|1\n2][message|x][message|tail]", c.buf.items);
}

test "property SSE parser: arbitrary chunking yields identical events" {
    const prop = @import("../support/proptest.zig");
    const gpa = std.testing.allocator;
    const Collector = struct {
        out: std.ArrayList(u8) = .empty,
        gpa: std.mem.Allocator,
        fn on(self: *@This(), event: []const u8, data: []const u8) void {
            self.out.print(self.gpa, "[{s}|{s}]", .{ event, data }) catch {};
        }
    };
    const seeds = [_]u64{ 1, 2, 3, 0xabcdef };
    for (seeds) |s0| {
        var rng = prop.Rng.init(s0);
        for (0..60) |_| {
            var raw: std.ArrayList(u8) = .empty;
            defer raw.deinit(gpa);
            var expect: std.ArrayList(u8) = .empty;
            defer expect.deinit(gpa);
            const n_events = 1 + rng.below(5);
            for (0..n_events) |_| {
                var name_buf: [8]u8 = undefined;
                const name_len = rng.below(name_buf.len + 1);
                rng.fill(name_buf[0..name_len], "abcxyz");
                const name = name_buf[0..name_len];
                if (name_len > 0) try raw.print(gpa, "event: {s}\n", .{name});
                var data_acc: std.ArrayList(u8) = .empty;
                defer data_acc.deinit(gpa);
                const n_data = 1 + rng.below(3);
                for (0..n_data) |j| {
                    var val_buf: [16]u8 = undefined;
                    const val_len = rng.below(val_buf.len + 1);
                    rng.fill(val_buf[0..val_len], "abc123 :;,.");
                    if (j > 0) try data_acc.append(gpa, '\n');
                    try data_acc.appendSlice(gpa, val_buf[0..val_len]);
                    try raw.print(gpa, "data: {s}\n", .{val_buf[0..val_len]});
                }
                try raw.append(gpa, '\n');
                const ev_name = if (name_len > 0) name else "message";
                try expect.print(gpa, "[{s}|{s}]", .{ ev_name, data_acc.items });
            }

            var c1: Collector = .{ .gpa = gpa };
            defer c1.out.deinit(gpa);
            var p1 = Parser.init(gpa, Handler.init(&c1, Collector.on));
            defer p1.deinit();
            try p1.feed(raw.items);
            try p1.finish();

            var c2: Collector = .{ .gpa = gpa };
            defer c2.out.deinit(gpa);
            var p2 = Parser.init(gpa, Handler.init(&c2, Collector.on));
            defer p2.deinit();
            var pos: usize = 0;
            while (pos < raw.items.len) {
                const step = 1 + rng.below(9);
                const end = @min(pos + step, raw.items.len);
                try p2.feed(raw.items[pos..end]);
                pos = end;
            }
            try p2.finish();
            try std.testing.expectEqualStrings(expect.items, c1.out.items);
            try std.testing.expectEqualStrings(expect.items, c2.out.items);
        }
    }
}
