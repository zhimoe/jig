//! Permission modes and path/command safety checks.
//! deny rules always apply; ask decisions go to the attached client.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const json = @import("../support/json.zig");
const util = @import("../support/util.zig");

pub const Mode = enum { ask, auto, plan, yolo };

pub fn parseMode(s: []const u8) ?Mode {
    if (std.mem.eql(u8, s, "ask")) return .ask;
    if (std.mem.eql(u8, s, "auto")) return .auto;
    if (std.mem.eql(u8, s, "plan")) return .plan;
    if (std.mem.eql(u8, s, "yolo") or std.mem.eql(u8, s, "full-access")) return .yolo;
    return null;
}

pub const Decision = enum { allow, ask, deny };

pub const Request = struct {
    mode: Mode,
    io: Io,
    env: *const std.process.Environ.Map,
    cwd: []const u8,
    agent_dir: []const u8 = "",
    tool: []const u8,
    input: json.Value,
};

fn isReadOnlyTool(tool: []const u8) bool {
    return std.mem.eql(u8, tool, "read") or std.mem.eql(u8, tool, "grep") or std.mem.eql(u8, tool, "glob") or
        std.mem.eql(u8, tool, "skill") or std.mem.eql(u8, tool, "tool_search") or std.mem.eql(u8, tool, "todo") or
        std.mem.eql(u8, tool, "web_search") or std.mem.eql(u8, tool, "web_fetch");
}

fn hasPathPrefix(path: []const u8, root: []const u8) bool {
    if (root.len == 0) return false;
    if (!std.mem.startsWith(u8, path, root)) return false;
    if (path.len == root.len) return true;
    return path[root.len] == '/' or path[root.len] == '\\';
}

fn isProtectedPath(a: Allocator, io: Io, env: *const std.process.Environ.Map, agent_dir: []const u8, abs: []const u8) bool {
    _ = io;
    const home = util.homeDir(env);
    if (home.len > 0) {
        const protected = [_][]const u8{ ".ssh", ".aws", ".gnupg", ".kube", ".config/gcloud", ".netrc" };
        for (protected) |rel| {
            const root = util.join(a, &.{ home, rel }) catch continue;
            if (hasPathPrefix(abs, root)) return true;
        }
        const rc = util.join(a, &.{ home, ".netrc" }) catch "";
        if (rc.len > 0 and std.mem.eql(u8, abs, rc)) return true;
    }
    if (agent_dir.len > 0) {
        const auth = util.join(a, &.{ agent_dir, "auth.json" }) catch "";
        if (auth.len > 0 and std.mem.eql(u8, abs, auth)) return true;
        const creds = util.join(a, &.{ agent_dir, "credentials.json" }) catch "";
        if (creds.len > 0 and std.mem.eql(u8, abs, creds)) return true;
    }
    return false;
}

pub fn dangerousCommand(cmd: []const u8) bool {
    const patterns = [_][]const u8{
        "rm -rf /",    "rm -fr /", "rm -rf --no-preserve-root", ":(){", "mkfs.",    "mkfs ",
        "dd if=",      "shutdown", "reboot",                    "halt", "poweroff", "> /dev/sd",
        "> /dev/disk",
    };
    for (patterns) |p| {
        if (std.mem.find(u8, cmd, p)) |idx| {
            // "dd if=" alone is only dangerous when writing to a device.
            if (std.mem.eql(u8, p, "dd if=") and std.mem.find(u8, cmd, " of=/dev/") == null) continue;
            _ = idx;
            return true;
        }
    }
    return std.mem.find(u8, cmd, "rm -rf / ") != null;
}

fn affectsPaths(a: Allocator, io: Io, env: *const std.process.Environ.Map, cwd: []const u8, agent_dir: []const u8, tool: []const u8, input: json.Value) ?bool {
    // Returns true when the tool mutates a path outside workspace (asking),
    // null when the call is safe/within the workspace.
    if (std.mem.eql(u8, tool, "write") or std.mem.eql(u8, tool, "edit")) {
        const p = json.str(input, "path");
        if (p.len == 0) return null;
        const abs = util.canonicalPath(a, io, env, cwd, p) catch return false;
        if (isProtectedPath(a, io, env, agent_dir, abs)) return true; // treated as deny below
        if (!hasPathPrefix(abs, cwd)) return true;
    }
    return null;
}

/// Decides whether `req` may run without asking the user.
pub fn authorize(a: Allocator, req: Request) Decision {
    if (isReadOnlyTool(req.tool)) return .allow;
    if (std.mem.eql(u8, req.tool, "write") or std.mem.eql(u8, req.tool, "edit")) {
        const p = json.str(req.input, "path");
        if (p.len > 0) {
            if (util.canonicalPath(a, req.io, req.env, req.cwd, p)) |abs| {
                if (isProtectedPath(a, req.io, req.env, req.agent_dir, abs)) return .deny;
            } else |_| {}
        }
    }
    if (std.mem.eql(u8, req.tool, "bash")) {
        const cmd = json.str(req.input, "command");
        if (dangerousCommand(cmd)) return .deny;
    }
    if (req.mode == .plan) {
        if (std.mem.eql(u8, req.tool, "bash") or std.mem.eql(u8, req.tool, "write") or std.mem.eql(u8, req.tool, "edit")) return .deny;
        return .ask;
    }
    if (req.mode == .yolo) return .allow;
    if (req.mode == .auto) {
        if (affectsPaths(a, req.io, req.env, req.cwd, req.agent_dir, req.tool, req.input)) |outside| {
            if (outside) {
                if (std.mem.eql(u8, req.tool, "write") or std.mem.eql(u8, req.tool, "edit")) return .ask;
            }
        }
        if (std.mem.eql(u8, req.tool, "bash")) {
            const cmd = json.str(req.input, "command");
            // Commands that explicitly write outside the workspace need review.
            if (std.mem.find(u8, cmd, "sudo ") != null) return .ask;
        }
        return .allow;
    }
    // ask mode
    if (std.mem.eql(u8, req.tool, "bash") or std.mem.eql(u8, req.tool, "write") or std.mem.eql(u8, req.tool, "edit")) return .ask;
    return .ask;
}

test "policy modes" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var threaded: Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var env = std.process.Environ.Map.init(a);
    const read_input = try json.parse(a, "{\"path\":\"x\"}");
    try std.testing.expectEqual(Decision.allow, authorize(a, .{ .mode = .ask, .io = io, .env = &env, .cwd = "/w", .tool = "read", .input = read_input }));
    const rm_input = try json.parse(a, "{\"command\":\"rm -rf /\"}");
    try std.testing.expectEqual(Decision.deny, authorize(a, .{ .mode = .yolo, .io = io, .env = &env, .cwd = "/w", .tool = "bash", .input = rm_input }));
    const write_out = try json.parse(a, "{\"path\":\"/etc/passwd\",\"content\":\"x\"}");
    try std.testing.expectEqual(Decision.ask, authorize(a, .{ .mode = .auto, .io = io, .env = &env, .cwd = "/w", .tool = "write", .input = write_out }));
    try std.testing.expectEqual(Decision.allow, authorize(a, .{ .mode = .yolo, .io = io, .env = &env, .cwd = "/w", .tool = "write", .input = write_out }));
}
