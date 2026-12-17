//! Durable sessions with file-change snapshots, preflight rewind validation,
//! and crash-safe recovery journaling.
//! One JSON file per session under `<agent_dir>/sessions/<id>.json`, written
//! atomically (temp + rename). Messages are canonical JSON blocks; changes
//! store base64 before/after contents for safe workspace rewind.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const json = @import("../support/json.zig");
const util = @import("../support/util.zig");
const tools = @import("../coding/tools.zig");

pub const current_version: i64 = 1;
const max_snapshot_read: usize = 64 << 20;

pub const Change = struct {
    id: []const u8 = "",
    msg_id: []const u8 = "",
    path: []const u8,
    before: ?[]const u8,
    after: []const u8,
    /// Legacy message index (kept for migration and backwards compatibility).
    msg_index: usize,
    /// True if a legacy change could not be mapped to a surviving message ID.
    unmapped: bool = false,
    /// True if a saved snapshot failed strict base64 decoding on load.
    decode_error: bool = false,
};

/// Session-level settings persisted with the session file. Empty strings mean
/// "unset" so older v1 files fall back to config/env defaults during hydrate.
pub const Settings = struct {
    effort: []const u8 = "",
    mode: []const u8 = "",
    goal: []const u8 = "",
};

pub const Info = struct {
    id: []const u8,
    title: []const u8,
    cwd: []const u8,
    model: []const u8,
    provider: []const u8 = "",
    preview: []const u8 = "",
    /// First non-empty user text, derived on list for pickers/legacy sessions.
    first_prompt: []const u8 = "",
    title_source: []const u8 = "auto",
    parent_session_id: []const u8 = "",
    updated_ns: i64,
    message_count: usize,
};

/// Placeholder titles that should fall back to a prompt preview in pickers.
pub fn isGenericTitle(title: []const u8) bool {
    const t = std.mem.trim(u8, title, " \t\r\n");
    if (t.len == 0) return true;
    const generic = [_][]const u8{ "untitled", "(untitled)", "cli session", "new session", "new chat", "web session" };
    for (generic) |g| if (std.ascii.eqlIgnoreCase(t, g)) return true;
    return false;
}

/// Collapses whitespace/control characters (and ANSI escapes) from the first
/// non-empty user text block. Returned bytes live in `a`.
pub fn firstUserPrompt(a: Allocator, msgs: []const json.Value) []const u8 {
    for (msgs) |m| {
        if (!std.mem.eql(u8, json.str(m, "role"), "user")) continue;
        for (json.arr(m, "content")) |b| {
            if (!std.mem.eql(u8, json.str(b, "type"), "text")) continue;
            const raw = json.str(b, "text");
            var out: std.ArrayList(u8) = .empty;
            var pending_space = false;
            var i: usize = 0;
            while (i < raw.len) {
                const ch = raw[i];
                if (ch == 0x1b) {
                    i += 1;
                    if (i < raw.len and raw[i] == '[') {
                        i += 1;
                        while (i < raw.len and !(raw[i] >= 0x40 and raw[i] <= 0x7e)) i += 1;
                        if (i < raw.len) i += 1;
                    } else if (i < raw.len and raw[i] == ']') {
                        i += 1;
                        while (i < raw.len and raw[i] != 0x07) {
                            if (raw[i] == 0x1b and i + 1 < raw.len and raw[i + 1] == '\\') {
                                i += 2;
                                break;
                            }
                            i += 1;
                        }
                        if (i < raw.len and raw[i] == 0x07) i += 1;
                    }
                    continue;
                }
                if (ch == '\n' or ch == '\r' or ch == '\t' or ch == ' ') {
                    if (out.items.len > 0) pending_space = true;
                    i += 1;
                    continue;
                }
                if (ch < 0x20 or ch == 0x7f) {
                    i += 1;
                    continue;
                }
                if (pending_space) {
                    out.append(a, ' ') catch break;
                    pending_space = false;
                }
                out.append(a, ch) catch break;
                i += 1;
            }
            if (out.items.len == 0) continue;
            const trimmed = util.cutUtf8(out.items, 160);
            return a.dupe(u8, trimmed) catch "";
        }
    }
    return "";
}

/// Transactional metadata update applied by `Session.updateAndSave`.
pub const Patch = struct {
    provider: ?[]const u8 = null,
    model: ?[]const u8 = null,
    effort: ?[]const u8 = null,
    mode: ?[]const u8 = null,
    goal: ?[]const u8 = null,
    title: ?[]const u8 = null,
    title_source: ?[]const u8 = null,
    preview: ?[]const u8 = null,
};

pub const ConflictKind = enum {
    outside_workspace,
    corrupt_snapshot,
    missing_file,
    content_mismatch,
    unreadable_file,
    pending_rewind,
    read_only_session,
    unmapped_history,
};

pub const Conflict = struct {
    path: []const u8,
    kind: ConflictKind,
    reason: []const u8,
};

pub const Failure = struct {
    path: []const u8,
    reason: []const u8,
};

pub const PendingOp = struct {
    path: []const u8,
    expected: []const u8,
    target: ?[]const u8,
    applied: bool = false,
};

pub const PendingRewind = struct {
    target_len: usize,
    ops: []PendingOp,
};

pub const RewindResult = struct {
    ok: bool = true,
    pending: bool = false,
    target_len: usize = 0,
    restored: usize = 0,
    deleted: usize = 0,
    removed_messages: usize = 0,
    conflicts: []const Conflict = &.{},
    failures: []const Failure = &.{},
};

pub const ApplyError = error{
    AccessDenied,
    FileNotFound,
    IsDir,
    NoSpaceLeft,
    ReadOnlyFileSystem,
    OutOfMemory,
    IoError,
};

const RewindHooks = struct {
    ctx: ?*anyopaque = null,
    write_fn: ?*const fn (ctx: ?*anyopaque, io: Io, path: []const u8, data: []const u8) ApplyError!void = null,
    delete_fn: ?*const fn (ctx: ?*anyopaque, io: Io, path: []const u8) ApplyError!void = null,
};

fn trimTrailingSep(p: []const u8) []const u8 {
    var end = p.len;
    while (end > 1 and (p[end - 1] == '/' or p[end - 1] == '\\')) end -= 1;
    return p[0..end];
}

/// Returns true iff `resolved_path` is strictly inside `resolved_root`.
fn isStrictlyWithinWorkspace(resolved_path: []const u8, resolved_root: []const u8) bool {
    if (resolved_root.len == 0 or resolved_path.len == 0) return false;
    const r = trimTrailingSep(resolved_root);
    const p = trimTrailingSep(resolved_path);
    if (r.len == 1 and (r[0] == '/' or r[0] == '\\')) {
        return p.len > 1 and (p[0] == '/' or p[0] == '\\');
    }
    if (p.len <= r.len) return false;
    if (!std.mem.startsWith(u8, p, r)) return false;
    return p[r.len] == '/' or p[r.len] == '\\';
}

/// Canonicalizes `p_in` against `base` without consulting environment variables.
/// Existing path components are resolved via `realPathFileAlloc` so symlinked
/// workspaces and symlink escapes are both resolved onto the same physical root.
fn canonicalPathNoEnv(a: Allocator, io: Io, base: []const u8, p_in: []const u8) error{ OutOfMemory, InvalidPath }![]const u8 {
    if (p_in.len == 0 or std.mem.findScalar(u8, p_in, 0) != null) return error.InvalidPath;
    if (std.mem.startsWith(u8, p_in, "~/")) return error.InvalidPath;
    const path_mod = Io.Dir.path;
    const clean = if (path_mod.isAbsolute(p_in))
        try path_mod.resolve(a, &.{p_in})
    else if (base.len > 0)
        try path_mod.resolve(a, &.{ base, p_in })
    else
        return error.InvalidPath;
    var head: []const u8 = clean;
    var tail: []const u8 = "";
    while (true) {
        if (Io.Dir.cwd().realPathFileAlloc(io, head, a)) |resolved| {
            if (tail.len == 0) return resolved;
            return util.join(a, &.{ resolved, tail });
        } else |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {},
        }
        const parent = path_mod.dirname(head) orelse return clean;
        if (std.mem.eql(u8, parent, head)) return clean;
        const base_name = path_mod.basename(head);
        tail = if (tail.len == 0) base_name else try util.join(a, &.{ base_name, tail });
        head = parent;
    }
}

fn encodeBase64(a: Allocator, bytes: []const u8) Allocator.Error![]u8 {
    const enc = std.base64.standard.Encoder;
    const buf = try a.alloc(u8, enc.calcSize(bytes.len));
    _ = enc.encode(buf, bytes);
    return buf;
}

fn decodeBase64Strict(a: Allocator, raw: []const u8) error{ OutOfMemory, InvalidBase64 }![]u8 {
    const dec = std.base64.standard.Decoder;
    const n = dec.calcSizeForSlice(raw) catch return error.InvalidBase64;
    const buf = try a.alloc(u8, n);
    errdefer a.free(buf);
    dec.decode(buf, raw) catch return error.InvalidBase64;
    return buf;
}

const DiskRead = union(enum) {
    bytes: []u8,
    missing,
    not_regular,
    too_large,
    io_err: []const u8,
};

fn readDiskFile(a: Allocator, io: Io, file_path: []const u8, max_bytes: usize) Allocator.Error!DiskRead {
    const st = Io.Dir.cwd().statFile(io, file_path, .{}) catch |e| switch (e) {
        error.FileNotFound => return .missing,
        error.IsDir => return .not_regular,
        else => return .{ .io_err = @errorName(e) },
    };
    if (st.kind != .file) return .not_regular;
    const limit = @min(@max(max_bytes, 1), max_snapshot_read);
    if (st.size > limit) return .too_large;
    const data = Io.Dir.cwd().readFileAlloc(io, file_path, a, .limited(limit)) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.FileNotFound => return .missing,
        error.IsDir => return .not_regular,
        error.StreamTooLong => return .too_large,
        else => return .{ .io_err = @errorName(e) },
    };
    return .{ .bytes = data };
}

fn defaultWrite(io: Io, file_path: []const u8, data: []const u8) ApplyError!void {
    util.writeFile(io, file_path, data) catch |e| return switch (e) {
        error.AccessDenied => error.AccessDenied,
        error.FileNotFound => error.FileNotFound,
        error.IsDir => error.IsDir,
        error.NoSpaceLeft => error.NoSpaceLeft,
        error.ReadOnlyFileSystem => error.ReadOnlyFileSystem,
        else => error.IoError,
    };
}

fn defaultDelete(io: Io, file_path: []const u8) ApplyError!void {
    Io.Dir.cwd().deleteFile(io, file_path) catch |e| return switch (e) {
        error.AccessDenied => error.AccessDenied,
        error.FileNotFound => error.FileNotFound,
        error.IsDir => error.IsDir,
        error.ReadOnlyFileSystem => error.ReadOnlyFileSystem,
        else => error.IoError,
    };
}

fn parseSeqSuffix(prefix: []const u8, s: []const u8) ?u64 {
    if (!std.mem.startsWith(u8, s, prefix)) return null;
    const rest = s[prefix.len..];
    if (rest.len == 0) return null;
    return std.fmt.parseInt(u64, rest, 10) catch null;
}

fn isLegacyUnstructuredSummary(msg: json.Value) bool {
    if (!std.mem.eql(u8, json.str(msg, "role"), "user")) return false;
    if (json.get(msg, "compaction") != null) return false;
    for (json.arr(msg, "content")) |b| {
        if (!std.mem.eql(u8, json.str(b, "type"), "text")) continue;
        if (std.mem.startsWith(u8, json.str(b, "text"), "[Summary of earlier conversation")) return true;
    }
    return false;
}

fn messageOwnsChange(msg: json.Value, c: Change) bool {
    if (c.msg_id.len > 0 and std.mem.eql(u8, json.str(msg, "id"), c.msg_id)) return true;
    if (json.get(msg, "compaction")) |comp| {
        if (json.isObject(comp)) {
            if (c.msg_id.len > 0) {
                for (json.arr(comp, "folded_msg_ids")) |v| {
                    if (json.asStr(v)) |fid| {
                        if (std.mem.eql(u8, fid, c.msg_id)) return true;
                    }
                }
            }
            if (c.id.len > 0) {
                for (json.arr(comp, "change_ids")) |v| {
                    if (json.asStr(v)) |cid| {
                        if (std.mem.eql(u8, cid, c.id)) return true;
                    }
                }
            }
        }
    }
    return false;
}

/// Verifies that every `tool_use` in an assistant message is paired with a
/// matching `tool_result` in the immediately following user message, and vice versa.
pub fn verifyToolCallPairing(msgs: []const json.Value) bool {
    var i: usize = 0;
    while (i < msgs.len) : (i += 1) {
        const m = msgs[i];
        const role = json.str(m, "role");
        const blocks = json.arr(m, "content");
        if (std.mem.eql(u8, role, "assistant")) {
            var tool_use_count: usize = 0;
            for (blocks) |b| {
                if (std.mem.eql(u8, json.str(b, "type"), "tool_use")) tool_use_count += 1;
            }
            if (tool_use_count > 0) {
                if (i + 1 >= msgs.len) return false;
                const next = msgs[i + 1];
                if (!std.mem.eql(u8, json.str(next, "role"), "user")) return false;
                const next_blocks = json.arr(next, "content");
                for (blocks) |b| {
                    if (!std.mem.eql(u8, json.str(b, "type"), "tool_use")) continue;
                    const tid = json.str(b, "id");
                    var matched = false;
                    for (next_blocks) |nb| {
                        if (std.mem.eql(u8, json.str(nb, "type"), "tool_result") and
                            std.mem.eql(u8, json.str(nb, "tool_use_id"), tid))
                        {
                            matched = true;
                            break;
                        }
                    }
                    if (!matched) return false;
                }
            }
        } else if (std.mem.eql(u8, role, "user")) {
            for (blocks) |b| {
                if (!std.mem.eql(u8, json.str(b, "type"), "tool_result")) continue;
                if (i == 0) return false;
                const prev = msgs[i - 1];
                if (!std.mem.eql(u8, json.str(prev, "role"), "assistant")) return false;
                const tid = json.str(b, "tool_use_id");
                var matched = false;
                for (json.arr(prev, "content")) |pb| {
                    if (std.mem.eql(u8, json.str(pb, "type"), "tool_use") and
                        std.mem.eql(u8, json.str(pb, "id"), tid))
                    {
                        matched = true;
                        break;
                    }
                }
                if (!matched) return false;
            }
        }
    }
    return true;
}

fn isBlankText(s: []const u8) bool {
    return std.mem.trim(u8, s, " \t\r\n").len == 0;
}

fn assistantUsable(msg: json.Value) bool {
    if (!json.isObject(msg)) return false;
    const blocks = json.get(msg, "content") orelse return false;
    if (blocks != .array) return false;
    for (blocks.array.items) |b| {
        const t = json.str(b, "type");
        if (std.mem.eql(u8, t, "text")) {
            if (!isBlankText(json.str(b, "text"))) return true;
        } else if (std.mem.eql(u8, t, "thinking")) {
            continue;
        } else if (std.mem.eql(u8, t, "tool_use")) {
            return true;
        } else {
            return true;
        }
    }
    return false;
}

fn toolUseIdsIn(msg: json.Value, ids: *std.ArrayList([]const u8), a: Allocator) Allocator.Error!void {
    for (json.arr(msg, "content")) |b| {
        if (!std.mem.eql(u8, json.str(b, "type"), "tool_use")) continue;
        try ids.append(a, json.str(b, "id"));
    }
}

fn syntheticToolResult(a: Allocator, tool_use_id: []const u8) Allocator.Error!json.Value {
    return json.object(a, .{
        .type = "tool_result",
        .tool_use_id = tool_use_id,
        .content = "[Tool execution was interrupted before a result was recorded.]",
        .is_error = true,
    });
}

fn nextRepairId(a: Allocator, next_msg_seq: *u64) Allocator.Error![]const u8 {
    const id = try a.print("m{d}", .{next_msg_seq.*});
    next_msg_seq.* += 1;
    return id;
}

/// Repairs partially-written or corrupted transcripts before resume/import:
///   * drops assistant messages with only thinking/whitespace;
///   * pairs every `tool_use` with a `tool_result` by synthesizing an explicit
///     interrupted error result when needed;
///   * removes orphan `tool_result` blocks;
///   * appends an interrupted assistant marker when the transcript ends on a
///     user message with no response.
/// Existing message IDs and order are preserved so change mappings and rewind
/// preflight keep working; only synthetic messages allocate new IDs.
pub fn repairTranscript(a: Allocator, input: []const json.Value, next_msg_seq: *u64) Allocator.Error!std.ArrayList(json.Value) {
    var out: std.ArrayList(json.Value) = .empty;
    var i: usize = 0;
    while (i < input.len) : (i += 1) {
        const src = input[i];
        if (!json.isObject(src)) continue;
        const role = json.str(src, "role");
        if (std.mem.eql(u8, role, "assistant")) {
            const asst = try json.clone(a, src);
            if (!assistantUsable(asst)) continue;
            var tool_ids: std.ArrayList([]const u8) = .empty;
            try toolUseIdsIn(asst, &tool_ids, a);
            if (tool_ids.items.len == 0) {
                try out.append(a, asst);
                continue;
            }
            // Find existing results in the immediately following user message.
            var next_is_user = false;
            var user_clone: json.Value = .null;
            if (i + 1 < input.len and json.isObject(input[i + 1]) and
                std.mem.eql(u8, json.str(input[i + 1], "role"), "user"))
            {
                next_is_user = true;
                user_clone = try json.clone(a, input[i + 1]);
            }
            const matched = try a.alloc(bool, tool_ids.items.len);
            @memset(matched, false);
            var kept_user_blocks: std.ArrayList(json.Value) = .empty;
            if (next_is_user) {
                for (json.arr(user_clone, "content")) |b| {
                    if (std.mem.eql(u8, json.str(b, "type"), "tool_result")) {
                        const rid = json.str(b, "tool_use_id");
                        var found = false;
                        for (tool_ids.items, 0..) |tid, ti| {
                            if (std.mem.eql(u8, tid, rid)) {
                                found = true;
                                matched[ti] = true;
                            }
                        }
                        if (!found) continue; // orphan tool_result
                        try kept_user_blocks.append(a, b);
                    } else {
                        try kept_user_blocks.append(a, b);
                    }
                }
            }
            var merged_blocks: std.ArrayList(json.Value) = .empty;
            for (tool_ids.items, 0..) |tid, ti| {
                if (!matched[ti]) {
                    // Avoid emitting duplicate synthetic results for duplicate IDs.
                    var already_synthetic = false;
                    for (merged_blocks.items) |mb| {
                        if (std.mem.eql(u8, json.str(mb, "type"), "tool_result") and
                            std.mem.eql(u8, json.str(mb, "tool_use_id"), tid))
                        {
                            already_synthetic = true;
                            break;
                        }
                    }
                    if (!already_synthetic) {
                        try merged_blocks.append(a, try syntheticToolResult(a, tid));
                    }
                }
            }
            try merged_blocks.appendSlice(a, kept_user_blocks.items);

            try out.append(a, asst);
            if (next_is_user) {
                if (merged_blocks.items.len > 0) {
                    var content = json.emptyArray(a);
                    for (merged_blocks.items) |b| try json.push(&content, b);
                    try json.put(a, &user_clone, "content", content);
                    try out.append(a, user_clone);
                }
                i += 1; // consumed the following user message
            } else {
                if (merged_blocks.items.len > 0) {
                    var content = json.emptyArray(a);
                    for (merged_blocks.items) |b| try json.push(&content, b);
                    const uid = try nextRepairId(a, next_msg_seq);
                    const synth_user = try json.object(a, .{
                        .id = uid,
                        .role = "user",
                        .content = content,
                    });
                    try out.append(a, synth_user);
                }
            }
        } else if (std.mem.eql(u8, role, "user")) {
            // Any tool_result reaching here has no matching preceding tool_use
            // (valid pairs were handled when the assistant was emitted).
            var kept_blocks: std.ArrayList(json.Value) = .empty;
            for (json.arr(src, "content")) |b| {
                const t = json.str(b, "type");
                if (std.mem.eql(u8, t, "tool_result")) continue;
                if (std.mem.eql(u8, t, "text") and isBlankText(json.str(b, "text"))) continue;
                try kept_blocks.append(a, try json.clone(a, b));
            }
            if (kept_blocks.items.len == 0) continue;
            var msg = try json.clone(a, src);
            var content = json.emptyArray(a);
            for (kept_blocks.items) |b| try json.push(&content, b);
            try json.put(a, &msg, "content", content);
            try out.append(a, msg);
        } else {
            try out.append(a, try json.clone(a, src));
        }
    }
    if (out.items.len > 0) {
        const last = out.items[out.items.len - 1];
        if (std.mem.eql(u8, json.str(last, "role"), "user")) {
            if (out.items[out.items.len - 1] == .object) {
                try out.items[out.items.len - 1].object.put(a, "interrupted", .{ .bool = true });
            }
            const aid = try nextRepairId(a, next_msg_seq);
            var arr = json.emptyArray(a);
            try json.push(&arr, try json.object(a, .{
                .type = "text",
                .text = "[The previous turn was interrupted before an assistant response could be recorded. Continue from the conversation above.]",
            }));
            try out.append(a, try json.object(a, .{
                .id = aid,
                .role = "assistant",
                .content = arr,
                .interrupted = true,
            }));
        }
    }
    return out;
}

pub const Session = struct {
    gpa: Allocator,
    /// Metadata, changes, and recovery journal storage.
    arena: std.heap.ArenaAllocator,
    /// Message history storage; replaced on every `syncMessages` so long
    /// sessions do not accumulate stale copies in a long-lived arena.
    messages_arena: std.heap.ArenaAllocator,
    io: Io,
    agent_dir: []const u8,
    id: []const u8,
    title: []const u8,
    title_source: []const u8 = "auto",
    preview: []const u8 = "",
    cwd: []const u8,
    provider: []const u8 = "",
    model: []const u8,
    settings: Settings = .{},
    parent_session_id: []const u8 = "",
    created_ns: i64,
    updated_ns: i64,
    messages: std.ArrayList(json.Value) = .empty,
    changes: std.ArrayList(Change) = .empty,
    pending_rewind: ?PendingRewind = null,
    read_only: bool = false,
    read_only_reason: []const u8 = "",
    next_msg_seq: u64 = 1,
    next_change_seq: u64 = 1,

    pub const InitOptions = struct {
        gpa: Allocator,
        io: Io,
        agent_dir: []const u8,
        cwd: []const u8,
        provider: []const u8 = "",
        model: []const u8,
        settings: Settings = .{},
        title: []const u8 = "",
        title_source: []const u8 = "auto",
        preview: []const u8 = "",
        parent_session_id: []const u8 = "",
    };

    /// Creates a new session family with explicit provider/model/settings.
    pub fn initWith(opts: InitOptions) !*Session {
        const gpa = opts.gpa;
        const io = opts.io;
        const self = try gpa.create(Session);
        errdefer gpa.destroy(self);
        var arena: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena.deinit();
        var messages_arena: std.heap.ArenaAllocator = .init(gpa);
        errdefer messages_arena.deinit();
        const a = arena.allocator();
        const now = util.nowNs(io);
        const id = try util.newId(a, io, "s");
        const prompt_trimmed = std.mem.trim(u8, opts.title, " \t\r\n");
        const title_raw = util.firstLine(prompt_trimmed, 72);
        self.* = .{
            .gpa = gpa,
            .arena = arena,
            .messages_arena = messages_arena,
            .io = io,
            .agent_dir = try a.dupe(u8, opts.agent_dir),
            .id = id,
            .title = if (title_raw.len > 0) try a.dupe(u8, title_raw) else "untitled",
            .title_source = try a.dupe(u8, if (opts.title_source.len > 0) opts.title_source else "auto"),
            .preview = try a.dupe(u8, opts.preview),
            .cwd = try a.dupe(u8, opts.cwd),
            .provider = try a.dupe(u8, opts.provider),
            .model = try a.dupe(u8, opts.model),
            .settings = .{
                .effort = try a.dupe(u8, opts.settings.effort),
                .mode = try a.dupe(u8, opts.settings.mode),
                .goal = try a.dupe(u8, opts.settings.goal),
            },
            .parent_session_id = try a.dupe(u8, opts.parent_session_id),
            .created_ns = now,
            .updated_ns = now,
        };
        // Copy the arena state after all allocations through `a` so the
        // chunks stay owned by self.arena.
        self.arena = arena;
        self.messages_arena = messages_arena;
        return self;
    }

    pub fn init(gpa: Allocator, io: Io, agent_dir: []const u8, cwd: []const u8, model: []const u8, first_prompt: []const u8) !*Session {
        const trimmed = std.mem.trim(u8, first_prompt, " \t\r\n");
        const preview = util.firstLine(trimmed, 160);
        return initWith(.{
            .gpa = gpa,
            .io = io,
            .agent_dir = agent_dir,
            .cwd = cwd,
            .model = model,
            .title = first_prompt,
            .preview = preview,
        });
    }

    pub fn deinit(self: *Session) void {
        self.messages_arena.deinit();
        self.arena.deinit();
        const gpa = self.gpa;
        gpa.destroy(self);
    }

    pub fn path(self: *const Session, a: Allocator) ![]u8 {
        const dir = try util.join(a, &.{ self.agent_dir, "sessions" });
        return util.join(a, &.{ dir, try a.print("{s}.json", .{self.id}) });
    }

    fn ensureMessageIds(self: *Session) void {
        const a = self.messages_arena.allocator();
        for (self.messages.items) |*m| {
            if (m.* != .object) continue;
            const cur = json.str(m.*, "id");
            if (cur.len > 0) {
                if (parseSeqSuffix("m", cur)) |n| self.next_msg_seq = @max(self.next_msg_seq, n + 1);
                continue;
            }
            const id = a.print("m{d}", .{self.next_msg_seq}) catch continue;
            self.next_msg_seq += 1;
            m.object.put(a, "id", .{ .string = id }) catch {};
        }
    }

    fn hasLegacySummary(self: *const Session) ?usize {
        for (self.messages.items, 0..) |m, idx| {
            if (isLegacyUnstructuredSummary(m)) return idx;
        }
        return null;
    }

    fn backfillPendingChangeMsgIds(self: *Session) void {
        if (self.hasLegacySummary() != null) return;
        const a = self.arena.allocator();
        for (self.changes.items) |*c| {
            if (c.msg_id.len > 0 or c.unmapped) continue;
            if (c.msg_index >= 1 and c.msg_index <= self.messages.items.len) {
                const mid = json.str(self.messages.items[c.msg_index - 1], "id");
                if (mid.len > 0) {
                    c.msg_id = a.dupe(u8, mid) catch c.msg_id;
                }
            }
        }
    }

    /// Replaces the stored message list with a deep copy of `msgs`, swapping in
    /// a fresh messages arena and freeing the previous snapshot. On OOM the
    /// previous snapshot is left intact.
    pub fn syncMessages(self: *Session, msgs: []const json.Value) void {
        var new_arena: std.heap.ArenaAllocator = .init(self.gpa);
        const ma = new_arena.allocator();
        var items: std.ArrayList(json.Value) = .empty;
        for (msgs) |m| {
            const copy = json.clone(ma, m) catch {
                new_arena.deinit();
                return;
            };
            items.append(ma, copy) catch {
                new_arena.deinit();
                return;
            };
        }
        const old_arena = self.messages_arena;
        self.messages_arena = new_arena;
        self.messages = items;
        self.ensureMessageIds();
        self.backfillPendingChangeMsgIds();
        old_arena.deinit();
    }

    pub fn setMessages(self: *Session, msgs: []const json.Value) void {
        self.syncMessages(msgs);
    }

    pub fn addChange(self: *Session, ch: tools.Change, msg_index: usize) void {
        self.addChangeWithId(ch, msg_index, "", "");
    }

    pub fn addChangeWithId(self: *Session, ch: tools.Change, msg_index: usize, msg_id_in: []const u8, change_id_in: []const u8) void {
        const a = self.arena.allocator();
        const before: ?[]const u8 = if (ch.before) |b| (a.dupe(u8, b) catch return) else null;
        const p = a.dupe(u8, ch.path) catch return;
        const after = a.dupe(u8, ch.after) catch return;
        const cid: []const u8 = if (change_id_in.len > 0) blk: {
            if (parseSeqSuffix("c", change_id_in)) |n| self.next_change_seq = @max(self.next_change_seq, n + 1);
            break :blk a.dupe(u8, change_id_in) catch return;
        } else blk: {
            const gen = a.print("c{d}", .{self.next_change_seq}) catch return;
            self.next_change_seq += 1;
            break :blk gen;
        };
        var mid: []const u8 = "";
        if (msg_id_in.len > 0) {
            mid = a.dupe(u8, msg_id_in) catch return;
        } else if (msg_index >= 1 and msg_index <= self.messages.items.len) {
            const existing = json.str(self.messages.items[msg_index - 1], "id");
            if (existing.len > 0) mid = a.dupe(u8, existing) catch "";
        }
        self.changes.append(a, .{
            .id = cid,
            .msg_id = mid,
            .path = p,
            .before = before,
            .after = after,
            .msg_index = msg_index,
        }) catch {};
    }

    pub fn save(self: *Session) !void {
        if (self.read_only) return error.ReadOnlySession;
        var tmp_arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer tmp_arena.deinit();
        const a = tmp_arena.allocator();
        const now = util.nowNs(self.io);
        var root = json.object(a, .{
            .version = current_version,
            .id = self.id,
            .title = self.title,
            .title_source = self.title_source,
            .preview = self.preview,
            .cwd = self.cwd,
            .provider = self.provider,
            .model = self.model,
            .settings = try json.object(a, .{
                .effort = self.settings.effort,
                .mode = self.settings.mode,
                .goal = self.settings.goal,
            }),
            .parent_session_id = self.parent_session_id,
            .created_ns = self.created_ns,
            .updated_ns = now,
        }) catch return error.OutOfMemory;
        var msgs = json.emptyArray(a);
        for (self.messages.items) |m| json.push(&msgs, m) catch return error.OutOfMemory;
        root.object.put(a, "messages", msgs) catch return error.OutOfMemory;
        var chs = json.emptyArray(a);
        for (self.changes.items) |c| {
            const b64_before: ?[]const u8 = if (c.before) |b| try encodeBase64(a, b) else null;
            const b64_after = try encodeBase64(a, c.after);
            const obj = json.object(a, .{
                .id = c.id,
                .msg_id = c.msg_id,
                .path = c.path,
                .has_before = c.before != null,
                .before = b64_before,
                .after = b64_after,
                .msg_index = c.msg_index,
                .unmapped = c.unmapped,
            }) catch return error.OutOfMemory;
            json.push(&chs, obj) catch return error.OutOfMemory;
        }
        root.object.put(a, "changes", chs) catch return error.OutOfMemory;
        if (self.pending_rewind) |pr| {
            var ops_arr = json.emptyArray(a);
            for (pr.ops) |op| {
                const b64_expected = try encodeBase64(a, op.expected);
                const b64_target: ?[]const u8 = if (op.target) |t| try encodeBase64(a, t) else null;
                const op_obj = json.object(a, .{
                    .path = op.path,
                    .expected = b64_expected,
                    .has_target = op.target != null,
                    .target = b64_target,
                    .applied = op.applied,
                }) catch return error.OutOfMemory;
                json.push(&ops_arr, op_obj) catch return error.OutOfMemory;
            }
            const pr_obj = json.object(a, .{
                .target_len = pr.target_len,
                .ops = ops_arr,
            }) catch return error.OutOfMemory;
            root.object.put(a, "pending_rewind", pr_obj) catch return error.OutOfMemory;
        }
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
            if (builtin.target.os.tag == .windows) {
                Io.Dir.cwd().deleteFile(self.io, file) catch {};
                Io.Dir.cwd().rename(tmp, Io.Dir.cwd(), file, self.io) catch return e;
            } else return e;
        };
        // Only advance the in-memory timestamp after the atomic rename succeeds.
        self.updated_ns = now;
    }

    /// Applies a metadata/settings patch and persists it atomically. On save
    /// failure every in-memory field is rolled back so callers never observe a
    /// half-updated session.
    pub fn updateAndSave(self: *Session, patch: Patch) !void {
        if (self.read_only) return error.ReadOnlySession;
        const a = self.arena.allocator();
        const old_provider = self.provider;
        const old_model = self.model;
        const old_effort = self.settings.effort;
        const old_mode = self.settings.mode;
        const old_goal = self.settings.goal;
        const old_title = self.title;
        const old_title_source = self.title_source;
        const old_preview = self.preview;

        var new_provider = old_provider;
        var new_model = old_model;
        var new_effort = old_effort;
        var new_mode = old_mode;
        var new_goal = old_goal;
        var new_title = old_title;
        var new_title_source = old_title_source;
        var new_preview = old_preview;
        if (patch.provider) |v| new_provider = try a.dupe(u8, v);
        if (patch.model) |v| new_model = try a.dupe(u8, v);
        if (patch.effort) |v| new_effort = try a.dupe(u8, v);
        if (patch.mode) |v| new_mode = try a.dupe(u8, v);
        if (patch.goal) |v| new_goal = try a.dupe(u8, v);
        if (patch.title) |v| new_title = try a.dupe(u8, v);
        if (patch.title_source) |v| new_title_source = try a.dupe(u8, v);
        if (patch.preview) |v| new_preview = try a.dupe(u8, v);

        self.provider = new_provider;
        self.model = new_model;
        self.settings.effort = new_effort;
        self.settings.mode = new_mode;
        self.settings.goal = new_goal;
        self.title = new_title;
        self.title_source = new_title_source;
        self.preview = new_preview;
        self.save() catch |e| {
            self.provider = old_provider;
            self.model = old_model;
            self.settings.effort = old_effort;
            self.settings.mode = old_mode;
            self.settings.goal = old_goal;
            self.title = old_title;
            self.title_source = old_title_source;
            self.preview = old_preview;
            return e;
        };
    }

    /// Records the first prompt preview without overwriting a user title.
    pub fn notePrompt(self: *Session, prompt: []const u8) void {
        const trimmed = std.mem.trim(u8, prompt, " \t\r\n");
        if (trimmed.len == 0) return;
        if (self.preview.len == 0) {
            const p = util.firstLine(trimmed, 160);
            self.preview = self.arena.allocator().dupe(u8, p) catch self.preview;
        }
        if (!std.mem.eql(u8, self.title_source, "user") and self.messages.items.len == 0) {
            const t = util.firstLine(trimmed, 72);
            if (t.len > 0) self.title = self.arena.allocator().dupe(u8, t) catch self.title;
        }
    }

    pub fn load(gpa: Allocator, io: Io, agent_dir: []const u8, id: []const u8) !*Session {
        if (id.len == 0 or std.mem.eql(u8, id, ".") or std.mem.eql(u8, id, "..")) return error.SessionNotFound;
        for (id) |c| if (c == '/' or c == '\\' or c == 0) return error.SessionNotFound;
        var tmp_arena: std.heap.ArenaAllocator = .init(gpa);
        defer tmp_arena.deinit();
        const ta = tmp_arena.allocator();
        const file = try util.join(ta, &.{ agent_dir, "sessions", try ta.print("{s}.json", .{id}) });
        const raw = util.readFile(ta, io, file, max_snapshot_read) orelse return error.SessionNotFound;
        return parseStored(gpa, io, agent_dir, id, raw);
    }

    /// Parses stored session JSON bytes without touching the filesystem.
    /// Exposed for migration tests and fuzz targets; `load` is the normal entry.
    pub fn parseStored(gpa: Allocator, io: Io, agent_dir: []const u8, id: []const u8, raw: []const u8) !*Session {
        var tmp_arena: std.heap.ArenaAllocator = .init(gpa);
        defer tmp_arena.deinit();
        const ta = tmp_arena.allocator();
        const v = json.parse(ta, raw) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidSession,
        };
        if (!json.isObject(v)) return error.InvalidSession;

        const self = try gpa.create(Session);
        errdefer gpa.destroy(self);
        var arena: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        var messages_arena: std.heap.ArenaAllocator = .init(gpa);
        errdefer messages_arena.deinit();
        const ma = messages_arena.allocator();

        var read_only = false;
        var read_only_reason: []const u8 = "";
        if (json.get(v, "version")) |ver_v| {
            switch (ver_v) {
                .integer => |ver| {
                    if (ver != current_version) {
                        read_only = true;
                        read_only_reason = try a.print("unsupported session version {d}; opened read-only", .{ver});
                    }
                },
                else => {
                    read_only = true;
                    read_only_reason = "invalid session version field; opened read-only";
                },
            }
        }

        const settings_v = json.get(v, "settings");
        const session_settings: Settings = .{
            .effort = if (settings_v) |sv| json.str(sv, "effort") else "",
            .mode = if (settings_v) |sv| json.str(sv, "mode") else "",
            .goal = if (settings_v) |sv| json.str(sv, "goal") else "",
        };
        self.* = .{
            .gpa = gpa,
            .arena = arena,
            .messages_arena = messages_arena,
            .io = io,
            .agent_dir = try a.dupe(u8, agent_dir),
            .id = try a.dupe(u8, json.strOr(v, "id", id)),
            .title = try a.dupe(u8, json.strOr(v, "title", "untitled")),
            .title_source = try a.dupe(u8, json.strOr(v, "title_source", "auto")),
            .preview = try a.dupe(u8, json.str(v, "preview")),
            .cwd = try a.dupe(u8, json.str(v, "cwd")),
            .provider = try a.dupe(u8, json.str(v, "provider")),
            .model = try a.dupe(u8, json.str(v, "model")),
            .settings = .{
                .effort = try a.dupe(u8, session_settings.effort),
                .mode = try a.dupe(u8, session_settings.mode),
                .goal = try a.dupe(u8, session_settings.goal),
            },
            .parent_session_id = try a.dupe(u8, json.str(v, "parent_session_id")),
            .created_ns = json.int(v, "created_ns"),
            .updated_ns = json.int(v, "updated_ns"),
            .read_only = read_only,
            .read_only_reason = read_only_reason,
        };
        for (json.arr(v, "messages")) |m| {
            try self.messages.append(ma, try json.clone(ma, m));
        }
        // Stamp stable IDs on legacy messages that predate message IDs.
        for (self.messages.items) |*m| {
            if (m.* != .object) continue;
            const cur = json.str(m.*, "id");
            if (cur.len > 0) {
                if (parseSeqSuffix("m", cur)) |n| self.next_msg_seq = @max(self.next_msg_seq, n + 1);
            } else {
                const gid = try ma.print("m{d}", .{self.next_msg_seq});
                self.next_msg_seq += 1;
                try m.object.put(ma, "id", .{ .string = gid });
            }
        }
        const legacy_summary_idx = self.hasLegacySummary();

        for (json.arr(v, "changes")) |c| {
            var decode_err = false;
            var before: ?[]const u8 = null;
            if (json.boolOr(c, "has_before", false)) {
                if (json.get(c, "before")) |bv| {
                    if (json.asStr(bv)) |bs| {
                        before = decodeBase64Strict(a, bs) catch |e| switch (e) {
                            error.OutOfMemory => return error.OutOfMemory,
                            error.InvalidBase64 => blk: {
                                decode_err = true;
                                break :blk null;
                            },
                        };
                    } else {
                        decode_err = true;
                    }
                } else {
                    decode_err = true;
                }
            }
            var after: []const u8 = "";
            if (json.get(c, "after")) |av| {
                if (json.asStr(av)) |as| {
                    after = decodeBase64Strict(a, as) catch |e| switch (e) {
                        error.OutOfMemory => return error.OutOfMemory,
                        error.InvalidBase64 => blk: {
                            decode_err = true;
                            break :blk "";
                        },
                    };
                } else {
                    decode_err = true;
                }
            } else {
                decode_err = true;
            }
            const mi_raw = json.intOr(c, "msg_index", -1);
            if (mi_raw < 0) decode_err = true;
            const mi: usize = if (mi_raw >= 0) @intCast(mi_raw) else 0;
            const ch_path = json.str(c, "path");

            const cid_raw = json.str(c, "id");
            const cid: []const u8 = if (cid_raw.len > 0) blk: {
                if (parseSeqSuffix("c", cid_raw)) |n| self.next_change_seq = @max(self.next_change_seq, n + 1);
                break :blk try a.dupe(u8, cid_raw);
            } else blk: {
                const gen = try a.print("c{d}", .{self.next_change_seq});
                self.next_change_seq += 1;
                break :blk gen;
            };

            const mid_raw = json.str(c, "msg_id");
            var mid: []const u8 = if (mid_raw.len > 0) try a.dupe(u8, mid_raw) else "";
            var unmapped = json.boolOr(c, "unmapped", false);

            // Migrate legacy index-only changes onto stable message IDs when safe.
            if (mid.len == 0 and !unmapped) {
                if (legacy_summary_idx == null and mi >= 1 and mi <= self.messages.items.len) {
                    const target_mid = json.str(self.messages.items[mi - 1], "id");
                    if (target_mid.len > 0) {
                        mid = try a.dupe(u8, target_mid);
                    } else {
                        unmapped = true;
                    }
                } else {
                    unmapped = true;
                }
            }

            try self.changes.append(a, .{
                .id = cid,
                .msg_id = mid,
                .path = try a.dupe(u8, ch_path),
                .before = before,
                .after = after,
                .msg_index = mi,
                .unmapped = unmapped,
                .decode_error = decode_err,
            });
        }
        if (json.get(v, "pending_rewind")) |prv| {
            if (prv != .null) {
                if (parsePendingRewind(a, prv)) |pr| {
                    self.pending_rewind = pr;
                } else |e| switch (e) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.CorruptPendingRewind => {
                        self.read_only = true;
                        if (self.read_only_reason.len == 0) {
                            self.read_only_reason = "corrupt pending_rewind recovery record; opened read-only";
                        }
                    },
                }
            }
        }
        // Repair incomplete transcripts in memory. Read-only sessions still
        // repair for display/rewind planning but `save()` never overwrites the
        // original file.
        self.messages = try repairTranscript(ma, self.messages.items, &self.next_msg_seq);
        self.arena = arena;
        self.messages_arena = messages_arena;
        return self;
    }

    fn parsePendingRewind(a: Allocator, prv: json.Value) error{ OutOfMemory, CorruptPendingRewind }!PendingRewind {
        if (!json.isObject(prv)) return error.CorruptPendingRewind;
        const tl_v = json.get(prv, "target_len") orelse return error.CorruptPendingRewind;
        const target_len: usize = switch (tl_v) {
            .integer => |n| if (n >= 0) @intCast(n) else return error.CorruptPendingRewind,
            else => return error.CorruptPendingRewind,
        };
        const ops_v = json.get(prv, "ops") orelse return error.CorruptPendingRewind;
        if (ops_v != .array) return error.CorruptPendingRewind;
        var ops: std.ArrayList(PendingOp) = .empty;
        for (ops_v.array.items) |ov| {
            if (!json.isObject(ov)) return error.CorruptPendingRewind;
            const pv = json.get(ov, "path") orelse return error.CorruptPendingRewind;
            const op_path = json.asStr(pv) orelse return error.CorruptPendingRewind;
            const ev = json.get(ov, "expected") orelse return error.CorruptPendingRewind;
            const es = json.asStr(ev) orelse return error.CorruptPendingRewind;
            const expected = decodeBase64Strict(a, es) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.InvalidBase64 => return error.CorruptPendingRewind,
            };
            const has_target_v = json.get(ov, "has_target") orelse return error.CorruptPendingRewind;
            const has_target = switch (has_target_v) {
                .bool => |b| b,
                else => return error.CorruptPendingRewind,
            };
            var target: ?[]const u8 = null;
            if (has_target) {
                const tv = json.get(ov, "target") orelse return error.CorruptPendingRewind;
                const ts = json.asStr(tv) orelse return error.CorruptPendingRewind;
                target = decodeBase64Strict(a, ts) catch |e| switch (e) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.InvalidBase64 => return error.CorruptPendingRewind,
                };
            }
            const applied_v = json.get(ov, "applied") orelse return error.CorruptPendingRewind;
            const applied = switch (applied_v) {
                .bool => |b| b,
                else => return error.CorruptPendingRewind,
            };
            try ops.append(a, .{
                .path = try a.dupe(u8, op_path),
                .expected = expected,
                .target = target,
                .applied = applied,
            });
        }
        return .{ .target_len = target_len, .ops = try ops.toOwnedSlice(a) };
    }

    const PlanEntry = struct {
        raw_path: []const u8,
        resolved_path: []const u8,
        expected: []const u8,
        target: ?[]const u8,
        decode_error: bool = false,
        outside_workspace: bool = false,
        chain_mismatch: bool = false,
    };

    const Plan = struct {
        target_len: usize,
        resuming: bool,
        resolved_cwd: []const u8,
        ops: []PendingOp,
        conflicts: []const Conflict,
    };

    /// Computes and validates the per-path rewind plan without mutating files or history.
    /// Returned slices are allocated from `out_a`.
    pub fn planRewind(self: *const Session, out_a: Allocator, keep_len: usize) Allocator.Error!RewindResult {
        const plan = try self.buildPlan(out_a, keep_len);
        return .{
            .ok = plan.conflicts.len == 0,
            .pending = self.pending_rewind != null,
            .target_len = plan.target_len,
            .conflicts = plan.conflicts,
        };
    }

    fn buildPlan(self: *const Session, out_a: Allocator, keep_len: usize) Allocator.Error!Plan {
        const target = @min(keep_len, self.messages.items.len);
        var conflicts: std.ArrayList(Conflict) = .empty;

        if (self.read_only) {
            const reason = if (self.read_only_reason.len > 0) self.read_only_reason else "session is read-only; cannot rewind";
            try conflicts.append(out_a, .{
                .path = "",
                .kind = .read_only_session,
                .reason = try out_a.dupe(u8, reason),
            });
            return .{
                .target_len = target,
                .resuming = self.pending_rewind != null,
                .resolved_cwd = "",
                .ops = &.{},
                .conflicts = try conflicts.toOwnedSlice(out_a),
            };
        }

        const resolved_cwd: []const u8 = if (self.cwd.len > 0)
            canonicalPathNoEnv(out_a, self.io, self.cwd, ".") catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.InvalidPath => "",
            }
        else
            "";

        // Resume an interrupted/partially-failed rewind if one is recorded.
        if (self.pending_rewind) |pr| {
            if (pr.target_len != target) {
                try conflicts.append(out_a, .{
                    .path = "",
                    .kind = .pending_rewind,
                    .reason = try out_a.print(
                        "an incomplete rewind to index {d} is pending; retry rewind to index {d} to finish recovery",
                        .{ pr.target_len, pr.target_len },
                    ),
                });
                return .{
                    .target_len = target,
                    .resuming = true,
                    .resolved_cwd = resolved_cwd,
                    .ops = &.{},
                    .conflicts = try conflicts.toOwnedSlice(out_a),
                };
            }
            for (pr.ops) |op| {
                if (op.applied) continue;
                const resolved = canonicalPathNoEnv(out_a, self.io, resolved_cwd, op.path) catch |e| switch (e) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.InvalidPath => {
                        try conflicts.append(out_a, .{
                            .path = try out_a.dupe(u8, op.path),
                            .kind = .outside_workspace,
                            .reason = "path is invalid or outside session workspace",
                        });
                        continue;
                    },
                };
                if (!isStrictlyWithinWorkspace(resolved, resolved_cwd)) {
                    try conflicts.append(out_a, .{
                        .path = try out_a.dupe(u8, op.path),
                        .kind = .outside_workspace,
                        .reason = "path resolves outside session workspace",
                    });
                    continue;
                }
                const max_read = @max(op.expected.len, if (op.target) |t| t.len else 0) + 1;
                switch (try readDiskFile(out_a, self.io, resolved, max_read)) {
                    .bytes => |disk| {
                        const matches_expected = std.mem.eql(u8, disk, op.expected);
                        const matches_target = if (op.target) |t| std.mem.eql(u8, disk, t) else false;
                        if (!matches_expected and !matches_target) {
                            try conflicts.append(out_a, .{
                                .path = try out_a.dupe(u8, op.path),
                                .kind = .content_mismatch,
                                .reason = "file on disk was modified externally during rewind recovery",
                            });
                        }
                    },
                    .missing => {
                        if (op.target != null) {
                            try conflicts.append(out_a, .{
                                .path = try out_a.dupe(u8, op.path),
                                .kind = .missing_file,
                                .reason = "file is missing on disk; expected recorded content",
                            });
                        }
                    },
                    .not_regular => {
                        try conflicts.append(out_a, .{
                            .path = try out_a.dupe(u8, op.path),
                            .kind = .unreadable_file,
                            .reason = "path is not a regular file",
                        });
                    },
                    .too_large => {
                        try conflicts.append(out_a, .{
                            .path = try out_a.dupe(u8, op.path),
                            .kind = .content_mismatch,
                            .reason = "file on disk differs from recorded snapshot",
                        });
                    },
                    .io_err => |ename| {
                        try conflicts.append(out_a, .{
                            .path = try out_a.dupe(u8, op.path),
                            .kind = .unreadable_file,
                            .reason = try out_a.print("cannot read file: {s}", .{ename}),
                        });
                    },
                }
            }
            return .{
                .target_len = target,
                .resuming = true,
                .resolved_cwd = resolved_cwd,
                .ops = pr.ops,
                .conflicts = try conflicts.toOwnedSlice(out_a),
            };
        }

        const ChangeDisposition = enum { keep, revert, unmapped };
        const classifyChange = struct {
            fn call(sess: *const Session, c: Change, target_len: usize, legacy_sum: ?usize) ChangeDisposition {
                if (c.unmapped) {
                    if (legacy_sum) |s_idx| {
                        if (target_len > s_idx and c.msg_index > sess.messages.items.len) return .keep;
                    }
                    return .unmapped;
                }
                if (c.msg_id.len > 0 or c.id.len > 0) {
                    for (sess.messages.items[0..target_len]) |m| {
                        if (messageOwnsChange(m, c)) return .keep;
                    }
                    for (sess.messages.items[target_len..]) |m| {
                        if (messageOwnsChange(m, c)) return .revert;
                    }
                    if (c.msg_id.len > 0) return .unmapped;
                }
                if (legacy_sum != null) return .unmapped;
                return if (c.msg_index <= target_len) .keep else .revert;
            }
        }.call;

        const legacy_sum = self.hasLegacySummary();

        // Fresh rewind: walk changes after `target` in reverse chronological order
        // and deduce expected current bytes and target bytes per canonical path.
        var entries: std.ArrayList(PlanEntry) = .empty;
        var i = self.changes.items.len;
        while (i > 0) {
            i -= 1;
            const c = self.changes.items[i];
            switch (classifyChange(self, c, target, legacy_sum)) {
                .keep => continue,
                .unmapped => {
                    try conflicts.append(out_a, .{
                        .path = try out_a.dupe(u8, c.path),
                        .kind = .unmapped_history,
                        .reason = "cannot rewind across unmapped compaction or legacy history boundary; recorded file change cannot be matched to a surviving message ID",
                    });
                    continue;
                },
                .revert => {},
            }

            var outside = false;
            const resolved = canonicalPathNoEnv(out_a, self.io, resolved_cwd, c.path) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.InvalidPath => blk: {
                    outside = true;
                    break :blk try out_a.dupe(u8, c.path);
                },
            };
            if (!outside and !isStrictlyWithinWorkspace(resolved, resolved_cwd)) {
                outside = true;
            }

            var existing_idx: ?usize = null;
            for (entries.items, 0..) |e_item, idx| {
                if (std.mem.eql(u8, e_item.resolved_path, resolved)) {
                    existing_idx = idx;
                    break;
                }
            }

            if (existing_idx) |idx| {
                var entry = &entries.items[idx];
                if (c.decode_error) entry.decode_error = true;
                if (outside) entry.outside_workspace = true;
                if (!entry.decode_error and !entry.chain_mismatch) {
                    if (entry.target) |prev_before| {
                        if (std.mem.eql(u8, prev_before, c.after)) {
                            entry.target = c.before;
                        } else {
                            entry.chain_mismatch = true;
                        }
                    } else {
                        entry.chain_mismatch = true;
                    }
                }
            } else {
                try entries.append(out_a, .{
                    .raw_path = try out_a.dupe(u8, c.path),
                    .resolved_path = resolved,
                    .expected = c.after,
                    .target = c.before,
                    .decode_error = c.decode_error,
                    .outside_workspace = outside,
                });
            }
        }

        var ops: std.ArrayList(PendingOp) = .empty;
        for (entries.items) |entry| {
            if (entry.decode_error) {
                try conflicts.append(out_a, .{
                    .path = entry.raw_path,
                    .kind = .corrupt_snapshot,
                    .reason = "saved file snapshot could not be decoded",
                });
                continue;
            }
            if (entry.outside_workspace) {
                try conflicts.append(out_a, .{
                    .path = entry.raw_path,
                    .kind = .outside_workspace,
                    .reason = "path resolves outside session workspace",
                });
                continue;
            }
            if (entry.chain_mismatch) {
                try conflicts.append(out_a, .{
                    .path = entry.raw_path,
                    .kind = .content_mismatch,
                    .reason = "recorded edit chain diverged; intermediate external edit detected",
                });
                continue;
            }
            switch (try readDiskFile(out_a, self.io, entry.resolved_path, entry.expected.len + 1)) {
                .bytes => |disk| {
                    if (!std.mem.eql(u8, disk, entry.expected)) {
                        try conflicts.append(out_a, .{
                            .path = entry.raw_path,
                            .kind = .content_mismatch,
                            .reason = "file on disk differs from recorded snapshot",
                        });
                        continue;
                    }
                },
                .missing => {
                    try conflicts.append(out_a, .{
                        .path = entry.raw_path,
                        .kind = .missing_file,
                        .reason = "file is missing on disk; expected recorded content",
                    });
                    continue;
                },
                .not_regular => {
                    try conflicts.append(out_a, .{
                        .path = entry.raw_path,
                        .kind = .unreadable_file,
                        .reason = "path is not a regular file",
                    });
                    continue;
                },
                .too_large => {
                    try conflicts.append(out_a, .{
                        .path = entry.raw_path,
                        .kind = .content_mismatch,
                        .reason = "file on disk differs from recorded snapshot",
                    });
                    continue;
                },
                .io_err => |ename| {
                    try conflicts.append(out_a, .{
                        .path = entry.raw_path,
                        .kind = .unreadable_file,
                        .reason = try out_a.print("cannot read file: {s}", .{ename}),
                    });
                    continue;
                },
            }
            try ops.append(out_a, .{
                .path = entry.resolved_path,
                .expected = entry.expected,
                .target = entry.target,
                .applied = false,
            });
        }

        return .{
            .target_len = target,
            .resuming = false,
            .resolved_cwd = resolved_cwd,
            .ops = try ops.toOwnedSlice(out_a),
            .conflicts = try conflicts.toOwnedSlice(out_a),
        };
    }

    /// Preflights, journals, applies file restores/deletes, and commits message
    /// truncation only after all file operations succeed. Returned slices live in `out_a`.
    pub fn rewind(self: *Session, out_a: Allocator, keep_len: usize) RewindResult {
        return self.rewindWithHooks(out_a, keep_len, .{});
    }

    fn rewindWithHooks(self: *Session, out_a: Allocator, keep_len: usize, hooks: RewindHooks) RewindResult {
        const plan = self.buildPlan(out_a, keep_len) catch {
            var fail = out_a.alloc(Failure, 1) catch return .{ .ok = false, .pending = self.pending_rewind != null };
            fail[0] = .{ .path = "", .reason = "out of memory" };
            return .{ .ok = false, .pending = self.pending_rewind != null, .failures = fail };
        };

        var res: RewindResult = .{
            .ok = false,
            .pending = self.pending_rewind != null,
            .target_len = plan.target_len,
            .conflicts = plan.conflicts,
        };
        if (plan.conflicts.len > 0) return res;

        var conflicts: std.ArrayList(Conflict) = .empty;
        var failures: std.ArrayList(Failure) = .empty;

        // Persist the recovery journal before mutating any workspace file.
        if (plan.ops.len > 0 and !plan.resuming) {
            const sa = self.arena.allocator();
            const owned_ops = sa.alloc(PendingOp, plan.ops.len) catch {
                failures.append(out_a, .{ .path = "", .reason = "out of memory" }) catch {};
                res.failures = failures.toOwnedSlice(out_a) catch &.{};
                return res;
            };
            for (plan.ops, 0..) |op, idx| {
                owned_ops[idx] = .{
                    .path = sa.dupe(u8, op.path) catch {
                        failures.append(out_a, .{ .path = op.path, .reason = "out of memory" }) catch {};
                        res.failures = failures.toOwnedSlice(out_a) catch &.{};
                        return res;
                    },
                    .expected = sa.dupe(u8, op.expected) catch {
                        failures.append(out_a, .{ .path = op.path, .reason = "out of memory" }) catch {};
                        res.failures = failures.toOwnedSlice(out_a) catch &.{};
                        return res;
                    },
                    .target = if (op.target) |t| (sa.dupe(u8, t) catch {
                        failures.append(out_a, .{ .path = op.path, .reason = "out of memory" }) catch {};
                        res.failures = failures.toOwnedSlice(out_a) catch &.{};
                        return res;
                    }) else null,
                    .applied = false,
                };
            }
            self.pending_rewind = .{ .target_len = plan.target_len, .ops = owned_ops };
            self.save() catch |e| {
                self.pending_rewind = null;
                const sp = self.path(out_a) catch "";
                failures.append(out_a, .{ .path = sp, .reason = @errorName(e) }) catch {};
                res.failures = failures.toOwnedSlice(out_a) catch &.{};
                return res;
            };
            res.pending = true;
        }

        // Execute unapplied ops, re-checking each file immediately before modifying it.
        if (self.pending_rewind) |*pr| {
            for (pr.ops) |*op| {
                if (op.applied) continue;

                const resolved = canonicalPathNoEnv(out_a, self.io, plan.resolved_cwd, op.path) catch {
                    conflicts.append(out_a, .{
                        .path = out_a.dupe(u8, op.path) catch op.path,
                        .kind = .outside_workspace,
                        .reason = "path resolves outside session workspace",
                    }) catch {};
                    break;
                };
                if (!isStrictlyWithinWorkspace(resolved, plan.resolved_cwd)) {
                    conflicts.append(out_a, .{
                        .path = out_a.dupe(u8, op.path) catch op.path,
                        .kind = .outside_workspace,
                        .reason = "path resolves outside session workspace",
                    }) catch {};
                    break;
                }

                const max_read = @max(op.expected.len, if (op.target) |t| t.len else 0) + 1;
                const disk_state = readDiskFile(out_a, self.io, resolved, max_read) catch {
                    failures.append(out_a, .{ .path = out_a.dupe(u8, op.path) catch op.path, .reason = "out of memory" }) catch {};
                    break;
                };

                var already_at_target = false;
                switch (disk_state) {
                    .bytes => |disk| {
                        if (std.mem.eql(u8, disk, op.expected)) {
                            // Matches expected pre-rewind state.
                        } else if (plan.resuming and op.target != null and std.mem.eql(u8, disk, op.target.?)) {
                            already_at_target = true;
                        } else {
                            conflicts.append(out_a, .{
                                .path = out_a.dupe(u8, op.path) catch op.path,
                                .kind = .content_mismatch,
                                .reason = "file changed on disk before rewind could apply",
                            }) catch {};
                            break;
                        }
                    },
                    .missing => {
                        if (plan.resuming and op.target == null) {
                            already_at_target = true;
                        } else {
                            conflicts.append(out_a, .{
                                .path = out_a.dupe(u8, op.path) catch op.path,
                                .kind = .missing_file,
                                .reason = "file disappeared before rewind could apply",
                            }) catch {};
                            break;
                        }
                    },
                    .not_regular => {
                        conflicts.append(out_a, .{
                            .path = out_a.dupe(u8, op.path) catch op.path,
                            .kind = .unreadable_file,
                            .reason = "path is not a regular file",
                        }) catch {};
                        break;
                    },
                    .too_large => {
                        conflicts.append(out_a, .{
                            .path = out_a.dupe(u8, op.path) catch op.path,
                            .kind = .content_mismatch,
                            .reason = "file changed on disk before rewind could apply",
                        }) catch {};
                        break;
                    },
                    .io_err => |ename| {
                        failures.append(out_a, .{
                            .path = out_a.dupe(u8, op.path) catch op.path,
                            .reason = ename,
                        }) catch {};
                        break;
                    },
                }

                if (already_at_target) {
                    op.applied = true;
                    self.save() catch {};
                    continue;
                }

                if (op.target) |target_bytes| {
                    const write_res = if (hooks.write_fn) |wf|
                        wf(hooks.ctx, self.io, resolved, target_bytes)
                    else
                        defaultWrite(self.io, resolved, target_bytes);
                    write_res catch |e| {
                        failures.append(out_a, .{
                            .path = out_a.dupe(u8, op.path) catch op.path,
                            .reason = @errorName(e),
                        }) catch {};
                        self.save() catch {};
                        break;
                    };
                    op.applied = true;
                    res.restored += 1;
                    self.save() catch {};
                } else {
                    const del_res = if (hooks.delete_fn) |df|
                        df(hooks.ctx, self.io, resolved)
                    else
                        defaultDelete(self.io, resolved);
                    del_res catch |e| {
                        failures.append(out_a, .{
                            .path = out_a.dupe(u8, op.path) catch op.path,
                            .reason = @errorName(e),
                        }) catch {};
                        self.save() catch {};
                        break;
                    };
                    op.applied = true;
                    res.deleted += 1;
                    self.save() catch {};
                }
            }
        }

        if (conflicts.items.len > 0 or failures.items.len > 0) {
            res.conflicts = conflicts.toOwnedSlice(out_a) catch &.{};
            res.failures = failures.toOwnedSlice(out_a) catch &.{};
            res.pending = self.pending_rewind != null;
            return res;
        }

        // All file ops succeeded; commit history truncation and save atomically.
        const sa = self.arena.allocator();
        const legacy_sum_commit = self.hasLegacySummary();
        var kept: std.ArrayList(Change) = .empty;
        for (self.changes.items) |c| {
            var keep = false;
            if (c.unmapped) {
                if (legacy_sum_commit) |s_idx| {
                    if (plan.target_len > s_idx and c.msg_index > self.messages.items.len) keep = true;
                }
            } else if (c.msg_id.len > 0 or c.id.len > 0) {
                for (self.messages.items[0..plan.target_len]) |m| {
                    if (messageOwnsChange(m, c)) {
                        keep = true;
                        break;
                    }
                }
                if (!keep and c.msg_id.len == 0 and legacy_sum_commit == null and c.msg_index <= plan.target_len) {
                    keep = true;
                }
            } else if (c.msg_index <= plan.target_len) {
                keep = true;
            }
            if (keep) {
                kept.append(sa, c) catch {
                    failures.append(out_a, .{ .path = "", .reason = "out of memory" }) catch {};
                    res.failures = failures.toOwnedSlice(out_a) catch &.{};
                    res.pending = self.pending_rewind != null;
                    return res;
                };
            }
        }
        const old_msg_len = self.messages.items.len;
        const old_changes = self.changes;
        const old_pending = self.pending_rewind;

        self.messages.items.len = plan.target_len;
        self.changes = kept;
        self.pending_rewind = null;

        self.save() catch |e| {
            // Roll back in-memory state if committing the session file fails.
            self.messages.items.len = old_msg_len;
            self.changes = old_changes;
            self.pending_rewind = old_pending;
            const sp = self.path(out_a) catch "";
            failures.append(out_a, .{ .path = sp, .reason = @errorName(e) }) catch {};
            res.failures = failures.toOwnedSlice(out_a) catch &.{};
            res.pending = self.pending_rewind != null;
            return res;
        };

        res.removed_messages = old_msg_len - plan.target_len;
        res.ok = true;
        res.pending = false;
        return res;
    }

    /// Creates a new session (new id) with copies of this session's messages,
    /// changes, provider/model, and session settings. Parent/scope fields are
    /// cleared so the fork is an independent top-level session.
    pub fn fork(self: *Session) !*Session {
        const child = try Session.initWith(.{
            .gpa = self.gpa,
            .io = self.io,
            .agent_dir = self.agent_dir,
            .cwd = self.cwd,
            .provider = self.provider,
            .model = self.model,
            .settings = self.settings,
            .title = "",
            .title_source = "auto",
            .preview = self.preview,
            .parent_session_id = "",
        });
        errdefer child.deinit();
        const ca = child.arena.allocator();
        const cma = child.messages_arena.allocator();
        child.title = try ca.print("{s} (fork)", .{self.title});
        for (self.messages.items) |m| try child.messages.append(cma, try json.clone(cma, m));
        for (self.changes.items) |c| try child.changes.append(ca, .{
            .id = try ca.dupe(u8, c.id),
            .msg_id = try ca.dupe(u8, c.msg_id),
            .path = try ca.dupe(u8, c.path),
            .before = if (c.before) |b| try ca.dupe(u8, b) else null,
            .after = try ca.dupe(u8, c.after),
            .msg_index = c.msg_index,
            .unmapped = c.unmapped,
            .decode_error = c.decode_error,
        });
        child.next_msg_seq = self.next_msg_seq;
        child.next_change_seq = self.next_change_seq;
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

/// Formats a `RewindResult` for terminal/text surfaces (TUI, diagnostics).
pub fn formatRewindMessage(a: Allocator, res: RewindResult) Allocator.Error![]u8 {
    if (res.ok) {
        return a.print("Rewound: removed {d} messages, restored {d} files, deleted {d} files.", .{
            res.removed_messages,
            res.restored,
            res.deleted,
        });
    }
    var out: std.ArrayList(u8) = .empty;
    if (res.conflicts.len > 0) {
        try out.print(a, "Rewind blocked by {d} conflict(s); history and files unchanged:\n", .{res.conflicts.len});
        for (res.conflicts) |c| {
            if (c.path.len > 0) {
                try out.print(a, "  - {s} [{s}]: {s}\n", .{ c.path, @tagName(c.kind), c.reason });
            } else {
                try out.print(a, "  - [{s}]: {s}\n", .{ @tagName(c.kind), c.reason });
            }
        }
    }
    if (res.failures.len > 0) {
        try out.print(a, "Rewind failed ({d} restored, {d} deleted before error; history preserved):\n", .{
            res.restored,
            res.deleted,
        });
        for (res.failures) |f| {
            if (f.path.len > 0) {
                try out.print(a, "  - {s}: {s}\n", .{ f.path, f.reason });
            } else {
                try out.print(a, "  - {s}\n", .{f.reason});
            }
        }
    }
    if (res.pending) {
        try out.print(a, "Recovery checkpoint saved for index {d}; resolve the issue and rerun rewind to finish.\n", .{res.target_len});
    }
    return a.dupe(u8, std.mem.trimEnd(u8, out.items, "\n"));
}

/// Serializes a `RewindResult` into the JSON shape shared by HTTP and Web UI.
pub fn rewindResultJson(a: Allocator, res: RewindResult, message_count: usize) Allocator.Error!json.Value {
    var conflicts = json.emptyArray(a);
    for (res.conflicts) |c| {
        try json.push(&conflicts, try json.object(a, .{
            .path = c.path,
            .kind = @tagName(c.kind),
            .reason = c.reason,
        }));
    }
    var failures = json.emptyArray(a);
    for (res.failures) |f| {
        try json.push(&failures, try json.object(a, .{
            .path = f.path,
            .reason = f.reason,
        }));
    }
    var obj = try json.object(a, .{
        .ok = res.ok,
        .pending = res.pending,
        .target_index = res.target_len,
        .removed = res.removed_messages,
        .restored = res.restored,
        .deleted = res.deleted,
        .messages = message_count,
        .conflicts = conflicts,
        .failures = failures,
    });
    if (!res.ok) {
        const err_msg: []const u8 = if (res.conflicts.len > 0)
            "rewind blocked by file conflicts"
        else if (res.pending)
            "rewind partially failed; retry to finish recovery"
        else
            "rewind failed";
        try obj.object.put(a, "error", .{ .string = err_msg });
    }
    return obj;
}

/// Lists sessions under `<agent_dir>/sessions`, newest first.
/// Renders canonical conversation messages as a portable Markdown transcript.
pub fn exportMarkdown(a: Allocator, messages: []const json.Value) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "# jig session\n\n");
    for (messages) |m| {
        const role = json.str(m, "role");
        if (std.mem.eql(u8, role, "user")) {
            var has_text = false;
            var body: std.ArrayList(u8) = .empty;
            for (json.arr(m, "content")) |b| {
                const bt = json.str(b, "type");
                if (std.mem.eql(u8, bt, "text")) {
                    const txt = std.mem.trim(u8, json.str(b, "text"), " \t\r\n");
                    if (txt.len == 0) continue;
                    if (has_text) try body.appendSlice(a, "\n\n");
                    try body.appendSlice(a, txt);
                    has_text = true;
                } else if (std.mem.eql(u8, bt, "image")) {
                    const mt = if (json.str(b, "media_type").len > 0) json.str(b, "media_type") else "image";
                    if (has_text) try body.appendSlice(a, "\n\n");
                    try body.print(a, "_[image attachment: {s}]_", .{mt});
                    has_text = true;
                }
            }
            if (has_text) {
                try out.appendSlice(a, "## User\n\n");
                try out.appendSlice(a, body.items);
                try out.appendSlice(a, "\n\n");
            }
        } else if (std.mem.eql(u8, role, "assistant")) {
            var body: std.ArrayList(u8) = .empty;
            for (json.arr(m, "content")) |b| {
                const bt = json.str(b, "type");
                if (std.mem.eql(u8, bt, "text")) {
                    const txt = std.mem.trim(u8, json.str(b, "text"), " \t\r\n");
                    if (txt.len == 0) continue;
                    if (body.items.len > 0) try body.appendSlice(a, "\n\n");
                    try body.appendSlice(a, txt);
                } else if (std.mem.eql(u8, bt, "tool_use")) {
                    const name = json.str(b, "name");
                    const input = json.get(b, "input") orelse json.emptyObject();
                    const summary = if (json.str(input, "path").len > 0)
                        json.str(input, "path")
                    else if (json.str(input, "command").len > 0)
                        util.firstLine(json.str(input, "command"), 120)
                    else if (json.str(input, "focus").len > 0)
                        json.str(input, "focus")
                    else
                        "";
                    if (body.items.len > 0) try body.appendSlice(a, "\n\n");
                    if (summary.len > 0) {
                        try body.print(a, "- tool `{s}`: `{s}`", .{ name, summary });
                    } else {
                        try body.print(a, "- tool `{s}`", .{name});
                    }
                }
            }
            if (body.items.len > 0) {
                try out.appendSlice(a, "## Assistant\n\n");
                try out.appendSlice(a, body.items);
                try out.appendSlice(a, "\n\n");
            }
        }
    }
    return out.toOwnedSlice(a);
}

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
        const raw = util.readFile(a, io, full, max_snapshot_read) orelse continue;
        const v = json.parse(a, raw) catch continue;
        out.append(a, .{
            .id = json.str(v, "id"),
            .title = json.strOr(v, "title", "untitled"),
            .cwd = json.str(v, "cwd"),
            .model = json.str(v, "model"),
            .provider = json.str(v, "provider"),
            .preview = json.str(v, "preview"),
            .first_prompt = firstUserPrompt(a, json.arr(v, "messages")),
            .title_source = json.strOr(v, "title_source", "auto"),
            .parent_session_id = json.str(v, "parent_session_id"),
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

pub const SearchHit = struct {
    info: Info,
    snippet: []const u8 = "",
};

fn indexOfIgnoreCase(haystack: []const u8, needle: []const u8) ?usize {
    if (needle.len == 0) return 0;
    if (needle.len > haystack.len) return null;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.toLower(haystack[i]) == std.ascii.toLower(needle[0])) {
            var j: usize = 1;
            while (j < needle.len and std.ascii.toLower(haystack[i + j]) == std.ascii.toLower(needle[j])) : (j += 1) {}
            if (j == needle.len) return i;
        }
    }
    return null;
}

fn messageSnippet(a: Allocator, msgs: []const json.Value, needle: []const u8) ?[]const u8 {
    for (msgs) |m| {
        for (json.arr(m, "content")) |b| {
            for ([_][]const u8{ "text", "thinking", "content" }) |field| {
                const t = json.str(b, field);
                if (t.len == 0) continue;
                const idx = indexOfIgnoreCase(t, needle) orelse continue;
                var start = if (idx > 48) idx - 48 else 0;
                while (start < idx and util.isContinuation(t[start])) start += 1;
                var end = @min(t.len, idx + needle.len + 80);
                while (end < t.len and util.isContinuation(t[end])) end += 1;
                var out: std.ArrayList(u8) = .empty;
                if (start > 0) out.appendSlice(a, "…") catch return null;
                out.appendSlice(a, t[start..end]) catch return null;
                if (end < t.len) out.appendSlice(a, "…") catch return null;
                const s = out.toOwnedSlice(a) catch return null;
                for (s) |*ch| {
                    if (ch.* == '\n' or ch.* == '\r' or ch.* == '\t') ch.* = ' ';
                }
                return s;
            }
        }
    }
    return null;
}

/// Searches saved sessions by title, cwd, model, and message text (ASCII
/// case-insensitive). Returns newest matches first (up to 100).
pub fn search(a: Allocator, io: Io, agent_dir: []const u8, query: []const u8) []SearchHit {
    var out: std.ArrayList(SearchHit) = .empty;
    const dir_path = util.join(a, &.{ agent_dir, "sessions" }) catch return out.items;
    var dir = Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch return out.items;
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch null) |e| {
        if (out.items.len >= 100) break;
        if (e.kind != .file) continue;
        if (!std.mem.endsWith(u8, e.name, ".json")) continue;
        const full = util.join(a, &.{ dir_path, e.name }) catch continue;
        const raw = util.readFile(a, io, full, max_snapshot_read) orelse continue;
        const v = json.parse(a, raw) catch continue;
        if (!json.isObject(v)) continue;
        const id = json.str(v, "id");
        const title = json.strOr(v, "title", "untitled");
        const cwd = json.str(v, "cwd");
        const model = json.str(v, "model");
        var match = query.len == 0 or indexOfIgnoreCase(title, query) != null or indexOfIgnoreCase(id, query) != null or indexOfIgnoreCase(cwd, query) != null or indexOfIgnoreCase(model, query) != null;
        var snippet: []const u8 = "";
        if (!match) {
            if (messageSnippet(a, json.arr(v, "messages"), query)) |sn| {
                match = true;
                snippet = sn;
            }
        } else if (query.len > 0) {
            snippet = util.firstLine(title, 160);
        }
        if (!match) continue;
        out.append(a, .{
            .info = .{
                .id = id,
                .title = title,
                .cwd = cwd,
                .model = model,
                .updated_ns = json.int(v, "updated_ns"),
                .message_count = json.arr(v, "messages").len,
            },
            .snippet = snippet,
        }) catch {};
    }
    std.mem.sort(SearchHit, out.items, {}, struct {
        fn gt(_: void, x: SearchHit, y: SearchHit) bool {
            return x.info.updated_ns > y.info.updated_ns;
        }
    }.gt);
    return out.items;
}

/// Updates the title of a saved session file atomically.
pub fn rename(a: Allocator, io: Io, agent_dir: []const u8, id: []const u8, title: []const u8) !void {
    if (id.len == 0 or std.mem.eql(u8, id, ".") or std.mem.eql(u8, id, "..")) return error.InvalidSession;
    for (id) |c| if (c == '/' or c == '\\' or c == 0) return error.InvalidSession;
    const file = try util.join(a, &.{ agent_dir, "sessions", try a.print("{s}.json", .{id}) });
    const raw = util.readFile(a, io, file, max_snapshot_read) orelse return error.SessionNotFound;
    var root = json.parse(a, raw) catch return error.InvalidSession;
    if (!json.isObject(root)) return error.InvalidSession;
    try json.put(a, &root, "title", .{ .string = title });
    try json.put(a, &root, "title_source", .{ .string = "user" });
    const text = try json.stringify(a, root);
    const tmp = try a.print("{s}.tmp", .{file});
    const dir = util.dirname(file);
    Io.Dir.cwd().createDirPath(io, dir) catch {};
    const f = try Io.Dir.cwd().createFile(io, tmp, .{ .truncate = true });
    defer f.close(io);
    try f.writeStreamingAll(io, text);
    Io.Dir.cwd().rename(tmp, Io.Dir.cwd(), file, io) catch |e| {
        if (builtin.target.os.tag == .windows) {
            Io.Dir.cwd().deleteFile(io, file) catch {};
            Io.Dir.cwd().rename(tmp, Io.Dir.cwd(), file, io) catch return e;
        } else return e;
    };
}

pub fn latestForCwd(a: Allocator, io: Io, agent_dir: []const u8, cwd: []const u8) ?[]const u8 {
    const infos = list(a, io, agent_dir);
    for (infos) |i| {
        if (std.mem.eql(u8, i.cwd, cwd)) return i.id;
    }
    return null;
}

fn addTestTurn(a: Allocator, s: *Session, user_text: []const u8, assistant_text: []const u8) !void {
    var msgs: std.ArrayList(json.Value) = .empty;
    for (s.messages.items) |m| try msgs.append(a, m);
    try msgs.append(a, try json.object(a, .{ .role = "user", .content = .{.{ .type = "text", .text = user_text }} }));
    try msgs.append(a, try json.object(a, .{ .role = "assistant", .content = .{.{ .type = "text", .text = assistant_text }} }));
    s.syncMessages(msgs.items);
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
    try addTestTurn(a, s, "fix it", "done");
    const fpath = try util.join(a, &.{ cwd, "notes.txt" });
    try util.writeFile(io, fpath, "old");
    s.addChange(.{ .path = fpath, .before = "old", .after = "new" }, 1);
    try util.writeFile(io, fpath, "new");
    try s.save();
    const loaded = try Session.load(gpa, io, agent_dir, s.id);
    defer loaded.deinit();
    try std.testing.expectEqual(@as(usize, 2), loaded.messages.items.len);
    try std.testing.expectEqual(@as(usize, 1), loaded.changes.items.len);
    const forked = try loaded.fork();
    defer forked.deinit();
    try std.testing.expect(!std.mem.eql(u8, forked.id, loaded.id));
    const res = loaded.rewind(a, 0);
    try std.testing.expect(res.ok);
    try std.testing.expectEqual(@as(usize, 2), res.removed_messages);
    try std.testing.expectEqual(@as(usize, 1), res.restored);
    const restored = try tmp.dir.readFileAlloc(io, "notes.txt", a, .limited(1024));
    try std.testing.expectEqualStrings("old", restored);

    // Fork kept its own independent history and now detects conflict against already-reverted file.
    const fork_reloaded = try Session.load(gpa, io, agent_dir, forked.id);
    defer fork_reloaded.deinit();
    try std.testing.expectEqual(@as(usize, 2), fork_reloaded.messages.items.len);
    const fork_res = fork_reloaded.rewind(a, 0);
    try std.testing.expect(!fork_res.ok);
    try std.testing.expectEqual(@as(usize, 1), fork_res.conflicts.len);
    try std.testing.expectEqual(ConflictKind.content_mismatch, fork_res.conflicts[0].kind);
    try std.testing.expectEqual(@as(usize, 2), fork_reloaded.messages.items.len);
}

test "rewind preflight detects manual edit, missing file, outside path, and corrupt snapshot" {
    const gpa = std.testing.allocator;
    var threaded: Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const ws = try util.join(a, &.{ root, "ws" });
    try Io.Dir.cwd().createDirPath(io, ws);
    const agent_dir = try util.join(a, &.{ root, "agent" });

    // 1. Manual edit blocks rewind and leaves file + history intact.
    const s1 = try Session.init(gpa, io, agent_dir, ws, "mock", "manual edit");
    defer s1.deinit();
    try addTestTurn(a, s1, "edit", "ok");
    const f1 = try util.join(a, &.{ ws, "a.txt" });
    s1.addChange(.{ .path = f1, .before = "v0", .after = "v1" }, 1);
    try util.writeFile(io, f1, "v2");
    try s1.save();
    const plan1 = try s1.planRewind(a, 0);
    try std.testing.expect(!plan1.ok);
    try std.testing.expectEqual(@as(usize, 1), plan1.conflicts.len);
    try std.testing.expectEqual(ConflictKind.content_mismatch, plan1.conflicts[0].kind);
    const r1 = s1.rewind(a, 0);
    try std.testing.expect(!r1.ok);
    try std.testing.expectEqual(@as(usize, 1), r1.conflicts.len);
    try std.testing.expectEqual(ConflictKind.content_mismatch, r1.conflicts[0].kind);
    try std.testing.expectEqual(@as(usize, 2), s1.messages.items.len);
    try std.testing.expectEqualStrings("v2", util.readFile(a, io, f1, 1024).?);

    // 2. Missing file blocks rewind.
    const s2 = try Session.init(gpa, io, agent_dir, ws, "mock", "missing file");
    defer s2.deinit();
    try addTestTurn(a, s2, "create", "ok");
    const f2 = try util.join(a, &.{ ws, "gone.txt" });
    s2.addChange(.{ .path = f2, .before = null, .after = "created" }, 1);
    const r2 = s2.rewind(a, 0);
    try std.testing.expect(!r2.ok);
    try std.testing.expectEqual(@as(usize, 1), r2.conflicts.len);
    try std.testing.expectEqual(ConflictKind.missing_file, r2.conflicts[0].kind);
    try std.testing.expectEqual(@as(usize, 2), s2.messages.items.len);

    // 3. Path escaping workspace blocks rewind.
    const s3 = try Session.init(gpa, io, agent_dir, ws, "mock", "escape");
    defer s3.deinit();
    try addTestTurn(a, s3, "escape", "ok");
    const outside = try util.join(a, &.{ root, "escape.txt" });
    try util.writeFile(io, outside, "secret");
    s3.addChange(.{ .path = outside, .before = "old", .after = "secret" }, 1);
    const r3 = s3.rewind(a, 0);
    try std.testing.expect(!r3.ok);
    try std.testing.expectEqual(@as(usize, 1), r3.conflicts.len);
    try std.testing.expectEqual(ConflictKind.outside_workspace, r3.conflicts[0].kind);
    try std.testing.expectEqualStrings("secret", util.readFile(a, io, outside, 1024).?);

    // 4. Corrupt base64 snapshot on disk loads safely and blocks rewind.
    const s4_dir = try util.join(a, &.{ agent_dir, "sessions" });
    try Io.Dir.cwd().createDirPath(io, s4_dir);
    const corrupt_path = try util.join(a, &.{ s4_dir, "corrupt_snap.json" });
    const f4 = try util.join(a, &.{ ws, "c.txt" });
    try util.writeFile(io, f4, "abc");
    const corrupt_json = try a.print(
        "{{\"version\":1,\"id\":\"corrupt_snap\",\"title\":\"t\",\"cwd\":{f},\"model\":\"m\",\"created_ns\":1,\"updated_ns\":1,\"messages\":[{{\"role\":\"user\",\"content\":[{{\"type\":\"text\",\"text\":\"hi\"}}]}}],\"changes\":[{{\"path\":{f},\"has_before\":true,\"before\":\"!!!not-base64!!!\",\"after\":\"YWJj\",\"msg_index\":1}}]}}",
        .{ std.json.fmt(ws, .{}), std.json.fmt(f4, .{}) },
    );
    try util.writeFile(io, corrupt_path, corrupt_json);
    const loaded4 = try Session.load(gpa, io, agent_dir, "corrupt_snap");
    defer loaded4.deinit();
    const r4 = loaded4.rewind(a, 0);
    try std.testing.expect(!r4.ok);
    try std.testing.expectEqual(@as(usize, 1), r4.conflicts.len);
    try std.testing.expectEqual(ConflictKind.corrupt_snapshot, r4.conflicts[0].kind);
    try std.testing.expectEqualStrings("abc", util.readFile(a, io, f4, 1024).?);
}

test "rewind handles consecutive edits, created file deletion, and binary bytes" {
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

    const s = try Session.init(gpa, io, agent_dir, cwd, "mock", "multi");
    defer s.deinit();
    try addTestTurn(a, s, "turn 1", "ok");

    // Newly created file edited twice should delete cleanly on rewind(0).
    const created = try util.join(a, &.{ cwd, "new.txt" });
    s.addChange(.{ .path = created, .before = null, .after = "step1" }, 1);
    s.addChange(.{ .path = created, .before = "step1", .after = "step2" }, 1);
    try util.writeFile(io, created, "step2");

    // Existing binary file edited twice should restore exact original binary bytes.
    const bin_path = try util.join(a, &.{ cwd, "data.bin" });
    const bin0 = [_]u8{ 0x00, 0xFF, 0x10, 0x80, 0xFE, 0x00, 'A' };
    const bin1 = [_]u8{ 0x01, 0x02, 0x00, 0xFD };
    const bin2 = [_]u8{ 0x99, 0x00, 0xAA, 0xBB, 0xCC };
    s.addChange(.{ .path = bin_path, .before = &bin0, .after = &bin1 }, 1);
    s.addChange(.{ .path = bin_path, .before = &bin1, .after = &bin2 }, 1);
    try util.writeFile(io, bin_path, &bin2);

    try s.save();
    const loaded = try Session.load(gpa, io, agent_dir, s.id);
    defer loaded.deinit();

    const res = loaded.rewind(a, 0);
    try std.testing.expect(res.ok);
    try std.testing.expectEqual(@as(usize, 1), res.deleted);
    try std.testing.expectEqual(@as(usize, 1), res.restored);
    try std.testing.expectEqual(@as(usize, 2), res.removed_messages);
    try std.testing.expect(!util.exists(io, created));
    try std.testing.expectEqualSlices(u8, &bin0, util.readFile(a, io, bin_path, 1024).?);
}

test "rewind partial failure preserves history and resumes after restart" {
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

    const s = try Session.init(gpa, io, agent_dir, cwd, "mock", "partial");
    const sid = try a.dupe(u8, s.id);
    try addTestTurn(a, s, "edit two files", "done");

    const f1 = try util.join(a, &.{ cwd, "first.txt" });
    const f2 = try util.join(a, &.{ cwd, "second.txt" });
    try util.writeFile(io, f1, "new1");
    try util.writeFile(io, f2, "new2");
    s.addChange(.{ .path = f1, .before = "old1", .after = "new1" }, 1);
    s.addChange(.{ .path = f2, .before = "old2", .after = "new2" }, 1);
    try s.save();

    const FailOnSecond = struct {
        writes: usize = 0,
        fn write(ctx: ?*anyopaque, io_arg: Io, p: []const u8, data: []const u8) ApplyError!void {
            const st: *@This() = @ptrCast(@alignCast(ctx.?));
            st.writes += 1;
            if (st.writes == 2) return error.AccessDenied;
            return defaultWrite(io_arg, p, data);
        }
    };
    var fail_ctx: FailOnSecond = .{};
    const r1 = s.rewindWithHooks(a, 0, .{ .ctx = &fail_ctx, .write_fn = FailOnSecond.write });
    try std.testing.expect(!r1.ok);
    try std.testing.expect(r1.pending);
    try std.testing.expectEqual(@as(usize, 1), r1.restored); // only succeeded file counted
    try std.testing.expectEqual(@as(usize, 0), r1.removed_messages); // history not committed
    try std.testing.expectEqual(@as(usize, 1), r1.failures.len);
    try std.testing.expectEqualStrings("AccessDenied", r1.failures[0].reason);
    try std.testing.expectEqual(@as(usize, 2), s.messages.items.len);
    // Reverse order applies second.txt first, then fails on first.txt.
    try std.testing.expectEqualStrings("old2", util.readFile(a, io, f2, 1024).?);
    try std.testing.expectEqualStrings("new1", util.readFile(a, io, f1, 1024).?);

    // Simulate process restart by freeing Session and reloading from disk.
    s.deinit();
    const restarted = try Session.load(gpa, io, agent_dir, sid);
    defer restarted.deinit();
    try std.testing.expect(restarted.pending_rewind != null);
    try std.testing.expectEqual(@as(usize, 2), restarted.messages.items.len);

    // Asking for a different target index while recovery is pending must be rejected.
    const wrong_idx = restarted.rewind(a, 1);
    try std.testing.expect(!wrong_idx.ok);
    try std.testing.expectEqual(ConflictKind.pending_rewind, wrong_idx.conflicts[0].kind);

    // Resuming rewind to the pending target completes remaining file and commits history.
    const r2 = restarted.rewind(a, 0);
    try std.testing.expect(r2.ok);
    try std.testing.expect(!r2.pending);
    try std.testing.expectEqual(@as(usize, 1), r2.restored);
    try std.testing.expectEqual(@as(usize, 2), r2.removed_messages);
    try std.testing.expect(restarted.pending_rewind == null);
    try std.testing.expectEqualStrings("old1", util.readFile(a, io, f1, 1024).?);
    try std.testing.expectEqualStrings("old2", util.readFile(a, io, f2, 1024).?);
}

test "legacy v1 session loads normally and unsupported future version opens read-only" {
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
    const sdir = try util.join(a, &.{ agent_dir, "sessions" });
    try Io.Dir.cwd().createDirPath(io, sdir);

    // Legacy v1 sample (no pending_rewind field).
    const fpath = try util.join(a, &.{ cwd, "legacy.txt" });
    try util.writeFile(io, fpath, "new");
    const legacy_file = try util.join(a, &.{ sdir, "legacy_v1.json" });
    const legacy_raw = try a.print(
        "{{\"version\":1,\"id\":\"legacy_v1\",\"title\":\"legacy\",\"cwd\":{f},\"model\":\"m\",\"created_ns\":1,\"updated_ns\":1,\"messages\":[{{\"role\":\"user\",\"content\":[{{\"type\":\"text\",\"text\":\"hi\"}}]}}],\"changes\":[{{\"path\":{f},\"has_before\":true,\"before\":\"b2xk\",\"after\":\"bmV3\",\"msg_index\":1}}]}}",
        .{ std.json.fmt(cwd, .{}), std.json.fmt(fpath, .{}) },
    );
    try util.writeFile(io, legacy_file, legacy_raw);
    const legacy = try Session.load(gpa, io, agent_dir, "legacy_v1");
    defer legacy.deinit();
    try std.testing.expect(!legacy.read_only);
    const lr = legacy.rewind(a, 0);
    try std.testing.expect(lr.ok);
    try std.testing.expectEqualStrings("old", util.readFile(a, io, fpath, 1024).?);

    // Future version opens read-only and refuses to overwrite original file.
    const future_file = try util.join(a, &.{ sdir, "future_v9.json" });
    const future_raw = try a.print(
        "{{\"version\":9,\"id\":\"future_v9\",\"title\":\"future\",\"cwd\":{f},\"model\":\"m\",\"created_ns\":1,\"updated_ns\":1,\"messages\":[{{\"role\":\"user\",\"content\":[{{\"type\":\"text\",\"text\":\"keep me\"}}]}}],\"changes\":[]}}",
        .{std.json.fmt(cwd, .{})},
    );
    try util.writeFile(io, future_file, future_raw);
    const future = try Session.load(gpa, io, agent_dir, "future_v9");
    defer future.deinit();
    try std.testing.expect(future.read_only);
    // Trailing user prompt without a response gains a synthetic interrupted assistant marker.
    try std.testing.expectEqual(@as(usize, 2), future.messages.items.len);
    try std.testing.expectError(error.ReadOnlySession, future.save());
    const fr = future.rewind(a, 0);
    try std.testing.expect(!fr.ok);
    try std.testing.expectEqual(ConflictKind.read_only_session, fr.conflicts[0].kind);
    try std.testing.expectEqualStrings(future_raw, util.readFile(a, io, future_file, 4096).?);
}

test "unmapped legacy compaction boundary blocks rewind across boundary" {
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
    const sdir = try util.join(a, &.{ agent_dir, "sessions" });
    try Io.Dir.cwd().createDirPath(io, sdir);

    const f_old = try util.join(a, &.{ cwd, "before_compact.txt" });
    try util.writeFile(io, f_old, "new_old");

    // Legacy compacted session: messages[0] is a plain summary without compaction metadata,
    // and change has msg_index=5 (> messages.len=1) with no msg_id.
    const sf = try util.join(a, &.{ sdir, "legacy_compacted.json" });
    const raw = try a.print(
        "{{\"version\":1,\"id\":\"legacy_compacted\",\"title\":\"old\",\"cwd\":{f},\"model\":\"m\",\"created_ns\":1,\"updated_ns\":1,\"messages\":[{{\"role\":\"user\",\"content\":[{{\"type\":\"text\",\"text\":\"[Summary of earlier conversation — older messages were compacted to save context]\\nDid work.\"}}]}},{{\"id\":\"m10\",\"role\":\"user\",\"content\":[{{\"type\":\"text\",\"text\":\"next\"}}]}}],\"changes\":[{{\"path\":{f},\"has_before\":true,\"before\":\"b2xk\",\"after\":\"bmV3X29sZA==\",\"msg_index\":5}}]}}",
        .{ std.json.fmt(cwd, .{}), std.json.fmt(f_old, .{}) },
    );
    try util.writeFile(io, sf, raw);

    const loaded = try Session.load(gpa, io, agent_dir, "legacy_compacted");
    defer loaded.deinit();
    try std.testing.expect(loaded.changes.items[0].unmapped);

    // Rewinding to index 0 crosses the unmapped summary boundary -> blocked!
    const blocked = loaded.rewind(a, 0);
    try std.testing.expect(!blocked.ok);
    try std.testing.expectEqual(@as(usize, 1), blocked.conflicts.len);
    try std.testing.expectEqual(ConflictKind.unmapped_history, blocked.conflicts[0].kind);
    try std.testing.expectEqualStrings("new_old", util.readFile(a, io, f_old, 1024).?);
    try std.testing.expectEqual(@as(usize, 3), loaded.messages.items.len);

    // Rewinding to index 1 does NOT cross the legacy summary at index 0 -> succeeds and keeps f_old!
    const safe_partial = loaded.rewind(a, 1);
    try std.testing.expect(safe_partial.ok);
    try std.testing.expectEqual(@as(usize, 2), safe_partial.removed_messages);
    try std.testing.expectEqualStrings("new_old", util.readFile(a, io, f_old, 1024).?);
}

test "session parse is allocation-failure safe" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const raw =
        "{\"version\":1,\"id\":\"af\",\"title\":\"t\",\"cwd\":\"/tmp\",\"model\":\"m\",\"created_ns\":1,\"updated_ns\":2," ++
        "\"messages\":[{\"id\":\"m1\",\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"hi\"}]}]," ++
        "\"changes\":[{\"id\":\"c1\",\"msg_id\":\"m1\",\"path\":\"/tmp/a.txt\",\"has_before\":true,\"before\":\"b2xk\",\"after\":\"bmV3\",\"msg_index\":1}]," ++
        "\"pending_rewind\":{\"target_len\":0,\"ops\":[{\"path\":\"/tmp/a.txt\",\"expected\":\"bmV3\",\"has_target\":true,\"target\":\"b2xk\",\"applied\":false}]}}";
    const Case = struct {
        fn run(alloc: Allocator, io_arg: Io, raw_arg: []const u8) !void {
            const s = try Session.parseStored(alloc, io_arg, "agent", "af", raw_arg);
            defer s.deinit();
            try std.testing.expectEqual(@as(usize, 2), s.messages.items.len);
            try std.testing.expect(s.pending_rewind != null);
        }
    };
    try std.testing.checkAllAllocationFailures(gpa, Case.run, .{ io, raw });
}

test "session save is allocation-failure safe and keeps its arena bounded" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const cwd = try tmp.dir.realPathFileAlloc(io, ".", a);
    const agent_dir = try util.join(a, &.{ cwd, "agent" });
    const file_path = try util.join(a, &.{ cwd, "alloc.txt" });
    const Case = struct {
        fn run(alloc: Allocator, io_arg: Io, agent_dir_arg: []const u8, cwd_arg: []const u8, file_arg: []const u8) !void {
            const s = try Session.init(alloc, io_arg, agent_dir_arg, cwd_arg, "mock", "alloc failure save");
            defer s.deinit();
            const sa = s.arena.allocator();
            const msg = try json.object(sa, .{ .id = "m1", .role = "user", .content = .{.{ .type = "text", .text = "hello" }} });
            try s.messages.append(sa, msg);
            s.next_msg_seq = 2;
            try s.changes.append(sa, .{
                .id = "c1",
                .msg_id = "m1",
                .path = try sa.dupe(u8, file_arg),
                .before = try sa.dupe(u8, "old"),
                .after = try sa.dupe(u8, "new"),
                .msg_index = 1,
            });
            try s.save();
        }
    };
    try std.testing.checkAllAllocationFailures(gpa, Case.run, .{ io, agent_dir, cwd, file_path });

    // Saves stage JSON in a scratch arena; the session arena must not grow.
    const s = try Session.init(gpa, io, agent_dir, cwd, "mock", "bounded arena");
    defer s.deinit();
    try s.save();
    const before = s.arena.queryCapacity();
    for (0..16) |_| try s.save();
    try std.testing.expectEqual(before, s.arena.queryCapacity());

    const loaded = try Session.load(gpa, io, agent_dir, s.id);
    defer loaded.deinit();
    try std.testing.expect(loaded.arena.queryCapacity() <= 64 * 1024);
}

test "rewind planning is allocation-failure safe" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const ws = try tmp.dir.realPathFileAlloc(io, ".", a);
    const file = try util.join(a, &.{ ws, "a.txt" });
    try util.writeFile(io, file, "new");
    const raw = try a.print(
        "{{\"version\":1,\"id\":\"af\",\"title\":\"t\",\"cwd\":{f},\"model\":\"m\",\"created_ns\":1,\"updated_ns\":2,\"messages\":[{{\"id\":\"m1\",\"role\":\"user\",\"content\":[{{\"type\":\"text\",\"text\":\"hi\"}}]}}],\"changes\":[{{\"id\":\"c1\",\"msg_id\":\"m1\",\"path\":{f},\"has_before\":true,\"before\":\"b2xk\",\"after\":\"bmV3\",\"msg_index\":1}}]}}",
        .{ std.json.fmt(ws, .{}), std.json.fmt(file, .{}) },
    );
    const agent_dir = try util.join(a, &.{ ws, "agent" });
    const Case = struct {
        fn run(alloc: Allocator, io_arg: Io, agent_dir_arg: []const u8, raw_arg: []const u8) !void {
            const s = try Session.parseStored(alloc, io_arg, agent_dir_arg, "af", raw_arg);
            defer s.deinit();
            var out_arena: std.heap.ArenaAllocator = .init(alloc);
            defer out_arena.deinit();
            const res = try s.planRewind(out_arena.allocator(), 0);
            // Planning is read-only: history must stay untouched on every path.
            try std.testing.expectEqual(@as(usize, 2), s.messages.items.len);
            _ = res;
        }
    };
    try std.testing.checkAllAllocationFailures(gpa, Case.run, .{ io, agent_dir, raw });
}

test "rewind journal save and recovery tolerate allocation failure without leaks" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const ws = try tmp.dir.realPathFileAlloc(io, ".", a);
    const agent_dir = try util.join(a, &.{ ws, "agent" });
    const file = try util.join(a, &.{ ws, "journal.txt" });
    const fresh_raw = try a.print(
        "{{\"version\":1,\"id\":\"af\",\"title\":\"t\",\"cwd\":{f},\"model\":\"m\",\"created_ns\":1,\"updated_ns\":2,\"messages\":[{{\"id\":\"m1\",\"role\":\"user\",\"content\":[{{\"type\":\"text\",\"text\":\"hi\"}}]}}],\"changes\":[{{\"id\":\"c1\",\"msg_id\":\"m1\",\"path\":{f},\"has_before\":true,\"before\":\"b2xk\",\"after\":\"bmV3\",\"msg_index\":1}}]}}",
        .{ std.json.fmt(ws, .{}), std.json.fmt(file, .{}) },
    );
    const pending_raw = try a.print(
        "{{\"version\":1,\"id\":\"af\",\"title\":\"t\",\"cwd\":{f},\"model\":\"m\",\"created_ns\":1,\"updated_ns\":2,\"messages\":[{{\"id\":\"m1\",\"role\":\"user\",\"content\":[{{\"type\":\"text\",\"text\":\"hi\"}}]}}],\"changes\":[{{\"id\":\"c1\",\"msg_id\":\"m1\",\"path\":{f},\"has_before\":true,\"before\":\"b2xk\",\"after\":\"bmV3\",\"msg_index\":1}}],\"pending_rewind\":{{\"target_len\":0,\"ops\":[{{\"path\":{f},\"expected\":\"bmV3\",\"has_target\":true,\"target\":\"b2xk\",\"applied\":false}}]}}}}",
        .{ std.json.fmt(ws, .{}), std.json.fmt(file, .{}), std.json.fmt(file, .{}) },
    );
    const Case = struct {
        fn run(alloc: Allocator, io_arg: Io, agent_dir_arg: []const u8, raw_arg: []const u8) void {
            const s = Session.parseStored(alloc, io_arg, agent_dir_arg, "af", raw_arg) catch return;
            defer s.deinit();
            var out_arena: std.heap.ArenaAllocator = .init(alloc);
            defer out_arena.deinit();
            const res = s.rewind(out_arena.allocator(), 0);
            // On OOM the rewind reports a structured failure instead of crashing.
            if (!res.ok) {
                _ = res.failures.len;
            }
        }
    };
    const raws = [_][]const u8{ fresh_raw, pending_raw };
    for (raws) |raw| {
        try util.writeFile(io, file, "new");
        var unlimited = std.testing.FailingAllocator.init(gpa, .{ .resize_fail_index = 0 });
        Case.run(unlimited.allocator(), io, agent_dir, raw);
        try std.testing.expectEqual(unlimited.allocated_bytes, unlimited.freed_bytes);
        const needed = unlimited.alloc_index;
        for (0..needed) |fail_index| {
            try util.writeFile(io, file, "new");
            var failing = std.testing.FailingAllocator.init(gpa, .{ .fail_index = fail_index, .resize_fail_index = 0 });
            Case.run(failing.allocator(), io, agent_dir, raw);
            try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
        }
    }
}

test "syncMessages swaps the messages arena and keeps memory bounded per turn" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const cwd = try tmp.dir.realPathFileAlloc(io, ".", a);
    const agent_dir = try util.join(a, &.{ cwd, "agent" });

    const s = try Session.init(gpa, io, agent_dir, cwd, "mock", "bounded messages");
    defer s.deinit();
    s.addChangeWithId(.{ .path = try util.join(a, &.{ cwd, "a.txt" }), .before = "old", .after = "new" }, 2, "", "c1");

    var big: [1024]u8 = undefined;
    @memset(&big, 'h');
    const source = try a.alloc(json.Value, 2);
    for (source, 0..) |*msg, idx| {
        const blocks = try a.alloc(json.Value, 1);
        blocks[0] = try json.object(a, .{ .type = "text", .text = try a.dupe(u8, big[0..]) });
        msg.* = try json.object(a, .{
            .id = if (idx == 0) "m1" else "m2",
            .role = if (idx == 0) "user" else "assistant",
            .content = blocks,
        });
    }

    s.syncMessages(source);
    const first_capacity = s.messages_arena.queryCapacity();
    try std.testing.expect(first_capacity > 0 and first_capacity <= 64 * 1024);
    try std.testing.expectEqualStrings("m2", s.changes.items[0].msg_id);
    try std.testing.expectEqual(@as(usize, 2), s.messages.items.len);

    for (0..200) |_| s.syncMessages(source);
    try std.testing.expectEqual(first_capacity, s.messages_arena.queryCapacity());
    try std.testing.expect(s.arena.queryCapacity() <= 32 * 1024);
    try std.testing.expectEqualStrings("m2", s.changes.items[0].msg_id);
    try std.testing.expectEqualStrings("m1", json.str(s.messages.items[0], "id"));
    const content = json.arr(s.messages.items[1], "content");
    try std.testing.expectEqual(@as(usize, 1), content.len);
    try std.testing.expectEqualStrings(big[0..], json.str(content[0], "text"));
}

test "property session: syncMessages keeps memory bounded for random histories" {
    const prop = @import("../support/proptest.zig");
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var base_arena: std.heap.ArenaAllocator = .init(gpa);
    defer base_arena.deinit();
    const ba = base_arena.allocator();
    const cwd = try tmp.dir.realPathFileAlloc(io, ".", ba);
    const agent_dir = try util.join(ba, &.{ cwd, "agent" });
    const s = try Session.init(gpa, io, agent_dir, cwd, "mock", "property messages");
    defer s.deinit();

    var rng = prop.Rng.init(2026);
    for (0..48) |_| {
        var case_arena: std.heap.ArenaAllocator = .init(gpa);
        defer case_arena.deinit();
        const ca = case_arena.allocator();
        const n = 1 + rng.below(8);
        const source = try ca.alloc(json.Value, n);
        var payload_bytes: usize = 0;
        for (source, 0..) |*msg, idx| {
            const text_len = rng.below(1500);
            const text = try ca.alloc(u8, text_len);
            rng.fill(text, "abcdefghijklmnopqrstuvwxyz ");
            payload_bytes += text_len;
            const blocks = try ca.alloc(json.Value, 1);
            blocks[0] = try json.object(ca, .{ .type = "text", .text = text });
            msg.* = try json.object(ca, .{
                .id = try ca.print("m{d}", .{idx + 1}),
                .role = if (idx % 2 == 0) "user" else "assistant",
                .content = blocks,
            });
        }
        s.syncMessages(source);
        try std.testing.expectEqual(n, s.messages.items.len);
        try std.testing.expect(s.messages_arena.queryCapacity() <= payload_bytes * 3 + 32 * 1024);
        try std.testing.expectEqualStrings("m1", json.str(s.messages.items[0], "id"));
        for (0..16) |_| s.syncMessages(source);
        const cap = s.messages_arena.queryCapacity();
        try std.testing.expect(cap <= payload_bytes * 3 + 32 * 1024);
        try std.testing.expectEqual(n, s.messages.items.len);
    }
}

test "session schema round-trip, legacy defaults, and fork isolation" {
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
    const sdir = try util.join(a, &.{ agent_dir, "sessions" });
    try Io.Dir.cwd().createDirPath(io, sdir);

    // Legacy v1 file (no provider/settings/title_source/preview/parent fields).
    const legacy_path = try util.join(a, &.{ sdir, "legacy_defaults.json" });
    const legacy_raw =
        "{\"version\":1,\"id\":\"legacy_defaults\",\"title\":\"old\",\"cwd\":\"/tmp\",\"model\":\"m\",\"created_ns\":1,\"updated_ns\":1," ++
        "\"messages\":[{\"id\":\"m1\",\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"hi\"}]}," ++
        "{\"id\":\"m2\",\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"ok\"}]}],\"changes\":[]}";
    try util.writeFile(io, legacy_path, legacy_raw);
    const legacy = try Session.load(gpa, io, agent_dir, "legacy_defaults");
    defer legacy.deinit();
    try std.testing.expect(!legacy.read_only);
    try std.testing.expectEqualStrings("", legacy.provider);
    try std.testing.expectEqualStrings("", legacy.settings.effort);
    try std.testing.expectEqualStrings("", legacy.settings.mode);
    try std.testing.expectEqualStrings("", legacy.settings.goal);
    try std.testing.expectEqualStrings("auto", legacy.title_source);
    try std.testing.expectEqualStrings("", legacy.preview);
    try std.testing.expectEqualStrings("", legacy.parent_session_id);

    // Round-trip of all new fields and non-persistence of secrets/flags.
    const s = try Session.initWith(.{
        .gpa = gpa,
        .io = io,
        .agent_dir = agent_dir,
        .cwd = cwd,
        .provider = "deepseek",
        .model = "deepseek-chat",
        .settings = .{ .effort = "low", .mode = "yolo", .goal = "ship it" },
        .title = "Fix resume",
        .title_source = "user",
        .preview = "Fix resume preview",
        .parent_session_id = "parent_x",
    });
    defer s.deinit();
    try s.save();
    const file = try s.path(a);
    const saved_text = util.readFile(a, io, file, 1 << 20).?;
    try std.testing.expect(std.mem.find(u8, saved_text, "api_key") == null);
    try std.testing.expect(std.mem.find(u8, saved_text, "no_mcp") == null);
    try std.testing.expect(std.mem.find(u8, saved_text, "codemode") == null);
    try std.testing.expect(std.mem.find(u8, saved_text, "read_only") == null);
    const loaded = try Session.load(gpa, io, agent_dir, s.id);
    defer loaded.deinit();
    try std.testing.expectEqualStrings("deepseek", loaded.provider);
    try std.testing.expectEqualStrings("deepseek-chat", loaded.model);
    try std.testing.expectEqualStrings("low", loaded.settings.effort);
    try std.testing.expectEqualStrings("yolo", loaded.settings.mode);
    try std.testing.expectEqualStrings("ship it", loaded.settings.goal);
    try std.testing.expectEqualStrings("user", loaded.title_source);
    try std.testing.expectEqualStrings("Fix resume preview", loaded.preview);
    try std.testing.expectEqualStrings("parent_x", loaded.parent_session_id);

    const child = try loaded.fork();
    defer child.deinit();
    try std.testing.expect(!std.mem.eql(u8, child.id, loaded.id));
    try std.testing.expectEqualStrings("deepseek", child.provider);
    try std.testing.expectEqualStrings("deepseek-chat", child.model);
    try std.testing.expectEqualStrings("low", child.settings.effort);
    try std.testing.expectEqualStrings("yolo", child.settings.mode);
    try std.testing.expectEqualStrings("ship it", child.settings.goal);
    try std.testing.expectEqualStrings("", child.parent_session_id);
    try std.testing.expectEqualStrings("auto", child.title_source);
    // Fork settings are independent on disk.
    try child.updateAndSave(.{ .effort = "high", .mode = "auto" });
    const reloaded_parent = try Session.load(gpa, io, agent_dir, loaded.id);
    defer reloaded_parent.deinit();
    try std.testing.expectEqualStrings("low", reloaded_parent.settings.effort);
    try std.testing.expectEqualStrings("yolo", reloaded_parent.settings.mode);
    const reloaded_child = try Session.load(gpa, io, agent_dir, child.id);
    defer reloaded_child.deinit();
    try std.testing.expectEqualStrings("high", reloaded_child.settings.effort);
    try std.testing.expectEqualStrings("auto", reloaded_child.settings.mode);
    try std.testing.expectEqualStrings("ship it", reloaded_child.settings.goal);
}

test "session updateAndSave rolls back in-memory state on persistence failure" {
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
    const s = try Session.initWith(.{
        .gpa = gpa,
        .io = io,
        .agent_dir = agent_dir,
        .cwd = cwd,
        .provider = "deepseek",
        .model = "deepseek-flash",
        .settings = .{ .effort = "low", .mode = "auto", .goal = "g1" },
        .title = "rollback",
    });
    defer s.deinit();
    try s.save();
    const old_updated = s.updated_ns;

    // Read-only sessions reject patches without mutating fields.
    s.read_only = true;
    try std.testing.expectError(error.ReadOnlySession, s.updateAndSave(.{ .mode = "yolo", .effort = "high" }));
    try std.testing.expectEqualStrings("auto", s.settings.mode);
    try std.testing.expectEqualStrings("low", s.settings.effort);
    try std.testing.expectEqualStrings("deepseek", s.provider);
    s.read_only = false;

    // Persistence failure (sessions path is a regular file) rolls back fields.
    const broken = try util.join(a, &.{ cwd, "broken_agent" });
    try Io.Dir.cwd().createDirPath(io, broken);
    try util.writeFile(io, try util.join(a, &.{ broken, "sessions" }), "not a directory");
    s.agent_dir = broken;
    var rolled_back = false;
    if (s.updateAndSave(.{
        .provider = "anthropic",
        .model = "claude-sonnet-5-5",
        .effort = "high",
        .mode = "yolo",
        .goal = "g2",
        .title = "new title",
        .title_source = "user",
    })) |_| {} else |_| {
        rolled_back = true;
    }
    try std.testing.expect(rolled_back);
    try std.testing.expectEqualStrings("deepseek", s.provider);
    try std.testing.expectEqualStrings("deepseek-flash", s.model);
    try std.testing.expectEqualStrings("low", s.settings.effort);
    try std.testing.expectEqualStrings("auto", s.settings.mode);
    try std.testing.expectEqualStrings("g1", s.settings.goal);
    try std.testing.expectEqualStrings("rollback", s.title);
    try std.testing.expectEqualStrings("auto", s.title_source);
    try std.testing.expectEqual(old_updated, s.updated_ns);
}

test "transcript repair sanitizes incomplete, orphan, blank, and trailing messages" {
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
    const sdir = try util.join(a, &.{ agent_dir, "sessions" });
    try Io.Dir.cwd().createDirPath(io, sdir);
    const fpath = try util.join(a, &.{ cwd, "repair.txt" });

    var msgs = json.emptyArray(a);
    // m1: valid user
    try json.push(&msgs, try json.object(a, .{
        .id = "m1",
        .role = "user",
        .content = .{.{ .type = "text", .text = "hello" }},
    }));
    // m2: thinking-only assistant -> dropped
    try json.push(&msgs, try json.object(a, .{
        .id = "m2",
        .role = "assistant",
        .content = .{.{ .type = "thinking", .thinking = "only thoughts" }},
    }));
    // m3: orphan tool_result -> dropped
    try json.push(&msgs, try json.object(a, .{
        .id = "m3",
        .role = "user",
        .content = .{.{ .type = "tool_result", .tool_use_id = "orphan", .content = "stale", .is_error = false }},
    }));
    // m4: assistant with two tool_use blocks; call2 has no result
    var m4_blocks = json.emptyArray(a);
    try json.push(&m4_blocks, try json.object(a, .{ .type = "thinking", .thinking = "plan" }));
    try json.push(&m4_blocks, try json.object(a, .{ .type = "tool_use", .id = "call1", .name = "read", .input = json.emptyObject() }));
    try json.push(&m4_blocks, try json.object(a, .{ .type = "tool_use", .id = "call2", .name = "write", .input = json.emptyObject() }));
    try json.push(&msgs, try json.object(a, .{ .id = "m4", .role = "assistant", .content = m4_blocks }));
    // m5: user result for call1 plus text; call2 result synthesized
    var m5_blocks = json.emptyArray(a);
    try json.push(&m5_blocks, try json.object(a, .{ .type = "tool_result", .tool_use_id = "call1", .content = "ok", .is_error = false }));
    try json.push(&m5_blocks, try json.object(a, .{ .type = "text", .text = "continue" }));
    try json.push(&msgs, try json.object(a, .{ .id = "m5", .role = "user", .content = m5_blocks }));
    // m6: trailing user prompt without assistant response
    try json.push(&msgs, try json.object(a, .{
        .id = "m6",
        .role = "user",
        .content = .{.{ .type = "text", .text = "tail" }},
    }));

    try util.writeFile(io, fpath, "new");
    const raw = try a.print(
        "{{\"version\":1,\"id\":\"repair_me\",\"title\":\"t\",\"cwd\":{f},\"model\":\"m\",\"created_ns\":1,\"updated_ns\":1,\"messages\":{s},\"changes\":[{{\"id\":\"c1\",\"msg_id\":\"m4\",\"path\":{f},\"has_before\":true,\"before\":\"b2xk\",\"after\":\"bmV3\",\"msg_index\":4}}]}}",
        .{ std.json.fmt(cwd, .{}), try json.stringify(a, msgs), std.json.fmt(fpath, .{}) },
    );
    try util.writeFile(io, try util.join(a, &.{ sdir, "repair_me.json" }), raw);

    const loaded = try Session.load(gpa, io, agent_dir, "repair_me");
    defer loaded.deinit();
    try std.testing.expectEqual(@as(usize, 5), loaded.messages.items.len);
    try std.testing.expectEqualStrings("m1", json.str(loaded.messages.items[0], "id"));
    try std.testing.expectEqualStrings("m4", json.str(loaded.messages.items[1], "id"));
    try std.testing.expectEqualStrings("m5", json.str(loaded.messages.items[2], "id"));
    // m5 content: synthetic call2 error result first, then existing call1 result + text.
    const m5_content = json.arr(loaded.messages.items[2], "content");
    try std.testing.expectEqual(@as(usize, 3), m5_content.len);
    try std.testing.expectEqualStrings("tool_result", json.str(m5_content[0], "type"));
    try std.testing.expectEqualStrings("call2", json.str(m5_content[0], "tool_use_id"));
    try std.testing.expect(json.boolean(m5_content[0], "is_error"));
    try std.testing.expectEqualStrings("call1", json.str(m5_content[1], "tool_use_id"));
    try std.testing.expectEqualStrings("continue", json.str(m5_content[2], "text"));
    // Trailing user is marked interrupted and receives a clear continuation message.
    try std.testing.expectEqualStrings("m6", json.str(loaded.messages.items[3], "id"));
    try std.testing.expect(json.boolean(loaded.messages.items[3], "interrupted"));
    try std.testing.expectEqualStrings("m7", json.str(loaded.messages.items[4], "id"));
    try std.testing.expectEqualStrings("assistant", json.str(loaded.messages.items[4], "role"));
    try std.testing.expect(json.boolean(loaded.messages.items[4], "interrupted"));
    try std.testing.expect(verifyToolCallPairing(loaded.messages.items));
    try std.testing.expectEqualStrings("m4", loaded.changes.items[0].msg_id);

    // Rewind preflight still maps the change to the preserved m4 ID.
    const preflight = try loaded.planRewind(a, 0);
    try std.testing.expect(preflight.ok);
    const res = loaded.rewind(a, 0);
    try std.testing.expect(res.ok);
    try std.testing.expectEqual(@as(usize, 5), res.removed_messages);
    try std.testing.expectEqualStrings("old", util.readFile(a, io, fpath, 1024).?);

    // Read-only degraded sessions repair in memory without rewriting the file.
    const ro_raw = try a.print(
        "{{\"version\":9,\"id\":\"ro_repair\",\"title\":\"t\",\"cwd\":{f},\"model\":\"m\",\"created_ns\":1,\"updated_ns\":1,\"messages\":{s},\"changes\":[]}}",
        .{ std.json.fmt(cwd, .{}), try json.stringify(a, msgs) },
    );
    const ro_path = try util.join(a, &.{ sdir, "ro_repair.json" });
    try util.writeFile(io, ro_path, ro_raw);
    const ro = try Session.load(gpa, io, agent_dir, "ro_repair");
    defer ro.deinit();
    try std.testing.expect(ro.read_only);
    try std.testing.expectEqual(@as(usize, 5), ro.messages.items.len);
    try std.testing.expectEqualStrings(ro_raw, util.readFile(a, io, ro_path, 1 << 20).?);
}
