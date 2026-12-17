//! Bidirectional JSONL RPC over stdio. Requests are JSON lines with `id` and
//! `method`; events stream as `{"type":"event","event":{...}}` lines while a
//! turn runs; `cancel`, queued follow-up prompts, `status`, and `shutdown`
//! are accepted concurrently. Permission modes are `auto` and `yolo`; there
//! are no interactive approval round-trips.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const json = @import("../support/json.zig");
const util = @import("../support/util.zig");
const events = @import("../protocol/events.zig");
const config = @import("../provider/config.zig");
const agent_mod = @import("../agent/agent.zig");
const provider = @import("../provider/provider.zig");
const policy_mod = @import("../coding/policy.zig");
const session_mod = @import("../agent/session.zig");
const host_mod = @import("../agent/host.zig");
const version = @import("build_options").version;

const Rpc = struct {
    gpa: Allocator,
    io: Io,
    env: *const std.process.Environ.Map,
    agent_dir: []const u8,
    cwd: []const u8,
    cfg_file: config.ConfigFile,
    base_settings: config.Settings,
    host: *host_mod.SessionHost,
    out_mutex: Io.Mutex = .init,

    fn emitValue(self: *Rpc, a: Allocator, v: json.Value) void {
        const line = json.stringify(a, v) catch return;
        self.out_mutex.lockUncancelable(self.io);
        defer self.out_mutex.unlock(self.io);
        Io.File.stdout().writeStreamingAll(self.io, line) catch {};
        Io.File.stdout().writeStreamingAll(self.io, "\n") catch {};
    }

    fn emitEvent(self: *Rpc, a: Allocator, ev: json.Value) void {
        self.emitValue(a, json.object(a, .{ .type = "event", .event = ev }) catch return);
    }

    fn respond(self: *Rpc, a: Allocator, id: json.Value, result: json.Value) void {
        self.emitValue(a, json.object(a, .{ .type = "response", .id = id, .result = result }) catch return);
    }

    fn respondErr(self: *Rpc, a: Allocator, id: json.Value, msg: []const u8) void {
        self.emitValue(a, json.object(a, .{ .type = "response", .id = id, .@"error" = msg }) catch return);
    }

    fn observer(self: *Rpc) agent_mod.Observer {
        return .{
            .ctx = self,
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
        const self: *Rpc = @ptrCast(@alignCast(ctx.?));
        var tmp: std.heap.ArenaAllocator = .init(self.gpa);
        defer tmp.deinit();
        self.emitEvent(tmp.allocator(), events.text(tmp.allocator(), s) catch return);
    }
    fn onThinking(ctx: ?*anyopaque, s: []const u8) void {
        const self: *Rpc = @ptrCast(@alignCast(ctx.?));
        var tmp: std.heap.ArenaAllocator = .init(self.gpa);
        defer tmp.deinit();
        self.emitEvent(tmp.allocator(), events.thinking(tmp.allocator(), s) catch return);
    }
    fn onToolStart(ctx: ?*anyopaque, id: []const u8, name: []const u8, input: json.Value) void {
        const self: *Rpc = @ptrCast(@alignCast(ctx.?));
        var tmp: std.heap.ArenaAllocator = .init(self.gpa);
        defer tmp.deinit();
        const a = tmp.allocator();
        self.emitEvent(a, events.toolStart(a, id, name, input) catch return);
    }
    fn onToolEnd(ctx: ?*anyopaque, id: []const u8, name: []const u8, content: []const u8, is_error: bool) void {
        const self: *Rpc = @ptrCast(@alignCast(ctx.?));
        var tmp: std.heap.ArenaAllocator = .init(self.gpa);
        defer tmp.deinit();
        const a = tmp.allocator();
        self.emitEvent(a, events.toolEnd(a, id, name, content, is_error) catch return);
    }
    fn onTurnEnd(ctx: ?*anyopaque, res: *const provider.Response) void {
        const self: *Rpc = @ptrCast(@alignCast(ctx.?));
        var tmp: std.heap.ArenaAllocator = .init(self.gpa);
        defer tmp.deinit();
        const a = tmp.allocator();
        self.emitEvent(a, events.turnEnd(a, res.stop_reason, res.tokens_in, res.tokens_out, res.cache_read, res.cost_usd) catch return);
    }
    fn onAgentEnd(ctx: ?*anyopaque, res: *const agent_mod.TurnResult) void {
        const self: *Rpc = @ptrCast(@alignCast(ctx.?));
        var tmp: std.heap.ArenaAllocator = .init(self.gpa);
        defer tmp.deinit();
        const a = tmp.allocator();
        self.emitEvent(a, events.agentEnd(a, res.stop_reason, res.err, res.final_text, res.steps, res.tokens_in, res.tokens_out, res.cost_usd) catch return);
    }
    fn onStatus(ctx: ?*anyopaque, s: []const u8) void {
        const self: *Rpc = @ptrCast(@alignCast(ctx.?));
        var tmp: std.heap.ArenaAllocator = .init(self.gpa);
        defer tmp.deinit();
        const a = tmp.allocator();
        self.emitEvent(a, events.status(a, s) catch return);
    }
    fn onTurnDone(ctx: ?*anyopaque, host: *host_mod.SessionHost, result: *const agent_mod.TurnResult, tag: []const u8) void {
        const self: *Rpc = @ptrCast(@alignCast(ctx.?));
        var tmp: std.heap.ArenaAllocator = .init(self.gpa);
        defer tmp.deinit();
        const a = tmp.allocator();
        _ = host;
        const id_val = json.parse(a, tag) catch json.Value.null;
        const resp_obj = json.object(a, .{
            .stop_reason = result.stop_reason,
            .@"error" = if (result.err.len > 0) result.err else null,
            .final_text = result.final_text,
            .steps = result.steps,
            .tokens_in = result.tokens_in,
            .tokens_out = result.tokens_out,
            .cost_usd = result.cost_usd,
        }) catch json.emptyObject();
        self.respond(a, id_val, resp_obj);
    }
};

fn rpcOnChange(ctx: ?*anyopaque, ch: @import("../coding/tools.zig").Change) void {
    const self: *Rpc = @ptrCast(@alignCast(ctx.?));
    if (self.host.session) |s| {
        s.addChangeWithId(ch, self.host.agent.messageCount(), self.host.agent.lastMessageId(), self.host.agent.lastChangeId());
    }
}

pub fn run(ctx: anytype, initial_from_cli: ?*session_mod.Session) u8 {
    // RPC runs the agent on a worker thread while the main thread reads stdin;
    // ctx.gpa is a single-threaded arena, so use a thread-safe allocator here.
    const gpa: Allocator = std.heap.c_allocator;
    const io = ctx.io;

    var rpc: Rpc = .{
        .gpa = gpa,
        .io = io,
        .env = ctx.env,
        .agent_dir = ctx.agent_dir,
        .cwd = ctx.cwd,
        .cfg_file = ctx.cfg_file,
        .base_settings = ctx.settings,
        .host = undefined,
    };
    var initial_session: ?*session_mod.Session = initial_from_cli;
    if (initial_session == null and !ctx.settings.no_session) {
        initial_session = session_mod.Session.initWith(.{
            .gpa = gpa,
            .io = io,
            .agent_dir = ctx.agent_dir,
            .cwd = ctx.cwd,
            .provider = ctx.model.provider,
            .model = ctx.model.id,
            .settings = .{
                .effort = ctx.settings.effort,
                .mode = ctx.settings.mode,
                .goal = ctx.settings.goal,
            },
            .title = "rpc session",
            .preview = "",
        }) catch null;
    }
    const host = host_mod.SessionHost.init(.{
        .gpa = gpa,
        .io = io,
        .env = ctx.env,
        .child_env = &ctx.child_env,
        .cwd = ctx.cwd,
        .agent_dir = ctx.agent_dir,
        .settings = ctx.settings,
        .model = ctx.model,
        .session = initial_session,
        .on_done = Rpc.onTurnDone,
        .on_done_ctx = &rpc,
        .allow_queue = true,
    }) catch |e| {
        if (initial_session) |s| s.deinit();
        _ = std.Io.File.stderr().writeStreamingAll(io, "jig rpc: cannot initialize agent: ") catch {};
        _ = std.Io.File.stderr().writeStreamingAll(io, @errorName(e)) catch {};
        _ = std.Io.File.stderr().writeStreamingAll(io, "\n") catch {};
        return 1;
    };
    rpc.host = host;
    defer host.deinit();
    const agent = host.agent;
    if (host.session) |s| {
        agent.on_change_ctx = &rpc;
        agent.on_change = rpcOnChange;
        if (s.messages.items.len > 0) {
            agent.importMessages(s.messages.items);
            for (s.changes.items) |c| agent.recordTrackedChange(c.id, c.msg_id, c.path);
        }
    }
    agent.observer = rpc.observer();

    var stdin_buf: [64 * 1024]u8 = undefined;
    var reader = Io.File.stdin().readerStreaming(io, &stdin_buf);
    while (true) {
        const maybe_line = reader.interface.takeDelimiter('\n') catch null;
        const line_raw = maybe_line orelse break;
        const line = std.mem.trim(u8, line_raw, " \r\t");
        if (line.len == 0) continue;
        var tmp: std.heap.ArenaAllocator = .init(gpa);
        defer tmp.deinit();
        const ta = tmp.allocator();
        const v = json.parse(ta, line) catch {
            rpc.respondErr(ta, .null, "invalid JSON");
            continue;
        };
        const method = json.str(v, "method");
        const id = json.get(v, "id") orelse json.Value.null;
        const params = json.get(v, "params") orelse json.emptyObject();
        const text = json.str(params, "text");

        if (std.mem.eql(u8, method, "initialize")) {
            rpc.respond(ta, id, json.object(ta, .{
                .name = "jig",
                .version = version,
                .protocol = events.rpc_protocol,
                .capabilities = .{ .streaming = true, .tools = true, .sessions = true, .followup_queue = true, .cancel = true, .images = agent.model.vision },
                .model = .{ .provider = agent.model.provider, .id = agent.model.id, .vision = agent.model.vision },
            }) catch json.emptyObject());
            continue;
        }
        if (std.mem.eql(u8, method, "prompt")) {
            var imgs: std.ArrayList(provider.ImageAttachment) = .empty;
            var img_err: ?[]const u8 = null;
            for (json.arr(params, "images")) |iv| {
                if (imgs.items.len >= provider.max_images_per_prompt) {
                    img_err = "too many image attachments (max 4)";
                    break;
                }
                const mime = if (json.str(iv, "media_type").len > 0) json.str(iv, "media_type") else json.str(iv, "mimeType");
                const data = json.str(iv, "data");
                provider.validateImageAttachment(mime, data) catch |e| {
                    img_err = @errorName(e);
                    break;
                };
                imgs.append(ta, .{ .media_type = mime, .data = data }) catch {};
            }
            if (img_err) |emsg| {
                rpc.respondErr(ta, id, emsg);
                continue;
            }
            if (text.len == 0 and imgs.items.len == 0) {
                rpc.respondErr(ta, id, "text is required");
                continue;
            }
            if (config.authMissing(agent.model)) {
                const msg = config.missingAuthMessage(ta, agent.model.provider) catch "no API key configured for the selected provider";
                rpc.respondErr(ta, id, msg);
                continue;
            }
            const tag = json.stringify(gpa, id) catch {
                rpc.respondErr(ta, id, "out of memory");
                continue;
            };
            defer gpa.free(tag);
            if (rpc.host.session) |s| s.notePrompt(text);
            switch (rpc.host.submit(.{ .text = text, .images = imgs.items, .tag = tag })) {
                .started => rpc.emitValue(ta, json.object(ta, .{ .type = "ack", .id = id, .accepted = true }) catch return 1),
                .queued => rpc.emitValue(ta, json.object(ta, .{ .type = "ack", .id = id, .queued = true }) catch return 1),
                .busy => rpc.respondErr(ta, id, "busy: a turn is running and a follow-up is already queued"),
                .failed => rpc.respondErr(ta, id, "cannot start turn"),
            }
            continue;
        }
        if (std.mem.eql(u8, method, "cancel")) {
            rpc.host.stopTurn();
            rpc.respond(ta, id, json.object(ta, .{ .ok = true }) catch json.emptyObject());
            continue;
        }
        if (std.mem.eql(u8, method, "status") or std.mem.eql(u8, method, "get_state")) {
            const running = rpc.host.isRunning();
            rpc.respond(ta, id, json.object(ta, .{
                .running = running,
                .model = .{ .provider = agent.model.provider, .id = agent.model.id },
                .mode = @tagName(agent.mode),
                .effort = agent.settings.effort,
                .goal = agent.goal,
                .auth_missing = config.authMissing(agent.model),
                .messages = agent.messageCount(),
                .usage = .{ .input = agent.usage_in, .output = agent.usage_out, .cache_read = agent.usage_cache_read, .cost_usd = agent.usage_cost },
                .session_id = if (rpc.host.session) |s| s.id else null,
                .skills = agent.skills.list.items.len,
                .mcp_servers = agent.mcp.servers.items.len,
            }) catch json.emptyObject());
            continue;
        }
        if (std.mem.eql(u8, method, "set_mode")) {
            const m = policy_mod.parseMode(json.str(params, "mode")) orelse {
                rpc.respondErr(ta, id, "invalid mode");
                continue;
            };
            if (rpc.host.isBusy()) {
                rpc.respondErr(ta, id, "session is busy");
                continue;
            }
            rpc.host.joinWorker();
            if (rpc.host.session) |s| {
                s.updateAndSave(.{ .mode = @tagName(m) }) catch |e| {
                    const msg = ta.print("cannot persist mode: {s}", .{@errorName(e)}) catch "cannot persist mode";
                    rpc.respondErr(ta, id, msg);
                    continue;
                };
            }
            agent.mode = m;
            agent.settings.mode = @tagName(m);
            rpc.respond(ta, id, json.object(ta, .{ .ok = true, .mode = @tagName(m) }) catch json.emptyObject());
            continue;
        }
        if (std.mem.eql(u8, method, "load_session") or std.mem.eql(u8, method, "resume")) {
            if (rpc.host.isBusy()) {
                rpc.respondErr(ta, id, "session is busy");
                continue;
            }
            rpc.host.joinWorker();
            const sid = if (json.str(params, "session_id").len > 0) json.str(params, "session_id") else json.str(params, "id");
            if (sid.len == 0) {
                rpc.respondErr(ta, id, "session_id is required");
                continue;
            }
            const loaded = session_mod.Session.load(gpa, io, rpc.agent_dir, sid) catch |e| {
                const msg = ta.print("cannot load session '{s}': {s}", .{ sid, @errorName(e) }) catch "session not found";
                rpc.respondErr(ta, id, msg);
                continue;
            };
            var hyd_arena: std.heap.ArenaAllocator = .init(gpa);
            defer hyd_arena.deinit();
            const ta2 = hyd_arena.allocator();
            var auth = config.loadAuth(gpa, io, rpc.env, rpc.agent_dir);
            defer auth.deinit();
            const h = host_mod.hydrate(ta2, rpc.env, &auth, rpc.cfg_file, rpc.base_settings, loaded) catch {
                loaded.deinit();
                rpc.respondErr(ta, id, "cannot resolve model for session");
                continue;
            };
            host_mod.applyToAgent(agent, h);
            rpc.host.replaceSession(loaded);
            agent.resetConversation();
            agent.importMessages(loaded.messages.items);
            for (loaded.changes.items) |c| agent.recordTrackedChange(c.id, c.msg_id, c.path);
            rpc.respond(ta, id, json.object(ta, .{
                .ok = true,
                .session_id = loaded.id,
                .title = loaded.title,
                .model = .{ .provider = agent.model.provider, .id = agent.model.id },
                .mode = @tagName(agent.mode),
                .effort = agent.settings.effort,
                .messages = agent.messageCount(),
            }) catch json.emptyObject());
            continue;
        }
        if (std.mem.eql(u8, method, "compact")) {
            if (rpc.host.isBusy()) {
                rpc.respondErr(ta, id, "session is busy");
                continue;
            }
            rpc.host.joinWorker();
            const did = agent.compact();
            if (rpc.host.session) |s| {
                s.syncMessages(agent.messages.items);
                s.save() catch {};
            }
            rpc.respond(ta, id, json.object(ta, .{ .compacted = did, .messages = agent.messageCount() }) catch json.emptyObject());
            continue;
        }
        if (std.mem.eql(u8, method, "new_session")) {
            if (rpc.host.isBusy()) {
                rpc.respondErr(ta, id, "session is busy");
                continue;
            }
            rpc.host.joinWorker();
            const new_session: ?*session_mod.Session = if (!ctx.settings.no_session)
                session_mod.Session.initWith(.{
                    .gpa = gpa,
                    .io = io,
                    .agent_dir = ctx.agent_dir,
                    .cwd = ctx.cwd,
                    .provider = agent.model.provider,
                    .model = agent.model.id,
                    .settings = .{
                        .effort = agent.settings.effort,
                        .mode = @tagName(agent.mode),
                        .goal = agent.goal,
                    },
                    .title = "rpc session",
                    .preview = "",
                }) catch null
            else
                null;
            rpc.host.replaceSession(new_session);
            agent.resetConversation();
            rpc.respond(ta, id, json.object(ta, .{ .ok = true, .session_id = if (rpc.host.session) |s| s.id else null }) catch json.emptyObject());
            continue;
        }
        if (std.mem.eql(u8, method, "shutdown") or std.mem.eql(u8, method, "exit")) {
            rpc.host.shutdown();
            rpc.respond(ta, id, json.object(ta, .{ .ok = true }) catch json.emptyObject());
            return 0;
        }
        if (std.mem.eql(u8, method, "help")) {
            rpc.respond(ta, id, json.object(ta, .{ .methods = .{ "initialize", "prompt", "cancel", "status", "set_mode", "load_session", "compact", "new_session", "shutdown" } }) catch json.emptyObject());
            continue;
        }
        rpc.respondErr(ta, id, "unknown method");
    }
    rpc.host.shutdown();
    return 0;
}
