//! Append-only, hash-chained audit log (`<agent_dir>/audit.log`).
//! Each line is a JSON object with seq, ts, event, tool, session, ok, detail,
//! prev_hash and hash (SHA-256 over the entry without hash plus prev_hash).

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const json = @import("../support/json.zig");
const util = @import("../support/util.zig");
const redact = @import("../support/redact.zig");

const Sha256 = std.crypto.hash.sha2.Sha256;
const zero_hash: [64]u8 = @splat('0');

pub const Log = struct {
    gpa: Allocator,
    io: Io,
    path: []const u8,
    mutex: Io.Mutex = .init,
    seq: u64 = 0,
    last_hash: [64]u8 = zero_hash,
    env: ?*const std.process.Environ.Map = null,

    pub fn open(gpa: Allocator, io: Io, env: ?*const std.process.Environ.Map, agent_dir: []const u8) !*Log {
        const self = try gpa.create(Log);
        errdefer gpa.destroy(self);
        const dir = util.join(gpa, &.{ agent_dir, "audit" }) catch return error.OutOfMemory;
        defer gpa.free(dir);
        Io.Dir.cwd().createDirPath(io, dir) catch {};
        const path = util.join(gpa, &.{ dir, "audit.log" }) catch return error.OutOfMemory;
        errdefer gpa.free(path);
        self.* = .{ .gpa = gpa, .io = io, .path = path, .env = env };
        // Recover chain tail from the last line.
        if (Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(4 << 20))) |raw| {
            defer gpa.free(raw);
            var last_line: []const u8 = "";
            var it = std.mem.splitScalar(u8, raw, '\n');
            while (it.next()) |line| if (line.len > 0) {
                last_line = line;
            };
            var tmp: std.heap.ArenaAllocator = .init(gpa);
            defer tmp.deinit();
            if (json.parse(tmp.allocator(), last_line)) |v| {
                self.seq = @intCast(@max(json.intOr(v, "seq", 0), 0));
                const h = json.str(v, "hash");
                if (h.len == 64) @memcpy(&self.last_hash, h);
            } else |_| {}
        } else |_| {}
        return self;
    }

    pub fn deinit(self: *Log) void {
        const gpa = self.gpa;
        gpa.free(self.path);
        gpa.destroy(self);
    }

    pub fn record(self: *Log, kind: []const u8, tool: []const u8, session_id: []const u8, ok: bool, detail: []const u8) void {
        var tmp: std.heap.ArenaAllocator = .init(self.gpa);
        defer tmp.deinit();
        const a = tmp.allocator();
        const clean = redact.redact(a, util.firstLine(detail, 600), self.env) catch util.firstLine(detail, 600);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.seq += 1;
        const now = util.nowNs(self.io);
        const mk = struct {
            fn make(alloc: Allocator, seq: u64, ts: i64, event: []const u8, tl: []const u8, sid: []const u8, okv: bool, det: []const u8, prev: []const u8) ?json.Value {
                return json.object(alloc, .{
                    .seq = seq,
                    .ts = ts,
                    .event = event,
                    .tool = tl,
                    .session = sid,
                    .ok = okv,
                    .detail = det,
                    .prev_hash = prev,
                }) catch null;
            }
        }.make;
        const prev = a.dupe(u8, &self.last_hash) catch return;
        const body = mk(a, self.seq, now, kind, tool, session_id, ok, clean, prev) orelse return;
        const body_json = json.stringify(a, body) catch return;
        var hasher = Sha256.init(.{});
        hasher.update(&self.last_hash);
        hasher.update(body_json);
        var digest: [32]u8 = undefined;
        hasher.final(&digest);
        const hex = std.fmt.bytesToHex(digest, .lower);
        @memcpy(&self.last_hash, &hex);
        const line = a.print("{{\"seq\":{d},\"ts\":{d},\"event\":{f},\"tool\":{f},\"session\":{f},\"ok\":{},\"detail\":{f},\"prev_hash\":{f},\"hash\":{f}}}\n", .{
            self.seq, now, json.fmtString(kind), json.fmtString(tool), json.fmtString(session_id), ok, json.fmtString(clean), json.fmtString(prev), json.fmtString(&hex),
        }) catch return;
        if (Io.Dir.cwd().openFile(self.io, self.path, .{ .mode = .read_write })) |f| {
            defer f.close(self.io);
            const st = f.stat(self.io) catch return;
            f.writePositionalAll(self.io, line, st.size) catch return;
        } else |_| {
            const f = Io.Dir.cwd().createFile(self.io, self.path, .{ .truncate = true }) catch return;
            defer f.close(self.io);
            f.writeStreamingAll(self.io, line) catch return;
        }
    }

    /// Verifies the hash chain of a log file; returns (ok, entries).
    pub fn verify(a: Allocator, io: Io, path: []const u8) !struct { ok: bool, entries: usize, bad_line: usize } {
        const raw = Io.Dir.cwd().readFileAlloc(io, path, a, .limited(64 << 20)) catch return .{ .ok = false, .entries = 0, .bad_line = 0 };
        var prev: [64]u8 = zero_hash;
        var n: usize = 0;
        var it = std.mem.splitScalar(u8, raw, '\n');
        while (it.next()) |line| {
            if (line.len == 0) continue;
            n += 1;
            const v = json.parse(a, line) catch return .{ .ok = false, .entries = n, .bad_line = n };
            const hash = json.str(v, "hash");
            const prev_in = json.str(v, "prev_hash");
            if (hash.len != 64 or !std.mem.eql(u8, prev_in, &prev)) return .{ .ok = false, .entries = n, .bad_line = n };
            // Recompute hash over body without hash.
            const seq = json.int(v, "seq");
            const ts = json.int(v, "ts");
            const ev = json.str(v, "event");
            const tool = json.str(v, "tool");
            const sid = json.str(v, "session");
            const okv = json.boolean(v, "ok");
            const detail = json.str(v, "detail");
            const body = json.object(a, .{
                .seq = seq,
                .ts = ts,
                .event = ev,
                .tool = tool,
                .session = sid,
                .ok = okv,
                .detail = detail,
                .prev_hash = prev_in,
            }) catch return .{ .ok = false, .entries = n, .bad_line = n };
            const body_json = json.stringify(a, body) catch return .{ .ok = false, .entries = n, .bad_line = n };
            var hasher = Sha256.init(.{});
            hasher.update(&prev);
            hasher.update(body_json);
            var digest: [32]u8 = undefined;
            hasher.final(&digest);
            const hex = std.fmt.bytesToHex(digest, .lower);
            if (!std.mem.eql(u8, &hex, hash)) return .{ .ok = false, .entries = n, .bad_line = n };
            @memcpy(&prev, hash);
        }
        return .{ .ok = true, .entries = n, .bad_line = 0 };
    }
};

test "audit chain records and verifies" {
    var threaded: Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cwd = try tmp.dir.realPathFileAlloc(io, ".", a);
    const log = try Log.open(std.testing.allocator, io, null, cwd);
    defer log.deinit();
    log.record("tool_call", "read", "s1", true, "{\"path\":\"a.txt\"}");
    log.record("tool_call", "bash", "s1", false, "exit code 1");
    const res = try Log.verify(a, io, log.path);
    try std.testing.expect(res.ok);
    try std.testing.expectEqual(@as(usize, 2), res.entries);
}
