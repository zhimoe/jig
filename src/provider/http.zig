//! Minimal HTTP(S) client over `std.http` (TLS included, no libcurl).
//! One client can be shared by threads: std.http opens connections thread-safely; each request is local.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const http = std.http;
const json = @import("../support/json.zig");
const util = @import("../support/util.zig");
const sse = @import("sse.zig");
const version = @import("build_options").version;
const Cancel = @import("../support/cancel.zig").Cancel;

pub const Header = http.Header;
pub const user_agent = "jig/" ++ version;

pub const Timeouts = struct {
    /// Maximum ms waiting for TCP connect + HTTP response headers (0 = disabled).
    connect_ms: u32 = 30_000,
    /// Maximum ms of silence between consecutive stream chunks (0 = disabled).
    idle_ms: u32 = 90_000,
    /// Maximum total ms for the entire streaming HTTP call (0 = disabled).
    total_ms: u32 = 0,
};

pub const TerminationReason = enum(u8) {
    none = 0,
    cancelled = 1,
    connect_timeout = 2,
    idle_timeout = 3,
    total_timeout = 4,
    http_error = 5,
    stream_error = 6,
};

pub const Stream = struct {
    status: u16 = 0,
    err_body: []const u8 = "",
    net_err: []const u8 = "",
    cancelled: bool = false,
    termination: TerminationReason = .none,
    /// Set when a 2xx response was not an SSE stream and was delivered to the
    /// handler as a single "message" event.
    plain: bool = false,

    pub fn ok(s: Stream) bool {
        return s.termination == .none and !s.cancelled and s.net_err.len == 0 and s.status >= 200 and s.status < 300;
    }

    pub fn retryable(s: Stream) bool {
        if (s.cancelled or s.termination == .cancelled or s.termination == .total_timeout) return false;
        if (s.termination == .connect_timeout or s.termination == .idle_timeout or s.termination == .stream_error) return true;
        if (s.net_err.len > 0) return true;
        return switch (s.status) {
            408, 409, 425, 429, 500, 502, 503, 504, 529 => true,
            else => false,
        };
    }

    pub fn errorMessage(a: Allocator, s: Stream) Allocator.Error![]const u8 {
        if (s.cancelled or s.termination == .cancelled) return "cancelled";
        if (s.termination == .connect_timeout) return "connect timeout";
        if (s.termination == .idle_timeout) return "stream idle timeout";
        if (s.termination == .total_timeout) return "request total timeout";
        if (s.net_err.len > 0) return s.net_err;
        const raw = s.err_body;
        var msg = raw;
        if (json.parseOrNull(a, raw)) |parsed| {
            var v = parsed;
            if (v == .array and v.array.items.len > 0) v = v.array.items[0];
            if (json.get(v, "error")) |e| {
                msg = if (json.asStr(e)) |es| es else json.strOr(e, "message", raw);
            } else if (json.str(v, "message").len > 0) {
                msg = json.str(v, "message");
            }
        }
        return a.print("HTTP {d}: {s}", .{ s.status, util.firstLine(util.trimSpace(msg), 500) });
    }
};

const StreamWatchdog = struct {
    io: Io,
    cancel: ?*const Cancel,
    extra_cancel: ?*const Cancel = null,
    timeouts: Timeouts,
    start_ms: i64,
    /// 0 = connect/head, 1 = streaming body, 2 = done
    phase: std.atomic.Value(u8) = .init(0),
    last_activity_ms: std.atomic.Value(i64) = .init(0),
    triggered: std.atomic.Value(TerminationReason) = .init(.none),
    stream_mutex: Io.Mutex = .init,
    active_stream: ?Io.net.Stream = null,
    thread: ?std.Thread = null,

    fn isCancelled(self: *const StreamWatchdog) bool {
        if (self.cancel) |c| if (c.requested()) return true;
        if (self.extra_cancel) |c| if (c.requested()) return true;
        return false;
    }

    fn start(self: *StreamWatchdog) void {
        self.last_activity_ms.store(self.start_ms, .release);
        if (self.cancel == null and self.extra_cancel == null and self.timeouts.connect_ms == 0 and self.timeouts.idle_ms == 0 and self.timeouts.total_ms == 0) {
            return;
        }
        self.thread = std.Thread.spawn(.{}, run, .{self}) catch null;
    }

    fn setStream(self: *StreamWatchdog, s: Io.net.Stream) void {
        self.stream_mutex.lockUncancelable(self.io);
        self.active_stream = s;
        self.stream_mutex.unlock(self.io);
        // If already triggered before stream was registered, shut it down right away.
        if (self.triggered.load(.acquire) != .none) {
            s.shutdown(self.io, .both) catch {};
        }
    }

    fn clearStream(self: *StreamWatchdog) void {
        self.stream_mutex.lockUncancelable(self.io);
        self.active_stream = null;
        self.stream_mutex.unlock(self.io);
    }

    fn enterStreaming(self: *StreamWatchdog) void {
        self.last_activity_ms.store(util.monoMs(self.io), .release);
        self.phase.store(1, .release);
    }

    fn touch(self: *StreamWatchdog) void {
        self.last_activity_ms.store(util.monoMs(self.io), .release);
    }

    fn stopAndJoin(self: *StreamWatchdog) void {
        self.phase.store(2, .release);
        self.clearStream();
        if (self.thread) |t| {
            t.join();
            self.thread = null;
        }
    }

    fn fire(self: *StreamWatchdog, reason: TerminationReason) void {
        if (self.triggered.cmpxchgStrong(.none, reason, .acq_rel, .acquire) == null) {
            self.stream_mutex.lockUncancelable(self.io);
            const st = self.active_stream;
            self.stream_mutex.unlock(self.io);
            if (st) |s| s.shutdown(self.io, .both) catch {};
        }
    }

    fn run(self: *StreamWatchdog) void {
        while (self.phase.load(.acquire) != 2) {
            if (self.isCancelled()) {
                self.fire(.cancelled);
                return;
            }
            const now = util.monoMs(self.io);
            if (self.timeouts.total_ms > 0 and now - self.start_ms >= @as(i64, self.timeouts.total_ms)) {
                self.fire(.total_timeout);
                return;
            }
            const ph = self.phase.load(.acquire);
            if (ph == 0) {
                if (self.timeouts.connect_ms > 0 and now - self.start_ms >= @as(i64, self.timeouts.connect_ms)) {
                    self.fire(.connect_timeout);
                    return;
                }
            } else if (ph == 1) {
                if (self.timeouts.idle_ms > 0) {
                    const last = self.last_activity_ms.load(.acquire);
                    if (now - last >= @as(i64, self.timeouts.idle_ms)) {
                        self.fire(.idle_timeout);
                        return;
                    }
                }
            }
            Io.sleep(self.io, Io.Duration.fromMilliseconds(15), .awake) catch {};
        }
    }
};

pub const Fetched = struct {
    status: u16 = 0,
    body: []const u8 = "",
    content_type: []const u8 = "",
    location: []const u8 = "",
    err: []const u8 = "",
};

fn shouldBypassProxy(host_in: []const u8, no_proxy: []const u8) bool {
    if (no_proxy.len == 0 or host_in.len == 0) return false;
    var host = host_in;
    if (host.len >= 2 and host[0] == '[' and host[host.len - 1] == ']') host = host[1 .. host.len - 1];
    var it = std.mem.splitScalar(u8, no_proxy, ',');
    while (it.next()) |raw_entry| {
        var entry = util.trimSpace(raw_entry);
        if (entry.len == 0) continue;
        if (std.mem.eql(u8, entry, "*")) return true;
        if (entry.len >= 2 and entry[0] == '[' and entry[entry.len - 1] == ']') {
            entry = entry[1 .. entry.len - 1];
        } else if (std.mem.countScalar(u8, entry, ':') == 1) {
            if (std.mem.findScalar(u8, entry, ':')) |c| entry = entry[0..c];
        }
        if (entry.len == 0) continue;
        if (std.ascii.eqlIgnoreCase(host, entry)) return true;
        if (entry[0] == '.') {
            if (std.ascii.endsWithIgnoreCase(host, entry) or std.ascii.eqlIgnoreCase(host, entry[1..])) return true;
        } else if (host.len > entry.len and host[host.len - entry.len - 1] == '.' and std.ascii.endsWithIgnoreCase(host, entry)) {
            return true;
        }
    }
    return false;
}

fn shouldBypassUri(uri: std.Uri, no_proxy: []const u8) bool {
    if (no_proxy.len == 0) return false;
    const host_comp = uri.host orelse return false;
    var hbuf: [std.Io.net.HostName.max_len + 64]u8 = undefined;
    const host = host_comp.toRaw(&hbuf) catch return false;
    return shouldBypassProxy(host, no_proxy);
}

pub const Http = struct {
    io: Io,
    gpa: Allocator,
    proxy_arena: std.heap.ArenaAllocator,
    no_proxy: []const u8 = "",
    /// HTTP CONNECT proxy for `https://` requests. Handled explicitly with a
    /// TLS upgrade after `CONNECT` because Zig 0.17.1 `std.http.Client.connectProxied`
    /// returns the plain proxy connection without wrapping it in TLS.
    https_proxy: ?*http.Client.Proxy = null,
    client: http.Client,
    direct_client: http.Client,

    pub fn init(io: Io, gpa: Allocator) Http {
        return .{
            .io = io,
            .gpa = gpa,
            .proxy_arena = .init(gpa),
            .client = .{ .allocator = gpa, .io = io },
            .direct_client = .{ .allocator = gpa, .io = io },
        };
    }

    /// Loads `HTTP_PROXY` / `HTTPS_PROXY` / `ALL_PROXY` / `NO_PROXY` from `env`.
    /// Must be called before issuing any requests on this client.
    pub fn loadEnvProxies(self: *Http, env: *const std.process.Environ.Map) void {
        const a = self.proxy_arena.allocator();
        self.client.initDefaultProxies(a, env) catch {};
        self.https_proxy = self.client.https_proxy;
        self.client.https_proxy = null;
        const np = util.trimSpace(if (util.getenv(env, "no_proxy").len > 0) util.getenv(env, "no_proxy") else util.getenv(env, "NO_PROXY"));
        if (np.len > 0) self.no_proxy = a.dupe(u8, np) catch "";
    }

    pub fn deinit(self: *Http) void {
        self.client.deinit();
        self.direct_client.deinit();
        self.proxy_arena.deinit();
    }

    fn httpsConnectProxy(self: *const Http, uri: std.Uri) ?*http.Client.Proxy {
        if (http.Client.Protocol.fromUri(uri) != .tls) return null;
        if (shouldBypassUri(uri, self.no_proxy)) return null;
        const proxy = self.https_proxy orelse return null;
        if (proxy.protocol != .plain) return null;
        return proxy;
    }

    fn ensureCaBundle(self: *Http) !void {
        if (http.Client.disable_tls) return error.TlsInitializationFailed;
        {
            try self.client.ca_bundle_lock.lockShared(self.io);
            defer self.client.ca_bundle_lock.unlockShared(self.io);
            if (self.client.now != null) return;
        }
        var bundle: std.crypto.Certificate.Bundle = .empty;
        defer bundle.deinit(self.client.allocator);
        const now = Io.Clock.real.now(self.io);
        bundle.rescan(self.client.allocator, self.io, now) catch |err| switch (err) {
            error.Canceled => |e| return e,
            else => return error.CertificateBundleLoadFailure,
        };
        try self.client.ca_bundle_lock.lock(self.io);
        defer self.client.ca_bundle_lock.unlock(self.io);
        if (self.client.now != null) return;
        self.client.now = now;
        std.mem.swap(std.crypto.Certificate.Bundle, &self.client.ca_bundle, &bundle);
    }

    const ProxiedTlsSession = struct {
        gpa: Allocator,
        io: Io,
        stream: Io.net.Stream,
        buf: []u8,
        stream_reader: Io.net.Stream.Reader,
        stream_writer: Io.net.Stream.Writer,
        tls_client: std.crypto.tls.Client,
        http_reader: http.Reader,

        fn openAndSend(
            http_self: *Http,
            proxy: *const http.Client.Proxy,
            method: http.Method,
            uri: std.Uri,
            headers: []const Header,
            body: ?[]const u8,
            wd: ?*StreamWatchdog,
        ) !*ProxiedTlsSession {
            if (http.Client.disable_tls) return error.TlsInitializationFailed;
            var host_buf: [Io.net.HostName.max_len]u8 = undefined;
            const target_host = Io.net.HostName.fromUri(uri, &host_buf) catch |err| switch (err) {
                error.UriMissingHost => return error.UriMissingHost,
                else => return error.InvalidHostName,
            };
            const target_port: u16 = uri.port orelse 443;

            const tls_buf_size = http_self.client.tls_buffer_size;
            const read_buf_size = http_self.client.read_buffer_size;
            const write_buf_size = http_self.client.write_buffer_size;
            const tls_read_len = tls_buf_size + read_buf_size;
            const total_buf_len = tls_read_len + tls_buf_size + write_buf_size + tls_buf_size;

            const sess = try http_self.gpa.create(ProxiedTlsSession);
            errdefer http_self.gpa.destroy(sess);
            const buf = try http_self.gpa.alloc(u8, total_buf_len);
            errdefer http_self.gpa.free(buf);

            const tls_read_buf = buf[0..tls_read_len];
            const tls_write_buf = buf[tls_read_len..][0..tls_buf_size];
            const socket_write_buf = buf[tls_read_len + tls_buf_size ..][0..write_buf_size];
            const socket_read_buf = buf[tls_read_len + tls_buf_size + write_buf_size ..][0..tls_buf_size];

            var stream = try proxy.host.connect(http_self.io, proxy.port, .{ .mode = .stream });
            errdefer stream.close(http_self.io);
            if (wd) |w| w.setStream(stream);

            sess.* = .{
                .gpa = http_self.gpa,
                .io = http_self.io,
                .stream = stream,
                .buf = buf,
                .stream_reader = stream.reader(http_self.io, socket_read_buf),
                .stream_writer = stream.writer(http_self.io, tls_write_buf),
                .tls_client = undefined,
                .http_reader = undefined,
            };

            // 1. Establish HTTP CONNECT tunnel through the proxy.
            const sw = &sess.stream_writer.interface;
            try sw.print("CONNECT {s}:{d} HTTP/1.1\r\nHost: {s}:{d}\r\n", .{
                target_host.bytes,
                target_port,
                target_host.bytes,
                target_port,
            });
            if (proxy.authorization) |auth| {
                try sw.print("Proxy-Authorization: {s}\r\n", .{auth});
            }
            try sw.writeAll("Connection: keep-alive\r\n\r\n");
            try sw.flush();

            var connect_reader: http.Reader = .{
                .in = &sess.stream_reader.interface,
                .state = .ready,
                .interface = undefined,
                .max_head_len = read_buf_size,
                .side = .response,
            };
            const connect_head_bytes = try connect_reader.receiveHead();
            const connect_head = http.Client.Response.Head.parse(connect_head_bytes) catch return error.HttpHeadersInvalid;
            if (connect_head.status.class() != .success) return error.ProxyConnectFailed;

            // 2. Upgrade the tunneled TCP stream to TLS with the target's SNI.
            try http_self.ensureCaBundle();
            var random_buffer: [std.crypto.tls.Client.Options.entropy_len]u8 = undefined;
            http_self.io.random(&random_buffer);
            sess.tls_client = std.crypto.tls.Client.init(
                &sess.stream_reader.interface,
                &sess.stream_writer.interface,
                .{
                    .host = .{ .explicit = target_host.bytes },
                    .ca = .{ .bundle = .{
                        .gpa = http_self.client.allocator,
                        .io = http_self.io,
                        .lock = &http_self.client.ca_bundle_lock,
                        .bundle = &http_self.client.ca_bundle,
                    } },
                    .ssl_key_log = http_self.client.ssl_key_log,
                    .read_buffer = tls_read_buf,
                    .write_buffer = socket_write_buf,
                    .entropy = &random_buffer,
                    .realtime_now = http_self.client.now.?,
                    .allow_truncation_attacks = true,
                },
            ) catch |err| switch (err) {
                error.Canceled => |e| return e,
                else => return error.TlsInitializationFailed,
            };

            // 3. Write the HTTP/1.1 request over TLS.
            const tw = &sess.tls_client.writer;
            try tw.writeAll(@tagName(method));
            try tw.writeByte(' ');
            try uri.writeToStream(tw, .{ .path = true, .query = true });
            try tw.writeAll(" HTTP/1.1\r\n");
            try tw.writeAll("host: ");
            try uri.writeToStream(tw, .{ .authority = true, .port = true });
            try tw.writeAll("\r\n");
            try tw.print("user-agent: {s}\r\n", .{user_agent});
            try tw.writeAll("connection: close\r\n");
            try tw.writeAll("accept-encoding: gzip, deflate, zstd\r\n");
            if (body) |b| {
                try tw.print("content-length: {d}\r\n", .{b.len});
            }
            for (headers) |h| {
                if (std.ascii.eqlIgnoreCase(h.name, "user-agent") or
                    std.ascii.eqlIgnoreCase(h.name, "host") or
                    std.ascii.eqlIgnoreCase(h.name, "connection") or
                    std.ascii.eqlIgnoreCase(h.name, "content-length") or
                    std.ascii.eqlIgnoreCase(h.name, "accept-encoding")) continue;
                try tw.print("{s}: {s}\r\n", .{ h.name, h.value });
            }
            try tw.writeAll("\r\n");
            if (body) |b| try tw.writeAll(b);
            try tw.flush();
            try sess.stream_writer.interface.flush();

            sess.http_reader = .{
                .in = &sess.tls_client.reader,
                .state = .ready,
                .interface = undefined,
                .max_head_len = read_buf_size,
                .side = .response,
            };
            return sess;
        }

        fn receiveHead(sess: *ProxiedTlsSession) !http.Client.Response.Head {
            while (true) {
                const head_bytes = try sess.http_reader.receiveHead();
                const head = http.Client.Response.Head.parse(head_bytes) catch return error.HttpHeadersInvalid;
                if (head.status == .@"continue") continue;
                return head;
            }
        }

        fn bodyErr(sess: *const ProxiedTlsSession) ?anyerror {
            if (sess.http_reader.body_err) |e| return e;
            if (sess.tls_client.read_err) |e| return e;
            return sess.stream_reader.err;
        }

        fn destroy(sess: *ProxiedTlsSession) void {
            sess.stream.close(sess.io);
            sess.gpa.free(sess.buf);
            sess.gpa.destroy(sess);
        }
    };

    fn open(self: *Http, a: Allocator, method: http.Method, uri: std.Uri, headers: []const Header) http.Client.RequestError!http.Client.Request {
        var content_type: []const u8 = "";
        var authorization: http.Client.Request.Headers.Value = .default;
        var extra: std.ArrayList(Header) = .empty;
        for (headers) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "content-type")) {
                content_type = h.value;
            } else if (std.ascii.eqlIgnoreCase(h.name, "authorization")) {
                authorization = .{ .override = h.value };
            } else if (std.ascii.eqlIgnoreCase(h.name, "user-agent")) {
                // fixed below
            } else {
                extra.append(a, h) catch {};
            }
        }
        var opts: http.Client.RequestOptions = .{
            .redirect_behavior = .unhandled,
            .keep_alive = true,
            .headers = .{
                .user_agent = .{ .override = user_agent },
                .authorization = authorization,
            },
            .extra_headers = extra.items,
        };
        if (content_type.len > 0) opts.headers.content_type = .{ .override = content_type };
        const bypass = shouldBypassUri(uri, self.no_proxy);
        const target_client = if (bypass) &self.direct_client else &self.client;
        return target_client.request(method, uri, opts);
    }

    /// POSTs `body`; a 2xx JSON response is parsed as SSE, unless the server
    /// answers with a plain body (some proxies ignore `stream: true`), which
    /// is delivered as one `message` event.
    pub fn postSse(self: *Http, a: Allocator, url: []const u8, headers: []const Header, body: []const u8, handler: sse.Handler) Stream {
        return self.postSseCancel(a, url, headers, body, handler, null);
    }

    pub fn postSseCancel(self: *Http, a: Allocator, url: []const u8, headers: []const Header, body: []const u8, handler: sse.Handler, cancel: ?*const Cancel) Stream {
        return self.postSseWithTimeouts(a, url, headers, body, handler, cancel, .{});
    }

    fn applyWatchdogReason(out: *Stream, wd: *const StreamWatchdog, cancel: ?*const Cancel) bool {
        const reason = wd.triggered.load(.acquire);
        if (reason != .none) {
            out.termination = reason;
            switch (reason) {
                .cancelled => out.cancelled = true,
                .connect_timeout => out.net_err = "connect timeout",
                .idle_timeout => out.net_err = "stream idle timeout",
                .total_timeout => out.net_err = "request total timeout",
                else => {},
            }
            return true;
        }
        if (cancel) |c| {
            if (c.requested()) {
                out.cancelled = true;
                out.termination = .cancelled;
                return true;
            }
        }
        return false;
    }

    fn allocDecompressBuf(enc: http.ContentEncoding) ![]u8 {
        return switch (enc) {
            .identity => &.{},
            .zstd => try std.heap.c_allocator.alloc(u8, std.compress.zstd.default_window_len + std.compress.zstd.block_size_max),
            .deflate, .gzip => try std.heap.c_allocator.alloc(u8, std.compress.flate.max_window_len),
            .compress => error.UnsupportedContentEncoding,
        };
    }

    fn consumeSseBody(
        a: Allocator,
        r: *Io.Reader,
        head: http.Client.Response.Head,
        handler: sse.Handler,
        wd: *StreamWatchdog,
        cancel: ?*const Cancel,
        out: *Stream,
        err_ctx: anytype,
    ) bool {
        out.status = @backingInt(head.status);
        const success = out.status >= 200 and out.status < 300;
        const is_sse = if (head.content_type) |ct| std.mem.find(u8, ct, "text/event-stream") != null else false;

        var parser: sse.Parser = .init(std.heap.c_allocator, handler);
        defer parser.deinit();
        var raw: std.ArrayList(u8) = .empty;
        defer raw.deinit(std.heap.c_allocator);
        var plain_buf: std.ArrayList(u8) = .empty;
        defer plain_buf.deinit(std.heap.c_allocator);
        const plain_mode = success and !is_sse;
        while (true) {
            if (r.bufferedLen() == 0) {
                r.fillMore() catch |e| switch (e) {
                    error.EndOfStream => {
                        if (applyWatchdogReason(out, wd, cancel)) return false;
                        break;
                    },
                    error.ReadFailed => {
                        if (!applyWatchdogReason(out, wd, cancel)) {
                            out.termination = .stream_error;
                            const cause = err_ctx.bodyErr() orelse error.ReadFailed;
                            out.net_err = a.print("read failed: {s}", .{@errorName(cause)}) catch "read failed";
                        }
                        return false;
                    },
                };
            }
            if (applyWatchdogReason(out, wd, cancel)) return false;
            const chunk = r.buffered();
            if (chunk.len == 0) break;
            wd.touch();
            if (success) {
                if (plain_mode) {
                    if (plain_buf.items.len < (64 << 20)) plain_buf.appendSlice(std.heap.c_allocator, chunk) catch {};
                } else {
                    parser.feed(chunk) catch {
                        out.termination = .stream_error;
                        out.net_err = "out of memory";
                        return false;
                    };
                }
            } else if (raw.items.len < (1 << 20)) {
                raw.appendSlice(std.heap.c_allocator, chunk) catch {};
            }
            r.tossBuffered();
            if (applyWatchdogReason(out, wd, cancel)) return false;
        }
        if (applyWatchdogReason(out, wd, cancel)) return false;
        if (success) {
            if (plain_mode) {
                out.plain = true;
                handler.func(handler.ctx, "message", plain_buf.items);
            } else {
                parser.finish() catch {
                    out.termination = .stream_error;
                    out.net_err = "out of memory";
                    return false;
                };
            }
            handler.flush();
        } else {
            out.termination = .http_error;
            out.err_body = a.dupe(u8, raw.items) catch raw.items;
        }
        return true;
    }

    pub fn postSseWithTimeouts(self: *Http, a: Allocator, url: []const u8, headers: []const Header, body: []const u8, handler: sse.Handler, cancel: ?*const Cancel, timeouts: Timeouts) Stream {
        var out: Stream = .{};
        if (cancel) |c| {
            if (c.requested()) {
                out.cancelled = true;
                out.termination = .cancelled;
                return out;
            }
        }
        const uri = std.Uri.parse(url) catch {
            out.termination = .stream_error;
            out.net_err = a.print("invalid URL {s}", .{url}) catch "invalid URL";
            return out;
        };

        var wd: StreamWatchdog = .{
            .io = self.io,
            .cancel = cancel,
            .timeouts = timeouts,
            .start_ms = util.monoMs(self.io),
        };
        wd.start();

        if (self.httpsConnectProxy(uri)) |proxy| {
            const sess = ProxiedTlsSession.openAndSend(self, proxy, .POST, uri, headers, body, &wd) catch |e| {
                wd.stopAndJoin();
                if (!applyWatchdogReason(&out, &wd, cancel)) {
                    out.termination = .stream_error;
                    out.net_err = a.print("request failed: {s}", .{@errorName(e)}) catch "request failed";
                }
                return out;
            };
            defer {
                wd.stopAndJoin();
                sess.destroy();
            }
            const head = sess.receiveHead() catch |e| {
                if (!applyWatchdogReason(&out, &wd, cancel)) {
                    out.termination = .stream_error;
                    out.net_err = a.print("receive failed: {s}", .{@errorName(e)}) catch "receive failed";
                }
                return out;
            };
            if (applyWatchdogReason(&out, &wd, cancel)) return out;
            wd.enterStreaming();

            const decompress_buf = allocDecompressBuf(head.content_encoding) catch |e| {
                out.termination = .stream_error;
                out.net_err = if (e == error.UnsupportedContentEncoding) "unsupported content encoding" else "out of memory";
                return out;
            };
            defer if (decompress_buf.len > 0) std.heap.c_allocator.free(decompress_buf);
            var head_copy = head;
            if (head.content_type) |ct| head_copy.content_type = a.dupe(u8, ct) catch null;
            var transfer_buf: [32 * 1024]u8 = undefined;
            var decompress: http.Decompress = undefined;
            const r = sess.http_reader.bodyReaderDecompressing(
                &transfer_buf,
                head.transfer_encoding,
                head.content_length,
                head.content_encoding,
                &decompress,
                decompress_buf,
            );
            _ = consumeSseBody(a, r, head_copy, handler, &wd, cancel, &out, sess);
            return out;
        }

        var req = self.open(a, .POST, uri, headers) catch |e| {
            wd.stopAndJoin();
            if (!applyWatchdogReason(&out, &wd, cancel)) {
                out.termination = .stream_error;
                out.net_err = a.print("request failed: {s}", .{@errorName(e)}) catch "request failed";
            }
            return out;
        };
        var close_conn = true;
        defer {
            wd.stopAndJoin();
            if (close_conn) {
                if (req.connection) |conn| {
                    conn.closing = true;
                }
            }
            req.deinit();
        }
        if (req.connection) |conn| {
            wd.setStream(conn.stream_reader.stream);
        }
        req.transfer_encoding = .{ .content_length = body.len };
        var bw = req.sendBodyUnflushed(&.{}) catch |e| {
            if (!applyWatchdogReason(&out, &wd, cancel)) {
                out.termination = .stream_error;
                out.net_err = a.print("send failed: {s}", .{@errorName(e)}) catch "send failed";
            }
            return out;
        };
        bw.writer.writeAll(body) catch |e| {
            if (!applyWatchdogReason(&out, &wd, cancel)) {
                out.termination = .stream_error;
                out.net_err = a.print("write failed: {s}", .{@errorName(e)}) catch "write failed";
            }
            return out;
        };
        bw.end() catch {};
        if (req.connection) |conn| conn.flush() catch {};
        var response = req.receiveHead(&.{}) catch |e| {
            if (!applyWatchdogReason(&out, &wd, cancel)) {
                out.termination = .stream_error;
                out.net_err = a.print("receive failed: {s}", .{@errorName(e)}) catch "receive failed";
            }
            return out;
        };
        if (applyWatchdogReason(&out, &wd, cancel)) return out;
        wd.enterStreaming();

        const decompress_buf = allocDecompressBuf(response.head.content_encoding) catch |e| {
            out.termination = .stream_error;
            out.net_err = if (e == error.UnsupportedContentEncoding) "unsupported content encoding" else "out of memory";
            return out;
        };
        defer if (decompress_buf.len > 0) std.heap.c_allocator.free(decompress_buf);
        var head_copy = response.head;
        if (response.head.content_type) |ct| head_copy.content_type = a.dupe(u8, ct) catch null;
        var transfer_buf: [32 * 1024]u8 = undefined;
        var decompress: http.Decompress = undefined;
        const r = response.readerDecompressing(&transfer_buf, &decompress, decompress_buf);
        if (consumeSseBody(a, r, head_copy, handler, &wd, cancel, &out, &response)) {
            close_conn = false;
        }
        return out;
    }

    fn consumeFetchBody(a: Allocator, r: *Io.Reader, max_bytes: usize, wd: ?*StreamWatchdog, out: *Fetched, err_ctx: anytype) bool {
        var body_buf: std.ArrayList(u8) = .empty;
        while (true) {
            if (r.bufferedLen() == 0) {
                r.fillMore() catch |e| switch (e) {
                    error.EndOfStream => {
                        if (wd) |w| if (applyFetchWatchdog(out, w)) return false;
                        break;
                    },
                    error.ReadFailed => {
                        if (wd) |w| if (applyFetchWatchdog(out, w)) return false;
                        out.err = @errorName(err_ctx.bodyErr() orelse error.ReadFailed);
                        return false;
                    },
                };
            }
            if (wd) |w| {
                if (applyFetchWatchdog(out, w)) return false;
                w.touch();
            }
            const chunk = r.buffered();
            const room = max_bytes -| body_buf.items.len;
            body_buf.appendSlice(a, chunk[0..@min(chunk.len, room)]) catch {};
            r.tossBuffered();
            if (chunk.len > room) break;
        }
        if (wd) |w| if (applyFetchWatchdog(out, w)) return false;
        out.body = body_buf.items;
        return true;
    }

    fn applyFetchWatchdog(out: *Fetched, wd: *const StreamWatchdog) bool {
        const reason = wd.triggered.load(.acquire);
        if (reason != .none) {
            out.err = switch (reason) {
                .cancelled => "cancelled",
                .connect_timeout, .idle_timeout, .total_timeout => "request timed out",
                else => "request aborted",
            };
            return true;
        }
        if (wd.isCancelled()) {
            out.err = "cancelled";
            return true;
        }
        return false;
    }

    /// Plain request into memory (non-streaming), returning redirects to caller.
    pub fn fetch(self: *Http, a: Allocator, method: http.Method, url: []const u8, headers: []const Header, body: ?[]const u8, max_bytes: usize) Fetched {
        return self.fetchWithTimeout(a, method, url, headers, body, max_bytes, 0, null, null);
    }

    /// Plain request into memory with an optional total/connect/idle timeout (ms) and cancellation tokens.
    pub fn fetchWithTimeout(
        self: *Http,
        a: Allocator,
        method: http.Method,
        url: []const u8,
        headers: []const Header,
        body: ?[]const u8,
        max_bytes: usize,
        timeout_ms: u32,
        cancel: ?*const Cancel,
        extra_cancel: ?*const Cancel,
    ) Fetched {
        var out: Fetched = .{};
        if (cancel) |c| if (c.requested()) {
            out.err = "cancelled";
            return out;
        };
        if (extra_cancel) |c| if (c.requested()) {
            out.err = "cancelled";
            return out;
        };
        const uri = std.Uri.parse(url) catch {
            out.err = "invalid URL";
            return out;
        };

        var wd: StreamWatchdog = .{
            .io = self.io,
            .cancel = cancel,
            .extra_cancel = extra_cancel,
            .timeouts = .{
                .connect_ms = timeout_ms,
                .idle_ms = timeout_ms,
                .total_ms = timeout_ms,
            },
            .start_ms = util.monoMs(self.io),
        };
        wd.start();

        if (self.httpsConnectProxy(uri)) |proxy| {
            const sess = ProxiedTlsSession.openAndSend(self, proxy, method, uri, headers, body, &wd) catch |e| {
                wd.stopAndJoin();
                if (!applyFetchWatchdog(&out, &wd)) {
                    out.err = a.print("request failed: {s}", .{@errorName(e)}) catch "request failed";
                }
                return out;
            };
            defer {
                wd.stopAndJoin();
                sess.destroy();
            }
            const head = sess.receiveHead() catch |e| {
                if (!applyFetchWatchdog(&out, &wd)) {
                    out.err = a.print("receive failed: {s}", .{@errorName(e)}) catch "receive failed";
                }
                return out;
            };
            if (applyFetchWatchdog(&out, &wd)) return out;
            wd.enterStreaming();
            out.status = @backingInt(head.status);
            if (head.status.class() == .redirect) {
                out.location = a.dupe(u8, head.location orelse "") catch "";
                return out;
            }
            out.content_type = a.dupe(u8, head.content_type orelse "") catch "";
            if (method == .HEAD or head.status == .no_content or head.status == .not_modified) return out;
            const decompress_buf = allocDecompressBuf(head.content_encoding) catch |e| {
                out.err = if (e == error.UnsupportedContentEncoding) "unsupported content encoding" else "out of memory";
                return out;
            };
            defer if (decompress_buf.len > 0) std.heap.c_allocator.free(decompress_buf);
            var transfer_buf: [32 * 1024]u8 = undefined;
            var decompress: http.Decompress = undefined;
            const r = sess.http_reader.bodyReaderDecompressing(
                &transfer_buf,
                head.transfer_encoding,
                head.content_length,
                head.content_encoding,
                &decompress,
                decompress_buf,
            );
            _ = consumeFetchBody(a, r, max_bytes, &wd, &out, sess);
            return out;
        }

        var req = self.open(a, method, uri, headers) catch |e| {
            wd.stopAndJoin();
            if (!applyFetchWatchdog(&out, &wd)) {
                out.err = a.print("request failed: {s}", .{@errorName(e)}) catch "request failed";
            }
            return out;
        };
        var close_conn = true;
        defer {
            wd.stopAndJoin();
            if (close_conn) {
                if (req.connection) |conn| conn.closing = true;
            }
            req.deinit();
        }
        if (req.connection) |conn| {
            wd.setStream(conn.stream_reader.stream);
        }
        if (applyFetchWatchdog(&out, &wd)) return out;
        if (body) |b| {
            req.transfer_encoding = .{ .content_length = b.len };
            var bw = req.sendBodyUnflushed(&.{}) catch |e| {
                if (!applyFetchWatchdog(&out, &wd)) {
                    out.err = a.print("send failed: {s}", .{@errorName(e)}) catch "send failed";
                }
                return out;
            };
            bw.writer.writeAll(b) catch {};
            bw.end() catch {};
            if (req.connection) |conn| conn.flush() catch {};
        } else {
            req.sendBodiless() catch |e| {
                if (!applyFetchWatchdog(&out, &wd)) {
                    out.err = a.print("send failed: {s}", .{@errorName(e)}) catch "send failed";
                }
                return out;
            };
        }
        var response = req.receiveHead(&.{}) catch |e| {
            if (!applyFetchWatchdog(&out, &wd)) {
                out.err = a.print("receive failed: {s}", .{@errorName(e)}) catch "receive failed";
            }
            return out;
        };
        if (applyFetchWatchdog(&out, &wd)) return out;
        wd.enterStreaming();
        out.status = @backingInt(response.head.status);
        if (response.head.status.class() == .redirect) {
            // Callers validate each hop themselves (SSRF protection).
            out.location = a.dupe(u8, response.head.location orelse "") catch "";
            return out;
        }
        out.content_type = a.dupe(u8, response.head.content_type orelse "") catch "";
        if (method == .HEAD or response.head.status == .no_content or response.head.status == .not_modified) {
            close_conn = false;
            return out;
        }
        const decompress_buf = allocDecompressBuf(response.head.content_encoding) catch |e| {
            out.err = if (e == error.UnsupportedContentEncoding) "unsupported content encoding" else "out of memory";
            return out;
        };
        defer if (decompress_buf.len > 0) std.heap.c_allocator.free(decompress_buf);
        var transfer_buf: [32 * 1024]u8 = undefined;
        var decompress: http.Decompress = undefined;
        const r = response.readerDecompressing(&transfer_buf, &decompress, decompress_buf);
        if (consumeFetchBody(a, r, max_bytes, &wd, &out, &response)) {
            close_conn = false;
        }
        return out;
    }
};

test "Stream error message extraction" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s: Stream = .{ .status = 401, .err_body = "{\"error\":{\"message\":\"bad key\"}}" };
    try std.testing.expectEqualStrings("HTTP 401: bad key", try Stream.errorMessage(a, s));
}

test "NO_PROXY host and URI matching" {
    const np = "localhost, 127.0.0.1, [::1], .internal.local, corp.example:8080";
    try std.testing.expect(shouldBypassProxy("localhost", np));
    try std.testing.expect(shouldBypassProxy("127.0.0.1", np));
    try std.testing.expect(shouldBypassProxy("::1", np));
    try std.testing.expect(shouldBypassProxy("[::1]", np));
    try std.testing.expect(shouldBypassProxy("api.internal.local", np));
    try std.testing.expect(shouldBypassProxy("internal.local", np));
    try std.testing.expect(shouldBypassProxy("sub.corp.example", np));
    try std.testing.expect(!shouldBypassProxy("api.openai.com", np));
    try std.testing.expect(shouldBypassProxy("anything.example", "*"));

    try std.testing.expect(shouldBypassUri(try std.Uri.parse("http://127.0.0.1:8080/v1"), np));
    try std.testing.expect(shouldBypassUri(try std.Uri.parse("http://[::1]:8080/v1"), np));
    try std.testing.expect(!shouldBypassUri(try std.Uri.parse("https://api.openai.com/v1"), np));
}

test "HTTPS proxy uses TLS-over-CONNECT tunnel instead of plain HTTP" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const MockProxy = struct {
        io: Io,
        server: Io.net.Server,
        connect_line: [128]u8 = undefined,
        connect_len: usize = 0,
        saw_tls_client_hello: bool = false,

        fn run(self: *@This()) void {
            var stream = self.server.accept(self.io) catch return;
            defer stream.close(self.io);
            var rbuf: [2048]u8 = undefined;
            var wbuf: [256]u8 = undefined;
            var sr = stream.reader(self.io, &rbuf);
            var sw = stream.writer(self.io, &wbuf);

            // Read until \r\n\r\n (CONNECT request).
            var req_buf: [1024]u8 = undefined;
            var req_len: usize = 0;
            while (req_len < req_buf.len) {
                if (sr.interface.bufferedLen() == 0) {
                    sr.interface.fillMore() catch break;
                }
                const chunk = sr.interface.buffered();
                const take = @min(chunk.len, req_buf.len - req_len);
                @memcpy(req_buf[req_len..][0..take], chunk[0..take]);
                req_len += take;
                sr.interface.toss(take);
                if (std.mem.find(u8, req_buf[0..req_len], "\r\n\r\n") != null) break;
            }
            const first_crlf = std.mem.find(u8, req_buf[0..req_len], "\r\n") orelse req_len;
            self.connect_len = @min(first_crlf, self.connect_line.len);
            @memcpy(self.connect_line[0..self.connect_len], req_buf[0..self.connect_len]);

            sw.interface.writeAll("HTTP/1.1 200 Connection Established\r\n\r\n") catch return;
            sw.interface.flush() catch return;

            // Read first bytes sent inside the tunnel: MUST be TLS handshake record (0x16, 0x03).
            if (sr.interface.bufferedLen() < 2) {
                sr.interface.fillMore() catch {};
            }
            const first = sr.interface.buffered();
            if (first.len >= 2 and first[0] == 0x16 and first[1] == 0x03) {
                self.saw_tls_client_hello = true;
            }
        }
    };

    const addr: Io.net.IpAddress = .{ .ip4 = Io.net.Ip4Address.loopback(0) };
    var mock: MockProxy = .{
        .io = io,
        .server = try addr.listen(io, .{ .reuse_address = true }),
    };
    defer mock.server.deinit(io);
    const port = mock.server.socket.address.getPort();

    var proxy_thread = try std.Thread.spawn(.{}, MockProxy.run, .{&mock});

    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    var pbuf: [64]u8 = undefined;
    const proxy_url = try std.mem.print(&pbuf, "http://127.0.0.1:{d}", .{port});
    try env.put("https_proxy", proxy_url);
    try env.put("no_proxy", "localhost");

    var hc = Http.init(io, gpa);
    defer hc.deinit();
    hc.loadEnvProxies(&env);

    // std.http.Client must NOT hold https_proxy directly.
    try std.testing.expect(hc.client.https_proxy == null);
    try std.testing.expect(hc.https_proxy != null);
    try std.testing.expect(hc.httpsConnectProxy(try std.Uri.parse("https://api.example.com/v1")) != null);
    try std.testing.expect(hc.httpsConnectProxy(try std.Uri.parse("https://localhost/v1")) == null);
    try std.testing.expect(hc.httpsConnectProxy(try std.Uri.parse("http://api.example.com/v1")) == null);

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const res = hc.fetch(arena.allocator(), .GET, "https://api.example.com/v1/test", &.{}, null, 1024);
    proxy_thread.join();

    // The mock proxy closed immediately after verifying the TLS ClientHello.
    try std.testing.expect(res.err.len > 0);
    try std.testing.expectEqualStrings("CONNECT api.example.com:443 HTTP/1.1", mock.connect_line[0..mock.connect_len]);
    try std.testing.expect(mock.saw_tls_client_hello);
}

test "fetchWithTimeout aborts hung HTTP endpoint promptly" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const HungServer = struct {
        io: Io,
        server: Io.net.Server,

        fn run(self: *@This()) void {
            var stream = self.server.accept(self.io) catch return;
            defer stream.close(self.io);
            var rbuf: [512]u8 = undefined;
            var sr = stream.reader(self.io, &rbuf);
            // Read request bytes until shutdown/timeout closes the socket.
            while (true) {
                sr.interface.fillMore() catch break;
                sr.interface.tossBuffered();
            }
        }
    };

    const addr: Io.net.IpAddress = .{ .ip4 = Io.net.Ip4Address.loopback(0) };
    var hung: HungServer = .{
        .io = io,
        .server = try addr.listen(io, .{ .reuse_address = true }),
    };
    defer hung.server.deinit(io);
    const port = hung.server.socket.address.getPort();
    var srv_thread = try std.Thread.spawn(.{}, HungServer.run, .{&hung});
    defer srv_thread.join();

    var hc = Http.init(io, gpa);
    defer hc.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const url = try arena.allocator().print("http://127.0.0.1:{d}/hang", .{port});
    const t0 = util.monoMs(io);
    const res = hc.fetchWithTimeout(arena.allocator(), .GET, url, &.{}, null, 1024, 120, null, null);
    const elapsed = util.monoMs(io) - t0;
    try std.testing.expectEqualStrings("request timed out", res.err);
    try std.testing.expect(elapsed < 3_000);
}
