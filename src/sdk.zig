//! High-level in-process Zig SDK over jig's agent runtime and durable sessions.
//! Embedders configure `ClientOptions`, call `Client.init`, and drive turns,
//! multimodal prompts, compaction, cancellation, and safe rewind directly in
//! process without spawning a CLI subprocess.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const util = @import("support/util.zig");
const Cancel = @import("support/cancel.zig").Cancel;
const config = @import("provider/config.zig");
const provider_mod = @import("provider/provider.zig");
const policy_mod = @import("coding/policy.zig");
const tools = @import("coding/tools.zig");
const agent_mod = @import("agent/agent.zig");
const host_mod = @import("agent/host.zig");
const session_mod = @import("agent/session.zig");

pub const TurnResult = agent_mod.TurnResult;
pub const Observer = agent_mod.Observer;
pub const ImageAttachment = provider_mod.ImageAttachment;
pub const RewindResult = session_mod.RewindResult;
pub const Mode = policy_mod.Mode;

pub const ClientOptions = struct {
    cwd: []const u8 = ".",
    agent_dir: []const u8 = "",
    provider: []const u8 = "",
    model: []const u8 = "",
    /// Explicit override flags; non-default model/mode/effort/values are also
    /// treated as explicit when they differ from defaults.
    model_explicit: bool = false,
    base_url: []const u8 = "",
    api_key: []const u8 = "",
    mode: []const u8 = "auto",
    mode_explicit: bool = false,
    effort: []const u8 = "high",
    effort_explicit: bool = false,
    sandbox: []const u8 = "off",
    sandbox_net: []const u8 = "",
    goal: []const u8 = "",
    goal_explicit: bool = false,
    max_turns: u32 = 80,
    max_cost: f64 = 0,
    timeout_ms: u32 = 0,
    connect_timeout_ms: u32 = 30_000,
    idle_timeout_ms: u32 = 90_000,
    /// Explicit token threshold for context compaction (0 = automatic 75% of model context_window).
    compact_at_tokens: u32 = 0,
    persist_session: bool = false,
    resume_session_id: []const u8 = "",
    no_mcp: bool = true,
    no_skills: bool = true,
    no_context_files: bool = false,
    allow_project_hooks: bool = false,
    subagents: bool = false,
    web_tools: bool = false,
    browser_tools: bool = false,
    codemode: bool = false,
    observer: Observer = .{},
};

pub const Client = struct {
    gpa: Allocator,
    io: Io,
    arena: std.heap.ArenaAllocator,
    child_env: std.process.Environ.Map,
    cancel_tok: Cancel = .{},
    agent: *agent_mod.Agent,
    session: ?*session_mod.Session = null,

    pub fn init(gpa: Allocator, io: Io, env: *const std.process.Environ.Map, opts: ClientOptions) !*Client {
        const self = try gpa.create(Client);
        errdefer gpa.destroy(self);

        var arena: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();

        const cwd = try util.canonicalPath(a, io, env, ".", opts.cwd);
        const agent_dir = try config.resolveAgentDir(a, io, env, opts.agent_dir);
        const cfg_file = config.loadConfigFile(a, io, agent_dir);
        var auth = config.loadAuth(a, io, env, agent_dir);
        defer auth.deinit();

        const settings: config.Settings = .{
            .agent_dir = agent_dir,
            .cwd = cwd,
            .model_ref = opts.model,
            .provider = opts.provider,
            .model_explicit = opts.model_explicit or opts.model.len > 0 or opts.provider.len > 0,
            .effort = opts.effort,
            .effort_explicit = opts.effort_explicit or (opts.effort.len > 0 and !std.mem.eql(u8, opts.effort, "high")),
            .api_key = opts.api_key,
            .base_url = opts.base_url,
            .mode = opts.mode,
            .mode_explicit = opts.mode_explicit or (opts.mode.len > 0 and !std.mem.eql(u8, opts.mode, "auto")),
            .goal = opts.goal,
            .goal_explicit = opts.goal_explicit or opts.goal.len > 0,
            .sandbox = opts.sandbox,
            .sandbox_net = opts.sandbox_net,
            .no_mcp = opts.no_mcp,
            .no_skills = opts.no_skills,
            .no_session = !opts.persist_session,
            .no_context_files = opts.no_context_files,
            .max_turns = opts.max_turns,
            .max_cost = opts.max_cost,
            .timeout_ms = opts.timeout_ms,
            .connect_timeout_ms = opts.connect_timeout_ms,
            .idle_timeout_ms = opts.idle_timeout_ms,
            .compact_at_tokens = opts.compact_at_tokens,
            .hook_allow_project = opts.allow_project_hooks,
            .subagents = opts.subagents,
            .web_tools = opts.web_tools,
            .browser_tools = opts.browser_tools,
            .codemode = opts.codemode,
        };

        var existing_session: ?*session_mod.Session = null;
        if (opts.persist_session and opts.resume_session_id.len > 0) {
            existing_session = try session_mod.Session.load(gpa, io, agent_dir, opts.resume_session_id);
        }
        errdefer if (existing_session) |s| s.deinit();
        const hydrated = try host_mod.hydrate(a, env, &auth, cfg_file, settings, existing_session);

        var child_env = try env.clone(a);
        try child_env.put("AI_AGENT", "jig");
        try child_env.put("JIG_WORKSPACE", cwd);
        try child_env.put("JIG_AGENT_DIR", agent_dir);
        config.stripProviderEnv(&child_env, cfg_file);

        self.* = .{
            .gpa = gpa,
            .io = io,
            .arena = arena,
            .child_env = child_env,
            .agent = undefined,
            .session = null,
        };

        const ag = try agent_mod.Agent.init(.{
            .gpa = gpa,
            .io = io,
            .env = env,
            .child_env = &self.child_env,
            .cwd = cwd,
            .agent_dir = agent_dir,
            .settings = hydrated.settings,
            .model = hydrated.model,
        }, &self.cancel_tok);
        errdefer ag.deinit();
        host_mod.applyToAgent(ag, hydrated);

        ag.observer = opts.observer;
        self.agent = ag;

        if (opts.persist_session) {
            const sess: *session_mod.Session = existing_session orelse try session_mod.Session.initWith(.{
                .gpa = gpa,
                .io = io,
                .agent_dir = agent_dir,
                .cwd = cwd,
                .provider = ag.model.provider,
                .model = ag.model.id,
                .settings = host_mod.sessionSettings(hydrated),
                .title = "sdk session",
                .preview = "",
            });
            existing_session = null; // ownership moves to self.session
            self.session = sess;
            if (sess.messages.items.len > 0) ag.importMessages(sess.messages.items);
            for (sess.changes.items) |c| ag.recordTrackedChange(c.id, c.msg_id, c.path);
            ag.on_change_ctx = self;
            ag.on_change = Client.onChange;
        }
        // Finalize arena state after all allocations through `a` completed.
        self.arena = arena;
        return self;
    }

    pub fn deinit(self: *Client) void {
        if (self.session) |s| s.deinit();
        self.agent.deinit();
        self.arena.deinit();
        const gpa = self.gpa;
        gpa.destroy(self);
    }

    fn onChange(ctx: ?*anyopaque, ch: tools.Change) void {
        const self: *Client = @ptrCast(@alignCast(ctx.?));
        if (self.session) |s| {
            s.addChangeWithId(ch, self.agent.messageCount(), self.agent.lastMessageId(), self.agent.lastChangeId());
        }
    }

    pub fn prompt(self: *Client, text: []const u8) TurnResult {
        return self.promptWithImages(text, &.{});
    }

    pub fn promptWithImages(self: *Client, text: []const u8, images: []const ImageAttachment) TurnResult {
        self.cancel_tok.reset();
        if (self.session) |s| s.notePrompt(text);
        const res = self.agent.runTurnWithImages(text, images);
        if (self.session) |s| {
            s.syncMessages(self.agent.messages.items);
            s.save() catch {};
        }
        return res;
    }

    pub fn cancelTurn(self: *Client) void {
        self.cancel_tok.cancel();
    }

    pub fn setMode(self: *Client, m: Mode) void {
        if (self.session) |s| {
            s.updateAndSave(.{ .mode = @tagName(m) }) catch return;
        }
        self.agent.mode = m;
        self.agent.settings.mode = @tagName(m);
    }

    pub fn compact(self: *Client) bool {
        const did = self.agent.compact();
        if (did) {
            if (self.session) |s| {
                s.syncMessages(self.agent.messages.items);
                s.save() catch {};
            }
        }
        return did;
    }

    pub fn rewind(self: *Client, out_a: Allocator, keep_len: usize) RewindResult {
        const s = self.session orelse return .{ .ok = false };
        s.syncMessages(self.agent.messages.items);
        const res = s.rewind(out_a, keep_len);
        if (res.ok) {
            self.agent.resetConversation();
            self.agent.importMessages(s.messages.items);
            for (s.changes.items) |c| self.agent.recordTrackedChange(c.id, c.msg_id, c.path);
        }
        return res;
    }

    pub fn messageCount(self: *const Client) usize {
        return self.agent.messageCount();
    }

    pub fn sessionId(self: *const Client) []const u8 {
        if (self.session) |s| return s.id;
        return self.agent.session_id;
    }

    pub fn supportsVision(self: *const Client) bool {
        return self.agent.model.vision;
    }

    pub fn modelRef(self: *const Client, a: Allocator) Allocator.Error![]u8 {
        return self.agent.model.ref(a);
    }
};

test "sdk client lifecycle, mode, capabilities, and rewind" {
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
    const client = try Client.init(gpa, io, &env, .{
        .cwd = cwd,
        .agent_dir = agent_dir,
        .provider = "anthropic",
        .model = "claude-sonnet-5-5",
        .api_key = "test-key",
        .base_url = "http://127.0.0.1:1",
        .persist_session = true,
    });
    defer client.deinit();

    try std.testing.expect(client.supportsVision());
    try std.testing.expectEqualStrings("anthropic/claude-sonnet-5-5", try client.modelRef(a));
    client.setMode(.yolo);
    try std.testing.expectEqual(Mode.yolo, client.agent.mode);
    try std.testing.expect(client.sessionId().len > 0);

    // Rewind empty session cleanly.
    const rw = client.rewind(a, 0);
    try std.testing.expect(rw.ok);
    try std.testing.expectEqual(@as(usize, 0), rw.removed_messages);
}
