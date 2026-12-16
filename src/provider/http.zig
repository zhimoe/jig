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

pub const Stream = struct {
    status: u16 = 0,
    err_body: []const u8 = "",
    net_err: []const u8 = "",
    cancelled: bool = false,
    /// Set when a 2xx response was not an SSE stream and was delivered to the
    /// handler as a single "message" event.
    plain: bool = false,

    pub fn ok(s: Stream) bool {
        return !s.cancelled and s.net_err.len == 0 and s.status >= 200 and s.status < 300;
    }

    pub fn retryable(s: Stream) bool {
        if (s.cancelled) return false;
        if (s.net_err.len > 0) return true;
        return switch (s.status) {
            408, 409, 425, 429, 500, 502, 503, 504, 529 => true,
            else => false,
        };
    }

    pub fn errorMessage(a: Allocator, s: Stream) Allocator.Error![]const u8 {
        if (s.cancelled) return "cancelled";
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

pub const Fetched = struct {
    status: u16 = 0,
    body: []const u8 = "",
    content_type: []const u8 = "",
    location: []const u8 = "",
    err: []const u8 = "",
};

pub const Http = struct {
    io: Io,
    gpa: Allocator,
    client: http.Client,

    pub fn init(io: Io, gpa: Allocator) Http {
        return .{ .io = io, .gpa = gpa, .client = .{ .allocator = gpa, .io = io } };
    }

    pub fn deinit(self: *Http) void {
        self.client.deinit();
    }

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
        return self.client.request(method, uri, opts);
    }

    /// POSTs `body`; a 2xx JSON response is parsed as SSE, unless the server
    /// answers with a plain body (some proxies ignore `stream: true`), which
    /// is delivered as one `message` event.
    pub fn postSse(self: *Http, a: Allocator, url: []const u8, headers: []const Header, body: []const u8, handler: sse.Handler) Stream {
        return self.postSseCancel(a, url, headers, body, handler, null);
    }

    pub fn postSseCancel(self: *Http, a: Allocator, url: []const u8, headers: []const Header, body: []const u8, handler: sse.Handler, cancel: ?*const Cancel) Stream {
        var out: Stream = .{};
        const uri = std.Uri.parse(url) catch {
            out.net_err = a.print("invalid URL {s}", .{url}) catch "invalid URL";
            return out;
        };
        var req = self.open(a, .POST, uri, headers) catch |e| {
            out.net_err = a.print("request failed: {s}", .{@errorName(e)}) catch "request failed";
            return out;
        };
        var close_conn = true;
        defer {
            if (close_conn) {
                if (req.connection) |conn| {
                    conn.closing = true;
                }
            }
            req.deinit();
        }
        req.transfer_encoding = .{ .content_length = body.len };
        var bw = req.sendBodyUnflushed(&.{}) catch |e| {
            out.net_err = a.print("send failed: {s}", .{@errorName(e)}) catch "send failed";
            return out;
        };
        bw.writer.writeAll(body) catch |e| {
            out.net_err = a.print("write failed: {s}", .{@errorName(e)}) catch "write failed";
            return out;
        };
        bw.end() catch {};
        if (req.connection) |conn| conn.flush() catch {};
        var response = req.receiveHead(&.{}) catch |e| {
            out.net_err = a.print("receive failed: {s}", .{@errorName(e)}) catch "receive failed";
            return out;
        };
        out.status = @backingInt(response.head.status);
        const success = out.status >= 200 and out.status < 300;
        const is_sse = if (response.head.content_type) |ct| std.mem.find(u8, ct, "text/event-stream") != null else false;

        const decompress_buf: []u8 = switch (response.head.content_encoding) {
            .identity => &.{},
            .zstd => std.heap.c_allocator.alloc(u8, std.compress.zstd.default_window_len + std.compress.zstd.block_size_max) catch return out,
            .deflate, .gzip => std.heap.c_allocator.alloc(u8, std.compress.flate.max_window_len) catch return out,
            .compress => {
                out.net_err = "unsupported content encoding";
                return out;
            },
        };
        defer if (decompress_buf.len > 0) std.heap.c_allocator.free(decompress_buf);
        var transfer_buf: [32 * 1024]u8 = undefined;
        var decompress: http.Decompress = undefined;
        const r = response.readerDecompressing(&transfer_buf, &decompress, decompress_buf);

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
                    error.EndOfStream => break,
                    error.ReadFailed => {
                        out.net_err = a.print("read failed: {s}", .{@errorName(response.bodyErr() orelse error.ReadFailed)}) catch "read failed";
                        return out;
                    },
                };
            }
            const chunk = r.buffered();
            if (chunk.len == 0) break;
            if (success) {
                if (plain_mode) {
                    if (plain_buf.items.len < (64 << 20)) plain_buf.appendSlice(std.heap.c_allocator, chunk) catch {};
                } else {
                    parser.feed(chunk) catch {
                        out.net_err = "out of memory";
                        return out;
                    };
                }
            } else if (raw.items.len < (1 << 20)) {
                raw.appendSlice(std.heap.c_allocator, chunk) catch {};
            }
            r.tossBuffered();
            if (cancel) |c| if (c.requested()) {
                out.cancelled = true;
                return out;
            };
        }
        if (success) {
            if (plain_mode) {
                out.plain = true;
                handler.func(handler.ctx, "message", plain_buf.items);
            } else {
                parser.finish() catch {
                    out.net_err = "out of memory";
                    return out;
                };
            }
            handler.flush();
        } else {
            out.err_body = a.dupe(u8, raw.items) catch raw.items;
        }
        close_conn = false;
        return out;
    }

    /// Plain request into memory (non-streaming), following up to 3 redirects.
    pub fn fetch(self: *Http, a: Allocator, method: http.Method, url: []const u8, headers: []const Header, body: ?[]const u8, max_bytes: usize) Fetched {
        var out: Fetched = .{};
        const uri = std.Uri.parse(url) catch {
            out.err = "invalid URL";
            return out;
        };
        var hops: u8 = 0;
        while (true) : (hops += 1) {
            var req = self.open(a, method, uri, headers) catch |e| {
                out.err = a.print("request failed: {s}", .{@errorName(e)}) catch "request failed";
                return out;
            };
            var close_conn = true;
            defer {
                if (close_conn) {
                    if (req.connection) |conn| conn.closing = true;
                }
                req.deinit();
            }
            if (body) |b| {
                req.transfer_encoding = .{ .content_length = b.len };
                var bw = req.sendBodyUnflushed(&.{}) catch |e| {
                    out.err = a.print("send failed: {s}", .{@errorName(e)}) catch "send failed";
                    return out;
                };
                bw.writer.writeAll(b) catch {};
                bw.end() catch {};
                if (req.connection) |conn| conn.flush() catch {};
            } else {
                req.sendBodiless() catch |e| {
                    out.err = a.print("send failed: {s}", .{@errorName(e)}) catch "send failed";
                    return out;
                };
            }
            var response = req.receiveHead(&.{}) catch |e| {
                out.err = a.print("receive failed: {s}", .{@errorName(e)}) catch "receive failed";
                return out;
            };
            out.status = @backingInt(response.head.status);
            if (response.head.status.class() == .redirect) {
                // Callers validate each hop themselves (SSRF protection).
                out.location = a.dupe(u8, response.head.location orelse "") catch "";
                return out;
            }
            const decompress_buf: []u8 = switch (response.head.content_encoding) {
                .identity => &.{},
                .zstd => std.heap.c_allocator.alloc(u8, std.compress.zstd.default_window_len + std.compress.zstd.block_size_max) catch return out,
                .deflate, .gzip => std.heap.c_allocator.alloc(u8, std.compress.flate.max_window_len) catch return out,
                .compress => {
                    out.err = "unsupported content encoding";
                    return out;
                },
            };
            defer if (decompress_buf.len > 0) std.heap.c_allocator.free(decompress_buf);
            var transfer_buf: [32 * 1024]u8 = undefined;
            var decompress: http.Decompress = undefined;
            out.content_type = a.dupe(u8, response.head.content_type orelse "") catch "";
            const r = response.readerDecompressing(&transfer_buf, &decompress, decompress_buf);
            var body_buf: std.ArrayList(u8) = .empty;
            while (true) {
                if (r.bufferedLen() == 0) {
                    r.fillMore() catch |e| switch (e) {
                        error.EndOfStream => break,
                        error.ReadFailed => {
                            out.err = @errorName(response.bodyErr() orelse error.ReadFailed);
                            return out;
                        },
                    };
                }
                const chunk = r.buffered();
                const room = max_bytes -| body_buf.items.len;
                body_buf.appendSlice(a, chunk[0..@min(chunk.len, room)]) catch {};
                r.tossBuffered();
                if (chunk.len > room) break;
            }
            close_conn = false;
            out.body = body_buf.items;
            return out;
        }
    }
};

test "Stream error message extraction" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s: Stream = .{ .status = 401, .err_body = "{\"error\":{\"message\":\"bad key\"}}" };
    try std.testing.expectEqualStrings("HTTP 401: bad key", try Stream.errorMessage(a, s));
}
