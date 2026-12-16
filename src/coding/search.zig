//! Workspace search: recursive file walking, glob matching, and grep.
//! Pure std.Io; skips VCS/build directories and binary files, caps work.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const util = @import("../support/util.zig");
const regex = @import("regex.zig");
const json = @import("../support/json.zig");

const max_file_bytes: usize = 8 << 20;
const max_files: usize = 20_000;
const max_matches: usize = 200;
const max_output_bytes: usize = 28_000;

pub const skip_dirs = [_][]const u8{
    ".git",        ".hg",         ".svn",       "node_modules", "target", "build",   "dist",   "__pycache__",
    ".zig-cache",  "zig-cache",   "zig-out",    ".venv",        "venv",   ".next",   ".cache", ".pytest_cache",
    ".mypy_cache", ".ruff_cache", "CMakeFiles", ".jj",          ".idea",  ".vscode",
};

fn isSkippedDir(name: []const u8) bool {
    for (skip_dirs) |d| if (std.mem.eql(u8, name, d)) return true;
    return false;
}

pub const Walk = struct {
    io: Io,
    a: Allocator,
    root: []const u8,
    files: std.ArrayList([]const u8) = .empty,
    truncated: bool = false,

    pub fn collect(self: *Walk) !void {
        try self.walkDir(self.root, 0);
    }

    fn walkDir(self: *Walk, dir_path: []const u8, depth: usize) !void {
        if (depth > 24 or self.files.items.len >= max_files) {
            self.truncated = true;
            return;
        }
        var dir = Io.Dir.cwd().openDir(self.io, dir_path, .{ .iterate = true }) catch return;
        defer dir.close(self.io);
        var it = dir.iterate();
        while (it.next(self.io) catch null) |entry| {
            if (self.files.items.len >= max_files) {
                self.truncated = true;
                return;
            }
            if (entry.name.len == 0 or entry.name[0] == '.') {
                // Keep hidden files at the root for explicit dotfile searches, but skip VCS dirs.
                if (entry.kind == .directory) continue;
            }
            const full = try Io.Dir.path.join(self.a, &.{ dir_path, entry.name });
            switch (entry.kind) {
                .directory => {
                    if (isSkippedDir(entry.name)) continue;
                    try self.walkDir(full, depth + 1);
                },
                .file => try self.files.append(self.a, full),
                .sym_link => {
                    const st = Io.Dir.cwd().statFile(self.io, full, .{}) catch continue;
                    if (st.kind == .file) try self.files.append(self.a, full);
                },
                else => {},
            }
        }
    }
};

fn classMatch(pat: []const u8, pi: *usize, c: u8) bool {
    // pat[*pi] == '['
    var i = pi.* + 1;
    var negate = false;
    if (i < pat.len and (pat[i] == '!' or pat[i] == '^')) {
        negate = true;
        i += 1;
    }
    var matched = false;
    var first = true;
    while (i < pat.len) : (i += 1) {
        if (pat[i] == ']' and !first) {
            pi.* = i + 1;
            return if (negate) !matched else matched;
        }
        first = false;
        if (i + 2 < pat.len and pat[i + 1] == '-' and pat[i + 2] != ']') {
            if (c >= pat[i] and c <= pat[i + 2]) matched = true;
            i += 2;
        } else if (pat[i] == c) matched = true;
    }
    pi.* = pat.len;
    return false;
}

/// Glob match supporting `**` (crosses separators), `*` (within a segment),
/// `?`, and `[...]`. Paths use `/`.
pub fn globMatch(pat: []const u8, text: []const u8) bool {
    return globAt(pat, 0, text, 0, 0);
}

fn globAt(pat: []const u8, pi_in: usize, text: []const u8, ti_in: usize, depth: usize) bool {
    if (depth > 200) return false;
    var pi = pi_in;
    var ti = ti_in;
    while (pi < pat.len) {
        if (pat[pi] == '*') {
            var star_end = pi;
            while (star_end < pat.len and pat[star_end] == '*') star_end += 1;
            const double = star_end - pi >= 2;
            if (double) {
                var rest = star_end;
                if (rest < pat.len and pat[rest] == '/') rest += 1;
                // Try matching the rest at every position (after '/' for '**/').
                var t = ti;
                while (true) {
                    if (globAt(pat, rest, text, t, depth + 1)) return true;
                    if (t >= text.len) break;
                    if (rest == star_end or text[t] == '/') {
                        // zero-or-more path segments: try after next '/'
                    }
                    const next_slash = std.mem.findScalarPos(u8, text, t, '/') orelse break;
                    t = next_slash + 1;
                }
                if (rest == star_end) {
                    // '**' without slash: match anything including '/'
                    return true;
                }
                return false;
            }
            // single '*': match chars except '/'
            const rest = star_end;
            var t = ti;
            while (true) {
                if (globAt(pat, rest, text, t, depth + 1)) return true;
                if (t >= text.len or text[t] == '/') break;
                t += 1;
            }
            return false;
        }
        if (ti >= text.len) return false;
        if (pat[pi] == '?') {
            if (text[ti] == '/') return false;
            pi += 1;
            ti += 1;
        } else if (pat[pi] == '[') {
            if (text[ti] == '/') return false;
            var pnext = pi;
            if (!classMatch(pat, &pnext, text[ti])) return false;
            pi = pnext;
            ti += 1;
        } else {
            if (pat[pi] != text[ti]) return false;
            pi += 1;
            ti += 1;
        }
    }
    return ti == text.len;
}

fn relPath(root: []const u8, full: []const u8) []const u8 {
    if (std.mem.startsWith(u8, full, root) and full.len > root.len) {
        var s = full[root.len..];
        if (s.len > 0 and (s[0] == '/' or s[0] == '\\')) s = s[1..];
        return s;
    }
    return full;
}

pub const GrepResult = struct {
    content: []const u8,
    is_error: bool = false,
};

pub fn grep(a: Allocator, io: Io, env: *const std.process.Environ.Map, cwd: []const u8, input: json.Value) GrepResult {
    const pattern_text = json.str(input, "pattern");
    if (pattern_text.len == 0) return .{ .content = "pattern is required", .is_error = true };
    const literal = json.boolean(input, "literal");
    const ci = json.boolean(input, "ignore_case");
    const glob_filter = json.str(input, "glob");
    var pat_opt: ?regex.Pattern = null;
    defer if (pat_opt) |*p| p.deinit();
    if (!literal) {
        pat_opt = regex.Pattern.compile(a, pattern_text, ci) catch |e| switch (e) {
            error.InvalidPattern => return .{ .content = "invalid regular expression; simplify the pattern or set literal=true", .is_error = true },
            error.OutOfMemory => return .{ .content = "out of memory", .is_error = true },
        };
    }
    const p_arg = json.str(input, "path");
    const target = util.canonicalPath(a, io, env, cwd, if (p_arg.len > 0) p_arg else ".") catch return .{ .content = "out of memory", .is_error = true };
    var files: std.ArrayList([]const u8) = .empty;
    if (Io.Dir.cwd().statFile(io, target, .{})) |st| {
        if (st.kind == .directory) {
            var w: Walk = .{ .io = io, .a = a, .root = target };
            w.collect() catch {};
            files = w.files;
        } else {
            files.append(a, target) catch {};
        }
    } else |_| return .{ .content = "path not found", .is_error = true };
    std.mem.sort([]const u8, files.items, {}, util.lessThan);

    var out: std.ArrayList(u8) = .empty;
    var matches: usize = 0;
    var truncated = false;
    outer: for (files.items) |full| {
        const rel = relPath(target, full);
        if (glob_filter.len > 0) {
            var gm = false;
            const base = util.basename(rel);
            if (std.mem.eql(u8, rel, full)) {
                const rel_cwd = relPath(cwd, full);
                gm = globMatch(glob_filter, rel_cwd) or globMatch(glob_filter, full) or globMatch(glob_filter, base);
            } else {
                gm = globMatch(glob_filter, rel) or globMatch(glob_filter, base);
            }
            if (!gm) continue;
        }
        const st = Io.Dir.cwd().statFile(io, full, .{}) catch continue;
        if (st.kind != .file or st.size > max_file_bytes) continue;
        const data = Io.Dir.cwd().readFileAlloc(io, full, a, .limited(max_file_bytes)) catch continue;
        if (std.mem.findScalar(u8, data[0..@min(data.len, 8192)], 0) != null) continue;
        const display_rel = if (std.mem.eql(u8, rel, full)) rel else rel;
        var line_no: usize = 0;
        var it = std.mem.splitScalar(u8, data, '\n');
        while (it.next()) |raw_line| {
            line_no += 1;
            const line = std.mem.trimEnd(u8, raw_line, "\r");
            const hit = if (pat_opt) |p| p.matches(line) else blk: {
                if (ci) {
                    break :blk std.ascii.findIgnoreCase(line, pattern_text) != null;
                }
                break :blk std.mem.find(u8, line, pattern_text) != null;
            };
            if (!hit) continue;
            const clean = util.escapeInvalidUtf8(a, line) catch line;
            const shown = if (clean.len > 2000) util.cutUtf8(clean, 2000) else clean;
            out.print(a, "{s}:{d}:{s}\n", .{ display_rel, line_no, shown }) catch {};
            matches += 1;
            if (matches >= max_matches or out.items.len >= max_output_bytes) {
                truncated = true;
                break :outer;
            }
        }
    }
    if (matches == 0) return .{ .content = "no matches found" };
    if (truncated) out.appendSlice(a, "[results truncated; narrow the path/glob or refine the pattern]\n") catch {};
    return .{ .content = out.items };
}

pub fn glob(a: Allocator, io: Io, env: *const std.process.Environ.Map, cwd: []const u8, input: json.Value) GrepResult {
    const pattern = json.str(input, "pattern");
    if (pattern.len == 0) return .{ .content = "pattern is required", .is_error = true };
    const p_arg = json.str(input, "path");
    const target = util.canonicalPath(a, io, env, cwd, if (p_arg.len > 0) p_arg else ".") catch return .{ .content = "out of memory", .is_error = true };
    var w: Walk = .{ .io = io, .a = a, .root = target };
    w.collect() catch {};
    var matches: std.ArrayList([]const u8) = .empty;
    const has_slash = std.mem.findScalar(u8, pattern, '/') != null;
    for (w.files.items) |full| {
        const rel = relPath(target, full);
        const base = util.basename(rel);
        const ok = if (has_slash) globMatch(pattern, rel) else (globMatch(pattern, rel) or globMatch(pattern, base));
        if (ok) matches.append(a, rel) catch {};
    }
    std.mem.sort([]const u8, matches.items, {}, util.lessThan);
    var out: std.ArrayList(u8) = .empty;
    const limit = @min(matches.items.len, 500);
    for (matches.items[0..limit]) |m| out.print(a, "{s}\n", .{m}) catch {};
    if (matches.items.len == 0) return .{ .content = "no files matched" };
    if (matches.items.len > limit) out.print(a, "[{d} more files not shown]\n", .{matches.items.len - limit}) catch {};
    return .{ .content = out.items };
}

test "glob matching" {
    try std.testing.expect(globMatch("*.zig", "main.zig"));
    try std.testing.expect(!globMatch("*.zig", "src/main.zig"));
    try std.testing.expect(globMatch("**/*.zig", "src/main.zig"));
    try std.testing.expect(globMatch("**/*.zig", "main.zig"));
    try std.testing.expect(globMatch("src/**/t*.zig", "src/a/b/test_x.zig"));
    try std.testing.expect(globMatch("src/*.zig", "src/a.zig"));
    try std.testing.expect(!globMatch("src/*.zig", "src/a/b.zig"));
    try std.testing.expect(globMatch("a?c.txt", "abc.txt"));
    try std.testing.expect(globMatch("[a-c]*.md", "bnotes.md"));
}
