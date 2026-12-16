//! `jig serve`: local HTTP API + SSE event stream + embedded Web UI.
//! Sessions run their turns on worker threads; each session owns an agent,
//! cancellation token, event log, and durable session file.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const net = std.Io.net;
const http = std.http;
const json = @import("../support/json.zig");
const util = @import("../support/util.zig");
const config = @import("../provider/config.zig");
const agent_mod = @import("../agent/agent.zig");
const provider = @import("../provider/provider.zig");
const policy_mod = @import("../coding/policy.zig");
const session_mod = @import("../agent/session.zig");
const approval_mod = @import("../agent/approval.zig");
const Cancel = @import("../support/cancel.zig").Cancel;
const version = @import("build_options").version;

const web_ui = @embedFile("web/index.html");
const max_body = 8 * 1024 * 1024;

fn nowMs(io: Io) i64 {
    return util.monoMs(io);
}

const Event = struct {
    seq: u64,
    payload: []u8,
};

const EventLog = struct {
    gpa: Allocator,
    io: Io,
    mutex: Io.Mutex = .init,
    events: std.ArrayList(Event) = .empty,
    next_seq: u64 = 1,
    max_events: usize = 2048,

    fn init(gpa: Allocator, io: Io) EventLog {
        return .{ .gpa = gpa, .io = io };
    }

    fn deinit(self: *EventLog) void {
        for (self.events.items) |e| self.gpa.free(e.payload);
        self.events.deinit(self.gpa);
    }

    fn publish(self: *EventLog, a: Allocator, v: json.Value) u64 {
        const data = json.stringify(a, v) catch return 0;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const seq = self.next_seq;
        self.next_seq += 1;
        const payload = self.gpa.print("id: {d}\ndata: {s}\n\n", .{ seq, data }) catch return seq;
        self.events.append(self.gpa, .{ .seq = seq, .payload = payload }) catch {
            self.gpa.free(payload);
            return seq;
        };
        while (self.events.items.len > self.max_events) {
            const old = self.events.orderedRemove(0);
            self.gpa.free(old.payload);
        }
        return seq;
    }

    fn lastSeq(self: *EventLog) u64 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.next_seq - 1;
    }

    const Batch = struct { data: []u8, last_seq: u64 };

    /// Copies SSE frames with seq > after. Caller frees `data`.
    fn readAfter(self: *EventLog, gpa: Allocator, after: u64) !Batch {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);
        var last = after;
        // If the caller fell behind the retained window, tell it to resync.
        if (self.events.items.len > 0 and after + 1 < self.events.items[0].seq) {
            try out.print(gpa, "event: resync\ndata: {{\"type\":\"resync\",\"lastSeq\":{d}}}\n\n", .{self.next_seq - 1});
            last = self.next_seq - 1;
        }
        for (self.events.items) |e| {
            if (e.seq <= after) continue;
            try out.appendSlice(gpa, e.payload);
            last = e.seq;
        }
        return .{ .data = try out.toOwnedSlice(gpa), .last_seq = @max(last, after) };
    }
};

const Server = struct {
    gpa: Allocator,
    io: Io,
    env: *const std.process.Environ.Map,
    arena: std.heap.ArenaAllocator,
    agent_dir: []const u8,
    cwd: []const u8,
    workspace_root: []const u8 = "",
    token: []const u8 = "",
    base_settings: config.Settings,
    base_model: config.Model,
    child_env: *std.process.Environ.Map,
    auth_store: config.Auth,
    cfg_file: config.ConfigFile,
    mutex: Io.Mutex = .init,
    sessions: std.StringHashMapUnmanaged(*LiveSession) = .empty,
    /// Sessions removed from the map but kept alive until process exit, so
    /// any in-flight SSE readers never touch freed memory.
    retired: std.ArrayList(*LiveSession) = .empty,
    perm_seq: u64 = 1,
    exposed: bool = false,
};

const LiveSession = struct {
    gpa: Allocator,
    io: Io,
    srv: *Server,
    arena: std.heap.ArenaAllocator,
    id: []const u8,
    cwd: []const u8,
    sess: *session_mod.Session,
    agent: *agent_mod.Agent,
    cancel: Cancel = .{},
    log: EventLog,
    mutex: Io.Mutex = .init,
    running: bool = false,
    worker: ?std.Thread = null,
    perm: approval_mod.Gate = .{},
    created_ms: i64,

    fn observer(self: *LiveSession) agent_mod.Observer {
        return .{
            .ctx = self,
            .on_text = onText,
            .on_thinking = onThinking,
            .on_tool_start = onToolStart,
            .on_tool_end = onToolEnd,
            .on_turn_end = onTurnEnd,
            .on_agent_end = onAgentEnd,
            .on_status = onStatus,
            .on_permission = onPermission,
        };
    }

    fn onText(ctx: ?*anyopaque, s: []const u8) void {
        const self: *LiveSession = @ptrCast(@alignCast(ctx.?));
        var tmp: std.heap.ArenaAllocator = .init(self.gpa);
        defer tmp.deinit();
        const a = tmp.allocator();
        _ = self.log.publish(a, json.object(a, .{ .type = "text", .text = s }) catch return);
    }
    fn onThinking(ctx: ?*anyopaque, s: []const u8) void {
        const self: *LiveSession = @ptrCast(@alignCast(ctx.?));
        var tmp: std.heap.ArenaAllocator = .init(self.gpa);
        defer tmp.deinit();
        const a = tmp.allocator();
        _ = self.log.publish(a, json.object(a, .{ .type = "thinking", .text = s }) catch return);
    }
    fn onToolStart(ctx: ?*anyopaque, id: []const u8, name: []const u8, input: json.Value) void {
        const self: *LiveSession = @ptrCast(@alignCast(ctx.?));
        var tmp: std.heap.ArenaAllocator = .init(self.gpa);
        defer tmp.deinit();
        const a = tmp.allocator();
        _ = self.log.publish(a, json.object(a, .{ .type = "tool_start", .toolCallId = id, .toolName = name, .input = input }) catch return);
    }
    fn onToolEnd(ctx: ?*anyopaque, id: []const u8, name: []const u8, content: []const u8, is_error: bool) void {
        const self: *LiveSession = @ptrCast(@alignCast(ctx.?));
        var tmp: std.heap.ArenaAllocator = .init(self.gpa);
        defer tmp.deinit();
        const a = tmp.allocator();
        const shown = if (content.len > 40_000) (util.truncateMiddle(a, content, 40_000) catch content) else content;
        _ = self.log.publish(a, json.object(a, .{ .type = "tool_end", .toolCallId = id, .toolName = name, .content = shown, .isError = is_error }) catch return);
    }
    fn onTurnEnd(ctx: ?*anyopaque, res: *const provider.Response) void {
        const self: *LiveSession = @ptrCast(@alignCast(ctx.?));
        var tmp: std.heap.ArenaAllocator = .init(self.gpa);
        defer tmp.deinit();
        const a = tmp.allocator();
        _ = self.log.publish(a, json.object(a, .{
            .type = "turn_end",
            .stopReason = res.stop_reason,
            .tokensIn = res.tokens_in,
            .tokensOut = res.tokens_out,
            .cacheRead = res.cache_read,
            .costUsd = res.cost_usd,
        }) catch return);
    }
    fn onAgentEnd(ctx: ?*anyopaque, res: *const agent_mod.TurnResult) void {
        const self: *LiveSession = @ptrCast(@alignCast(ctx.?));
        var tmp: std.heap.ArenaAllocator = .init(self.gpa);
        defer tmp.deinit();
        const a = tmp.allocator();
        _ = self.log.publish(a, json.object(a, .{
            .type = "agent_end",
            .stopReason = res.stop_reason,
            .@"error" = if (res.err.len > 0) res.err else null,
            .finalText = res.final_text,
            .steps = res.steps,
            .tokensIn = res.tokens_in,
            .tokensOut = res.tokens_out,
            .costUsd = res.cost_usd,
        }) catch return);
    }
    fn onStatus(ctx: ?*anyopaque, s: []const u8) void {
        const self: *LiveSession = @ptrCast(@alignCast(ctx.?));
        var tmp: std.heap.ArenaAllocator = .init(self.gpa);
        defer tmp.deinit();
        const a = tmp.allocator();
        _ = self.log.publish(a, json.object(a, .{ .type = "status", .message = s }) catch return);
    }
    fn onPermission(ctx: ?*anyopaque, tool: []const u8, input: json.Value) bool {
        const self: *LiveSession = @ptrCast(@alignCast(ctx.?));
        var tmp: std.heap.ArenaAllocator = .init(self.gpa);
        defer tmp.deinit();
        const a = tmp.allocator();
        const args = json.stringify(a, input) catch "";
        self.srv.mutex.lockUncancelable(self.io);
        const pid = self.srv.perm_seq;
        self.srv.perm_seq += 1;
        self.srv.mutex.unlock(self.io);
        self.perm.arm(self.io, pid, tool, "", args);
        _ = self.log.publish(a, json.object(a, .{
            .type = "permission",
            .id = pid,
            .tool = tool,
            .input = input,
        }) catch return false);
        return self.perm.waitDecision(self.io, &self.cancel);
    }

    fn onChange(ctx: ?*anyopaque, ch: @import("../coding/tools.zig").Change) void {
        const self: *LiveSession = @ptrCast(@alignCast(ctx.?));
        self.sess.addChangeWithId(ch, self.agent.messageCount(), self.agent.lastMessageId(), self.agent.lastChangeId());
    }

    const OwnedImage = struct {
        media_type: []u8,
        data: []u8,
    };

    const Job = struct { self: *LiveSession, text: []u8, images: []OwnedImage };

    fn freeOwnedImages(gpa: Allocator, imgs: []OwnedImage) void {
        for (imgs) |im| {
            gpa.free(im.media_type);
            gpa.free(im.data);
        }
        if (imgs.len > 0) gpa.free(imgs);
    }

    fn workerMain(job: *Job) void {
        const self = job.self;
        const gpa = self.gpa;
        const text = job.text;
        const owned_imgs = job.images;
        defer freeOwnedImages(gpa, owned_imgs);
        defer gpa.free(text);
        defer gpa.destroy(job);
        var img_buf: [provider.max_images_per_prompt]provider.ImageAttachment = undefined;
        const img_n = @min(owned_imgs.len, img_buf.len);
        for (0..img_n) |i| img_buf[i] = .{ .media_type = owned_imgs[i].media_type, .data = owned_imgs[i].data };
        _ = self.agent.runTurnWithImages(text, img_buf[0..img_n]);
        self.sess.syncMessages(self.agent.messages.items);
        self.sess.save() catch {};
        self.mutex.lockUncancelable(self.io);
        self.running = false;
        self.mutex.unlock(self.io);
    }

    fn startPrompt(self: *LiveSession, text: []const u8, images: []const provider.ImageAttachment) bool {
        if (self.sess.messages.items.len == 0) {
            const sa = self.sess.arena.allocator();
            const t = util.firstLine(std.mem.trim(u8, text, " \t\r\n"), 72);
            if (t.len > 0) self.sess.title = sa.dupe(u8, t) catch self.sess.title;
        }
        // Join a finished worker before starting another.
        self.mutex.lockUncancelable(self.io);
        if (self.running) {
            self.mutex.unlock(self.io);
            return false;
        }
        const old = self.worker;
        self.worker = null;
        self.mutex.unlock(self.io);
        if (old) |t| t.join();
        self.mutex.lockUncancelable(self.io);
        if (self.running) {
            self.mutex.unlock(self.io);
            return false;
        }
        self.running = true;
        self.cancel.reset();
        self.mutex.unlock(self.io);
        const job = self.gpa.create(Job) catch {
            self.mutex.lockUncancelable(self.io);
            self.running = false;
            self.mutex.unlock(self.io);
            return false;
        };
        const owned_text = self.gpa.dupe(u8, text) catch {
            self.gpa.destroy(job);
            self.mutex.lockUncancelable(self.io);
            self.running = false;
            self.mutex.unlock(self.io);
            return false;
        };
        var owned_imgs: []OwnedImage = &.{};
        if (images.len > 0) {
            owned_imgs = self.gpa.alloc(OwnedImage, images.len) catch {
                self.gpa.free(owned_text);
                self.gpa.destroy(job);
                self.mutex.lockUncancelable(self.io);
                self.running = false;
                self.mutex.unlock(self.io);
                return false;
            };
            var built: usize = 0;
            for (images) |im| {
                const mt = self.gpa.dupe(u8, im.media_type) catch {
                    freeOwnedImages(self.gpa, owned_imgs[0..built]);
                    self.gpa.free(owned_imgs);
                    self.gpa.free(owned_text);
                    self.gpa.destroy(job);
                    self.mutex.lockUncancelable(self.io);
                    self.running = false;
                    self.mutex.unlock(self.io);
                    return false;
                };
                const dt = self.gpa.dupe(u8, im.data) catch {
                    self.gpa.free(mt);
                    freeOwnedImages(self.gpa, owned_imgs[0..built]);
                    self.gpa.free(owned_imgs);
                    self.gpa.free(owned_text);
                    self.gpa.destroy(job);
                    self.mutex.lockUncancelable(self.io);
                    self.running = false;
                    self.mutex.unlock(self.io);
                    return false;
                };
                owned_imgs[built] = .{ .media_type = mt, .data = dt };
                built += 1;
            }
        }
        job.* = .{ .self = self, .text = owned_text, .images = owned_imgs };
        const t = std.Thread.spawn(.{}, workerMain, .{job}) catch {
            freeOwnedImages(self.gpa, job.images);
            self.gpa.free(job.text);
            self.gpa.destroy(job);
            self.mutex.lockUncancelable(self.io);
            self.running = false;
            self.mutex.unlock(self.io);
            return false;
        };
        self.mutex.lockUncancelable(self.io);
        self.worker = t;
        self.mutex.unlock(self.io);
        return true;
    }

    fn isRunning(self: *LiveSession) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.running;
    }

    fn stopTurn(self: *LiveSession) void {
        self.cancel.cancel();
        self.perm.denyPending(self.io);
    }

    fn answerPermission(self: *LiveSession, id: u64, allow: bool) bool {
        return self.perm.resolve(self.io, id, allow);
    }

    fn joinWorker(self: *LiveSession) void {
        self.stopTurn();
        self.mutex.lockUncancelable(self.io);
        const old = self.worker;
        self.worker = null;
        self.mutex.unlock(self.io);
        if (old) |t| t.join();
    }

    fn deinit(self: *LiveSession) void {
        self.joinWorker();
        self.agent.deinit();
        self.sess.deinit();
        self.log.deinit();
        self.arena.deinit();
        const gpa = self.gpa;
        gpa.destroy(self);
    }
};

fn childEnvBuild(a: Allocator, base: *const std.process.Environ.Map, agent_dir: []const u8, cwd: []const u8) !std.process.Environ.Map {
    var env = try base.clone(a);
    try env.put("AI_AGENT", "jig");
    try env.put("JIG_WORKSPACE", cwd);
    try env.put("JIG_AGENT_DIR", agent_dir);
    try env.put("PAGER", "cat");
    try env.put("GIT_PAGER", "cat");
    for ([_][]const u8{ "DEEPSEEK_API_KEY", "OPENAI_API_KEY", "ANTHROPIC_API_KEY", "OPENROUTER_API_KEY", "GEMINI_API_KEY", "XAI_API_KEY", "GROQ_API_KEY" }) |n| _ = env.swapRemove(n);
    return env;
}

const CreateSessionOpts = struct {
    cwd: []const u8 = "",
    session_id: []const u8 = "",
    model: []const u8 = "",
    mode: []const u8 = "",
    effort: []const u8 = "",
    system_prompt: []const u8 = "",
    goal: []const u8 = "",
    max_turns: u32 = 0,
};

fn trimTrailingSep(p: []const u8) []const u8 {
    var end = p.len;
    while (end > 1 and (p[end - 1] == '/' or p[end - 1] == '\\')) end -= 1;
    return p[0..end];
}

pub fn isWithinRoot(path: []const u8, root: []const u8) bool {
    if (root.len == 0) return true;
    const r = trimTrailingSep(root);
    const p = trimTrailingSep(path);
    if (std.mem.eql(u8, p, r)) return true;
    if (p.len <= r.len) return false;
    if (!std.mem.startsWith(u8, p, r)) return false;
    return p[r.len] == '/' or p[r.len] == '\\';
}

fn createLiveSession(srv: *Server, opts: CreateSessionOpts) !*LiveSession {
    const gpa = srv.gpa;
    const io = srv.io;
    const self = try gpa.create(LiveSession);
    errdefer gpa.destroy(self);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    const base_cwd = if (srv.workspace_root.len > 0) srv.workspace_root else srv.cwd;
    const req_cwd = if (opts.cwd.len > 0) opts.cwd else base_cwd;
    const cwd = util.canonicalPath(a, io, srv.env, base_cwd, req_cwd) catch try a.dupe(u8, base_cwd);
    if (srv.workspace_root.len > 0 and !isWithinRoot(cwd, srv.workspace_root)) {
        return error.WorkspaceForbidden;
    }

    var settings = srv.base_settings;
    settings.cwd = cwd;
    settings.no_session = false;
    if (opts.mode.len > 0) {
        if (policy_mod.parseMode(opts.mode) == null) return error.InvalidMode;
        settings.mode = try a.dupe(u8, opts.mode);
    }
    if (opts.effort.len > 0) {
        settings.effort = try a.dupe(u8, opts.effort);
    }
    if (opts.max_turns > 0) {
        settings.max_turns = @min(opts.max_turns, 500);
    }

    var model = srv.base_model;
    if (opts.model.len > 0) {
        var m_settings = settings;
        m_settings.model_ref = opts.model;
        m_settings.provider = "";
        var auth = config.loadAuth(a, io, srv.env, srv.agent_dir);
        defer auth.deinit();
        const r = config.resolveModel(a, srv.env, &auth, srv.cfg_file, m_settings) catch return error.InvalidModel;
        model = r.model;
    }

    var sess: *session_mod.Session = undefined;
    if (opts.session_id.len > 0) {
        sess = session_mod.Session.load(gpa, io, srv.agent_dir, opts.session_id) catch blk: {
            const first = a.print("web session {s}", .{opts.session_id}) catch "web session";
            break :blk try session_mod.Session.init(gpa, io, srv.agent_dir, cwd, model.id, first);
        };
    } else {
        sess = try session_mod.Session.init(gpa, io, srv.agent_dir, cwd, model.id, "web session");
    }
    errdefer sess.deinit();
    const id = try a.dupe(u8, sess.id);
    self.* = .{
        .gpa = gpa,
        .io = io,
        .srv = srv,
        .arena = arena,
        .id = id,
        .cwd = cwd,
        .sess = sess,
        .agent = undefined,
        .log = EventLog.init(gpa, io),
        .created_ms = nowMs(io),
    };
    const agent = try agent_mod.Agent.init(.{
        .gpa = gpa,
        .io = io,
        .env = srv.env,
        .child_env = srv.child_env,
        .cwd = cwd,
        .agent_dir = srv.agent_dir,
        .settings = settings,
        .model = model,
    }, &self.cancel);
    self.agent = agent;
    if (opts.system_prompt.len > 0) {
        self.agent.system_prompt = try self.agent.arena.allocator().print("{s}\n\n{s}", .{ self.agent.system_prompt, opts.system_prompt });
    }
    if (opts.goal.len > 0) {
        self.agent.goal = try self.agent.arena.allocator().dupe(u8, opts.goal);
    }
    self.agent.observer = self.observer();
    self.agent.on_change_ctx = self;
    self.agent.on_change = LiveSession.onChange;
    if (sess.messages.items.len > 0) self.agent.importMessages(sess.messages.items);
    for (sess.changes.items) |c| self.agent.recordTrackedChange(c.id, c.msg_id, c.path);
    return self;
}

fn respond(request: *http.Server.Request, status: u16, ct: []const u8, body: []const u8) void {
    request.respond(body, .{
        .status = @fromBackingInt(@intCast(status)),
        .keep_alive = false,
        .extra_headers = &.{.{ .name = "content-type", .value = ct }},
    }) catch {};
}

fn respondJson(request: *http.Server.Request, a: Allocator, status: u16, v: json.Value) void {
    const body = json.stringify(a, v) catch "{\"error\":\"out of memory\"}";
    respond(request, status, "application/json", body);
}

fn respondErr(request: *http.Server.Request, a: Allocator, status: u16, msg: []const u8) void {
    const v = json.object(a, .{ .@"error" = msg }) catch return;
    respondJson(request, a, status, v);
}

fn hostAllowed(host: []const u8, exposed: bool) bool {
    if (host.len == 0) return true;
    // Strip port (handle IPv6 brackets).
    var h = host;
    if (h.len > 0 and h[0] == '[') {
        if (std.mem.findScalar(u8, h, ']')) |rb| h = h[0 .. rb + 1];
    } else if (std.mem.findScalar(u8, h, ':')) |c| {
        h = h[0..c];
    }
    if (std.ascii.eqlIgnoreCase(h, "localhost") or std.mem.eql(u8, h, "127.0.0.1") or std.mem.eql(u8, h, "[::1]") or std.mem.eql(u8, h, "::1")) return true;
    return exposed;
}

fn hostWithoutPort(s: []const u8) []const u8 {
    if (s.len > 0 and s[0] == '[') {
        if (std.mem.findScalar(u8, s, ']')) |rb| return s[0 .. rb + 1];
        return s;
    }
    if (std.mem.findScalar(u8, s, ':')) |c| return s[0..c];
    return s;
}

fn originAllowed(origin: []const u8, host: []const u8) bool {
    if (origin.len == 0) return true;
    const sep = std.mem.find(u8, origin, "://") orelse return false;
    var o = origin[sep + 3 ..];
    if (std.mem.findScalar(u8, o, '/')) |slash| o = o[0..slash];
    if (std.ascii.eqlIgnoreCase(o, host)) return true;
    const h = hostWithoutPort(o);
    return std.ascii.eqlIgnoreCase(h, "localhost") or std.mem.eql(u8, h, "127.0.0.1") or std.mem.eql(u8, h, "[::1]");
}

const Req = struct {
    method: http.Method,
    path: []const u8,
    query: []const u8 = "",
    host: []const u8 = "",
    authorization: []const u8 = "",
    origin: []const u8 = "",
    last_event_id: []const u8 = "",
    body: []const u8 = "",
};

fn queryParam(query: []const u8, name: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, query, '&');
    while (it.next()) |kv| {
        if (std.mem.findScalar(u8, kv, '=')) |eq| {
            if (std.mem.eql(u8, kv[0..eq], name)) return kv[eq + 1 ..];
        }
    }
    return null;
}

fn authorized(srv: *Server, req: Req) bool {
    if (srv.token.len == 0) return true;
    // The Web UI shell and liveness probe are public; every other API route
    // requires the bearer token when one is configured.
    if (std.mem.eql(u8, req.path, "/api/health") or std.mem.eql(u8, req.path, "/") or std.mem.eql(u8, req.path, "/index.html")) return true;
    if (std.mem.startsWith(u8, req.authorization, "Bearer ")) {
        const tok = req.authorization[7..];
        if (std.mem.eql(u8, tok, srv.token)) return true;
    }
    if (queryParam(req.query, "token")) |t| if (std.mem.eql(u8, t, srv.token)) return true;
    return false;
}

fn findLive(srv: *Server, id: []const u8) ?*LiveSession {
    srv.mutex.lockUncancelable(srv.io);
    defer srv.mutex.unlock(srv.io);
    return srv.sessions.get(id);
}

fn sessionJson(s: *LiveSession, a: Allocator) !json.Value {
    const pending_idx: ?usize = if (s.sess.pending_rewind) |pr| pr.target_len else null;
    return json.object(a, .{
        .id = s.id,
        .title = s.sess.title,
        .cwd = s.cwd,
        .model = try s.agent.model.ref(a),
        .mode = @tagName(s.agent.mode),
        .effort = s.agent.settings.effort,
        .running = s.isRunning(),
        .messages = s.agent.messages.items.len,
        .updated_ns = s.sess.updated_ns,
        .last_seq = s.log.lastSeq(),
        .read_only = s.sess.read_only,
        .pending_rewind_index = pending_idx,
        .vision = s.agent.model.vision,
    });
}

fn routePrompt(srv: *Server, s: *LiveSession, request: *http.Server.Request, a: Allocator, req: Req) void {
    _ = srv;
    const v = json.parse(a, req.body) catch return respondErr(request, a, 400, "invalid JSON body");
    const text = json.str(v, "text");
    var imgs: std.ArrayList(provider.ImageAttachment) = .empty;
    for (json.arr(v, "images")) |iv| {
        if (imgs.items.len >= provider.max_images_per_prompt) {
            return respondErr(request, a, 400, "too many image attachments (max 4)");
        }
        const mime = if (json.str(iv, "media_type").len > 0) json.str(iv, "media_type") else json.str(iv, "mimeType");
        const data = json.str(iv, "data");
        provider.validateImageAttachment(mime, data) catch |e| {
            return respondErr(request, a, 400, @errorName(e));
        };
        imgs.append(a, .{ .media_type = mime, .data = data }) catch return respondErr(request, a, 500, "out of memory");
    }
    if (text.len == 0 and imgs.items.len == 0) return respondErr(request, a, 400, "text is required");
    const after_seq = s.log.lastSeq();
    if (!s.startPrompt(text, imgs.items)) return respondErr(request, a, 409, "a turn is already running on this session");
    respondJson(request, a, 202, json.object(a, .{ .ok = true, .id = s.id, .after_seq = after_seq }) catch return);
}

fn routeEvents(srv: *Server, s: *LiveSession, request: *http.Server.Request, a: Allocator, req: Req) void {
    _ = a;
    var after: u64 = 0;
    if (req.last_event_id.len > 0) after = std.fmt.parseInt(u64, std.mem.trim(u8, req.last_event_id, " \t"), 10) catch 0;
    if (queryParam(req.query, "after")) |q| after = std.fmt.parseInt(u64, q, 10) catch after;
    var bw = request.respondStreaming(&.{}, .{ .respond_options = .{
        .transfer_encoding = .none,
        .keep_alive = false,
        .extra_headers = &.{
            .{ .name = "content-type", .value = "text/event-stream" },
            .{ .name = "cache-control", .value = "no-cache" },
            .{ .name = "connection", .value = "keep-alive" },
        },
    } }) catch return;
    bw.writer.writeAll(": jig event stream\n\n") catch return;
    bw.flush() catch return;
    var last_keepalive = nowMs(srv.io);
    while (true) {
        const batch = s.log.readAfter(srv.gpa, after) catch break;
        defer srv.gpa.free(batch.data);
        if (batch.data.len > 0) {
            bw.writer.writeAll(batch.data) catch break;
            bw.flush() catch break;
            after = batch.last_seq;
            last_keepalive = nowMs(srv.io);
        } else if (nowMs(srv.io) - last_keepalive >= 10_000) {
            bw.writer.writeAll(": keepalive\n\n") catch break;
            bw.flush() catch break;
            last_keepalive = nowMs(srv.io);
        }
        Io.sleep(srv.io, Io.Duration.fromMilliseconds(80), .awake) catch {};
    }
}

fn route(srv: *Server, request: *http.Server.Request, a: Allocator, req: Req) void {
    // Security gates.
    if (!hostAllowed(req.host, srv.exposed)) return respondErr(request, a, 403, "host not allowed");
    if (!authorized(srv, req)) return respondErr(request, a, 401, "unauthorized: provide Authorization: Bearer <token>");
    if (req.method == .POST or req.method == .DELETE or req.method == .PUT) {
        if (!originAllowed(req.origin, req.host)) return respondErr(request, a, 403, "origin not allowed");
    }

    const path = req.path;
    if (std.mem.eql(u8, path, "/") or std.mem.eql(u8, path, "/index.html")) {
        return respond(request, 200, "text/html; charset=utf-8", web_ui);
    }
    if (std.mem.eql(u8, path, "/api/health")) {
        srv.mutex.lockUncancelable(srv.io);
        const live_count = srv.sessions.count();
        srv.mutex.unlock(srv.io);
        return respondJson(request, a, 200, json.object(a, .{ .ok = true, .version = version, .sessions = live_count }) catch return);
    }
    if (std.mem.eql(u8, path, "/api/models")) {
        var list = json.emptyArray(a);
        for (config.presets) |p| {
            if (p.models.len == 0) {
                const ref = a.print("{s}/{s}", .{ p.name, p.default_model }) catch continue;
                const item = json.object(a, .{ .ref = ref, .provider = p.name, .id = p.default_model, .configured = srv.auth_store.get(p.name) != null }) catch continue;
                json.push(&list, item) catch continue;
                continue;
            }
            for (p.models) |m| {
                const ref = a.print("{s}/{s}", .{ p.name, m.id }) catch continue;
                const item = json.object(a, .{
                    .ref = ref,
                    .provider = p.name,
                    .id = m.id,
                    .context_window = m.context_window,
                    .max_output = m.max_output,
                    .reasoning = m.reasoning,
                    .configured = srv.auth_store.get(p.name) != null or (p.env.len == 0),
                }) catch continue;
                json.push(&list, item) catch continue;
            }
        }
        return respondJson(request, a, 200, json.object(a, .{
            .current = .{ .provider = srv.base_model.provider, .id = srv.base_model.id, .ref = srv.base_model.ref(a) catch "" },
            .models = list,
        }) catch return);
    }
    if (std.mem.eql(u8, path, "/api/sessions")) {
        if (req.method == .GET) {
            var list = json.emptyArray(a);
            // Live sessions first.
            srv.mutex.lockUncancelable(srv.io);
            var it = srv.sessions.iterator();
            while (it.next()) |e| {
                json.push(&list, sessionJson(e.value_ptr.*, a) catch continue) catch continue;
            }
            srv.mutex.unlock(srv.io);
            // Saved sessions not live.
            for (session_mod.list(a, srv.io, srv.agent_dir)) |inf| {
                var live = false;
                for (json.items(list)) |item| {
                    if (std.mem.eql(u8, json.str(item, "id"), inf.id)) {
                        live = true;
                        break;
                    }
                }
                if (live) continue;
                json.push(&list, json.object(a, .{
                    .id = inf.id,
                    .title = inf.title,
                    .cwd = inf.cwd,
                    .model = inf.model,
                    .running = false,
                    .messages = inf.message_count,
                    .updated_ns = inf.updated_ns,
                }) catch continue) catch continue;
            }
            return respondJson(request, a, 200, json.object(a, .{ .sessions = list }) catch return);
        }
        if (req.method == .POST) {
            const v = if (req.body.len > 0) (json.parse(a, req.body) catch return respondErr(request, a, 400, "invalid JSON")) else json.emptyObject();
            const mt_raw = json.intOr(v, "max_turns", 0);
            const eff = blk: {
                const e = json.str(v, "effort");
                break :blk if (e.len > 0) e else json.str(v, "thinking");
            };
            const s = createLiveSession(srv, .{
                .cwd = json.str(v, "cwd"),
                .session_id = json.str(v, "session_id"),
                .model = json.str(v, "model"),
                .mode = json.str(v, "mode"),
                .effort = eff,
                .system_prompt = json.str(v, "system_prompt"),
                .goal = json.str(v, "goal"),
                .max_turns = if (mt_raw > 0) @intCast(@min(mt_raw, 500)) else 0,
            }) catch |e| switch (e) {
                error.WorkspaceForbidden => return respondErr(request, a, 403, "cwd outside workspace root"),
                error.InvalidMode => return respondErr(request, a, 400, "invalid permission mode"),
                error.InvalidModel => return respondErr(request, a, 400, "cannot resolve model"),
                else => return respondErr(request, a, 500, @errorName(e)),
            };
            srv.mutex.lockUncancelable(srv.io);
            srv.sessions.put(srv.gpa, s.id, s) catch {
                srv.mutex.unlock(srv.io);
                s.deinit();
                return respondErr(request, a, 500, "out of memory");
            };
            srv.mutex.unlock(srv.io);
            return respondJson(request, a, 201, sessionJson(s, a) catch return);
        }
        return respondErr(request, a, 405, "method not allowed");
    }
    if (std.mem.startsWith(u8, path, "/api/sessions/")) {
        const rest = path["/api/sessions/".len..];
        const slash = std.mem.findScalar(u8, rest, '/');
        const sid = if (slash) |i| rest[0..i] else rest;
        const action = if (slash) |i| rest[i + 1 ..] else "";
        const s = findLive(srv, sid) orelse {
            // A saved session can be opened by prompting/reading: auto-load it.
            if ((req.method == .POST or req.method == .GET) and (std.mem.eql(u8, action, "prompt") or std.mem.eql(u8, action, "events") or action.len == 0)) {
                const loaded = createLiveSession(srv, .{ .session_id = sid }) catch return respondErr(request, a, 404, "session not found");
                srv.mutex.lockUncancelable(srv.io);
                srv.sessions.put(srv.gpa, loaded.id, loaded) catch {
                    srv.mutex.unlock(srv.io);
                    loaded.deinit();
                    return respondErr(request, a, 500, "out of memory");
                };
                srv.mutex.unlock(srv.io);
                return route(srv, request, a, .{ .method = req.method, .path = path, .query = req.query, .host = req.host, .authorization = req.authorization, .origin = req.origin, .last_event_id = req.last_event_id, .body = req.body });
            }
            return respondErr(request, a, 404, "session not found");
        };
        if (action.len == 0) {
            if (req.method == .GET) {
                var detail = sessionJson(s, a) catch return;
                detail.object.put(a, "messages", .{ .array = blk: {
                    var arr = json.emptyArray(a);
                    for (s.agent.messages.items) |m| json.push(&arr, m) catch {};
                    break :blk arr.array;
                } }) catch {};
                return respondJson(request, a, 200, detail);
            }
            if (req.method == .DELETE) {
                s.stopTurn();
                srv.mutex.lockUncancelable(srv.io);
                if (srv.sessions.fetchRemove(s.id)) |kv| {
                    srv.retired.append(srv.gpa, kv.value) catch {};
                }
                srv.mutex.unlock(srv.io);
                return respondJson(request, a, 200, json.object(a, .{ .ok = true }) catch return);
            }
            return respondErr(request, a, 405, "method not allowed");
        }
        if (std.mem.eql(u8, action, "prompt")) {
            if (req.method != .POST) return respondErr(request, a, 405, "POST required");
            return routePrompt(srv, s, request, a, req);
        }
        if (std.mem.eql(u8, action, "events")) {
            return routeEvents(srv, s, request, a, req);
        }
        if (std.mem.eql(u8, action, "cancel")) {
            s.stopTurn();
            return respondJson(request, a, 200, json.object(a, .{ .ok = true }) catch return);
        }
        if (std.mem.eql(u8, action, "permission")) {
            const v = json.parse(a, req.body) catch return respondErr(request, a, 400, "invalid JSON");
            const allow = json.boolOr(v, "allow", false);
            const id: u64 = @intCast(@max(json.intOr(v, "id", 0), 0));
            const ok = s.answerPermission(id, allow);
            return respondJson(request, a, 200, json.object(a, .{ .ok = ok }) catch return);
        }
        if (std.mem.eql(u8, action, "mode")) {
            const v = json.parse(a, req.body) catch return respondErr(request, a, 400, "invalid JSON");
            const m = policy_mod.parseMode(json.str(v, "mode")) orelse return respondErr(request, a, 400, "invalid mode");
            s.agent.mode = m;
            return respondJson(request, a, 200, json.object(a, .{ .ok = true, .mode = @tagName(m) }) catch return);
        }
        if (std.mem.eql(u8, action, "model")) {
            const v = json.parse(a, req.body) catch return respondErr(request, a, 400, "invalid JSON");
            const ref = json.str(v, "model");
            var settings = srv.base_settings;
            settings.model_ref = ref;
            settings.provider = "";
            var auth = config.loadAuth(s.arena.allocator(), srv.io, srv.env, srv.agent_dir);
            defer auth.deinit();
            const r = config.resolveModel(s.arena.allocator(), srv.env, &auth, srv.cfg_file, settings) catch return respondErr(request, a, 400, "cannot resolve model");
            s.agent.model = r.model;
            return respondJson(request, a, 200, json.object(a, .{ .ok = true, .model = r.model.ref(a) catch ref }) catch return);
        }
        if (std.mem.eql(u8, action, "thinking")) {
            const v = json.parse(a, req.body) catch return respondErr(request, a, 400, "invalid JSON");
            const eff = blk: {
                const e = json.str(v, "effort");
                break :blk if (e.len > 0) e else json.str(v, "thinking");
            };
            if (eff.len == 0) return respondErr(request, a, 400, "effort is required");
            s.agent.settings.effort = s.arena.allocator().dupe(u8, eff) catch return respondErr(request, a, 500, "out of memory");
            return respondJson(request, a, 200, json.object(a, .{ .ok = true, .effort = s.agent.settings.effort }) catch return);
        }
        if (std.mem.eql(u8, action, "fork")) {
            if (req.method != .POST) return respondErr(request, a, 405, "POST required");
            if (s.isRunning()) return respondErr(request, a, 409, "session is busy");
            s.sess.syncMessages(s.agent.messages.items);
            s.sess.save() catch {};
            const forked_sess = s.sess.fork() catch return respondErr(request, a, 500, "cannot fork session");
            const forked_id = a.dupe(u8, forked_sess.id) catch {
                forked_sess.deinit();
                return respondErr(request, a, 500, "out of memory");
            };
            forked_sess.deinit();
            const live = createLiveSession(srv, .{
                .cwd = s.cwd,
                .session_id = forked_id,
                .mode = @tagName(s.agent.mode),
                .effort = s.agent.settings.effort,
            }) catch |e| return respondErr(request, a, 500, @errorName(e));
            srv.mutex.lockUncancelable(srv.io);
            srv.sessions.put(srv.gpa, live.id, live) catch {
                srv.mutex.unlock(srv.io);
                live.deinit();
                return respondErr(request, a, 500, "out of memory");
            };
            srv.mutex.unlock(srv.io);
            return respondJson(request, a, 201, sessionJson(live, a) catch return);
        }
        if (std.mem.eql(u8, action, "compact")) {
            if (s.isRunning()) return respondErr(request, a, 409, "session is busy");
            _ = s.agent.compact();
            s.sess.syncMessages(s.agent.messages.items);
            s.sess.save() catch {};
            return respondJson(request, a, 200, json.object(a, .{ .ok = true, .messages = s.agent.messages.items.len }) catch return);
        }
        if (std.mem.eql(u8, action, "rewind")) {
            if (req.method != .POST) return respondErr(request, a, 405, "POST required");
            if (s.isRunning()) return respondErr(request, a, 409, "session is busy");
            const v = json.parse(a, req.body) catch return respondErr(request, a, 400, "invalid JSON");
            s.sess.syncMessages(s.agent.messages.items);
            const idx = json.intOr(v, "index", -1);
            if (idx < 0 or @as(usize, @intCast(idx)) > s.sess.messages.items.len) return respondErr(request, a, 400, "index out of range");
            const dry_run = json.boolOr(v, "dry_run", false);
            const target_idx: usize = @intCast(idx);
            const res = if (dry_run)
                (s.sess.planRewind(a, target_idx) catch return respondErr(request, a, 500, "out of memory"))
            else
                s.sess.rewind(a, target_idx);
            if (res.ok and !dry_run) {
                s.agent.resetConversation();
                s.agent.importMessages(s.sess.messages.items);
                for (s.sess.changes.items) |c| s.agent.recordTrackedChange(c.id, c.msg_id, c.path);
            }
            const status: u16 = if (res.ok) 200 else if (res.conflicts.len > 0) 409 else 500;
            const payload = session_mod.rewindResultJson(a, res, s.agent.messages.items.len) catch return respondErr(request, a, 500, "out of memory");
            return respondJson(request, a, status, payload);
        }
        return respondErr(request, a, 404, "unknown session route");
    }
    return respondErr(request, a, 404, "not found");
}

fn connection(srv: *Server, stream: net.Stream) void {
    const io = srv.io;
    defer stream.close(io);
    var arena: std.heap.ArenaAllocator = .init(srv.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var in_buf: [32 * 1024]u8 = undefined;
    var out_buf: [16 * 1024]u8 = undefined;
    var sr = stream.reader(io, &in_buf);
    var sw = stream.writer(io, &out_buf);
    var hs = http.Server.init(&sr.interface, &sw.interface);
    var request = hs.receiveHead() catch return;
    const target = a.dupe(u8, request.head.target) catch return;
    const q = std.mem.findScalar(u8, target, '?');
    var req: Req = .{
        .method = request.head.method,
        .path = if (q) |i| target[0..i] else target,
        .query = if (q) |i| target[i + 1 ..] else "",
    };
    var it = request.iterateHeaders();
    while (it.next()) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "host")) req.host = a.dupe(u8, h.value) catch return;
        if (std.ascii.eqlIgnoreCase(h.name, "authorization")) req.authorization = a.dupe(u8, h.value) catch return;
        if (std.ascii.eqlIgnoreCase(h.name, "origin")) req.origin = a.dupe(u8, h.value) catch return;
        if (std.ascii.eqlIgnoreCase(h.name, "last-event-id")) req.last_event_id = a.dupe(u8, h.value) catch return;
    }
    const has_body = request.head.content_length != null or request.head.transfer_encoding == .chunked;
    if ((request.head.content_length orelse 0) > max_body) return respondErr(&request, a, 413, "request body too large");
    if (has_body) {
        var body_buf: [8192]u8 = undefined;
        const r = request.readerExpectContinue(&body_buf) catch return;
        req.body = r.allocRemaining(a, .limited(max_body)) catch return respondErr(&request, a, 413, "request body too large");
    }
    route(srv, &request, a, req);
}

fn connThread(srv: *Server, stream: net.Stream) void {
    connection(srv, stream);
}

fn isLoopbackHost(host: []const u8) bool {
    return std.mem.eql(u8, host, "127.0.0.1") or std.mem.eql(u8, host, "localhost") or std.mem.eql(u8, host, "::1");
}

pub fn run(o: anytype, gpa: Allocator, io: Io, env: *const std.process.Environ.Map) u8 {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const cwd = std.process.currentPathAlloc(io, a) catch return 1;
    const agent_dir = config.resolveAgentDir(a, io, env, o.agent_dir) catch return 1;
    const cfg_file = config.loadConfigFile(a, io, agent_dir);
    var auth = config.loadAuth(a, io, env, agent_dir);
    const mode_str: []const u8 = if (o.yolo) "yolo" else if (o.permission.len > 0) o.permission else "auto";
    const settings: config.Settings = .{
        .agent_dir = agent_dir,
        .cwd = cwd,
        .model_ref = o.model,
        .provider = o.provider,
        .effort = if (o.thinking.len > 0) o.thinking else "high",
        .api_key = o.api_key,
        .base_url = o.base_url,
        .mode = mode_str,
        .sandbox = o.sandbox,
        .no_mcp = o.no_mcp,
        .no_skills = o.no_skills,
        .no_session = false,
        .no_context_files = o.no_context_files,
        .max_turns = o.max_turns,
        .subagents = o.subagents,
        .web_tools = o.web_tools,
        .hook_allow_project = o.allow_project_hooks,
    };
    const resolved = config.resolveModel(a, env, &auth, cfg_file, settings) catch return 1;
    if (resolved.auth_missing and settings.api_key.len == 0) {
        _ = std.Io.File.stderr().writeStreamingAll(io, "error: no API key configured for the selected provider. Run `jig auth login <provider>` first.\n") catch {};
        return 1;
    }
    const child_env = a.create(std.process.Environ.Map) catch return 1;
    child_env.* = childEnvBuild(a, env, agent_dir, cwd) catch return 1;

    const raw_ws_root = if (o.serve_workspace_root.len > 0) o.serve_workspace_root else util.trimSpace(util.getenv(env, "JIG_WORKSPACE_ROOT"));
    const ws_root = if (raw_ws_root.len > 0)
        (util.canonicalPath(a, io, env, cwd, raw_ws_root) catch raw_ws_root)
    else
        "";

    var srv: Server = .{
        .gpa = gpa,
        .io = io,
        .env = env,
        .arena = arena,
        .agent_dir = agent_dir,
        .cwd = cwd,
        .workspace_root = ws_root,
        .base_settings = settings,
        .base_model = resolved.model,
        .child_env = child_env,
        .auth_store = auth,
        .cfg_file = cfg_file,
    };
    const host_in: []const u8 = o.serve_host;
    const exposed = host_in.len > 0 and !isLoopbackHost(host_in);
    srv.exposed = exposed;
    const addr: net.IpAddress = if (host_in.len == 0) .{ .ip4 = .loopback(o.serve_port) } else net.IpAddress.parse(host_in, o.serve_port) catch {
        _ = std.Io.File.stderr().writeStreamingAll(io, "jig serve: --host must be an IP address (e.g. 127.0.0.1 or 0.0.0.0)\n") catch {};
        return 1;
    };
    var listener = addr.listen(io, .{ .reuse_address = true }) catch |e| {
        var buf: [256]u8 = undefined;
        const msg = std.mem.print(&buf, "jig serve: cannot listen on port {d}: {s}\n", .{ o.serve_port, @errorName(e) }) catch "jig serve: cannot listen\n";
        _ = std.Io.File.stderr().writeStreamingAll(io, msg) catch {};
        return 1;
    };
    defer listener.deinit(io);
    const port = listener.socket.address.getPort();
    const env_tok = util.trimSpace(util.getenv(env, "JIG_SERVE_TOKEN"));
    if (exposed or o.serve_token or env_tok.len > 0) {
        if (env_tok.len > 0) {
            srv.token = env_tok;
        } else {
            var rnd: [16]u8 = undefined;
            io.random(&rnd);
            srv.token = a.print("{s}", .{std.fmt.bytesToHex(rnd, .lower)}) catch "";
        }
    }
    const shown_host = if (host_in.len == 0 or std.mem.eql(u8, host_in, "0.0.0.0") or std.mem.eql(u8, host_in, "::")) "127.0.0.1" else host_in;
    var msg_buf: [512]u8 = undefined;
    const msg = if (srv.token.len > 0)
        std.mem.print(&msg_buf, "jig serve listening on http://{s}:{d}/#token={s}\n", .{ shown_host, port, srv.token }) catch "jig serve listening\n"
    else
        std.mem.print(&msg_buf, "jig serve listening on http://{s}:{d}/\n", .{ shown_host, port }) catch "jig serve listening\n";
    _ = std.Io.File.stdout().writeStreamingAll(io, msg) catch {};
    _ = std.Io.File.stdout().writeStreamingAll(io, "API: GET /api/health · /api/models · /api/sessions · POST /api/sessions/:id/prompt · GET /api/sessions/:id/events (SSE)\n") catch {};

    while (true) {
        const stream = listener.accept(io) catch |e| switch (e) {
            error.Canceled => return 0,
            else => continue,
        };
        const t = std.Thread.spawn(.{}, connThread, .{ &srv, stream }) catch {
            stream.close(io);
            continue;
        };
        t.detach();
    }
}

test "isWithinRoot prevents sibling prefix escapes" {
    try std.testing.expect(isWithinRoot("/srv/ws", "/srv/ws"));
    try std.testing.expect(isWithinRoot("/srv/ws/", "/srv/ws"));
    try std.testing.expect(isWithinRoot("/srv/ws/user1", "/srv/ws"));
    try std.testing.expect(isWithinRoot("/srv/ws/user1/sub", "/srv/ws/"));
    try std.testing.expect(!isWithinRoot("/srv/ws-evil", "/srv/ws"));
    try std.testing.expect(!isWithinRoot("/srv/other", "/srv/ws"));
    try std.testing.expect(isWithinRoot("/anywhere", ""));
}
