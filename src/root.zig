//! jig library surface organized into explicit architectural layers:
//!   support → provider → coding → agent → tui (toolkit) → frontends
//!
//! Top-level flat re-exports remain available for callers and `src/main.zig`.

const std = @import("std");

// ---- Explicit architectural layers -----------------------------------------------------

pub const support = struct {
    pub const json = @import("support/json.zig");
    pub const util = @import("support/util.zig");
    pub const cancel = @import("support/cancel.zig");
    pub const platform = @import("support/platform.zig");
    pub const redact = @import("support/redact.zig");
};

pub const providers = struct {
    pub const config = @import("provider/config.zig");
    pub const sse = @import("provider/sse.zig");
    pub const http = @import("provider/http.zig");
    pub const provider = @import("provider/provider.zig");
    pub const completions = @import("provider/completions.zig");
    pub const anthropic = @import("provider/anthropic.zig");
};

pub const coding = struct {
    pub const regex = @import("coding/regex.zig");
    pub const search = @import("coding/search.zig");
    pub const sandbox = @import("coding/sandbox.zig");
    pub const tools = @import("coding/tools.zig");
    pub const policy = @import("coding/policy.zig");
    pub const skills = @import("coding/skills.zig");
    pub const mcp = @import("coding/mcp.zig");
    pub const hooks = @import("coding/hooks.zig");
    pub const audit = @import("coding/audit.zig");
    pub const prompt = @import("coding/prompt.zig");
};

pub const runtime = struct {
    pub const agent = @import("agent/agent.zig");
    pub const session = @import("agent/session.zig");
    pub const observer = @import("agent/observer.zig");
    pub const approval = @import("agent/approval.zig");
};

pub const tui_kit = struct {
    pub const term = @import("tui/term.zig");
    pub const theme = @import("tui/theme.zig");
    pub const markdown = @import("tui/markdown.zig");
    pub const ansi = @import("tui/ansi.zig");
};

pub const sdk = @import("sdk.zig");

pub const frontends = struct {
    pub const tui = @import("frontends/tui.zig");
    pub const server = @import("frontends/server.zig");
    pub const rpc = @import("frontends/rpc.zig");
    pub const acp = @import("frontends/acp.zig");
    pub const cli = @import("frontends/cli.zig");
};

// ---- Flat re-exports -------------------------------------------------------------------

pub const json = support.json;
pub const util = support.util;
pub const cancel = support.cancel;
pub const redact = support.redact;
pub const sse = providers.sse;
pub const http = providers.http;
pub const config = providers.config;
pub const provider = providers.provider;
pub const tools = coding.tools;
pub const search = coding.search;
pub const regex = coding.regex;
pub const skills = coding.skills;
pub const mcp = coding.mcp;
pub const policy = coding.policy;
pub const prompt = coding.prompt;
pub const sandbox = coding.sandbox;
pub const audit = coding.audit;
pub const hooks = coding.hooks;
pub const agent = runtime.agent;
pub const observer = runtime.observer;
pub const session = runtime.session;
pub const approval = runtime.approval;
pub const term = tui_kit.term;
pub const theme = tui_kit.theme;
pub const markdown = tui_kit.markdown;
pub const ansi = tui_kit.ansi;
pub const cli = frontends.cli;

test {
    _ = support.json;
    _ = support.util;
    _ = support.redact;
    _ = providers.sse;
    _ = providers.http;
    _ = providers.config;
    _ = providers.provider;
    _ = providers.completions;
    _ = providers.anthropic;
    _ = coding.tools;
    _ = coding.search;
    _ = coding.regex;
    _ = coding.skills;
    _ = coding.mcp;
    _ = coding.policy;
    _ = coding.sandbox;
    _ = coding.audit;
    _ = coding.hooks;
    _ = runtime.agent;
    _ = runtime.observer;
    _ = runtime.session;
    _ = runtime.approval;
    _ = sdk;
    _ = tui_kit.term;
    _ = tui_kit.theme;
    _ = tui_kit.markdown;
    _ = tui_kit.ansi;
    _ = frontends.tui;
    _ = frontends.server;
    _ = frontends.rpc;
    _ = frontends.acp;
    _ = frontends.cli;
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
    var tok: cancel.Cancel = .{};
    const m: config.Model = .{ .provider = "deepseek", .id = "deepseek-flash", .base_url = "https://api.deepseek.com/v1" };
    const ag = try agent.Agent.init(.{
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
