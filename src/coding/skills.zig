//! Agent Skills discovery (`<dir>/<name>/SKILL.md` with YAML frontmatter).

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const json = @import("../support/json.zig");
const util = @import("../support/util.zig");

pub const Skill = struct {
    name: []const u8,
    description: []const u8,
    body: []const u8,
    dir: []const u8,
    path: []const u8,
};

pub const Registry = struct {
    gpa: Allocator,
    arena: std.heap.ArenaAllocator,
    list: std.ArrayList(Skill) = .empty,

    pub fn init(gpa: Allocator) Registry {
        return .{ .gpa = gpa, .arena = .init(gpa) };
    }

    pub fn deinit(self: *Registry) void {
        self.arena.deinit();
    }

    pub fn find(self: *const Registry, name: []const u8) ?Skill {
        for (self.list.items) |s| {
            if (std.ascii.eqlIgnoreCase(s.name, name)) return s;
        }
        return null;
    }

    /// Loads skills from agent_dir/skills and project skill directories.
    pub fn load(self: *Registry, io: Io, agent_dir: []const u8, cwd: []const u8) void {
        const a = self.arena.allocator();
        const d1 = util.join(a, &.{ agent_dir, "skills" }) catch "";
        const d2 = util.join(a, &.{ cwd, ".jig", "skills" }) catch "";
        const d3 = util.join(a, &.{ cwd, ".agents", "skills" }) catch "";
        for ([_][]const u8{ d1, d2, d3 }) |root| {
            if (root.len > 0) self.loadDir(a, io, root);
        }
        std.mem.sort(Skill, self.list.items, {}, struct {
            fn lt(_: void, x: Skill, y: Skill) bool {
                return std.mem.lessThan(u8, x.name, y.name);
            }
        }.lt);
    }

    fn loadDir(self: *Registry, a: Allocator, io: Io, root: []const u8) void {
        var dir = Io.Dir.cwd().openDir(io, root, .{ .iterate = true }) catch return;
        defer dir.close(io);
        var it = dir.iterate();
        while (it.next(io) catch null) |entry| {
            if (entry.kind != .directory and entry.kind != .sym_link) continue;
            const sdir = Io.Dir.path.join(a, &.{ root, entry.name }) catch continue;
            const file = Io.Dir.path.join(a, &.{ sdir, "SKILL.md" }) catch continue;
            const raw = Io.Dir.cwd().readFileAlloc(io, file, a, .limited(2 << 20)) catch continue;
            const parsed = parse(a, raw) catch continue;
            const name = if (parsed.name.len > 0) parsed.name else a.dupe(u8, entry.name) catch continue;
            if (self.find(name) != null) continue;
            self.list.append(a, .{
                .name = name,
                .description = parsed.description,
                .body = parsed.body,
                .dir = sdir,
                .path = file,
            }) catch continue;
        }
    }

    pub const Parsed = struct { name: []const u8 = "", description: []const u8 = "", body: []const u8 };

    pub fn parse(a: Allocator, raw: []const u8) !Parsed {
        const text = std.mem.trimStart(u8, raw, "\u{feff}");
        if (!std.mem.startsWith(u8, text, "---")) return .{ .body = text };
        const first_nl = std.mem.findScalar(u8, text, '\n') orelse return .{ .body = text };
        const pos = first_nl + 1;
        var name: []const u8 = "";
        var desc: std.ArrayList(u8) = .empty;
        var desc_key: []const u8 = "";
        var body_start: usize = text.len;
        var lines = std.mem.splitScalar(u8, text[pos..], '\n');
        var offset: usize = pos;
        while (lines.next()) |raw_line| {
            const line = std.mem.trimEnd(u8, raw_line, "\r");
            const next_off = offset + raw_line.len + 1;
            if (std.mem.eql(u8, std.mem.trim(u8, line, " \t"), "---")) {
                body_start = @min(next_off, text.len);
                break;
            }
            if (line.len > 0 and (line[0] == ' ' or line[0] == '\t')) {
                if (std.mem.eql(u8, desc_key, "description")) {
                    const cont = std.mem.trim(u8, line, " \t");
                    if (cont.len > 0) {
                        if (desc.items.len > 0) try desc.append(a, ' ');
                        try desc.appendSlice(a, cont);
                    }
                }
            } else if (std.mem.findScalar(u8, line, ':')) |ci| {
                const key = std.mem.trim(u8, line[0..ci], " \t");
                var val = std.mem.trim(u8, line[ci + 1 ..], " \t");
                if (val.len >= 2 and ((val[0] == '"' and val[val.len - 1] == '"') or (val[0] == '\'' and val[val.len - 1] == '\''))) val = val[1 .. val.len - 1];
                desc_key = "";
                if (std.mem.eql(u8, key, "name")) {
                    name = try a.dupe(u8, val);
                } else if (std.mem.eql(u8, key, "description")) {
                    desc_key = "description";
                    if (!std.mem.eql(u8, val, ">") and !std.mem.eql(u8, val, "|") and !std.mem.eql(u8, val, ">-") and !std.mem.eql(u8, val, "|-")) {
                        desc.clearRetainingCapacity();
                        try desc.appendSlice(a, val);
                    }
                }
            }
            offset = next_off;
        }
        const body = std.mem.trimStart(u8, if (body_start <= text.len) text[body_start..] else "", "\r\n");
        return .{ .name = name, .description = try a.dupe(u8, desc.items), .body = body };
    }

    /// System-prompt catalog: name + description only (progressive disclosure).
    pub fn promptSection(self: *const Registry, a: Allocator) Allocator.Error![]const u8 {
        if (self.list.items.len == 0) return "";
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(a, "\n\n## Skills\n");
        try out.appendSlice(a, "Skills are installed instructions for specific tasks. When the user's task matches a skill's description, call the `skill` tool with that skill's name and follow its instructions exactly (including reading its referenced files and running bundled scripts). Choose the single best-matching skill; do not load or follow unrelated skills. Descriptions:\n");
        for (self.list.items) |s| {
            try out.print(a, "- {s}: {s}\n", .{ s.name, s.description });
        }
        return out.toOwnedSlice(a);
    }

    pub const tool_schema =
        \\{"name":"skill","description":"Load the full instructions (SKILL.md) and directory path of an installed skill by name. Call this before performing a task that matches a skill description.","input_schema":{"type":"object","properties":{"name":{"type":"string","description":"Skill name from the Skills list"}},"required":["name"]}}
    ;

    pub fn loadTool(self: *const Registry, a: Allocator, input: json.Value) struct { content: []const u8, is_error: bool } {
        const name = json.str(input, "name");
        if (name.len == 0) return .{ .content = "name is required", .is_error = true };
        const s = self.find(name) orelse {
            var b: std.ArrayList(u8) = .empty;
            b.print(a, "unknown skill '{s}'. Available skills:", .{name}) catch {};
            for (self.list.items) |it| b.print(a, "\n- {s}", .{it.name}) catch {};
            return .{ .content = b.items, .is_error = true };
        };
        var out: std.ArrayList(u8) = .empty;
        out.print(a, "Skill: {s}\nSkill directory: {s}\n\n{s}\n\n[When the skill refers to files like references/... or scripts/..., resolve them relative to the skill directory above. Use read or bash with the absolute paths.]", .{ s.name, s.dir, s.body }) catch {};
        return .{ .content = out.items, .is_error = false };
    }
};

test "parse skill frontmatter" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const raw =
        \\---
        \\name: release-notes
        \\description: >
        \\  Compile a structured release note from changes.jsonl
        \\  using the helper.
        \\---
        \\
        \\# Release Notes
        \\Do the thing.
    ;
    const p = try Registry.parse(a, raw);
    try std.testing.expectEqualStrings("release-notes", p.name);
    try std.testing.expectEqualStrings("Compile a structured release note from changes.jsonl using the helper.", p.description);
    try std.testing.expect(std.mem.startsWith(u8, p.body, "# Release Notes"));
}
