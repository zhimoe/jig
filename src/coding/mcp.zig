//! Model Context Protocol client (stdio JSON-RPC 2.0).
//! Supports direct tool exposure, deferred discovery via `tool_search`,
//! per-server env, bounded responses, and timeouts.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const json = @import("../support/json.zig");
const util = @import("../support/util.zig");
const platform = @import("../support/platform.zig");
const version = @import("build_options").version;

const eql = std.mem.eql;

pub const ToolResult = struct {
    content: []const u8,
    is_error: bool = false,
};

pub const Exposure = enum { direct, deferred };

pub const EnvPair = struct { name: []const u8, value: []const u8 };

pub const ServerConfig = struct {
    name: []const u8,
    command: []const u8,
    args: []const []const u8 = &.{},
    env: []const EnvPair = &.{},
    exposure: Exposure = .direct,
    unsupported: []const u8 = "",
};

const ToolDef = struct {
    orig_name: []const u8,
    exposed: []const u8,
    description: []const u8,
    input_schema: json.Value,
    server: *Server,
};

const Server = struct {
    cfg: ServerConfig,
    io: Io,
    gpa: Allocator,
    child: ?std.process.Child = null,
    connected: bool = false,
    dead: bool = false,
    next_id: i64 = 0,
    pending: std.ArrayList(u8) = .empty,
    tools: std.ArrayList(ToolDef) = .empty,
    error_text: []const u8 = "",

    fn send(self: *Server, line: []const u8) bool {
        const f = (self.child orelse return false).stdin orelse return false;
        f.writeStreamingAll(self.io, line) catch return false;
        f.writeStreamingAll(self.io, "\n") catch return false;
        return true;
    }

    fn stop(self: *Server) void {
        if (self.child) |*c| {
            if (c.stdin) |f| f.close(self.io);
            c.stdin = null;
            if (c.stdout) |f| f.close(self.io);
            c.stdout = null;
            var tmp_arena: std.heap.ArenaAllocator = .init(self.gpa);
            defer tmp_arena.deinit();
            platform.killTree(tmp_arena.allocator(), self.io, c);
            _ = c.wait(self.io) catch {};
        }
        self.child = null;
        self.connected = false;
        self.dead = true;
    }

    const Rpc = union(enum) { ok: json.Value, err: []const u8 };

    /// Reads one newline-delimited message, waiting at most until `deadline_ms`.
    fn readLine(self: *Server, a: Allocator, deadline_ms: i64) ?[]const u8 {
        const stdout = (self.child orelse return null).stdout orelse return null;
        if (std.mem.findScalar(u8, self.pending.items, '\n')) |i| {
            const line = a.dupe(u8, self.pending.items[0..i]) catch return null;
            const rest = self.pending.items.len - (i + 1);
            @memmove(self.pending.items[0..rest], self.pending.items[i + 1 ..]);
            self.pending.shrinkRetainingCapacity(rest);
            return line;
        }
        var mr_buf: Io.File.MultiReader.Buffer(1) = undefined;
        var mr: Io.File.MultiReader = undefined;
        mr.init(a, self.io, mr_buf.toStreams(), &.{stdout});
        defer mr.deinit();
        const r = mr.reader(0);
        while (true) {
            const now = util.monoMs(self.io);
            const left = deadline_ms - now;
            if (left <= 0) return null;
            const done = blk: {
                mr.fill(1, .{ .duration = .{ .raw = .fromMilliseconds(@min(left, 200)), .clock = .awake } }) catch |e| switch (e) {
                    error.Timeout => break :blk false,
                    else => break :blk true,
                };
                break :blk false;
            };
            const got = r.buffered();
            if (got.len > 0) {
                if (self.pending.items.len + got.len > (16 << 20)) return null;
                self.pending.appendSlice(self.gpa, got) catch return null;
                r.tossBuffered();
            }
            if (done) {
                if (mr.streams.contexts()[0].err != null) return null;
                if (got.len == 0) return null;
            }
            if (std.mem.findScalar(u8, self.pending.items, '\n')) |i| {
                const line = a.dupe(u8, self.pending.items[0..i]) catch return null;
                const rest = self.pending.items.len - (i + 1);
                @memmove(self.pending.items[0..rest], self.pending.items[i + 1 ..]);
                self.pending.shrinkRetainingCapacity(rest);
                return line;
            }
        }
    }

    fn rpc(self: *Server, a: Allocator, method: []const u8, params_json: []const u8, timeout_ms: i64) Rpc {
        if (self.dead) return .{ .err = self.error_text };
        self.next_id += 1;
        const id = self.next_id;
        const line = a.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":{f},\"params\":{s}}}", .{ id, json.fmtString(method), params_json }) catch return .{ .err = "out of memory" };
        if (!self.send(line)) {
            self.dead = true;
            self.error_text = "MCP server closed stdin";
            return .{ .err = self.error_text };
        }
        const deadline = util.monoMs(self.io) + timeout_ms;
        var tries: usize = 0;
        while (tries < 200) : (tries += 1) {
            const text = self.readLine(a, deadline) orelse {
                self.dead = true;
                self.error_text = a.print("no response to {s} (server exited or timed out)", .{method}) catch "MCP timeout";
                return .{ .err = self.error_text };
            };
            const trimmed = std.mem.trim(u8, text, " \r\t");
            if (trimmed.len == 0) continue;
            const v = json.parseOrNull(a, trimmed) orelse continue;
            const rid = json.intOr(v, "id", -1);
            if (rid != id) {
                // Server-initiated request: reply to ping; ignore notifications.
                if (json.str(v, "method").len > 0 and rid >= 0 and eql(u8, json.str(v, "method"), "ping")) {
                    const reply = a.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{}}}}", .{rid}) catch continue;
                    _ = self.send(reply);
                }
                continue;
            }
            if (json.get(v, "error")) |e| {
                const msg = json.strOr(e, "message", "unknown error");
                return .{ .err = a.print("MCP error {d}: {s}", .{ json.int(e, "code"), msg }) catch "MCP error" };
            }
            return .{ .ok = json.get(v, "result") orelse json.emptyObject() };
        }
        return .{ .err = "too many messages while waiting for MCP response" };
    }

    fn connect(self: *Server, a: Allocator, cwd: []const u8, base_env: *const std.process.Environ.Map, mgr: *Manager) void {
        if (self.connected or self.dead) return;
        if (self.cfg.unsupported.len > 0) {
            self.dead = true;
            self.error_text = self.cfg.unsupported;
            return;
        }
        var env = base_env.clone(a) catch {
            self.dead = true;
            self.error_text = "out of memory";
            return;
        };
        for (self.cfg.env) |e| env.put(e.name, e.value) catch {};
        var argv: std.ArrayList([]const u8) = .empty;
        argv.append(a, self.cfg.command) catch {};
        argv.appendSlice(a, self.cfg.args) catch {};
        self.child = std.process.spawn(self.io, .{
            .argv = argv.items,
            .cwd = .{ .path = cwd },
            .environ_map = &env,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .ignore,
        }) catch |e| {
            self.dead = true;
            self.error_text = a.print("cannot start MCP server {s}: {s}", .{ self.cfg.name, @errorName(e) }) catch "cannot start MCP server";
            return;
        };
        const init_params = a.print("{{\"protocolVersion\":\"2025-06-18\",\"capabilities\":{{}},\"clientInfo\":{{\"name\":\"jig\",\"version\":{f}}}}}", .{json.fmtString(version)}) catch "";
        switch (self.rpc(a, "initialize", init_params, 20_000)) {
            .err => |msg| {
                self.error_text = a.dupe(u8, msg) catch "MCP initialize failed";
                self.stop();
                return;
            },
            .ok => {},
        }
        const note = "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}";
        _ = self.send(note);
        const list = switch (self.rpc(a, "tools/list", "{}", 20_000)) {
            .err => |msg| {
                self.error_text = a.dupe(u8, msg) catch "MCP tools/list failed";
                self.stop();
                return;
            },
            .ok => |res| res,
        };
        for (json.arr(list, "tools")) |t| {
            const name = json.str(t, "name");
            if (name.len == 0) continue;
            var exposed = name;
            // Avoid collisions with tools already registered by other servers.
            var collision = false;
            for (mgr.servers.items) |other| {
                if (other == self) continue;
                for (other.tools.items) |ot| if (eql(u8, ot.exposed, exposed)) {
                    collision = true;
                    break;
                };
            }
            if (collision) exposed = a.print("{s}__{s}", .{ self.cfg.name, name }) catch name;
            self.tools.append(self.gpa, .{
                .orig_name = a.dupe(u8, name) catch name,
                .exposed = a.dupe(u8, exposed) catch exposed,
                .description = a.dupe(u8, json.str(t, "description")) catch "",
                .input_schema = json.get(t, "inputSchema") orelse json.emptyObject(),
                .server = self,
            }) catch {};
        }
        self.connected = true;
    }
};

pub const Manager = struct {
    gpa: Allocator,
    io: Io,
    arena: std.heap.ArenaAllocator,
    servers: std.ArrayList(*Server) = .empty,
    active: std.StringHashMapUnmanaged(void) = .empty,
    configured: bool = false,
    load_note: []const u8 = "",

    pub fn init(gpa: Allocator, io: Io) Manager {
        return .{ .gpa = gpa, .io = io, .arena = .init(gpa) };
    }

    pub fn deinit(self: *Manager) void {
        for (self.servers.items) |s| {
            s.stop();
            s.tools.deinit(s.gpa);
            s.pending.deinit(s.gpa);
        }
        self.arena.deinit();
    }

    pub fn load(self: *Manager, io: Io, a: Allocator, agent_dir: []const u8, cwd: []const u8) void {
        const aa = self.arena.allocator();
        // Only the user-controlled agent directory is loaded automatically.
        // Project-local MCP configs could execute arbitrary commands from a
        // cloned repository, so they are intentionally not auto-loaded.
        _ = cwd;
        const p_agent = util.join(a, &.{ agent_dir, "mcp.json" }) catch "";
        const paths = [_][]const u8{p_agent};
        for (paths) |p| {
            if (p.len == 0) continue;
            const raw = util.readFile(a, io, p, 4 << 20) orelse continue;
            const v = json.parse(a, raw) catch continue;
            const servers = json.get(v, "mcpServers") orelse json.get(v, "servers") orelse continue;
            if (servers != .object) continue;
            var it = servers.object.iterator();
            while (it.next()) |e| {
                const name = e.key_ptr.*;
                const val = e.value_ptr.*;
                if (!json.boolOr(val, "enabled", true)) continue;
                if (self.findServer(name) != null) continue;
                const cmd = json.str(val, "command");
                const srv = aa.create(Server) catch continue;
                var args_list: std.ArrayList([]const u8) = .empty;
                for (json.arr(val, "args")) |av| {
                    if (json.asStr(av)) |s| args_list.append(aa, aa.dupe(u8, s) catch continue) catch {};
                }
                var env_list: std.ArrayList(EnvPair) = .empty;
                if (json.get(val, "env")) |ev| if (ev == .object) {
                    var eit = ev.object.iterator();
                    while (eit.next()) |ee| {
                        if (json.asStr(ee.value_ptr.*)) |sv| env_list.append(aa, .{ .name = aa.dupe(u8, ee.key_ptr.*) catch continue, .value = aa.dupe(u8, sv) catch continue }) catch {};
                    }
                };
                const exposure: Exposure = if (eql(u8, json.str(val, "exposure"), "deferred")) .deferred else .direct;
                srv.* = .{
                    .cfg = .{
                        .name = aa.dupe(u8, name) catch continue,
                        .command = aa.dupe(u8, cmd) catch continue,
                        .args = args_list.toOwnedSlice(aa) catch &.{},
                        .env = env_list.toOwnedSlice(aa) catch &.{},
                        .exposure = exposure,
                        .unsupported = if (cmd.len == 0) (if (json.str(val, "url").len > 0) "HTTP MCP servers are not supported in v1" else "MCP server has no command") else "",
                    },
                    .io = io,
                    .gpa = self.gpa,
                };
                self.servers.append(aa, srv) catch continue;
                self.configured = true;
            }
        }
    }

    fn findServer(self: *const Manager, name: []const u8) ?*Server {
        for (self.servers.items) |s| if (eql(u8, s.cfg.name, name)) return s;
        return null;
    }

    pub fn hasTool(self: *const Manager, exposed: []const u8) bool {
        return self.findTool(exposed) != null;
    }

    fn findTool(self: *const Manager, exposed: []const u8) ?*const ToolDef {
        for (self.servers.items) |s| {
            for (s.tools.items) |*t| if (eql(u8, t.exposed, exposed)) return t;
        }
        return null;
    }

    pub fn hasDeferred(self: *const Manager) bool {
        for (self.servers.items) |s| if (s.cfg.exposure == .deferred) return true;
        return false;
    }

    /// Connects every direct-exposure server.
    pub fn connectDirect(self: *Manager, a: Allocator, cwd: []const u8, child_env: *const std.process.Environ.Map) void {
        for (self.servers.items) |s| {
            if (s.cfg.exposure != .direct) continue;
            s.connect(a, cwd, child_env, self);
        }
    }

    /// Tool schemas exposed to the model this turn.
    pub fn toolSchemas(self: *Manager, a: Allocator) Allocator.Error![]json.Value {
        var out: std.ArrayList(json.Value) = .empty;
        for (self.servers.items) |s| {
            if (!s.connected) continue;
            for (s.tools.items) |t| {
                const is_direct = s.cfg.exposure == .direct;
                if (!is_direct and !self.active.contains(t.exposed)) continue;
                try out.append(a, try json.object(a, .{
                    .name = t.exposed,
                    .description = t.description,
                    .input_schema = t.input_schema,
                }));
            }
        }
        return out.toOwnedSlice(a);
    }

    pub fn toolSearchSchema(a: Allocator) Allocator.Error!json.Value {
        return json.object(a, .{
            .name = "tool_search",
            .description = "Search and activate deferred MCP tools by name or keywords. Matching tools become callable on your next turn. Call this before using a deferred MCP tool.",
            .input_schema = .{
                .type = "object",
                .properties = .{ .query = .{ .type = "string", .description = "Tool name or keywords (e.g. lookup_record)" } },
                .required = .{"query"},
            },
        });
    }

    pub const SearchOutcome = struct { content: []const u8, is_error: bool = false };

    pub fn search(self: *Manager, a: Allocator, query: []const u8, cwd: []const u8, child_env: *const std.process.Environ.Map) SearchOutcome {
        for (self.servers.items) |s| {
            if (s.cfg.exposure == .deferred) s.connect(self.arena.allocator(), cwd, child_env, self);
        }
        const q_lower = std.ascii.allocLowerString(a, util.trimSpace(query)) catch query;
        var activated: std.ArrayList([]const u8) = .empty;
        var available: std.ArrayList(*const ToolDef) = .empty;
        for (self.servers.items) |s| {
            for (s.tools.items) |*t| {
                if (s.cfg.exposure == .direct) continue;
                available.append(a, t) catch {};
                if (self.active.contains(t.exposed)) continue;
                const name_l = std.ascii.allocLowerString(a, t.exposed) catch t.exposed;
                const desc_l = std.ascii.allocLowerString(a, t.description) catch t.description;
                var score: usize = 0;
                if (q_lower.len > 0) {
                    if (eql(u8, name_l, q_lower)) score += 100;
                    if (std.mem.find(u8, name_l, q_lower) != null or std.mem.find(u8, q_lower, name_l) != null) score += 50;
                    if (std.mem.find(u8, desc_l, q_lower) != null) score += 20;
                    // token overlap
                    var toks = std.mem.tokenizeAny(u8, q_lower, " _-,./");
                    while (toks.next()) |tok| {
                        if (tok.len < 2) continue;
                        if (std.mem.find(u8, name_l, tok) != null) score += 15;
                        if (std.mem.find(u8, desc_l, tok) != null) score += 5;
                    }
                }
                if (score > 0 and activated.items.len < 12) {
                    self.active.put(self.arena.allocator(), self.arena.allocator().dupe(u8, t.exposed) catch continue, {}) catch {};
                    activated.append(a, t.exposed) catch {};
                }
            }
        }
        var out: std.ArrayList(u8) = .empty;
        if (activated.items.len > 0) {
            out.appendSlice(a, "Activated tools (callable on your next turn): ") catch {};
            for (activated.items, 0..) |n, i| out.print(a, "{s}{s}", .{ if (i > 0) ", " else "", n }) catch {};
            out.append(a, '\n') catch {};
        } else if (q_lower.len > 0) {
            out.appendSlice(a, "No deferred tool matched that query. Available deferred MCP tools:\n") catch {};
        } else {
            out.appendSlice(a, "Available deferred MCP tools:\n") catch {};
        }
        for (available.items) |t| {
            if (std.mem.find(u8, out.items, t.exposed) != null and activated.items.len > 0) continue;
            out.print(a, "- {s}: {s}\n", .{ t.exposed, util.firstLine(t.description, 200) }) catch {};
        }
        for (self.servers.items) |s| {
            if (s.dead and s.cfg.exposure == .deferred and s.error_text.len > 0) {
                out.print(a, "MCP server {s} unavailable: {s}\n", .{ s.cfg.name, s.error_text }) catch {};
            }
        }
        return .{ .content = out.items };
    }

    pub fn call(self: *Manager, a: Allocator, exposed: []const u8, input: json.Value) ToolResult {
        const t = self.findTool(exposed) orelse return .{ .content = "unknown tool", .is_error = true };
        if (t.server.cfg.exposure == .deferred and !self.active.contains(t.exposed)) {
            return .{ .content = "this deferred MCP tool is not active; call tool_search first", .is_error = true };
        }
        if (!t.server.connected or t.server.dead) {
            return .{ .content = if (t.server.error_text.len > 0) t.server.error_text else "MCP server unavailable", .is_error = true };
        }
        const args_text = json.stringify(a, input) catch return .{ .content = "out of memory", .is_error = true };
        const params = a.print("{{\"name\":{f},\"arguments\":{s}}}", .{ json.fmtString(t.orig_name), args_text }) catch return .{ .content = "out of memory", .is_error = true };
        const res = switch (t.server.rpc(a, "tools/call", params, 120_000)) {
            .err => |msg| return .{ .content = msg, .is_error = true },
            .ok => |r| r,
        };
        const is_err = json.boolOr(res, "isError", false);
        var out: std.ArrayList(u8) = .empty;
        var count: usize = 0;
        for (json.arr(res, "content")) |blk| {
            if (eql(u8, json.str(blk, "type"), "text")) {
                if (count > 0) out.append(a, '\n') catch {};
                out.appendSlice(a, json.str(blk, "text")) catch {};
                count += 1;
            }
        }
        if (count == 0) {
            if (json.get(res, "structuredContent")) |sc| {
                out.appendSlice(a, json.stringify(a, sc) catch "") catch {};
            } else if (json.get(res, "content")) |c| {
                out.appendSlice(a, json.stringify(a, c) catch "") catch {};
            } else {
                out.appendSlice(a, json.stringify(a, res) catch "") catch {};
            }
        }
        return .{ .content = out.items, .is_error = is_err };
    }
};

/// Parses `mcp.json` text into servers (used by tests and `jig mcp list`).
pub fn parseConfig(a: Allocator, raw: []const u8) ![]const ServerConfig {
    const v = try json.parse(a, raw);
    const servers = json.get(v, "mcpServers") orelse json.get(v, "servers") orelse return &.{};
    var out: std.ArrayList(ServerConfig) = .empty;
    var it = servers.object.iterator();
    while (it.next()) |e| {
        const val = e.value_ptr.*;
        if (!json.boolOr(val, "enabled", true)) continue;
        var args_list: std.ArrayList([]const u8) = .empty;
        for (json.arr(val, "args")) |av| {
            if (json.asStr(av)) |s| try args_list.append(a, s);
        }
        try out.append(a, .{
            .name = e.key_ptr.*,
            .command = json.str(val, "command"),
            .args = try args_list.toOwnedSlice(a),
            .exposure = if (eql(u8, json.str(val, "exposure"), "deferred")) .deferred else .direct,
        });
    }
    return out.toOwnedSlice(a);
}

test "mcp config parsing" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cfgs = try parseConfig(a,
        \\{"mcpServers":{"mockmcp":{"command":"python3","args":["server.py","--log","x"],"exposure":"deferred"}}}
    );
    try std.testing.expectEqual(@as(usize, 1), cfgs.len);
    try std.testing.expectEqualStrings("mockmcp", cfgs[0].name);
    try std.testing.expectEqual(@as(usize, 3), cfgs[0].args.len);
    try std.testing.expectEqual(Exposure.deferred, cfgs[0].exposure);
}
