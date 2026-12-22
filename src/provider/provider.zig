//! Provider-neutral model call contract and dispatch to wire adapters.

const std = @import("std");
const Allocator = std.mem.Allocator;
const json = @import("../support/json.zig");
const config = @import("config.zig");
const Cancel = @import("../support/cancel.zig").Cancel;
const http_mod = @import("http.zig");
const history = @import("history.zig");
pub const completions = @import("completions.zig");
pub const anthropic = @import("anthropic.zig");
pub const responses = @import("responses.zig");

pub const Request = struct {
    model: config.Model,
    system: []const u8,
    /// Canonical messages: role "user" | "assistant"; content is an array of
    /// blocks: text, thinking, tool_use, tool_result.
    messages: []const json.Value,
    /// Tool schemas: {name, description, input_schema}.
    tools: []const json.Value = &.{},
    /// Number of session-invariant prefix tools (dynamic tools follow at the end).
    static_tool_count: usize = 0,
    /// KV-cache-aware micro-compaction policy for historical tool messages.
    history_policy: history.Policy = .{},
    effort: []const u8 = "",
    max_tokens: u32 = 0,
    cache_key: []const u8 = "",
    cancel: ?*const Cancel = null,
    timeouts: http_mod.Timeouts = .{},
};

pub const Callbacks = struct {
    ctx: ?*anyopaque = null,
    on_text: ?*const fn (ctx: ?*anyopaque, s: []const u8) void = null,
    on_thinking: ?*const fn (ctx: ?*anyopaque, s: []const u8) void = null,

    pub fn text(cb: Callbacks, s: []const u8) void {
        if (cb.on_text) |f| f(cb.ctx, s);
    }
    pub fn thinking(cb: Callbacks, s: []const u8) void {
        if (cb.on_thinking) |f| f(cb.ctx, s);
    }
};

pub const Response = struct {
    /// Array of canonical blocks.
    content: json.Value = .null,
    stop_reason: []const u8 = "end_turn",
    model: []const u8 = "",
    id: []const u8 = "",
    tokens_in: i64 = 0,
    tokens_out: i64 = 0,
    cache_read: i64 = 0,
    cache_write: i64 = 0,
    cost_usd: f64 = 0,
    err: []const u8 = "",
    status: u16 = 0,
    retryable: bool = false,
    termination: http_mod.TerminationReason = .none,
    emitted_delta: bool = false,

    pub fn blocks(self: Response) []json.Value {
        return json.items(self.content);
    }
};

pub const max_image_bytes: usize = 5 << 20;
pub const max_images_per_prompt: usize = 4;

pub const ImageAttachment = struct {
    media_type: []const u8,
    /// Standard base64-encoded image bytes.
    data: []const u8,
};

pub const ImageError = error{
    OutOfMemory,
    FileNotFound,
    ImageTooLarge,
    UnsupportedImageType,
    InvalidImageData,
    TooManyImages,
    ReadFailed,
};

pub fn isAllowedImageMime(mime: []const u8) bool {
    return std.mem.eql(u8, mime, "image/png") or
        std.mem.eql(u8, mime, "image/jpeg") or
        std.mem.eql(u8, mime, "image/gif") or
        std.mem.eql(u8, mime, "image/webp");
}

pub fn sniffImageMime(bytes: []const u8) ?[]const u8 {
    if (bytes.len >= 8 and std.mem.eql(u8, bytes[0..8], "\x89PNG\r\n\x1a\n")) return "image/png";
    if (bytes.len >= 3 and bytes[0] == 0xFF and bytes[1] == 0xD8 and bytes[2] == 0xFF) return "image/jpeg";
    if (bytes.len >= 6 and (std.mem.eql(u8, bytes[0..6], "GIF87a") or std.mem.eql(u8, bytes[0..6], "GIF89a"))) return "image/gif";
    if (bytes.len >= 12 and std.mem.eql(u8, bytes[0..4], "RIFF") and std.mem.eql(u8, bytes[8..12], "WEBP")) return "image/webp";
    return null;
}

pub fn validateImageAttachment(media_type: []const u8, b64_data: []const u8) ImageError!void {
    if (!isAllowedImageMime(media_type)) return error.UnsupportedImageType;
    if (b64_data.len == 0) return error.InvalidImageData;
    const dec = std.base64.standard.Decoder;
    const raw_len = dec.calcSizeForSlice(b64_data) catch return error.InvalidImageData;
    if (raw_len == 0) return error.InvalidImageData;
    if (raw_len > max_image_bytes) return error.ImageTooLarge;
    // Validate first 16 decoded bytes (magic header) and full base64 well-formedness on small images.
    var sample_buf: [16]u8 = undefined;
    const prefix_len = @min(b64_data.len, 16);
    if (prefix_len >= 4) {
        const aligned = (prefix_len / 4) * 4;
        const sample_out_len = dec.calcSizeForSlice(b64_data[0..aligned]) catch return error.InvalidImageData;
        dec.decode(sample_buf[0..sample_out_len], b64_data[0..aligned]) catch return error.InvalidImageData;
    }
}

pub fn loadImageFile(a: Allocator, io: std.Io, file_path: []const u8) ImageError!ImageAttachment {
    const st = std.Io.Dir.cwd().statFile(io, file_path, .{}) catch |e| return switch (e) {
        error.FileNotFound => error.FileNotFound,
        else => error.ReadFailed,
    };
    if (st.kind != .file) return error.ReadFailed;
    if (st.size > max_image_bytes) return error.ImageTooLarge;
    const raw = std.Io.Dir.cwd().readFileAlloc(io, file_path, a, .limited(max_image_bytes)) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.FileNotFound => error.FileNotFound,
        error.StreamTooLong => error.ImageTooLarge,
        else => error.ReadFailed,
    };
    const mime = sniffImageMime(raw) orelse return error.UnsupportedImageType;
    const enc = std.base64.standard.Encoder;
    const b64 = try a.alloc(u8, enc.calcSize(raw.len));
    _ = enc.encode(b64, raw);
    return .{ .media_type = mime, .data = b64 };
}

pub fn textBlock(a: Allocator, text: []const u8) Allocator.Error!json.Value {
    return json.object(a, .{ .type = "text", .text = text });
}

pub fn imageBlock(a: Allocator, img: ImageAttachment) Allocator.Error!json.Value {
    return json.object(a, .{ .type = "image", .media_type = img.media_type, .data = img.data });
}

pub fn toolUseBlock(a: Allocator, id: []const u8, name: []const u8, input: json.Value) Allocator.Error!json.Value {
    return json.object(a, .{ .type = "tool_use", .id = id, .name = name, .input = input });
}

pub fn toolResultBlock(a: Allocator, id: []const u8, content: []const u8, is_error: bool) Allocator.Error!json.Value {
    return json.object(a, .{ .type = "tool_result", .tool_use_id = id, .content = content, .is_error = is_error });
}

/// Performs one streaming model call. All response strings live in `a`.
pub fn complete(http: *http_mod.Http, a: Allocator, req: Request, cb: Callbacks) Response {
    if (req.model.api_key.len == 0 and !std.mem.startsWith(u8, req.model.base_url, "http://127.0.0.1") and !std.mem.startsWith(u8, req.model.base_url, "http://localhost")) {
        return .{ .err = "missing API key: set the provider environment variable or run `jig login`", .retryable = false };
    }
    return switch (req.model.wire) {
        .completions => completions.complete(http, a, req, cb),
        .anthropic => anthropic.complete(http, a, req, cb),
        .responses => responses.complete(http, a, req, cb),
    };
}

test "image sniffing and attachment validation" {
    try std.testing.expectEqualStrings("image/png", sniffImageMime("\x89PNG\r\n\x1a\nxxxx").?);
    try std.testing.expectEqualStrings("image/jpeg", sniffImageMime("\xff\xd8\xff\xe0").?);
    try std.testing.expectEqualStrings("image/gif", sniffImageMime("GIF89a123").?);
    try std.testing.expectEqualStrings("image/webp", sniffImageMime("RIFF1234WEBP").?);
    try std.testing.expect(sniffImageMime("plain text") == null);
    try validateImageAttachment("image/png", "iVBORw0KGgo=");
    try std.testing.expectError(error.UnsupportedImageType, validateImageAttachment("image/svg+xml", "AAAA"));
    try std.testing.expectError(error.InvalidImageData, validateImageAttachment("image/png", "!!!"));
}
