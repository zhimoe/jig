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
const events = @import("../protocol/events.zig");
const config = @import("../provider/config.zig");
const agent_mod = @import("../agent/agent.zig");
const provider = @import("../provider/provider.zig");
const policy_mod = @import("../coding/policy.zig");
const sandbox_mod = @import("../coding/sandbox.zig");
const session_mod = @import("../agent/session.zig");
const host_mod = @import("../agent/host.zig");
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

const Metrics = struct {
    turns: std.atomic.Value(u64) = .init(0),
    tool_calls: std.atomic.Value(u64) = .init(0),
    tokens_in: std.atomic.Value(u64) = .init(0),
    tokens_out: std.atomic.Value(u64) = .init(0),
    cache_read: std.atomic.Value(u64) = .init(0),
    cost_micros: std.atomic.Value(u64) = .init(0),
};

fn addCounter(atom: *std.atomic.Value(u64), v: i64) void {
    if (v > 0) _ = atom.fetchAdd(@intCast(v), .monotonic);
}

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
    exposed: bool = false,
    started_ms: i64 = 0,
    metrics: Metrics = .{},
};

const LiveSession = struct {
    gpa: Allocator,
    io: Io,
    srv: *Server,
    arena: std.heap.ArenaAllocator,
    id: []const u8,
    cwd: []const u8,
    host: *host_mod.SessionHost,
    /// Convenience aliases owned by `host`; do not deinit separately.
    sess: *session_mod.Session,
    agent: *agent_mod.Agent,
    log: EventLog,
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
        };
    }

    fn onText(ctx: ?*anyopaque, s: []const u8) void {
        const self: *LiveSession = @ptrCast(@alignCast(ctx.?));
        var tmp: std.heap.ArenaAllocator = .init(self.gpa);
        defer tmp.deinit();
        const a = tmp.allocator();
        _ = self.log.publish(a, events.text(a, s) catch return);
    }
    fn onThinking(ctx: ?*anyopaque, s: []const u8) void {
        const self: *LiveSession = @ptrCast(@alignCast(ctx.?));
        var tmp: std.heap.ArenaAllocator = .init(self.gpa);
        defer tmp.deinit();
        const a = tmp.allocator();
        _ = self.log.publish(a, events.thinking(a, s) catch return);
    }
    fn onToolStart(ctx: ?*anyopaque, id: []const u8, name: []const u8, input: json.Value) void {
        const self: *LiveSession = @ptrCast(@alignCast(ctx.?));
        _ = self.srv.metrics.tool_calls.fetchAdd(1, .monotonic);
        var tmp: std.heap.ArenaAllocator = .init(self.gpa);
        defer tmp.deinit();
        const a = tmp.allocator();
        _ = self.log.publish(a, events.toolStart(a, id, name, input) catch return);
    }
    fn onToolEnd(ctx: ?*anyopaque, id: []const u8, name: []const u8, content: []const u8, is_error: bool) void {
        const self: *LiveSession = @ptrCast(@alignCast(ctx.?));
        var tmp: std.heap.ArenaAllocator = .init(self.gpa);
        defer tmp.deinit();
        const a = tmp.allocator();
        _ = self.log.publish(a, events.toolEnd(a, id, name, content, is_error) catch return);
    }
    fn onTurnEnd(ctx: ?*anyopaque, res: *const provider.Response) void {
        const self: *LiveSession = @ptrCast(@alignCast(ctx.?));
        _ = self.srv.metrics.turns.fetchAdd(1, .monotonic);
        addCounter(&self.srv.metrics.tokens_in, res.tokens_in);
        addCounter(&self.srv.metrics.tokens_out, res.tokens_out);
        addCounter(&self.srv.metrics.cache_read, res.cache_read);
        if (res.cost_usd > 0 and std.math.isFinite(res.cost_usd)) {
            const micros: u64 = @intFromFloat(@round(@min(res.cost_usd, 1e12) * 1_000_000.0));
            _ = self.srv.metrics.cost_micros.fetchAdd(micros, .monotonic);
        }
        var tmp: std.heap.ArenaAllocator = .init(self.gpa);
        defer tmp.deinit();
        const a = tmp.allocator();
        _ = self.log.publish(a, events.turnEnd(a, res.stop_reason, res.tokens_in, res.tokens_out, res.cache_read, res.cost_usd) catch return);
    }
    fn onAgentEnd(ctx: ?*anyopaque, res: *const agent_mod.TurnResult) void {
        const self: *LiveSession = @ptrCast(@alignCast(ctx.?));
        var tmp: std.heap.ArenaAllocator = .init(self.gpa);
        defer tmp.deinit();
        const a = tmp.allocator();
        _ = self.log.publish(a, events.agentEnd(a, res.stop_reason, res.err, res.final_text, res.steps, res.tokens_in, res.tokens_out, res.cost_usd) catch return);
    }
    fn onStatus(ctx: ?*anyopaque, s: []const u8) void {
        const self: *LiveSession = @ptrCast(@alignCast(ctx.?));
        var tmp: std.heap.ArenaAllocator = .init(self.gpa);
        defer tmp.deinit();
        const a = tmp.allocator();
        _ = self.log.publish(a, events.status(a, s) catch return);
    }
    fn onChange(ctx: ?*anyopaque, ch: @import("../coding/tools.zig").Change) void {
        const self: *LiveSession = @ptrCast(@alignCast(ctx.?));
        self.sess.addChangeWithId(ch, self.agent.messageCount(), self.agent.lastMessageId(), self.agent.lastChangeId());
    }

    fn startPrompt(self: *LiveSession, text: []const u8, images: []const provider.ImageAttachment) host_mod.SubmitOutcome {
        self.sess.notePrompt(text);
        return self.host.submit(.{ .text = text, .images = images });
    }

    fn isRunning(self: *LiveSession) bool {
        return self.host.isRunning();
    }

    fn stopTurn(self: *LiveSession) void {
        self.host.stopTurn();
    }

    fn deinit(self: *LiveSession) void {
        self.host.deinit();
        self.log.deinit();
        self.arena.deinit();
        const gpa = self.gpa;
        gpa.destroy(self);
    }
};

fn childEnvBuild(a: Allocator, base: *const std.process.Environ.Map, cfg: config.ConfigFile, agent_dir: []const u8, cwd: []const u8) !std.process.Environ.Map {
    var env = try base.clone(a);
    try env.put("AI_AGENT", "jig");
    try env.put("JIG_WORKSPACE", cwd);
    try env.put("JIG_AGENT_DIR", agent_dir);
    try env.put("PAGER", "cat");
    try env.put("GIT_PAGER", "cat");
    config.stripProviderEnv(&env, cfg);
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
    max_cost: f64 = 0,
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
        settings.mode_explicit = true;
    }
    if (opts.effort.len > 0) {
        settings.effort = try a.dupe(u8, opts.effort);
        settings.effort_explicit = true;
    }
    if (opts.model.len > 0) {
        settings.model_ref = try a.dupe(u8, opts.model);
        settings.provider = "";
        settings.model_explicit = true;
    }
    if (opts.goal.len > 0) {
        settings.goal = try a.dupe(u8, opts.goal);
        settings.goal_explicit = true;
    }
    if (opts.max_turns > 0) {
        settings.max_turns = @min(opts.max_turns, 500);
    }
    if (opts.max_cost > 0) {
        settings.max_cost = opts.max_cost;
    }

    var loaded: ?*session_mod.Session = null;
    if (opts.session_id.len > 0) {
        loaded = try session_mod.Session.load(gpa, io, srv.agent_dir, opts.session_id);
    }
    var auth = config.loadAuth(gpa, io, srv.env, srv.agent_dir);
    defer auth.deinit();
    const hydrated = host_mod.hydrate(a, srv.env, &auth, srv.cfg_file, settings, loaded) catch |e| {
        if (loaded) |s| s.deinit();
        return e;
    };
    var sess: *session_mod.Session = undefined;
    if (loaded) |s| {
        sess = s;
    } else {
        sess = session_mod.Session.initWith(.{
            .gpa = gpa,
            .io = io,
            .agent_dir = srv.agent_dir,
            .cwd = cwd,
            .provider = hydrated.model.provider,
            .model = hydrated.model.id,
            .settings = host_mod.sessionSettings(hydrated),
            .title = "web session",
            .preview = "",
        }) catch |e| return e;
    }
    var session_owned = true;
    errdefer if (session_owned) sess.deinit();
    const id = a.dupe(u8, sess.id) catch |e| return e;
    const host = host_mod.SessionHost.init(.{
        .gpa = gpa,
        .io = io,
        .env = srv.env,
        .child_env = srv.child_env,
        .cwd = cwd,
        .agent_dir = srv.agent_dir,
        .settings = hydrated.settings,
        .model = hydrated.model,
        .session = sess,
        .allow_queue = true,
    }) catch |e| return e;
    session_owned = false;
    errdefer host.deinit();
    host_mod.applyToAgent(host.agent, hydrated);
    self.* = .{
        .gpa = gpa,
        .io = io,
        .srv = srv,
        .arena = arena,
        .id = id,
        .cwd = cwd,
        .host = host,
        .sess = host.session.?,
        .agent = host.agent,
        .log = EventLog.init(gpa, io),
        .created_ms = nowMs(io),
    };
    if (opts.system_prompt.len > 0) {
        self.agent.system_prompt = try self.agent.arena.allocator().print("{s}\n\n{s}", .{ self.agent.system_prompt, opts.system_prompt });
    }
    self.agent.observer = self.observer();
    self.agent.on_change_ctx = self;
    self.agent.on_change = LiveSession.onChange;
    if (self.sess.messages.items.len > 0) self.agent.importMessages(self.sess.messages.items);
    for (self.sess.changes.items) |c| self.agent.recordTrackedChange(c.id, c.msg_id, c.path);
    return self;
}

fn respond(request: *http.Server.Request, status: u16, ct: []const u8, body: []const u8) void {
    request.respond(body, .{
        .status = @fromBackingInt(@intCast(status)),
        .keep_alive = false,
        .extra_headers = &.{
            .{ .name = "content-type", .value = ct },
            .{ .name = "cache-control", .value = "no-store" },
            .{ .name = "x-content-type-options", .value = "nosniff" },
            .{ .name = "referrer-policy", .value = "no-referrer" },
            .{ .name = "x-frame-options", .value = "DENY" },
        },
    }) catch {};
}

fn secureEql(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    var diff: u8 = 0;
    for (a, b) |x, y| diff |= x ^ y;
    return diff == 0;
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

fn percentDecode(a: Allocator, s: []const u8) []const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] == '%' and i + 2 < s.len) {
            const h = std.fmt.charToDigit(s[i + 1], 16) catch {
                out.append(a, s[i]) catch {};
                continue;
            };
            const l = std.fmt.charToDigit(s[i + 2], 16) catch {
                out.append(a, s[i]) catch {};
                continue;
            };
            out.append(a, @intCast(h * 16 + l)) catch {};
            i += 2;
        } else if (s[i] == '+') {
            out.append(a, ' ') catch {};
        } else {
            out.append(a, s[i]) catch {};
        }
    }
    return out.toOwnedSlice(a) catch "";
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        var ok = true;
        for (needle, 0..) |c, j| {
            if (std.ascii.toLower(haystack[i + j]) != std.ascii.toLower(c)) {
                ok = false;
                break;
            }
        }
        if (ok) return true;
    }
    return false;
}

fn authorized(srv: *Server, req: Req) bool {
    if (srv.token.len == 0) return true;
    // The Web UI shell and liveness probe are public; every other API route
    // requires the bearer token when one is configured.
    if (std.mem.eql(u8, req.path, "/api/health") or std.mem.eql(u8, req.path, "/") or std.mem.eql(u8, req.path, "/index.html")) return true;
    if (std.mem.startsWith(u8, req.authorization, "Bearer ")) {
        const tok = req.authorization[7..];
        if (secureEql(tok, srv.token)) return true;
    }
    // Query-string tokens are accepted only for safe read/download requests
    // (EventSource and export links cannot set Authorization headers).
    if (req.method == .GET or req.method == .HEAD) {
        if (queryParam(req.query, "token")) |t| if (secureEql(t, srv.token)) return true;
    }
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
        .title_source = s.sess.title_source,
        .preview = s.sess.preview,
        .parent_session_id = s.sess.parent_session_id,
        .cwd = s.cwd,
        .provider = s.agent.model.provider,
        .model = try s.agent.model.ref(a),
        .mode = @tagName(s.agent.mode),
        .effort = s.agent.settings.effort,
        .goal = s.agent.goal,
        .settings = try json.object(a, .{
            .effort = s.agent.settings.effort,
            .mode = @tagName(s.agent.mode),
            .goal = s.agent.goal,
        }),
        .auth_missing = config.authMissing(s.agent.model),
        .running = s.isRunning(),
        .queued = s.host.hasQueued(),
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
    if (config.authMissing(s.agent.model)) {
        const msg = config.missingAuthMessage(a, s.agent.model.provider) catch return respondErr(request, a, 500, "out of memory");
        return respondErr(request, a, 400, msg);
    }
    const after_seq = s.log.lastSeq();
    switch (s.startPrompt(text, imgs.items)) {
        .started => respondJson(request, a, 202, json.object(a, .{ .ok = true, .id = s.id, .after_seq = after_seq }) catch return),
        .queued => respondJson(request, a, 202, json.object(a, .{ .ok = true, .queued = true, .id = s.id, .after_seq = after_seq }) catch return),
        .busy => respondErr(request, a, 409, "a turn is running and a follow-up is already queued"),
        .failed => respondErr(request, a, 500, "cannot start turn"),
    }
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
            .{ .name = "x-content-type-options", .value = "nosniff" },
            .{ .name = "referrer-policy", .value = "no-referrer" },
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
        var live_count: usize = 0;
        var running_count: usize = 0;
        var queued_count: usize = 0;
        srv.mutex.lockUncancelable(srv.io);
        live_count = srv.sessions.count();
        var hit = srv.sessions.valueIterator();
        while (hit.next()) |ls_ptr| {
            const ls = ls_ptr.*;
            if (ls.isRunning()) running_count += 1;
            if (ls.host.hasQueued()) queued_count += 1;
        }
        srv.mutex.unlock(srv.io);
        return respondJson(request, a, 200, json.object(a, .{ .ok = true, .version = version, .sessions = live_count, .running = running_count, .queued = queued_count }) catch return);
    }
    if (std.mem.eql(u8, path, "/api/metrics")) {
        var live_count: usize = 0;
        var running_count: usize = 0;
        var queued_count: usize = 0;
        var retired_count: usize = 0;
        var events_total: u64 = 0;
        srv.mutex.lockUncancelable(srv.io);
        live_count = srv.sessions.count();
        retired_count = srv.retired.items.len;
        var mit = srv.sessions.valueIterator();
        while (mit.next()) |ls_ptr| {
            const ls = ls_ptr.*;
            if (ls.isRunning()) running_count += 1;
            if (ls.host.hasQueued()) queued_count += 1;
            events_total += ls.log.lastSeq();
        }
        srv.mutex.unlock(srv.io);
        const uptime: i64 = @max(@divTrunc(nowMs(srv.io) - srv.started_ms, 1000), 0);
        const m_turns = srv.metrics.turns.load(.monotonic);
        const m_tools = srv.metrics.tool_calls.load(.monotonic);
        const m_tin = srv.metrics.tokens_in.load(.monotonic);
        const m_tout = srv.metrics.tokens_out.load(.monotonic);
        const m_cache = srv.metrics.cache_read.load(.monotonic);
        const m_cost_usd: f64 = @as(f64, @floatFromInt(srv.metrics.cost_micros.load(.monotonic))) / 1_000_000.0;
        const text = a.print(
            \\# HELP jig_info Build information.
            \\# TYPE jig_info gauge
            \\jig_info{{version="{s}"}} 1
            \\# HELP jig_sessions Live sessions.
            \\# TYPE jig_sessions gauge
            \\jig_sessions {d}
            \\# HELP jig_sessions_running Live sessions with a running turn.
            \\# TYPE jig_sessions_running gauge
            \\jig_sessions_running {d}
            \\# HELP jig_sessions_queued Live sessions with a queued follow-up.
            \\# TYPE jig_sessions_queued gauge
            \\jig_sessions_queued {d}
            \\# HELP jig_retired_sessions Sessions retired from the live map.
            \\# TYPE jig_retired_sessions gauge
            \\jig_retired_sessions {d}
            \\# HELP jig_events_total Total SSE events published by live sessions.
            \\# TYPE jig_events_total counter
            \\jig_events_total {d}
            \\# HELP jig_turns_total Total model turns completed.
            \\# TYPE jig_turns_total counter
            \\jig_turns_total {d}
            \\# HELP jig_tool_calls_total Total tool calls started.
            \\# TYPE jig_tool_calls_total counter
            \\jig_tool_calls_total {d}
            \\# HELP jig_tokens_input_total Total input tokens reported by providers.
            \\# TYPE jig_tokens_input_total counter
            \\jig_tokens_input_total {d}
            \\# HELP jig_tokens_output_total Total output tokens reported by providers.
            \\# TYPE jig_tokens_output_total counter
            \\jig_tokens_output_total {d}
            \\# HELP jig_tokens_cache_read_total Total cached input tokens reported by providers.
            \\# TYPE jig_tokens_cache_read_total counter
            \\jig_tokens_cache_read_total {d}
            \\# HELP jig_cost_usd_total Total model cost reported by providers in USD.
            \\# TYPE jig_cost_usd_total counter
            \\jig_cost_usd_total {d:.6}
            \\# HELP jig_uptime_seconds Server uptime in seconds.
            \\# TYPE jig_uptime_seconds gauge
            \\jig_uptime_seconds {d}
            \\
        , .{ version, live_count, running_count, queued_count, retired_count, events_total, m_turns, m_tools, m_tin, m_tout, m_cache, m_cost_usd, uptime }) catch return respondErr(request, a, 500, "out of memory");
        return respond(request, 200, "text/plain; version=0.0.4; charset=utf-8", text);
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
        var cit = srv.cfg_file.providers.iterator();
        while (cit.next()) |e| {
            const name = e.key_ptr.*;
            if (config.preset(name) != null) continue;
            const c = e.value_ptr.*;
            const model_id = if (c.model.len > 0) c.model else "default";
            const ref = a.print("{s}/{s}", .{ name, model_id }) catch continue;
            const has_env = c.env.len > 0 and util.trimSpace(util.getenv(srv.env, c.env)).len > 0;
            const item = json.object(a, .{
                .ref = ref,
                .provider = name,
                .id = model_id,
                .context_window = if (c.context_window > 0) c.context_window else 128_000,
                .max_output = if (c.max_output > 0) c.max_output else 16_384,
                .reasoning = c.reasoning orelse true,
                .configured = srv.auth_store.get(name) != null or c.api_key.len > 0 or has_env,
            }) catch continue;
            json.push(&list, item) catch continue;
        }
        return respondJson(request, a, 200, json.object(a, .{
            .current = .{ .provider = srv.base_model.provider, .id = srv.base_model.id, .ref = srv.base_model.ref(a) catch "" },
            .models = list,
        }) catch return);
    }
    if (std.mem.eql(u8, path, "/api/sessions")) {
        if (req.method == .GET) {
            const q_raw = queryParam(req.query, "q") orelse "";
            const q = if (q_raw.len > 0) percentDecode(a, q_raw) else "";
            var snippets: std.StringHashMapUnmanaged([]const u8) = .empty;
            if (q.len > 0) {
                for (session_mod.search(a, srv.io, srv.agent_dir, q)) |hit| {
                    snippets.put(a, hit.info.id, hit.snippet) catch {};
                }
            }
            var list = json.emptyArray(a);
            // Live sessions first.
            srv.mutex.lockUncancelable(srv.io);
            var it = srv.sessions.iterator();
            while (it.next()) |e| {
                const ls = e.value_ptr.*;
                if (q.len > 0) {
                    const matched = snippets.contains(ls.id) or containsIgnoreCase(ls.id, q) or containsIgnoreCase(ls.sess.title, q) or containsIgnoreCase(ls.cwd, q);
                    if (!matched) continue;
                }
                var item = sessionJson(ls, a) catch continue;
                if (q.len > 0) {
                    if (snippets.get(ls.id)) |sn| if (sn.len > 0) {
                        item.object.put(a, "snippet", .{ .string = sn }) catch {};
                    };
                }
                json.push(&list, item) catch continue;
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
                if (q.len > 0 and !snippets.contains(inf.id)) continue;
                var item = json.object(a, .{
                    .id = inf.id,
                    .title = inf.title,
                    .title_source = inf.title_source,
                    .preview = inf.preview,
                    .parent_session_id = inf.parent_session_id,
                    .cwd = inf.cwd,
                    .provider = inf.provider,
                    .model = inf.model,
                    .running = false,
                    .messages = inf.message_count,
                    .updated_ns = inf.updated_ns,
                }) catch continue;
                if (q.len > 0) {
                    if (snippets.get(inf.id)) |sn| if (sn.len > 0) {
                        item.object.put(a, "snippet", .{ .string = sn }) catch {};
                    };
                }
                json.push(&list, item) catch continue;
            }
            return respondJson(request, a, 200, json.object(a, .{ .sessions = list }) catch return);
        }
        if (req.method == .POST) {
            const v = if (req.body.len > 0) (json.parse(a, req.body) catch return respondErr(request, a, 400, "invalid JSON")) else json.emptyObject();
            const mt_raw = json.intOr(v, "max_turns", 0);
            const mc_raw = json.float(v, "max_cost");
            if (mc_raw < 0 or std.math.isNan(mc_raw) or std.math.isInf(mc_raw)) return respondErr(request, a, 400, "max_cost must be a non-negative number");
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
                .max_cost = mc_raw,
            }) catch |e| switch (e) {
                error.WorkspaceForbidden => return respondErr(request, a, 403, "cwd outside workspace root"),
                error.InvalidMode => return respondErr(request, a, 400, "invalid permission mode"),
                error.SessionNotFound, error.InvalidSession => return respondErr(request, a, 404, "session not found"),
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
            if ((req.method == .POST or req.method == .GET) and (std.mem.eql(u8, action, "prompt") or std.mem.eql(u8, action, "events") or std.mem.eql(u8, action, "export") or std.mem.eql(u8, action, "title") or action.len == 0)) {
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
        if (std.mem.eql(u8, action, "export")) {
            if (req.method != .GET) return respondErr(request, a, 405, "GET required");
            const md = session_mod.exportMarkdown(a, s.agent.messages.items) catch return respondErr(request, a, 500, "out of memory");
            return respond(request, 200, "text/markdown; charset=utf-8", md);
        }
        if (std.mem.eql(u8, action, "title")) {
            if (req.method != .POST) return respondErr(request, a, 405, "POST required");
            const v = json.parse(a, req.body) catch return respondErr(request, a, 400, "invalid JSON");
            const raw_title = std.mem.trim(u8, json.str(v, "title"), " \t\r\n");
            if (raw_title.len == 0) return respondErr(request, a, 400, "title is required");
            if (raw_title.len > 200) return respondErr(request, a, 400, "title is too long (max 200 bytes)");
            s.sess.updateAndSave(.{ .title = raw_title, .title_source = "user" }) catch |e| {
                const msg = a.print("cannot persist title: {s}", .{@errorName(e)}) catch "cannot persist title";
                return respondErr(request, a, 500, msg);
            };
            return respondJson(request, a, 200, json.object(a, .{ .ok = true, .title = s.sess.title }) catch return);
        }
        if (std.mem.eql(u8, action, "mode")) {
            if (req.method != .POST) return respondErr(request, a, 405, "POST required");
            const v = json.parse(a, req.body) catch return respondErr(request, a, 400, "invalid JSON");
            const m = policy_mod.parseMode(json.str(v, "mode")) orelse return respondErr(request, a, 400, "invalid mode");
            s.sess.updateAndSave(.{ .mode = @tagName(m) }) catch |e| {
                const msg = a.print("cannot persist mode: {s}", .{@errorName(e)}) catch "cannot persist mode";
                return respondErr(request, a, 500, msg);
            };
            s.agent.mode = m;
            s.agent.settings.mode = @tagName(m);
            return respondJson(request, a, 200, json.object(a, .{ .ok = true, .mode = @tagName(m) }) catch return);
        }
        if (std.mem.eql(u8, action, "model")) {
            if (req.method != .POST) return respondErr(request, a, 405, "POST required");
            const v = json.parse(a, req.body) catch return respondErr(request, a, 400, "invalid JSON");
            const ref = json.str(v, "model");
            if (ref.len == 0) return respondErr(request, a, 400, "model is required");
            var settings = srv.base_settings;
            settings.model_ref = ref;
            settings.provider = "";
            settings.model_explicit = true;
            var tmp: std.heap.ArenaAllocator = .init(srv.gpa);
            defer tmp.deinit();
            var auth = config.loadAuth(srv.gpa, srv.io, srv.env, srv.agent_dir);
            defer auth.deinit();
            const h = host_mod.hydrate(tmp.allocator(), srv.env, &auth, srv.cfg_file, settings, null) catch {
                return respondErr(request, a, 400, "cannot resolve model");
            };
            s.sess.updateAndSave(.{ .provider = h.model.provider, .model = h.model.id }) catch |e| {
                const msg = a.print("cannot persist model: {s}", .{@errorName(e)}) catch "cannot persist model";
                return respondErr(request, a, 500, msg);
            };
            host_mod.applyToAgent(s.agent, .{
                .model = h.model,
                .settings = s.agent.settings,
                .auth_missing = h.auth_missing,
                .goal = s.agent.goal,
            });
            return respondJson(request, a, 200, json.object(a, .{
                .ok = true,
                .model = s.agent.model.ref(a) catch ref,
                .provider = s.agent.model.provider,
                .auth_missing = config.authMissing(s.agent.model),
            }) catch return);
        }
        if (std.mem.eql(u8, action, "thinking")) {
            if (req.method != .POST) return respondErr(request, a, 405, "POST required");
            const v = json.parse(a, req.body) catch return respondErr(request, a, 400, "invalid JSON");
            const eff = blk: {
                const e = json.str(v, "effort");
                break :blk if (e.len > 0) e else json.str(v, "thinking");
            };
            if (eff.len == 0) return respondErr(request, a, 400, "effort is required");
            s.sess.updateAndSave(.{ .effort = eff }) catch |e| {
                const msg = a.print("cannot persist thinking: {s}", .{@errorName(e)}) catch "cannot persist thinking";
                return respondErr(request, a, 500, msg);
            };
            s.agent.settings.effort = s.sess.settings.effort;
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
            const model_ref = a.print("{s}/{s}", .{ s.agent.model.provider, s.agent.model.id }) catch "";
            const live = createLiveSession(srv, .{
                .cwd = s.cwd,
                .session_id = forked_id,
                .model = model_ref,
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
        .model_explicit = o.model.len > 0 or o.provider.len > 0,
        .effort = if (o.thinking.len > 0) o.thinking else "high",
        .effort_explicit = o.thinking.len > 0,
        .api_key = o.api_key,
        .base_url = o.base_url,
        .wire = o.wire,
        .mode = mode_str,
        .mode_explicit = o.yolo or o.permission.len > 0,
        .goal = o.goal,
        .goal_explicit = o.goal.len > 0,
        .sandbox = sandbox_mod.defaultForMode(mode_str, o.sandbox),
        .sandbox_net = o.sandbox_net,
        .no_mcp = o.no_mcp,
        .no_skills = o.no_skills,
        .no_session = false,
        .no_context_files = o.no_context_files,
        .max_turns = o.max_turns,
        .subagents = o.subagents,
        .web_tools = o.web_tools or (!o.no_web_tools and sandbox_mod.networkEnabled(
            sandbox_mod.parseMode(sandbox_mod.defaultForMode(mode_str, o.sandbox)),
            sandbox_mod.parseNet(if (o.sandbox_net.len > 0) o.sandbox_net else util.trimSpace(util.getenv(env, "JIG_SANDBOX_NET"))),
        )),
        .browser_tools = o.browser_tools,
        .codemode = o.codemode,
        .hook_allow_project = o.allow_project_hooks,
    };
    const resolved = config.resolveModel(a, env, &auth, cfg_file, settings) catch return 1;
    const child_env = a.create(std.process.Environ.Map) catch return 1;
    child_env.* = childEnvBuild(a, env, cfg_file, agent_dir, cwd) catch return 1;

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
        .started_ms = nowMs(io),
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
    _ = std.Io.File.stdout().writeStreamingAll(io, "API: GET /api/health · /api/metrics · /api/models · /api/sessions · POST /api/sessions/:id/prompt · GET /api/sessions/:id/events (SSE)\n") catch {};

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

test "event log replays, bounds retained memory, and is thread-safe" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var log = EventLog.init(gpa, io);
    defer log.deinit();
    log.max_events = 4;

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    for (0..6) |i| {
        const msg = try a.print("{d}", .{i});
        const seq = log.publish(a, try events.text(a, msg));
        try std.testing.expectEqual(@as(u64, @intCast(i + 1)), seq);
    }
    try std.testing.expectEqual(@as(usize, 4), log.events.items.len);
    try std.testing.expectEqual(@as(u64, 6), log.lastSeq());

    // Retained ring memory is bounded by max_events * frame size.
    var retained: usize = 0;
    for (log.events.items) |e| retained += e.payload.len;
    try std.testing.expect(retained <= 4 * 256);
    try std.testing.expect(log.events.capacity <= 8);

    const batch = try log.readAfter(gpa, 3);
    defer gpa.free(batch.data);
    try std.testing.expectEqual(@as(u64, 6), batch.last_seq);
    try std.testing.expect(std.mem.find(u8, batch.data, "id: 5\n") != null);
    try std.testing.expect(std.mem.find(u8, batch.data, "id: 4\n") != null);
    try std.testing.expect(std.mem.find(u8, batch.data, "id: 3\n") == null);

    // A client behind the replay window gets a resync frame.
    const stale = try log.readAfter(gpa, 1);
    defer gpa.free(stale.data);
    try std.testing.expect(std.mem.find(u8, stale.data, "event: resync") != null);
    try std.testing.expectEqual(@as(u64, 6), stale.last_seq);

    const Shared = struct {
        log: *EventLog,
        io: Io,
        published: *std.atomic.Value(u64),
        fn publisher(self: @This(), base: u32) void {
            for (0..80) |j| {
                var tmp: std.heap.ArenaAllocator = .init(std.testing.allocator);
                defer tmp.deinit();
                const ta = tmp.allocator();
                const msg = ta.print("p{d}-{d}", .{ base, j }) catch continue;
                _ = self.log.publish(ta, events.text(ta, msg) catch continue);
                _ = self.published.fetchAdd(1, .monotonic);
            }
        }
        fn reader(self: @This()) void {
            var last: u64 = 0;
            for (0..80) |_| {
                const b = self.log.readAfter(std.testing.allocator, last) catch continue;
                defer std.testing.allocator.free(b.data);
                if (b.last_seq > last) last = b.last_seq;
            }
        }
    };
    var published: std.atomic.Value(u64) = .init(0);
    const shared: Shared = .{ .log = &log, .io = io, .published = &published };
    const threads = [_]std.Thread{
        try std.Thread.spawn(.{}, Shared.publisher, .{ shared, 0 }),
        try std.Thread.spawn(.{}, Shared.publisher, .{ shared, 1 }),
        try std.Thread.spawn(.{}, Shared.reader, .{shared}),
        try std.Thread.spawn(.{}, Shared.reader, .{shared}),
    };
    for (threads) |t| t.join();
    try std.testing.expectEqual(@as(u64, 160), published.load(.monotonic));
    try std.testing.expect(log.events.items.len <= log.max_events);
    try std.testing.expectEqual(@as(u64, 166), log.lastSeq());
}
