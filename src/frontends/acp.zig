//! Agent Client Protocol (ACP v1) server over stdio JSON-RPC 2.0.
//! Supports initialize, session/new, session/load, session/prompt,
//! session/update notifications, and session/request_permission round trips.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const json = @import("../support/json.zig");
const util = @import("../support/util.zig");
const config = @import("../provider/config.zig");
const agent_mod = @import("../agent/agent.zig");
const provider = @import("../provider/provider.zig");
const session_mod = @import("../agent/session.zig");
const Cancel = @import("../support/cancel.zig").Cancel;
const version = @import("build_options").version;

const AcpSession = struct {
    gpa: Allocator,
    id: []u8,
    agent: *agent_mod.Agent,
    session: ?*session_mod.Session = null,
    cancel: Cancel = .{},

    fn deinit(self: *AcpSession) void {
        if (self.session) |s| s.deinit();
        self.agent.deinit();
        self.gpa.free(self.id);
        self.gpa.destroy(self);
    }
};

const Acp = struct {
    gpa: Allocator,
    io: Io,
    out_mutex: Io.Mutex = .init,
    current_sid: []const u8 = "",
    reader: ?*Io.File.Reader = null,
    perm_seq: u64 = 1,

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

    fn observer(self: *Acp, sid: []const u8) agent_mod.Observer {
        self.current_sid = sid;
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
        const self: *Acp = @ptrCast(@alignCast(ctx.?));
        var tmp: std.heap.ArenaAllocator = .init(self.gpa);
        defer tmp.deinit();
        const a = tmp.allocator();
        self.update(a, self.current_sid, json.object(a, .{ .sessionUpdate = "agent_message_chunk", .content = .{ .type = "text", .text = s } }) catch return);
    }
    fn onThinking(ctx: ?*anyopaque, s: []const u8) void {
        const self: *Acp = @ptrCast(@alignCast(ctx.?));
        var tmp: std.heap.ArenaAllocator = .init(self.gpa);
        defer tmp.deinit();
        const a = tmp.allocator();
        self.update(a, self.current_sid, json.object(a, .{ .sessionUpdate = "agent_thought_chunk", .content = .{ .type = "text", .text = s } }) catch return);
    }
    fn onToolStart(ctx: ?*anyopaque, id: []const u8, name: []const u8, input: json.Value) void {
        const self: *Acp = @ptrCast(@alignCast(ctx.?));
        var tmp: std.heap.ArenaAllocator = .init(self.gpa);
        defer tmp.deinit();
        const a = tmp.allocator();
        const args = json.stringify(a, input) catch "";
        self.update(a, self.current_sid, json.object(a, .{
            .sessionUpdate = "tool_call",
            .toolCallId = id,
            .title = a.print("{s} {s}", .{ name, util.firstLine(args, 120) }) catch name,
            .kind = "other",
            .status = "in_progress",
            .rawInput = input,
        }) catch return);
    }
    fn onToolEnd(ctx: ?*anyopaque, id: []const u8, _: []const u8, content: []const u8, is_error: bool) void {
        const self: *Acp = @ptrCast(@alignCast(ctx.?));
        var tmp: std.heap.ArenaAllocator = .init(self.gpa);
        defer tmp.deinit();
        const a = tmp.allocator();
        self.update(a, self.current_sid, json.object(a, .{
            .sessionUpdate = "tool_call_update",
            .toolCallId = id,
            .status = if (is_error) "failed" else "completed",
            .content = .{.{ .type = "content", .content = .{ .type = "text", .text = content } }},
        }) catch return);
    }
    fn onStatus(ctx: ?*anyopaque, s: []const u8) void {
        const self: *Acp = @ptrCast(@alignCast(ctx.?));
        var tmp: std.heap.ArenaAllocator = .init(self.gpa);
        defer tmp.deinit();
        const a = tmp.allocator();
        self.update(a, self.current_sid, json.object(a, .{ .sessionUpdate = "agent_message_chunk", .content = .{ .type = "text", .text = s } }) catch return);
    }
    fn onPermission(ctx: ?*anyopaque, tool: []const u8, input: json.Value) bool {
        const self: *Acp = @ptrCast(@alignCast(ctx.?));
        var tmp: std.heap.ArenaAllocator = .init(self.gpa);
        defer tmp.deinit();
        const a = tmp.allocator();
        const pid = self.perm_seq;
        self.perm_seq += 1;
        const req_id = a.print("jig-perm-{d}", .{pid}) catch "jig-perm";
        self.writeLine(a, json.object(a, .{
            .jsonrpc = "2.0",
            .id = req_id,
            .method = "session/request_permission",
            .params = .{
                .sessionId = self.current_sid,
                .toolCall = .{ .toolCallId = "pending", .title = tool, .rawInput = input },
                .options = .{
                    .{ .optionId = "allow", .name = "Allow once", .kind = "allow_once" },
                    .{ .optionId = "reject", .name = "Reject", .kind = "reject_once" },
                },
            },
        }) catch return false);
        const reader = self.reader orelse return false;
        var tries: usize = 0;
        while (tries < 100) : (tries += 1) {
            const line_raw = reader.interface.takeDelimiter('\n') catch return false;
            const line = line_raw orelse return false;
            const trimmed = std.mem.trim(u8, line, " \r\t");
            if (trimmed.len == 0) continue;
            var msg_arena: std.heap.ArenaAllocator = .init(self.gpa);
            defer msg_arena.deinit();
            const ma = msg_arena.allocator();
            const v = json.parse(ma, trimmed) catch continue;
            if (!std.mem.eql(u8, json.str(v, "id"), req_id)) continue;
            if (json.get(v, "result")) |res| {
                const outcome = json.get(res, "outcome") orelse return false;
                const option = json.str(outcome, "optionId");
                return std.mem.eql(u8, option, "allow") or std.mem.eql(u8, option, "allow_once") or std.mem.eql(u8, option, "allow_always");
            }
            return false;
        }
        return false;
    }
};

fn newAgent(ctx: anytype, acp_session: *AcpSession, cwd: []const u8, sid: []const u8) !*agent_mod.Agent {
    var settings = ctx.settings;
    settings.cwd = cwd;
    settings.mode = "ask";
    settings.no_session = false;
    const agent = try agent_mod.Agent.init(.{
        .gpa = ctx.gpa,
        .io = ctx.io,
        .env = ctx.env,
        .child_env = &ctx.child_env,
        .cwd = cwd,
        .agent_dir = ctx.agent_dir,
        .settings = settings,
        .model = ctx.model,
    }, &acp_session.cancel);
    agent.observer = .{};
    acp_session.session = session_mod.Session.init(ctx.gpa, ctx.io, ctx.agent_dir, cwd, ctx.model.id, "acp session") catch null;
    agent.on_change_ctx = null;
    _ = sid;
    return agent;
}

pub fn run(ctx: anytype) u8 {
    const gpa = ctx.gpa;
    const io = ctx.io;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var acp: Acp = .{ .gpa = gpa, .io = io };
    var sessions: std.StringHashMapUnmanaged(*AcpSession) = .empty;
    // Attach file change tracking through a small per-session callback trampoline.
    var stdin_buf: [64 * 1024]u8 = undefined;
    var reader = Io.File.stdin().readerStreaming(io, &stdin_buf);
    acp.reader = &reader;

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

        if (std.mem.eql(u8, method, "initialize")) {
            const proto = json.intOr(params, "protocolVersion", 1);
            acp.sendResult(ta, id_opt orelse .null, json.object(ta, .{
                .protocolVersion = if (proto > 0) proto else 1,
                .agentCapabilities = .{
                    .loadSession = true,
                    .promptCapabilities = .{ .image = false, .audio = false, .embeddedContext = false },
                },
                .agentInfo = .{ .name = "jig", .version = version },
                .authMethods = json.emptyArray(ta),
            }) catch json.emptyObject());
            continue;
        }
        if (std.mem.eql(u8, method, "session/new")) {
            const cwd_in = json.str(params, "cwd");
            const cwd = util.canonicalPath(a, io, ctx.env, ctx.cwd, if (cwd_in.len > 0) cwd_in else ctx.cwd) catch ctx.cwd;
            const sid = util.newId(a, io, "acp_") catch {
                acp.sendError(ta, id_opt orelse .null, -32603, "out of memory");
                continue;
            };
            const cs = gpa.create(AcpSession) catch {
                acp.sendError(ta, id_opt orelse .null, -32603, "out of memory");
                continue;
            };
            const sid_copy = gpa.dupe(u8, sid) catch {
                gpa.destroy(cs);
                acp.sendError(ta, id_opt orelse .null, -32603, "out of memory");
                continue;
            };
            cs.* = .{ .gpa = gpa, .id = sid_copy, .agent = undefined };
            cs.agent = newAgent(ctx, cs, cwd, sid) catch |e| {
                gpa.free(cs.id);
                gpa.destroy(cs);
                acp.sendError(ta, id_opt orelse .null, -32603, @errorName(e));
                continue;
            };
            sessions.put(a, cs.id, cs) catch {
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
            const cwd_in = json.str(params, "cwd");
            const cwd = util.canonicalPath(a, io, ctx.env, ctx.cwd, if (cwd_in.len > 0) cwd_in else ctx.cwd) catch ctx.cwd;
            const cs = gpa.create(AcpSession) catch {
                acp.sendError(ta, id_opt orelse .null, -32603, "out of memory");
                continue;
            };
            const sid_copy = gpa.dupe(u8, sid) catch {
                gpa.destroy(cs);
                acp.sendError(ta, id_opt orelse .null, -32603, "out of memory");
                continue;
            };
            cs.* = .{ .gpa = gpa, .id = sid_copy, .agent = undefined };
            cs.agent = newAgent(ctx, cs, cwd, sid) catch |e| {
                gpa.free(cs.id);
                gpa.destroy(cs);
                acp.sendError(ta, id_opt orelse .null, -32603, @errorName(e));
                continue;
            };
            if (cs.session) |s| {
                if (session_mod.Session.load(gpa, io, ctx.agent_dir, sid)) |loaded| {
                    s.deinit();
                    cs.session = loaded;
                    cs.agent.importMessages(loaded.messages.items);
                } else |_| {}
            }
            sessions.put(a, cs.id, cs) catch {};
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
            for (json.arr(params, "prompt")) |blk| {
                if (std.mem.eql(u8, json.str(blk, "type"), "text")) {
                    if (text.items.len > 0) text.append(ta, '\n') catch {};
                    text.appendSlice(ta, json.str(blk, "text")) catch {};
                }
            }
            cs.agent.observer = acp.observer(cs.id);
            const result = cs.agent.runTurn(text.items);
            if (cs.session) |s| {
                s.syncMessages(cs.agent.messages.items);
                s.save() catch {};
            }
            const stop: []const u8 = if (std.mem.eql(u8, result.stop_reason, "cancelled")) "cancelled" else if (std.mem.eql(u8, result.stop_reason, "max_tokens")) "max_tokens" else if (std.mem.eql(u8, result.stop_reason, "refusal")) "refusal" else "end_turn";
            acp.sendResult(ta, id_opt orelse .null, json.object(ta, .{ .stopReason = stop }) catch json.emptyObject());
            continue;
        }
        if (std.mem.eql(u8, method, "session/cancel")) {
            const sid = json.str(params, "sessionId");
            if (sessions.get(sid)) |cs| cs.cancel.cancel();
            if (id_opt) |id| acp.sendResult(ta, id, json.object(ta, .{}) catch json.emptyObject());
            continue;
        }
        if (std.mem.eql(u8, method, "session/set_mode")) {
            const sid = json.str(params, "sessionId");
            if (sessions.get(sid)) |cs| {
                const m = @import("../coding/policy.zig").parseMode(json.str(params, "modeId")) orelse .ask;
                cs.agent.mode = m;
            }
            if (id_opt) |id| acp.sendResult(ta, id, json.object(ta, .{}) catch json.emptyObject());
            continue;
        }
        if (std.mem.eql(u8, method, "shutdown") or std.mem.eql(u8, method, "exit")) {
            if (id_opt) |id| acp.sendResult(ta, id, json.object(ta, .{ .ok = true }) catch json.emptyObject());
            break;
        }
        if (id_opt) |id| {
            acp.sendError(ta, id, -32601, "method not found");
        }
    }
    var it = sessions.iterator();
    while (it.next()) |e| e.value_ptr.*.deinit();
    sessions.deinit(gpa);
    return 0;
}
