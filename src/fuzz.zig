//! Fuzz targets for jig's hand-written parsers.
//!
//! Run `zig build fuzz` to replay the inline seeds, or
//! `zig build fuzz --fuzz=<iterations>` to search for new inputs. Each target
//! uses `std.testing.allocator`, so a leak, UAF, or out-of-bounds access on any
//! input fails the run. Inputs are bounded so a target cannot allocate
//! unbounded memory even in Debug/ReleaseSafe builds.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const json = @import("support/json.zig");
const sse = @import("provider/sse.zig");
const regex = @import("coding/regex.zig");
const mcp = @import("coding/mcp.zig");
const session = @import("agent/session.zig");
const term = @import("tui/term.zig");

/// Encodes a comptime seed the way `std.testing.Smith.slice` reads replay
/// inputs: a little-endian u32 length followed by the bytes.
fn seed(comptime bytes: []const u8) []const u8 {
    const encoded = comptime blk: {
        var buf: [4 + bytes.len]u8 = undefined;
        std.mem.writeInt(u32, buf[0..4], bytes.len, .little);
        @memcpy(buf[4..], bytes);
        break :blk buf;
    };
    return &encoded;
}

test "fuzz: provider SSE parser accepts arbitrary bytes" {
    const Collector = struct {
        events: usize = 0,
        payload_bytes: usize = 0,
        fn on(self: *@This(), event: []const u8, data: []const u8) void {
            self.events += 1;
            self.payload_bytes += event.len + data.len;
        }
    };
    const Runner = struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            var buf: [4096]u8 = undefined;
            const raw = buf[0..smith.slice(&buf)];
            var collector: Collector = .{};
            var parser = sse.Parser.init(std.testing.allocator, sse.Handler.init(&collector, Collector.on));
            defer parser.deinit();

            // Feed in irregular chunk sizes to exercise line reassembly.
            var pos: usize = 0;
            while (pos < raw.len) {
                const step = 1 + (raw[pos] % 23);
                const end = @min(pos + step, raw.len);
                try parser.feed(raw[pos..end]);
                pos = end;
            }
            try parser.finish();
            try std.testing.expect(collector.events <= raw.len + 1);
        }
    };
    const seeds = [_][]const u8{
        seed(""),
        seed("data: hi\n\n"),
        seed("event: a\r\ndata: 1\ndata: 2\n\n: comment\ndata: x\n\n"),
        seed("data:no-space\r\n\r\n"),
    };
    try std.testing.fuzz({}, Runner.run, .{ .corpus = &seeds });
}

test "fuzz: JSON parse, clone, quote and stringify helpers" {
    const Runner = struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            var buf: [2048]u8 = undefined;
            const raw = buf[0..smith.slice(&buf)];
            var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();

            if (json.parseOrNull(a, raw)) |v| {
                _ = json.encodedLen(v);
                _ = json.hashValue(v, 0x1234);
                _ = try json.stringify(a, v);
                const cloned = try json.clone(a, v);
                _ = json.str(cloned, "type");
                _ = json.int(cloned, "n");
                _ = json.float(cloned, "f");
                _ = json.boolOr(cloned, "ok", false);
                _ = json.items(cloned);
            }
            _ = try json.quote(a, raw);
            var out: [8192]u8 = undefined;
            var writer = Io.Writer.fixed(&out);
            json.writeString(&writer, raw) catch {};
        }
    };
    const seeds = [_][]const u8{
        seed(""),
        seed("null"),
        seed("{\"type\":\"text\",\"text\":\"hi\\u2028\",\"n\":3,\"f\":1.5,\"ok\":true}"),
        seed("[1,2,{\"nested\":[null,false]}]"),
        seed("{\"broken\":"),
    };
    try std.testing.fuzz({}, Runner.run, .{ .corpus = &seeds });
}

test "fuzz: bounded regex engine compiles and matches safely" {
    const Runner = struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            var buf: [512]u8 = undefined;
            const input = buf[0..smith.slice(&buf)];
            const split = std.mem.findScalar(u8, input, '\n') orelse input.len;
            const pattern_text = input[0..split];
            const text = if (split < input.len) input[split + 1 ..] else "";

            var pattern = regex.Pattern.compile(std.testing.allocator, pattern_text, false) catch |err| switch (err) {
                error.InvalidPattern => return,
                error.OutOfMemory => return err,
            };
            defer pattern.deinit();

            if (pattern.find(text)) |m| {
                try std.testing.expect(m.start <= m.end);
                try std.testing.expect(m.end <= text.len);
            }
            const all = try pattern.findAll(std.testing.allocator, text);
            defer std.testing.allocator.free(all);
            for (all) |m| {
                try std.testing.expect(m.start <= m.end);
                try std.testing.expect(m.end <= text.len);
            }
        }
    };
    const seeds = [_][]const u8{
        seed("foo|bar\nxxbarxx"),
        seed("a+b*c?\naaab"),
        seed("[0-9]{2,4}-[a-z]+\nx 123-abc y"),
        seed("^(\\d+)\\.\\w+$\n42.hello_1"),
        seed("(\n"),
        seed("a{999999}\naaaa"),
    };
    try std.testing.fuzz({}, Runner.run, .{ .corpus = &seeds });
}

test "fuzz: terminal input decoder accepts arbitrary escape sequences" {
    if (comptime builtin.target.os.tag == .windows) {
        return error.SkipZigTest;
    } else {
        const Context = struct { tty: term.Tty };
        const Runner = struct {
            fn run(ctx: Context, smith: *std.testing.Smith) !void {
                var buf: [2048]u8 = undefined;
                const raw = buf[0..smith.slice(&buf)];
                var reader = term.KeyReader{ .tty = ctx.tty, .gpa = std.testing.allocator };
                defer reader.deinit();
                reader.feed(raw);

                // `/dev/null` makes every refill observe EOF immediately, so
                // `next` never blocks on a partial escape sequence.
                var steps: usize = 0;
                const max_steps = raw.len + 64;
                while (reader.pending() and steps < max_steps) : (steps += 1) {
                    const key = reader.next(0);
                    if (key == .eof) break;
                }
                try std.testing.expect(steps <= max_steps);
                try std.testing.expect(reader.buf.items.len <= raw.len);
            }
        };
        var threaded: Io.Threaded = .init(std.testing.allocator, .{});
        defer threaded.deinit();
        const io = threaded.io();
        const devnull = try Io.Dir.cwd().openFile(io, "/dev/null", .{});
        defer devnull.close(io);
        const ctx: Context = .{ .tty = .{ .fd = devnull.handle } };
        const seeds = [_][]const u8{
            seed(""),
            seed("hello\r\t\x1b[A\x1b[<0;3;4M\x1b[200~paste\x1b[201~"),
            seed("\x1b[?1;2c\x1b]0;title\x07"),
            seed("\xc3\xa9"),
        };
        try std.testing.fuzz(ctx, Runner.run, .{ .corpus = &seeds });
    }
}

test "fuzz: session loader handles arbitrary stored JSON" {
    const Context = struct { io: Io };
    const Runner = struct {
        fn run(ctx: Context, smith: *std.testing.Smith) !void {
            var buf: [8192]u8 = undefined;
            const raw = buf[0..smith.slice(&buf)];
            const loaded = session.Session.parseStored(
                std.testing.allocator,
                ctx.io,
                "fuzz-agent",
                "fuzz-session",
                raw,
            ) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => return,
            };
            defer loaded.deinit();
            try std.testing.expect(!loaded.read_only or loaded.read_only_reason.len > 0);
        }
    };
    var threaded: Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const ctx: Context = .{ .io = io };
    const seeds = [_][]const u8{
        seed("{}"),
        seed("{\"version\":1,\"id\":\"s\",\"title\":\"t\",\"cwd\":\"/tmp\",\"model\":\"m\",\"created_ns\":1,\"updated_ns\":2,\"messages\":[{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"hi\"}]}],\"changes\":[]}"),
        seed("{\"version\":9,\"id\":\"s\",\"messages\":[],\"changes\":[]}"),
        seed("{\"version\":1,\"id\":\"s\",\"messages\":[],\"changes\":[{\"path\":\"a\",\"has_before\":true,\"before\":\"!!!\",\"after\":\"YQ==\",\"msg_index\":1}],\"pending_rewind\":{\"target_len\":0,\"ops\":[{\"path\":\"a\",\"expected\":\"YQ==\",\"has_target\":false}]}}"),
        seed("not json"),
    };
    try std.testing.fuzz(ctx, Runner.run, .{ .corpus = &seeds });
}

test "fuzz: MCP SSE response and config parsers" {
    const Runner = struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            var buf: [4096]u8 = undefined;
            const raw = buf[0..smith.slice(&buf)];
            var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();

            _ = mcp.parseSseJsonRpc(a, raw, 1);
            _ = mcp.parseConfig(a, raw) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => {},
            };
        }
    };
    const seeds = [_][]const u8{
        seed(""),
        seed("data: {\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"tools\":[]}}\n\n"),
        seed("event: message\r\ndata: {\"jsonrpc\":\"2.0\",\"id\":2,\"error\":{\"code\":-1}}\r\n\r\n"),
        seed("{\"mcpServers\":{\"a\":{\"command\":\"python3\",\"args\":[\"x\"],\"exposure\":\"deferred\"},\"b\":{\"url\":\"http://127.0.0.1:9/mcp\",\"timeout_ms\":999999}}}"),
        seed("{\"mcpServers\":\"not-an-object\"}"),
    };
    try std.testing.fuzz({}, Runner.run, .{ .corpus = &seeds });
}
