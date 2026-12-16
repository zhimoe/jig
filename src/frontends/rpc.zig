//! Bidirectional JSONL RPC over stdio. Requests are JSON lines with `id` and
//! `method`; events stream as `{"type":"event","event":{...}}` lines while a
//! turn runs; `cancel`, `permission`, `steer` (queued follow-up), `status`,
//! and `shutdown` are accepted concurrently.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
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

const OwnedImage = struct {
    media_type: []u8,
    data: []u8,
};

fn freeOwnedImages(gpa: Allocator, imgs: []OwnedImage) void {
    for (imgs) |im| {
        gpa.free(im.media_type);
        gpa.free(im.data);
    }
    if (imgs.len > 0) gpa.free(imgs);
}

fn cloneOwnedImages(gpa: Allocator, imgs: []const provider.ImageAttachment) Allocator.Error![]OwnedImage {
    if (imgs.len == 0) return &.{};
    const out = try gpa.alloc(OwnedImage, imgs.len);
    var n: usize = 0;
    errdefer {
        for (out[0..n]) |im| {
            gpa.free(im.media_type);
            gpa.free(im.data);
        }
        gpa.free(out);
    }
    for (imgs) |im| {
        const mt = try gpa.dupe(u8, im.media_type);
        errdefer gpa.free(mt);
        const dt = try gpa.dupe(u8, im.data);
        out[n] = .{ .media_type = mt, .data = dt };
        n += 1;
    }
    return out;
}

const Queued = struct {
    id_json: []u8,
    text: []u8,
    images: []OwnedImage = &.{},
};

const Rpc = struct {
    gpa: Allocator,
    io: Io,
    agent: *agent_mod.Agent,
    session: ?*session_mod.Session,
    cancel: Cancel = .{},
    mutex: Io.Mutex = .init,
    out_mutex: Io.Mutex = .init,
    running: bool = false,
    worker: ?std.Thread = null,
    queued: ?Queued = null,
    perm: approval_mod.Gate = .{},
    perm_seq: u64 = 1,
    closed: bool = false,

    fn lock(self: *Rpc) void {
        self.mutex.lockUncancelable(self.io);
    }
    fn unlock(self: *Rpc) void {
        self.mutex.unlock(self.io);
    }

    fn isBusy(self: *Rpc) bool {
        self.lock();
        defer self.unlock();
        return self.running or self.queued != null;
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
        self.unlock();
        self.perm.arm(self.io, pid, tool, "", args);
        self.emitEvent(a, json.object(a, .{ .type = "permission", .id = pid, .tool = tool, .input = input }) catch {
            self.perm.denyPending(self.io);
            return false;
        });
        const allow = self.perm.waitDecision(self.io, &self.cancel);
        if (self.cancel.requested()) return false;
        return allow;
    }

    fn joinWorker(self: *Rpc) void {
        self.lock();
        const w = self.worker;
        self.worker = null;
        self.unlock();
        if (w) |t| t.join();
    }

    fn stopAll(self: *Rpc) void {
        self.lock();
        self.closed = true;
        if (self.queued) |q| {
            self.gpa.free(q.id_json);
            self.gpa.free(q.text);
            freeOwnedImages(self.gpa, q.images);
            self.queued = null;
        }
        self.unlock();
        self.cancel.cancel();
        self.perm.denyPending(self.io);
        self.joinWorker();
    }

    fn startWorker(self: *Rpc, id_json: []u8, text: []const u8, images: []const provider.ImageAttachment) bool {
        self.lock();
        if (self.running) {
            self.unlock();
            self.gpa.free(id_json);
            return false;
        }
        self.running = true;
        self.cancel.reset();
        self.unlock();
        const job = self.gpa.create(Job) catch {
            self.gpa.free(id_json);
            self.lock();
            self.running = false;
            self.unlock();
            return false;
        };
        const owned_text = self.gpa.dupe(u8, text) catch {
            self.gpa.free(id_json);
            self.gpa.destroy(job);
            self.lock();
            self.running = false;
            self.unlock();
            return false;
        };
        const owned_imgs = cloneOwnedImages(self.gpa, images) catch {
            self.gpa.free(owned_text);
            self.gpa.free(id_json);
            self.gpa.destroy(job);
            self.lock();
            self.running = false;
            self.unlock();
            return false;
        };
        job.* = .{ .rpc = self, .id_json = id_json, .text = owned_text, .images = owned_imgs };
        const t = std.Thread.spawn(.{}, workerMain, .{job}) catch {
            freeOwnedImages(self.gpa, job.images);
            self.gpa.free(job.id_json);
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

    const Job = struct { rpc: *Rpc, id_json: []u8, text: []u8, images: []OwnedImage };

    fn workerMain(job: *Job) void {
        const self = job.rpc;
        const gpa = self.gpa;
        var id_json = job.id_json;
        var text = job.text;
        var imgs = job.images;
        defer gpa.destroy(job);
        while (true) {
            var img_buf: [provider.max_images_per_prompt]provider.ImageAttachment = undefined;
            const img_n = @min(imgs.len, img_buf.len);
            for (0..img_n) |i| img_buf[i] = .{ .media_type = imgs[i].media_type, .data = imgs[i].data };
            const result = self.agent.runTurnWithImages(text, img_buf[0..img_n]);
            freeOwnedImages(gpa, imgs);
            gpa.free(text);
            if (self.session) |s| {
                s.syncMessages(self.agent.messages.items);
                s.save() catch {};
            }

            // Prepare response in a thread-local arena before releasing `running`
            // so the caller never observes a transient busy state right after
            // receiving the final response.
            var tmp: std.heap.ArenaAllocator = .init(gpa);
            const a = tmp.allocator();
            const id_val = json.parse(a, id_json) catch json.Value.null;
            gpa.free(id_json);
            const resp_obj = json.object(a, .{
                .stop_reason = result.stop_reason,
                .@"error" = if (result.err.len > 0) result.err else null,
                .final_text = result.final_text,
                .steps = result.steps,
                .tokens_in = result.tokens_in,
                .tokens_out = result.tokens_out,
                .cost_usd = result.cost_usd,
            }) catch json.emptyObject();

            self.lock();
            const next = if (!self.closed) self.queued else null;
            if (self.closed) {
                if (self.queued) |q| {
                    gpa.free(q.id_json);
                    gpa.free(q.text);
                    freeOwnedImages(gpa, q.images);
                    self.queued = null;
                }
            } else {
                self.queued = null;
            }
            if (next == null) {
                self.running = false;
            } else {
                self.cancel.reset();
            }
            self.unlock();

            self.respond(a, id_val, resp_obj);
            tmp.deinit();

            if (next) |qq| {
                id_json = qq.id_json;
                text = qq.text;
                imgs = qq.images;
                continue;
            }
            break;
        }
    }

    fn answerPermission(self: *Rpc, id: u64, allow: bool) bool {
        return self.perm.resolve(self.io, id, allow);
    }
};

pub fn run(ctx: anytype) u8 {
    // RPC runs the agent on a worker thread while the main thread reads stdin;
    // ctx.gpa is a single-threaded arena, so use a thread-safe allocator here.
    const gpa: Allocator = std.heap.c_allocator;
    const io = ctx.io;

    var rpc: Rpc = .{
        .gpa = gpa,
        .io = io,
        .agent = undefined,
        .session = null,
    };
    // Initialize session and agent after rpc is placed so cancel pointer is stable.
    if (!ctx.settings.no_session) {
        rpc.session = session_mod.Session.init(gpa, io, ctx.agent_dir, ctx.cwd, ctx.model.id, "rpc session") catch null;
    }
    const agent = agent_mod.Agent.init(.{
        .gpa = gpa,
        .io = io,
        .env = ctx.env,
        .child_env = &ctx.child_env,
        .cwd = ctx.cwd,
        .agent_dir = ctx.agent_dir,
        .settings = ctx.settings,
        .model = ctx.model,
    }, &rpc.cancel) catch |e| {
        if (rpc.session) |s| s.deinit();
        _ = std.Io.File.stderr().writeStreamingAll(io, "jig rpc: cannot initialize agent: ") catch {};
        _ = std.Io.File.stderr().writeStreamingAll(io, @errorName(e)) catch {};
        _ = std.Io.File.stderr().writeStreamingAll(io, "\n") catch {};
        return 1;
    };
    rpc.agent = agent;
    defer agent.deinit();
    defer if (rpc.session) |s| s.deinit();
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
                .capabilities = .{ .streaming = true, .tools = true, .sessions = true, .permissions = true, .followup_queue = true, .cancel = true, .images = agent.model.vision },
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
            // If idle and joined old worker, start immediately; otherwise queue one follow-up.
            const idle = blk: {
                rpc.lock();
                defer rpc.unlock();
                break :blk !rpc.running;
            };
            if (idle) rpc.joinWorker();
            if (idle) {
                const id_json = json.stringify(gpa, id) catch {
                    rpc.respondErr(ta, id, "out of memory");
                    continue;
                };
                if (rpc.startWorker(id_json, text, imgs.items)) {
                    rpc.emitValue(ta, json.object(ta, .{ .type = "ack", .id = id, .accepted = true }) catch return 1);
                    continue;
                }
            }
            rpc.lock();
            if (rpc.queued != null) {
                rpc.unlock();
                rpc.respondErr(ta, id, "busy: a turn is running and a follow-up is already queued");
                continue;
            }
            const id_json = json.stringify(gpa, id) catch {
                rpc.unlock();
                rpc.respondErr(ta, id, "out of memory");
                continue;
            };
            const owned = gpa.dupe(u8, text) catch {
                gpa.free(id_json);
                rpc.unlock();
                rpc.respondErr(ta, id, "out of memory");
                continue;
            };
            const owned_imgs = cloneOwnedImages(gpa, imgs.items) catch {
                gpa.free(owned);
                gpa.free(id_json);
                rpc.unlock();
                rpc.respondErr(ta, id, "out of memory");
                continue;
            };
            rpc.queued = .{ .id_json = id_json, .text = owned, .images = owned_imgs };
            rpc.unlock();
            rpc.emitValue(ta, json.object(ta, .{ .type = "ack", .id = id, .queued = true }) catch return 1);
            continue;
        }
        if (std.mem.eql(u8, method, "cancel")) {
            rpc.cancel.cancel();
            rpc.perm.denyPending(io);
            rpc.respond(ta, id, json.object(ta, .{ .ok = true }) catch json.emptyObject());
            continue;
        }
        if (std.mem.eql(u8, method, "permission")) {
            const pid: u64 = @intCast(@max(json.intOr(params, "id", 0), 0));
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
                .session_id = if (rpc.session) |s| s.id else null,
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
            if (rpc.isBusy()) {
                rpc.respondErr(ta, id, "session is busy");
                continue;
            }
            rpc.joinWorker();
            agent.mode = m;
            rpc.respond(ta, id, json.object(ta, .{ .ok = true, .mode = @tagName(m) }) catch json.emptyObject());
            continue;
        }
        if (std.mem.eql(u8, method, "compact")) {
            if (rpc.isBusy()) {
                rpc.respondErr(ta, id, "session is busy");
                continue;
            }
            rpc.joinWorker();
            const did = agent.compact();
            if (rpc.session) |s| {
                s.syncMessages(agent.messages.items);
                s.save() catch {};
            }
            rpc.respond(ta, id, json.object(ta, .{ .compacted = did, .messages = agent.messageCount() }) catch json.emptyObject());
            continue;
        }
        if (std.mem.eql(u8, method, "new_session")) {
            if (rpc.isBusy()) {
                rpc.respondErr(ta, id, "session is busy");
                continue;
            }
            rpc.joinWorker();
            if (rpc.session) |s| s.deinit();
            rpc.session = if (!ctx.settings.no_session)
                session_mod.Session.init(gpa, io, ctx.agent_dir, ctx.cwd, agent.model.id, "rpc session") catch null
            else
                null;
            agent.resetConversation();
            rpc.respond(ta, id, json.object(ta, .{ .ok = true, .session_id = if (rpc.session) |s| s.id else null }) catch json.emptyObject());
            continue;
        }
        if (std.mem.eql(u8, method, "shutdown") or std.mem.eql(u8, method, "exit")) {
            rpc.stopAll();
            rpc.respond(ta, id, json.object(ta, .{ .ok = true }) catch json.emptyObject());
            return 0;
        }
        if (std.mem.eql(u8, method, "help")) {
            rpc.respond(ta, id, json.object(ta, .{ .methods = .{ "initialize", "prompt", "cancel", "permission", "status", "set_mode", "compact", "new_session", "shutdown" } }) catch json.emptyObject());
            continue;
        }
        rpc.respondErr(ta, id, "unknown method");
    }
    rpc.stopAll();
    return 0;
}
