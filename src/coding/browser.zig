//! Built-in headless browser automation over the Chrome DevTools Protocol.
//!
//! Opt-in via `--browser-tools`. The manager either attaches to an existing
//! loopback CDP WebSocket endpoint (`JIG_CDP_WS=ws://127.0.0.1:9222/...`) or
//! lazily launches a local headless Chrome/Chromium (`JIG_CHROME` overrides
//! auto-detection). Actions: navigate, evaluate, text, screenshot, click, fill, wait, close.
//! Only `ws://` loopback endpoints are supported; screenshots must stay inside
//! the workspace when a path is supplied.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const http = std.http;
const net = std.Io.net;
const json = @import("../support/json.zig");
const util = @import("../support/util.zig");
const platform = @import("../support/platform.zig");

const eql = std.mem.eql;
const ws_guid = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";

/// Locates an executable on PATH (or returns the path itself if it exists).
fn findOnPath(io: Io, env: *const std.process.Environ.Map, name: []const u8) ?[]const u8 {
    if (std.mem.findScalar(u8, name, '/') != null or std.mem.findScalar(u8, name, '\\') != null) {
        return if (util.exists(io, name)) name else null;
    }
    const path_env = util.getenv(env, "PATH");
    const sep: u8 = if (@import("builtin").target.os.tag == .windows) ';' else ':';
    var it = std.mem.splitScalar(u8, path_env, sep);
    while (it.next()) |dir| {
        if (dir.len == 0) continue;
        var buf: [1024]u8 = undefined;
        const candidate = std.mem.print(&buf, "{s}/{s}", .{ dir, name }) catch continue;
        if (util.exists(io, candidate)) return candidate;
    }
    return null;
}

fn findChrome(io: Io, env: *const std.process.Environ.Map) ?[]const u8 {
    const explicit = util.trimSpace(util.getenv(env, "JIG_CHROME"));
    if (explicit.len > 0) return if (util.exists(io, explicit)) explicit else null;
    const fixed: []const []const u8 = switch (@import("builtin").target.os.tag) {
        .macos => &.{
            "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
            "/Applications/Chromium.app/Contents/MacOS/Chromium",
            "/Applications/Microsoft Edge.app/Contents/MacOS/Microsoft Edge",
            "/Applications/Google Chrome Canary.app/Contents/MacOS/Google Chrome Canary",
        },
        .windows => &.{
            "C:\\Program Files\\Google\\Chrome\\Application\\chrome.exe",
            "C:\\Program Files (x86)\\Google\\Chrome\\Application\\chrome.exe",
            "C:\\Program Files (x86)\\Microsoft\\Edge\\Application\\msedge.exe",
        },
        else => &.{},
    };
    for (fixed) |p| {
        if (p.len > 0 and util.exists(io, p)) return p;
    }
    const names = [_][]const u8{ "google-chrome", "google-chrome-stable", "chromium", "chromium-browser", "microsoft-edge", "microsoft-edge-stable" };
    for (names) |n| {
        if (findOnPath(io, env, n)) |p| return p;
    }
    return null;
}

fn isLoopbackHost(host: []const u8) bool {
    return std.ascii.eqlIgnoreCase(host, "127.0.0.1") or std.ascii.eqlIgnoreCase(host, "localhost") or std.mem.eql(u8, host, "[::1]") or std.mem.eql(u8, host, "::1");
}

fn writeStreamAll(stream: *const net.Stream, io: Io, bytes: []const u8) bool {
    var wbuf: [4096]u8 = undefined;
    var sw = stream.writer(io, &wbuf);
    sw.interface.writeAll(bytes) catch return false;
    sw.interface.flush() catch return false;
    return true;
}

const Watchdog = struct {
    io: Io,
    stream: net.Stream,
    deadline_ms: i64,
    done: std.atomic.Value(bool) = .init(false),
    timed_out: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,

    fn start(self: *Watchdog) void {
        self.thread = std.Thread.spawn(.{}, run, .{self}) catch null;
    }

    fn stop(self: *Watchdog) void {
        self.done.store(true, .release);
        if (self.thread) |t| {
            t.join();
            self.thread = null;
        }
    }

    fn run(self: *Watchdog) void {
        while (!self.done.load(.acquire)) {
            if (util.monoMs(self.io) >= self.deadline_ms) {
                self.timed_out.store(true, .release);
                self.stream.shutdown(self.io, .both) catch {};
                return;
            }
            Io.sleep(self.io, Io.Duration.fromMilliseconds(10), .awake) catch {};
        }
    }
};

const Ws = struct {
    io: Io,
    gpa: Allocator,
    stream: net.Stream,
    reader: net.Stream.Reader = undefined,
    rbuf: [8192]u8 = undefined,

    fn initInPlace(self: *Ws, io: Io, gpa: Allocator, stream: net.Stream) void {
        self.io = io;
        self.gpa = gpa;
        self.stream = stream;
        self.reader = stream.reader(io, &self.rbuf);
    }

    fn readExact(self: *Ws, buf: []u8) bool {
        var off: usize = 0;
        while (off < buf.len) {
            const n = self.reader.interface.readSliceShort(buf[off..]) catch return false;
            if (n == 0) return false;
            off += n;
        }
        return true;
    }

    fn sendFrame(self: *Ws, opcode: u8, payload: []const u8) bool {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(self.gpa);
        out.append(self.gpa, 0x80 | (opcode & 0x0f)) catch return false;
        if (payload.len <= 125) {
            out.append(self.gpa, 0x80 | @as(u8, @intCast(payload.len))) catch return false;
        } else if (payload.len <= 0xffff) {
            out.append(self.gpa, 0x80 | 126) catch return false;
            out.append(self.gpa, @intCast((payload.len >> 8) & 0xff)) catch return false;
            out.append(self.gpa, @intCast(payload.len & 0xff)) catch return false;
        } else {
            out.append(self.gpa, 0x80 | 127) catch return false;
            var shift: u6 = 56;
            while (true) {
                out.append(self.gpa, @intCast((@as(u64, payload.len) >> shift) & 0xff)) catch return false;
                if (shift == 0) break;
                shift -= 8;
            }
        }
        var mask: [4]u8 = undefined;
        self.io.random(&mask);
        out.appendSlice(self.gpa, &mask) catch return false;
        const base = out.items.len;
        out.appendSlice(self.gpa, payload) catch return false;
        for (out.items[base..], 0..) |*b, idx| b.* ^= mask[idx % 4];
        return writeStreamAll(&self.stream, self.io, out.items);
    }

    fn sendText(self: *Ws, text: []const u8) bool {
        return self.sendFrame(1, text);
    }

    /// Reads one complete text message (handling fragmentation, ping/pong,
    /// and close) before `deadline_ms`.
    fn readText(self: *Ws, a: Allocator, deadline_ms: i64) ?[]const u8 {
        var buf: std.ArrayList(u8) = .empty;
        while (util.monoMs(self.io) < deadline_ms) {
            var hdr: [2]u8 = undefined;
            if (!self.readExact(&hdr)) return null;
            const fin = (hdr[0] & 0x80) != 0;
            const opcode = hdr[0] & 0x0f;
            const masked = (hdr[1] & 0x80) != 0;
            var len: u64 = hdr[1] & 0x7f;
            if (len == 126) {
                var ext: [2]u8 = undefined;
                if (!self.readExact(&ext)) return null;
                len = (@as(u64, ext[0]) << 8) | ext[1];
            } else if (len == 127) {
                var ext: [8]u8 = undefined;
                if (!self.readExact(&ext)) return null;
                len = 0;
                for (ext) |b| len = (len << 8) | b;
            }
            if (len > (16 << 20)) return null;
            var mask: [4]u8 = .{ 0, 0, 0, 0 };
            if (masked) {
                if (!self.readExact(&mask)) return null;
            }
            const plen: usize = @intCast(len);
            const payload = a.alloc(u8, plen) catch return null;
            if (plen > 0) {
                if (!self.readExact(payload)) return null;
                if (masked) {
                    for (payload, 0..) |*b, idx| b.* ^= mask[idx % 4];
                }
            }
            switch (opcode) {
                0x9 => { // ping -> pong
                    _ = self.sendFrame(0xA, payload);
                    continue;
                },
                0xA => continue, // pong
                0x8 => return null, // close
                0x1, 0x2, 0x0 => {
                    buf.appendSlice(self.gpa, payload) catch return null;
                    if (fin) {
                        const out = a.dupe(u8, buf.items) catch return null;
                        buf.deinit(self.gpa);
                        return out;
                    }
                },
                else => continue,
            }
        }
        buf.deinit(self.gpa);
        return null;
    }
};

pub const ToolResult = struct {
    content: []const u8,
    is_error: bool = false,
};

pub const Manager = struct {
    gpa: Allocator,
    io: Io,
    arena: std.heap.ArenaAllocator,
    child: ?std.process.Child = null,
    ws: ?*Ws = null,
    profile_dir: []const u8 = "",
    last_error: []const u8 = "",
    next_id: i64 = 1,
    page_enabled: bool = false,
    timeout_ms: i64 = 15_000,

    pub fn init(gpa: Allocator, io: Io) Manager {
        return .{ .gpa = gpa, .io = io, .arena = .init(gpa) };
    }

    pub fn deinit(self: *Manager) void {
        self.stop();
        self.arena.deinit();
    }

    pub fn stop(self: *Manager) void {
        if (self.ws) |ws| {
            ws.stream.close(self.io);
            self.gpa.destroy(ws);
            self.ws = null;
        }
        if (self.child) |*c| {
            var tmp: std.heap.ArenaAllocator = .init(self.gpa);
            defer tmp.deinit();
            platform.killTree(tmp.allocator(), self.io, c);
            _ = c.wait(self.io) catch {};
            self.child = null;
        }
        if (self.profile_dir.len > 0) {
            Io.Dir.cwd().deleteTree(self.io, self.profile_dir) catch {};
            self.profile_dir = "";
        }
        self.page_enabled = false;
    }

    fn setErr(self: *Manager, msg: []const u8) void {
        self.last_error = self.arena.allocator().dupe(u8, msg) catch msg;
    }

    fn errorResult(self: *Manager, a: Allocator) ToolResult {
        const msg = if (self.last_error.len > 0) self.last_error else "browser is not available";
        return .{ .content = a.dupe(u8, msg) catch msg, .is_error = true };
    }

    fn httpGetLocal(self: *Manager, a: Allocator, port: u16, path: []const u8) ?[]const u8 {
        var client: http.Client = .{ .allocator = self.gpa, .io = self.io };
        defer client.deinit();
        const url = a.print("http://127.0.0.1:{d}{s}", .{ port, path }) catch return null;
        const uri = std.Uri.parse(url) catch return null;
        var req = client.request(.GET, uri, .{
            .keep_alive = false,
            .redirect_behavior = .unhandled,
            .headers = .{ .user_agent = .{ .override = "jig-browser" } },
        }) catch return null;
        defer req.deinit();
        req.sendBodiless() catch return null;
        var response = req.receiveHead(&.{}) catch return null;
        if (@backingInt(response.head.status) >= 400) return null;
        var tbuf: [8192]u8 = undefined;
        const r = response.reader(&tbuf);
        return r.allocRemaining(a, .limited(1 << 20)) catch null;
    }

    fn connectWs(self: *Manager, a: Allocator, ws_url: []const u8) ?*Ws {
        const uri = std.Uri.parse(ws_url) catch {
            self.setErr("invalid CDP WebSocket URL");
            return null;
        };
        if (!std.ascii.eqlIgnoreCase(uri.scheme, "ws")) {
            self.setErr("only ws:// loopback CDP endpoints are supported");
            return null;
        }
        var hbuf: [net.HostName.max_len]u8 = undefined;
        const host = net.HostName.fromUri(uri, &hbuf) catch {
            self.setErr("invalid CDP WebSocket host");
            return null;
        };
        if (!isLoopbackHost(host.bytes)) {
            self.setErr("CDP WebSocket endpoint must be a loopback address");
            return null;
        }
        const port: u16 = uri.port orelse 80;
        const rest = if (std.mem.find(u8, ws_url, "://")) |i| ws_url[i + 3 ..] else ws_url;
        const slash = std.mem.findScalar(u8, rest, '/') orelse rest.len;
        const path = if (slash < rest.len) rest[slash..] else "/";
        const addr: net.IpAddress = .{ .ip4 = .loopback(port) };
        const stream = addr.connect(self.io, .{ .mode = .stream }) catch |e| {
            self.setErr(a.print("cannot connect to CDP endpoint: {s}", .{@errorName(e)}) catch "cannot connect to CDP endpoint");
            return null;
        };
        const ws = self.gpa.create(Ws) catch {
            stream.close(self.io);
            self.setErr("out of memory");
            return null;
        };
        ws.initInPlace(self.io, self.gpa, stream);
        var nonce: [16]u8 = undefined;
        self.io.random(&nonce);
        var key_buf: [24]u8 = undefined;
        const key = std.base64.standard.Encoder.encode(&key_buf, &nonce);
        const req_text = a.print(
            "GET {s} HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: {s}\r\nSec-WebSocket-Version: 13\r\n\r\n",
            .{ path, port, key },
        ) catch {
            self.gpa.destroy(ws);
            self.setErr("out of memory");
            return null;
        };
        if (!writeStreamAll(&stream, self.io, req_text)) {
            self.gpa.destroy(ws);
            self.setErr("cannot send WebSocket handshake");
            return null;
        }
        // Read response headers one byte at a time (keeps frame bytes in the reader).
        var header_buf: [4096]u8 = undefined;
        var hlen: usize = 0;
        var saw_end = false;
        while (hlen < header_buf.len) {
            const b = ws.reader.interface.takeByte() catch break;
            header_buf[hlen] = b;
            hlen += 1;
            if (hlen >= 4 and eql(u8, header_buf[hlen - 4 .. hlen], "\r\n\r\n")) {
                saw_end = true;
                break;
            }
        }
        if (!saw_end or std.mem.find(u8, header_buf[0..hlen], " 101 ") == null) {
            self.gpa.destroy(ws);
            self.setErr("CDP WebSocket handshake failed");
            return null;
        }
        // Verify Sec-WebSocket-Accept when present.
        var sha = std.crypto.hash.Sha1.init(.{});
        sha.update(key);
        sha.update(ws_guid);
        var digest: [20]u8 = undefined;
        sha.final(&digest);
        var acc_buf: [32]u8 = undefined;
        const expected = std.base64.standard.Encoder.encode(&acc_buf, &digest);
        if (std.ascii.findIgnoreCase(header_buf[0..hlen], "sec-websocket-accept:")) |pos| {
            const line_end = std.mem.findScalarPos(u8, header_buf[0..hlen], pos, '\r') orelse hlen;
            const val = std.mem.trim(u8, header_buf[pos + "sec-websocket-accept:".len .. line_end], " \t");
            if (!eql(u8, val, expected)) {
                self.gpa.destroy(ws);
                self.setErr("CDP WebSocket accept mismatch");
                return null;
            }
        }
        self.ws = ws;
        return ws;
    }

    fn looksLikeWsUrl(s: []const u8) bool {
        return std.mem.startsWith(u8, s, "ws://") or std.mem.startsWith(u8, s, "wss://");
    }

    fn ensureConnected(self: *Manager, a: Allocator, cwd: []const u8, agent_dir: []const u8, env: *const std.process.Environ.Map, child_env: *const std.process.Environ.Map) bool {
        if (self.ws != null) return true;
        const attach = util.trimSpace(util.getenv(env, "JIG_CDP_WS"));
        if (attach.len > 0) {
            return self.connectWs(a, attach) != null;
        }
        // Launch headless Chrome with a fresh profile and ephemeral loopback port.
        const chrome_raw = findChrome(self.io, env) orelse {
            self.setErr("no Chrome/Chromium executable found; set JIG_CHROME or JIG_CDP_WS");
            return false;
        };
        const chrome = self.arena.allocator().dupe(u8, chrome_raw) catch chrome_raw;
        var listener = (net.IpAddress{ .ip4 = .loopback(0) }).listen(self.io, .{ .reuse_address = false }) catch |e| {
            self.setErr(a.print("cannot allocate browser port: {s}", .{@errorName(e)}) catch "cannot allocate browser port");
            return false;
        };
        const port = listener.socket.address.getPort();
        listener.deinit(self.io);
        const id = util.newId(self.arena.allocator(), self.io, "br") catch "br";
        const profile = util.join(self.arena.allocator(), &.{ agent_dir, "tmp", a.print("browser-profile-{s}", .{id}) catch "browser-profile" }) catch {
            self.setErr("out of memory");
            return false;
        };
        Io.Dir.cwd().createDirPath(self.io, profile) catch {};
        self.profile_dir = profile;
        var args: std.ArrayList([]const u8) = .empty;
        const aa = self.arena.allocator();
        args.append(aa, chrome) catch return false;
        const fixed = [_][]const u8{ "--headless=new", "--disable-gpu", "--no-first-run", "--no-default-browser-check", "--disable-extensions", "--disable-background-networking", "--disable-sync", "--mute-audio", "--hide-scrollbars", "--use-mock-keychain", "--remote-debugging-address=127.0.0.1" };
        for (fixed) |f| args.append(aa, f) catch return false;
        if (util.getenv(env, "JIG_CHROME_NO_SANDBOX").len > 0) args.append(aa, "--no-sandbox") catch {};
        args.append(aa, aa.print("--remote-debugging-port={d}", .{port}) catch return false) catch return false;
        args.append(aa, aa.print("--user-data-dir={s}", .{profile}) catch return false) catch return false;
        args.append(aa, "about:blank") catch return false;
        self.child = std.process.spawn(self.io, .{
            .argv = args.items,
            .cwd = if (cwd.len > 0) .{ .path = cwd } else .inherit,
            .environ_map = child_env,
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        }) catch |e| {
            self.setErr(a.print("cannot start Chrome: {s}", .{@errorName(e)}) catch "cannot start Chrome");
            self.stop();
            return false;
        };
        const deadline = util.monoMs(self.io) + 10_000;
        while (util.monoMs(self.io) < deadline) {
            if (self.httpGetLocal(a, port, "/json/list")) |body| {
                if (json.parse(a, body)) |list| {
                    if (list == .array) {
                        for (list.array.items) |entry| {
                            const ws_url = json.str(entry, "webSocketDebuggerUrl");
                            if (ws_url.len > 0 and (json.str(entry, "type").len == 0 or eql(u8, json.str(entry, "type"), "page"))) {
                                if (self.connectWs(a, ws_url) != null) return true;
                                break;
                            }
                        }
                    }
                } else |_| {}
            }
            Io.sleep(self.io, Io.Duration.fromMilliseconds(100), .awake) catch {};
        }
        self.setErr("timed out waiting for Chrome DevTools endpoint");
        self.stop();
        return false;
    }

    fn cdpCall(self: *Manager, a: Allocator, method: []const u8, params: json.Value) ?json.Value {
        const ws = self.ws orelse return null;
        const id = self.next_id;
        self.next_id += 1;
        const req_obj = json.object(a, .{ .id = id, .method = method, .params = params }) catch return null;
        const req_text = json.stringify(a, req_obj) catch return null;
        const deadline = util.monoMs(self.io) + self.timeout_ms;
        var wd: Watchdog = .{ .io = self.io, .stream = ws.stream, .deadline_ms = deadline };
        wd.start();
        defer wd.stop();
        if (!ws.sendText(req_text)) {
            self.setErr("cannot write CDP command");
            return null;
        }
        while (util.monoMs(self.io) < deadline) {
            const raw = ws.readText(a, deadline) orelse break;
            const v = json.parse(a, raw) catch continue;
            const rid = json.intOr(v, "id", -1);
            if (rid == id) {
                if (json.get(v, "error")) |e| {
                    self.setErr(a.print("CDP {s} error: {s}", .{ method, json.strOr(e, "message", "unknown error") }) catch "CDP error");
                    return null;
                }
                return json.get(v, "result") orelse json.emptyObject();
            }
        }
        if (wd.timed_out.load(.acquire)) self.setErr(a.print("CDP {s} timed out", .{method}) catch "CDP timed out");
        return null;
    }

    const EvalOutcome = struct { ok: bool, text: []const u8, is_error: bool = false };

    fn evaluateText(self: *Manager, a: Allocator, expression: []const u8) EvalOutcome {
        const res = self.cdpCall(a, "Runtime.evaluate", json.object(a, .{
            .expression = expression,
            .returnByValue = true,
            .awaitPromise = true,
        }) catch return .{ .ok = false, .text = "out of memory", .is_error = true }) orelse {
            return .{ .ok = false, .text = if (self.last_error.len > 0) self.last_error else "CDP evaluate failed", .is_error = true };
        };
        if (json.get(res, "exceptionDetails")) |ex| {
            const exc = json.get(ex, "exception") orelse json.emptyObject();
            const desc = json.strOr(exc, "description", json.strOr(ex, "text", "script exception"));
            return .{ .ok = false, .text = util.firstLine(desc, 800), .is_error = true };
        }
        const result = json.get(res, "result") orelse json.emptyObject();
        const value = json.get(result, "value") orelse json.Value.null;
        const text = switch (value) {
            .string => |s| a.dupe(u8, s) catch "",
            .null => a.dupe(u8, "null") catch "",
            else => json.stringify(a, value) catch "",
        };
        return .{ .ok = true, .text = text };
    }

    pub fn run(self: *Manager, a: Allocator, input: json.Value, cwd: []const u8, agent_dir: []const u8, env: *const std.process.Environ.Map, child_env: *const std.process.Environ.Map) ToolResult {
        const action = std.mem.trim(u8, json.str(input, "action"), " \t\r\n");
        if (action.len == 0) return .{ .content = "action is required (navigate, evaluate, text, screenshot, click, fill, wait, close)", .is_error = true };
        if (eql(u8, action, "close")) {
            self.stop();
            return .{ .content = "Browser closed." };
        }
        if (!self.ensureConnected(a, cwd, agent_dir, env, child_env)) return self.errorResult(a);
        if (!self.page_enabled) {
            if (self.cdpCall(a, "Page.enable", json.emptyObject())) |_| {
                self.page_enabled = true;
            } else {
                return self.errorResult(a);
            }
        }
        if (eql(u8, action, "navigate")) {
            const url = std.mem.trim(u8, json.str(input, "url"), " \t\r\n");
            if (url.len == 0) return .{ .content = "url is required", .is_error = true };
            if (!std.ascii.startsWithIgnoreCase(url, "http://") and !std.ascii.startsWithIgnoreCase(url, "https://")) {
                return .{ .content = "navigate only supports http:// and https:// URLs", .is_error = true };
            }
            _ = self.cdpCall(a, "Page.navigate", json.object(a, .{ .url = url }) catch return .{ .content = "out of memory", .is_error = true }) orelse return self.errorResult(a);
            const ready_expr = "document.readyState";
            var ready = false;
            const deadline = util.monoMs(self.io) + 10_000;
            while (util.monoMs(self.io) < deadline) {
                const r = self.evaluateText(a, ready_expr);
                if (r.ok and eql(u8, std.mem.trim(u8, r.text, " \t\r\n"), "complete")) {
                    ready = true;
                    break;
                }
                Io.sleep(self.io, Io.Duration.fromMilliseconds(100), .awake) catch {};
            }
            if (!ready) return .{ .content = "navigation timed out waiting for document.readyState=complete", .is_error = true };
            const title = self.evaluateText(a, "document.title");
            const href = self.evaluateText(a, "location.href");
            return .{ .content = a.print("Navigated to {s}\\nTitle: {s}\\nURL: {s}", .{ url, if (title.ok) title.text else "", if (href.ok) href.text else url }) catch "navigated" };
        }
        if (eql(u8, action, "evaluate")) {
            const expr = json.str(input, "expression");
            if (expr.len == 0) return .{ .content = "expression is required", .is_error = true };
            const r = self.evaluateText(a, expr);
            return .{ .content = r.text, .is_error = r.is_error };
        }
        if (eql(u8, action, "text")) {
            const sel = json.str(input, "selector");
            const expr = if (sel.len > 0) blk: {
                const quoted = json.quote(a, sel) catch return .{ .content = "out of memory", .is_error = true };
                break :blk a.print("(function(){{var e=document.querySelector({s});return e?(e.innerText||e.textContent||''):'';}})()", .{quoted}) catch return .{ .content = "out of memory", .is_error = true };
            } else "document.body ? document.body.innerText : ''";
            const r = self.evaluateText(a, expr);
            return .{ .content = r.text, .is_error = r.is_error };
        }
        if (eql(u8, action, "click")) {
            const sel = std.mem.trim(u8, json.str(input, "selector"), " \t\r\n");
            if (sel.len == 0) return .{ .content = "selector is required for click", .is_error = true };
            const sel_q = json.quote(a, sel) catch return .{ .content = "out of memory", .is_error = true };
            const expr = a.print("(function(){{/*jig-click*/var e=document.querySelector({s});if(!e)return 'JIG_NOT_FOUND';e.scrollIntoView({{block:'center'}});e.click();return 'JIG_CLICKED';}})()", .{sel_q}) catch return .{ .content = "out of memory", .is_error = true };
            const r = self.evaluateText(a, expr);
            if (!r.ok) return .{ .content = r.text, .is_error = true };
            const rt = std.mem.trim(u8, r.text, " \t\r\n");
            if (eql(u8, rt, "JIG_NOT_FOUND")) return .{ .content = a.print("element not found: {s}", .{sel}) catch "element not found", .is_error = true };
            if (!eql(u8, rt, "JIG_CLICKED")) return .{ .content = a.print("unexpected click result: {s}", .{util.firstLine(rt, 200)}) catch "click failed", .is_error = true };
            return .{ .content = a.print("Clicked {s}", .{sel}) catch "clicked" };
        }
        if (eql(u8, action, "fill")) {
            const sel = std.mem.trim(u8, json.str(input, "selector"), " \t\r\n");
            if (sel.len == 0) return .{ .content = "selector is required for fill", .is_error = true };
            const value = if (json.get(input, "value") != null) json.str(input, "value") else json.str(input, "text");
            const sel_q = json.quote(a, sel) catch return .{ .content = "out of memory", .is_error = true };
            const val_q = json.quote(a, value) catch return .{ .content = "out of memory", .is_error = true };
            const expr = a.print("(function(){{/*jig-fill*/var e=document.querySelector({s});if(!e)return 'JIG_NOT_FOUND';e.focus();if('value' in e){{e.value={s};}}else{{e.textContent={s};}}e.dispatchEvent(new Event('input',{{bubbles:true}}));e.dispatchEvent(new Event('change',{{bubbles:true}}));return 'JIG_FILLED';}})()", .{ sel_q, val_q, val_q }) catch return .{ .content = "out of memory", .is_error = true };
            const r = self.evaluateText(a, expr);
            if (!r.ok) return .{ .content = r.text, .is_error = true };
            const rt = std.mem.trim(u8, r.text, " \t\r\n");
            if (eql(u8, rt, "JIG_NOT_FOUND")) return .{ .content = a.print("element not found: {s}", .{sel}) catch "element not found", .is_error = true };
            if (!eql(u8, rt, "JIG_FILLED")) return .{ .content = a.print("unexpected fill result: {s}", .{util.firstLine(rt, 200)}) catch "fill failed", .is_error = true };
            return .{ .content = a.print("Filled {s}", .{sel}) catch "filled" };
        }
        if (eql(u8, action, "wait")) {
            const sel = std.mem.trim(u8, json.str(input, "selector"), " \t\r\n");
            const raw_to = json.intOr(input, "timeout_ms", 5_000);
            const timeout: i64 = @intCast(std.math.clamp(raw_to, 100, 60_000));
            const deadline = util.monoMs(self.io) + timeout;
            const sel_q = if (sel.len > 0) (json.quote(a, sel) catch return .{ .content = "out of memory", .is_error = true }) else "";
            while (true) {
                const expr = if (sel.len > 0)
                    (a.print("(function(){{/*jig-wait*/return document.querySelector({s})?'JIG_FOUND':'JIG_MISSING';}})()", .{sel_q}) catch return .{ .content = "out of memory", .is_error = true })
                else
                    "document.readyState";
                const r = self.evaluateText(a, expr);
                if (r.ok) {
                    const rt = std.mem.trim(u8, r.text, " \t\r\n");
                    if ((sel.len > 0 and eql(u8, rt, "JIG_FOUND")) or (sel.len == 0 and eql(u8, rt, "complete"))) {
                        return .{ .content = if (sel.len > 0) (a.print("Element appeared: {s}", .{sel}) catch "element appeared") else "Page ready" };
                    }
                }
                if (util.monoMs(self.io) >= deadline) {
                    return .{ .content = if (sel.len > 0) (a.print("timed out waiting for selector: {s}", .{sel}) catch "wait timed out") else "timed out waiting for page ready", .is_error = true };
                }
                Io.sleep(self.io, Io.Duration.fromMilliseconds(100), .awake) catch {};
            }
        }
        if (eql(u8, action, "screenshot")) {
            const full = json.boolOr(input, "full_page", false);
            const res = self.cdpCall(a, "Page.captureScreenshot", json.object(a, .{ .format = "png", .captureBeyondViewport = full }) catch return .{ .content = "out of memory", .is_error = true }) orelse return self.errorResult(a);
            const b64 = json.str(res, "data");
            if (b64.len == 0) return .{ .content = "CDP screenshot returned no data", .is_error = true };
            const dec_len = std.base64.standard.Decoder.calcSizeForSlice(b64) catch return .{ .content = "invalid screenshot base64", .is_error = true };
            const bytes = a.alloc(u8, dec_len) catch return .{ .content = "out of memory", .is_error = true };
            std.base64.standard.Decoder.decode(bytes, b64) catch return .{ .content = "invalid screenshot base64", .is_error = true };
            const raw_path = std.mem.trim(u8, json.str(input, "path"), " \t\r\n");
            var out_path: []const u8 = undefined;
            if (raw_path.len > 0) {
                const canon_cwd = util.canonicalPath(a, self.io, env, cwd, cwd) catch cwd;
                const abs = util.canonicalPath(a, self.io, env, canon_cwd, raw_path) catch return .{ .content = "cannot resolve screenshot path", .is_error = true };
                const prefix_ok = std.mem.startsWith(u8, abs, canon_cwd) and (abs.len == canon_cwd.len or abs[canon_cwd.len] == '/' or abs[canon_cwd.len] == '\\');
                if (!prefix_ok) return .{ .content = "screenshot path must be inside the workspace", .is_error = true };
                out_path = abs;
            } else {
                const dir = util.join(a, &.{ agent_dir, "tmp", "browser-shots" }) catch return .{ .content = "out of memory", .is_error = true };
                Io.Dir.cwd().createDirPath(self.io, dir) catch {};
                const id = util.newId(a, self.io, "shot") catch "shot";
                out_path = util.join(a, &.{ dir, a.print("{s}.png", .{id}) catch "shot.png" }) catch return .{ .content = "out of memory", .is_error = true };
            }
            const parent = util.dirname(out_path);
            if (parent.len > 0) Io.Dir.cwd().createDirPath(self.io, parent) catch {};
            util.writeFile(self.io, out_path, bytes) catch |e| return .{ .content = a.print("cannot write screenshot: {s}", .{@errorName(e)}) catch "cannot write screenshot", .is_error = true };
            return .{ .content = a.print("Saved screenshot to {s} ({d} bytes)", .{ out_path, bytes.len }) catch "saved screenshot" };
        }
        return .{ .content = a.print("unknown browser action: {s} (use navigate, evaluate, text, screenshot, click, fill, wait, close)", .{action}) catch "unknown browser action", .is_error = true };
    }
};

test "browser helper predicates" {
    try std.testing.expect(isLoopbackHost("127.0.0.1"));
    try std.testing.expect(isLoopbackHost("localhost"));
    try std.testing.expect(!isLoopbackHost("example.com"));
    try std.testing.expect(Manager.looksLikeWsUrl("ws://127.0.0.1:9222/devtools/page/1"));
    try std.testing.expect(!Manager.looksLikeWsUrl("http://127.0.0.1:9222/"));
}
