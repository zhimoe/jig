//! Durable sessions with file-change snapshots and rewind.
//! One JSON file per session under `<agent_dir>/sessions/<id>.json`, written
//! atomically (temp + rename). Messages are canonical JSON blocks; changes
//! store base64 before/after contents for crash-safe workspace rewind.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const json = @import("../support/json.zig");
const util = @import("../support/util.zig");
const tools = @import("../coding/tools.zig");

pub const Change = struct {
    path: []const u8,
    before: ?[]const u8,
    after: []const u8,
    /// Number of messages in the conversation when the change happened.
    msg_index: usize,
};

pub const Info = struct {
    id: []const u8,
    title: []const u8,
    cwd: []const u8,
    model: []const u8,
    updated_ns: i64,
    message_count: usize,
};

pub const Session = struct {
    gpa: Allocator,
    arena: std.heap.ArenaAllocator,
    io: Io,
    agent_dir: []const u8,
    id: []const u8,
    title: []const u8,
    cwd: []const u8,
    model: []const u8,
    created_ns: i64,
    updated_ns: i64,
    messages: std.ArrayList(json.Value) = .empty,
    changes: std.ArrayList(Change) = .empty,

    pub fn init(gpa: Allocator, io: Io, agent_dir: []const u8, cwd: []const u8, model: []const u8, first_prompt: []const u8) !*Session {
        const self = try gpa.create(Session);
        var arena: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        const now = util.nowNs(io);
        const id = try util.newId(a, io, "s");
        const title_raw = util.firstLine(std.mem.trim(u8, first_prompt, " \t\r\n"), 72);
        self.* = .{
            .gpa = gpa,
            .arena = arena,
            .io = io,
            .agent_dir = try a.dupe(u8, agent_dir),
            .id = id,
            .title = if (title_raw.len > 0) try a.dupe(u8, title_raw) else "untitled",
            .cwd = try a.dupe(u8, cwd),
            .model = try a.dupe(u8, model),
            .created_ns = now,
            .updated_ns = now,
        };
        // Copy the arena state after all allocations through `a` so the
        // chunks stay owned by self.arena.
        self.arena = arena;
        return self;
    }

    pub fn deinit(self: *Session) void {
        self.arena.deinit();
        const gpa = self.gpa;
        gpa.destroy(self);
    }

    pub fn path(self: *const Session, a: Allocator) ![]u8 {
        const dir = try util.join(a, &.{ self.agent_dir, "sessions" });
        return util.join(a, &.{ dir, try a.print("{s}.json", .{self.id}) });
    }

    /// Replaces the stored message list with a deep copy of `msgs`.
    pub fn syncMessages(self: *Session, msgs: []const json.Value) void {
        const a = self.arena.allocator();
        var items: std.ArrayList(json.Value) = .empty;
        for (msgs) |m| {
            const copy = json.clone(a, m) catch continue;
            items.append(a, copy) catch break;
        }
        self.messages = items;
    }

    pub fn setMessages(self: *Session, msgs: []const json.Value) void {
        self.messages.clearRetainingCapacity();
        self.messages.appendSlice(self.arena.allocator(), msgs) catch {};
    }

    pub fn addChange(self: *Session, ch: tools.Change, msg_index: usize) void {
        const a = self.arena.allocator();
        const before: ?[]const u8 = if (ch.before) |b| (a.dupe(u8, b) catch null) else null;
        self.changes.append(a, .{
            .path = a.dupe(u8, ch.path) catch return,
            .before = before,
            .after = a.dupe(u8, ch.after) catch return,
            .msg_index = msg_index,
        }) catch {};
    }

    pub fn save(self: *Session) !void {
        const a = self.arena.allocator();
        const now = util.nowNs(self.io);
        self.updated_ns = now;
        var root = json.object(a, .{
            .version = 1,
            .id = self.id,
            .title = self.title,
            .cwd = self.cwd,
            .model = self.model,
            .created_ns = self.created_ns,
            .updated_ns = self.updated_ns,
        }) catch return error.OutOfMemory;
        var msgs = json.emptyArray(a);
        for (self.messages.items) |m| json.push(&msgs, m) catch return error.OutOfMemory;
        root.object.put(a, "messages", msgs) catch return error.OutOfMemory;
        var chs = json.emptyArray(a);
        for (self.changes.items) |c| {
            const enc = std.base64.standard.Encoder;
            const b64_before: ?[]const u8 = if (c.before) |b| blk: {
                const buf = a.alloc(u8, enc.calcSize(b.len)) catch break :blk null;
                break :blk enc.encode(buf, b);
            } else null;
            const b64_after = blk: {
                const buf = a.alloc(u8, enc.calcSize(c.after.len)) catch break :blk "";
                break :blk enc.encode(buf, c.after);
            };
            json.push(&chs, json.object(a, .{
                .path = c.path,
                .has_before = c.before != null,
                .before = b64_before,
                .after = b64_after,
                .msg_index = c.msg_index,
            }) catch continue) catch continue;
        }
        root.object.put(a, "changes", chs) catch return error.OutOfMemory;
        const text = json.stringify(a, root) catch return error.OutOfMemory;
        const file = try self.path(a);
        const tmp = a.print("{s}.tmp", .{file}) catch return error.OutOfMemory;
        const dir = util.dirname(file);
        Io.Dir.cwd().createDirPath(self.io, dir) catch {};
        const f = try Io.Dir.cwd().createFile(self.io, tmp, .{ .truncate = true });
        defer f.close(self.io);
        try f.writeStreamingAll(self.io, text);
        Io.Dir.cwd().rename(tmp, Io.Dir.cwd(), file, self.io) catch |e| {
            // Windows rename fails when the destination exists; retry after removing.
            if (@import("builtin").target.os.tag == .windows) {
                Io.Dir.cwd().deleteFile(self.io, file) catch {};
                Io.Dir.cwd().rename(tmp, Io.Dir.cwd(), file, self.io) catch return e;
            } else return e;
        };
    }

    pub fn load(gpa: Allocator, io: Io, agent_dir: []const u8, id: []const u8) !*Session {
        var tmp_arena: std.heap.ArenaAllocator = .init(gpa);
        defer tmp_arena.deinit();
        const ta = tmp_arena.allocator();
        const file = try util.join(ta, &.{ agent_dir, "sessions", try ta.print("{s}.json", .{id}) });
        const raw = util.readFile(ta, io, file, 64 << 20) orelse return error.SessionNotFound;
        const v = json.parse(ta, raw) catch return error.InvalidSession;
        const self = try gpa.create(Session);
        var arena: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        self.* = .{
            .gpa = gpa,
            .arena = arena,
            .io = io,
            .agent_dir = try a.dupe(u8, agent_dir),
            .id = try a.dupe(u8, json.strOr(v, "id", id)),
            .title = try a.dupe(u8, json.strOr(v, "title", "untitled")),
            .cwd = try a.dupe(u8, json.str(v, "cwd")),
            .model = try a.dupe(u8, json.str(v, "model")),
            .created_ns = json.int(v, "created_ns"),
            .updated_ns = json.int(v, "updated_ns"),
        };
        for (json.arr(v, "messages")) |m| {
            self.messages.append(a, try json.clone(a, m)) catch {};
        }
        for (json.arr(v, "changes")) |c| {
            const dec = std.base64.standard.Decoder;
            var before: ?[]const u8 = null;
            if (json.boolOr(c, "has_before", false)) {
                const bs = json.str(c, "before");
                const n = dec.calcSizeForSlice(bs) catch 0;
                if (n > 0 or bs.len == 0) {
                    const buf = try a.alloc(u8, n);
                    dec.decode(buf, bs) catch {};
                    before = buf;
                }
            }
            const as = json.str(c, "after");
            var after: []const u8 = "";
            const an = dec.calcSizeForSlice(as) catch 0;
            if (an > 0) {
                const buf = try a.alloc(u8, an);
                dec.decode(buf, as) catch {};
                after = buf;
            }
            const mi: usize = @intCast(@max(json.intOr(c, "msg_index", 0), 0));
            self.changes.append(a, .{ .path = try a.dupe(u8, json.str(c, "path")), .before = before, .after = after, .msg_index = mi }) catch {};
        }
        self.arena = arena;
        return self;
    }

    pub const RewindResult = struct {
        restored: usize = 0,
        deleted: usize = 0,
        removed_messages: usize = 0,
    };

    /// Truncates messages to `keep_len` and reverts file changes made after
    /// that point (in reverse order). Caller syncs Agent messages afterwards.
    pub fn rewind(self: *Session, keep_len: usize) RewindResult {
        var res: RewindResult = .{};
        const target = @min(keep_len, self.messages.items.len);
        res.removed_messages = self.messages.items.len - target;
        self.messages.shrinkRetainingCapacity(target);
        var kept: std.ArrayList(Change) = .empty;
        const a = self.arena.allocator();
        var i = self.changes.items.len;
        while (i > 0) {
            i -= 1;
            const c = self.changes.items[i];
            if (c.msg_index <= target) {
                kept.append(a, c) catch {};
                continue;
            }
            if (c.before) |b| {
                util.writeFile(self.io, c.path, b) catch {};
                res.restored += 1;
            } else {
                Io.Dir.cwd().deleteFile(self.io, c.path) catch {};
                res.deleted += 1;
            }
        }
        std.mem.reverse(Change, kept.items);
        self.changes = kept;
        self.save() catch {};
        return res;
    }

    /// Creates a new session (new id) with copies of this session's messages and changes.
    pub fn fork(self: *Session) !*Session {
        const child = try Session.init(self.gpa, self.io, self.agent_dir, self.cwd, self.model, self.title);
        const ca = child.arena.allocator();
        child.title = try ca.print("{s} (fork)", .{self.title});
        for (self.messages.items) |m| child.messages.append(ca, try json.clone(ca, m)) catch {};
        for (self.changes.items) |c| child.changes.append(ca, .{
            .path = try ca.dupe(u8, c.path),
            .before = if (c.before) |b| try ca.dupe(u8, b) else null,
            .after = try ca.dupe(u8, c.after),
            .msg_index = c.msg_index,
        }) catch {};
        try child.save();
        return child;
    }

    pub fn delete(self: *Session) void {
        const a = self.arena.allocator();
        if (self.path(a)) |p| {
            Io.Dir.cwd().deleteFile(self.io, p) catch {};
        } else |_| {}
    }
};

/// Lists sessions under `<agent_dir>/sessions`, newest first.
pub fn list(a: Allocator, io: Io, agent_dir: []const u8) []Info {
    var out: std.ArrayList(Info) = .empty;
    const dir_path = util.join(a, &.{ agent_dir, "sessions" }) catch return out.items;
    var dir = Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch return out.items;
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch null) |e| {
        if (e.kind != .file) continue;
        if (!std.mem.endsWith(u8, e.name, ".json")) continue;
        const full = util.join(a, &.{ dir_path, e.name }) catch continue;
        const raw = util.readFile(a, io, full, 64 << 20) orelse continue;
        const v = json.parse(a, raw) catch continue;
        out.append(a, .{
            .id = json.str(v, "id"),
            .title = json.strOr(v, "title", "untitled"),
            .cwd = json.str(v, "cwd"),
            .model = json.str(v, "model"),
            .updated_ns = json.int(v, "updated_ns"),
            .message_count = json.arr(v, "messages").len,
        }) catch {};
    }
    std.mem.sort(Info, out.items, {}, struct {
        fn gt(_: void, x: Info, y: Info) bool {
            return x.updated_ns > y.updated_ns;
        }
    }.gt);
    return out.items;
}

pub fn latestForCwd(a: Allocator, io: Io, agent_dir: []const u8, cwd: []const u8) ?[]const u8 {
    const infos = list(a, io, agent_dir);
    for (infos) |i| {
        if (std.mem.eql(u8, i.cwd, cwd)) return i.id;
    }
    return null;
}

test "session save, load, fork and rewind restore files" {
    const gpa = std.testing.allocator;
    var threaded: Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const cwd = try tmp.dir.realPathFileAlloc(io, ".", a);
    const agent_dir = try util.join(a, &.{ cwd, "agent" });
    const s = try Session.init(gpa, io, agent_dir, cwd, "deepseek-flash", "fix the bug");
    defer s.deinit();
    var msgs = json.emptyArray(a);
    try json.push(&msgs, try json.object(a, .{ .role = "user", .content = .{.{ .type = "text", .text = "fix it" }} }));
    try json.push(&msgs, try json.object(a, .{ .role = "assistant", .content = .{.{ .type = "text", .text = "done" }} }));
    s.syncMessages(msgs.array.items);
    const fpath = try util.join(a, &.{ cwd, "notes.txt" });
    try util.writeFile(io, fpath, "old");
    s.addChange(.{ .path = fpath, .before = "old", .after = "new" }, 1);
    try util.writeFile(io, fpath, "new");
    try s.save();
    const loaded = try Session.load(gpa, io, agent_dir, s.id);
    defer loaded.deinit();
    try std.testing.expectEqual(@as(usize, 2), loaded.messages.items.len);
    try std.testing.expectEqual(@as(usize, 1), loaded.changes.items.len);
    const fork = try loaded.fork();
    defer fork.deinit();
    try std.testing.expect(!std.mem.eql(u8, fork.id, loaded.id));
    const res = loaded.rewind(0);
    try std.testing.expectEqual(@as(usize, 2), res.removed_messages);
    try std.testing.expectEqual(@as(usize, 1), res.restored);
    const restored = try tmp.dir.readFileAlloc(io, "notes.txt", a, .limited(1024));
    try std.testing.expectEqualStrings("old", restored);
}
