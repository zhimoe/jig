//! Sandboxed JavaScript "codemode" orchestration.
//!
//! Model-written JavaScript runs in a child `node --permission` process whose
//! only allowed filesystem path is the temporary script file. The script can
//! call `await tool(name, args)`; each request is mediated back to the host,
//! which runs the tool through the normal policy, hooks, and audit path.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const json = @import("../support/json.zig");
const util = @import("../support/util.zig");
const platform = @import("../support/platform.zig");

const harness =
    \\import { readFileSync } from "node:fs";
    \\import readline from "node:readline";
    \\const code = readFileSync(process.env.JIG_CODEMODE_FILE, "utf8");
    \\const pending = new Map();
    \\let nextId = 1;
    \\const rl = readline.createInterface({ input: process.stdin, terminal: false });
    \\rl.on("line", (line) => {
    \\  try {
    \\    const msg = JSON.parse(line);
    \\    if (msg && msg.type === "tool_result") {
    \\      const p = pending.get(msg.id);
    \\      if (p) {
    \\        pending.delete(msg.id);
    \\        if (msg.isError) p.reject(new Error(String(msg.content || "tool failed")));
    \\        else p.resolve(String(msg.content ?? ""));
    \\      }
    \\    }
    \\  } catch {}
    \\});
    \\function tool(name, args = {}) {
    \\  return new Promise((resolve, reject) => {
    \\    const id = nextId++;
    \\    pending.set(id, { resolve, reject });
    \\    process.stdout.write(JSON.stringify({ type: "tool", id, name: String(name), input: args }) + "\n");
    \\  });
    \\}
    \\const logs = [];
    \\const line = (...a) => a.map((x) => (typeof x === "string" ? x : JSON.stringify(x))).join(" ");
    \\const consoleObj = { log: (...a) => logs.push(line(...a)), error: (...a) => logs.push(line(...a)), warn: (...a) => logs.push(line(...a)) };
    \\try {
    \\  const AsyncFunction = Object.getPrototypeOf(async function () {}).constructor;
    \\  const fn = new AsyncFunction("tool", "console", code);
    \\  const res = await fn(tool, consoleObj);
    \\  let content, isError = false;
    \\  if (typeof res === "string") content = res;
    \\  else if (res && typeof res === "object" && "content" in res) {
    \\    content = typeof res.content === "string" ? res.content : JSON.stringify(res.content);
    \\    isError = Boolean(res.isError);
    \\  } else content = JSON.stringify(res ?? null);
    \\  if (logs.length) content = (content ? content + "\n" : "") + logs.join("\n");
    \\  process.stdout.write(JSON.stringify({ type: "result", content, isError }) + "\n");
    \\} catch (e) {
    \\  process.stdout.write(JSON.stringify({ type: "result", content: String((e && e.stack) || e), isError: true }) + "\n");
    \\}
    \\process.exit(0);
;

pub const ToolResult = struct {
    content: []const u8,
    is_error: bool = false,
};

pub const ToolCallback = *const fn (ctx: ?*anyopaque, a: Allocator, name: []const u8, input: json.Value) ToolResult;

pub const Manager = struct {
    gpa: Allocator,
    io: Io,

    pub fn init(gpa: Allocator, io: Io) Manager {
        return .{ .gpa = gpa, .io = io };
    }

    pub fn deinit(_: *Manager) void {}

    fn readLine(a: Allocator, io: Io, gpa: Allocator, pending: *std.ArrayList(u8), stdout: Io.File, deadline_ms: i64) ?[]const u8 {
        if (std.mem.findScalar(u8, pending.items, '\n')) |i| {
            const line = a.dupe(u8, pending.items[0..i]) catch return null;
            const rest = pending.items.len - (i + 1);
            @memmove(pending.items[0..rest], pending.items[i + 1 ..]);
            pending.shrinkRetainingCapacity(rest);
            return line;
        }
        var mr_buf: Io.File.MultiReader.Buffer(1) = undefined;
        var mr: Io.File.MultiReader = undefined;
        mr.init(a, io, mr_buf.toStreams(), &.{stdout});
        defer mr.deinit();
        const r = mr.reader(0);
        while (true) {
            const now = util.monoMs(io);
            const left = deadline_ms - now;
            if (left <= 0) return null;
            const done = blk: {
                mr.fill(1, .{ .duration = .{ .raw = .fromMilliseconds(@min(left, 200)), .clock = .awake } }) catch |e| switch (e) {
                    error.Timeout => break :blk false,
                    else => break :blk true,
                };
                break :blk false;
            };
            const got = r.buffered();
            if (got.len > 0) {
                if (pending.items.len + got.len > (8 << 20)) return null;
                pending.appendSlice(gpa, got) catch return null;
                r.tossBuffered();
            }
            if (done) {
                if (mr.streams.contexts()[0].err != null) return null;
                if (got.len == 0) return null;
            }
            if (std.mem.findScalar(u8, pending.items, '\n')) |i| {
                const line = a.dupe(u8, pending.items[0..i]) catch return null;
                const rest = pending.items.len - (i + 1);
                @memmove(pending.items[0..rest], pending.items[i + 1 ..]);
                pending.shrinkRetainingCapacity(rest);
                return line;
            }
        }
    }

    fn writeLine(io: Io, stdin: Io.File, line: []const u8) bool {
        stdin.writeStreamingAll(io, line) catch return false;
        stdin.writeStreamingAll(io, "\n") catch return false;
        return true;
    }

    pub fn run(
        self: *Manager,
        a: Allocator,
        code: []const u8,
        cwd: []const u8,
        agent_dir: []const u8,
        env: *const std.process.Environ.Map,
        child_env: *const std.process.Environ.Map,
        cb_ctx: ?*anyopaque,
        cb: ToolCallback,
        timeout_ms: u32,
    ) ToolResult {
        var tmp_arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer tmp_arena.deinit();
        const ta = tmp_arena.allocator();
        const tmp_dir = util.join(ta, &.{ agent_dir, "tmp" }) catch return .{ .content = "out of memory", .is_error = true };
        Io.Dir.cwd().createDirPath(self.io, tmp_dir) catch {};
        const id = util.newId(ta, self.io, "cm") catch "cm";
        const code_path = util.join(ta, &.{ tmp_dir, ta.print("{s}.mjs", .{id}) catch "code.mjs" }) catch return .{ .content = "out of memory", .is_error = true };
        util.writeFile(self.io, code_path, code) catch return .{ .content = "cannot write codemode script", .is_error = true };
        defer Io.Dir.cwd().deleteFile(self.io, code_path) catch {};

        var child_env_copy = child_env.clone(ta) catch return .{ .content = "out of memory", .is_error = true };
        child_env_copy.put("JIG_CODEMODE_FILE", code_path) catch {};
        const node_env = util.trimSpace(util.getenv(env, "JIG_NODE"));
        const node: []const u8 = if (node_env.len > 0) node_env else "node";
        const allow_arg = ta.print("--allow-fs-read={s}", .{code_path}) catch return .{ .content = "out of memory", .is_error = true };
        const argv = [_][]const u8{ node, "--permission", allow_arg, "--input-type=module", "-e", harness };
        var child = std.process.spawn(self.io, .{
            .argv = &argv,
            .cwd = if (cwd.len > 0) .{ .path = cwd } else .inherit,
            .environ_map = &child_env_copy,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .pipe,
        }) catch |e| {
            return .{ .content = ta.print("cannot start codemode Node process (is node installed?): {s}", .{@errorName(e)}) catch "cannot start codemode Node process", .is_error = true };
        };
        var cleaned = false;
        defer if (!cleaned) {
            var tmp2: std.heap.ArenaAllocator = .init(self.gpa);
            defer tmp2.deinit();
            platform.killTree(tmp2.allocator(), self.io, &child);
            _ = child.wait(self.io) catch {};
        };
        const stdout = child.stdout orelse return .{ .content = "codemode has no stdout pipe", .is_error = true };
        const stdin = child.stdin orelse return .{ .content = "codemode has no stdin pipe", .is_error = true };
        var pending: std.ArrayList(u8) = .empty;
        defer pending.deinit(self.gpa);
        const deadline = util.monoMs(self.io) + @as(i64, @intCast(timeout_ms));
        var tool_calls: usize = 0;
        while (util.monoMs(self.io) < deadline) {
            const line_raw = readLine(a, self.io, self.gpa, &pending, stdout, deadline) orelse break;
            const line = std.mem.trim(u8, line_raw, " \t\r\n");
            if (line.len == 0) continue;
            const v = json.parse(a, line) catch continue;
            const kind = json.str(v, "type");
            if (std.mem.eql(u8, kind, "tool")) {
                const rid = json.get(v, "id") orelse json.Value.null;
                const name = json.str(v, "name");
                const input = json.get(v, "input") orelse json.emptyObject();
                tool_calls += 1;
                var res: ToolResult = undefined;
                if (tool_calls > 32) {
                    res = .{ .content = "codemode exceeded 32 tool calls", .is_error = true };
                } else if (name.len == 0 or std.mem.eql(u8, name, "codemode") or std.mem.eql(u8, name, "task")) {
                    res = .{ .content = ta.print("tool '{s}' is not available inside codemode", .{name}) catch "tool unavailable", .is_error = true };
                } else {
                    res = cb(cb_ctx, a, name, input);
                }
                const reply = json.object(a, .{ .type = "tool_result", .id = rid, .content = res.content, .isError = res.is_error }) catch continue;
                const reply_text = json.stringify(a, reply) catch continue;
                if (!writeLine(self.io, stdin, reply_text)) break;
                continue;
            }
            if (std.mem.eql(u8, kind, "result")) {
                const content = json.str(v, "content");
                const is_error = json.boolOr(v, "isError", false);
                cleaned = true;
                platform.killTree(ta, self.io, &child);
                _ = child.wait(self.io) catch {};
                return .{ .content = a.dupe(u8, content) catch content, .is_error = is_error };
            }
        }
        var stderr_buf: [1024]u8 = undefined;
        var stderr_txt: []const u8 = "";
        if (child.stderr) |ef| {
            var mr_buf: Io.File.MultiReader.Buffer(1) = undefined;
            var mr: Io.File.MultiReader = undefined;
            mr.init(ta, self.io, mr_buf.toStreams(), &.{ef});
            defer mr.deinit();
            const r = mr.reader(0);
            mr.fill(1024, .{ .duration = .{ .raw = .fromMilliseconds(50), .clock = .awake } }) catch {};
            const got = r.buffered();
            const n = @min(got.len, stderr_buf.len);
            @memcpy(stderr_buf[0..n], got[0..n]);
            stderr_txt = util.firstLine(stderr_buf[0..n], 300);
        }
        if (util.monoMs(self.io) >= deadline) {
            return .{ .content = "codemode timed out", .is_error = true };
        }
        const msg = if (stderr_txt.len > 0)
            (a.print("codemode process exited without a result: {s}", .{stderr_txt}) catch "codemode process exited without a result")
        else
            "codemode process exited without a result";
        return .{ .content = msg, .is_error = true };
    }
};

test "codemode harness constant mentions tool bridge" {
    try std.testing.expect(std.mem.find(u8, harness, "JIG_CODEMODE_FILE") != null);
    try std.testing.expect(std.mem.find(u8, harness, "tool_result") != null);
}
