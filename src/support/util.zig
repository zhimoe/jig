//! Small shared helpers: ids, clocks, UTF-8-safe text shaping, paths.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const path = Io.Dir.path;

pub fn nowNs(io: Io) i64 {
    return @intCast(Io.Clock.real.now(io).toNanoseconds());
}

pub fn monoMs(io: Io) i64 {
    return Io.Clock.awake.now(io).toMilliseconds();
}

pub fn newId(a: Allocator, io: Io, prefix: []const u8) Allocator.Error![]u8 {
    var rnd: [4]u8 = undefined;
    io.random(&rnd);
    const ts: u64 = @bitCast(nowNs(io));
    return a.print("{s}{x:0>16}{x}", .{ prefix, ts, rnd });
}

pub fn isContinuation(b: u8) bool {
    return b & 0xC0 == 0x80;
}

/// Cuts `s` to at most `max` bytes without splitting a UTF-8 sequence.
pub fn cutUtf8(s: []const u8, max: usize) []const u8 {
    if (s.len <= max) return s;
    var cut = max;
    while (cut > 0 and isContinuation(s[cut])) cut -= 1;
    return s[0..cut];
}

pub fn firstLine(s: []const u8, max: usize) []const u8 {
    const line = if (std.mem.findScalar(u8, s, '\n')) |i| s[0..i] else s;
    return cutUtf8(line, max);
}

pub fn trimSpace(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \t\r\n");
}

pub fn approxTokens(n_bytes: usize) i64 {
    return @intCast((n_bytes + 3) / 4);
}

pub fn truncateMiddle(a: Allocator, s: []const u8, max_bytes: usize) Allocator.Error![]const u8 {
    if (s.len <= max_bytes) return s;
    var head = max_bytes * 2 / 3;
    const tail = max_bytes - head;
    while (head > 0 and isContinuation(s[head])) head -= 1;
    var start_tail = s.len - tail;
    while (start_tail < s.len and isContinuation(s[start_tail])) start_tail += 1;
    return a.print("{s}\n\n[... {d} bytes elided ...]\n\n{s}", .{ s[0..head], start_tail - head, s[start_tail..] });
}

pub fn replaceAll(a: Allocator, s: []const u8, needle: []const u8, repl: []const u8) Allocator.Error![]const u8 {
    if (needle.len == 0 or std.mem.find(u8, s, needle) == null) return s;
    return std.mem.replaceOwned(u8, a, s, needle, repl);
}

pub fn humanTokens(buf: []u8, n: i64) []const u8 {
    const f: f64 = @floatFromInt(n);
    return (if (n >= 1_000_000)
        std.mem.print(buf, "{d:.1}M", .{f / 1e6})
    else if (n >= 1000)
        std.mem.print(buf, "{d:.1}k", .{f / 1e3})
    else
        std.mem.print(buf, "{d}", .{n})) catch "?";
}

/// Compact status-line token count shared with mote/ris:
/// 1.2k below 10k, integer k below 1M, one decimal M above.
pub fn humanTokensCompact(buf: []u8, n: i64) []const u8 {
    if (n <= 0) return "0";
    const f: f64 = @floatFromInt(n);
    return (if (n >= 1_000_000)
        std.mem.print(buf, "{d:.1}M", .{f / 1e6})
    else if (n >= 10_000)
        std.mem.print(buf, "{d}k", .{@divTrunc(n, 1000)})
    else if (n >= 1_000)
        std.mem.print(buf, "{d:.1}k", .{f / 1e3})
    else
        std.mem.print(buf, "{d}", .{n})) catch "?";
}

pub fn humanDuration(buf: []u8, ms_in: i64) []const u8 {
    const ms = @max(ms_in, 0);
    if (ms < 1000) return std.mem.print(buf, "{d}ms", .{ms}) catch "?";
    if (ms < 10_000) {
        const secs: f64 = @as(f64, @floatFromInt(ms)) / 1000.0;
        return std.mem.print(buf, "{d:.1}s", .{secs}) catch "?";
    }
    if (ms < 60_000) return std.mem.print(buf, "{d}s", .{@divTrunc(ms, 1000)}) catch "?";
    if (ms < 3_600_000) {
        const mins = @divTrunc(ms, 60_000);
        const secs = @divTrunc(@mod(ms, 60_000), 1000);
        return (if (secs == 0)
            std.mem.print(buf, "{d}m", .{mins})
        else
            std.mem.print(buf, "{d}m {d}s", .{ mins, secs })) catch "?";
    }
    const hrs = @divTrunc(ms, 3_600_000);
    const mins = @divTrunc(@mod(ms, 3_600_000), 60_000);
    return (if (mins == 0)
        std.mem.print(buf, "{d}h", .{hrs})
    else
        std.mem.print(buf, "{d}h {d}m", .{ hrs, mins })) catch "?";
}

pub fn join(a: Allocator, parts: []const []const u8) Allocator.Error![]u8 {
    return path.join(a, parts);
}

pub fn dirname(p: []const u8) []const u8 {
    return path.dirname(p) orelse ".";
}

pub fn basename(p: []const u8) []const u8 {
    return path.basename(p);
}

pub fn homeDir(env: *const std.process.Environ.Map) []const u8 {
    if (builtin.target.os.tag == .windows) {
        if (env.get("USERPROFILE")) |h| if (h.len > 0) return h;
    }
    if (env.get("HOME")) |h| if (h.len > 0) return h;
    if (builtin.target.os.tag == .windows) {
        if (env.get("HOMEDRIVE")) |d| if (env.get("HOMEPATH")) |p| {
            _ = d;
            return p;
        };
    }
    return "";
}

pub fn getenv(env: *const std.process.Environ.Map, name: []const u8) []const u8 {
    return env.get(name) orelse "";
}

pub fn tempDir(env: *const std.process.Environ.Map) []const u8 {
    if (builtin.target.os.tag == .windows) {
        if (env.get("TEMP")) |t| if (t.len > 0) return t;
        if (env.get("TMP")) |t| if (t.len > 0) return t;
        return "C:\\Windows\\Temp";
    }
    if (env.get("TMPDIR")) |t| if (t.len > 0) return t;
    return "/tmp";
}

pub fn readFile(a: Allocator, io: Io, p: []const u8, limit: usize) ?[]u8 {
    return Io.Dir.cwd().readFileAlloc(io, p, a, .limited(limit)) catch null;
}

pub fn writeFile(io: Io, p: []const u8, data: []const u8) !void {
    const dir = dirname(p);
    if (dir.len > 0) Io.Dir.cwd().createDirPath(io, dir) catch {};
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = p, .data = data });
}

pub fn exists(io: Io, p: []const u8) bool {
    Io.Dir.cwd().access(io, p, .{}) catch return false;
    return true;
}

/// Resolves `p_in` against `cwd` (expanding `~`), canonicalizing existing
/// components through realpath while preserving non-existent tails. This keeps
/// symlinked workspaces and new files on the same lexical root.
pub fn canonicalPath(a: Allocator, io: Io, env: *const std.process.Environ.Map, cwd: []const u8, p_in: []const u8) Allocator.Error![]const u8 {
    var p = if (p_in.len == 0) "." else p_in;
    if (std.mem.startsWith(u8, p, "~/")) p = try join(a, &.{ homeDir(env), p[2..] });
    const clean = try path.resolve(a, if (path.isAbsolute(p)) &.{p} else &.{ cwd, p });
    var head: []const u8 = clean;
    var tail: []const u8 = "";
    while (true) {
        if (Io.Dir.cwd().realPathFileAlloc(io, head, a)) |resolved| {
            if (tail.len == 0) return resolved;
            return join(a, &.{ resolved, tail });
        } else |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {},
        }
        const parent = path.dirname(head) orelse return clean;
        if (std.mem.eql(u8, parent, head)) return clean;
        const base = path.basename(head);
        tail = if (tail.len == 0) base else try join(a, &.{ base, tail });
        head = parent;
    }
}

/// Lossy UTF-8 cleaning: invalid bytes become U+FFFD. Never fails, so file
/// contents with malformed bytes cannot crash display or JSON encoding.
pub fn utf8Lossy(a: Allocator, s: []const u8) Allocator.Error![]u8 {
    if (std.unicode.utf8ValidateSlice(s)) return a.dupe(u8, s);
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        const len = std.unicode.utf8ByteSequenceLength(s[i]) catch {
            try out.appendSlice(a, "\u{FFFD}");
            i += 1;
            continue;
        };
        if (i + len > s.len) {
            try out.appendSlice(a, "\u{FFFD}");
            i += 1;
            continue;
        }
        const seq = s[i..][0..len];
        if (decodeUtf8(seq)) |_| {
            try out.appendSlice(a, seq);
            i += len;
        } else |_| {
            try out.appendSlice(a, "\u{FFFD}");
            i += 1;
        }
    }
    return out.toOwnedSlice(a);
}

/// Validates a single UTF-8 sequence and decodes it without the deprecated
/// fixed-length decoder (which asserts the lead byte matches the length).
pub fn decodeUtf8(seq: []const u8) error{InvalidUtf8}!u21 {
    if (seq.len == 0) return error.InvalidUtf8;
    const len = std.unicode.utf8ByteSequenceLength(seq[0]) catch return error.InvalidUtf8;
    if (len != seq.len) return error.InvalidUtf8;
    return switch (len) {
        1 => seq[0],
        2 => std.unicode.utf8Decode2(seq[0..2].*) catch error.InvalidUtf8,
        3 => std.unicode.utf8Decode3(seq[0..3].*) catch error.InvalidUtf8,
        4 => std.unicode.utf8Decode4(seq[0..4].*) catch error.InvalidUtf8,
        else => error.InvalidUtf8,
    };
}

/// Escapes invalid UTF-8 bytes as `\xNN` and keeps valid UTF-8, for tool output
/// where exact bytes matter. Valid text passes through unchanged.
pub fn escapeInvalidUtf8(a: Allocator, s: []const u8) Allocator.Error![]u8 {
    if (std.unicode.utf8ValidateSlice(s)) return a.dupe(u8, s);
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        const len = std.unicode.utf8ByteSequenceLength(s[i]) catch {
            try out.print(a, "\\x{x:0>2}", .{s[i]});
            i += 1;
            continue;
        };
        if (i + len <= s.len) {
            const seq = s[i..][0..len];
            if (decodeUtf8(seq)) |_| {
                try out.appendSlice(a, seq);
                i += len;
                continue;
            } else |_| {}
        }
        try out.print(a, "\\x{x:0>2}", .{s[i]});
        i += 1;
    }
    return out.toOwnedSlice(a);
}

pub fn lessThan(_: void, x: []const u8, y: []const u8) bool {
    return std.mem.lessThan(u8, x, y);
}

test "utf8 helpers" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("héllo", try escapeInvalidUtf8(a, "héllo"));
    try std.testing.expectEqualStrings("a\\xffb", try escapeInvalidUtf8(a, "a\xffb"));
    try std.testing.expectEqualStrings("旧版\r\n🚀", try utf8Lossy(a, "旧版\r\n🚀"));
}

test "text shaping" {
    try std.testing.expectEqualStrings("hello", firstLine("hello\nworld", 10));
    try std.testing.expectEqualStrings("h", firstLine("héllo", 2));
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("1.2s", humanDuration(&buf, 1200));
    try std.testing.expectEqualStrings("2m 15s", humanDuration(&buf, 135_000));
    try std.testing.expectEqualStrings("0", humanTokensCompact(&buf, 0));
    try std.testing.expectEqualStrings("999", humanTokensCompact(&buf, 999));
    try std.testing.expectEqualStrings("3.4k", humanTokensCompact(&buf, 3_400));
    try std.testing.expectEqualStrings("12k", humanTokensCompact(&buf, 12_000));
    try std.testing.expectEqualStrings("1.2M", humanTokensCompact(&buf, 1_200_000));
}
