//! Bidirectional JSONL RPC over stdio. Requests are JSON lines with `id` and
//! `method`; events stream as `{"type":"event","event":{...}}` lines while a
//! turn runs; `cancel`, `permission`, `steer` (queued follow-up), `status`,
//! and `shutdown` are accepted concurrently.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const json = @import("json.zig");
const util = @import("util.zig");
const config = @import("config.zig");
const agent_mod = @import("agent.zig");
const provider = @import("provider.zig");
const policy_mod = @import("policy.zig");
const session_mod = @import("session.zig");
const Cancel = @import("cancel.zig").Cancel;
const version = @import("build_options").version;

const PendingPerm = struct {
    waiting: bool = false,
    id: i64 = 0,
    decided: bool = false,
    answer: ?bool = null,
    tool: [64]u8 = undefined,
    tool_len: usize = 0,
    input: [1024]u8 = undefined,
    input_len: usize = 0,
};

const Queued = struct { id: json.Value, text: []u8 };

const Rpc = struct {
    gpa: Allocator,
    io: Io,
    arena: std.heap.ArenaAllocator,
    agent: *agent_mod.Agent,
    session: ?*session_mod.Session,
    cancel: Cancel = .{},
    mutex: Io.Mutex = .init,
    out_mutex: Io.Mutex = .init,
    running: bool = false,
    worker: ?std.Thread = null,
    current_id: json.Value = .null,
    queued: ?Queued = null,
    perm: PendingPerm = .{},
    perm_seq: i64 = 1,
    closed: bool = false,

    fn lock(self: *Rpc) void {
        self.mutex.lockUncancelable(self.io);
    }
    fn unlock(self: *Rpc) void {
        self.mutex.unlock(self.io);
    }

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
            .on_permission = onPermission,
        };
    }

    fn onText(ctx: ?*anyopaque, s: []const u8) void {
        const self: *Rpc = @ptrCast(@alignCast(ctx.?));
        var tmp: std.heap.ArenaAllocator = .init(self.gpa);
        defer tmp.deinit();
        self.emitEvent(tmp.allocator(), json.object(tmp.allocator(), .{ .type = "text", .text = s }) catch return);
    }
    fn onThinking(ctx: ?*anyopaque, s: []const u8) void {
        const self: *Rpc = @ptrCast(@alignCast(ctx.?));
        var tmp: std.heap.ArenaAllocator = .init(self.gpa);
        defer tmp.deinit();
        self.emitEvent(tmp.allocator(), json.object(tmp.allocator(), .{ .type = "thinking", .text = s }) catch return);
    }
    fn onToolStart(ctx: ?*anyopaque, id: []const u8, name: []const u8, input: json.Value) void {
        const self: *Rpc = @ptrCast(@alignCast(ctx.?));
        var tmp: std.heap.ArenaAllocator = .init(self.gpa);
        defer tmp.deinit();
        const a = tmp.allocator();
        self.emitEvent(a, json.object(a, .{ .type = "tool_start", .toolCallId = id, .toolName = name, .input = input }) catch return);
    }
    fn onToolEnd(ctx: ?*anyopaque, id: []const u8, name: []const u8, content: []const u8, is_error: bool) void {
        const self: *Rpc = @ptrCast(@alignCast(ctx.?));
        var tmp: std.heap.ArenaAllocator = .init(self.gpa);
        defer tmp.deinit();
        const a = tmp.allocator();
        const shown = if (content.len > 40_000) (util.truncateMiddle(a, content, 40_000) catch content) else content;
        self.emitEvent(a, json.object(a, .{ .type = "tool_end", .toolCallId = id, .toolName = name, .content = shown, .isError = is_error }) catch return);
    }
    fn onTurnEnd(ctx: ?*anyopaque, res: *const provider.Response) void {
        const self: *Rpc = @ptrCast(@alignCast(ctx.?));
        var tmp: std.heap.ArenaAllocator = .init(self.gpa);
        defer tmp.deinit();
        const a = tmp.allocator();
        self.emitEvent(a, json.object(a, .{ .type = "turn_end", .stopReason = res.stop_reason, .tokensIn = res.tokens_in, .tokensOut = res.tokens_out, .cacheRead = res.cache_read, .costUsd = res.cost_usd }) catch return);
    }
    fn onAgentEnd(ctx: ?*anyopaque, res: *const agent_mod.TurnResult) void {
        const self: *Rpc = @ptrCast(@alignCast(ctx.?));
        var tmp: std.heap.ArenaAllocator = .init(self.gpa);
        defer tmp.deinit();
        const a = tmp.allocator();
        self.emitEvent(a, json.object(a, .{ .type = "agent_end", .stopReason = res.stop_reason, .@"error" = if (res.err.len > 0) res.err else null, .finalText = res.final_text, .steps = res.steps, .tokensIn = res.tokens_in, .tokensOut = res.tokens_out, .costUsd = res.cost_usd }) catch return);
    }
    fn onStatus(ctx: ?*anyopaque, s: []const u8) void {
        const self: *Rpc = @ptrCast(@alignCast(ctx.?));
        var tmp: std.heap.ArenaAllocator = .init(self.gpa);
        defer tmp.deinit();
        const a = tmp.allocator();
        self.emitEvent(a, json.object(a, .{ .type = "status", .message = s }) catch return);
    }
    fn onPermission(ctx: ?*anyopaque, tool: []const u8, input: json.Value) bool {
        const self: *Rpc = @ptrCast(@alignCast(ctx.?));
        var tmp: std.heap.ArenaAllocator = .init(self.gpa);
        defer tmp.deinit();
        const a = tmp.allocator();
        const args = json.stringify(a, input) catch "";
        self.lock();
        const pid = self.perm_seq;
        self.perm_seq += 1;
        const tl = @min(tool.len, self.perm.tool.len);
        @memcpy(self.perm.tool[0..tl], tool[0..tl]);
        self.perm.tool_len = tl;
        const il = @min(args.len, self.perm.input.len);
        @memcpy(self.perm.input[0..il], args[0..il]);
        self.perm.input_len = il;
        self.perm.id = pid;
        self.perm.answer = null;
        self.perm.decided = false;
        self.perm.waiting = true;
        self.unlock();
        self.emitEvent(a, json.object(a, .{ .type = "permission", .id = pid, .tool = tool, .input = input }) catch return false);
        while (true) {
            self.lock();
            if (self.perm.decided) {
                const ans = self.perm.answer orelse false;
                self.perm.decided = false;
                self.perm.answer = null;
                self.perm.waiting = false;
                self.unlock();
                return ans;
            }
            self.unlock();
            if (self.cancel.requested()) {
                self.lock();
                self.perm.waiting = false;
                self.unlock();
                return false;
            }
            Io.sleep(self.io, Io.Duration.fromMilliseconds(25), .awake) catch {};
        }
    }
    fn joinWorker(self: *Rpc) void {
        self.lock();
        const w = self.worker;
        self.worker = null;
        self.unlock();
        if (w) |t| t.join();
    }

    fn startWorker(self: *Rpc, id: json.Value, text: []const u8) bool {
        self.lock();
        if (self.running) {
            self.unlock();
            return false;
        }
        self.running = true;
        self.current_id = id;
        self.cancel.reset();
        self.unlock();
        const job = self.gpa.create(Job) catch {
            self.lock();
            self.running = false;
            self.unlock();
            return false;
        };
        job.* = .{ .rpc = self, .text = self.gpa.dupe(u8, text) catch {
            self.gpa.destroy(job);
            self.lock();
            self.running = false;
            self.unlock();
            return false;
        } };
        const t = std.Thread.spawn(.{}, workerMain, .{job}) catch {
            self.gpa.free(job.text);
            self.gpa.destroy(job);
            self.lock();
            self.running = false;
            self.unlock();
            return false;
        };
        self.lock();
        self.worker = t;
        self.unlock();
        return true;
    }

    const Job = struct { rpc: *Rpc, text: []u8 };

    fn workerMain(job: *Job) void {
        const self = job.rpc;
        const gpa = self.gpa;
        var text = job.text;
        var id = self.current_id;
        defer gpa.destroy(job);
        while (true) {
            const result = self.agent.runTurn(text);
            gpa.free(text);
            if (self.session) |s| {
                s.syncMessages(self.agent.messages.items);
                s.save() catch {};
            }
            {
                var tmp: std.heap.ArenaAllocator = .init(gpa);
                defer tmp.deinit();
                const a = tmp.allocator();
                const id_copy = json.clone(a, id) catch json.Value.null;
                self.respond(a, id_copy, json.object(a, .{
                    .stop_reason = result.stop_reason,
                    .@"error" = if (result.err.len > 0) result.err else null,
                    .final_text = result.final_text,
                    .steps = result.steps,
                    .tokens_in = result.tokens_in,
                    .tokens_out = result.tokens_out,
                    .cost_usd = result.cost_usd,
                }) catch json.emptyObject());
            }
            // Pick up a queued follow-up, if any.
            self.lock();
            const q = self.queued;
            self.queued = null;
            if (q) |qq| {
                id = qq.id;
                self.current_id = id;
                text = qq.text;
                self.cancel.reset();
                self.unlock();
                continue;
            }
            self.running = false;
            self.unlock();
            break;
        }
    }

    fn answerPermission(self: *Rpc, id: i64, allow: bool) bool {
        self.lock();
        defer self.unlock();
        if (self.perm.waiting and (id == 0 or self.perm.id == id)) {
            self.perm.answer = allow;
            self.perm.decided = true;
            return true;
        }
        return false;
    }
};

pub fn run(ctx: anytype) u8 {
    // RPC runs the agent on a worker thread while the main thread reads stdin;
    // ctx.gpa is a single-threaded arena, so use a thread-safe allocator here.
    const gpa: Allocator = std.heap.c_allocator;
    const io = ctx.io;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var session: ?*session_mod.Session = null;
    var agent: *agent_mod.Agent = undefined;
    var rpc: Rpc = .{
        .gpa = gpa,
        .io = io,
        .arena = arena,
        .agent = undefined,
        .session = null,
    };
    // Initialize session and agent after rpc is placed so cancel pointer is stable.
    if (!ctx.settings.no_session) {
        session = session_mod.Session.init(gpa, io, ctx.agent_dir, ctx.cwd, ctx.model.id, "rpc session") catch null;
    }
    agent = agent_mod.Agent.init(.{
        .gpa = gpa,
        .io = io,
        .env = ctx.env,
        .child_env = &ctx.child_env,
        .cwd = ctx.cwd,
        .agent_dir = ctx.agent_dir,
        .settings = ctx.settings,
        .model = ctx.model,
    }, &rpc.cancel) catch |e| {
        _ = std.Io.File.stderr().writeStreamingAll(io, "jig rpc: cannot initialize agent: ") catch {};
        _ = std.Io.File.stderr().writeStreamingAll(io, @errorName(e)) catch {};
        _ = std.Io.File.stderr().writeStreamingAll(io, "\n") catch {};
        return 1;
    };
    rpc.agent = agent;
    rpc.session = session;
    defer agent.deinit();
    defer if (session) |s| s.deinit();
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
                .protocol = "jig-rpc/1",
                .capabilities = .{ .streaming = true, .tools = true, .sessions = true, .permissions = true, .followup_queue = true, .cancel = true },
                .model = .{ .provider = agent.model.provider, .id = agent.model.id },
            }) catch json.emptyObject());
            continue;
        }
        if (std.mem.eql(u8, method, "prompt")) {
            if (text.len == 0) {
                rpc.respondErr(ta, id, "text is required");
                continue;
            }
            // If idle and joined old worker, start immediately; otherwise queue one follow-up.
            const done = blk: {
                rpc.lock();
                defer rpc.unlock();
                break :blk !rpc.running;
            };
            if (done) rpc.joinWorker();
            const started = if (done) rpc.startWorker(json.clone(a, id) catch json.Value.null, text) else false;
            if (started) {
                rpc.emitValue(ta, json.object(ta, .{ .type = "ack", .id = id, .accepted = true }) catch return 1);
            } else {
                rpc.lock();
                if (rpc.queued != null) {
                    rpc.unlock();
                    rpc.respondErr(ta, id, "busy: a turn is running and a follow-up is already queued");
                    continue;
                }
                const owned = gpa.dupe(u8, text) catch {
                    rpc.unlock();
                    rpc.respondErr(ta, id, "out of memory");
                    continue;
                };
                rpc.queued = .{ .id = json.clone(agent.arena.allocator(), id) catch json.Value.null, .text = owned };
                rpc.unlock();
                rpc.emitValue(ta, json.object(ta, .{ .type = "ack", .id = id, .queued = true }) catch return 1);
            }
            continue;
        }
        if (std.mem.eql(u8, method, "cancel")) {
            rpc.cancel.cancel();
            rpc.lock();
            if (rpc.perm.waiting) {
                rpc.perm.answer = false;
                rpc.perm.decided = true;
            }
            rpc.unlock();
            rpc.respond(ta, id, json.object(ta, .{ .ok = true }) catch json.emptyObject());
            continue;
        }
        if (std.mem.eql(u8, method, "permission")) {
            const pid: i64 = json.intOr(params, "id", 0);
            const allow = json.boolOr(params, "allow", false);
            const ok = rpc.answerPermission(pid, allow);
            rpc.respond(ta, id, json.object(ta, .{ .ok = ok }) catch json.emptyObject());
            continue;
        }
        if (std.mem.eql(u8, method, "status") or std.mem.eql(u8, method, "get_state")) {
            const running = blk: {
                rpc.lock();
                defer rpc.unlock();
                break :blk rpc.running;
            };
            rpc.respond(ta, id, json.object(ta, .{
                .running = running,
                .model = .{ .provider = agent.model.provider, .id = agent.model.id },
                .mode = @tagName(agent.mode),
                .messages = agent.messageCount(),
                .usage = .{ .input = agent.usage_in, .output = agent.usage_out, .cache_read = agent.usage_cache_read, .cost_usd = agent.usage_cost },
                .session_id = if (session) |s| s.id else null,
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
            agent.mode = m;
            rpc.respond(ta, id, json.object(ta, .{ .ok = true, .mode = @tagName(m) }) catch json.emptyObject());
            continue;
        }
        if (std.mem.eql(u8, method, "compact")) {
            const running = blk: {
                rpc.lock();
                defer rpc.unlock();
                break :blk rpc.running;
            };
            if (running) {
                rpc.respondErr(ta, id, "session is busy");
                continue;
            }
            const did = agent.compact();
            if (session) |s| {
                s.syncMessages(agent.messages.items);
                s.save() catch {};
            }
            rpc.respond(ta, id, json.object(ta, .{ .compacted = did, .messages = agent.messageCount() }) catch json.emptyObject());
            continue;
        }
        if (std.mem.eql(u8, method, "new_session")) {
            if (session) |s| s.deinit();
            session = session_mod.Session.init(gpa, io, ctx.agent_dir, ctx.cwd, agent.model.id, "rpc session") catch null;
            rpc.session = session;
            agent.resetConversation();
            rpc.respond(ta, id, json.object(ta, .{ .ok = true, .session_id = if (session) |s| s.id else null }) catch json.emptyObject());
            continue;
        }
        if (std.mem.eql(u8, method, "shutdown") or std.mem.eql(u8, method, "exit")) {
            rpc.respond(ta, id, json.object(ta, .{ .ok = true }) catch json.emptyObject());
            rpc.cancel.cancel();
            rpc.joinWorker();
            return 0;
        }
        if (std.mem.eql(u8, method, "help")) {
            rpc.respond(ta, id, json.object(ta, .{ .methods = .{ "initialize", "prompt", "cancel", "permission", "status", "set_mode", "compact", "new_session", "shutdown" } }) catch json.emptyObject());
            continue;
        }
        rpc.respondErr(ta, id, "unknown method");
    }
    rpc.joinWorker();
    return 0;
}
