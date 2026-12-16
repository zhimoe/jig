//! Agent Client Protocol (ACP v1) server over stdio JSON-RPC 2.0.
//! Runs each session turn on a worker thread so the stdio reader loop stays
//! responsive to `session/cancel`, permission replies, and busy checks.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const json = @import("../support/json.zig");
const util = @import("../support/util.zig");
const agent_mod = @import("../agent/agent.zig");
const provider = @import("../provider/provider.zig");
const policy_mod = @import("../coding/policy.zig");
const session_mod = @import("../agent/session.zig");
const host_mod = @import("../agent/host.zig");
const version = @import("build_options").version;

const perm_id_prefix = "jig-perm-";

fn parsePermId(id: json.Value) ?u64 {
    const s = json.asStr(id) orelse return null;
    if (!std.mem.startsWith(u8, s, perm_id_prefix)) return null;
    const pid = std.fmt.parseInt(u64, s[perm_id_prefix.len..], 10) catch return null;
    if (pid == 0) return null;
    return pid;
}

fn parsePermDecision(v: json.Value) bool {
    const res = json.get(v, "result") orelse return false;
    const outcome = json.get(res, "outcome") orelse return false;
    const option = json.str(outcome, "optionId");
    return std.mem.eql(u8, option, "allow") or
        std.mem.eql(u8, option, "allow_once") or
        std.mem.eql(u8, option, "allow_always");
}

const AcpSession = struct {
    gpa: Allocator,
    io: Io,
    acp: *Acp,
    id: []u8,
    cwd: []u8,
    host: *host_mod.SessionHost,
    /// Convenience alias owned by `host`.
    agent: *agent_mod.Agent,

    fn isRunning(self: *AcpSession) bool {
        return self.host.isRunning();
    }

    fn joinWorker(self: *AcpSession) void {
        self.host.joinWorker();
    }

    fn stopTurn(self: *AcpSession) void {
        self.host.stopTurn();
        self.acp.clearPendingPermsFor(self);
    }

    fn deinit(self: *AcpSession) void {
        self.stopTurn();
        self.host.deinit();
        self.gpa.free(self.cwd);
        self.gpa.free(self.id);
        self.gpa.destroy(self);
    }

    fn observer(self: *AcpSession) agent_mod.Observer {
        return .{
            .ctx = self,
            .on_text = onText,
            .on_thinking = onThinking,
            .on_tool_start = onToolStart,
            .on_tool_end = onToolEnd,
            .on_status = onStatus,
            .on_permission = onPermission,
        };
    }

    fn onText(ctx: ?*anyopaque, s: []const u8) void {
        const self: *AcpSession = @ptrCast(@alignCast(ctx.?));
        var tmp: std.heap.ArenaAllocator = .init(self.gpa);
        defer tmp.deinit();
        const a = tmp.allocator();
        self.acp.update(a, self.id, json.object(a, .{
            .sessionUpdate = "agent_message_chunk",
            .content = .{ .type = "text", .text = s },
        }) catch return);
    }

    fn onThinking(ctx: ?*anyopaque, s: []const u8) void {
        const self: *AcpSession = @ptrCast(@alignCast(ctx.?));
        var tmp: std.heap.ArenaAllocator = .init(self.gpa);
        defer tmp.deinit();
        const a = tmp.allocator();
        self.acp.update(a, self.id, json.object(a, .{
            .sessionUpdate = "agent_thought_chunk",
            .content = .{ .type = "text", .text = s },
        }) catch return);
    }

    fn onToolStart(ctx: ?*anyopaque, id: []const u8, name: []const u8, input: json.Value) void {
        const self: *AcpSession = @ptrCast(@alignCast(ctx.?));
        var tmp: std.heap.ArenaAllocator = .init(self.gpa);
        defer tmp.deinit();
        const a = tmp.allocator();
        const args = json.stringify(a, input) catch "";
        self.acp.update(a, self.id, json.object(a, .{
            .sessionUpdate = "tool_call",
            .toolCallId = id,
            .title = a.print("{s} {s}", .{ name, util.firstLine(args, 120) }) catch name,
            .kind = "other",
            .status = "in_progress",
            .rawInput = input,
        }) catch return);
    }

    fn onToolEnd(ctx: ?*anyopaque, id: []const u8, _: []const u8, content: []const u8, is_error: bool) void {
        const self: *AcpSession = @ptrCast(@alignCast(ctx.?));
        var tmp: std.heap.ArenaAllocator = .init(self.gpa);
        defer tmp.deinit();
        const a = tmp.allocator();
        self.acp.update(a, self.id, json.object(a, .{
            .sessionUpdate = "tool_call_update",
            .toolCallId = id,
            .status = if (is_error) "failed" else "completed",
            .content = .{.{ .type = "content", .content = .{ .type = "text", .text = content } }},
        }) catch return);
    }

    fn onStatus(ctx: ?*anyopaque, s: []const u8) void {
        const self: *AcpSession = @ptrCast(@alignCast(ctx.?));
        var tmp: std.heap.ArenaAllocator = .init(self.gpa);
        defer tmp.deinit();
        const a = tmp.allocator();
        self.acp.update(a, self.id, json.object(a, .{
            .sessionUpdate = "agent_message_chunk",
            .content = .{ .type = "text", .text = s },
        }) catch return);
    }

    fn onPermission(ctx: ?*anyopaque, tool: []const u8, input: json.Value) bool {
        const self: *AcpSession = @ptrCast(@alignCast(ctx.?));
        if (self.host.cancelRequested()) return false;
        var tmp: std.heap.ArenaAllocator = .init(self.gpa);
        defer tmp.deinit();
        const a = tmp.allocator();
        const args = json.stringify(a, input) catch "";

        const pid = self.acp.registerPendingPerm(self, tool, args) orelse return false;
        defer self.acp.unregisterPendingPerm(pid);

        const req_id = a.print("{s}{d}", .{ perm_id_prefix, pid }) catch return false;
        const payload = json.object(a, .{
            .jsonrpc = "2.0",
            .id = req_id,
            .method = "session/request_permission",
            .params = .{
                .sessionId = self.id,
                .toolCall = .{ .toolCallId = "pending", .title = tool, .rawInput = input },
                .options = .{
                    .{ .optionId = "allow", .name = "Allow once", .kind = "allow_once" },
                    .{ .optionId = "reject", .name = "Reject", .kind = "reject_once" },
                },
            },
        }) catch {
            self.host.denyPendingPermission();
            return false;
        };
        self.acp.writeLine(a, payload);
        const allow = self.host.waitPermission();
        if (self.host.cancelRequested()) return false;
        return allow;
    }

    fn startPrompt(self: *AcpSession, id: json.Value, text: []const u8, images_in: []const provider.ImageAttachment) enum { started, busy, failed } {
        const id_json = json.stringify(self.gpa, id) catch return .failed;
        defer self.gpa.free(id_json);
        return switch (self.host.submit(.{ .text = text, .images = images_in, .tag = id_json })) {
            .started => .started,
            .busy, .queued => .busy,
            .failed => .failed,
        };
    }

    fn onTurnDone(ctx: ?*anyopaque, host: *host_mod.SessionHost, result: *const agent_mod.TurnResult, tag: []const u8) void {
        const self: *AcpSession = @ptrCast(@alignCast(ctx.?));
        var tmp: std.heap.ArenaAllocator = .init(self.gpa);
        defer tmp.deinit();
        const a = tmp.allocator();
        const id_val = json.parse(a, tag) catch json.Value.null;
        const stop: []const u8 = if (host.cancelRequested() or std.mem.eql(u8, result.stop_reason, "cancelled"))
            "cancelled"
        else if (std.mem.eql(u8, result.stop_reason, "max_tokens"))
            "max_tokens"
        else if (std.mem.eql(u8, result.stop_reason, "refusal"))
            "refusal"
        else
            "end_turn";
        const resp = json.object(a, .{ .stopReason = stop }) catch json.emptyObject();
        self.acp.sendResult(a, id_val, resp);
    }
};

const Acp = struct {
    gpa: Allocator,
    io: Io,
    mutex: Io.Mutex = .init,
    out_mutex: Io.Mutex = .init,
    perm_seq: u64 = 1,
    pending_perms: std.AutoHashMapUnmanaged(u64, *AcpSession) = .empty,

    fn deinit(self: *Acp) void {
        self.pending_perms.deinit(self.gpa);
    }

    fn registerPendingPerm(self: *Acp, cs: *AcpSession, tool: []const u8, args: []const u8) ?u64 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (cs.host.cancelRequested()) return null;
        const pid = self.perm_seq;
        self.perm_seq += 1;
        cs.host.armPermission(pid, tool, "", args);
        self.pending_perms.put(self.gpa, pid, cs) catch {
            cs.host.denyPendingPermission();
            return null;
        };
        return pid;
    }

    fn unregisterPendingPerm(self: *Acp, pid: u64) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        _ = self.pending_perms.remove(pid);
    }

    fn clearPendingPermsFor(self: *Acp, cs: *AcpSession) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var to_remove: std.ArrayList(u64) = .empty;
        defer to_remove.deinit(self.gpa);
        var it = self.pending_perms.iterator();
        while (it.next()) |e| {
            if (e.value_ptr.* == cs) {
                to_remove.append(self.gpa, e.key_ptr.*) catch {};
            }
        }
        for (to_remove.items) |pid| _ = self.pending_perms.remove(pid);
    }

    fn resolvePendingPerm(self: *Acp, pid: u64, allow: bool) bool {
        self.mutex.lockUncancelable(self.io);
        const removed = self.pending_perms.fetchRemove(pid);
        self.mutex.unlock(self.io);
        if (removed) |kv| {
            return kv.value.host.resolvePermission(pid, allow);
        }
        return false;
    }

    fn writeLine(self: *Acp, a: Allocator, v: json.Value) void {
        const line = json.stringify(a, v) catch return;
        self.out_mutex.lockUncancelable(self.io);
        defer self.out_mutex.unlock(self.io);
        Io.File.stdout().writeStreamingAll(self.io, line) catch {};
        Io.File.stdout().writeStreamingAll(self.io, "\n") catch {};
    }
    fn sendResult(self: *Acp, a: Allocator, id: json.Value, result: json.Value) void {
        self.writeLine(a, json.object(a, .{ .jsonrpc = "2.0", .id = id, .result = result }) catch return);
    }
    fn sendError(self: *Acp, a: Allocator, id: json.Value, code: i64, msg: []const u8) void {
        self.writeLine(a, json.object(a, .{ .jsonrpc = "2.0", .id = id, .@"error" = .{ .code = code, .message = msg } }) catch return);
    }
    fn update(self: *Acp, a: Allocator, sid: []const u8, upd: json.Value) void {
        self.writeLine(a, json.object(a, .{
            .jsonrpc = "2.0",
            .method = "session/update",
            .params = .{ .sessionId = sid, .update = upd },
        }) catch return);
    }
};

fn createAcpSession(ctx: anytype, acp: *Acp, gpa: Allocator, sid: []const u8, cwd_resolved: []const u8) !*AcpSession {
    const cs = try gpa.create(AcpSession);
    errdefer gpa.destroy(cs);
    const sid_copy = try gpa.dupe(u8, sid);
    errdefer gpa.free(sid_copy);
    const cwd_copy = try gpa.dupe(u8, cwd_resolved);
    errdefer gpa.free(cwd_copy);

    cs.* = .{
        .gpa = gpa,
        .io = ctx.io,
        .acp = acp,
        .id = sid_copy,
        .cwd = cwd_copy,
        .host = undefined,
        .agent = undefined,
    };

    var settings = ctx.settings;
    settings.cwd = cwd_copy;
    settings.mode = "ask";
    settings.no_session = false;
    const initial_session = session_mod.Session.init(gpa, ctx.io, ctx.agent_dir, cwd_copy, ctx.model.id, "acp session") catch null;
    const host = host_mod.SessionHost.init(.{
        .gpa = gpa,
        .io = ctx.io,
        .env = ctx.env,
        .child_env = &ctx.child_env,
        .cwd = cwd_copy,
        .agent_dir = ctx.agent_dir,
        .settings = settings,
        .model = ctx.model,
        .session = initial_session,
        .on_done = AcpSession.onTurnDone,
        .on_done_ctx = cs,
        .allow_queue = false,
    }) catch |e| {
        if (initial_session) |s| s.deinit();
        return e;
    };
    cs.host = host;
    cs.agent = host.agent;
    cs.agent.observer = cs.observer();
    cs.agent.on_change_ctx = null;
    return cs;
}

pub fn run(ctx: anytype) u8 {
    // ACP runs turns on worker threads while the main thread reads stdin;
    // ctx.gpa is a single-threaded arena, so use a thread-safe allocator here.
    const gpa: Allocator = std.heap.c_allocator;
    const io = ctx.io;
    var acp: Acp = .{ .gpa = gpa, .io = io };
    defer acp.deinit();
    var sessions: std.StringHashMapUnmanaged(*AcpSession) = .empty;
    defer {
        var it = sessions.iterator();
        while (it.next()) |e| e.value_ptr.*.deinit();
        sessions.deinit(gpa);
    }

    var stdin_buf: [64 * 1024]u8 = undefined;
    var reader = Io.File.stdin().readerStreaming(io, &stdin_buf);

    while (true) {
        const line_raw = reader.interface.takeDelimiter('\n') catch null;
        const line = line_raw orelse break;
        const trimmed = std.mem.trim(u8, line, " \r\t");
        if (trimmed.len == 0) continue;
        var tmp: std.heap.ArenaAllocator = .init(gpa);
        defer tmp.deinit();
        const ta = tmp.allocator();
        const v = json.parse(ta, trimmed) catch {
            acp.sendError(ta, .null, -32700, "parse error");
            continue;
        };
        const method = json.str(v, "method");
        const id_opt = json.get(v, "id");
        const params = json.get(v, "params") orelse json.emptyObject();

        // Client reply to a server-initiated request (such as session/request_permission).
        if (method.len == 0) {
            if (id_opt) |id| {
                if (parsePermId(id)) |pid| {
                    _ = acp.resolvePendingPerm(pid, parsePermDecision(v));
                }
            }
            continue;
        }

        if (std.mem.eql(u8, method, "initialize")) {
            const proto = json.intOr(params, "protocolVersion", 1);
            acp.sendResult(ta, id_opt orelse .null, json.object(ta, .{
                .protocolVersion = if (proto > 0) proto else 1,
                .agentCapabilities = .{
                    .loadSession = true,
                    .promptCapabilities = .{ .image = ctx.model.vision, .audio = false, .embeddedContext = false },
                },
                .agentInfo = .{ .name = "jig", .version = version },
                .authMethods = json.emptyArray(ta),
            }) catch json.emptyObject());
            continue;
        }
        if (std.mem.eql(u8, method, "session/new")) {
            const cwd_in = json.str(params, "cwd");
            const cwd = util.canonicalPath(ta, io, ctx.env, ctx.cwd, if (cwd_in.len > 0) cwd_in else ctx.cwd) catch ctx.cwd;
            const sid = util.newId(ta, io, "acp_") catch {
                acp.sendError(ta, id_opt orelse .null, -32603, "out of memory");
                continue;
            };
            const cs = createAcpSession(ctx, &acp, gpa, sid, cwd) catch |e| {
                acp.sendError(ta, id_opt orelse .null, -32603, @errorName(e));
                continue;
            };
            sessions.put(gpa, cs.id, cs) catch {
                cs.deinit();
                acp.sendError(ta, id_opt orelse .null, -32603, "out of memory");
                continue;
            };
            acp.sendResult(ta, id_opt orelse .null, json.object(ta, .{
                .sessionId = cs.id,
                .modes = .{ .currentModeId = "ask", .availableModes = .{
                    .{ .id = "ask", .name = "Ask" },
                    .{ .id = "auto", .name = "Auto" },
                    .{ .id = "plan", .name = "Plan" },
                    .{ .id = "yolo", .name = "YOLO" },
                } },
            }) catch json.emptyObject());
            continue;
        }
        if (std.mem.eql(u8, method, "session/load")) {
            const sid = json.str(params, "sessionId");
            if (sid.len == 0) {
                acp.sendError(ta, id_opt orelse .null, -32602, "sessionId is required");
                continue;
            }
            if (sessions.get(sid)) |existing| {
                if (existing.isRunning()) {
                    acp.sendError(ta, id_opt orelse .null, -32002, "session is busy");
                    continue;
                }
            }
            const cwd_in = json.str(params, "cwd");
            const cwd = util.canonicalPath(ta, io, ctx.env, ctx.cwd, if (cwd_in.len > 0) cwd_in else ctx.cwd) catch ctx.cwd;
            const cs = createAcpSession(ctx, &acp, gpa, sid, cwd) catch |e| {
                acp.sendError(ta, id_opt orelse .null, -32603, @errorName(e));
                continue;
            };
            if (cs.host.session != null) {
                if (session_mod.Session.load(gpa, io, ctx.agent_dir, sid)) |loaded| {
                    cs.host.replaceSession(loaded);
                    cs.agent.importMessages(loaded.messages.items);
                } else |_| {}
            }
            if (sessions.fetchRemove(sid)) |old| {
                old.value.deinit();
            }
            sessions.put(gpa, cs.id, cs) catch {
                cs.deinit();
                acp.sendError(ta, id_opt orelse .null, -32603, "out of memory");
                continue;
            };
            acp.sendResult(ta, id_opt orelse .null, json.object(ta, .{}) catch json.emptyObject());
            continue;
        }
        if (std.mem.eql(u8, method, "session/prompt")) {
            const sid = json.str(params, "sessionId");
            const cs = sessions.get(sid) orelse {
                acp.sendError(ta, id_opt orelse .null, -32001, "session not found");
                continue;
            };
            var text: std.ArrayList(u8) = .empty;
            var imgs: std.ArrayList(provider.ImageAttachment) = .empty;
            var img_err: ?[]const u8 = null;
            for (json.arr(params, "prompt")) |blk| {
                const btype = json.str(blk, "type");
                if (std.mem.eql(u8, btype, "text")) {
                    if (text.items.len > 0) text.append(ta, '\n') catch {};
                    text.appendSlice(ta, json.str(blk, "text")) catch {};
                } else if (std.mem.eql(u8, btype, "image")) {
                    if (imgs.items.len >= provider.max_images_per_prompt) {
                        img_err = "too many image blocks (max 4)";
                        break;
                    }
                    const mime = if (json.str(blk, "mimeType").len > 0) json.str(blk, "mimeType") else json.str(blk, "media_type");
                    const data = json.str(blk, "data");
                    provider.validateImageAttachment(mime, data) catch |e| {
                        img_err = @errorName(e);
                        break;
                    };
                    imgs.append(ta, .{ .media_type = mime, .data = data }) catch {};
                }
            }
            if (img_err) |emsg| {
                acp.sendError(ta, id_opt orelse .null, -32602, emsg);
                continue;
            }
            if (imgs.items.len > 0 and !cs.agent.model.vision) {
                acp.sendError(ta, id_opt orelse .null, -32602, "active model does not support image input");
                continue;
            }
            switch (cs.startPrompt(id_opt orelse .null, text.items, imgs.items)) {
                .started => {},
                .busy => acp.sendError(ta, id_opt orelse .null, -32002, "session is busy"),
                .failed => acp.sendError(ta, id_opt orelse .null, -32603, "cannot start turn"),
            }
            continue;
        }
        if (std.mem.eql(u8, method, "session/cancel")) {
            const sid = json.str(params, "sessionId");
            if (sessions.get(sid)) |cs| cs.stopTurn();
            if (id_opt) |id| acp.sendResult(ta, id, json.object(ta, .{}) catch json.emptyObject());
            continue;
        }
        if (std.mem.eql(u8, method, "session/set_mode")) {
            const sid = json.str(params, "sessionId");
            const cs = sessions.get(sid) orelse {
                if (id_opt) |id| acp.sendError(ta, id, -32001, "session not found");
                continue;
            };
            const m = policy_mod.parseMode(json.str(params, "modeId")) orelse {
                if (id_opt) |id| acp.sendError(ta, id, -32602, "invalid mode");
                continue;
            };
            if (cs.isRunning()) {
                if (id_opt) |id| acp.sendError(ta, id, -32002, "session is busy");
                continue;
            }
            cs.joinWorker();
            cs.agent.mode = m;
            if (id_opt) |id| acp.sendResult(ta, id, json.object(ta, .{}) catch json.emptyObject());
            continue;
        }
        if (std.mem.eql(u8, method, "shutdown") or std.mem.eql(u8, method, "exit")) {
            var sit = sessions.iterator();
            while (sit.next()) |e| {
                e.value_ptr.*.stopTurn();
                e.value_ptr.*.joinWorker();
            }
            if (id_opt) |id| acp.sendResult(ta, id, json.object(ta, .{ .ok = true }) catch json.emptyObject());
            break;
        }
        if (id_opt) |id| {
            acp.sendError(ta, id, -32601, "method not found");
        }
    }
    return 0;
}

test "acp permission id and decision parsers" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try std.testing.expectEqual(@as(?u64, 1), parsePermId(.{ .string = "jig-perm-1" }));
    try std.testing.expectEqual(@as(?u64, 42), parsePermId(.{ .string = "jig-perm-42" }));
    try std.testing.expectEqual(@as(?u64, null), parsePermId(.{ .string = "jig-perm-0" }));
    try std.testing.expectEqual(@as(?u64, null), parsePermId(.{ .string = "other-1" }));
    try std.testing.expectEqual(@as(?u64, null), parsePermId(.{ .integer = 1 }));

    const allow_v = try json.parse(a, "{\"jsonrpc\":\"2.0\",\"id\":\"jig-perm-1\",\"result\":{\"outcome\":{\"outcome\":\"selected\",\"optionId\":\"allow\"}}}");
    const allow_once_v = try json.parse(a, "{\"jsonrpc\":\"2.0\",\"id\":\"jig-perm-1\",\"result\":{\"outcome\":{\"outcome\":\"selected\",\"optionId\":\"allow_once\"}}}");
    const reject_v = try json.parse(a, "{\"jsonrpc\":\"2.0\",\"id\":\"jig-perm-1\",\"result\":{\"outcome\":{\"outcome\":\"selected\",\"optionId\":\"reject\"}}}");
    const err_v = try json.parse(a, "{\"jsonrpc\":\"2.0\",\"id\":\"jig-perm-1\",\"error\":{\"code\":-32000,\"message\":\"cancelled\"}}");

    try std.testing.expect(parsePermDecision(allow_v));
    try std.testing.expect(parsePermDecision(allow_once_v));
    try std.testing.expect(!parsePermDecision(reject_v));
    try std.testing.expect(!parsePermDecision(err_v));
}
