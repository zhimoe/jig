//! Secret redaction for tool output and audit details.
//! High-confidence token shapes plus values of secret-looking environment
//! variables are replaced with `[REDACTED]`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const util = @import("util.zig");

fn isTokenChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c == '.';
}

fn tokenPrefixLen(s: []const u8) ?usize {
    const prefixes = [_][]const u8{
        "sk-ant-",  "sk-proj-", "sk-",   "ghp_", "gho_", "ghu_", "ghs_",   "github_pat_",
        "xoxb-",    "xoxp-",    "xoxa-", "AIza", "AKIA", "ASIA", "glpat-", "hf_",
        "rk_live_", "pk_live_",
    };
    for (prefixes) |p| {
        if (std.mem.startsWith(u8, s, p)) return p.len;
    }
    return null;
}

fn redactOnce(a: Allocator, s: []const u8, secrets: []const []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        // Known secret values first.
        var matched_secret: ?usize = null;
        for (secrets) |sec| {
            if (sec.len >= 12 and std.mem.startsWith(u8, s[i..], sec)) {
                matched_secret = sec.len;
                break;
            }
        }
        if (matched_secret) |n| {
            try out.appendSlice(a, "[REDACTED]");
            i += n;
            continue;
        }
        // High-confidence token shapes at a boundary.
        const boundary = i == 0 or !isTokenChar(s[i - 1]);
        if (boundary) {
            if (tokenPrefixLen(s[i..])) |plen| {
                var j = i + plen;
                while (j < s.len and isTokenChar(s[j])) j += 1;
                const body_len = j - (i + plen);
                // Short lookalikes ("sk-test", "task-...") are not redacted.
                const min_body: usize = if (std.mem.startsWith(u8, s[i..], "sk-") and !std.mem.startsWith(u8, s[i..], "sk-ant-") and !std.mem.startsWith(u8, s[i..], "sk-proj-")) 20 else 12;
                if (body_len >= min_body) {
                    try out.appendSlice(a, "[REDACTED]");
                    i = j;
                    continue;
                }
            }
        }
        try out.append(a, s[i]);
        i += 1;
    }
    return out.toOwnedSlice(a);
}

/// Redacts token shapes and values of secret environment variables in `env`.
pub fn redact(a: Allocator, s: []const u8, env: ?*const std.process.Environ.Map) Allocator.Error![]const u8 {
    var secrets: std.ArrayList([]const u8) = .empty;
    defer secrets.deinit(a);
    if (env) |e| {
        var it = e.iterator();
        while (it.next()) |kv| {
            const name = kv.key_ptr.*;
            const val = kv.value_ptr.*;
            if (val.len < 12) continue;
            const upper_like = std.ascii.isUpper(name[0]) or (name.len > 3 and std.ascii.isUpper(name[3]));
            if (std.mem.find(u8, name, "KEY") != null or std.mem.find(u8, name, "TOKEN") != null or std.mem.find(u8, name, "SECRET") != null or std.mem.find(u8, name, "PASSWORD") != null) {
                if (upper_like) secrets.append(a, val) catch {};
            }
        }
    }
    return redactOnce(a, s, secrets.items);
}

test "redacts tokens and env secrets" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s = "key=sk-abcdefghijklmnopqrstuvwxyz012345 and normal sk-test text";
    const r = try redact(a, s, null);
    try std.testing.expect(std.mem.find(u8, r, "sk-abcdefghijklmnopqrstuvwxyz012345") == null);
    try std.testing.expect(std.mem.find(u8, r, "[REDACTED]") != null);
    try std.testing.expect(std.mem.find(u8, r, "sk-test") != null);
}
