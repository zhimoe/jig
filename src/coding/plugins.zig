//! JS/TS plugin tools loaded from `<agent_dir>/plugins/*.{js,mjs,cjs,ts}`.
//!
//! Each plugin module exports `tools` (or a default export) — an array (or
//! name-keyed object) of `{name, description?, inputSchema?, handler(input, ctx)}`.
//! Tools are exposed to the model as `plugin_<plugin>_<tool>` and executed via a
//! small Node.js harness (`node --input-type=module -e ...`) with the stripped
//! child environment (no provider API keys). Handlers run in a fresh process
//! per call and may return a string, or `{content, isError}`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const json = @import("../support/json.zig");
const util = @import("../support/util.zig");

const harness =
    \\import { pathToFileURL } from "node:url";
    \\import { readFileSync } from "node:fs";
    \\const pluginPath = process.env.JIG_PLUGIN_PATH || "";
    \\const mode = process.env.JIG_PLUGIN_MODE || "manifest";
    \\const out = (obj) => { process.stdout.write(JSON.stringify(obj)); };
    \\try {
    \\  const mod = await import(pathToFileURL(pluginPath).href);
    \\  let defs = mod.tools ?? (mod.default && mod.default.tools) ?? mod.default ?? [];
    \\  if (!Array.isArray(defs)) defs = Object.entries(defs).map(([name, t]) => ({ name, ...(t || {}) }));
    \\  if (mode === "manifest") {
    \\    const tools = defs.filter((t) => t && t.name && typeof t.handler === "function").map((t) => ({
    \\      name: String(t.name),
    \\      description: String(t.description || ""),
    \\      inputSchema: t.inputSchema || { type: "object" },
    \\    }));
    \\    out({ tools });
    \\  } else {
    \\    const name = process.env.JIG_PLUGIN_TOOL || "";
    \\    const t = defs.find((x) => x && String(x.name) === name);
    \\    if (!t || typeof t.handler !== "function") {
    \\      out({ content: `unknown plugin tool: ${name}`, isError: true });
    \\    } else {
    \\      let input = {};
    \\      try {
    \\        const p = process.env.JIG_PLUGIN_INPUT_FILE || "";
    \\        const raw = p ? readFileSync(p, "utf8") : (process.env.JIG_PLUGIN_INPUT || "{}");
    \\        input = JSON.parse(raw || "{}");
    \\      } catch { input = {}; }
    \\      const ctx = { cwd: process.env.JIG_WORKSPACE || process.cwd(), agent_dir: process.env.JIG_AGENT_DIR || "" };
    \\      try {
    \\        const res = await t.handler(input, ctx);
    \\        let content, isError = false;
    \\        if (typeof res === "string") content = res;
    \\        else if (res && typeof res === "object" && "content" in res) {
    \\          content = typeof res.content === "string" ? res.content : JSON.stringify(res.content);
    \\          isError = Boolean(res.isError);
    \\        } else content = JSON.stringify(res ?? null);
    \\        out({ content, isError });
    \\      } catch (e) {
    \\        out({ content: String((e && e.stack) || e), isError: true });
    \\      }
    \\    }
    \\  }
    \\} catch (e) {
    \\  if (mode === "manifest") out({ tools: [], error: String((e && e.message) || e) });
    \\  else out({ content: String((e && e.stack) || e), isError: true });
    \\}
    \\process.exit(0);
;

pub const Tool = struct {
    exposed: []const u8,
    orig_name: []const u8,
    plugin_name: []const u8,
    plugin_path: []const u8,
    description: []const u8,
    input_schema: json.Value,
};

pub const ToolResult = struct {
    content: []const u8,
    is_error: bool = false,
};

pub const Manager = struct {
    gpa: Allocator,
    io: Io,
    arena: std.heap.ArenaAllocator,
    tools: []Tool = &.{},
    node: []const u8 = "node",
    error_text: []const u8 = "",

    pub fn init(gpa: Allocator, io: Io) Manager {
        return .{ .gpa = gpa, .io = io, .arena = .init(gpa) };
    }

    pub fn deinit(self: *Manager) void {
        self.arena.deinit();
    }

    pub fn hasTools(self: *const Manager) bool {
        return self.tools.len > 0;
    }

    pub fn findTool(self: *const Manager, exposed: []const u8) ?Tool {
        for (self.tools) |t| {
            if (std.mem.eql(u8, t.exposed, exposed)) return t;
        }
        return null;
    }

    pub fn load(self: *Manager, env: *const std.process.Environ.Map, child_env: *const std.process.Environ.Map, agent_dir: []const u8, cwd: []const u8) void {
        const a = self.arena.allocator();
        if (agent_dir.len == 0) return;
        const dir_path = util.join(a, &.{ agent_dir, "plugins" }) catch return;
        var dir = Io.Dir.cwd().openDir(self.io, dir_path, .{ .iterate = true }) catch return;
        defer dir.close(self.io);
        const node_env = util.trimSpace(util.getenv(env, "JIG_NODE"));
        if (node_env.len > 0) self.node = a.dupe(u8, node_env) catch self.node;

        var names: std.ArrayList([]const u8) = .empty;
        var it = dir.iterate();
        while (it.next(self.io) catch null) |entry| {
            if (entry.kind != .file and entry.kind != .sym_link) continue;
            if (!isPluginFile(entry.name)) continue;
            const name = a.dupe(u8, entry.name) catch continue;
            names.append(a, name) catch continue;
        }
        std.mem.sort([]const u8, names.items, {}, struct {
            fn lt(_: void, x: []const u8, y: []const u8) bool {
                return std.mem.lessThan(u8, x, y);
            }
        }.lt);

        var out: std.ArrayList(Tool) = .empty;
        for (names.items) |fname| {
            const plugin_path = util.join(a, &.{ dir_path, fname }) catch continue;
            const stem = fileStem(fname);
            const manifest = self.runNode(a, plugin_path, "manifest", "", "", cwd, child_env) catch continue;
            const v = json.parse(a, manifest) catch {
                if (self.error_text.len == 0) self.error_text = a.print("plugin {s}: manifest is not valid JSON", .{fname}) catch "plugin manifest error";
                continue;
            };
            if (json.get(v, "error")) |ev| {
                if (self.error_text.len == 0) self.error_text = a.print("plugin {s}: {s}", .{ fname, json.asStr(ev) orelse "load failed" }) catch "plugin load failed";
            }
            for (json.arr(v, "tools")) |tv| {
                if (!json.isObject(tv)) continue;
                const orig = json.str(tv, "name");
                if (orig.len == 0) continue;
                const stem_s = sanitize(a, stem) catch continue;
                const orig_s = sanitize(a, orig) catch continue;
                const exposed = a.print("plugin_{s}_{s}", .{ stem_s, orig_s }) catch continue;
                var exists = false;
                for (out.items) |t| {
                    if (std.mem.eql(u8, t.exposed, exposed)) {
                        exists = true;
                        break;
                    }
                }
                if (exists) continue;
                const desc_raw = json.str(tv, "description");
                const desc = if (desc_raw.len > 0)
                    a.print("[plugin: {s}] {s}", .{ stem, desc_raw }) catch desc_raw
                else
                    a.print("[plugin: {s}] {s}", .{ stem, orig }) catch orig;
                const schema = if (json.get(tv, "inputSchema")) |s| (json.clone(a, s) catch json.emptyObject()) else json.emptyObject();
                out.append(a, .{
                    .exposed = exposed,
                    .orig_name = a.dupe(u8, orig) catch orig,
                    .plugin_name = stem,
                    .plugin_path = plugin_path,
                    .description = desc,
                    .input_schema = schema,
                }) catch continue;
            }
        }
        self.tools = out.toOwnedSlice(a) catch &.{};
    }

    pub fn toolSchemas(self: *const Manager, a: Allocator) Allocator.Error![]json.Value {
        var list: std.ArrayList(json.Value) = .empty;
        for (self.tools) |t| {
            try list.append(a, try json.object(a, .{
                .name = t.exposed,
                .description = t.description,
                .input_schema = t.input_schema,
            }));
        }
        return list.toOwnedSlice(a);
    }

    pub fn call(self: *Manager, a: Allocator, exposed: []const u8, input: json.Value, agent_dir: []const u8, cwd: []const u8, child_env: *const std.process.Environ.Map) ToolResult {
        const t = self.findTool(exposed) orelse return .{ .content = "unknown plugin tool", .is_error = true };
        const args_json = json.stringify(a, input) catch return .{ .content = "out of memory", .is_error = true };
        // Pass arguments via a temp file so large inputs do not hit env limits.
        var input_file: []const u8 = "";
        if (agent_dir.len > 0) {
            const tmp_dir = util.join(a, &.{ agent_dir, "tmp" }) catch "";
            if (tmp_dir.len > 0) {
                Io.Dir.cwd().createDirPath(self.io, tmp_dir) catch {};
                const id = util.newId(a, self.io, "plugin") catch "";
                if (id.len > 0) {
                    const path = util.join(a, &.{ tmp_dir, a.print("{s}.json", .{id}) catch "input.json" }) catch "";
                    if (path.len > 0) {
                        util.writeFile(self.io, path, args_json) catch {};
                        input_file = path;
                    }
                }
            }
        }
        defer if (input_file.len > 0) {
            Io.Dir.cwd().deleteFile(self.io, input_file) catch {};
        };
        const raw = self.runNode(a, t.plugin_path, "tool", t.orig_name, input_file, cwd, child_env) catch |e| {
            return .{ .content = a.print("plugin {s} failed: {s}", .{ t.plugin_name, @errorName(e) }) catch "plugin failed", .is_error = true };
        };
        const v = json.parse(a, raw) catch return .{ .content = a.print("plugin {s} returned invalid JSON: {s}", .{ t.plugin_name, util.firstLine(raw, 200) }) catch "invalid plugin output", .is_error = true };
        const content = json.str(v, "content");
        return .{ .content = content, .is_error = json.boolOr(v, "isError", false) };
    }

    fn runNode(self: *Manager, a: Allocator, plugin_path: []const u8, mode: []const u8, tool_name: []const u8, input_file: []const u8, cwd: []const u8, base_env: *const std.process.Environ.Map) ![]const u8 {
        var tmp: std.heap.ArenaAllocator = .init(self.gpa);
        defer tmp.deinit();
        const ta = tmp.allocator();
        var env = try base_env.clone(ta);
        try env.put("JIG_PLUGIN_PATH", plugin_path);
        try env.put("JIG_PLUGIN_MODE", mode);
        try env.put("JIG_PLUGIN_TOOL", tool_name);
        try env.put("JIG_PLUGIN_INPUT_FILE", input_file);
        if (cwd.len > 0) try env.put("JIG_WORKSPACE", cwd);
        const argv = [_][]const u8{ self.node, "--input-type=module", "-e", harness };
        const res = try std.process.run(ta, self.io, .{
            .argv = &argv,
            .cwd = if (cwd.len > 0) .{ .path = cwd } else .inherit,
            .environ_map = &env,
            .stdout_limit = .limited(1 << 20),
            .stderr_limit = .limited(256 << 10),
            .timeout = .{ .duration = .{ .raw = .fromMilliseconds(30_000), .clock = .awake } },
        });
        const ok_exit = switch (res.term) {
            .exited => |code| code == 0,
            else => false,
        };
        if (!ok_exit and res.stderr.len > 0) {
            return error.PluginProcessFailed;
        }
        const trimmed = std.mem.trim(u8, res.stdout, " \t\r\n");
        if (trimmed.len == 0) {
            if (res.stderr.len > 0) return a.print("plugin process error: {s}", .{util.firstLine(res.stderr, 300)}) catch "plugin process error";
            return "{\"content\":\"plugin produced no output\",\"isError\":true}";
        }
        return try a.dupe(u8, trimmed);
    }
};

fn isPluginFile(name: []const u8) bool {
    return std.mem.endsWith(u8, name, ".js") or
        std.mem.endsWith(u8, name, ".mjs") or
        std.mem.endsWith(u8, name, ".cjs") or
        std.mem.endsWith(u8, name, ".ts");
}

fn fileStem(name: []const u8) []const u8 {
    if (std.mem.findScalarLast(u8, name, '.')) |i| {
        if (i > 0) return name[0..i];
    }
    return name;
}

fn sanitize(a: Allocator, s: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (s) |c| {
        if (std.ascii.isAlphanumeric(c) or c == '_' or c == '-') {
            try out.append(a, c);
        } else {
            try out.append(a, '_');
        }
    }
    if (out.items.len == 0) try out.append(a, 'x');
    return out.toOwnedSlice(a);
}

test "plugin file detection and name sanitizing" {
    try std.testing.expect(isPluginFile("demo.mjs"));
    try std.testing.expect(isPluginFile("tools.ts"));
    try std.testing.expect(!isPluginFile("README.md"));
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("demo", fileStem("demo.mjs"));
    try std.testing.expectEqualStrings("my_tool_v2", try sanitize(a, "my tool.v2"));
}
