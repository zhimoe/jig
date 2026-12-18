//! OS sandbox plane. Shell commands can re-execute
//! this binary as `jig __sandbox <policy> -- cmd...`. The helper confines
//! itself (Landlock on Linux, Seatbelt sandbox-exec on macOS) and then execs
//! the real command, so every descendant inherits the restriction.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const util = @import("../support/util.zig");

const os_tag = builtin.target.os.tag;

pub const Mode = enum { off, read_only, workspace_write };

/// Network policy for sandboxed shell commands. `auto` keeps the historical
/// default: `read-only` denies outbound network, `workspace-write` allows it.
pub const Net = enum { auto, on, off };

pub fn parseMode(s: []const u8) Mode {
    if (std.mem.eql(u8, s, "read-only") or std.mem.eql(u8, s, "read_only")) return .read_only;
    if (std.mem.eql(u8, s, "workspace-write") or std.mem.eql(u8, s, "workspace_write")) return .workspace_write;
    return .off;
}

pub fn parseNet(s: []const u8) Net {
    const t = std.mem.trim(u8, s, " \t\r\n");
    if (std.mem.eql(u8, t, "on") or std.mem.eql(u8, t, "true") or std.mem.eql(u8, t, "1")) return .on;
    if (std.mem.eql(u8, t, "off") or std.mem.eql(u8, t, "false") or std.mem.eql(u8, t, "0")) return .off;
    return .auto;
}

pub fn networkEnabled(mode: Mode, policy: Net) bool {
    return switch (policy) {
        .on => true,
        .off => false,
        .auto => mode != .read_only,
    };
}

/// Effective sandbox mode for a permission mode when the user did not pass
/// `--sandbox`. `auto` defaults to OS-enforced `workspace-write` wherever a
/// backend exists; `yolo` defaults to off; an explicit flag always wins.
pub fn defaultForMode(mode: []const u8, explicit: []const u8) []const u8 {
    if (explicit.len > 0) return explicit;
    if (std.mem.eql(u8, mode, "auto") and available()) return "workspace-write";
    return "off";
}

pub const Policy = struct {
    write_roots: []const []const u8,
    network: bool = true,
    require: bool = false,
    /// macOS per-user temp dir where `/usr/bin/mktemp` creates `tmp.*` entries.
    /// Granted via a narrow Seatbelt regex instead of a full write root so
    /// sibling directories under the shared temp dir stay protected.
    mktemp_root: []const u8 = "",
};

pub fn available() bool {
    return switch (os_tag) {
        .linux => landlock.abi() >= 1,
        .macos => seatbelt.present(),
        else => false,
    };
}

pub fn describe(buf: []u8) []const u8 {
    return switch (os_tag) {
        .linux => blk: {
            const abi = landlock.abi();
            if (abi == 0) break :blk "none (Landlock unavailable)";
            break :blk std.mem.print(buf, "Landlock ABI v{d}", .{abi}) catch "Landlock";
        },
        .macos => if (seatbelt.present()) "Seatbelt (sandbox-exec)" else "none",
        else => "none (unsupported OS)",
    };
}

extern "c" fn confstr(name: c_int, buf: [*]u8, len: usize) usize;

/// Per-user temporary root on macOS. `/usr/bin/mktemp` ignores `$TMPDIR` and
/// uses this directory, so sandboxed shell tools need write access to it.
fn darwinUserTempDir(a: Allocator, io: Io, env: *const std.process.Environ.Map, cwd: []const u8) ?[]const u8 {
    if (comptime os_tag == .macos) {
        var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const n = confstr(65537, buf[0..].ptr, buf.len);
        if (n > 1 and n <= buf.len) {
            const raw = std.mem.trimEnd(u8, buf[0..n], "\x00");
            if (raw.len > 0) return util.canonicalPath(a, io, env, cwd, raw) catch raw;
        }
    }
    return null;
}

fn pathWithin(child_in: []const u8, parent_in: []const u8) bool {
    if (child_in.len == 0 or parent_in.len == 0) return false;
    var child = child_in;
    while (child.len > 1 and (child[child.len - 1] == '/' or child[child.len - 1] == '\\')) child = child[0 .. child.len - 1];
    var parent = parent_in;
    while (parent.len > 1 and (parent[parent.len - 1] == '/' or parent[parent.len - 1] == '\\')) parent = parent[0 .. parent.len - 1];
    if (!std.mem.startsWith(u8, child, parent)) return false;
    if (child.len == parent.len) return true;
    return child[parent.len] == '/' or child[parent.len] == '\\';
}

/// A temp root that contains (or equals) the workspace must not be added as a
/// write root: it would re-authorize every sibling of the workspace, allowing
/// escapes like `../escape.txt` whenever the workspace lives under TMPDIR.
fn tempRootAllowed(ws: []const u8, root: []const u8) bool {
    return !pathWithin(ws, root);
}

/// Wraps `argv` in the sandbox helper for `mode`. On platforms without a
/// backend the command runs unchanged (use --sandbox require? not offered).
pub fn wrap(a: Allocator, io: Io, env: *const std.process.Environ.Map, self_exe: []const u8, cwd: []const u8, mode: Mode, net_policy: Net, argv: []const []const u8) Allocator.Error![]const []const u8 {
    if (mode == .off or self_exe.len == 0) return argv;
    var roots: std.ArrayList([]const u8) = .empty;
    const real_cwd = util.canonicalPath(a, io, env, cwd, cwd) catch cwd;
    // Canonicalize roots: Seatbelt matches resolved paths (/private/var vs /var),
    // and trailing slashes in $TMPDIR break `(subpath ...)`.
    const tmp = util.canonicalPath(a, io, env, cwd, util.tempDir(env)) catch util.tempDir(env);
    if (tempRootAllowed(real_cwd, tmp)) try roots.append(a, tmp);
    var mktemp_root: []const u8 = "";
    if (comptime os_tag == .macos) {
        if (darwinUserTempDir(a, io, env, cwd)) |sys_tmp| {
            // Never add the whole user temp dir as a write root: if the
            // workspace lives under it, that would re-authorize sibling
            // directories and allow escapes like `../escape.txt`. Instead
            // grant only the `tmp.*` entries mktemp creates. When TMPDIR is
            // already the full temp dir root (workspace elsewhere), the
            // broad root already covers mktemp and no narrow rule is needed.
            var sys_is_root = false;
            for (roots.items) |r| {
                if (std.mem.eql(u8, r, sys_tmp)) {
                    sys_is_root = true;
                    break;
                }
            }
            if (!sys_is_root) mktemp_root = sys_tmp;
        }
    }
    const net = networkEnabled(mode, net_policy);
    switch (mode) {
        .off => return argv,
        .read_only => {},
        .workspace_write => {
            try roots.append(a, real_cwd);
        },
    }
    var out: std.ArrayList([]const u8) = .empty;
    try out.appendSlice(a, &.{ self_exe, "__sandbox" });
    for (roots.items) |r| try out.appendSlice(a, &.{ "--write", r });
    if (mktemp_root.len > 0) try out.appendSlice(a, &.{ "--mktemp", mktemp_root });
    try out.appendSlice(a, &.{ "--net", if (net) "on" else "off", "--" });
    try out.appendSlice(a, argv);
    return out.items;
}

/// Entry point for `jig __sandbox ...`. Returns an exit code only on failure.
pub fn helperMain(a: Allocator, io: Io, args_in: []const []const u8) u8 {
    var roots: std.ArrayList([]const u8) = .empty;
    var pol: Policy = .{ .write_roots = &.{}, .network = true, .require = false };
    var i: usize = 0;
    while (i < args_in.len) {
        const arg = args_in[i];
        if (std.mem.eql(u8, arg, "--")) {
            i += 1;
            break;
        }
        if (std.mem.eql(u8, arg, "--write")) {
            if (i + 1 < args_in.len) roots.append(a, args_in[i + 1]) catch return 1;
            i += 2;
        } else if (std.mem.eql(u8, arg, "--mktemp")) {
            if (i + 1 < args_in.len) pol.mktemp_root = args_in[i + 1];
            i += 2;
        } else if (std.mem.eql(u8, arg, "--net")) {
            pol.network = i + 1 < args_in.len and std.mem.eql(u8, args_in[i + 1], "on");
            i += 2;
        } else if (std.mem.eql(u8, arg, "--require")) {
            pol.require = true;
            i += 1;
        } else {
            std.debug.print("jig __sandbox: unknown flag {s}\n", .{arg});
            return 2;
        }
    }
    pol.write_roots = roots.items;
    const cmd = args_in[i..];
    if (cmd.len == 0) {
        std.debug.print("jig __sandbox: missing command\n", .{});
        return 2;
    }
    const err = switch (os_tag) {
        .linux => landlock.applyAndExec(a, io, pol, cmd),
        .macos => seatbelt.applyAndExec(a, io, pol, cmd),
        else => execArgv(a, io, cmd),
    };
    std.debug.print("jig sandbox: {s}\n", .{err});
    return 126;
}

fn execArgv(a: Allocator, io: Io, cmd: []const []const u8) []const u8 {
    const err = std.process.replace(io, .{ .argv = cmd });
    return a.print("exec {s} failed: {s}", .{ cmd[0], @errorName(err) }) catch "exec failed";
}

// ---- Linux: Landlock --------------------------------------------------------------
// Reads stay unrestricted; every write-class right is handled by the ruleset
// and granted only beneath the declared roots (plus /dev for terminals and
// /dev/null). With network off (ABI >= 4) every TCP bind/connect is denied.
// The helper also calls setsid() so the kernel can kill the whole process
// group on timeout.

const landlock = if (os_tag == .linux) struct {
    const linux = std.os.linux;

    const create_ruleset_version = 1;
    const rule_path_beneath = 1;

    const fs_write_file: u64 = 1 << 1;
    const fs_remove_dir: u64 = 1 << 4;
    const fs_remove_file: u64 = 1 << 5;
    const fs_make_char: u64 = 1 << 6;
    const fs_make_dir: u64 = 1 << 7;
    const fs_make_reg: u64 = 1 << 8;
    const fs_make_sock: u64 = 1 << 9;
    const fs_make_fifo: u64 = 1 << 10;
    const fs_make_block: u64 = 1 << 11;
    const fs_make_sym: u64 = 1 << 12;
    const fs_refer: u64 = 1 << 13; // ABI 2
    const fs_truncate: u64 = 1 << 14; // ABI 3
    const net_bind_tcp: u64 = 1 << 0; // ABI 4
    const net_connect_tcp: u64 = 1 << 1;

    const RulesetAttr = extern struct {
        handled_access_fs: u64,
        handled_access_net: u64,
    };

    const PathBeneathAttr = extern struct {
        allowed_access: u64 align(1),
        parent_fd: i32 align(1),
    };

    fn abi() u32 {
        const r = linux.syscall3(.landlock_create_ruleset, 0, 0, create_ruleset_version);
        const signed: isize = @bitCast(r);
        return if (signed > 0) @intCast(signed) else 0;
    }

    fn applyAndExec(a: Allocator, io: Io, pol: Policy, cmd: []const []const u8) []const u8 {
        _ = std.c.setsid();
        const v = abi();
        if (v == 0) {
            if (pol.require) return "Landlock is not available and sandbox=require";
        } else if (restrict(a, pol, v)) |err| {
            if (pol.require) return err;
            std.debug.print("jig sandbox: warning: {s}; continuing unconfined\n", .{err});
        }
        return execArgv(a, io, cmd);
    }

    /// Returns an error message, or null on success.
    fn restrict(a: Allocator, pol: Policy, v: u32) ?[]const u8 {
        var write_rights = fs_write_file | fs_remove_dir | fs_remove_file | fs_make_char | fs_make_dir |
            fs_make_reg | fs_make_sock | fs_make_fifo | fs_make_block | fs_make_sym;
        if (v >= 2) write_rights |= fs_refer;
        if (v >= 3) write_rights |= fs_truncate;

        var attr: RulesetAttr = .{ .handled_access_fs = write_rights, .handled_access_net = 0 };
        // ABI 1-3 only know handled_access_fs
        var attr_size: usize = @sizeOf(u64);
        if (v >= 4) {
            attr_size = @sizeOf(RulesetAttr);
            if (!pol.network) attr.handled_access_net = net_bind_tcp | net_connect_tcp;
        }
        const rfd_raw = linux.syscall3(.landlock_create_ruleset, @intFromPtr(&attr), attr_size, 0);
        const rfd: isize = @bitCast(rfd_raw);
        if (rfd < 0) return a.print("landlock_create_ruleset: errno {d}", .{-rfd}) catch "landlock_create_ruleset failed";
        defer _ = linux.close(@intCast(rfd));

        for (pol.write_roots) |root| addRule(a, rfd, root, write_rights);
        // Terminals, /dev/null, /dev/shm.
        addRule(a, rfd, "/dev", fs_write_file | (if (v >= 3) fs_truncate else 0));
        addRule(a, rfd, "/dev/shm", write_rights);

        const PR_SET_NO_NEW_PRIVS = 38;
        if (linux.prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) != 0) return "prctl(PR_SET_NO_NEW_PRIVS) failed";
        const r: isize = @bitCast(linux.syscall2(.landlock_restrict_self, @intCast(rfd), 0));
        if (r < 0) return a.print("landlock_restrict_self: errno {d}", .{-r}) catch "landlock_restrict_self failed";
        return null;
    }

    fn addRule(a: Allocator, rfd: isize, path: []const u8, rights: u64) void {
        const z = a.dupeSentinel(u8, path, 0) catch return;
        const fd = std.c.open(z.ptr, .{ .CLOEXEC = true, .PATH = true });
        if (fd < 0) return;
        defer _ = std.c.close(fd);
        const pb: PathBeneathAttr = .{ .allowed_access = rights, .parent_fd = fd };
        _ = linux.syscall4(.landlock_add_rule, @intCast(rfd), rule_path_beneath, @intFromPtr(&pb), 0);
    }
} else struct {
    fn abi() u32 {
        return 0;
    }
};

// ---- macOS: Seatbelt ----------------------------------------------------------------
// /usr/bin/sandbox-exec: allow everything, then deny file writes outside the
// declared roots (and network when disabled). Written against the documented
// SBPL profile language; not yet exercised in CI.

const seatbelt = struct {
    fn present() bool {
        if (!os_tag.isDarwin()) return false;
        return std.c.access("/usr/bin/sandbox-exec", 1) == 0;
    }

    fn applyAndExec(a: Allocator, io: Io, pol: Policy, cmd: []const []const u8) []const u8 {
        _ = std.c.setsid();
        if (!present()) {
            if (pol.require) return "sandbox-exec not found and sandbox=require";
            return execArgv(a, io, cmd);
        }
        var b: std.ArrayList(u8) = .empty;
        b.appendSlice(a, "(version 1)\n(allow default)\n(deny file-write*)\n(allow file-write*\n") catch return "out of memory";
        for (pol.write_roots) |r| b.print(a, "  (subpath \"{s}\")\n", .{r}) catch return "out of memory";
        if (pol.mktemp_root.len > 0) {
            b.appendSlice(a, "  (regex #\"^") catch return "out of memory";
            for (pol.mktemp_root) |ch| {
                if (std.mem.findScalar(u8, ".^$*+?()[]{}|\\", ch) != null) b.append(a, '\\') catch return "out of memory";
                b.append(a, ch) catch return "out of memory";
            }
            b.appendSlice(a, "/tmp\\.[^/]+(/|$)\")\n") catch return "out of memory";
        }
        b.appendSlice(a, "  (literal \"/dev/null\") (regex #\"^/dev/tty\") (regex #\"^/dev/fd/\"))\n") catch return "out of memory";
        if (!pol.network) b.appendSlice(a, "(deny network-outbound (remote ip))\n") catch return "out of memory";
        var argv: std.ArrayList([]const u8) = .empty;
        argv.appendSlice(a, &.{ "/usr/bin/sandbox-exec", "-p", b.items }) catch return "out of memory";
        argv.appendSlice(a, cmd) catch return "out of memory";
        return execArgv(a, io, argv.items);
    }
};

test "sandbox wrap includes workspace and temp roots" {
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
    const tmpdir = try util.join(a, &.{ root, "tmp" });
    try Io.Dir.cwd().createDirPath(io, tmpdir);
    var env = std.process.Environ.Map.init(a);
    try env.put("TMPDIR", tmpdir);

    const argv = try wrap(a, io, &env, "/bin/true", ws, .workspace_write, .auto, &.{"echo hi"});
    var writes: usize = 0;
    var saw_ws = false;
    var saw_tmp = false;
    var i: usize = 2; // skip exe and __sandbox
    while (i < argv.len) : (i += 1) {
        if (std.mem.eql(u8, argv[i], "--write") and i + 1 < argv.len) {
            writes += 1;
            i += 1;
            if (std.mem.eql(u8, argv[i], ws)) saw_ws = true;
            if (std.mem.eql(u8, argv[i], tmpdir)) saw_tmp = true;
        }
    }
    try std.testing.expect(saw_ws and saw_tmp);
    var saw_mktemp = false;
    var mi: usize = 2;
    while (mi < argv.len) : (mi += 1) {
        if (std.mem.eql(u8, argv[mi], "--write") and mi + 1 < argv.len) {
            mi += 1;
            if (std.mem.eql(u8, argv[mi], darwinUserTempDir(a, io, &env, ws) orelse "")) {
                return error.TestUnexpectedResult;
            }
        } else if (std.mem.eql(u8, argv[mi], "--mktemp") and mi + 1 < argv.len) {
            saw_mktemp = true;
            mi += 1;
        }
    }
    if (comptime os_tag == .macos) {
        try std.testing.expectEqual(@as(usize, 2), writes);
        try std.testing.expect(darwinUserTempDir(a, io, &env, ws) != null);
        try std.testing.expect(saw_mktemp);
    } else {
        try std.testing.expectEqual(@as(usize, 2), writes);
        try std.testing.expect(!saw_mktemp);
    }

    // A temp root that is an ancestor of the workspace must be skipped so
    // sibling directories (for example `../escape.txt`) stay denied.
    const ancestor_tmp = try util.join(a, &.{ root, "ancestor" });
    const nested_ws = try util.join(a, &.{ ancestor_tmp, "ws" });
    try Io.Dir.cwd().createDirPath(io, nested_ws);
    var env2 = std.process.Environ.Map.init(a);
    try env2.put("TMPDIR", ancestor_tmp);
    const argv2 = try wrap(a, io, &env2, "/bin/true", nested_ws, .workspace_write, .auto, &.{"true"});
    var ai: usize = 2;
    while (ai < argv2.len) : (ai += 1) {
        if (std.mem.eql(u8, argv2[ai], "--write") and ai + 1 < argv2.len) {
            ai += 1;
            if (std.mem.eql(u8, argv2[ai], ancestor_tmp)) {
                return error.TestUnexpectedResult;
            }
        }
    }
    try std.testing.expect(!tempRootAllowed(nested_ws, ancestor_tmp));
    try std.testing.expect(tempRootAllowed(nested_ws, ws));
}

test "sandbox network policy defaults and overrides" {
    try std.testing.expectEqual(Net.auto, parseNet(""));
    try std.testing.expectEqual(Net.on, parseNet("on"));
    try std.testing.expectEqual(Net.on, parseNet("true"));
    try std.testing.expectEqual(Net.off, parseNet("off"));
    try std.testing.expectEqual(Net.off, parseNet("0"));
    try std.testing.expect(!networkEnabled(.read_only, .auto));
    try std.testing.expect(networkEnabled(.workspace_write, .auto));
    try std.testing.expect(!networkEnabled(.workspace_write, .off));
    try std.testing.expect(networkEnabled(.read_only, .on));
    try std.testing.expectEqual(Mode.read_only, parseMode("read-only"));
    try std.testing.expectEqual(Mode.workspace_write, parseMode("workspace-write"));
    try std.testing.expectEqual(Mode.off, parseMode("bogus"));
}
