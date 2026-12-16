//! jig library surface. The binary (`src/main.zig`) and tests import this.
const std = @import("std");

pub const json = @import("json.zig");
pub const util = @import("util.zig");
pub const sse = @import("sse.zig");
pub const http = @import("http.zig");
pub const config = @import("config.zig");
pub const provider = @import("provider.zig");
pub const tools = @import("tools.zig");
pub const search = @import("search.zig");
pub const regex = @import("regex.zig");
pub const skills = @import("skills.zig");
pub const mcp = @import("mcp.zig");
pub const policy = @import("policy.zig");
pub const cancel = @import("cancel.zig");
pub const prompt = @import("prompt.zig");
pub const agent = @import("agent.zig");
pub const observer = @import("observer.zig");
pub const session = @import("session.zig");
pub const term = @import("term.zig");
pub const theme = @import("theme.zig");
pub const markdown = @import("markdown.zig");
pub const sandbox = @import("sandbox.zig");
pub const redact = @import("redact.zig");
pub const audit = @import("audit.zig");
pub const hooks = @import("hooks.zig");
pub const cli = @import("cli.zig");

test {
    _ = @import("json.zig");
    _ = @import("util.zig");
    _ = @import("sse.zig");
    _ = @import("http.zig");
    _ = @import("config.zig");
    _ = @import("provider.zig");
    _ = @import("completions.zig");
    _ = @import("anthropic.zig");
    _ = @import("tools.zig");
    _ = @import("search.zig");
    _ = @import("regex.zig");
    _ = @import("skills.zig");
    _ = @import("mcp.zig");
    _ = @import("policy.zig");
    _ = @import("agent.zig");
    _ = @import("observer.zig");
    _ = @import("session.zig");
    _ = @import("term.zig");
    _ = @import("theme.zig");
    _ = @import("markdown.zig");
    _ = @import("tui.zig");
    _ = @import("sandbox.zig");
    _ = @import("redact.zig");
    _ = @import("audit.zig");
    _ = @import("hooks.zig");
    _ = @import("cli.zig");
}

test "agent init/deinit leak check" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var env = std.process.Environ.Map.init(a);
    var child = try env.clone(a);
    var tok: @import("cancel.zig").Cancel = .{};
    const m: @import("config.zig").Model = .{ .provider = "deepseek", .id = "deepseek-flash", .base_url = "https://api.deepseek.com/v1" };
    const ag = try @import("agent.zig").Agent.init(.{
        .gpa = gpa,
        .io = io,
        .env = &env,
        .child_env = &child,
        .cwd = ".",
        .agent_dir = "/tmp/nonexistent-jig-agent-dir",
        .settings = .{ .agent_dir = "/tmp/nonexistent-jig-agent-dir", .cwd = ".", .no_mcp = true, .no_skills = true },
        .model = m,
    }, &tok);
    ag.deinit();
}
