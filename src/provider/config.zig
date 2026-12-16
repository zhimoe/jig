//! Configuration, credentials, and model resolution.
//! Reads `--agent-dir`, `$JIG_AGENT_DIR`, or `~/.jig`; auth is compatible
//! with pi's `auth.json`, mote's `credentials.json`, and env variables.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const json = @import("../support/json.zig");
const util = @import("../support/util.zig");

pub const Wire = enum { completions, anthropic };

pub const ModelPreset = struct {
    id: []const u8,
    context_window: u32 = 128_000,
    max_output: u32 = 16_384,
    reasoning: bool = false,
    vision: bool = false,
    cost_in: f64 = 0,
    cost_out: f64 = 0,
    cost_cache: f64 = 0,
};

pub const ProviderPreset = struct {
    name: []const u8,
    base_url: []const u8,
    wire: Wire = .completions,
    env: []const u8 = "",
    default_model: []const u8,
    models: []const ModelPreset = &.{},
};

pub const presets = [_]ProviderPreset{
    .{
        .name = "deepseek",
        .base_url = "https://api.deepseek.com/v1",
        .wire = .completions,
        .env = "DEEPSEEK_API_KEY",
        .default_model = "deepseek-flash",
        .models = &.{
            .{ .id = "deepseek-flash", .context_window = 1_000_000, .max_output = 65_536, .reasoning = true, .cost_in = 0.30, .cost_out = 1.20, .cost_cache = 0.006 },
            .{ .id = "deepseek-chat", .context_window = 128_000, .max_output = 8_192, .cost_in = 0.27, .cost_out = 1.10, .cost_cache = 0.07 },
            .{ .id = "deepseek-reasoner", .context_window = 128_000, .max_output = 65_536, .reasoning = true, .cost_in = 0.55, .cost_out = 2.19, .cost_cache = 0.14 },
        },
    },
    .{
        .name = "openai",
        .base_url = "https://api.openai.com/v1",
        .env = "OPENAI_API_KEY",
        .default_model = "gpt-5",
        .models = &.{
            .{ .id = "gpt-5", .context_window = 400_000, .max_output = 64_000, .reasoning = true, .vision = true, .cost_in = 1.25, .cost_out = 10.0, .cost_cache = 0.125 },
            .{ .id = "gpt-5-mini", .context_window = 400_000, .max_output = 64_000, .reasoning = true, .vision = true, .cost_in = 0.25, .cost_out = 2.0, .cost_cache = 0.025 },
            .{ .id = "gpt-4.1", .context_window = 1_000_000, .max_output = 32_768, .vision = true, .cost_in = 2.0, .cost_out = 8.0, .cost_cache = 0.5 },
            .{ .id = "o4-mini", .context_window = 200_000, .max_output = 100_000, .reasoning = true, .vision = true, .cost_in = 1.1, .cost_out = 4.4, .cost_cache = 0.275 },
        },
    },
    .{
        .name = "anthropic",
        .base_url = "https://api.anthropic.com",
        .wire = .anthropic,
        .env = "ANTHROPIC_API_KEY",
        .default_model = "claude-sonnet-5-5",
        .models = &.{
            .{ .id = "claude-opus-5-5", .context_window = 200_000, .max_output = 64_000, .reasoning = true, .vision = true, .cost_in = 15.0, .cost_out = 75.0, .cost_cache = 1.5 },
            .{ .id = "claude-sonnet-5-5", .context_window = 200_000, .max_output = 64_000, .reasoning = true, .vision = true, .cost_in = 3.0, .cost_out = 15.0, .cost_cache = 0.3 },
            .{ .id = "claude-haiku-5-5", .context_window = 200_000, .max_output = 32_000, .reasoning = true, .vision = true, .cost_in = 0.8, .cost_out = 4.0, .cost_cache = 0.08 },
        },
    },
    .{
        .name = "openrouter",
        .base_url = "https://openrouter.ai/api/v1",
        .env = "OPENROUTER_API_KEY",
        .default_model = "deepseek/deepseek-chat",
    },
    .{
        .name = "gemini",
        .base_url = "https://generativelanguage.googleapis.com/v1beta/openai",
        .env = "GEMINI_API_KEY",
        .default_model = "gemini-2.5-pro",
        .models = &.{
            .{ .id = "gemini-2.5-pro", .context_window = 1_000_000, .max_output = 65_536, .reasoning = true, .vision = true, .cost_in = 1.25, .cost_out = 10.0, .cost_cache = 0.31 },
            .{ .id = "gemini-2.5-flash", .context_window = 1_000_000, .max_output = 65_536, .reasoning = true, .vision = true, .cost_in = 0.30, .cost_out = 2.50, .cost_cache = 0.075 },
        },
    },
    .{
        .name = "xai",
        .base_url = "https://api.x.ai/v1",
        .env = "XAI_API_KEY",
        .default_model = "grok-4",
    },
    .{
        .name = "groq",
        .base_url = "https://api.groq.com/openai/v1",
        .env = "GROQ_API_KEY",
        .default_model = "llama-3.3-70b-versatile",
    },
};

pub fn preset(name: []const u8) ?ProviderPreset {
    for (presets) |p| if (std.mem.eql(u8, p.name, name)) return p;
    return null;
}

pub fn presetForModel(provider: []const u8, model_id: []const u8) ?ModelPreset {
    const p = preset(provider) orelse return null;
    for (p.models) |m| if (std.mem.eql(u8, m.id, model_id)) return m;
    return null;
}

pub const Model = struct {
    provider: []const u8,
    id: []const u8,
    base_url: []const u8,
    api_key: []const u8 = "",
    wire: Wire = .completions,
    context_window: u32 = 128_000,
    max_output: u32 = 16_384,
    reasoning: bool = false,
    vision: bool = false,
    cost_in: f64 = 0,
    cost_out: f64 = 0,
    cost_cache: f64 = 0,

    pub fn ref(self: Model, a: Allocator) Allocator.Error![]u8 {
        return a.print("{s}/{s}", .{ self.provider, self.id });
    }

    pub fn cost(self: Model, tokens_in: i64, cached: i64, tokens_out: i64) f64 {
        if (self.cost_in == 0 and self.cost_out == 0) return 0;
        const uncached = @max(tokens_in - cached, 0);
        const ci: f64 = @floatFromInt(uncached);
        const cc: f64 = @floatFromInt(@max(cached, 0));
        const co: f64 = @floatFromInt(@max(tokens_out, 0));
        return (ci * self.cost_in + cc * self.cost_cache + co * self.cost_out) / 1_000_000.0;
    }
};

pub const AuthEntry = struct {
    api_key: []const u8 = "",
    base_url: []const u8 = "",
};

pub const Auth = struct {
    entries: std.StringHashMapUnmanaged(AuthEntry) = .empty,
    arena: std.heap.ArenaAllocator,

    pub fn init(gpa: Allocator) Auth {
        return .{ .arena = .init(gpa) };
    }

    pub fn deinit(self: *Auth) void {
        self.arena.deinit();
    }

    pub fn get(self: *const Auth, provider: []const u8) ?AuthEntry {
        return self.entries.get(provider);
    }
};

fn firstNonEmpty(vals: []const []const u8) []const u8 {
    for (vals) |v| if (v.len > 0) return v;
    return "";
}

/// Loads credentials from `auth.json` (pi, mote, or jig shape).
pub fn loadAuth(a: Allocator, io: Io, env: *const std.process.Environ.Map, agent_dir: []const u8) Auth {
    var auth: Auth = .init(a);
    const aa = auth.arena.allocator();
    const auth_path = util.join(aa, &.{ agent_dir, "auth.json" }) catch "";
    const creds_path = util.join(aa, &.{ agent_dir, "credentials.json" }) catch "";
    for ([_][]const u8{ auth_path, creds_path }) |p| {
        if (p.len == 0) continue;
        const raw = util.readFile(aa, io, p, 4 << 20) orelse continue;
        loadAuthText(aa, &auth, raw) catch {};
        break;
    }
    // Provider presets can always get credentials from the environment.
    for (presets) |p| {
        if (p.env.len == 0) continue;
        const key = util.trimSpace(util.getenv(env, p.env));
        if (key.len == 0) continue;
        const gop = auth.entries.getOrPut(aa, p.name) catch continue;
        if (!gop.found_existing) gop.value_ptr.* = .{};
        if (gop.value_ptr.api_key.len == 0) gop.value_ptr.api_key = key;
    }
    return auth;
}

fn loadAuthText(a: Allocator, auth: *Auth, raw: []const u8) !void {
    const v = try json.parse(a, raw);
    if (json.get(v, "providers")) |providers| {
        var it = providers.object.iterator();
        while (it.next()) |e| {
            const name = e.key_ptr.*;
            const val = e.value_ptr.*;
            const entry: AuthEntry = .{
                .api_key = firstNonEmpty(&.{ json.str(val, "api_key"), json.str(val, "key"), json.str(val, "access") }),
                .base_url = json.str(val, "base_url"),
            };
            if (entry.api_key.len > 0 or entry.base_url.len > 0)
                try auth.entries.put(a, name, entry);
        }
        return;
    }
    // Pi auth.json: { "<provider>": { type, key | access, ... } }
    var it = v.object.iterator();
    while (it.next()) |e| {
        const name = e.key_ptr.*;
        const val = e.value_ptr.*;
        if (val != .object) continue;
        const entry: AuthEntry = .{
            .api_key = firstNonEmpty(&.{ json.str(val, "key"), json.str(val, "api_key"), json.str(val, "access"), json.str(val, "token") }),
            .base_url = json.str(val, "base_url"),
        };
        if (entry.api_key.len > 0 or entry.base_url.len > 0)
            try auth.entries.put(a, name, entry);
    }
}

pub const Settings = struct {
    agent_dir: []const u8,
    cwd: []const u8,
    /// CLI overrides, already-resolved strings owned by the caller arena.
    model_ref: []const u8 = "",
    provider: []const u8 = "",
    effort: []const u8 = "high",
    max_tokens: u32 = 0,
    api_key: []const u8 = "",
    base_url: []const u8 = "",
    /// Permission mode: ask, auto, plan, yolo.
    mode: []const u8 = "auto",
    sandbox: []const u8 = "off",
    no_mcp: bool = false,
    no_skills: bool = false,
    no_session: bool = false,
    /// Skip loading workspace context files (AGENTS.md, .jig/AGENTS.md).
    no_context_files: bool = false,
    max_turns: u32 = 80,
    timeout_ms: u32 = 0,
    connect_timeout_ms: u32 = 30_000,
    idle_timeout_ms: u32 = 90_000,
    compact_at_tokens: u32 = 120_000,
    hook_allow_project: bool = false,
    /// Enable the built-in `task` sub-agent tool (off by default: keeps the
    /// default tool surface small and token-efficient).
    subagents: bool = false,
    /// Enable web_fetch/web_search built-ins.
    web_tools: bool = false,
};

pub const ConfigFile = struct {
    model: []const u8 = "",
    provider: []const u8 = "",
    effort: []const u8 = "",
    max_tokens: u32 = 0,
    base_url: []const u8 = "",
};

pub fn loadConfigFile(a: Allocator, io: Io, agent_dir: []const u8) ConfigFile {
    const p = util.join(a, &.{ agent_dir, "config.json" }) catch return .{};
    const raw = util.readFile(a, io, p, 1 << 20) orelse return .{};
    const v = json.parse(a, raw) catch return .{};
    const mt: i64 = json.intOr(v, "max_tokens", 0);
    return .{
        .model = json.str(v, "model"),
        .provider = json.str(v, "provider"),
        .effort = json.str(v, "effort"),
        .max_tokens = if (mt > 0 and mt <= 1_000_000) @intCast(mt) else 0,
        .base_url = json.str(v, "base_url"),
    };
}

pub fn resolveAgentDir(a: Allocator, io: Io, env: *const std.process.Environ.Map, flag: []const u8) Allocator.Error![]const u8 {
    if (flag.len > 0) return util.canonicalPath(a, io, env, util.homeDir(env), flag) catch a.dupe(u8, flag);
    const env_dir = util.getenv(env, "JIG_AGENT_DIR");
    if (env_dir.len > 0) return a.dupe(u8, env_dir);
    return util.join(a, &.{ util.homeDir(env), ".jig" });
}

pub const Resolved = struct {
    model: Model,
    /// Human-readable note when configured credentials are missing.
    auth_missing: bool = false,
};

fn splitRef(ref: []const u8, provider_flag: []const u8) struct { provider: []const u8, id: []const u8 } {
    if (provider_flag.len > 0) {
        if (std.mem.startsWith(u8, ref, provider_flag) and ref.len > provider_flag.len + 1 and ref[provider_flag.len] == '/')
            return .{ .provider = provider_flag, .id = ref[provider_flag.len + 1 ..] };
        return .{ .provider = provider_flag, .id = ref };
    }
    if (std.mem.findScalar(u8, ref, '/')) |i| {
        const p = ref[0..i];
        if (preset(p) != null) return .{ .provider = p, .id = ref[i + 1 ..] };
    }
    return .{ .provider = "", .id = ref };
}

pub fn resolveModel(a: Allocator, env: *const std.process.Environ.Map, auth: *const Auth, cfg: ConfigFile, s: Settings) Allocator.Error!Resolved {
    var ref = firstNonEmpty(&.{ s.model_ref, cfg.model });
    var provider_flag = firstNonEmpty(&.{ s.provider, cfg.provider });
    if (ref.len == 0) {
        // Prefer deepseek when authenticated, otherwise the first authenticated provider.
        if (auth.get("deepseek") != null) {
            ref = "deepseek/deepseek-flash";
        } else {
            for (presets) |p| {
                if (auth.get(p.name) != null) {
                    ref = p.default_model;
                    provider_flag = p.name;
                    break;
                }
            }
            if (ref.len == 0) ref = "deepseek/deepseek-flash";
        }
    }
    var parts = splitRef(ref, provider_flag);
    if (parts.provider.len == 0) {
        // Bare model name: infer provider from its preset table.
        for (presets) |p| {
            for (p.models) |m| if (std.mem.eql(u8, m.id, parts.id)) {
                parts.provider = p.name;
                break;
            };
            if (parts.provider.len > 0) break;
        }
        if (parts.provider.len == 0) parts.provider = "openai";
    }
    const p = preset(parts.provider) orelse ProviderPreset{
        .name = parts.provider,
        .base_url = try a.print("https://api.{s}.com/v1", .{parts.provider}),
        .default_model = parts.id,
    };
    const entry = auth.get(parts.provider);
    const mp = presetForModel(parts.provider, parts.id);
    const base = firstNonEmpty(&.{ s.base_url, if (entry) |e| e.base_url else "", cfg.base_url, p.base_url });
    const key = firstNonEmpty(&.{ s.api_key, if (entry) |e| e.api_key else "", if (p.env.len > 0) util.getenv(env, p.env) else "", util.getenv(env, "JIG_API_KEY") });
    const default_effort_on = mp != null and mp.?.reasoning;
    _ = default_effort_on;
    const resolved_max_out = if (mp) |m| m.max_output else 16_384;
    const max_tokens_override = if (s.max_tokens > 0) s.max_tokens else cfg.max_tokens;
    const vision_env = util.trimSpace(util.getenv(env, "JIG_MODEL_VISION"));
    const vision_cap: bool = if (std.mem.eql(u8, vision_env, "1") or std.ascii.eqlIgnoreCase(vision_env, "true"))
        true
    else if (std.mem.eql(u8, vision_env, "0") or std.ascii.eqlIgnoreCase(vision_env, "false"))
        false
    else if (mp) |m|
        m.vision
    else
        p.wire == .anthropic;

    const model = Model{
        .provider = parts.provider,
        .id = parts.id,
        .base_url = std.mem.trimEnd(u8, base, "/"),
        .api_key = key,
        .wire = p.wire,
        .context_window = if (mp) |m| m.context_window else 128_000,
        .max_output = if (max_tokens_override > 0) max_tokens_override else resolved_max_out,
        .reasoning = if (mp) |m| m.reasoning else true,
        .vision = vision_cap,
        .cost_in = if (mp) |m| m.cost_in else 0,
        .cost_out = if (mp) |m| m.cost_out else 0,
        .cost_cache = if (mp) |m| m.cost_cache else 0,
    };
    return .{ .model = model, .auth_missing = key.len == 0 and !std.mem.startsWith(u8, base, "http://127.0.0.1") and !std.mem.startsWith(u8, base, "http://localhost") };
}

pub fn effectiveEffort(s: Settings, cfg: ConfigFile) []const u8 {
    if (s.effort.len > 0 and !std.mem.eql(u8, s.effort, "high")) return s.effort;
    if (cfg.effort.len > 0) return cfg.effort;
    return if (s.effort.len > 0) s.effort else "high";
}

/// Writes an API key into `<agent_dir>/auth.json` in pi-compatible shape,
/// preserving existing entries and setting 0600 permissions on POSIX.
pub fn saveApiKey(a: Allocator, io: Io, agent_dir: []const u8, provider: []const u8, key: []const u8) !void {
    return saveApiKeyWithBase(a, io, agent_dir, provider, key, "");
}

pub fn saveApiKeyWithBase(a: Allocator, io: Io, agent_dir: []const u8, provider: []const u8, key: []const u8, base_url: []const u8) !void {
    const p = try util.join(a, &.{ agent_dir, "auth.json" });
    var root: json.Value = json.emptyObject();
    if (util.readFile(a, io, p, 1 << 20)) |raw| {
        if (json.parse(a, raw)) |v| {
            if (v == .object) root = v;
        } else |_| {}
    }
    // Keep pi-shaped entries at the top level (flatten a legacy providers map).
    if (json.get(root, "providers")) |provs| {
        root = provs;
    }
    const entry = if (base_url.len > 0)
        try json.object(a, .{ .type = "api_key", .key = key, .base_url = base_url })
    else
        try json.object(a, .{ .type = "api_key", .key = key });
    try root.object.put(a, provider, entry);
    const text = try json.stringifyOpts(a, root, .{ .pretty = true });
    try util.writeFile(io, p, text);
    if (@import("builtin").target.os.tag != .windows) {
        const f = try Io.Dir.cwd().openFile(io, p, .{ .mode = .read_write });
        defer f.close(io);
        f.setPermissions(io, @fromBackingInt(@intCast(0o600))) catch {};
    }
}

/// Removes a stored provider credential from auth.json. Returns true if one was removed.
pub fn removeApiKey(a: Allocator, io: Io, agent_dir: []const u8, provider: []const u8) !bool {
    const p = try util.join(a, &.{ agent_dir, "auth.json" });
    const raw = util.readFile(a, io, p, 1 << 20) orelse return false;
    var root = json.parse(a, raw) catch return false;
    if (root != .object) return false;
    if (json.get(root, "providers")) |provs| {
        if (provs == .object) root = provs;
    }
    const removed = root.object.orderedRemove(provider);
    if (!removed) return false;
    const text = try json.stringifyOpts(a, root, .{ .pretty = true });
    try util.writeFile(io, p, text);
    if (@import("builtin").target.os.tag != .windows) {
        const f = try Io.Dir.cwd().openFile(io, p, .{ .mode = .read_write });
        defer f.close(io);
        f.setPermissions(io, @fromBackingInt(@intCast(0o600))) catch {};
    }
    return true;
}

/// Persists the active provider/model/thinking/base URL chosen by `auth login`
/// into <agent_dir>/config.json, preserving unrelated keys.
pub fn saveLoginConfig(a: Allocator, io: Io, agent_dir: []const u8, provider: []const u8, model_ref: []const u8, effort: []const u8, base_url: []const u8) !void {
    const p = try util.join(a, &.{ agent_dir, "config.json" });
    var root: json.Value = json.emptyObject();
    if (util.readFile(a, io, p, 1 << 20)) |raw| {
        if (json.parse(a, raw)) |v| {
            if (v == .object) root = v;
        } else |_| {}
    }
    if (provider.len > 0) try json.put(a, &root, "provider", .{ .string = provider });
    if (model_ref.len > 0) try json.put(a, &root, "model", .{ .string = model_ref });
    if (effort.len > 0) try json.put(a, &root, "effort", .{ .string = effort });
    if (base_url.len > 0) try json.put(a, &root, "base_url", .{ .string = base_url });
    const text = try json.stringifyOpts(a, root, .{ .pretty = true });
    try util.writeFile(io, p, text);
}

test "resolve deepseek model" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = std.process.Environ.Map.init(a);
    var auth: Auth = .init(std.testing.allocator);
    defer auth.deinit();
    try auth.entries.put(auth.arena.allocator(), "deepseek", .{ .api_key = "sk-test" });
    const r = try resolveModel(a, &env, &auth, .{}, .{ .agent_dir = ".", .cwd = ".", .model_ref = "deepseek/deepseek-flash" });
    try std.testing.expectEqualStrings("deepseek", r.model.provider);
    try std.testing.expectEqualStrings("deepseek-flash", r.model.id);
    try std.testing.expectEqualStrings("https://api.deepseek.com/v1", r.model.base_url);
    try std.testing.expect(!r.auth_missing);
}

test "bare model infers provider" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = std.process.Environ.Map.init(a);
    var auth: Auth = .init(std.testing.allocator);
    defer auth.deinit();
    const r = try resolveModel(a, &env, &auth, .{}, .{ .agent_dir = ".", .cwd = ".", .model_ref = "claude-sonnet-5-5" });
    try std.testing.expectEqualStrings("anthropic", r.model.provider);
    try std.testing.expectEqual(Wire.anthropic, r.model.wire);
}
