//! Provider-neutral model call contract and dispatch to wire adapters.

const std = @import("std");
const Allocator = std.mem.Allocator;
const json = @import("../support/json.zig");
const config = @import("config.zig");
const Cancel = @import("../support/cancel.zig").Cancel;
const http_mod = @import("http.zig");
pub const completions = @import("completions.zig");
pub const anthropic = @import("anthropic.zig");

pub const Request = struct {
    model: config.Model,
    system: []const u8,
    /// Canonical messages: role "user" | "assistant"; content is an array of
    /// blocks: text, thinking, tool_use, tool_result.
    messages: []const json.Value,
    /// Tool schemas: {name, description, input_schema}.
    tools: []const json.Value = &.{},
    effort: []const u8 = "",
    max_tokens: u32 = 0,
    cache_key: []const u8 = "",
    cancel: ?*const Cancel = null,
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

    pub fn blocks(self: Response) []json.Value {
        return json.items(self.content);
    }
};

pub fn textBlock(a: Allocator, text: []const u8) Allocator.Error!json.Value {
    return json.object(a, .{ .type = "text", .text = text });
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
        return .{ .err = "missing API key: set the provider environment variable or run `jig auth login`", .retryable = false };
    }
    return switch (req.model.wire) {
        .completions => completions.complete(http, a, req, cb),
        .anthropic => anthropic.complete(http, a, req, cb),
    };
}
