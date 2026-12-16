//! Model Context Protocol client (stdio + Streamable HTTP JSON-RPC 2.0).
//! Supports direct tool exposure, deferred discovery via `tool_search`,
//! per-server env/headers, `Mcp-Session-Id` negotiation, bounded responses,
//! timeouts, and graceful degradation when a server is unreachable.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const http = std.http;
const json = @import("../support/json.zig");
const util = @import("../support/util.zig");
const platform = @import("../support/platform.zig");
const version = @import("build_options").version;

const eql = std.mem.eql;

pub const max_http_response_bytes: usize = 4 << 20;
pub const max_tools_per_server: usize = 128;

pub const ToolResult = struct {
    content: []const u8,
    is_error: bool = false,
};

pub const Exposure = enum { direct, deferred };
pub const Transport = enum { stdio, http };

pub const EnvPair = struct { name: []const u8, value: []const u8 };

pub const ServerConfig = struct {
    name: []const u8,
    transport: Transport = .stdio,
    command: []const u8 = "",
    args: []const []const u8 = &.{},
    env: []const EnvPair = &.{},
    url: []const u8 = "",
    headers: []const EnvPair = &.{},
    timeout_ms: u32 = 20_000,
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

const HttpWatchdog = struct {
    io: Io,
    deadline_ms: i64,
    done: std.atomic.Value(bool) = .init(false),
    timed_out: std.atomic.Value(bool) = .init(false),
    mutex: Io.Mutex = .init,
    stream: ?Io.net.Stream = null,
    thread: ?std.Thread = null,

    fn start(self: *HttpWatchdog) void {
        self.thread = std.Thread.spawn(.{}, run, .{self}) catch null;
    }

    fn setStream(self: *HttpWatchdog, s: Io.net.Stream) void {
        self.mutex.lockUncancelable(self.io);
        self.stream = s;
        self.mutex.unlock(self.io);
        if (self.timed_out.load(.acquire)) s.shutdown(self.io, .both) catch {};
    }

    fn stop(self: *HttpWatchdog) void {
        self.done.store(true, .release);
        self.mutex.lockUncancelable(self.io);
        self.stream = null;
        self.mutex.unlock(self.io);
        if (self.thread) |t| {
            t.join();
            self.thread = null;
        }
    }

    fn run(self: *HttpWatchdog) void {
        while (!self.done.load(.acquire)) {
            if (util.monoMs(self.io) >= self.deadline_ms) {
                self.timed_out.store(true, .release);
                self.mutex.lockUncancelable(self.io);
                const s = self.stream;
                self.mutex.unlock(self.io);
                if (s) |st| st.shutdown(self.io, .both) catch {};
                return;
            }
            Io.sleep(self.io, Io.Duration.fromMilliseconds(15), .awake) catch {};
        }
    }
};

/// Extracts a JSON-RPC response from an SSE-framed HTTP MCP body.
/// Exposed for tests and fuzz targets.
pub fn parseSseJsonRpc(a: Allocator, raw: []const u8, expected_id: i64) ?json.Value {
    var fallback: ?json.Value = null;
    var data_buf: std.ArrayList(u8) = .empty;
    var it = std.mem.splitScalar(u8, raw, '\n');
    while (it.next()) |line_raw| {
        const line = std.mem.trimEnd(u8, line_raw, "\r");
        if (line.len == 0) {
            if (data_buf.items.len > 0) {
                if (json.parseOrNull(a, data_buf.items)) |v| {
                    if (json.intOr(v, "id", -1) == expected_id) return v;
                    if (fallback == null and (json.get(v, "result") != null or json.get(v, "error") != null)) {
                        fallback = v;
                    }
                }
                data_buf.clearRetainingCapacity();
            }
            continue;
        }
        if (std.mem.startsWith(u8, line, "data:")) {
            var rest = line["data:".len..];
            if (rest.len > 0 and rest[0] == ' ') rest = rest[1..];
            if (data_buf.items.len > 0) data_buf.append(a, '\n') catch {};
            data_buf.appendSlice(a, rest) catch {};
        }
    }
    if (data_buf.items.len > 0) {
        if (json.parseOrNull(a, data_buf.items)) |v| {
            if (json.intOr(v, "id", -1) == expected_id) return v;
            if (fallback == null and (json.get(v, "result") != null or json.get(v, "error") != null)) {
                fallback = v;
            }
        }
    }
    return fallback;
}

const Server = struct {
    cfg: ServerConfig,
    io: Io,
    gpa: Allocator,
    child: ?std.process.Child = null,
    http_client: ?http.Client = null,
    session_id: []const u8 = "",
    connected: bool = false,
    dead: bool = false,
    next_id: i64 = 0,
    pending: std.ArrayList(u8) = .empty,
    tools: std.ArrayList(ToolDef) = .empty,
    error_text: []const u8 = "",

    fn sendStdio(self: *Server, line: []const u8) bool {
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
        if (self.http_client) |*hc| {
            hc.deinit();
            self.http_client = null;
        }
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

    fn httpPost(self: *Server, a: Allocator, body: []const u8, timeout_ms: i64, store_arena: Allocator) union(enum) { ok: struct { status: u16, content_type: []const u8, body: []u8 }, err: []const u8 } {
        const uri = std.Uri.parse(self.cfg.url) catch return .{ .err = "invalid HTTP MCP URL" };
        if (!std.ascii.eqlIgnoreCase(uri.scheme, "http") and !std.ascii.eqlIgnoreCase(uri.scheme, "https")) {
            return .{ .err = "HTTP MCP URL must use http or https" };
        }
        if (self.http_client == null) {
            self.http_client = .{ .allocator = self.gpa, .io = self.io };
        }
        var extra: std.ArrayList(http.Header) = .empty;
        var authorization: http.Client.Request.Headers.Value = .default;
        extra.append(a, .{ .name = "accept", .value = "application/json, text/event-stream" }) catch {};
        if (self.session_id.len > 0) {
            extra.append(a, .{ .name = "mcp-session-id", .value = self.session_id }) catch {};
        }
        for (self.cfg.headers) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "authorization")) {
                authorization = .{ .override = h.value };
            } else if (!std.ascii.eqlIgnoreCase(h.name, "content-type") and !std.ascii.eqlIgnoreCase(h.name, "accept")) {
                extra.append(a, .{ .name = h.name, .value = h.value }) catch {};
            }
        }

        var wd: HttpWatchdog = .{
            .io = self.io,
            .deadline_ms = util.monoMs(self.io) + @max(timeout_ms, 500),
        };
        wd.start();

        var req = self.http_client.?.request(.POST, uri, .{
            .redirect_behavior = .unhandled,
            .keep_alive = false,
            .headers = .{
                .user_agent = .{ .override = "jig/" ++ version },
                .content_type = .{ .override = "application/json" },
                .authorization = authorization,
            },
            .extra_headers = extra.items,
        }) catch |e| {
            wd.stop();
            if (wd.timed_out.load(.acquire)) return .{ .err = "HTTP MCP request timed out" };
            return .{ .err = a.print("HTTP MCP connect failed: {s}", .{@errorName(e)}) catch "HTTP MCP connect failed" };
        };
        var close_conn = true;
        defer {
            wd.stop();
            if (close_conn) {
                if (req.connection) |conn| conn.closing = true;
            }
            req.deinit();
        }
        if (req.connection) |conn| wd.setStream(conn.stream_reader.stream);

        req.transfer_encoding = .{ .content_length = body.len };
        var bw = req.sendBodyUnflushed(&.{}) catch |e| {
            if (wd.timed_out.load(.acquire)) return .{ .err = "HTTP MCP request timed out" };
            return .{ .err = a.print("HTTP MCP send failed: {s}", .{@errorName(e)}) catch "HTTP MCP send failed" };
        };
        bw.writer.writeAll(body) catch |e| {
            if (wd.timed_out.load(.acquire)) return .{ .err = "HTTP MCP request timed out" };
            return .{ .err = a.print("HTTP MCP write failed: {s}", .{@errorName(e)}) catch "HTTP MCP write failed" };
        };
        bw.end() catch {};
        if (req.connection) |conn| conn.flush() catch {};

        var response = req.receiveHead(&.{}) catch |e| {
            if (wd.timed_out.load(.acquire)) return .{ .err = "HTTP MCP request timed out" };
            return .{ .err = a.print("HTTP MCP receive failed: {s}", .{@errorName(e)}) catch "HTTP MCP receive failed" };
        };
        const status: u16 = @backingInt(response.head.status);
        const ct = a.dupe(u8, response.head.content_type orelse "") catch "";

        var hit = response.head.iterateHeaders();
        while (hit.next()) |hdr| {
            if (std.ascii.eqlIgnoreCase(hdr.name, "mcp-session-id") and hdr.value.len > 0) {
                self.session_id = store_arena.dupe(u8, hdr.value) catch self.session_id;
            }
        }

        const decompress_buf: []u8 = switch (response.head.content_encoding) {
            .identity => &.{},
            .zstd => self.gpa.alloc(u8, std.compress.zstd.default_window_len + std.compress.zstd.block_size_max) catch return .{ .err = "out of memory" },
            .deflate, .gzip => self.gpa.alloc(u8, std.compress.flate.max_window_len) catch return .{ .err = "out of memory" },
            .compress => return .{ .err = "unsupported HTTP MCP content encoding" },
        };
        defer if (decompress_buf.len > 0) self.gpa.free(decompress_buf);
        var transfer_buf: [16 * 1024]u8 = undefined;
        var decompress: http.Decompress = undefined;
        const r = response.readerDecompressing(&transfer_buf, &decompress, decompress_buf);
        const resp_body = r.allocRemaining(a, .limited(max_http_response_bytes)) catch |e| {
            if (wd.timed_out.load(.acquire)) return .{ .err = "HTTP MCP request timed out" };
            return .{ .err = a.print("HTTP MCP body read failed: {s}", .{@errorName(e)}) catch "HTTP MCP body read failed" };
        };
        close_conn = false;
        return .{ .ok = .{ .status = status, .content_type = ct, .body = resp_body } };
    }

    fn rpcHttp(self: *Server, a: Allocator, method: []const u8, params_json: []const u8, timeout_ms: i64, store_arena: Allocator) Rpc {
        if (self.dead) return .{ .err = self.error_text };
        self.next_id += 1;
        const id = self.next_id;
        const req_body = a.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":{f},\"params\":{s}}}", .{ id, json.fmtString(method), params_json }) catch return .{ .err = "out of memory" };
        const res = switch (self.httpPost(a, req_body, timeout_ms, store_arena)) {
            .err => |msg| return .{ .err = msg },
            .ok => |r| r,
        };
        if (res.status < 200 or res.status >= 300) {
            return .{ .err = a.print("HTTP MCP status {d}: {s}", .{ res.status, util.firstLine(util.trimSpace(res.body), 240) }) catch "HTTP MCP error" };
        }
        const is_sse = std.ascii.findIgnoreCase(res.content_type, "text/event-stream") != null;
        const v_opt: ?json.Value = if (is_sse)
            parseSseJsonRpc(a, res.body, id)
        else
            json.parseOrNull(a, util.trimSpace(res.body));
        const v = v_opt orelse return .{ .err = "HTTP MCP returned invalid JSON-RPC payload" };
        if (json.get(v, "error")) |e| {
            const msg = json.strOr(e, "message", "unknown error");
            return .{ .err = a.print("MCP error {d}: {s}", .{ json.int(e, "code"), msg }) catch "MCP error" };
        }
        return .{ .ok = json.get(v, "result") orelse json.emptyObject() };
    }

    fn rpc(self: *Server, a: Allocator, method: []const u8, params_json: []const u8, timeout_ms: i64, store_arena: Allocator) Rpc {
        if (self.cfg.transport == .http) {
            return self.rpcHttp(a, method, params_json, timeout_ms, store_arena);
        }
        if (self.dead) return .{ .err = self.error_text };
        self.next_id += 1;
        const id = self.next_id;
        const line = a.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":{f},\"params\":{s}}}", .{ id, json.fmtString(method), params_json }) catch return .{ .err = "out of memory" };
        if (!self.sendStdio(line)) {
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
                    _ = self.sendStdio(reply);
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
        const timeout_ms: i64 = @intCast(std.math.clamp(self.cfg.timeout_ms, 1_000, 120_000));
        if (self.cfg.transport == .stdio) {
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
        }

        const init_params = a.print("{{\"protocolVersion\":\"2025-06-18\",\"capabilities\":{{}},\"clientInfo\":{{\"name\":\"jig\",\"version\":{f}}}}}", .{json.fmtString(version)}) catch "";
        switch (self.rpc(a, "initialize", init_params, timeout_ms, a)) {
            .err => |msg| {
                self.error_text = a.dupe(u8, msg) catch "MCP initialize failed";
                self.stop();
                return;
            },
            .ok => {},
        }
        const note = "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}";
        if (self.cfg.transport == .http) {
            _ = self.httpPost(a, note, timeout_ms, a);
        } else {
            _ = self.sendStdio(note);
        }
        const list = switch (self.rpc(a, "tools/list", "{}", timeout_ms, a)) {
            .err => |msg| {
                self.error_text = a.dupe(u8, msg) catch "MCP tools/list failed";
                self.stop();
                return;
            },
            .ok => |res| res,
        };
        for (json.arr(list, "tools")) |t| {
            if (self.tools.items.len >= max_tools_per_server) break;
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
                .input_schema = json.clone(a, json.get(t, "inputSchema") orelse json.emptyObject()) catch json.emptyObject(),
                .server = self,
            }) catch {};
        }
        self.connected = true;
    }
};

fn parseTransport(val: json.Value, cmd: []const u8, url: []const u8) Transport {
    const t = json.str(val, "transport");
    if (eql(u8, t, "http") or eql(u8, t, "streamable-http") or eql(u8, t, "streamable_http")) return .http;
    if (eql(u8, t, "stdio")) return .stdio;
    if (url.len > 0 and cmd.len == 0) return .http;
    return .stdio;
}

fn validateServerConfig(transport: Transport, cmd: []const u8, url: []const u8) []const u8 {
    switch (transport) {
        .stdio => {
            if (cmd.len == 0) return "MCP server has no command";
            return "";
        },
        .http => {
            if (url.len == 0) return "HTTP MCP server has no url";
            if (!std.ascii.startsWithIgnoreCase(url, "http://") and !std.ascii.startsWithIgnoreCase(url, "https://")) {
                return "HTTP MCP server url must start with http:// or https://";
            }
            return "";
        },
    }
}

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
        // Project-local MCP configs could execute arbitrary commands or contact
        // attacker endpoints from a cloned repository, so they are not auto-loaded.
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
                const url = json.str(val, "url");
                const transport = parseTransport(val, cmd, url);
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
                var hdr_list: std.ArrayList(EnvPair) = .empty;
                if (json.get(val, "headers")) |hv| if (hv == .object) {
                    var hit = hv.object.iterator();
                    while (hit.next()) |he| {
                        if (json.asStr(he.value_ptr.*)) |sv| hdr_list.append(aa, .{ .name = aa.dupe(u8, he.key_ptr.*) catch continue, .value = aa.dupe(u8, sv) catch continue }) catch {};
                    }
                };
                const raw_to = json.intOr(val, "timeout_ms", 20_000);
                const to_ms: u32 = @intCast(std.math.clamp(raw_to, 1_000, 120_000));
                const exposure: Exposure = if (eql(u8, json.str(val, "exposure"), "deferred")) .deferred else .direct;
                srv.* = .{
                    .cfg = .{
                        .name = aa.dupe(u8, name) catch continue,
                        .transport = transport,
                        .command = aa.dupe(u8, cmd) catch continue,
                        .args = args_list.toOwnedSlice(aa) catch &.{},
                        .env = env_list.toOwnedSlice(aa) catch &.{},
                        .url = aa.dupe(u8, url) catch continue,
                        .headers = hdr_list.toOwnedSlice(aa) catch &.{},
                        .timeout_ms = to_ms,
                        .exposure = exposure,
                        .unsupported = validateServerConfig(transport, cmd, url),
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
        const call_timeout: i64 = @max(@as(i64, t.server.cfg.timeout_ms), 60_000);
        const res = switch (t.server.rpc(a, "tools/call", params, call_timeout, self.arena.allocator())) {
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
    if (servers != .object) return &.{};
    var out: std.ArrayList(ServerConfig) = .empty;
    var it = servers.object.iterator();
    while (it.next()) |e| {
        const val = e.value_ptr.*;
        if (!json.boolOr(val, "enabled", true)) continue;
        var args_list: std.ArrayList([]const u8) = .empty;
        for (json.arr(val, "args")) |av| {
            if (json.asStr(av)) |s| try args_list.append(a, s);
        }
        const cmd = json.str(val, "command");
        const url = json.str(val, "url");
        const transport = parseTransport(val, cmd, url);
        const raw_to = json.intOr(val, "timeout_ms", 20_000);
        try out.append(a, .{
            .name = e.key_ptr.*,
            .transport = transport,
            .command = cmd,
            .args = try args_list.toOwnedSlice(a),
            .url = url,
            .timeout_ms = @intCast(std.math.clamp(raw_to, 1_000, 120_000)),
            .exposure = if (eql(u8, json.str(val, "exposure"), "deferred")) .deferred else .direct,
            .unsupported = validateServerConfig(transport, cmd, url),
        });
    }
    return out.toOwnedSlice(a);
}

test "mcp config parsing supports stdio and http transports" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cfgs = try parseConfig(a,
        \\{"mcpServers":{
        \\  "mockmcp":{"command":"python3","args":["server.py","--log","x"],"exposure":"deferred"},
        \\  "remote":{"url":"http://127.0.0.1:9000/mcp","exposure":"direct","timeout_ms":15000}
        \\}}
    );
    try std.testing.expectEqual(@as(usize, 2), cfgs.len);
    var saw_stdio = false;
    var saw_http = false;
    for (cfgs) |c| {
        if (eql(u8, c.name, "mockmcp")) {
            saw_stdio = true;
            try std.testing.expectEqual(Transport.stdio, c.transport);
            try std.testing.expectEqual(@as(usize, 3), c.args.len);
            try std.testing.expectEqual(Exposure.deferred, c.exposure);
        } else if (eql(u8, c.name, "remote")) {
            saw_http = true;
            try std.testing.expectEqual(Transport.http, c.transport);
            try std.testing.expectEqualStrings("http://127.0.0.1:9000/mcp", c.url);
            try std.testing.expectEqual(@as(u32, 15_000), c.timeout_ms);
            try std.testing.expectEqualStrings("", c.unsupported);
        }
    }
    try std.testing.expect(saw_stdio and saw_http);
}

test "http mcp sse json-rpc extractor" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const sse_body =
        \\event: message
        \\data: {"jsonrpc":"2.0","method":"notifications/progress","params":{}}
        \\
        \\event: message
        \\data: {"jsonrpc":"2.0","id":7,"result":{"tools":[{"name":"ping"}]}}
        \\
    ;
    const v = parseSseJsonRpc(a, sse_body, 7).?;
    try std.testing.expectEqual(@as(i64, 7), json.int(v, "id"));
    try std.testing.expectEqual(@as(usize, 1), json.arr(json.get(v, "result").?, "tools").len);
}

test "mcp config parsing rejects non-object server maps without panicking" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqual(@as(usize, 0), (try parseConfig(a, "{\"mcpServers\":\"not-an-object\"}")).len);
    try std.testing.expectEqual(@as(usize, 0), (try parseConfig(a, "{\"servers\":42}")).len);
    try std.testing.expectEqual(@as(usize, 0), (try parseConfig(a, "[1,2,3]")).len);
    try std.testing.expectEqual(@as(usize, 0), (try parseConfig(a, "{}")).len);
}
