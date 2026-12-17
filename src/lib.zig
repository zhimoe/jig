//! libjig — the jig kernel as a C-ABI shared library (see include/jig.h).
//! Build: `zig build lib` -> zig-out/lib/libjig.{so,dylib,dll} + include/jig.h.
//!
//! A library has no `std.process.Init`: each handle owns its own
//! `Io.Threaded`, an environment map copied from the C environment, the
//! parsed option strings' arena, and one in-process `jig.sdk.Client`.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const kernel = @import("kernel.zig");
const json = kernel.support.json;
const config = kernel.providers.config;
const provider_mod = kernel.providers.provider;
const policy_mod = kernel.coding.policy;
const sdk = kernel.sdk;
const agent_mod = kernel.runtime.agent;
const session_mod = kernel.runtime.session;
const version = @import("build_options").version;

const gpa = std.heap.c_allocator;

const EventCb = *const fn (user: ?*anyopaque, event: *const CEvent) callconv(.c) void;

/// struct jig_event (include/jig.h)
const CEvent = extern struct {
    kind: c_int,
    is_error: c_int,
    session_id: [*:0]const u8,
    tool_id: [*:0]const u8,
    tool_name: [*:0]const u8,
    text: [*:0]const u8,
    input_json: [*:0]const u8,
    stop_reason: [*:0]const u8,
    @"error": [*:0]const u8,
    final_text: [*:0]const u8,
    tokens_in: c_longlong,
    tokens_out: c_longlong,
    cache_read: c_longlong,
    cost_usd: f64,
    steps: c_int,
};

const Handle = struct {
    threaded: Io.Threaded,
    env: std.process.Environ.Map,
    /// Option strings and the parsed options JSON must outlive the client
    /// because Agent.settings keeps borrowed slices (e.g. effort).
    arena: std.heap.ArenaAllocator,
    client: ?*sdk.Client = null,
    event_cb: ?EventCb = null,
    event_user: ?*anyopaque = null,
};

fn handle(p: ?*anyopaque) ?*Handle {
    return @ptrCast(@alignCast(p orelse return null));
}

fn cstr(s: []const u8) ?[*:0]u8 {
    const p: [*]u8 = @ptrCast(std.c.malloc(s.len + 1) orelse return null);
    @memcpy(p[0..s.len], s);
    p[s.len] = 0;
    return p[0..s.len :0];
}

fn fail(err_out: ?*?[*:0]u8, msg: []const u8) ?*anyopaque {
    if (err_out) |e| e.* = cstr(msg);
    return null;
}

fn processEnviron() std.process.Environ {
    if (builtin.target.os.tag == .windows) return .{ .block = .global };
    return .{ .block = .{ .slice = std.mem.span(@as([*:null]const ?[*:0]const u8, @ptrCast(std.c.environ))) } };
}

var version_buf: [128]u8 = undefined;
var version_state: std.atomic.Value(u8) = .init(0);

export fn jig_version() [*:0]const u8 {
    if (version_state.load(.acquire) == 0) {
        if (version_state.cmpxchgStrong(0, 1, .acq_rel, .acquire) == null) {
            const n = @min(version.len, version_buf.len - 1);
            @memcpy(version_buf[0..n], version[0..n]);
            version_buf[n] = 0;
            version_state.store(2, .release);
        } else {
            while (version_state.load(.acquire) != 2) std.atomic.spinLoopHint();
        }
    }
    return @ptrCast(&version_buf);
}

export fn jig_open(options_json: ?[*:0]const u8, err_out: ?*?[*:0]u8) ?*anyopaque {
    const h = gpa.create(Handle) catch return fail(err_out, "out of memory");
    h.* = .{
        .threaded = undefined,
        .env = undefined,
        .arena = .init(gpa),
    };
    h.threaded = .init(gpa, .{ .environ = processEnviron() });
    h.env = processEnviron().createMap(gpa) catch {
        h.arena.deinit();
        h.threaded.deinit();
        gpa.destroy(h);
        return fail(err_out, "cannot read the environment");
    };
    open(h, options_json, err_out) catch {
        h.env.deinit();
        h.arena.deinit();
        h.threaded.deinit();
        gpa.destroy(h);
        return null;
    };
    return h;
}

fn open(h: *Handle, options_json: ?[*:0]const u8, err_out: ?*?[*:0]u8) !void {
    const a = h.arena.allocator();
    const io = h.threaded.io();
    const raw = if (options_json) |p| std.mem.span(p) else "{}";
    const v = json.parse(a, raw) catch {
        _ = fail(err_out, "options_json is not valid JSON");
        return error.InvalidOptions;
    };
    if (!json.isObject(v)) {
        _ = fail(err_out, "options_json must be a JSON object");
        return error.InvalidOptions;
    }
    const effort = blk: {
        const e = json.str(v, "effort");
        break :blk if (e.len > 0) e else json.str(v, "thinking");
    };
    const raw_mode = json.str(v, "mode");
    const max_turns_raw = json.intOr(v, "max_turns", 80);
    const opts: sdk.ClientOptions = .{
        .cwd = if (json.str(v, "cwd").len > 0) json.str(v, "cwd") else ".",
        .agent_dir = json.str(v, "agent_dir"),
        .provider = json.str(v, "provider"),
        .model = json.str(v, "model"),
        .model_explicit = json.str(v, "provider").len > 0 or json.str(v, "model").len > 0,
        .base_url = json.str(v, "base_url"),
        .api_key = json.str(v, "api_key"),
        .mode = if (raw_mode.len > 0) raw_mode else "auto",
        .mode_explicit = raw_mode.len > 0,
        .effort = if (effort.len > 0) effort else "high",
        .effort_explicit = effort.len > 0,
        .sandbox = json.str(v, "sandbox"),
        .sandbox_net = json.str(v, "sandbox_net"),
        .goal = json.str(v, "goal"),
        .goal_explicit = json.str(v, "goal").len > 0,
        .max_turns = if (max_turns_raw > 0) @intCast(@min(max_turns_raw, 500)) else 80,
        .max_cost = @max(json.float(v, "max_cost"), 0),
        .persist_session = json.boolOr(v, "persist_session", false),
        .resume_session_id = json.str(v, "resume_session_id"),
        .no_mcp = !json.boolOr(v, "mcp", false),
        .no_skills = !json.boolOr(v, "skills", false),
        .no_context_files = !json.boolOr(v, "context_files", true),
        .allow_project_hooks = json.boolOr(v, "project_hooks", false),
        .subagents = json.boolOr(v, "subagents", false),
        .web_tools = json.boolOr(v, "web_tools", false),
        .browser_tools = json.boolOr(v, "browser_tools", false),
        .codemode = json.boolOr(v, "codemode", false),
    };
    const client = sdk.Client.init(gpa, io, &h.env, opts) catch |e| {
        const msg: []const u8 = switch (e) {
            error.OutOfMemory => "out of memory",
            error.InvalidPermissionMode => "invalid permission mode: use auto or yolo",
            error.SessionNotFound => "session not found",
            error.InvalidSession => "session is invalid",
        };
        _ = fail(err_out, msg);
        return e;
    };
    errdefer client.deinit();
    const sys_prompt = json.str(v, "system_prompt");
    if (sys_prompt.len > 0) {
        const aa = client.agent.arena.allocator();
        client.agent.system_prompt = try aa.print("{s}\n\n{s}", .{ client.agent.system_prompt, sys_prompt });
    }
    h.client = client;
    h.client.?.agent.observer = observerFor(h);
}

export fn jig_close(p: ?*anyopaque) void {
    const h = handle(p) orelse return;
    if (h.client) |client| client.deinit();
    h.env.deinit();
    h.arena.deinit();
    h.threaded.deinit();
    gpa.destroy(h);
}

export fn jig_free(p: ?*anyopaque) void {
    std.c.free(p);
}

fn z(a: Allocator, s: []const u8) [*:0]const u8 {
    return (a.dupeSentinel(u8, s, 0) catch return "").ptr;
}

fn baseEvent(a: Allocator, h: *Handle, kind: c_int) CEvent {
    return .{
        .kind = kind,
        .is_error = 0,
        .session_id = z(a, h.client.?.sessionId()),
        .tool_id = "",
        .tool_name = "",
        .text = "",
        .input_json = "",
        .stop_reason = "",
        .@"error" = "",
        .final_text = "",
        .tokens_in = 0,
        .tokens_out = 0,
        .cache_read = 0,
        .cost_usd = 0,
        .steps = 0,
    };
}

fn emit(h: *Handle, ev: *const CEvent) void {
    if (h.event_cb) |cb| cb(h.event_user, ev);
}

fn observerFor(h: *Handle) agent_mod.Observer {
    return .{
        .ctx = h,
        .on_text = onText,
        .on_thinking = onThinking,
        .on_tool_start = onToolStart,
        .on_tool_end = onToolEnd,
        .on_turn_end = onTurnEnd,
        .on_agent_end = onAgentEnd,
        .on_status = onStatus,
    };
}

fn onText(ctx: ?*anyopaque, s: []const u8) void {
    const h: *Handle = @ptrCast(@alignCast(ctx.?));
    if (h.event_cb == null) return;
    var tmp: std.heap.ArenaAllocator = .init(gpa);
    defer tmp.deinit();
    const a = tmp.allocator();
    var ev = baseEvent(a, h, 0);
    ev.text = z(a, s);
    emit(h, &ev);
}

fn onThinking(ctx: ?*anyopaque, s: []const u8) void {
    const h: *Handle = @ptrCast(@alignCast(ctx.?));
    if (h.event_cb == null) return;
    var tmp: std.heap.ArenaAllocator = .init(gpa);
    defer tmp.deinit();
    const a = tmp.allocator();
    var ev = baseEvent(a, h, 1);
    ev.text = z(a, s);
    emit(h, &ev);
}

fn onToolStart(ctx: ?*anyopaque, id: []const u8, name: []const u8, input: json.Value) void {
    const h: *Handle = @ptrCast(@alignCast(ctx.?));
    if (h.event_cb == null) return;
    var tmp: std.heap.ArenaAllocator = .init(gpa);
    defer tmp.deinit();
    const a = tmp.allocator();
    const input_text = json.stringify(a, input) catch "{}";
    var ev = baseEvent(a, h, 2);
    ev.tool_id = z(a, id);
    ev.tool_name = z(a, name);
    ev.input_json = z(a, input_text);
    emit(h, &ev);
}

fn onToolEnd(ctx: ?*anyopaque, id: []const u8, name: []const u8, content: []const u8, is_error: bool) void {
    const h: *Handle = @ptrCast(@alignCast(ctx.?));
    if (h.event_cb == null) return;
    var tmp: std.heap.ArenaAllocator = .init(gpa);
    defer tmp.deinit();
    const a = tmp.allocator();
    var ev = baseEvent(a, h, 3);
    ev.tool_id = z(a, id);
    ev.tool_name = z(a, name);
    ev.text = z(a, content);
    ev.is_error = @intFromBool(is_error);
    emit(h, &ev);
}

fn onTurnEnd(ctx: ?*anyopaque, res: *const provider_mod.Response) void {
    const h: *Handle = @ptrCast(@alignCast(ctx.?));
    if (h.event_cb == null) return;
    var tmp: std.heap.ArenaAllocator = .init(gpa);
    defer tmp.deinit();
    const a = tmp.allocator();
    var ev = baseEvent(a, h, 4);
    ev.stop_reason = z(a, res.stop_reason);
    ev.tokens_in = res.tokens_in;
    ev.tokens_out = res.tokens_out;
    ev.cache_read = res.cache_read;
    ev.cost_usd = res.cost_usd;
    emit(h, &ev);
}

fn onAgentEnd(ctx: ?*anyopaque, res: *const agent_mod.TurnResult) void {
    const h: *Handle = @ptrCast(@alignCast(ctx.?));
    if (h.event_cb == null) return;
    var tmp: std.heap.ArenaAllocator = .init(gpa);
    defer tmp.deinit();
    const a = tmp.allocator();
    var ev = baseEvent(a, h, 5);
    ev.stop_reason = z(a, res.stop_reason);
    ev.@"error" = z(a, res.err);
    ev.final_text = z(a, res.final_text);
    ev.tokens_in = res.tokens_in;
    ev.tokens_out = res.tokens_out;
    ev.cache_read = res.cache_read;
    ev.cost_usd = res.cost_usd;
    ev.steps = @intCast(@min(res.steps, @as(u32, std.math.maxInt(c_int))));
    emit(h, &ev);
}

fn onStatus(ctx: ?*anyopaque, s: []const u8) void {
    const h: *Handle = @ptrCast(@alignCast(ctx.?));
    if (h.event_cb == null) return;
    var tmp: std.heap.ArenaAllocator = .init(gpa);
    defer tmp.deinit();
    const a = tmp.allocator();
    var ev = baseEvent(a, h, 6);
    ev.text = z(a, s);
    emit(h, &ev);
}

export fn jig_prompt(p: ?*anyopaque, text: ?[*:0]const u8, cb: ?EventCb, user: ?*anyopaque) ?[*:0]u8 {
    return jig_prompt_with_images(p, text, null, cb, user);
}

export fn jig_prompt_with_images(
    p: ?*anyopaque,
    text_in: ?[*:0]const u8,
    images_json: ?[*:0]const u8,
    cb: ?EventCb,
    user: ?*anyopaque,
) ?[*:0]u8 {
    const h = handle(p) orelse return null;
    const client = h.client orelse return null;
    const text = if (text_in) |t| std.mem.span(t) else "";
    var tmp: std.heap.ArenaAllocator = .init(gpa);
    defer tmp.deinit();
    const a = tmp.allocator();

    var images: std.ArrayList(provider_mod.ImageAttachment) = .empty;
    if (images_json) |raw_in| {
        const raw = std.mem.span(raw_in);
        if (raw.len > 0) {
            const v = json.parse(a, raw) catch return null;
            if (v != .array) return null;
            for (json.items(v)) |iv| {
                if (images.items.len >= provider_mod.max_images_per_prompt) return null;
                const mime = if (json.str(iv, "media_type").len > 0) json.str(iv, "media_type") else json.str(iv, "mimeType");
                const data = json.str(iv, "data");
                provider_mod.validateImageAttachment(mime, data) catch return null;
                images.append(a, .{ .media_type = mime, .data = data }) catch return null;
            }
        }
    }

    h.event_cb = cb;
    h.event_user = user;
    defer {
        h.event_cb = null;
        h.event_user = null;
    }
    const res = client.promptWithImages(text, images.items);
    const err_v: ?[]const u8 = if (res.err.len > 0) res.err else null;
    const obj = json.object(a, .{
        .stop_reason = res.stop_reason,
        .@"error" = err_v,
        .final_text = res.final_text,
        .steps = res.steps,
        .tokens_in = res.tokens_in,
        .tokens_out = res.tokens_out,
        .cache_read = res.cache_read,
        .cost_usd = res.cost_usd,
    }) catch return null;
    const text_out = json.stringify(a, obj) catch return null;
    return cstr(text_out);
}

export fn jig_cancel(p: ?*anyopaque) void {
    const h = handle(p) orelse return;
    if (h.client) |client| client.cancelTurn();
}

export fn jig_set_mode(p: ?*anyopaque, mode_in: ?[*:0]const u8) c_int {
    const h = handle(p) orelse return -1;
    const client = h.client orelse return -1;
    const mode = if (mode_in) |m| std.mem.span(m) else "";
    const parsed = policy_mod.parseMode(mode) orelse return -1;
    client.setMode(parsed);
    return 0;
}

export fn jig_status(p: ?*anyopaque) ?[*:0]u8 {
    const h = handle(p) orelse return null;
    const client = h.client orelse return null;
    var tmp: std.heap.ArenaAllocator = .init(gpa);
    defer tmp.deinit();
    const a = tmp.allocator();
    const obj = json.object(a, .{
        .model = .{
            .provider = client.agent.model.provider,
            .id = client.agent.model.id,
            .ref = client.modelRef(a) catch "",
        },
        .mode = @tagName(client.agent.mode),
        .effort = client.agent.settings.effort,
        .goal = client.agent.goal,
        .auth_missing = config.authMissing(client.agent.model),
        .messages = client.messageCount(),
        .session_id = client.sessionId(),
        .vision = client.supportsVision(),
        .skills = client.agent.skills.list.items.len,
        .mcp_servers = client.agent.mcp.servers.items.len,
        .usage = .{
            .input = client.agent.usage_in,
            .output = client.agent.usage_out,
            .cache_read = client.agent.usage_cache_read,
            .cost_usd = client.agent.usage_cost,
        },
    }) catch return null;
    const text = json.stringify(a, obj) catch return null;
    return cstr(text);
}

export fn jig_compact(p: ?*anyopaque) ?[*:0]u8 {
    const h = handle(p) orelse return null;
    const client = h.client orelse return null;
    const did = client.compact();
    var tmp: std.heap.ArenaAllocator = .init(gpa);
    defer tmp.deinit();
    const a = tmp.allocator();
    const obj = json.object(a, .{ .compacted = did, .messages = client.messageCount() }) catch return null;
    const text = json.stringify(a, obj) catch return null;
    return cstr(text);
}

export fn jig_rewind(p: ?*anyopaque, keep_len: usize, dry_run: c_int) ?[*:0]u8 {
    const h = handle(p) orelse return null;
    const client = h.client orelse return null;
    var tmp: std.heap.ArenaAllocator = .init(gpa);
    defer tmp.deinit();
    const a = tmp.allocator();
    const s = client.session orelse {
        const res: session_mod.RewindResult = .{
            .ok = false,
            .failures = &.{.{ .path = "", .reason = "no persistent session" }},
        };
        const payload = session_mod.rewindResultJson(a, res, client.messageCount()) catch return null;
        const text = json.stringify(a, payload) catch return null;
        return cstr(text);
    };
    s.syncMessages(client.agent.messages.items);
    const res = if (dry_run != 0)
        (s.planRewind(a, keep_len) catch return null)
    else
        client.rewind(a, keep_len);
    const payload = session_mod.rewindResultJson(a, res, client.messageCount()) catch return null;
    const text = json.stringify(a, payload) catch return null;
    return cstr(text);
}

export fn jig_session_id(p: ?*anyopaque) ?[*:0]u8 {
    const h = handle(p) orelse return null;
    const client = h.client orelse return null;
    return cstr(client.sessionId());
}

// Keep `config` imported so the layer import stays explicit for readers and
// guards even if the SDK hides model resolution details.
comptime {
    _ = config;
}
