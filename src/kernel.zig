//! Kernel surface for embedding jig without any terminal, CLI, or HTTP shell.
//!
//! jig runs in two modes over the same kernel:
//!   * local coding agent (`cli.zig` -> TUI / ACP / RPC / headless), and
//!   * web agent kernel (`server.zig` HTTP/SSE and `rpc.zig` stdio JSONL,
//!     consumed by `sdk/python/jig_sdk`).
//!
//! This module is the dependency boundary both modes can rely on. It exposes
//! support utilities, the wire protocol schema, model providers, coding tools,
//! the agent runtime/session store, and the in-process Zig SDK. It must never
//! reach `src/frontends/`, `src/tui/`, `src/root.zig`, or `src/main.zig`;
//! `scripts/check_arch.py` enforces that closure, and `zig build test-core`
//! compiles and tests this module standalone.

const std = @import("std");

pub const support = struct {
    pub const json = @import("support/json.zig");
    pub const util = @import("support/util.zig");
    pub const cancel = @import("support/cancel.zig");
    pub const platform = @import("support/platform.zig");
    pub const redact = @import("support/redact.zig");
    pub const proptest = @import("support/proptest.zig");
};

pub const protocol = struct {
    pub const events = @import("protocol/events.zig");
};

pub const providers = struct {
    pub const config = @import("provider/config.zig");
    pub const sse = @import("provider/sse.zig");
    pub const http = @import("provider/http.zig");
    pub const provider = @import("provider/provider.zig");
    pub const completions = @import("provider/completions.zig");
    pub const anthropic = @import("provider/anthropic.zig");
    pub const responses = @import("provider/responses.zig");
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
    pub const lsp = @import("coding/lsp.zig");
    pub const plugins = @import("coding/plugins.zig");
    pub const browser = @import("coding/browser.zig");
    pub const codemode = @import("coding/codemode.zig");
};

pub const runtime = struct {
    pub const agent = @import("agent/agent.zig");
    pub const session = @import("agent/session.zig");
    pub const observer = @import("agent/observer.zig");
    pub const host = @import("agent/host.zig");
};

pub const sdk = @import("sdk.zig");

test {
    _ = support.json;
    _ = support.util;
    _ = support.cancel;
    _ = support.platform;
    _ = support.redact;
    _ = support.proptest;
    _ = protocol.events;
    _ = providers.config;
    _ = providers.sse;
    _ = providers.http;
    _ = providers.provider;
    _ = providers.completions;
    _ = providers.anthropic;
    _ = providers.responses;
    _ = coding.regex;
    _ = coding.search;
    _ = coding.sandbox;
    _ = coding.tools;
    _ = coding.policy;
    _ = coding.skills;
    _ = coding.mcp;
    _ = coding.hooks;
    _ = coding.audit;
    _ = coding.prompt;
    _ = coding.lsp;
    _ = coding.plugins;
    _ = coding.browser;
    _ = coding.codemode;
    _ = runtime.agent;
    _ = runtime.session;
    _ = runtime.observer;
    _ = runtime.host;
    _ = sdk;
}
