//! Transport-agnostic session host.
//!
//! Owns the kernel objects and concurrency state every long-lived frontend
//! needs: the Agent, an optional durable Session, the turn worker thread,
//! cooperative cancellation, and a one-deep follow-up queue. `server.zig`,
//! `rpc.zig`, and `acp.zig` only translate protocol requests and stream
//! events; TUI keeps its UI-owned queue because its worker also drives
//! terminal state.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const config = @import("../provider/config.zig");
const provider = @import("../provider/provider.zig");
const policy_mod = @import("../coding/policy.zig");
const agent_mod = @import("agent.zig");
const session_mod = @import("session.zig");
const Cancel = @import("../support/cancel.zig").Cancel;
const util = @import("../support/util.zig");

/// Result of the shared resume/hydrate path used by every frontend.
pub const Hydrated = struct {
    model: config.Model,
    settings: config.Settings,
    auth_missing: bool,
    goal: []const u8,
};

/// Restores session-level settings (provider/model/effort/mode/goal) unless an
/// explicit CLI/request override was supplied, then resolves the model with
/// fresh credentials from auth.json/env. Missing credentials never fail here:
/// `auth_missing` is reported so history can still be opened read-only.
/// Precedence: explicit flags > session settings > config/env defaults.
pub fn hydrate(
    a: Allocator,
    env: *const std.process.Environ.Map,
    auth: *const config.Auth,
    cfg: config.ConfigFile,
    base: config.Settings,
    sess: ?*const session_mod.Session,
) Allocator.Error!Hydrated {
    var s = base;
    if (sess) |sp| {
        if (!s.model_explicit) {
            if (sp.model.len > 0) {
                s.model_ref = sp.model;
                s.provider = sp.provider;
            } else if (sp.provider.len > 0) {
                s.model_ref = "";
                s.provider = sp.provider;
            }
        }
        if (!s.effort_explicit) {
            if (sp.settings.effort.len > 0) {
                s.effort = sp.settings.effort;
            } else if (cfg.effort.len > 0) {
                s.effort = cfg.effort;
            }
        }
        if (!s.mode_explicit and sp.settings.mode.len > 0 and policy_mod.parseMode(sp.settings.mode) != null) {
            s.mode = sp.settings.mode;
        }
        if (!s.goal_explicit and sp.settings.goal.len > 0) {
            s.goal = sp.settings.goal;
        }
    } else if (!s.effort_explicit and cfg.effort.len > 0) {
        s.effort = cfg.effort;
    }
    const resolved = try config.resolveModel(a, env, auth, cfg, s);
    return .{
        .model = resolved.model,
        .settings = s,
        .auth_missing = resolved.auth_missing,
        .goal = s.goal,
    };
}

/// Applies hydrated values to an existing Agent, copying strings into the
/// agent's own arena so temporary auth/config arenas may be released.
pub fn applyToAgent(agent: *agent_mod.Agent, h: Hydrated) void {
    const aa = agent.arena.allocator();
    var model = h.model;
    model.provider = aa.dupe(u8, h.model.provider) catch h.model.provider;
    model.id = aa.dupe(u8, h.model.id) catch h.model.id;
    model.base_url = aa.dupe(u8, h.model.base_url) catch h.model.base_url;
    model.api_key = aa.dupe(u8, h.model.api_key) catch h.model.api_key;
    agent.model = model;
    agent.settings.effort = aa.dupe(u8, h.settings.effort) catch agent.settings.effort;
    agent.settings.mode = aa.dupe(u8, h.settings.mode) catch agent.settings.mode;
    agent.settings.goal = aa.dupe(u8, h.goal) catch agent.settings.goal;
    agent.goal = agent.settings.goal;
    if (policy_mod.parseMode(h.settings.mode)) |m| agent.mode = m;
    agent.system_prompt = agent.buildSystemPrompt() catch agent.system_prompt;
}

pub fn sessionSettings(h: Hydrated) session_mod.Settings {
    return .{
        .effort = h.settings.effort,
        .mode = h.settings.mode,
        .goal = h.goal,
    };
}

const OwnedImage = struct {
    media_type: []u8,
    data: []u8,
};

/// A prompt submitted to the host. Text, images, and tag are copied by the
/// host before `submit` returns; the caller keeps ownership of its slices.
pub const TurnRequest = struct {
    text: []const u8,
    images: []const provider.ImageAttachment = &.{},
    /// Opaque frontend correlation string (usually the serialized JSON id).
    /// It is passed back verbatim to `on_done`.
    tag: []const u8 = "",
};

/// Called on the worker thread after a turn completes and its session snapshot
/// is synced/saved. `result` and `tag` are only valid during the callback.
/// The host has already updated `running`/queued state for the next turn.
pub const TurnDoneFn = *const fn (
    ctx: ?*anyopaque,
    host: *SessionHost,
    result: *const agent_mod.TurnResult,
    tag: []const u8,
) void;

pub const SubmitOutcome = enum { started, queued, busy, failed };

pub const Options = struct {
    gpa: Allocator,
    io: Io,
    env: *const std.process.Environ.Map,
    child_env: *const std.process.Environ.Map,
    cwd: []const u8,
    agent_dir: []const u8,
    settings: config.Settings,
    model: config.Model,
    /// Optional durable session. Ownership transfers to the host only when
    /// `init` succeeds; on error the caller still owns `session`.
    session: ?*session_mod.Session = null,
    on_done: ?TurnDoneFn = null,
    on_done_ctx: ?*anyopaque = null,
    /// Allow one queued follow-up turn while a turn is running (stdio RPC).
    allow_queue: bool = false,
};

const TurnJob = struct {
    host: *SessionHost,
    text: []u8,
    tag: []u8,
    images: []OwnedImage,
};

pub const SessionHost = struct {
    gpa: Allocator,
    io: Io,
    agent: *agent_mod.Agent,
    /// Owned by the host; frontends may read or replace through `replaceSession`.
    session: ?*session_mod.Session = null,
    cancel: Cancel = .{},
    mutex: Io.Mutex = .init,
    running: bool = false,
    worker: ?std.Thread = null,
    queued: ?*TurnJob = null,
    closed: bool = false,
    on_done: ?TurnDoneFn = null,
    on_done_ctx: ?*anyopaque = null,
    allow_queue: bool = false,

    pub fn init(opts: Options) !*SessionHost {
        const self = try opts.gpa.create(SessionHost);
        errdefer opts.gpa.destroy(self);
        self.* = .{
            .gpa = opts.gpa,
            .io = opts.io,
            .agent = undefined,
            .session = opts.session,
            .on_done = opts.on_done,
            .on_done_ctx = opts.on_done_ctx,
            .allow_queue = opts.allow_queue,
        };
        self.agent = try agent_mod.Agent.init(.{
            .gpa = opts.gpa,
            .io = opts.io,
            .env = opts.env,
            .child_env = opts.child_env,
            .cwd = opts.cwd,
            .agent_dir = opts.agent_dir,
            .settings = opts.settings,
            .model = opts.model,
        }, &self.cancel);
        return self;
    }

    pub fn deinit(self: *SessionHost) void {
        self.mutex.lockUncancelable(self.io);
        self.closed = true;
        const pending = self.queued;
        self.queued = null;
        self.mutex.unlock(self.io);
        if (pending) |q| freeJob(self.gpa, q);
        self.stopTurn();
        self.joinWorker();
        self.agent.deinit();
        if (self.session) |s| s.deinit();
        const gpa = self.gpa;
        gpa.destroy(self);
    }

    /// Stops accepting/queueing turns, drops a queued follow-up, cancels the
    /// active turn, and joins the worker without destroying the host.
    pub fn shutdown(self: *SessionHost) void {
        self.mutex.lockUncancelable(self.io);
        self.closed = true;
        const pending = self.queued;
        self.queued = null;
        self.mutex.unlock(self.io);
        if (pending) |q| freeJob(self.gpa, q);
        self.stopTurn();
        self.joinWorker();
    }

    pub fn replaceSession(self: *SessionHost, new_session: ?*session_mod.Session) void {
        std.debug.assert(!self.isBusy());
        if (self.session) |old| old.deinit();
        self.session = new_session;
    }

    pub fn submit(self: *SessionHost, req: TurnRequest) SubmitOutcome {
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (self.closed) return .failed;
            if (self.running) return self.tryQueueLocked(req);
            if (self.queued != null) return .busy;
        }
        // Idle: make sure the previous worker (which may still be finishing its
        // completion callback) is joined before spawning another.
        self.joinWorker();
        const job = self.makeJob(req) catch return .failed;
        self.mutex.lockUncancelable(self.io);
        if (self.closed) {
            self.mutex.unlock(self.io);
            freeJob(self.gpa, job);
            return .failed;
        }
        if (self.running) {
            if (self.allow_queue and self.queued == null) {
                self.queued = job;
                self.mutex.unlock(self.io);
                return .queued;
            }
            self.mutex.unlock(self.io);
            freeJob(self.gpa, job);
            return .busy;
        }
        self.running = true;
        self.cancel.reset();
        const t = std.Thread.spawn(.{}, workerMain, .{job}) catch {
            self.running = false;
            self.mutex.unlock(self.io);
            freeJob(self.gpa, job);
            return .failed;
        };
        self.worker = t;
        self.mutex.unlock(self.io);
        return .started;
    }

    fn tryQueueLocked(self: *SessionHost, req: TurnRequest) SubmitOutcome {
        if (!self.allow_queue or self.queued != null) return .busy;
        const job = self.makeJob(req) catch return .failed;
        self.queued = job;
        return .queued;
    }

    fn makeJob(self: *SessionHost, req: TurnRequest) !*TurnJob {
        const job = try self.gpa.create(TurnJob);
        errdefer self.gpa.destroy(job);
        const text = try self.gpa.dupe(u8, req.text);
        errdefer self.gpa.free(text);
        const tag = try self.gpa.dupe(u8, req.tag);
        errdefer self.gpa.free(tag);
        var images: []OwnedImage = &.{};
        if (req.images.len > 0) {
            images = try self.gpa.alloc(OwnedImage, req.images.len);
            var built: usize = 0;
            errdefer {
                for (images[0..built]) |im| {
                    self.gpa.free(im.media_type);
                    self.gpa.free(im.data);
                }
                self.gpa.free(images);
            }
            for (req.images) |im| {
                const mt = try self.gpa.dupe(u8, im.media_type);
                errdefer self.gpa.free(mt);
                const dt = try self.gpa.dupe(u8, im.data);
                images[built] = .{ .media_type = mt, .data = dt };
                built += 1;
            }
        }
        job.* = .{ .host = self, .text = text, .tag = tag, .images = images };
        return job;
    }

    fn freeJob(gpa: Allocator, job: *TurnJob) void {
        for (job.images) |im| {
            gpa.free(im.media_type);
            gpa.free(im.data);
        }
        if (job.images.len > 0) gpa.free(job.images);
        gpa.free(job.text);
        gpa.free(job.tag);
        gpa.destroy(job);
    }

    fn workerMain(first: *TurnJob) void {
        const host = first.host;
        var job = first;
        while (true) {
            var img_buf: [provider.max_images_per_prompt]provider.ImageAttachment = undefined;
            const img_n = @min(job.images.len, img_buf.len);
            for (0..img_n) |i| {
                img_buf[i] = .{ .media_type = job.images[i].media_type, .data = job.images[i].data };
            }
            const result = host.agent.runTurnWithImages(job.text, img_buf[0..img_n]);
            if (host.session) |s| {
                s.syncMessages(host.agent.messages.items);
                s.save() catch {};
            }

            host.mutex.lockUncancelable(host.io);
            var next: ?*TurnJob = null;
            var drop: ?*TurnJob = null;
            if (!host.closed) {
                if (host.queued) |q| {
                    next = q;
                    host.queued = null;
                    host.cancel.reset();
                } else {
                    host.running = false;
                }
            } else {
                if (host.queued) |q| {
                    drop = q;
                    host.queued = null;
                }
                host.running = false;
            }
            host.mutex.unlock(host.io);
            if (drop) |q| freeJob(host.gpa, q);

            if (host.on_done) |f| f(host.on_done_ctx, host, &result, job.tag);
            freeJob(host.gpa, job);
            if (next) |n| {
                job = n;
                continue;
            }
            break;
        }
    }

    pub fn isRunning(self: *SessionHost) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.running;
    }

    pub fn isBusy(self: *SessionHost) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.running or self.queued != null;
    }

    pub fn hasQueued(self: *SessionHost) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.queued != null;
    }

    /// Cancels an active turn.
    pub fn stopTurn(self: *SessionHost) void {
        self.cancel.cancel();
    }

    pub fn joinWorker(self: *SessionHost) void {
        self.mutex.lockUncancelable(self.io);
        const old = self.worker;
        self.worker = null;
        self.mutex.unlock(self.io);
        if (old) |t| t.join();
    }

    pub fn cancelRequested(self: *SessionHost) bool {
        return self.cancel.requested();
    }
};

test "host submits, queues one follow-up, and reports completion order" {
    const gpa = std.testing.allocator;
    var threaded: Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const cwd = try tmp.dir.realPathFileAlloc(io, ".", a);
    const agent_dir = try util.join(a, &.{ cwd, "agent" });
    var env = std.process.Environ.Map.init(a);
    var child = try env.clone(a);

    const Obs = struct {
        done: std.atomic.Value(usize) = .init(0),
        entered_first: std.atomic.Value(bool) = .init(false),
        release_first: std.atomic.Value(bool) = .init(false),
        tags: [4][32]u8 = undefined,
        tag_lens: [4]usize = undefined,
        stop_reasons: [4][32]u8 = undefined,
        reason_lens: [4]usize = undefined,
        fn onDone(ctx: ?*anyopaque, _: *SessionHost, result: *const agent_mod.TurnResult, tag: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            const idx = self.done.load(.monotonic);
            if (idx < 4) {
                const tl = @min(tag.len, 32);
                @memcpy(self.tags[idx][0..tl], tag[0..tl]);
                self.tag_lens[idx] = tl;
                const sl = @min(result.stop_reason.len, 32);
                @memcpy(self.stop_reasons[idx][0..sl], result.stop_reason[0..sl]);
                self.reason_lens[idx] = sl;
            }
            _ = self.done.fetchAdd(1, .release);
        }
        fn onAgentEnd(ctx: ?*anyopaque, _: *const agent_mod.TurnResult) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (self.entered_first.swap(true, .acq_rel) == false) {
                while (!self.release_first.load(.acquire)) std.atomic.spinLoopHint();
            }
        }
    };
    var observed: Obs = .{};
    const model: config.Model = .{
        .provider = "deepseek",
        .id = "noop-model",
        .base_url = "http://127.0.0.1:1",
    };
    const host = try SessionHost.init(.{
        .gpa = gpa,
        .io = io,
        .env = &env,
        .child_env = &child,
        .cwd = cwd,
        .agent_dir = agent_dir,
        .settings = .{
            .agent_dir = agent_dir,
            .cwd = cwd,
            .max_turns = 0,
            .no_mcp = true,
            .no_skills = true,
            .no_session = true,
        },
        .model = model,
        .on_done = Obs.onDone,
        .on_done_ctx = &observed,
        .allow_queue = true,
    });
    defer host.deinit();
    host.agent.observer = .{ .ctx = &observed, .on_agent_end = Obs.onAgentEnd };

    try std.testing.expectEqual(SubmitOutcome.started, host.submit(.{ .text = "one", .tag = "tag-1" }));
    // Wait until the first turn is parked inside the agent-end observer,
    // while host.running is still true.
    var spins: usize = 0;
    while (!observed.entered_first.load(.acquire) and spins < 1000) : (spins += 1) {
        Io.sleep(io, Io.Duration.fromMilliseconds(1), .awake) catch {};
    }
    try std.testing.expect(observed.entered_first.load(.acquire));
    try std.testing.expectEqual(SubmitOutcome.queued, host.submit(.{ .text = "two", .tag = "tag-2" }));
    try std.testing.expectEqual(SubmitOutcome.busy, host.submit(.{ .text = "three", .tag = "tag-3" }));
    try std.testing.expect(host.isBusy());

    observed.release_first.store(true, .release);
    spins = 0;
    while (observed.done.load(.acquire) < 2 and spins < 1000) : (spins += 1) {
        Io.sleep(io, Io.Duration.fromMilliseconds(1), .awake) catch {};
    }
    try std.testing.expectEqual(@as(usize, 2), observed.done.load(.acquire));
    try std.testing.expectEqualStrings("tag-1", observed.tags[0][0..observed.tag_lens[0]]);
    try std.testing.expectEqualStrings("max_turns", observed.stop_reasons[0][0..observed.reason_lens[0]]);
    try std.testing.expectEqualStrings("tag-2", observed.tags[1][0..observed.tag_lens[1]]);
    try std.testing.expectEqualStrings("max_turns", observed.stop_reasons[1][0..observed.reason_lens[1]]);
    host.joinWorker();
    try std.testing.expect(!host.isBusy());
    try std.testing.expect(!host.cancelRequested());
    host.stopTurn();
    try std.testing.expect(host.cancelRequested());
}

test "hydrate precedence: explicit flags > session settings > config defaults" {
    const gpa = std.testing.allocator;
    var threaded: Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const cwd = try tmp.dir.realPathFileAlloc(io, ".", a);
    const agent_dir = try util.join(a, &.{ cwd, "agent" });
    var env = std.process.Environ.Map.init(a);
    var auth: config.Auth = .init(gpa);
    defer auth.deinit();
    const aa = auth.arena.allocator();
    try auth.entries.put(aa, "deepseek", .{ .api_key = "sk-ds" });
    try auth.entries.put(aa, "anthropic", .{ .api_key = "sk-ant" });

    const cfg: config.ConfigFile = .{
        .provider = "deepseek",
        .model = "deepseek/deepseek-flash",
        .effort = "low",
    };
    const base: config.Settings = .{
        .agent_dir = agent_dir,
        .cwd = cwd,
        .no_mcp = true,
        .no_skills = true,
    };

    // Session A / B carry different provider/model/effort/mode/goal.
    const sa = try session_mod.Session.initWith(.{
        .gpa = gpa,
        .io = io,
        .agent_dir = agent_dir,
        .cwd = cwd,
        .provider = "deepseek",
        .model = "deepseek-chat",
        .settings = .{ .effort = "medium", .mode = "yolo", .goal = "ship it" },
    });
    defer sa.deinit();
    const ha = try hydrate(a, &env, &auth, cfg, base, sa);
    try std.testing.expectEqualStrings("deepseek", ha.model.provider);
    try std.testing.expectEqualStrings("deepseek-chat", ha.model.id);
    try std.testing.expectEqualStrings("medium", ha.settings.effort);
    try std.testing.expectEqualStrings("yolo", ha.settings.mode);
    try std.testing.expectEqualStrings("ship it", ha.goal);
    try std.testing.expect(!ha.auth_missing);

    const sb = try session_mod.Session.initWith(.{
        .gpa = gpa,
        .io = io,
        .agent_dir = agent_dir,
        .cwd = cwd,
        .provider = "anthropic",
        .model = "claude-sonnet-5-5",
        .settings = .{ .effort = "high", .mode = "auto" },
    });
    defer sb.deinit();
    const hb = try hydrate(a, &env, &auth, cfg, base, sb);
    try std.testing.expectEqualStrings("anthropic", hb.model.provider);
    try std.testing.expectEqualStrings("claude-sonnet-5-5", hb.model.id);
    try std.testing.expectEqualStrings("high", hb.settings.effort);
    try std.testing.expectEqualStrings("auto", hb.settings.mode);
    try std.testing.expectEqualStrings("", hb.goal);
    try std.testing.expectEqualStrings("medium", ha.settings.effort);
    try std.testing.expectEqualStrings("yolo", ha.settings.mode);

    // Explicit flags override session settings.
    var explicit = base;
    explicit.model_ref = "deepseek/deepseek-flash";
    explicit.model_explicit = true;
    explicit.effort = "high";
    explicit.effort_explicit = true;
    explicit.mode = "auto";
    explicit.mode_explicit = true;
    explicit.goal = "explicit goal";
    explicit.goal_explicit = true;
    const he = try hydrate(a, &env, &auth, cfg, explicit, sa);
    try std.testing.expectEqualStrings("deepseek", he.model.provider);
    try std.testing.expectEqualStrings("deepseek-flash", he.model.id);
    try std.testing.expectEqualStrings("high", he.settings.effort);
    try std.testing.expectEqualStrings("auto", he.settings.mode);
    try std.testing.expectEqualStrings("explicit goal", he.goal);

    // Legacy session without settings falls back to config/env defaults.
    const legacy = try session_mod.Session.initWith(.{
        .gpa = gpa,
        .io = io,
        .agent_dir = agent_dir,
        .cwd = cwd,
        .model = "deepseek-flash",
    });
    defer legacy.deinit();
    const hl = try hydrate(a, &env, &auth, cfg, base, legacy);
    try std.testing.expectEqualStrings("deepseek", hl.model.provider);
    try std.testing.expectEqualStrings("deepseek-flash", hl.model.id);
    try std.testing.expectEqualStrings("low", hl.settings.effort);
    try std.testing.expectEqualStrings("auto", hl.settings.mode);
    try std.testing.expectEqualStrings("", hl.goal);

    // Missing credentials still resolve a model and report auth_missing.
    var no_auth: config.Auth = .init(gpa);
    defer no_auth.deinit();
    const remote_cfg: config.ConfigFile = .{ .provider = "deepseek", .model = "deepseek/deepseek-chat" };
    const hm = try hydrate(a, &env, &no_auth, remote_cfg, base, null);
    try std.testing.expectEqualStrings("deepseek-chat", hm.model.id);
    try std.testing.expect(hm.auth_missing);
}
