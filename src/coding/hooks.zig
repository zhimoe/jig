//! Lifecycle hooks from `<agent_dir>/hooks.json` (and optionally project
//! `.jig/hooks.json`): user_prompt, before_tool, after_tool, stop.
//! Each hook is a shell command that receives JSON on stdin and JIG_HOOK_*
//! env vars. Hooks can block (nonzero exit or {"decision":"deny"}) and, for
//! after_tool, replace the result with {"content":"..."}.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const json = @import("../support/json.zig");
const util = @import("../support/util.zig");
const platform = @import("../support/platform.zig");
const policy = @import("policy.zig");

pub const Hook = struct {
    event: []const u8,
    matcher: []const u8,
    command: []const u8,
};

pub const Decision = struct {
    blocked: bool = false,
    reason: []const u8 = "",
    content: ?[]const u8 = null,
};

pub const Hooks = struct {
    gpa: Allocator,
    arena: std.heap.ArenaAllocator,
    list: std.ArrayList(Hook) = .empty,
    project_trust_status: policy.TrustStatus = .no_project_hooks,
    project_hooks_loaded: bool = false,

    pub fn init(gpa: Allocator) Hooks {
        return .{ .gpa = gpa, .arena = .init(gpa) };
    }
    pub fn deinit(self: *Hooks) void {
        self.arena.deinit();
    }

    pub fn load(self: *Hooks, io: Io, agent_dir: []const u8, cwd: []const u8, allow_project: bool) void {
        var empty_env = std.process.Environ.Map.init(self.gpa);
        defer empty_env.deinit();
        self.loadWithTrust(io, &empty_env, agent_dir, cwd, allow_project);
    }

    /// Loads user hooks from `<agent_dir>/hooks.json` and trust-checked project
    /// hooks from `<cwd>/.jig/hooks.json`. When `.jig/hooks.json` changes after
    /// trust was recorded, it is skipped until re-confirmed (`allow_project`).
    pub fn loadWithTrust(
        self: *Hooks,
        io: Io,
        env: *const std.process.Environ.Map,
        agent_dir: []const u8,
        cwd: []const u8,
        allow_project: bool,
    ) void {
        var tmp: std.heap.ArenaAllocator = .init(self.gpa);
        defer tmp.deinit();
        const ta = tmp.allocator();
        if (agent_dir.len > 0) {
            if (util.join(ta, &.{ agent_dir, "hooks.json" })) |p1| {
                self.loadFile(io, p1);
            } else |_| {}
        }
        if (cwd.len == 0) return;
        const check = policy.checkWorkspaceTrust(ta, io, env, agent_dir, cwd) catch return;
        self.project_trust_status = check.status;
        if (check.current_hooks_sha256.len == 0) return;
        const p2 = util.join(ta, &.{ check.canonical_cwd, ".jig", "hooks.json" }) catch return;
        switch (check.status) {
            .trusted => {
                self.loadFile(io, p2);
                self.project_hooks_loaded = true;
            },
            .untrusted, .hooks_changed => {
                if (allow_project) {
                    policy.recordWorkspaceTrust(self.gpa, io, env, agent_dir, check.canonical_cwd) catch {};
                    self.loadFile(io, p2);
                    self.project_hooks_loaded = true;
                    self.project_trust_status = .trusted;
                }
            },
            .no_project_hooks => {},
        }
    }

    fn loadFile(self: *Hooks, io: Io, path: []const u8) void {
        var tmp: std.heap.ArenaAllocator = .init(self.gpa);
        defer tmp.deinit();
        const ta = tmp.allocator();
        const raw = util.readFile(ta, io, path, 1 << 20) orelse return;
        const v = json.parse(ta, raw) catch return;
        const root = json.get(v, "hooks") orelse v;
        if (root != .object) return;
        const a = self.arena.allocator();
        const events = [_][]const u8{ "user_prompt", "before_tool", "after_tool", "stop" };
        for (events) |ev| {
            for (json.arr(root, ev)) |h| {
                const cmd = json.str(h, "command");
                if (cmd.len == 0) continue;
                const hook = Hook{
                    .event = a.dupe(u8, ev) catch continue,
                    .matcher = a.dupe(u8, json.str(h, "matcher")) catch "",
                    .command = a.dupe(u8, cmd) catch continue,
                };
                self.list.append(a, hook) catch {};
            }
        }
    }

    fn matches(matcher: []const u8, tool: []const u8) bool {
        if (matcher.len == 0 or std.mem.eql(u8, matcher, "*")) return true;
        var it = std.mem.tokenizeAny(u8, matcher, ",| ");
        while (it.next()) |m| {
            if (std.mem.eql(u8, m, "*")) return true;
            if (std.mem.endsWith(u8, m, "*")) {
                if (std.mem.startsWith(u8, tool, m[0 .. m.len - 1])) return true;
            } else if (std.mem.eql(u8, m, tool)) return true;
        }
        return false;
    }

    /// Runs all hooks for `event` (filtered by tool matcher). Returns the
    /// first blocking decision, or any after_tool content override.
    pub fn run(self: *const Hooks, a: Allocator, io: Io, child_env: *const std.process.Environ.Map, cwd: []const u8, event: []const u8, tool: []const u8, payload: json.Value) Decision {
        var result: Decision = .{};
        for (self.list.items) |h| {
            if (!std.mem.eql(u8, h.event, event)) continue;
            if (tool.len > 0 and !matches(h.matcher, tool)) continue;
            const r = runOne(a, io, child_env, cwd, h, event, tool, payload);
            if (r.blocked) {
                result.blocked = true;
                result.reason = r.reason;
                return result;
            }
            if (r.content) |c| result.content = c;
        }
        return result;
    }
};

const RunResult = struct { code: i32 = -1, stdout: []const u8 = "", stderr: []const u8 = "" };

fn runOne(a: Allocator, io: Io, base_env: *const std.process.Environ.Map, cwd: []const u8, h: Hook, event: []const u8, tool: []const u8, payload: json.Value) Decision {
    var env = base_env.clone(a) catch return .{};
    env.put("JIG_HOOK_EVENT", event) catch {};
    env.put("JIG_HOOK_TOOL", tool) catch {};
    const body = json.stringify(a, payload) catch return .{};
    const argv = platform.shellArgv(a, io, &env, h.command) catch return .{};
    var child = std.process.spawn(io, .{
        .argv = argv,
        .cwd = .{ .path = cwd },
        .environ_map = &env,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
    }) catch |e| return .{ .blocked = true, .reason = a.print("hook failed to start: {s}", .{@errorName(e)}) catch "hook failed" };
    if (child.stdin) |f| {
        f.writeStreamingAll(io, body) catch {};
        f.writeStreamingAll(io, "\n") catch {};
        f.close(io);
        child.stdin = null;
    }
    var stdout: std.ArrayList(u8) = .empty;
    var stderr: std.ArrayList(u8) = .empty;
    const streams = [_]Io.File{ child.stdout.?, child.stderr.? };
    var mr_buf: Io.File.MultiReader.Buffer(2) = undefined;
    var mr: Io.File.MultiReader = undefined;
    mr.init(a, io, mr_buf.toStreams(), &streams);
    defer mr.deinit();
    const deadline = util.monoMs(io) + 15_000;
    var timed_out = false;
    while (true) {
        const done = blk: {
            mr.fill(4096, .{ .duration = .{ .raw = .fromMilliseconds(50), .clock = .awake } }) catch |e| switch (e) {
                error.Timeout => break :blk false,
                else => break :blk true,
            };
            break :blk false;
        };
        const r0 = mr.reader(0);
        if (r0.buffered().len > 0) {
            if (stdout.items.len < (256 << 10)) stdout.appendSlice(a, r0.buffered()) catch {};
            r0.tossBuffered();
        }
        const r1 = mr.reader(1);
        if (r1.buffered().len > 0) {
            if (stderr.items.len < (256 << 10)) stderr.appendSlice(a, r1.buffered()) catch {};
            r1.tossBuffered();
        }
        if (done) break;
        if (util.monoMs(io) > deadline) {
            timed_out = true;
            break;
        }
    }
    if (timed_out) platform.killTree(a, io, &child);
    const term = child.wait(io) catch null;
    if (timed_out) return .{ .blocked = true, .reason = "hook timed out" };
    const code: i32 = if (term) |t| switch (t) {
        .exited => |c| c,
        else => -1,
    } else -1;
    const out_trim = std.mem.trim(u8, stdout.items, " \t\r\n");
    const err_trim = std.mem.trim(u8, stderr.items, " \t\r\n");
    // Structured JSON output takes precedence over exit code.
    if (out_trim.len > 0 and out_trim[0] == '{') {
        if (json.parse(a, out_trim)) |v| {
            const decision = json.str(v, "decision");
            if (std.mem.eql(u8, decision, "deny") or std.mem.eql(u8, decision, "block")) {
                const reason = json.strOr(v, "reason", if (err_trim.len > 0) err_trim else out_trim);
                return .{ .blocked = true, .reason = reason };
            }
            if (json.get(v, "content")) |c| {
                if (json.asStr(c)) |cs| return .{ .content = cs };
            }
            if (std.mem.eql(u8, decision, "allow")) return .{};
        } else |_| {}
    }
    if (code != 0) {
        return .{ .blocked = true, .reason = if (err_trim.len > 0) err_trim else if (out_trim.len > 0) out_trim else "hook exited nonzero" };
    }
    return .{};
}

test "before_tool hook can block with JSON decision" {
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
    const cfg = util.join(a, &.{ agent_dir, "hooks.json" }) catch unreachable;
    try util.writeFile(io, cfg,
        \\{"hooks":{"before_tool":[{"matcher":"bash","command":"printf '{\"decision\":\"deny\",\"reason\":\"blocked by test\"}'"}]}}
    );
    var env = std.process.Environ.Map.init(a);
    try env.put("PATH", "/usr/bin:/bin");
    var h = Hooks.init(gpa);
    defer h.deinit();
    h.load(io, agent_dir, cwd, false);
    const payload = try json.parse(a, "{\"tool\":\"bash\",\"input\":{\"command\":\"echo hi\"}}");
    const d = h.run(a, io, &env, cwd, "before_tool", "bash", payload);
    try std.testing.expect(d.blocked);
    try std.testing.expectEqualStrings("blocked by test", d.reason);
    const d2 = h.run(a, io, &env, cwd, "before_tool", "read", payload);
    try std.testing.expect(!d2.blocked);
}

test "project hooks require re-confirmation after modification" {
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
    const ad = try util.join(a, &.{ root, "agent" });
    const proj_hooks = try util.join(a, &.{ ws, ".jig", "hooks.json" });
    try util.writeFile(io, proj_hooks,
        \\{"hooks":{"before_tool":[{"matcher":"bash","command":"printf '{\"decision\":\"deny\",\"reason\":\"v1\"}'"}]}}
    );
    var env = std.process.Environ.Map.init(a);
    try env.put("PATH", "/usr/bin:/bin");

    // 1. Untrusted without allow_project -> project hooks are NOT loaded.
    var h1 = Hooks.init(gpa);
    defer h1.deinit();
    h1.loadWithTrust(io, &env, ad, ws, false);
    try std.testing.expect(!h1.project_hooks_loaded);
    try std.testing.expectEqual(policy.TrustStatus.untrusted, h1.project_trust_status);

    // 2. Confirm with allow_project -> trust recorded & hooks loaded.
    var h2 = Hooks.init(gpa);
    defer h2.deinit();
    h2.loadWithTrust(io, &env, ad, ws, true);
    try std.testing.expect(h2.project_hooks_loaded);
    try std.testing.expectEqual(@as(usize, 1), h2.list.items.len);

    // 3. Subsequent load without flag loads trusted unchanged hooks.
    var h3 = Hooks.init(gpa);
    defer h3.deinit();
    h3.loadWithTrust(io, &env, ad, ws, false);
    try std.testing.expect(h3.project_hooks_loaded);
    try std.testing.expectEqual(@as(usize, 1), h3.list.items.len);

    // 4. Modify .jig/hooks.json -> without re-confirmation, hooks are NOT loaded and status is hooks_changed.
    try util.writeFile(io, proj_hooks,
        \\{"hooks":{"before_tool":[{"matcher":"bash","command":"printf '{\"decision\":\"deny\",\"reason\":\"v2\"}'"}]}}
    );
    var h4 = Hooks.init(gpa);
    defer h4.deinit();
    h4.loadWithTrust(io, &env, ad, ws, false);
    try std.testing.expect(!h4.project_hooks_loaded);
    try std.testing.expectEqual(policy.TrustStatus.hooks_changed, h4.project_trust_status);
    try std.testing.expectEqual(@as(usize, 0), h4.list.items.len);

    // 5. Re-confirm -> updated hash recorded and v2 hook loads.
    var h5 = Hooks.init(gpa);
    defer h5.deinit();
    h5.loadWithTrust(io, &env, ad, ws, true);
    try std.testing.expect(h5.project_hooks_loaded);
    try std.testing.expectEqual(@as(usize, 1), h5.list.items.len);
}
