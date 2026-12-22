//! Configuration, credentials, and model resolution.
//! Reads `--agent-dir`, `$JIG_AGENT_DIR`, or `~/.jig`; auth is compatible
//! with pi's `auth.json`, mote's `credentials.json`, and env variables.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const json = @import("../support/json.zig");
const util = @import("../support/util.zig");
const http_mod = @import("http.zig");

pub const Wire = enum { completions, anthropic, responses };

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

const openai_models = [_]ModelPreset{
    .{ .id = "gpt-5", .context_window = 400_000, .max_output = 64_000, .reasoning = true, .vision = true, .cost_in = 1.25, .cost_out = 10.0, .cost_cache = 0.125 },
    .{ .id = "gpt-5-mini", .context_window = 400_000, .max_output = 64_000, .reasoning = true, .vision = true, .cost_in = 0.25, .cost_out = 2.0, .cost_cache = 0.025 },
    .{ .id = "gpt-4.1", .context_window = 1_000_000, .max_output = 32_768, .vision = true, .cost_in = 2.0, .cost_out = 8.0, .cost_cache = 0.5 },
    .{ .id = "o4-mini", .context_window = 200_000, .max_output = 100_000, .reasoning = true, .vision = true, .cost_in = 1.1, .cost_out = 4.4, .cost_cache = 0.275 },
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
        .models = &openai_models,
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
};

pub fn preset(name: []const u8) ?ProviderPreset {
    for (presets) |p| if (std.mem.eql(u8, p.name, name)) return p;
    return null;
}

/// Parses user-facing wire names (case-insensitive).
pub fn parseWire(s: []const u8) ?Wire {
    if (std.ascii.eqlIgnoreCase(s, "completions") or std.ascii.eqlIgnoreCase(s, "chat") or
        std.ascii.eqlIgnoreCase(s, "chat_completions") or std.ascii.eqlIgnoreCase(s, "openai-compatible"))
        return .completions;
    if (std.ascii.eqlIgnoreCase(s, "anthropic") or std.ascii.eqlIgnoreCase(s, "messages"))
        return .anthropic;
    if (std.ascii.eqlIgnoreCase(s, "responses") or std.ascii.eqlIgnoreCase(s, "openai-responses"))
        return .responses;
    return null;
}

pub fn wireName(w: Wire) []const u8 {
    return switch (w) {
        .completions => "completions",
        .anthropic => "anthropic",
        .responses => "responses",
    };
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
    refresh_token: []const u8 = "",
    expires_at_ms: i64 = 0,
    token_url: []const u8 = "",
    client_id: []const u8 = "",
    client_secret: []const u8 = "",
    scope: []const u8 = "",
};

pub const OAuthCredentials = struct {
    access_token: []const u8,
    refresh_token: []const u8 = "",
    expires_at_ms: i64 = 0,
    token_url: []const u8 = "",
    client_id: []const u8 = "",
    client_secret: []const u8 = "",
    scope: []const u8 = "",
    base_url: []const u8 = "",
};

fn formEncode(a: Allocator, s: []const u8) Allocator.Error![]const u8 {
    const hex = "0123456789ABCDEF";
    var out: std.ArrayList(u8) = .empty;
    for (s) |c| {
        if (std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.' or c == '~') {
            try out.append(a, c);
        } else if (c == ' ') {
            try out.append(a, '+');
        } else {
            try out.append(a, '%');
            try out.append(a, hex[c >> 4]);
            try out.append(a, hex[c & 0x0f]);
        }
    }
    return out.toOwnedSlice(a);
}

fn parseAuthEntry(val: json.Value) AuthEntry {
    return .{
        .api_key = firstNonEmpty(&.{ json.str(val, "key"), json.str(val, "api_key"), json.str(val, "access"), json.str(val, "token") }),
        .base_url = json.str(val, "base_url"),
        .refresh_token = firstNonEmpty(&.{ json.str(val, "refresh_token"), json.str(val, "refresh") }),
        .expires_at_ms = json.intOr(val, "expires_at_ms", json.intOr(val, "expires", 0)),
        .token_url = json.str(val, "token_url"),
        .client_id = json.str(val, "client_id"),
        .client_secret = json.str(val, "client_secret"),
        .scope = json.str(val, "scope"),
    };
}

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
    // Refresh expired OAuth access tokens (generic device/refresh flow).
    {
        var rit = auth.entries.iterator();
        const now_ms = @divTrunc(util.nowNs(io), 1_000_000);
        while (rit.next()) |e| {
            const en = e.value_ptr;
            if (en.expires_at_ms == 0 or en.expires_at_ms > now_ms + 60_000) continue;
            if (refreshOAuthEntry(aa, io, env, en)) {
                saveOAuthCredentials(aa, io, agent_dir, e.key_ptr.*, .{
                    .access_token = en.api_key,
                    .refresh_token = en.refresh_token,
                    .expires_at_ms = en.expires_at_ms,
                    .token_url = en.token_url,
                    .client_id = en.client_id,
                    .client_secret = en.client_secret,
                    .scope = en.scope,
                    .base_url = en.base_url,
                }) catch {};
            }
        }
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
            const name = std.ascii.allocLowerString(a, e.key_ptr.*) catch e.key_ptr.*;
            const val = e.value_ptr.*;
            const entry = parseAuthEntry(val);
            if (entry.api_key.len > 0 or entry.base_url.len > 0 or entry.refresh_token.len > 0)
                try auth.entries.put(a, name, entry);
        }
        return;
    }
    // Pi auth.json: { "<provider>": { type, key | access, ... } }
    var it = v.object.iterator();
    while (it.next()) |e| {
        const name = std.ascii.allocLowerString(a, e.key_ptr.*) catch e.key_ptr.*;
        const val = e.value_ptr.*;
        if (val != .object) continue;
        const entry = parseAuthEntry(val);
        if (entry.api_key.len > 0 or entry.base_url.len > 0 or entry.refresh_token.len > 0)
            try auth.entries.put(a, name, entry);
    }
}

fn refreshOAuthEntry(a: Allocator, io: Io, env: *const std.process.Environ.Map, en: *AuthEntry) bool {
    if (en.refresh_token.len == 0 or en.token_url.len == 0 or en.client_id.len == 0) return false;
    var tmp: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer tmp.deinit();
    const ta = tmp.allocator();
    var form: std.ArrayList(u8) = .empty;
    const rid = formEncode(ta, en.refresh_token) catch return false;
    const cid = formEncode(ta, en.client_id) catch return false;
    form.print(ta, "grant_type=refresh_token&refresh_token={s}&client_id={s}", .{ rid, cid }) catch return false;
    if (en.client_secret.len > 0) {
        const sec = formEncode(ta, en.client_secret) catch return false;
        form.print(ta, "&client_secret={s}", .{sec}) catch return false;
    }
    if (en.scope.len > 0) {
        const sc = formEncode(ta, en.scope) catch return false;
        form.print(ta, "&scope={s}", .{sc}) catch return false;
    }
    var http = http_mod.Http.init(io, ta);
    defer http.deinit();
    http.loadEnvProxies(env);
    const fetched = http.fetch(ta, .POST, en.token_url, &.{
        .{ .name = "accept", .value = "application/json" },
        .{ .name = "content-type", .value = "application/x-www-form-urlencoded" },
    }, form.items, 1 << 20);
    if (fetched.err.len > 0 or fetched.status < 200 or fetched.status >= 300) return false;
    const body = json.parse(ta, fetched.body) catch return false;
    const token = json.str(body, "access_token");
    if (token.len == 0) return false;
    en.api_key = a.dupe(u8, token) catch return false;
    const new_refresh = json.str(body, "refresh_token");
    if (new_refresh.len > 0) en.refresh_token = a.dupe(u8, new_refresh) catch en.refresh_token;
    if (json.intOr(body, "expires_in", 0) > 0) {
        const now_ms = @divTrunc(util.nowNs(io), 1_000_000);
        en.expires_at_ms = now_ms + json.intOr(body, "expires_in", 0) * 1000;
    } else {
        en.expires_at_ms = 0;
    }
    return true;
}

pub const Settings = struct {
    agent_dir: []const u8,
    cwd: []const u8,
    /// CLI overrides, already-resolved strings owned by the caller arena.
    model_ref: []const u8 = "",
    provider: []const u8 = "",
    /// True when model/provider came from an explicit flag/request rather than
    /// a default; explicit values beat restored session settings.
    model_explicit: bool = false,
    effort: []const u8 = "high",
    /// True when effort was explicitly supplied (e.g. `--thinking`).
    effort_explicit: bool = false,
    max_tokens: u32 = 0,
    api_key: []const u8 = "",
    base_url: []const u8 = "",
    /// Optional CLI wire override (`--wire`).
    wire: ?Wire = null,
    /// Permission mode: auto (safe autonomous) or yolo (full access with hard denials).
    mode: []const u8 = "auto",
    /// True when mode was explicitly supplied (e.g. `--permission`/`--yolo`).
    mode_explicit: bool = false,
    /// Completion condition verified before a turn may finish.
    goal: []const u8 = "",
    /// True when goal was explicitly supplied (e.g. `--goal`).
    goal_explicit: bool = false,
    /// Read-only sub-agent/explore profile: state-changing tools are denied.
    read_only: bool = false,
    sandbox: []const u8 = "off",
    /// Sandbox network policy: ""/"auto" (read-only denies, workspace-write allows), "on", or "off".
    sandbox_net: []const u8 = "",
    no_mcp: bool = false,
    no_skills: bool = false,
    no_session: bool = false,
    /// Skip loading workspace context files (AGENTS.md, .jig/AGENTS.md).
    no_context_files: bool = false,
    max_turns: u32 = 80,
    /// Stop mid-run when cumulative model cost exceeds this USD budget (0 = off).
    max_cost: f64 = 0,
    timeout_ms: u32 = 0,
    connect_timeout_ms: u32 = 30_000,
    idle_timeout_ms: u32 = 90_000,
    /// Explicit token threshold for context compaction (0 = automatic 75% of model context_window).
    compact_at_tokens: u32 = 0,
    hook_allow_project: bool = false,
    /// Skip loading JS/TS plugins from `<agent_dir>/plugins`.
    no_plugins: bool = false,
    /// Enable the built-in `task` sub-agent tool (off by default: keeps the
    /// default tool surface small and token-efficient).
    subagents: bool = false,
    /// Enable web_fetch/web_search built-ins.
    web_tools: bool = false,
    /// Enable the built-in browser automation tool (headless Chrome via CDP).
    browser_tools: bool = false,
    /// Enable the sandboxed JavaScript `codemode` orchestration tool (Node --permission).
    codemode: bool = false,
};

/// Per-provider settings under `providers.<name>` in config.json. Presets can
/// be overridden and new providers defined with any wire adapter.
pub const ProviderConfig = struct {
    base_url: []const u8 = "",
    wire: ?Wire = null,
    model: []const u8 = "",
    context_window: u32 = 0,
    max_output: u32 = 0,
    reasoning: ?bool = null,
    vision: ?bool = null,
    api_key: []const u8 = "",
    env: []const u8 = "",
};

pub const ConfigFile = struct {
    model: []const u8 = "",
    provider: []const u8 = "",
    effort: []const u8 = "",
    max_tokens: u32 = 0,
    base_url: []const u8 = "",
    /// Fallbacks for the active provider (or manual single-provider configs).
    api_key: []const u8 = "",
    wire: ?Wire = null,
    context_window: u32 = 0,
    max_output: u32 = 0,
    reasoning: ?bool = null,
    vision: ?bool = null,
    providers: std.StringHashMapUnmanaged(ProviderConfig) = .empty,
};

fn capU32(v: i64, max: i64) u32 {
    if (v <= 0 or v > max) return 0;
    return @intCast(v);
}

fn optionalBool(v: json.Value, key: []const u8) ?bool {
    const x = json.get(v, key) orelse return null;
    return switch (x) {
        .bool => |b| b,
        else => null,
    };
}

fn wireValue(v: json.Value, keys: []const []const u8) ?Wire {
    for (keys) |key| {
        if (json.get(v, key)) |x| {
            if (json.asStr(x)) |s| {
                if (parseWire(util.trimSpace(s))) |w| return w;
            }
        }
    }
    return null;
}

fn parseProviderConfig(v: json.Value) ProviderConfig {
    return .{
        .base_url = firstNonEmpty(&.{ json.str(v, "base_url"), json.str(v, "baseUrl") }),
        .wire = wireValue(v, &.{ "wire", "api", "api_format" }),
        .model = firstNonEmpty(&.{ json.str(v, "model"), json.str(v, "model_id"), json.str(v, "default_model") }),
        .context_window = capU32(json.intOr(v, "context_window", 0), 10_000_000),
        .max_output = capU32(json.intOr(v, "max_output", 0), 1_000_000),
        .reasoning = optionalBool(v, "reasoning"),
        .vision = optionalBool(v, "vision"),
        .api_key = firstNonEmpty(&.{ json.str(v, "api_key"), json.str(v, "key") }),
        .env = json.str(v, "env"),
    };
}

pub fn loadConfigFile(a: Allocator, io: Io, agent_dir: []const u8) ConfigFile {
    const p = util.join(a, &.{ agent_dir, "config.json" }) catch return .{};
    const raw = util.readFile(a, io, p, 1 << 20) orelse return .{};
    const v = json.parse(a, raw) catch return .{};
    const mt: i64 = json.intOr(v, "max_tokens", 0);
    var cfg: ConfigFile = .{
        .model = json.str(v, "model"),
        .provider = json.str(v, "provider"),
        .effort = json.str(v, "effort"),
        .max_tokens = capU32(mt, 1_000_000),
        .base_url = json.str(v, "base_url"),
        .api_key = firstNonEmpty(&.{ json.str(v, "api_key"), json.str(v, "key") }),
        .wire = wireValue(v, &.{ "wire", "api", "api_format" }),
        .context_window = capU32(json.intOr(v, "context_window", 0), 10_000_000),
        .max_output = capU32(json.intOr(v, "max_output", 0), 1_000_000),
        .reasoning = optionalBool(v, "reasoning"),
        .vision = optionalBool(v, "vision"),
    };
    if (json.get(v, "providers")) |provs| {
        if (provs == .object) {
            var it = provs.object.iterator();
            while (it.next()) |e| {
                if (e.value_ptr.* != .object) continue;
                const key = std.ascii.allocLowerString(a, e.key_ptr.*) catch e.key_ptr.*;
                cfg.providers.put(a, key, parseProviderConfig(e.value_ptr.*)) catch {};
            }
        }
    }
    return cfg;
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

fn hasKnownProviderPrefix(a: Allocator, ref: []const u8, cfg: ConfigFile) bool {
    const i = std.mem.findScalar(u8, ref, '/') orelse return false;
    const p = std.ascii.allocLowerString(a, ref[0..i]) catch ref[0..i];
    return preset(p) != null or cfg.providers.get(p) != null;
}

fn splitRef(a: Allocator, ref: []const u8, provider_flag: []const u8, cfg: ConfigFile) struct { provider: []const u8, id: []const u8 } {
    if (provider_flag.len > 0) {
        if (std.mem.startsWith(u8, ref, provider_flag) and ref.len > provider_flag.len + 1 and ref[provider_flag.len] == '/')
            return .{ .provider = provider_flag, .id = ref[provider_flag.len + 1 ..] };
        return .{ .provider = provider_flag, .id = ref };
    }
    if (std.mem.findScalar(u8, ref, '/')) |i| {
        const p = ref[0..i];
        const pl = std.ascii.allocLowerString(a, p) catch p;
        if (preset(pl) != null or cfg.providers.get(pl) != null) return .{ .provider = pl, .id = ref[i + 1 ..] };
    }
    return .{ .provider = "", .id = ref };
}

pub fn resolveModel(a: Allocator, env: *const std.process.Environ.Map, auth: *const Auth, cfg: ConfigFile, s: Settings) Allocator.Error!Resolved {
    var ref = firstNonEmpty(&.{ s.model_ref, cfg.model });
    var provider_flag = s.provider;
    if (provider_flag.len == 0 and cfg.provider.len > 0 and (s.model_ref.len == 0 or !hasKnownProviderPrefix(a, s.model_ref, cfg))) {
        provider_flag = cfg.provider;
    }
    provider_flag = std.ascii.allocLowerString(a, provider_flag) catch provider_flag;

    if (ref.len == 0 and provider_flag.len > 0) {
        if (cfg.providers.get(provider_flag)) |c| {
            if (c.model.len > 0) ref = c.model;
        }
        if (ref.len == 0) {
            if (preset(provider_flag)) |pp| ref = pp.default_model;
        }
    }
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
            if (ref.len == 0) {
                var pit = cfg.providers.iterator();
                while (pit.next()) |e| {
                    const c = e.value_ptr.*;
                    if (c.model.len == 0) continue;
                    const has_cred = auth.get(e.key_ptr.*) != null or c.api_key.len > 0 or
                        (c.env.len > 0 and util.trimSpace(util.getenv(env, c.env)).len > 0);
                    if (!has_cred) continue;
                    ref = c.model;
                    provider_flag = e.key_ptr.*;
                    break;
                }
            }
            if (ref.len == 0) ref = "deepseek/deepseek-flash";
        }
    }
    var parts = splitRef(a, ref, provider_flag, cfg);
    if (parts.provider.len == 0) {
        // Bare model name: infer provider from its preset table, then custom providers.
        for (presets) |p| {
            for (p.models) |m| if (std.mem.eql(u8, m.id, parts.id)) {
                parts.provider = p.name;
                break;
            };
            if (parts.provider.len > 0) break;
        }
        if (parts.provider.len == 0) {
            var pit = cfg.providers.iterator();
            while (pit.next()) |e| {
                if (std.mem.eql(u8, e.value_ptr.model, parts.id)) {
                    parts.provider = e.key_ptr.*;
                    break;
                }
            }
        }
        if (parts.provider.len == 0) parts.provider = "openai";
    }
    parts.provider = std.ascii.allocLowerString(a, parts.provider) catch parts.provider;
    const p_opt = preset(parts.provider);
    const pc_opt = cfg.providers.get(parts.provider);
    const p = p_opt orelse ProviderPreset{
        .name = parts.provider,
        .base_url = try a.print("https://api.{s}.com/v1", .{parts.provider}),
        .default_model = parts.id,
    };
    const entry = auth.get(parts.provider);
    const mp = presetForModel(parts.provider, parts.id);
    const active_top = cfg.provider.len == 0 or std.ascii.eqlIgnoreCase(cfg.provider, parts.provider);
    var custom_base: []const u8 = "";
    var custom_key: []const u8 = "";
    var custom_env_key: []const u8 = "";
    if (pc_opt) |c| {
        custom_base = c.base_url;
        custom_key = c.api_key;
        if (c.env.len > 0) custom_env_key = util.trimSpace(util.getenv(env, c.env));
    }
    const base = firstNonEmpty(&.{
        s.base_url,
        if (entry) |e| e.base_url else "",
        if (active_top) cfg.base_url else "",
        custom_base,
        p.base_url,
    });
    const key = firstNonEmpty(&.{
        s.api_key,
        if (entry) |e| e.api_key else "",
        custom_key,
        if (active_top) cfg.api_key else "",
        custom_env_key,
        if (p.env.len > 0) util.trimSpace(util.getenv(env, p.env)) else "",
        util.trimSpace(util.getenv(env, "JIG_API_KEY")),
    });
    const wire: Wire = blk: {
        if (s.wire) |w| break :blk w;
        if (active_top) {
            if (cfg.wire) |w| break :blk w;
        }
        if (pc_opt) |c| {
            if (c.wire) |w| break :blk w;
        }
        break :blk p.wire;
    };
    const max_tokens_override = if (s.max_tokens > 0) s.max_tokens else cfg.max_tokens;
    const resolved_max_out: u32 = blk: {
        if (max_tokens_override > 0) break :blk max_tokens_override;
        if (active_top and cfg.max_output > 0) break :blk cfg.max_output;
        if (pc_opt) |c| {
            if (c.max_output > 0) break :blk c.max_output;
        }
        if (mp) |m| break :blk m.max_output;
        break :blk 16_384;
    };
    const context_window: u32 = blk: {
        if (active_top and cfg.context_window > 0) break :blk cfg.context_window;
        if (pc_opt) |c| {
            if (c.context_window > 0) break :blk c.context_window;
        }
        if (mp) |m| break :blk m.context_window;
        break :blk 128_000;
    };
    const reasoning: bool = blk: {
        if (active_top) {
            if (cfg.reasoning) |v| break :blk v;
        }
        if (pc_opt) |c| {
            if (c.reasoning) |v| break :blk v;
        }
        if (mp) |m| break :blk m.reasoning;
        break :blk true;
    };
    const vision_setting: ?bool = blk: {
        if (active_top) {
            if (cfg.vision) |v| break :blk v;
        }
        if (pc_opt) |c| {
            if (c.vision) |v| break :blk v;
        }
        break :blk null;
    };
    const vision_env = util.trimSpace(util.getenv(env, "JIG_MODEL_VISION"));
    const vision_cap: bool = if (std.mem.eql(u8, vision_env, "1") or std.ascii.eqlIgnoreCase(vision_env, "true"))
        true
    else if (std.mem.eql(u8, vision_env, "0") or std.ascii.eqlIgnoreCase(vision_env, "false"))
        false
    else if (vision_setting) |v|
        v
    else if (mp) |m|
        m.vision
    else
        wire == .anthropic or wire == .responses;

    const model = Model{
        .provider = parts.provider,
        .id = parts.id,
        .base_url = std.mem.trimEnd(u8, base, "/"),
        .api_key = key,
        .wire = wire,
        .context_window = context_window,
        .max_output = resolved_max_out,
        .reasoning = reasoning,
        .vision = vision_cap,
        .cost_in = if (mp) |m| m.cost_in else 0,
        .cost_out = if (mp) |m| m.cost_out else 0,
        .cost_cache = if (mp) |m| m.cost_cache else 0,
    };
    return .{ .model = model, .auth_missing = authMissing(model) };
}

/// Removes built-in and configured custom-provider API key variables from a
/// child process environment.
pub fn stripProviderEnv(env: *std.process.Environ.Map, cfg: ConfigFile) void {
    for ([_][]const u8{ "DEEPSEEK_API_KEY", "OPENAI_API_KEY", "ANTHROPIC_API_KEY", "OPENROUTER_API_KEY", "GEMINI_API_KEY", "XAI_API_KEY", "GROQ_API_KEY", "JIG_API_KEY" }) |n| {
        _ = env.swapRemove(n);
    }
    var it = cfg.providers.iterator();
    while (it.next()) |e| {
        if (e.value_ptr.env.len > 0) _ = env.swapRemove(e.value_ptr.env);
    }
}

pub fn effectiveEffort(s: Settings, cfg: ConfigFile) []const u8 {
    if (s.effort.len > 0 and !std.mem.eql(u8, s.effort, "high")) return s.effort;
    if (cfg.effort.len > 0) return cfg.effort;
    return if (s.effort.len > 0) s.effort else "high";
}

fn isLoopbackBase(base: []const u8) bool {
    return std.mem.startsWith(u8, base, "http://127.0.0.1") or
        std.mem.startsWith(u8, base, "http://localhost") or
        std.mem.startsWith(u8, base, "http://[::1]");
}

/// True when the resolved model has no usable credential and cannot fall back
/// to an unauthenticated loopback endpoint.
pub fn authMissing(model: Model) bool {
    return model.api_key.len == 0 and !isLoopbackBase(model.base_url);
}

/// Human-readable missing-credential error shared by all frontends.
pub fn missingAuthMessage(a: Allocator, provider: []const u8) Allocator.Error![]u8 {
    return a.print("no API key configured for provider '{s}'. Set the provider environment variable or run `jig login {s}`.", .{ provider, provider });
}

/// Lists sorted provider names with credentials stored in <agent_dir>/auth.json
/// (environment variables and config.json keys are not included).
pub fn storedAuthProviders(a: Allocator, io: Io, agent_dir: []const u8) ![][]const u8 {
    const p = try util.join(a, &.{ agent_dir, "auth.json" });
    const raw = util.readFile(a, io, p, 1 << 20) orelse return &.{};
    const v = json.parse(a, raw) catch return &.{};
    if (v != .object) return &.{};
    const root = if (json.get(v, "providers")) |provs| (if (provs == .object) provs else v) else v;
    var out: std.ArrayList([]const u8) = .empty;
    var it = root.object.iterator();
    while (it.next()) |e| {
        const val = e.value_ptr.*;
        if (val != .object) continue;
        const entry = parseAuthEntry(val);
        if (entry.api_key.len == 0 and entry.base_url.len == 0 and entry.refresh_token.len == 0) continue;
        const name = std.ascii.allocLowerString(a, e.key_ptr.*) catch e.key_ptr.*;
        var dup = false;
        for (out.items) |existing| {
            if (std.mem.eql(u8, existing, name)) {
                dup = true;
                break;
            }
        }
        if (!dup) try out.append(a, name);
    }
    std.mem.sort([]const u8, out.items, {}, struct {
        fn less(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.less);
    return out.items;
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

/// Writes an OAuth credential entry (access + refresh metadata) into auth.json (0600).
pub fn saveOAuthCredentials(a: Allocator, io: Io, agent_dir: []const u8, provider: []const u8, creds: OAuthCredentials) !void {
    const p = try util.join(a, &.{ agent_dir, "auth.json" });
    var root: json.Value = json.emptyObject();
    if (util.readFile(a, io, p, 1 << 20)) |raw| {
        if (json.parse(a, raw)) |v| {
            if (v == .object) root = v;
        } else |_| {}
    }
    if (json.get(root, "providers")) |provs| {
        root = provs;
    }
    var obj = json.emptyObject();
    try json.put(a, &obj, "type", .{ .string = "oauth" });
    try json.put(a, &obj, "key", .{ .string = creds.access_token });
    try json.put(a, &obj, "access", .{ .string = creds.access_token });
    if (creds.refresh_token.len > 0) try json.put(a, &obj, "refresh", .{ .string = creds.refresh_token });
    if (creds.expires_at_ms > 0) try json.put(a, &obj, "expires", .{ .integer = creds.expires_at_ms });
    if (creds.token_url.len > 0) try json.put(a, &obj, "token_url", .{ .string = creds.token_url });
    if (creds.client_id.len > 0) try json.put(a, &obj, "client_id", .{ .string = creds.client_id });
    if (creds.client_secret.len > 0) try json.put(a, &obj, "client_secret", .{ .string = creds.client_secret });
    if (creds.scope.len > 0) try json.put(a, &obj, "scope", .{ .string = creds.scope });
    if (creds.base_url.len > 0) try json.put(a, &obj, "base_url", .{ .string = creds.base_url });
    try root.object.put(a, provider, obj);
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

/// Persists the active provider/model/thinking/base URL/wire chosen by
/// `jig login` into <agent_dir>/config.json, preserving unrelated keys.
/// Custom providers (and preset wire overrides) are stored under `providers`.
pub fn saveLoginConfig(a: Allocator, io: Io, agent_dir: []const u8, provider: []const u8, model_ref: []const u8, effort: []const u8, base_url: []const u8, wire: ?Wire) !void {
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

    const is_custom = preset(provider) == null;
    if (provider.len > 0 and (is_custom or wire != null)) {
        var provs = json.emptyObject();
        if (json.get(root, "providers")) |pv| {
            if (pv == .object) {
                var it = pv.object.iterator();
                while (it.next()) |e| try provs.object.put(a, e.key_ptr.*, e.value_ptr.*);
            }
        }
        var entry = json.emptyObject();
        if (json.get(provs, provider)) |ev| {
            if (ev == .object) {
                var it = ev.object.iterator();
                while (it.next()) |e| try entry.object.put(a, e.key_ptr.*, e.value_ptr.*);
            }
        }
        if (base_url.len > 0) try json.put(a, &entry, "base_url", .{ .string = base_url });
        var model_id = model_ref;
        if (model_id.len > provider.len and std.mem.startsWith(u8, model_id, provider) and model_id[provider.len] == '/') {
            model_id = model_id[provider.len + 1 ..];
        }
        if (is_custom and model_id.len > 0) try json.put(a, &entry, "model", .{ .string = model_id });
        if (wire) |w| try json.put(a, &entry, "wire", .{ .string = wireName(w) });
        try provs.object.put(a, provider, entry);
        try json.put(a, &root, "providers", provs);
    }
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

test "preset providers are openai, deepseek, anthropic" {
    try std.testing.expectEqual(@as(usize, 3), presets.len);
    try std.testing.expect(preset("openai") != null);
    try std.testing.expect(preset("deepseek") != null);
    try std.testing.expect(preset("anthropic") != null);
    try std.testing.expect(preset("openrouter") == null);
    try std.testing.expect(preset("gemini") == null);
}

test "custom provider config resolves base url, wire, model, and metadata" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = std.process.Environ.Map.init(a);
    var auth: Auth = .init(std.testing.allocator);
    defer auth.deinit();
    try auth.entries.put(auth.arena.allocator(), "moonshot", .{ .api_key = "sk-custom" });
    var cfg: ConfigFile = .{
        .provider = "moonshot",
        .model = "moonshot/kimi-k2",
    };
    try cfg.providers.put(a, "moonshot", .{
        .base_url = "https://api.moonshot.cn/v1",
        .wire = .responses,
        .model = "kimi-k2",
        .context_window = 256_000,
        .max_output = 8_192,
        .reasoning = true,
        .vision = false,
    });
    const r = try resolveModel(a, &env, &auth, cfg, .{ .agent_dir = ".", .cwd = "." });
    try std.testing.expectEqualStrings("moonshot", r.model.provider);
    try std.testing.expectEqualStrings("kimi-k2", r.model.id);
    try std.testing.expectEqualStrings("https://api.moonshot.cn/v1", r.model.base_url);
    try std.testing.expectEqualStrings("sk-custom", r.model.api_key);
    try std.testing.expectEqual(Wire.responses, r.model.wire);
    try std.testing.expectEqual(@as(u32, 256_000), r.model.context_window);
    try std.testing.expectEqual(@as(u32, 8_192), r.model.max_output);
    try std.testing.expect(r.model.reasoning);
    try std.testing.expect(!r.model.vision);
    try std.testing.expect(!r.auth_missing);
}

test "config.json custom provider persists through login helpers" {
    const gpa = std.testing.allocator;
    var threaded: Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);

    try saveLoginConfig(a, io, dir, "moonshot", "moonshot/kimi-k2", "high", "https://api.moonshot.cn/v1", .completions);
    const cfg = loadConfigFile(a, io, dir);
    try std.testing.expectEqualStrings("moonshot", cfg.provider);
    try std.testing.expectEqualStrings("moonshot/kimi-k2", cfg.model);
    const pc = cfg.providers.get("moonshot") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("https://api.moonshot.cn/v1", pc.base_url);
    try std.testing.expectEqualStrings("kimi-k2", pc.model);
    try std.testing.expectEqual(Wire.completions, pc.wire.?);

    // Hand-edited metadata and wire fields are parsed too.
    try util.writeFile(io, try util.join(a, &.{ dir, "config.json" }),
        \\{"provider":"local","model":"local/llama","providers":{
        \\  "local":{"base_url":"http://127.0.0.1:8000/v1","model":"llama",
        \\           "wire":"anthropic","context_window":32768,"max_output":4096,
        \\           "reasoning":false,"vision":true,"api_key":"k","env":"LOCAL_KEY"}}}
    );
    const cfg2 = loadConfigFile(a, io, dir);
    const lc = cfg2.providers.get("local") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("llama", lc.model);
    try std.testing.expectEqual(Wire.anthropic, lc.wire.?);
    try std.testing.expectEqual(@as(u32, 32768), lc.context_window);
    try std.testing.expectEqual(@as(u32, 4096), lc.max_output);
    try std.testing.expect(!lc.reasoning.?);
    try std.testing.expect(lc.vision.?);
    try std.testing.expectEqualStrings("k", lc.api_key);
    try std.testing.expectEqualStrings("LOCAL_KEY", lc.env);
}

test "parseWire accepts aliases" {
    try std.testing.expectEqual(Wire.completions, parseWire("chat").?);
    try std.testing.expectEqual(Wire.completions, parseWire("OpenAI-compatible").?);
    try std.testing.expectEqual(Wire.anthropic, parseWire("messages").?);
    try std.testing.expectEqual(Wire.responses, parseWire("responses").?);
    try std.testing.expect(parseWire("bogus") == null);
}
