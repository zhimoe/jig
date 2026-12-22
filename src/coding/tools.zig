//! Built-in coding tools: read, write, edit, bash, grep, glob.
//! Tool implementations are pure functions over (Env, JSON input) returning
//! Output; they never own conversation state.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const json = @import("../support/json.zig");
const util = @import("../support/util.zig");
const platform = @import("../support/platform.zig");
const search = @import("search.zig");
const Cancel = @import("../support/cancel.zig").Cancel;
const sandbox = @import("sandbox.zig");

pub const Change = struct {
    path: []const u8,
    before: ?[]const u8,
    after: []const u8,
};

pub const Output = struct {
    content: []const u8,
    is_error: bool = false,
    change: ?Change = null,

    pub fn err(a: Allocator, comptime fmt: []const u8, args: anytype) Output {
        return .{ .content = a.print(fmt, args) catch "error", .is_error = true };
    }
    pub fn ok(a: Allocator, comptime fmt: []const u8, args: anytype) Output {
        return .{ .content = a.print(fmt, args) catch "" };
    }
};

pub const max_output: usize = 16_000;
pub const read_default_limit: usize = 500;
const max_read_file: usize = 64 << 20;

const Sha256 = std.crypto.hash.sha2.Sha256;

pub const FileStamp = struct {
    size: u64,
    sha256: [32]u8,
    mtime_ns: i96 = 0,
    has_hash: bool = true,
    is_partial: bool = false,
};

pub const FileStateCache = struct {
    gpa: Allocator,
    arena: std.heap.ArenaAllocator,
    mutex: Io.Mutex = .init,
    entries: std.StringHashMapUnmanaged(FileStamp) = .empty,

    pub fn init(gpa: Allocator) FileStateCache {
        return .{ .gpa = gpa, .arena = .init(gpa) };
    }

    pub fn deinit(self: *FileStateCache) void {
        self.arena.deinit();
    }

    pub fn clear(self: *FileStateCache, io: Io) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.entries = .empty;
        _ = self.arena.reset(.free_all);
    }

    pub fn record(self: *FileStateCache, io: Io, abs_path: []const u8, data: []const u8, mtime_ns: i96, is_partial: bool) void {
        var digest: [32]u8 = undefined;
        Sha256.hash(data, &digest, .{});
        self.putStamp(io, abs_path, .{
            .size = data.len,
            .sha256 = digest,
            .mtime_ns = mtime_ns,
            .has_hash = true,
            .is_partial = is_partial,
        });
    }

    pub fn recordMeta(self: *FileStateCache, io: Io, abs_path: []const u8, size: u64, mtime_ns: i96, is_partial: bool) void {
        self.putStamp(io, abs_path, .{
            .size = size,
            .sha256 = @splat(0),
            .mtime_ns = mtime_ns,
            .has_hash = false,
            .is_partial = is_partial,
        });
    }

    fn putStamp(self: *FileStateCache, io: Io, abs_path: []const u8, stamp: FileStamp) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const aa = self.arena.allocator();
        if (self.entries.getPtr(abs_path)) |existing| {
            existing.* = stamp;
            return;
        }
        const key = aa.dupe(u8, abs_path) catch return;
        self.entries.put(aa, key, stamp) catch {};
    }

    pub fn get(self: *FileStateCache, io: Io, abs_path: []const u8) ?FileStamp {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.entries.get(abs_path);
    }

    pub fn matchesBytes(stamp: FileStamp, data: []const u8, mtime_ns: i96) bool {
        if (stamp.size != data.len) return false;
        if (stamp.has_hash) {
            var digest: [32]u8 = undefined;
            Sha256.hash(data, &digest, .{});
            return std.mem.eql(u8, &stamp.sha256, &digest);
        }
        return stamp.mtime_ns == mtime_ns;
    }
};

/// Atomically writes `data` to `abs` via a sibling temporary file + rename,
/// preserving existing file permissions on POSIX and cleaning up on failure.
pub fn writeFileAtomic(a: Allocator, io: Io, abs: []const u8, data: []const u8, preserve_perms: ?Io.File.Permissions) !void {
    const dir = util.dirname(abs);
    if (dir.len > 0) try Io.Dir.cwd().createDirPath(io, dir);
    var rnd: [6]u8 = undefined;
    io.random(&rnd);
    const base = util.basename(abs);
    const tmp_name = try a.print(".jig-tmp-{s}-{x}", .{ util.cutUtf8(base, 64), rnd });
    const tmp_path = if (dir.len > 0 and !std.mem.eql(u8, dir, "."))
        try util.join(a, &.{ dir, tmp_name })
    else
        tmp_name;
    var f = try Io.Dir.cwd().createFile(io, tmp_path, .{ .truncate = true });
    var closed = false;
    errdefer {
        if (!closed) f.close(io);
        Io.Dir.cwd().deleteFile(io, tmp_path) catch {};
    }
    try f.writeStreamingAll(io, data);
    if (builtin.target.os.tag != .windows) {
        if (preserve_perms) |perms| f.setPermissions(io, perms) catch {};
    }
    f.close(io);
    closed = true;
    Io.Dir.cwd().rename(tmp_path, Io.Dir.cwd(), abs, io) catch |e| {
        if (builtin.target.os.tag == .windows) {
            Io.Dir.cwd().deleteFile(io, abs) catch {};
            try Io.Dir.cwd().rename(tmp_path, Io.Dir.cwd(), abs, io);
        } else return e;
    };
}

pub const Env = struct {
    io: Io,
    env: *const std.process.Environ.Map,
    /// Environment given to shell children (already includes AI_AGENT=jig).
    child_env: *const std.process.Environ.Map,
    cwd: []const u8,
    cancel: *const Cancel,
    session_id: []const u8 = "",
    sandbox: sandbox.Mode = .off,
    sandbox_net: sandbox.Net = .auto,
    self_exe: []const u8 = "",
    /// Optional per-session file-state tracker enforcing read-before-edit/overwrite and staleness checks.
    file_state: ?*FileStateCache = null,
    /// When true, `bash` leaves >16KB truncation to `Agent` so full redacted output can spill to `$TMPDIR`.
    defer_truncate: bool = false,
};

pub const schema =
    \\[
    \\{"name":"read","description":"Read a text file (1-based numbered lines), or list a directory. Read a file before editing or overwriting it. Do not re-read a file immediately after edit/write to verify — edit/write errors on failure and updates tracked file state. Use offset/limit for large files; output is capped near 16 KB. Files with invalid UTF-8 are shown with \\xNN escapes and a note giving byte length and validity.","input_schema":{"type":"object","properties":{"path":{"type":"string"},"select":{"type":"string","description":"JSON field, index, slice, or projection such as items[0:5].title or data.name instead of line ranges"},"offset":{"type":"integer","description":"1-based first line (default 1)"},"limit":{"type":"integer","description":"max lines (default 500)"}},"required":["path"]}},
    \\{"name":"write","description":"Create a new file or atomically overwrite an existing file (read existing files first before overwriting) with the exact given content. Parent directories are created. Do not re-read a file immediately after edit/write to verify — edit/write errors on failure and updates tracked file state.","input_schema":{"type":"object","properties":{"path":{"type":"string"},"content":{"type":"string"}},"required":["path","content"]}},
    \\{"name":"edit","description":"Atomically replace exact string(s) in an existing file. Pass old_string and new_string (or edits array of {old_string, new_string, replace_all?} applied atomically in sequence). old_string must match exactly once unless replace_all is true. All bytes outside replacements are preserved, including CRLF line endings and Unicode. Read the file first; include enough surrounding context to make old_string unique. Do not re-read a file immediately after edit/write to verify — edit/write errors on failure and updates tracked file state.","input_schema":{"type":"object","properties":{"path":{"type":"string"},"old_string":{"type":"string"},"new_string":{"type":"string"},"replace_all":{"type":"boolean"},"edits":{"type":"array","description":"Optional sequential batch of edits applied atomically in one file write","items":{"type":"object","properties":{"old_string":{"type":"string"},"new_string":{"type":"string"},"replace_all":{"type":"boolean"}},"required":["old_string","new_string"]}}},"required":["path"]}},
    \\{"name":"bash","description":"Run a shell command in the workspace (bash -c). Returns combined stdout/stderr and the exit code. Use it to run tests, builds, git, scripts and searches that need shell tools. Commands time out after timeout_ms (default 120000, max 600000). Use non-interactive flags; stdin is closed. Set run_in_background for servers/watchers: returns an id for bash_output and bash_kill.","input_schema":{"type":"object","properties":{"command":{"type":"string"},"timeout_ms":{"type":"integer","description":"milliseconds (default 120000, max 600000)"},"run_in_background":{"type":"boolean","description":"start a background job and return its id immediately"}},"required":["command"]}},
    \\{"name":"grep","description":"Search file contents recursively with a regular expression (or literal string). Returns path:line:text. Use glob (e.g. **/*.py) to filter files and path to narrow the directory.","input_schema":{"type":"object","properties":{"pattern":{"type":"string"},"path":{"type":"string","description":"file or directory (default .)"},"glob":{"type":"string","description":"optional path glob filter"},"ignore_case":{"type":"boolean"},"literal":{"type":"boolean"}},"required":["pattern"]}},
    \\{"name":"glob","description":"Find files matching a glob pattern (** crosses directories, * within a name, ? one char). Returns paths relative to path (default .), sorted.","input_schema":{"type":"object","properties":{"pattern":{"type":"string"},"path":{"type":"string","description":"search root (default .)"}},"required":["pattern"]}},
    \\{"name":"update_steps","description":"Shows the user a live checklist of the steps you are carrying out.\n\nWhen to use:\n- Call it once you have committed to an ordered list of 3 to 12 distinct steps for the current request, whatever their source: an approved plan, a list the user gave you, a skill's procedure, or steps you worked out yourself.\n- Skip it for requests that take 1-2 steps, pure questions, and open-ended exploration where you cannot name the steps yet (use update_focus for that). Never invent steps just to fill the list.\n\nHow to use:\n- Always send the full list. Each call replaces the previous one, so to re-plan, send the new list. Keep steps in the order you do them: when you split or add a step, put it where it happens, not at the end.\n- Mark the step you are working on \"in_progress\"; the rest are \"pending\", \"done\", \"skipped\" or \"failed\". When you work on several steps at once (for example, parallel subagents), mark each of them \"in_progress\".\n- Call it in parallel with the first tool call of a step, so it adds no extra turn: once at the start (first step in_progress), then each time you move on (mark the finished step done and the next one in_progress in the same call).\n- When the last step is finished, call it once more with every step done before writing your final reply.\n\nTitles:\n- Short and imperative (2-6 words), in plain words the user would use, e.g. \"Merge branch into main\".\n- No numbers, IDs or labels from your plan (\"0.1\", \"Step 2:\", \"P0\"), and no code identifiers unless the user named them.\n- Aim for 3 to 8 steps; group small tasks into one step rather than listing each.\n- Keep using update_focus for the finer-grained activity inside a step.","input_schema":{"type":"object","properties":{"steps":{"type":"array","maxItems":12,"description":"The full ordered list of steps (at most 12). Replaces any previous list.","items":{"type":"object","properties":{"title":{"type":"string","description":"Short imperative title of the step (2-6 words), e.g. 'Merge branch into main'."},"status":{"type":"string","enum":["pending","in_progress","done","skipped","failed"],"description":"Current status of the step."}},"required":["title","status"]}}},"required":["steps"]}},
    \\{"name":"update_focus","description":"Update the live activity phrase shown to the user with what you are currently doing. Use it as the finer-grained activity inside a step.","input_schema":{"type":"object","properties":{"focus":{"type":"string","description":"Concise present-participle phrase (3-8 words) describing the high-level task you are currently working on, e.g. 'Inspecting auth token refresh flow' or 'Running unit tests to verify fix'."}},"required":["focus"]}}
    \\]
;

fn listDir(a: Allocator, io: Io, p: []const u8, abs: []const u8) Output {
    var dir = Io.Dir.cwd().openDir(io, abs, .{ .iterate = true }) catch |x| return Output.err(a, "cannot list {s}: {s}", .{ p, @errorName(x) });
    defer dir.close(io);
    var names: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        const n = if (entry.kind == .directory)
            a.print("{s}/", .{entry.name}) catch continue
        else
            a.dupe(u8, entry.name) catch continue;
        names.append(a, n) catch break;
    }
    std.mem.sort([]const u8, names.items, {}, util.lessThan);
    var out: std.ArrayList(u8) = .empty;
    for (names.items) |n| {
        out.appendSlice(a, n) catch break;
        out.append(a, '\n') catch break;
    }
    if (out.items.len == 0) return .{ .content = "[empty directory]" };
    return .{ .content = out.items };
}

pub fn read(a: Allocator, e: Env, input: json.Value) Output {
    const p = json.str(input, "path");
    if (p.len == 0) return .{ .content = "path is required", .is_error = true };
    const abs = util.canonicalPath(a, e.io, e.env, e.cwd, p) catch return .{ .content = "out of memory", .is_error = true };
    const st = Io.Dir.cwd().statFile(e.io, abs, .{}) catch |x| return Output.err(a, "cannot read {s}: {s}", .{ p, @errorName(x) });
    if (st.kind == .directory) return listDir(a, e.io, p, abs);
    if (st.size > max_read_file) return Output.err(a, "{s} is too large ({d} bytes, limit {d})", .{ p, st.size, max_read_file });
    const data = Io.Dir.cwd().readFileAlloc(e.io, abs, a, .limited(max_read_file)) catch |x| return Output.err(a, "cannot read {s}: {s}", .{ p, @errorName(x) });

    const mtime_ns = st.mtime.toNanoseconds();

    // Binary sniff: NUL bytes in the head with invalid UTF-8 means binary.
    const valid_utf8 = std.unicode.utf8ValidateSlice(data);
    if (!valid_utf8 and std.mem.findScalar(u8, data[0..@min(data.len, 8192)], 0) != null) {
        if (e.file_state) |fc| fc.record(e.io, abs, data, mtime_ns, true);
        return Output.ok(a, "[binary file {s}: {d} bytes; not shown as text]", .{ p, data.len });
    }

    const sel = std.mem.trim(u8, json.str(input, "select"), " \t\r\n");
    if (sel.len != 0) {
        if (json.get(input, "offset") != null or json.get(input, "limit") != null) return .{ .content = "Use select without offset or limit", .is_error = true };
        const root = json.parse(a, data) catch return .{ .content = "Invalid JSON", .is_error = true };
        if (e.file_state) |fc| fc.record(e.io, abs, data, mtime_ns, true);
        const value = (selectJsonPath(a, root, sel) catch null) orelse {
            const structure = describeJsonStructure(a, root) catch "unknown";
            if (data.len <= 1024) {
                const compact = json.stringify(a, root) catch data;
                return Output.err(a, "JSON selector '{s}' did not match. Structure: {s}. Content: {s}", .{ sel, structure, compact });
            }
            return Output.err(a, "JSON selector '{s}' did not match. Structure: {s}", .{ sel, structure });
        };
        const encoded = json.stringify(a, value) catch return .{ .content = "Cannot encode selection", .is_error = true };
        if (encoded.len > max_output) return .{ .content = "Select a narrower slice or field", .is_error = true };
        return .{ .content = encoded };
    }

    const offset: usize = @intCast(@max(json.intOr(input, "offset", 1), 1));
    var limit = json.intOr(input, "limit", @intCast(read_default_limit));
    if (limit <= 0) limit = @intCast(read_default_limit);
    const limit_u: usize = @intCast(@min(limit, 100_000));

    const has_crlf = std.mem.find(u8, data, "\r\n") != null;
    const shown_data = if (valid_utf8) data else (util.escapeInvalidUtf8(a, data) catch data);
    var out: std.ArrayList(u8) = .empty;
    const budget: usize = max_output - 1600;
    if (!valid_utf8) {
        // Find first invalid byte for a useful diagnostic.
        var first_bad: usize = 0;
        var k: usize = 0;
        while (k < data.len) {
            const n = std.unicode.utf8ByteSequenceLength(data[k]) catch {
                first_bad = k;
                break;
            };
            if (k + n > data.len or (util.decodeUtf8(data[k..][0..n]) catch null) == null) {
                first_bad = k;
                break;
            }
            k += n;
        }
        out.print(a, "[file: {d} bytes, valid UTF-8: no, invalid byte at offset {d}; invalid bytes shown as \\xNN]\n", .{ data.len, first_bad }) catch {};
    }
    var line_no: usize = 0;
    var shown: usize = 0;
    var total: usize = 0;
    var truncated = false;
    var it = std.mem.splitScalar(u8, shown_data, '\n');
    // If the file ends with '\n', the final empty piece is not a line.
    var count_lines: usize = 0;
    for (shown_data) |c| {
        if (c == '\n') count_lines += 1;
    }
    if (shown_data.len > 0 and shown_data[shown_data.len - 1] != '\n') count_lines += 1;
    total = count_lines;
    while (it.next()) |raw_piece| {
        line_no += 1;
        if (line_no > total) break;
        if (line_no < offset) continue;
        if (shown >= limit_u) {
            truncated = true;
            break;
        }
        // Strip a trailing CR for display only; raw bytes in the file are untouched.
        const piece = std.mem.trimEnd(u8, raw_piece, "\r");
        const line = if (piece.len > 2000) util.cutUtf8(piece, 2000) else piece;
        if (shown > 0 and out.items.len + line.len + 32 > budget) {
            truncated = true;
            break;
        }
        out.print(a, "{d: >6}\t{s}{s}\n", .{ line_no, line, if (piece.len > 2000) "… [line truncated]" else "" }) catch {};
        shown += 1;
    }
    if (e.file_state) |fc| fc.record(e.io, abs, data, mtime_ns, truncated or offset > 1);
    if (total == 0) return .{ .content = "[empty file]" };
    if (truncated) {
        out.print(a, "[showing lines {d}-{d} of {d}; continue with offset={d}{s}]\n", .{ offset, offset + shown -| 1, total, offset + shown, if (has_crlf) "; file uses CRLF line endings" else "" }) catch {};
        if (valid_utf8 and data.len <= (16 << 20) and std.ascii.endsWithIgnoreCase(p, ".json")) {
            if (json.parse(a, data)) |root| {
                if (describeJsonStructure(a, root)) |structure| {
                    out.print(a, "[JSON structure: {s}; use read with select (e.g. \"items[0:5].[id,title]\") or offset/limit]\n", .{structure}) catch {};
                } else |_| {}
            } else |_| {}
        }
    } else if (!valid_utf8) {
        out.print(a, "[end of file: {d} bytes, invalid UTF-8]\n", .{data.len}) catch {};
    }
    return .{ .content = out.items };
}

pub fn write(a: Allocator, e: Env, input: json.Value) Output {
    const p = json.str(input, "path");
    if (p.len == 0) return .{ .content = "path is required", .is_error = true };
    const content_val = json.get(input, "content") orelse return .{ .content = "content (string) is required", .is_error = true };
    const s = json.asStr(content_val) orelse return .{ .content = "content (string) is required", .is_error = true };
    const abs = util.canonicalPath(a, e.io, e.env, e.cwd, p) catch return .{ .content = "out of memory", .is_error = true };
    const max_snapshot: u64 = 8 << 20;
    var existed = false;
    var existing_perms: ?Io.File.Permissions = null;
    var existing_size: u64 = 0;
    var existing_mtime: i96 = 0;
    const before: ?[]const u8 = if (Io.Dir.cwd().statFile(e.io, abs, .{})) |st| blk: {
        existed = true;
        if (st.kind == .directory) return Output.err(a, "{s} is a directory", .{p});
        existing_perms = st.permissions;
        existing_size = st.size;
        existing_mtime = st.mtime.toNanoseconds();
        const need_hash_check = if (e.file_state) |fc| (if (fc.get(e.io, abs)) |prev| prev.has_hash else false) else false;
        if (st.size <= max_read_file and (need_hash_check or (s.len <= max_snapshot and st.size <= max_snapshot))) {
            break :blk Io.Dir.cwd().readFileAlloc(e.io, abs, a, .limited(max_read_file)) catch null;
        }
        break :blk null;
    } else |x| switch (x) {
        error.FileNotFound => null,
        else => return Output.err(a, "cannot write {s}: {s}", .{ p, @errorName(x) }),
    };

    if (existed) {
        if (e.file_state) |fc| {
            const prev = fc.get(e.io, abs) orelse {
                return Output.err(a, "{s} already exists and has not been read in this session. Read the file before overwriting it.", .{p});
            };
            const fresh = if (before) |disk_bytes|
                FileStateCache.matchesBytes(prev, disk_bytes, existing_mtime)
            else
                (prev.size == existing_size and prev.mtime_ns == existing_mtime);
            if (!fresh) {
                return Output.err(a, "{s} was modified externally since it was last read. Read the file again before overwriting it.", .{p});
            }
        }
    }

    writeFileAtomic(a, e.io, abs, s, existing_perms) catch |x| return Output.err(a, "cannot write {s}: {s}", .{ p, @errorName(x) });
    if (e.file_state) |fc| {
        const post_mtime: i96 = if (Io.Dir.cwd().statFile(e.io, abs, .{})) |pst| pst.mtime.toNanoseconds() else |_| 0;
        fc.record(e.io, abs, s, post_mtime, false);
    }
    var out = Output.ok(a, "{s} {s} ({d} bytes, {d} lines)", .{ if (existed) "Overwrote" else "Created", p, s.len, if (s.len == 0) 0 else std.mem.countScalar(u8, s, '\n') + @intFromBool(s[s.len - 1] != '\n') });
    if (s.len <= max_snapshot and (!existed or (before != null and before.?.len <= max_snapshot))) {
        out.change = .{ .path = abs, .before = before, .after = s };
    }
    return out;
}

pub const Edited = struct {
    text: []const u8,
    count: usize,
    line: usize,
};

pub const EditError = error{ OutOfMemory, Empty, Identical, NotFound, Ambiguous };

pub fn applyEdit(a: Allocator, text: []const u8, old: []const u8, new: []const u8, all: bool, n_out: *usize) EditError!Edited {
    if (old.len == 0) return error.Empty;
    if (std.mem.eql(u8, old, new)) return error.Identical;
    var needle = old;
    var repl = new;
    var first = std.mem.find(u8, text, needle);
    // CRLF-aware fallback: model read displays lines without CR, so a
    // multi-line old_string with LF only still matches a CRLF file.
    if (first == null and std.mem.find(u8, text, "\r\n") != null and std.mem.findScalar(u8, old, '\r') == null and std.mem.findScalar(u8, old, '\n') != null) {
        needle = try util.replaceAll(a, old, "\n", "\r\n");
        repl = try util.replaceAll(a, new, "\n", "\r\n");
        first = std.mem.find(u8, text, needle);
    }
    if (first == null and std.mem.find(u8, text, "\r\n") == null and std.mem.find(u8, old, "\r\n") != null) {
        needle = try util.replaceAll(a, old, "\r\n", "\n");
        repl = try util.replaceAll(a, new, "\r\n", "\n");
        first = std.mem.find(u8, text, needle);
    }
    const pos = first orelse {
        n_out.* = 0;
        return error.NotFound;
    };
    if (!all) {
        if (std.mem.findPos(u8, text, pos + needle.len, needle) != null) {
            n_out.* = 1 + std.mem.count(u8, text[pos + needle.len ..], needle);
            return error.Ambiguous;
        }
        n_out.* = 1;
        const out = try std.mem.concat(a, u8, &.{ text[0..pos], repl, text[pos + needle.len ..] });
        return .{ .text = out, .count = 1, .line = std.mem.countScalar(u8, text[0..pos], '\n') + 1 };
    }
    const n = 1 + std.mem.count(u8, text[pos + needle.len ..], needle);
    n_out.* = n;
    const out = try std.mem.replaceOwned(u8, a, text, needle, repl);
    return .{ .text = out, .count = n, .line = std.mem.countScalar(u8, text[0..pos], '\n') + 1 };
}

pub fn edit(a: Allocator, e: Env, input: json.Value) Output {
    const p = json.str(input, "path");
    if (p.len == 0) return .{ .content = "path is required", .is_error = true };
    const edits_val = json.get(input, "edits");
    const has_top_old = json.get(input, "old_string") != null;
    const has_top_new = json.get(input, "new_string") != null;
    if (edits_val != null and (has_top_old or has_top_new)) {
        return .{ .content = "provide either old_string/new_string or edits array, not both", .is_error = true };
    }
    if (edits_val == null and (!has_top_old or !has_top_new)) {
        return .{ .content = "old_string and new_string (or edits array) are required", .is_error = true };
    }
    const abs = util.canonicalPath(a, e.io, e.env, e.cwd, p) catch return .{ .content = "out of memory", .is_error = true };
    const st = Io.Dir.cwd().statFile(e.io, abs, .{}) catch |x| return Output.err(a, "cannot read {s}: {s}", .{ p, @errorName(x) });
    if (st.kind == .directory) return Output.err(a, "{s} is a directory", .{p});
    const text = Io.Dir.cwd().readFileAlloc(e.io, abs, a, .limited(256 << 20)) catch |x| return Output.err(a, "cannot read {s}: {s}", .{ p, @errorName(x) });

    if (e.file_state) |fc| {
        const prev = fc.get(e.io, abs) orelse {
            return Output.err(a, "{s} has not been read in this session. Read the file before editing it.", .{p});
        };
        if (!FileStateCache.matchesBytes(prev, text, st.mtime.toNanoseconds())) {
            return Output.err(a, "{s} was modified externally since it was last read. Read the file again before editing so changes are not lost.", .{p});
        }
    }

    if (edits_val) |ev| {
        if (ev != .array or ev.array.items.len == 0) {
            return .{ .content = "edits must be a non-empty array of {old_string, new_string, replace_all?} objects", .is_error = true };
        }
        var cur: []const u8 = text;
        var total_replacements: usize = 0;
        var first_line: usize = 0;
        for (ev.array.items, 0..) |item, idx| {
            if (item != .object or json.get(item, "old_string") == null or json.get(item, "new_string") == null) {
                return Output.err(a, "edits[{d}] must be an object with old_string and new_string", .{idx});
            }
            var n: usize = 0;
            const ed = applyEdit(a, cur, json.str(item, "old_string"), json.str(item, "new_string"), json.boolean(item, "replace_all"), &n) catch |x| return switch (x) {
                error.OutOfMemory => .{ .content = "out of memory", .is_error = true },
                error.Empty => Output.err(a, "edits[{d}]: old_string must not be empty", .{idx}),
                error.Identical => Output.err(a, "edits[{d}]: old_string and new_string are identical", .{idx}),
                error.NotFound => Output.err(a, "edits[{d}]: old_string not found in {s} (no changes written). Read the file and copy exact text.", .{ idx, p }),
                error.Ambiguous => Output.err(a, "edits[{d}]: old_string matches {d} places in {s} (no changes written); add context or set replace_all=true", .{ idx, n, p }),
            };
            cur = ed.text;
            total_replacements += ed.count;
            if (idx == 0) first_line = ed.line;
        }
        writeFileAtomic(a, e.io, abs, cur, st.permissions) catch |x| return Output.err(a, "cannot write {s}: {s}", .{ p, @errorName(x) });
        if (e.file_state) |fc| {
            const post_mtime: i96 = if (Io.Dir.cwd().statFile(e.io, abs, .{})) |pst| pst.mtime.toNanoseconds() else |_| 0;
            fc.record(e.io, abs, cur, post_mtime, false);
        }
        var out = Output.ok(a, "Edited {s}: {d} replacement{s} across {d} edit{s} (first at line {d})", .{
            p,
            total_replacements,
            if (total_replacements > 1) "s" else "",
            ev.array.items.len,
            if (ev.array.items.len > 1) "s" else "",
            first_line,
        });
        out.change = .{ .path = abs, .before = text, .after = cur };
        return out;
    }

    const old = json.str(input, "old_string");
    const new = json.str(input, "new_string");
    var n: usize = 0;
    const ed = applyEdit(a, text, old, new, json.boolean(input, "replace_all"), &n) catch |x| return switch (x) {
        error.OutOfMemory => .{ .content = "out of memory", .is_error = true },
        error.Empty => .{ .content = "old_string must not be empty (use write to create files)", .is_error = true },
        error.Identical => .{ .content = "old_string and new_string are identical", .is_error = true },
        error.NotFound => Output.err(a, "old_string not found in {s}. Read the file again and copy the exact text, including whitespace and indentation.", .{p}),
        error.Ambiguous => Output.err(a, "old_string matches {d} places in {s}; include more surrounding context to make it unique or set replace_all=true", .{ n, p }),
    };
    writeFileAtomic(a, e.io, abs, ed.text, st.permissions) catch |x| return Output.err(a, "cannot write {s}: {s}", .{ p, @errorName(x) });
    if (e.file_state) |fc| {
        const post_mtime: i96 = if (Io.Dir.cwd().statFile(e.io, abs, .{})) |pst| pst.mtime.toNanoseconds() else |_| 0;
        fc.record(e.io, abs, ed.text, post_mtime, false);
    }
    var out = Output.ok(a, "Edited {s}: {d} replacement{s} (first at line {d})", .{ p, ed.count, if (ed.count > 1) "s" else "", ed.line });
    out.change = .{ .path = abs, .before = text, .after = ed.text };
    return out;
}

pub const Capture = struct {
    head: std.ArrayList(u8) = .empty,
    tail: std.ArrayList(u8) = .empty,
    skipped: usize = 0,
    pub const half = 2 << 20;

    pub fn add(c: *Capture, a: Allocator, bytes: []const u8) void {
        var b = bytes;
        if (c.head.items.len < half) {
            const n = @min(b.len, half - c.head.items.len);
            c.head.appendSlice(a, b[0..n]) catch {};
            b = b[n..];
        }
        if (b.len == 0) return;
        c.tail.appendSlice(a, b) catch {};
        if (c.tail.items.len > 2 * half) {
            const drop = c.tail.items.len - half;
            c.skipped += drop;
            @memmove(c.tail.items[0..half], c.tail.items[drop..]);
            c.tail.shrinkRetainingCapacity(half);
        }
    }

    pub fn text(c: *const Capture, a: Allocator) []const u8 {
        if (c.tail.items.len == 0) return c.head.items;
        if (c.skipped == 0) return std.mem.concat(a, u8, &.{ c.head.items, c.tail.items }) catch c.head.items;
        var t = c.tail.items;
        while (t.len > 0 and util.isContinuation(t[0])) t = t[1..];
        return a.print("{s}\n[... {d} bytes of output omitted ...]\n{s}", .{ c.head.items, c.skipped, t }) catch c.head.items;
    }
};

/// Strips a leading `cd <workspace> &&` prefix because the shell already
/// starts in the workspace root. Any other `cd` is left untouched.
fn stripRedundantCwd(a: Allocator, e: Env, cmd: []const u8) []const u8 {
    const trimmed = std.mem.trimStart(u8, cmd, " \t");
    if (!std.mem.startsWith(u8, trimmed, "cd ")) return cmd;
    const after_cd = trimmed[3..];
    const sep = std.mem.find(u8, after_cd, " && ") orelse return cmd;
    var target = std.mem.trim(u8, after_cd[0..sep], " \t");
    if (target.len >= 2 and ((target[0] == '\'' and target[target.len - 1] == '\'') or (target[0] == '"' and target[target.len - 1] == '"')))
        target = target[1 .. target.len - 1];
    if (target.len == 0) return cmd;
    const target_canon = util.canonicalPath(a, e.io, e.env, e.cwd, target) catch return cmd;
    const cwd_canon = util.canonicalPath(a, e.io, e.env, e.cwd, ".") catch return cmd;
    if (!std.mem.eql(u8, target_canon, cwd_canon)) return cmd;
    const rest = std.mem.trimStart(u8, after_cd[sep + 4 ..], " \t");
    if (rest.len == 0) return cmd;
    return rest;
}

/// Runs a shell command with stdout/stderr captured under a deadline.
pub fn bash(a: Allocator, e: Env, input: json.Value) Output {
    const raw_cmd = json.str(input, "command");
    if (raw_cmd.len == 0) return .{ .content = "command is required", .is_error = true };
    const cmd = stripRedundantCwd(a, e, raw_cmd);
    var timeout_ms: u32 = 120_000;
    const raw_to = json.intOr(input, "timeout_ms", 120_000);
    if (raw_to > 0) timeout_ms = @intCast(@min(raw_to, 600_000));
    const raw_argv = platform.shellArgv(a, e.io, e.child_env, cmd) catch return .{ .content = "out of memory", .is_error = true };
    const argv = sandbox.wrap(a, e.io, e.child_env, e.self_exe, e.cwd, e.sandbox, e.sandbox_net, raw_argv) catch raw_argv;
    const io = e.io;
    const merged = builtin.target.os.tag != .windows;
    const ends: [2]Io.File = if (merged) (platform.pipe() catch return .{ .content = "pipe failed", .is_error = true }) else undefined;
    var child = std.process.spawn(io, .{
        .argv = argv,
        .cwd = .{ .path = e.cwd },
        .environ_map = e.child_env,
        .stdin = .ignore,
        .stdout = if (merged) .{ .file = ends[1] } else .pipe,
        .stderr = if (merged) .{ .file = ends[1] } else .pipe,
    }) catch |x| {
        if (merged) {
            ends[0].close(io);
            ends[1].close(io);
        }
        return Output.err(a, "failed to start shell: {s}", .{@errorName(x)});
    };
    if (merged) ends[1].close(io);
    defer if (merged) ends[0].close(io);
    const n_streams = if (merged) 1 else 2;
    const streams: [n_streams]Io.File = if (merged) .{ends[0]} else .{ child.stdout.?, child.stderr.? };

    var out: Capture = .{};
    var timed_out = false;
    var cancelled = false;
    const start_ms = util.monoMs(io);
    const deadline = start_ms + timeout_ms;

    var mr_buf: Io.File.MultiReader.Buffer(n_streams) = undefined;
    var mr: Io.File.MultiReader = undefined;
    mr.init(a, io, mr_buf.toStreams(), &streams);
    defer mr.deinit();
    while (true) {
        const done = blk: {
            mr.fill(4096, .{ .duration = .{ .raw = .fromMilliseconds(100), .clock = .awake } }) catch |x| switch (x) {
                error.Timeout => break :blk false,
                else => break :blk true,
            };
            break :blk false;
        };
        for (0..n_streams) |i| {
            const r = mr.reader(i);
            out.add(a, r.buffered());
            r.tossBuffered();
        }
        if (done) break;
        if (util.monoMs(io) > deadline) {
            timed_out = true;
            break;
        }
        if (e.cancel.requested()) {
            cancelled = true;
            break;
        }
    }
    if (timed_out or cancelled) platform.killTree(a, io, &child);
    const term = child.wait(io) catch null;

    const full = out.text(a);
    const text = if (!e.defer_truncate and full.len > max_output) (util.truncateMiddle(a, full, max_output) catch full) else full;
    if (timed_out) return Output.err(a, "{s}\n[timed out after {d} ms; process group killed]", .{ text, timeout_ms });
    if (cancelled) return Output.err(a, "{s}\n[cancelled]", .{text});
    const code: i32 = if (term) |t| switch (t) {
        .exited => |c| c,
        .signal => |s| 128 + @as(i32, @intCast(@backingInt(s))),
        else => -1,
    } else -1;
    const sep = if (text.len > 0 and text[text.len - 1] != '\n') "\n" else "";
    if (code != 0) {
        if (bashRecoveryHint(a, e, code, text)) |hint| {
            return .{ .content = a.print("{s}{s}[exit code {d}]\n{s}", .{ text, sep, code, hint }) catch text, .is_error = true };
        }
    }
    return .{ .content = a.print("{s}{s}[exit code {d}]", .{ text, sep, code }) catch text, .is_error = code != 0 };
}

pub fn bashRecoveryHint(a: Allocator, e: Env, code: i32, text: []const u8) ?[]const u8 {
    if (code == 127 or std.mem.find(u8, text, "command not found") != null) {
        return "[hint: command not found (exit 127). The executable is missing from PATH; use an available alternative instead of retrying it.]";
    }
    const net_blocked = e.sandbox != .off and !sandbox.networkEnabled(e.sandbox, e.sandbox_net);
    if (net_blocked and (code == 6 or code == 7 or
        std.mem.find(u8, text, "Operation not permitted") != null or
        std.mem.find(u8, text, "Network is unreachable") != null or
        std.mem.find(u8, text, "Could not resolve host") != null or
        std.mem.find(u8, text, "nodename nor servname") != null))
    {
        return "[sandbox hint: outbound network access is disabled in the shell sandbox. Use authorized network tools (web_fetch / web_search) instead of shell networking.]";
    }
    if (std.mem.find(u8, text, "Operation not permitted") != null or
        std.mem.find(u8, text, "Read-only file system") != null or
        std.mem.find(u8, text, "Permission denied") != null)
    {
        const tmp = util.tempDir(e.child_env);
        return a.print("[sandbox hint: writes outside the workspace ({s}) and $TMPDIR ({s}) are denied. Do not write to /tmp; parse output directly via pipes/stdout or write inside $TMPDIR or the workspace.]", .{ e.cwd, tmp }) catch
            "[sandbox hint: writes outside the workspace and $TMPDIR are denied; write scratch files inside the workspace or $TMPDIR]";
    }
    if (std.mem.find(u8, text, " 401") != null or std.mem.find(u8, text, " 403") != null or
        std.mem.find(u8, text, "HTTP/1.1 401") != null or std.mem.find(u8, text, "HTTP/1.1 403") != null or
        std.mem.find(u8, text, "HTTP/2 401") != null or std.mem.find(u8, text, "HTTP/2 403") != null)
    {
        return "[hint: endpoint returned HTTP 401/403 (unauthorized/forbidden). Try another legitimate public source instead of retrying the same URL.]";
    }
    return null;
}

pub fn grep(a: Allocator, e: Env, input: json.Value) Output {
    const r = search.grep(a, e.io, e.env, e.cwd, input);
    return .{ .content = r.content, .is_error = r.is_error };
}

pub fn glob(a: Allocator, e: Env, input: json.Value) Output {
    const r = search.glob(a, e.io, e.env, e.cwd, input);
    return .{ .content = r.content, .is_error = r.is_error };
}

pub const max_steps: usize = 12;

pub const StepStatus = enum {
    pending,
    in_progress,
    done,
    skipped,
    failed,

    pub fn isTerminal(self: StepStatus) bool {
        return self == .done or self == .skipped or self == .failed;
    }
};

pub fn parseStepStatus(s: []const u8) ?StepStatus {
    if (std.mem.eql(u8, s, "pending")) return .pending;
    if (std.mem.eql(u8, s, "in_progress")) return .in_progress;
    if (std.mem.eql(u8, s, "done")) return .done;
    if (std.mem.eql(u8, s, "skipped")) return .skipped;
    if (std.mem.eql(u8, s, "failed")) return .failed;
    return null;
}

pub fn statusName(s: StepStatus) []const u8 {
    return @tagName(s);
}

/// Trims and collapses runs of ASCII whitespace to single spaces.
pub fn collapseSpaces(a: Allocator, s: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var pending_space = false;
    for (s) |c| {
        const ws = c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == '\x0b' or c == '\x0c';
        if (ws) {
            pending_space = out.items.len > 0;
            continue;
        }
        if (pending_space) {
            try out.append(a, ' ');
            pending_space = false;
        }
        try out.append(a, c);
    }
    return out.toOwnedSlice(a);
}

pub fn update_steps(a: Allocator, input: json.Value) Output {
    const raw = json.get(input, "steps") orelse return .{ .content = "steps is required", .is_error = true };
    const steps: []const json.Value = switch (raw) {
        .array => |arr| arr.items,
        else => return .{ .content = "steps must be an array", .is_error = true },
    };
    if (steps.len > max_steps) {
        return Output.err(a, "at most {d} steps are allowed", .{max_steps});
    }
    var done: usize = 0;
    var in_progress: usize = 0;
    var pending: usize = 0;
    var skipped: usize = 0;
    var failed: usize = 0;
    for (steps, 0..) |st, i| {
        const raw_title = json.str(st, "title");
        const title = collapseSpaces(a, raw_title) catch return .{ .content = "out of memory", .is_error = true };
        if (title.len == 0) {
            return Output.err(a, "step {d} has an empty title", .{i + 1});
        }
        const status_raw = json.str(st, "status");
        const status = parseStepStatus(status_raw) orelse {
            return Output.err(a, "step {d} has invalid status \"{s}\"; use pending, in_progress, done, skipped or failed", .{ i + 1, status_raw });
        };
        switch (status) {
            .pending => pending += 1,
            .in_progress => in_progress += 1,
            .done => done += 1,
            .skipped => skipped += 1,
            .failed => failed += 1,
        }
    }
    if (steps.len == 0) return .{ .content = "Cleared the step checklist." };
    var out: std.ArrayList(u8) = .empty;
    out.print(a, "Step checklist updated ({d}/{d} done", .{ done, steps.len }) catch {};
    if (in_progress > 0) out.print(a, ", {d} in progress", .{in_progress}) catch {};
    if (pending > 0) out.print(a, ", {d} pending", .{pending}) catch {};
    if (skipped > 0) out.print(a, ", {d} skipped", .{skipped}) catch {};
    if (failed > 0) out.print(a, ", {d} failed", .{failed}) catch {};
    out.appendSlice(a, "):\n") catch {};
    for (steps, 0..) |st, i| {
        const title = collapseSpaces(a, json.str(st, "title")) catch "";
        const status = parseStepStatus(json.str(st, "status")) orelse .pending;
        out.print(a, "{d}. [{s}] {s}\n", .{ i + 1, statusName(status), title }) catch {};
    }
    return .{ .content = std.mem.trimEnd(u8, out.items, "\n") };
}

pub fn update_focus(a: Allocator, input: json.Value) Output {
    const focus = collapseSpaces(a, json.str(input, "focus")) catch return .{ .content = "out of memory", .is_error = true };
    if (focus.len == 0) return .{ .content = "focus is required", .is_error = true };
    const shown = util.cutUtf8(focus, 120);
    return Output.ok(a, "Focus set: {s}", .{shown});
}

/// Dispatches a core tool by name. Returns null when `name` is not core.
pub fn call(a: Allocator, e: Env, name: []const u8, input: json.Value) ?Output {
    if (std.mem.eql(u8, name, "read")) return read(a, e, input);
    if (std.mem.eql(u8, name, "write")) return write(a, e, input);
    if (std.mem.eql(u8, name, "edit")) return edit(a, e, input);
    if (std.mem.eql(u8, name, "bash")) return bash(a, e, input);
    if (std.mem.eql(u8, name, "grep")) return grep(a, e, input);
    if (std.mem.eql(u8, name, "glob")) return glob(a, e, input);
    if (std.mem.eql(u8, name, "update_steps")) return update_steps(a, input);
    if (std.mem.eql(u8, name, "update_focus")) return update_focus(a, input);
    return null;
}

test "read reports byte length and invalid UTF-8" {
    var threaded: Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "bad.txt", .data = "abc\xffdefghijklmn" });
    var env = std.process.Environ.Map.init(a);
    var cancel: Cancel = .{};
    const e: Env = .{ .io = io, .env = &env, .child_env = &env, .cwd = cwd, .cancel = &cancel };
    try tmp.dir.writeFile(io, .{ .sub_path = "rows.json", .data = "[{\"title\":\"sea\"}]" });
    const picked = read(a, e, try json.parse(a, "{\"path\":\"rows.json\",\"select\":\"[0].title\"}"));
    try std.testing.expectEqualStrings("\"sea\"", picked.content);
    const r = read(a, e, try json.parse(a, "{\"path\":\"bad.txt\"}"));
    try std.testing.expect(!r.is_error);
    try std.testing.expect(std.mem.find(u8, r.content, "15 bytes") != null);
    try std.testing.expect(std.mem.find(u8, r.content, "valid UTF-8: no") != null);
    try std.testing.expect(std.mem.find(u8, r.content, "\\xff") != null);
}

test "edit preserves CRLF and UTF-8" {
    var threaded: Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try tmp.dir.realPathFileAlloc(io, ".", a);
    const orig = "旧版 🚀\r\nline two\r\nfooter=old\r\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "notes.txt", .data = orig });
    var env = std.process.Environ.Map.init(a);
    var cancel: Cancel = .{};
    const e: Env = .{ .io = io, .env = &env, .child_env = &env, .cwd = cwd, .cancel = &cancel };
    var out = edit(a, e, try json.parse(a, "{\"path\":\"notes.txt\",\"old_string\":\"旧版\",\"new_string\":\"新版\"}"));
    try std.testing.expect(!out.is_error);
    out = edit(a, e, try json.parse(a, "{\"path\":\"notes.txt\",\"old_string\":\"line two\\nfooter=old\",\"new_string\":\"line two\\nfooter=ready\"}"));
    try std.testing.expect(!out.is_error);
    const got = try tmp.dir.readFileAlloc(io, "notes.txt", a, .limited(1 << 20));
    try std.testing.expectEqualStrings("新版 🚀\r\nline two\r\nfooter=ready\r\n", got);
}

test "write then read numbered lines" {
    var threaded: Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try tmp.dir.realPathFileAlloc(io, ".", a);
    var env = std.process.Environ.Map.init(a);
    var cancel: Cancel = .{};
    const e: Env = .{ .io = io, .env = &env, .child_env = &env, .cwd = cwd, .cancel = &cancel };
    const w = write(a, e, try json.parse(a, "{\"path\":\"d/f.txt\",\"content\":\"one\\ntwo\\n\"}"));
    try std.testing.expect(!w.is_error);
    const r = read(a, e, try json.parse(a, "{\"path\":\"d/f.txt\"}"));
    try std.testing.expectEqualStrings("     1\tone\n     2\ttwo\n", r.content);
}

test "update_steps validates titles, statuses, and count" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const ok_in = try json.parse(a, "{\"steps\":[{\"title\":\"  Fix   HTTPS\\nproxy \",\"status\":\"in_progress\"},{\"title\":\"Add clipboard helpers\",\"status\":\"pending\"}]}");
    const out = update_steps(a, ok_in);
    try std.testing.expect(!out.is_error);
    try std.testing.expect(std.mem.find(u8, out.content, "0/2 done, 1 in progress, 1 pending") != null);
    try std.testing.expect(std.mem.find(u8, out.content, "1. [in_progress] Fix HTTPS proxy") != null);
    try std.testing.expect(std.mem.find(u8, out.content, "2. [pending] Add clipboard helpers") != null);

    const empty = update_steps(a, try json.parse(a, "{\"steps\":[]}"));
    try std.testing.expect(!empty.is_error);

    const bad_title = update_steps(a, try json.parse(a, "{\"steps\":[{\"title\":\"   \",\"status\":\"pending\"}]}"));
    try std.testing.expect(bad_title.is_error);
    try std.testing.expect(std.mem.find(u8, bad_title.content, "step 1 has an empty title") != null);

    const bad_status = update_steps(a, try json.parse(a, "{\"steps\":[{\"title\":\"Do it\",\"status\":\"running\"}]}"));
    try std.testing.expect(bad_status.is_error);
    try std.testing.expect(std.mem.find(u8, bad_status.content, "invalid status") != null);

    var many: std.ArrayList(u8) = .empty;
    try many.appendSlice(a, "{\"steps\":[");
    for (0..max_steps + 1) |i| {
        if (i > 0) try many.append(a, ',');
        try many.appendSlice(a, "{\"title\":\"Step\",\"status\":\"pending\"}");
    }
    try many.appendSlice(a, "]}");
    const too_many = update_steps(a, try json.parse(a, many.items));
    try std.testing.expect(too_many.is_error);
    try std.testing.expect(std.mem.find(u8, too_many.content, "at most 12 steps") != null);
}

test "update_focus collapses whitespace and rejects empty" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const out = update_focus(a, try json.parse(a, "{\"focus\":\"  Reading\\n the   parser \"}"));
    try std.testing.expect(!out.is_error);
    try std.testing.expectEqualStrings("Focus set: Reading the parser", out.content);
    const bad = update_focus(a, try json.parse(a, "{\"focus\":\"   \"}"));
    try std.testing.expect(bad.is_error);
}

test "stripRedundantCwd removes only the workspace cd prefix" {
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
    var env = std.process.Environ.Map.init(a);
    var cancel: Cancel = .{};
    const e: Env = .{ .io = io, .env = &env, .child_env = &env, .cwd = cwd, .cancel = &cancel };
    const cd = try a.print("cd {s} && ", .{cwd});
    try std.testing.expectEqualStrings("echo hi && ls", stripRedundantCwd(a, e, try a.print("{s}echo hi && ls", .{cd})));
    try std.testing.expectEqualStrings("cd /tmp && echo hi", stripRedundantCwd(a, e, "cd /tmp && echo hi"));
    try std.testing.expectEqualStrings("echo hi", stripRedundantCwd(a, e, "echo hi"));
}

test "bashRecoveryHint produces actionable hints for sandbox, network, 127, and 403" {
    const gpa = std.testing.allocator;
    var threaded: Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var env = std.process.Environ.Map.init(a);
    try env.put("TMPDIR", "/var/folders/test");
    var cancel: Cancel = .{};

    const e_net_off: Env = .{ .io = io, .env = &env, .child_env = &env, .cwd = "/work", .cancel = &cancel, .sandbox = .workspace_write, .sandbox_net = .off };
    const h_net = bashRecoveryHint(a, e_net_off, 7, "curl: (7) Failed to connect").?;
    try std.testing.expect(std.mem.find(u8, h_net, "web_fetch") != null);

    const h_cmd = bashRecoveryHint(a, e_net_off, 127, "sh: foo: command not found").?;
    try std.testing.expect(std.mem.find(u8, h_cmd, "exit 127") != null);

    const e_net_on: Env = .{ .io = io, .env = &env, .child_env = &env, .cwd = "/work", .cancel = &cancel, .sandbox = .workspace_write, .sandbox_net = .on };
    const h_fs = bashRecoveryHint(a, e_net_on, 1, "Operation not permitted").?;
    try std.testing.expect(std.mem.find(u8, h_fs, "/var/folders/test") != null);

    const h_403 = bashRecoveryHint(a, e_net_on, 22, "HTTP/2 403 Forbidden").?;
    try std.testing.expect(std.mem.find(u8, h_403, "401/403") != null);
}

test "FileStateCache enforces read-before-edit, read-before-overwrite, external staleness, batch edits, and atomic permission preservation" {
    const gpa = std.testing.allocator;
    var threaded: Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try tmp.dir.realPathFileAlloc(io, ".", a);
    var env = std.process.Environ.Map.init(a);
    var cancel: Cancel = .{};
    var cache = FileStateCache.init(gpa);
    defer cache.deinit();
    const e: Env = .{ .io = io, .env = &env, .child_env = &env, .cwd = cwd, .cancel = &cancel, .file_state = &cache };

    // 1. Existing file cannot be edited or overwritten before being read in this session.
    const existing_abs = try util.join(a, &.{ cwd, "existing.sh" });
    try util.writeFile(io, existing_abs, "#!/bin/sh\necho v1\nfooter=1\n");
    if (builtin.target.os.tag != .windows) {
        const f = try Io.Dir.cwd().openFile(io, existing_abs, .{ .mode = .read_write });
        defer f.close(io);
        try f.setPermissions(io, @fromBackingInt(@intCast(0o755)));
    }

    const unread_edit = edit(a, e, try json.parse(a, "{\"path\":\"existing.sh\",\"old_string\":\"v1\",\"new_string\":\"v2\"}"));
    try std.testing.expect(unread_edit.is_error);
    try std.testing.expect(std.mem.find(u8, unread_edit.content, "has not been read") != null);

    const unread_overwrite = write(a, e, try json.parse(a, "{\"path\":\"existing.sh\",\"content\":\"clobbered\"}"));
    try std.testing.expect(unread_overwrite.is_error);
    try std.testing.expect(std.mem.find(u8, unread_overwrite.content, "has not been read") != null);

    // 2. New file CAN be created directly with write, and immediately edited without re-reading.
    const created = write(a, e, try json.parse(a, "{\"path\":\"brand_new.txt\",\"content\":\"alpha\\nbeta\\ngamma\\n\"}"));
    try std.testing.expect(!created.is_error);
    const batch_ok = edit(a, e, try json.parse(a, "{\"path\":\"brand_new.txt\",\"edits\":[{\"old_string\":\"alpha\",\"new_string\":\"ALPHA\"},{\"old_string\":\"gamma\",\"new_string\":\"GAMMA\"}]}"));
    try std.testing.expect(!batch_ok.is_error);
    try std.testing.expectEqualStrings("ALPHA\nbeta\nGAMMA\n", try tmp.dir.readFileAlloc(io, "brand_new.txt", a, .limited(4096)));

    // 3. Failing mid-batch edit rolls back atomically (zero partial changes on disk).
    const batch_fail = edit(a, e, try json.parse(a, "{\"path\":\"brand_new.txt\",\"edits\":[{\"old_string\":\"ALPHA\",\"new_string\":\"PARTIAL\"},{\"old_string\":\"MISSING_TOKEN\",\"new_string\":\"X\"}]}"));
    try std.testing.expect(batch_fail.is_error);
    try std.testing.expectEqualStrings("ALPHA\nbeta\nGAMMA\n", try tmp.dir.readFileAlloc(io, "brand_new.txt", a, .limited(4096)));

    // 4. Read existing.sh -> edit succeeds atomically and preserves 0755 permissions!
    const r1 = read(a, e, try json.parse(a, "{\"path\":\"existing.sh\"}"));
    try std.testing.expect(!r1.is_error);
    const ed1 = edit(a, e, try json.parse(a, "{\"path\":\"existing.sh\",\"old_string\":\"echo v1\",\"new_string\":\"echo v2\"}"));
    try std.testing.expect(!ed1.is_error);
    if (builtin.target.os.tag != .windows) {
        const st_after = try Io.Dir.cwd().statFile(io, existing_abs, .{});
        try std.testing.expect((st_after.permissions.toMode() & 0o111) != 0);
    }

    // 5. External modification on disk triggers staleness rejection until re-read.
    try util.writeFile(io, existing_abs, "#!/bin/sh\necho external_change\nfooter=1\n");
    const stale_edit = edit(a, e, try json.parse(a, "{\"path\":\"existing.sh\",\"old_string\":\"footer=1\",\"new_string\":\"footer=2\"}"));
    try std.testing.expect(stale_edit.is_error);
    try std.testing.expect(std.mem.find(u8, stale_edit.content, "modified externally") != null);
    const stale_write = write(a, e, try json.parse(a, "{\"path\":\"existing.sh\",\"content\":\"overwrite\"}"));
    try std.testing.expect(stale_write.is_error);
    try std.testing.expect(std.mem.find(u8, stale_write.content, "modified externally") != null);

    // Re-reading refreshes FileStateCache and unblocks subsequent edits.
    _ = read(a, e, try json.parse(a, "{\"path\":\"existing.sh\"}"));
    const fresh_edit = edit(a, e, try json.parse(a, "{\"path\":\"existing.sh\",\"old_string\":\"footer=1\",\"new_string\":\"footer=2\"}"));
    try std.testing.expect(!fresh_edit.is_error);
}

test "truncated JSON read appends top-level structure summary" {
    const gpa = std.testing.allocator;
    var threaded: Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try tmp.dir.realPathFileAlloc(io, ".", a);
    var env = std.process.Environ.Map.init(a);
    var cancel: Cancel = .{};
    const e: Env = .{ .io = io, .env = &env, .child_env = &env, .cwd = cwd, .cancel = &cancel };

    var doc: std.ArrayList(u8) = .empty;
    try doc.appendSlice(a, "{\n  \"metadata\": {\"version\": 3},\n  \"records\": [\n");
    for (0..20) |i| {
        try doc.print(a, "    {{\"id\": {d}, \"label\": \"item-{d}\"}}{s}\n", .{ i, i, if (i + 1 < 20) "," else "" });
    }
    try doc.appendSlice(a, "  ]\n}\n");
    try tmp.dir.writeFile(io, .{ .sub_path = "big.json", .data = doc.items });

    const out = read(a, e, try json.parse(a, "{\"path\":\"big.json\",\"limit\":5}"));
    try std.testing.expect(!out.is_error);
    try std.testing.expect(std.mem.find(u8, out.content, "[JSON structure: object {") != null);
    try std.testing.expect(std.mem.find(u8, out.content, "metadata") != null);
    try std.testing.expect(std.mem.find(u8, out.content, "records") != null);
}

fn jsonShortType(a: Allocator, v: json.Value) Allocator.Error![]const u8 {
    return switch (v) {
        .null => "null",
        .bool => "bool",
        .integer, .float, .number_string => "number",
        .string => "string",
        .object => |m| a.print("object[{d}]", .{m.count()}),
        .array => |arr| blk: {
            if (arr.items.len > 0 and arr.items[0] == .object and arr.items[0].object.count() > 0) {
                var out: std.ArrayList(u8) = .empty;
                try out.appendSlice(a, try a.print("array[{d}] of {{", .{arr.items.len}));
                var it = arr.items[0].object.iterator();
                var n: usize = 0;
                while (it.next()) |entry| {
                    if (n >= 6) {
                        try out.appendSlice(a, ", ...");
                        break;
                    }
                    if (n > 0) try out.appendSlice(a, ", ");
                    try out.appendSlice(a, entry.key_ptr.*);
                    n += 1;
                }
                try out.append(a, '}');
                break :blk out.items;
            }
            break :blk a.print("array[{d}]", .{arr.items.len});
        },
    };
}

/// Returns a compact summary of a JSON value's top-level keys/types or array element fields.
pub fn describeJsonStructure(a: Allocator, val: json.Value) Allocator.Error![]const u8 {
    return switch (val) {
        .object => |map| blk: {
            if (map.count() == 0) break :blk "object {}";
            var out: std.ArrayList(u8) = .empty;
            try out.appendSlice(a, "object {");
            var it = map.iterator();
            var n: usize = 0;
            while (it.next()) |entry| {
                if (n >= 16) {
                    try out.appendSlice(a, try a.print(", ... (+{d} more)", .{map.count() - 16}));
                    break;
                }
                if (n > 0) try out.appendSlice(a, ", ");
                try out.appendSlice(a, entry.key_ptr.*);
                try out.appendSlice(a, " (");
                try out.appendSlice(a, try jsonShortType(a, entry.value_ptr.*));
                try out.append(a, ')');
                n += 1;
            }
            try out.append(a, '}');
            break :blk out.items;
        },
        .array => |arr| blk: {
            if (arr.items.len == 0) break :blk "array[0]";
            if (arr.items[0] == .object) {
                const first = arr.items[0].object;
                var out: std.ArrayList(u8) = .empty;
                try out.appendSlice(a, try a.print("array[{d}] of object {{", .{arr.items.len}));
                var it = first.iterator();
                var n: usize = 0;
                while (it.next()) |entry| {
                    if (n >= 12) {
                        try out.appendSlice(a, try a.print(", ... (+{d} more)", .{first.count() - 12}));
                        break;
                    }
                    if (n > 0) try out.appendSlice(a, ", ");
                    try out.appendSlice(a, entry.key_ptr.*);
                    n += 1;
                }
                try out.append(a, '}');
                break :blk out.items;
            }
            break :blk a.print("array[{d}] of {s}", .{ arr.items.len, try jsonShortType(a, arr.items[0]) });
        },
        else => jsonShortType(a, val),
    };
}

const FieldSpec = struct {
    alias: []const u8,
    path: []const u8,
};

fn findMatchingDelim(s: []const u8, start: usize, open: u8, close: u8) ?usize {
    var depth: usize = 0;
    var quote: u8 = 0;
    var i: usize = start;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (quote != 0) {
            if (c == '\\' and i + 1 < s.len) {
                i += 1;
                continue;
            }
            if (c == quote) quote = 0;
            continue;
        }
        if (c == '\'' or c == '"') {
            quote = c;
        } else if (c == open) {
            depth += 1;
        } else if (c == close) {
            depth -= 1;
            if (depth == 0) return i;
        }
    }
    return null;
}

fn splitTopLevel(a: Allocator, s: []const u8, sep: u8) Allocator.Error!?[]const []const u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    var b_depth: isize = 0;
    var c_depth: isize = 0;
    var quote: u8 = 0;
    var start: usize = 0;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (quote != 0) {
            if (c == '\\' and i + 1 < s.len) {
                i += 1;
                continue;
            }
            if (c == quote) quote = 0;
            continue;
        }
        if (c == '\'' or c == '"') {
            quote = c;
        } else if (c == '[') {
            b_depth += 1;
        } else if (c == ']') {
            b_depth -= 1;
            if (b_depth < 0) return null;
        } else if (c == '{') {
            c_depth += 1;
        } else if (c == '}') {
            c_depth -= 1;
            if (c_depth < 0) return null;
        } else if (c == sep and b_depth == 0 and c_depth == 0) {
            try parts.append(a, s[start..i]);
            start = i + 1;
        }
    }
    if (quote != 0 or b_depth != 0 or c_depth != 0) return null;
    try parts.append(a, s[start..]);
    return parts.items;
}

fn findTopLevelChar(s: []const u8, ch: u8) ?usize {
    var b_depth: isize = 0;
    var c_depth: isize = 0;
    var quote: u8 = 0;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (quote != 0) {
            if (c == '\\' and i + 1 < s.len) {
                i += 1;
                continue;
            }
            if (c == quote) quote = 0;
            continue;
        }
        if (c == '\'' or c == '"') {
            quote = c;
        } else if (c == '[') {
            b_depth += 1;
        } else if (c == ']') {
            b_depth -= 1;
        } else if (c == '{') {
            c_depth += 1;
        } else if (c == '}') {
            c_depth -= 1;
        } else if (c == ch and b_depth == 0 and c_depth == 0) {
            return i;
        }
    }
    return null;
}

fn unquoteSimple(s: []const u8) []const u8 {
    if (s.len >= 2 and ((s[0] == '\'' and s[s.len - 1] == '\'') or (s[0] == '"' and s[s.len - 1] == '"'))) {
        return s[1 .. s.len - 1];
    }
    return s;
}

fn parseFieldSpecs(a: Allocator, parts: []const []const u8) Allocator.Error!?[]const FieldSpec {
    var specs: std.ArrayList(FieldSpec) = .empty;
    for (parts) |raw| {
        const item = std.mem.trim(u8, raw, " \t\r\n");
        if (item.len == 0) return null;
        if (findTopLevelChar(item, ':')) |colon| {
            const alias = unquoteSimple(std.mem.trim(u8, item[0..colon], " \t\r\n"));
            const path = unquoteSimple(std.mem.trim(u8, item[colon + 1 ..], " \t\r\n"));
            if (alias.len == 0 or path.len == 0) return null;
            try specs.append(a, .{ .alias = alias, .path = path });
        } else {
            const clean = unquoteSimple(item);
            if (clean.len == 0) return null;
            try specs.append(a, .{ .alias = clean, .path = clean });
        }
    }
    if (specs.items.len == 0) return null;
    return specs.items;
}

fn projectFieldsSingle(a: Allocator, cur: json.Value, specs: []const FieldSpec) Allocator.Error!?json.Value {
    var out = json.emptyObject();
    for (specs) |spec| {
        if (try selectJsonPath(a, cur, spec.path)) |val| {
            try json.put(a, &out, spec.alias, val);
        }
    }
    if (out.object.count() == 0) return null;
    return out;
}

fn projectFields(a: Allocator, cur: json.Value, specs: []const FieldSpec) Allocator.Error!?json.Value {
    if (cur == .array) {
        var arr = json.emptyArray(a);
        for (cur.array.items) |elem| {
            if (try projectFieldsSingle(a, elem, specs)) |projected| {
                try json.push(&arr, projected);
            }
        }
        if (cur.array.items.len != 0 and arr.array.items.len == 0) return null;
        return arr;
    }
    return projectFieldsSingle(a, cur, specs);
}

/// Evaluates a lightweight JSON path, slice, and multi-field projection expression such as
/// `data[0:5]`, `a,b`, `data.items[0:5].[title,score]`, or `data.items[0:5].{name:title,by:author.name}`.
pub fn selectJsonPath(a: Allocator, root: json.Value, expr_in: []const u8) Allocator.Error!?json.Value {
    var expr = std.mem.trim(u8, expr_in, " \t\r\n");
    if (expr.len == 0 or std.mem.eql(u8, expr, "$")) return root;
    if (std.mem.startsWith(u8, expr, "$.")) {
        expr = std.mem.trim(u8, expr[2..], " \t\r\n");
        if (expr.len == 0) return root;
    }

    if (try splitTopLevel(a, expr, ',')) |top_parts| {
        if (top_parts.len > 1) {
            const specs = (try parseFieldSpecs(a, top_parts)) orelse return null;
            return projectFields(a, root, specs);
        }
    } else return null;

    var current = root;
    var i: usize = 0;
    while (i < expr.len) {
        if (expr[i] == '.' or expr[i] == ' ' or expr[i] == '\t' or expr[i] == '\n' or expr[i] == '\r') {
            i += 1;
            continue;
        }
        if (expr[i] == '{') {
            const close = findMatchingDelim(expr, i, '{', '}') orelse return null;
            const inner = std.mem.trim(u8, expr[i + 1 .. close], " \t\r\n");
            const parts = (try splitTopLevel(a, inner, ',')) orelse return null;
            const specs = (try parseFieldSpecs(a, parts)) orelse return null;
            current = (try projectFields(a, current, specs)) orelse return null;
            i = close + 1;
            continue;
        }
        if (expr[i] == '[') {
            const close = findMatchingDelim(expr, i, '[', ']') orelse return null;
            const inner = std.mem.trim(u8, expr[i + 1 .. close], " \t\r\n");
            if (inner.len == 0) return null;
            if (try splitTopLevel(a, inner, ',')) |parts| {
                if (parts.len > 1) {
                    const specs = (try parseFieldSpecs(a, parts)) orelse return null;
                    current = (try projectFields(a, current, specs)) orelse return null;
                    i = close + 1;
                    continue;
                }
            } else return null;

            if (std.mem.findScalar(u8, inner, ':')) |colon| {
                if (current != .array) return null;
                const arr = current.array.items;
                const start_str = std.mem.trim(u8, inner[0..colon], " \t");
                const end_str = std.mem.trim(u8, inner[colon + 1 ..], " \t");
                const start_idx: usize = if (start_str.len == 0) 0 else (std.fmt.parseInt(usize, start_str, 10) catch return null);
                const end_idx: usize = if (end_str.len == 0) arr.len else (std.fmt.parseInt(usize, end_str, 10) catch return null);
                const lo = @min(start_idx, arr.len);
                const hi = @min(end_idx, arr.len);
                var sliced = json.emptyArray(a);
                if (lo < hi) {
                    for (arr[lo..hi]) |item| try json.push(&sliced, item);
                }
                current = sliced;
            } else if (std.fmt.parseInt(usize, inner, 10)) |idx| {
                if (current != .array) return null;
                const arr = current.array.items;
                if (idx >= arr.len) return null;
                current = arr[idx];
            } else |_| {
                const key = unquoteSimple(inner);
                if (key.len == 0) return null;
                if (current == .object) {
                    current = json.get(current, key) orelse return null;
                } else if (current == .array) {
                    var projected = json.emptyArray(a);
                    for (current.array.items) |elem| {
                        if (json.get(elem, key)) |v| try json.push(&projected, v);
                    }
                    if (current.array.items.len != 0 and projected.array.items.len == 0) return null;
                    current = projected;
                } else return null;
            }
            i = close + 1;
            continue;
        }
        var end = i;
        while (end < expr.len and expr[end] != '.' and expr[end] != '[' and expr[end] != '{') : (end += 1) {}
        const key = std.mem.trim(u8, expr[i..end], " \t\r\n");
        if (key.len == 0) return null;
        if (current == .object) {
            current = json.get(current, key) orelse return null;
        } else if (current == .array) {
            // Project field across each object in the array.
            var projected = json.emptyArray(a);
            for (current.array.items) |elem| {
                if (json.get(elem, key)) |v| try json.push(&projected, v);
            }
            if (current.array.items.len != 0 and projected.array.items.len == 0) return null;
            current = projected;
        } else {
            return null;
        }
        i = end;
    }
    return current;
}
