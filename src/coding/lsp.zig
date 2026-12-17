//! Config-driven Language Server Protocol diagnostics over stdio.
//!
//! Servers are listed in `<agent_dir>/lsp.json`:
//!
//! ```json
//! {"servers":[{"name":"py","command":"pylsp","args":[],
//!              "extensions":[".py"],"language_id":"python","timeout_ms":3000}]}
//! ```
//!
//! Servers start lazily the first time a matching file needs diagnostics,
//! receive full-text `didOpen`/`didChange` notifications, and are asked for
//! `textDocument/publishDiagnostics`. Server-to-client requests are answered
//! with `null` results so strict servers do not stall.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const json = @import("../support/json.zig");
const util = @import("../support/util.zig");
const platform = @import("../support/platform.zig");

pub const EnvPair = struct { name: []const u8, value: []const u8 };

pub const ServerConfig = struct {
    name: []const u8,
    command: []const u8,
    args: []const []const u8 = &.{},
    env: []const EnvPair = &.{},
    extensions: []const []const u8 = &.{},
    language_id: []const u8 = "plaintext",
    timeout_ms: u32 = 3000,
};

pub const Result = struct {
    /// True when a configured server handled the file (even with zero diagnostics).
    found: bool = false,
    content: []const u8 = "",
    is_error: bool = false,
};

fn extMatches(ext_in: []const u8, path: []const u8) bool {
    const ext = ext_in;
    if (ext.len == 0) return false;
    if (ext[0] != '.') {
        // Normalize "py" to ".py" by comparing suffix without the dot.
        if (path.len < ext.len + 1) return false;
        const dot_pos = path.len - ext.len;
        if (path[dot_pos - 1] != '.') return false;
        return std.ascii.eqlIgnoreCase(path[dot_pos..], ext);
    }
    if (path.len < ext.len) return false;
    return std.ascii.eqlIgnoreCase(path[path.len - ext.len ..], ext);
}

/// Parses `lsp.json` text into server configs using `a` for storage.
pub fn parseConfig(a: Allocator, raw: []const u8) Allocator.Error![]ServerConfig {
    var tmp: std.heap.ArenaAllocator = .init(a);
    defer tmp.deinit();
    const ta = tmp.allocator();
    const v = json.parse(ta, raw) catch return &.{};
    const servers = json.get(v, "servers") orelse json.get(v, "lspServers") orelse return &.{};
    if (servers != .array) return &.{};
    var list: std.ArrayList(ServerConfig) = .empty;
    for (servers.array.items, 0..) |sv, idx| {
        if (!json.isObject(sv)) continue;
        if (!json.boolOr(sv, "enabled", true)) continue;
        const cmd = json.str(sv, "command");
        if (cmd.len == 0) continue;
        const name_raw = json.str(sv, "name");
        const name = if (name_raw.len > 0)
            try a.dupe(u8, name_raw)
        else
            try a.print("lsp-{d}", .{idx + 1});
        const lang_raw = json.str(sv, "language_id");
        const lang_id = if (lang_raw.len > 0) try a.dupe(u8, lang_raw) else "plaintext";
        var args_list: std.ArrayList([]const u8) = .empty;
        for (json.arr(sv, "args")) |av| {
            if (json.asStr(av)) |s| try args_list.append(a, try a.dupe(u8, s));
        }
        var env_list: std.ArrayList(EnvPair) = .empty;
        if (json.get(sv, "env")) |ev| if (ev == .object) {
            var it = ev.object.iterator();
            while (it.next()) |e| {
                if (json.asStr(e.value_ptr.*)) |s| {
                    try env_list.append(a, .{ .name = try a.dupe(u8, e.key_ptr.*), .value = try a.dupe(u8, s) });
                }
            }
        };
        var ext_list: std.ArrayList([]const u8) = .empty;
        for (json.arr(sv, "extensions")) |ev| {
            if (json.asStr(ev)) |s| {
                if (s.len > 0) try ext_list.append(a, try a.dupe(u8, s));
            }
        }
        if (ext_list.items.len == 0) continue;
        const timeout_raw = json.intOr(sv, "timeout_ms", 3000);
        const timeout_ms: u32 = @intCast(std.math.clamp(timeout_raw, 500, 30_000));
        try list.append(a, .{
            .name = name,
            .command = try a.dupe(u8, cmd),
            .args = try args_list.toOwnedSlice(a),
            .env = try env_list.toOwnedSlice(a),
            .extensions = try ext_list.toOwnedSlice(a),
            .language_id = lang_id,
            .timeout_ms = timeout_ms,
        });
    }
    return list.toOwnedSlice(a);
}

fn encodeUriPath(a: Allocator, path: []const u8) Allocator.Error![]const u8 {
    const hex = "0123456789ABCDEF";
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "file://");
    for (path) |c| {
        if (std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.' or c == '~' or c == '/') {
            try out.append(a, c);
        } else {
            try out.append(a, '%');
            try out.append(a, hex[c >> 4]);
            try out.append(a, hex[c & 0x0f]);
        }
    }
    return out.toOwnedSlice(a);
}

pub const Manager = struct {
    gpa: Allocator,
    io: Io,
    arena: std.heap.ArenaAllocator,
    servers: std.ArrayList(*Server) = .empty,
    configured: bool = false,

    pub fn init(gpa: Allocator, io: Io) Manager {
        return .{ .gpa = gpa, .io = io, .arena = .init(gpa) };
    }

    pub fn deinit(self: *Manager) void {
        for (self.servers.items) |s| s.stop();
        self.servers.deinit(self.gpa);
        self.arena.deinit();
    }

    pub fn load(self: *Manager, io: Io, agent_dir: []const u8) void {
        const a = self.arena.allocator();
        if (agent_dir.len == 0) return;
        const path = util.join(a, &.{ agent_dir, "lsp.json" }) catch return;
        const raw = util.readFile(a, io, path, 4 << 20) orelse return;
        const cfgs = parseConfig(a, raw) catch return;
        for (cfgs) |cfg| {
            const srv = a.create(Server) catch continue;
            srv.* = .{
                .gpa = self.gpa,
                .io = io,
                .arena = a,
                .cfg = cfg,
            };
            self.servers.append(self.gpa, srv) catch continue;
            self.configured = true;
        }
    }

    pub fn hasServers(self: *const Manager) bool {
        return self.servers.items.len > 0;
    }

    fn serverForPath(self: *Manager, path: []const u8) ?*Server {
        for (self.servers.items) |s| {
            for (s.cfg.extensions) |ext| {
                if (extMatches(ext, path)) return s;
            }
        }
        return null;
    }

    /// Requests diagnostics for an already-read file (`text`). Returns
    /// `found = false` when no configured server matches the file extension.
    pub fn diagnostics(
        self: *Manager,
        a: Allocator,
        cwd: []const u8,
        child_env: *const std.process.Environ.Map,
        path: []const u8,
        text: []const u8,
    ) Result {
        const srv = self.serverForPath(path) orelse return .{ .found = false };
        if (!srv.ensureStarted(a, cwd, child_env)) {
            return .{ .found = true, .content = srv.error_text, .is_error = true };
        }
        const uri = encodeUriPath(a, path) catch return .{ .found = true, .content = "out of memory", .is_error = true };
        const deadline = util.monoMs(self.io) + @as(i64, srv.cfg.timeout_ms);
        const version = srv.openDocVersion(a, uri, text) orelse {
            return .{ .found = true, .content = srv.error_text, .is_error = true };
        };
        _ = version;
        while (util.monoMs(self.io) < deadline) {
            const msg_raw = srv.readMessage(a, deadline) orelse break;
            const v = json.parse(a, msg_raw) catch continue;
            if (json.get(v, "method")) |mv| {
                const method = json.asStr(mv) orelse "";
                if (std.mem.eql(u8, method, "textDocument/publishDiagnostics")) {
                    const params = json.get(v, "params") orelse continue;
                    const got_uri = json.str(params, "uri");
                    if (std.mem.eql(u8, got_uri, uri)) {
                        const formatted = formatDiagnostics(a, path, params) catch return .{ .found = true, .content = "out of memory", .is_error = true };
                        return .{ .found = true, .content = formatted };
                    }
                    continue;
                }
                // Server-to-client request: answer with null so it does not stall.
                if (json.get(v, "id")) |id| {
                    if (!srv.writeFrame(a, json.object(a, .{ .jsonrpc = "2.0", .id = id, .result = null }) catch continue)) break;
                }
                continue;
            }
            // Response to a client request (initialize/didOpen/didChange): ignore.
        }
        if (srv.error_text.len > 0) return .{ .found = true, .content = srv.error_text, .is_error = true };
        return .{ .found = true, .content = "" };
    }
};

pub fn formatDiagnostics(a: Allocator, path: []const u8, params: json.Value) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (json.arr(params, "diagnostics")) |d| {
        const range = json.get(d, "range") orelse json.emptyObject();
        const start = if (json.get(range, "start")) |s| s else json.emptyObject();
        const line: i64 = json.intOr(start, "line", 0) + 1;
        const col: i64 = json.intOr(start, "character", 0) + 1;
        const sev: []const u8 = switch (json.intOr(d, "severity", 1)) {
            1 => "error",
            2 => "warning",
            3 => "info",
            4 => "hint",
            else => "diagnostic",
        };
        const message = util.firstLine(std.mem.trim(u8, json.str(d, "message"), " \t\r\n"), 400);
        try out.print(a, "{s}:{d}:{d}: {s}: {s}", .{ path, line, col, sev, message });
        const code_val = json.get(d, "code");
        if (code_val) |cv| {
            if (json.asStr(cv)) |cs| {
                if (cs.len > 0) try out.print(a, " [{s}]", .{cs});
            } else if (cv == .integer) {
                try out.print(a, " [{d}]", .{cv.integer});
            }
        }
        const source = json.str(d, "source");
        if (source.len > 0) try out.print(a, " ({s})", .{source});
        try out.append(a, '\n');
    }
    return out.toOwnedSlice(a);
}

const Server = struct {
    gpa: Allocator,
    io: Io,
    arena: Allocator,
    cfg: ServerConfig,
    child: ?std.process.Child = null,
    env_map: ?*std.process.Environ.Map = null,
    started: bool = false,
    dead: bool = false,
    error_text: []const u8 = "",
    next_id: i64 = 1,
    doc_version: i64 = 0,
    pending: std.ArrayList(u8) = .empty,
    open_docs: std.StringHashMapUnmanaged(i64) = .empty,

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
        self.started = false;
        self.dead = true;
        self.pending.deinit(self.gpa);
        self.pending = .empty;
        self.open_docs.deinit(self.gpa);
        self.open_docs = .empty;
    }

    fn fail(self: *Server, msg: []const u8) void {
        if (self.error_text.len == 0) self.error_text = self.arena.dupe(u8, msg) catch "LSP server failed";
        self.stop();
    }

    fn ensureStarted(self: *Server, a: Allocator, cwd: []const u8, child_env: *const std.process.Environ.Map) bool {
        if (self.started and !self.dead) return true;
        if (self.dead) return false;
        var argv: std.ArrayList([]const u8) = .empty;
        argv.append(a, self.cfg.command) catch {
            self.fail("out of memory");
            return false;
        };
        for (self.cfg.args) |arg| argv.append(a, arg) catch {
            self.fail("out of memory");
            return false;
        };
        var env_ptr: *const std.process.Environ.Map = child_env;
        if (self.cfg.env.len > 0 and cwd.len > 0) {
            const em = self.arena.create(std.process.Environ.Map) catch null;
            if (em) |m| {
                m.* = child_env.clone(self.arena) catch {
                    self.fail("cannot clone environment");
                    return false;
                };
                for (self.cfg.env) |pair| m.put(pair.name, pair.value) catch {};
                self.env_map = m;
                env_ptr = m;
            }
        }
        self.child = std.process.spawn(self.io, .{
            .argv = argv.items,
            .cwd = .{ .path = cwd },
            .environ_map = env_ptr,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .ignore,
        }) catch |e| {
            var buf: [160]u8 = undefined;
            const msg = std.mem.print(&buf, "cannot start LSP server {s}: {s}", .{ self.cfg.name, @errorName(e) }) catch "cannot start LSP server";
            self.fail(msg);
            return false;
        };
        self.started = true;
        const deadline = util.monoMs(self.io) + @as(i64, self.cfg.timeout_ms);
        const root_uri = encodeUriPath(a, cwd) catch {
            self.fail("out of memory");
            return false;
        };
        const init_id = self.next_id;
        self.next_id += 1;
        const init_req = json.object(a, .{
            .jsonrpc = "2.0",
            .id = init_id,
            .method = "initialize",
            .params = .{
                .processId = null,
                .rootUri = root_uri,
                .capabilities = json.emptyObject(),
                .workspaceFolders = null,
            },
        }) catch {
            self.fail("out of memory");
            return false;
        };
        if (!self.writeFrame(a, init_req)) {
            self.fail("cannot write initialize request to LSP server");
            return false;
        }
        var initialized = false;
        while (util.monoMs(self.io) < deadline) {
            const raw = self.readMessage(a, deadline) orelse break;
            const v = json.parse(a, raw) catch continue;
            if (json.get(v, "id")) |id| {
                if (id == .integer and id.integer == init_id and json.get(v, "method") == null) {
                    if (json.get(v, "error") != null) {
                        self.fail("LSP initialize returned an error");
                        return false;
                    }
                    initialized = true;
                    break;
                }
                if (json.get(v, "method") != null) {
                    // Server request before initialize reply: answer null.
                    _ = self.writeFrame(a, json.object(a, .{ .jsonrpc = "2.0", .id = id, .result = null }) catch continue);
                }
            }
        }
        if (!initialized) {
            self.fail("LSP initialize timed out");
            return false;
        }
        const note = json.object(a, .{ .jsonrpc = "2.0", .method = "initialized", .params = json.emptyObject() }) catch {
            self.fail("out of memory");
            return false;
        };
        if (!self.writeFrame(a, note)) {
            self.fail("cannot write initialized notification to LSP server");
            return false;
        }
        return true;
    }

    fn openDocVersion(self: *Server, a: Allocator, uri: []const u8, text: []const u8) ?i64 {
        self.doc_version += 1;
        const version = self.doc_version;
        const gop = self.open_docs.getOrPut(self.gpa, uri) catch null;
        const was_open = if (gop) |g| blk: {
            const existed = g.found_existing;
            g.value_ptr.* = version;
            if (!existed) {
                // Store a copy of the URI owned by the long-lived arena.
                const key_copy = self.arena.dupe(u8, uri) catch return null;
                // Replace key: remove old borrowed key and insert owned copy.
                _ = self.open_docs.remove(uri);
                self.open_docs.put(self.gpa, key_copy, version) catch return null;
            }
            break :blk existed;
        } else false;
        const params = if (was_open)
            json.object(a, .{
                .jsonrpc = "2.0",
                .method = "textDocument/didChange",
                .params = .{
                    .textDocument = .{ .uri = uri, .version = version },
                    .contentChanges = .{.{ .text = text }},
                },
            }) catch return null
        else
            json.object(a, .{
                .jsonrpc = "2.0",
                .method = "textDocument/didOpen",
                .params = .{
                    .textDocument = .{
                        .uri = uri,
                        .languageId = self.cfg.language_id,
                        .version = version,
                        .text = text,
                    },
                },
            }) catch return null;
        if (!self.writeFrame(a, params)) {
            self.fail("cannot write didOpen/didChange to LSP server");
            return null;
        }
        return version;
    }

    fn writeFrame(self: *Server, a: Allocator, v: json.Value) bool {
        const body = json.stringify(a, v) catch return false;
        const frame = a.print("Content-Length: {d}\r\n\r\n{s}", .{ body.len, body }) catch return false;
        const f = (self.child orelse return false).stdin orelse return false;
        f.writeStreamingAll(self.io, frame) catch return false;
        return true;
    }

    /// Reads one Content-Length framed JSON-RPC message before `deadline_ms`.
    fn readMessage(self: *Server, a: Allocator, deadline_ms: i64) ?[]const u8 {
        const stdout = (self.child orelse return null).stdout orelse return null;
        while (true) {
            if (std.mem.find(u8, self.pending.items, "\r\n\r\n")) |hdr_end| {
                const body_start = hdr_end + 4;
                var content_len: ?usize = null;
                var it = std.mem.splitSequence(u8, self.pending.items[0..hdr_end], "\r\n");
                while (it.next()) |line| {
                    if (std.ascii.startsWithIgnoreCase(line, "content-length:")) {
                        const val = std.mem.trim(u8, line["content-length:".len..], " \t");
                        content_len = std.fmt.parseInt(usize, val, 10) catch null;
                    }
                }
                const clen = content_len orelse {
                    self.fail("malformed LSP Content-Length header");
                    return null;
                };
                if (clen > (16 << 20)) {
                    self.fail("LSP message too large");
                    return null;
                }
                if (self.pending.items.len >= body_start + clen) {
                    const body = a.dupe(u8, self.pending.items[body_start .. body_start + clen]) catch return null;
                    const consumed = body_start + clen;
                    const rest = self.pending.items.len - consumed;
                    @memmove(self.pending.items[0..rest], self.pending.items[consumed..]);
                    self.pending.shrinkRetainingCapacity(rest);
                    return body;
                }
            }
            const now = util.monoMs(self.io);
            const left = deadline_ms - now;
            if (left <= 0) return null;
            var mr_buf: Io.File.MultiReader.Buffer(1) = undefined;
            var mr: Io.File.MultiReader = undefined;
            mr.init(a, self.io, mr_buf.toStreams(), &.{stdout});
            defer mr.deinit();
            const r = mr.reader(0);
            const done = blk: {
                mr.fill(4096, .{ .duration = .{ .raw = .fromMilliseconds(@min(left, 100)), .clock = .awake } }) catch |e| switch (e) {
                    error.Timeout => break :blk false,
                    else => break :blk true,
                };
                break :blk false;
            };
            const got = r.buffered();
            if (got.len > 0) {
                if (self.pending.items.len + got.len > (16 << 20)) {
                    self.fail("LSP output exceeded limit");
                    return null;
                }
                self.pending.appendSlice(self.gpa, got) catch return null;
                r.tossBuffered();
            }
            if (done and got.len == 0) {
                if (mr.streams.contexts()[0].err != null) return null;
            }
        }
    }
};

test "lsp config parses servers and extension matching" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cfgs = try parseConfig(a,
        \\{"servers":[
        \\  {"name":"mock","command":"mock-lsp","args":["--stdio"],"extensions":[".mock","py"],"language_id":"mocklang","timeout_ms":1500,"env":{"FOO":"bar"}},
        \\  {"name":"disabled","command":"nope","extensions":[".txt"],"enabled":false},
        \\  {"name":"missing-cmd","extensions":[".x"]}
        \\]}
    );
    try std.testing.expectEqual(@as(usize, 1), cfgs.len);
    try std.testing.expectEqualStrings("mock", cfgs[0].name);
    try std.testing.expectEqualStrings("mock-lsp", cfgs[0].command);
    try std.testing.expectEqual(@as(usize, 1), cfgs[0].args.len);
    try std.testing.expectEqual(@as(u32, 1500), cfgs[0].timeout_ms);
    try std.testing.expect(extMatches(".mock", "/w/a.mock"));
    try std.testing.expect(extMatches("py", "/w/a.py"));
    try std.testing.expect(!extMatches(".mock", "/w/a.mockx"));
    try std.testing.expectEqualStrings("file:///w/a%20b.mock", try encodeUriPath(a, "/w/a b.mock"));
}

test "lsp diagnostics formatting renders severity, code, and source" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const params = try json.parse(a,
        \\{"uri":"file:///w/a.mock","diagnostics":[
        \\  {"range":{"start":{"line":1,"character":3},"end":{"line":1,"character":6}},"severity":1,"message":"found BAD token","code":"BAD01","source":"mocklsp"},
        \\  {"range":{"start":{"line":4,"character":0},"end":{"line":4,"character":1}},"severity":2,"message":"unused","code":42}
        \\]}
    );
    const text = try formatDiagnostics(a, "a.mock", params);
    try std.testing.expectEqualStrings("a.mock:2:4: error: found BAD token [BAD01] (mocklsp)\na.mock:5:1: warning: unused [42]\n", text);
}
