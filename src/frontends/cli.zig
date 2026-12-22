//! Command-line interface: headless run, JSON/JSONL output, auth, doctor,
//! mcp/skills inspection, and dispatchers for TUI/server/RPC/ACP modes.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const json = @import("../support/json.zig");
const util = @import("../support/util.zig");
const config = @import("../provider/config.zig");
const provider_mod = @import("../provider/provider.zig");
const http_mod = @import("../provider/http.zig");
const agent_mod = @import("../agent/agent.zig");
const host_mod = @import("../agent/host.zig");
const observer_mod = @import("../agent/observer.zig");
const policy_mod = @import("../coding/policy.zig");
const skills_mod = @import("../coding/skills.zig");
const mcp_mod = @import("../coding/mcp.zig");
const Cancel = @import("../support/cancel.zig").Cancel;
const version = @import("build_options").version;

pub const help_text =
    \\jig — fast, native coding agent (Zig 0.17.1)
    \\
    \\Usage:
    \\  jig [options] [prompt...]           Start interactive TUI, or run one prompt
    \\  jig -p "prompt" [options]           One-shot headless run (text output)
    \\  jig serve [options]                 HTTP API + SSE + embedded Web UI
    \\  jig login [provider]                Save a provider API key (alias: jig auth login)
    \\  jig auth <logout|check|status|list>  Manage provider credentials
    \\  jig doctor [options]                Diagnose config, auth, model, skills, MCP, audit
    \\  jig mcp list | jig skills list      Inspect configured MCP servers and skills
    \\  jig sessions list                   List saved sessions
    \\  jig audit verify [path]             Verify the SHA-256 audit hash chain
    \\  jig --mode rpc | --rpc              Bidirectional JSONL RPC over stdio
    \\  jig --acp                           Agent Client Protocol v1 over stdio
    \\  jig help [command]                  Show global or per-command help
    \\  jig -V, --version | --help
    \\
    \\Core options:
    \\  -p, --print <text>        Prompt (also accepted as positional arguments)
    \\      --image <path>        Attach an image file (PNG/JPEG/GIF/WebP, max 5 MiB, repeatable up to 4)
    \\  -m, --model <ref>         Model as provider/model or a known model name
    \\      --provider <name>     deepseek, openai, anthropic, or a custom provider
    \\      --wire <wire>         completions | anthropic | responses (wire adapter override)
    \\      --thinking <level>    off, minimal, low, medium, high, xhigh, max (default high)
    \\                            alias: --effort
    \\      --agent-dir <dir>     Config, auth, skills, MCP, sessions and audit directory
    \\      --mode <mode>         text | json | rpc | acp   (json = JSONL events)
    \\      --output-format <f>   text | json | stream-json
    \\      --json                Print a single JSON result object
    \\      --output-schema <f>   Validate final JSON output against a JSON Schema subset
    \\      --output-file <f>     Write final text (or JSON) to a file
    \\      --max-turns <n>       Maximum model steps per turn (default 100)
    \\      --max-cost <usd>      Stop the run before further tool calls when cost exceeds this budget; exit non-zero
    \\      --timeout <sec>       Overall run timeout in seconds
    \\      --goal <condition>    Verify the final answer against a condition before finishing
    \\      --api-key <key>       Override provider API key
    \\      --base-url <url>      Override provider base URL
    \\      --list-models         List built-in and custom provider models and exit
    \\
    \\Safety and tools:
    \\      --permission <mode>   auto | yolo (default auto)
    \\                            auto: safe autonomous (denies outside-workspace writes,
    \\                            privileged commands, protected paths, dangerous commands)
    \\                            yolo: full access, hard safety denials still apply
    \\      --yolo                Full-access yolo mode (alias: --full-access)
    \\      --sandbox <mode>      off | read-only | workspace-write
    \\      --sandbox-net <mode>  on | off | auto (default: read-only blocks network, workspace-write allows it)
    \\                            default: workspace-write in auto when an OS backend exists, off in yolo
    \\      --no-mcp              Do not load MCP servers from mcp.json (alias: --no-extensions)
    \\      --no-skills           Do not load skills
    \\      --no-plugins          Do not load JS/TS plugins from <agent-dir>/plugins
    \\      --no-context-files    Do not load AGENTS.md / .jig/AGENTS.md into the prompt
    \\      --no-prompt-templates Accepted for Pi CLI compatibility (no prompt templates)
    \\      --subagents           Enable the `task` sub-agent tool (explore/worker, worktree isolation)
    \\      --web-tools           Enable web_fetch + web_search (default when network is enabled)
    \\      --no-web-tools        Disable built-in web tools
    \\      --browser-tools       Enable the browser tool (headless Chrome CDP; JIG_CHROME / JIG_CDP_WS)
    \\      --codemode            Enable the sandboxed JavaScript `codemode` orchestration tool (Node 22.18+)
    \\      --allow-project-hooks Allow .jig/hooks.json in the workspace
    \\
    \\Sessions:
    \\      --no-session          Do not save the session, file checkpoints, or audit log
    \\  -c, --continue            Resume the latest session for this workspace (starts fresh if none)
    \\      --resume <id>         Resume a saved session by id (error if it does not exist)
    \\      --session <id>        Open a saved session by id (error if it does not exist)
    \\
    \\Server options (jig serve):
    \\      --web                 Serve the embedded Web UI at /
    \\      --port <n>            Listen port (default 4096)
    \\      --host <addr>         Bind IP (default 127.0.0.1; non-loopback requires a token)
    \\      --token               Require Authorization: Bearer <token> (or set JIG_SERVE_TOKEN)
    \\      --workspace-root <d>  Confine session cwd values inside directory (or JIG_WORKSPACE_ROOT)
    \\
    \\Environment:
    \\  JIG_AGENT_DIR             Default agent/config directory (default ~/.jig)
    \\  JIG_SERVE_TOKEN           Bearer token for `jig serve`; also enables auth when set
    \\  JIG_WORKSPACE_ROOT        Default workspace confinement root for `jig serve`
    \\  JIG_SHELL                 Shell used by the bash tool
    \\  JIG_API_KEY               Fallback API key for custom providers
    \\  DEEPSEEK_API_KEY, OPENAI_API_KEY, ANTHROPIC_API_KEY
    \\
    \\Run `jig help <command>` for per-command help: serve, auth, doctor, mcp,
    \\skills, sessions, audit, rpc, acp.
    \\
;

pub const serve_help =
    \\jig serve — local HTTP API, SSE event stream, and embedded Web UI
    \\
    \\Usage: jig serve [options]
    \\
    \\Options:
    \\  --web                 Serve the embedded Web UI at /
    \\  --port <n>            Listen port (default 4096)
    \\  --host <ip>           Bind IP address (default 127.0.0.1)
    \\  --token               Require Authorization: Bearer <token>
    \\                        (uses JIG_SERVE_TOKEN if set, otherwise generates one and prints it)
    \\  --workspace-root <d>  Confine session cwd values inside directory (or JIG_WORKSPACE_ROOT)
    \\  --agent-dir <dir>     Agent dir for sessions, auth, skills, MCP, audit
    \\  --provider <name>, -m/--model <ref>, --thinking <level>, --base-url <url>, --api-key <key>, --wire <wire>
    \\  --permission <mode>, --yolo, --sandbox <mode>, --sandbox-net <on|off|auto>, --no-mcp, --no-skills, --no-plugins,
    \\  --web-tools, --browser-tools, --no-context-files
    \\  --subagents, --web-tools, --browser-tools, --codemode, --allow-project-hooks, --max-turns <n>, --goal <condition>
    \\
    \\Routes:
    \\  GET    /                              Web UI (when --web)
    \\  GET    /api/health                    health + session count + version
    \\  GET    /api/models                    configured models
    \\  GET    /api/sessions                  list sessions
    \\  POST   /api/sessions                  create a session
    \\  GET    /api/sessions/:id              session detail + messages
    \\  DELETE /api/sessions/:id              delete a session
    \\  POST   /api/sessions/:id/prompt       submit a prompt
    \\  POST   /api/sessions/:id/cancel       cancel the active turn
    \\  GET    /api/sessions/:id/events       SSE event stream (?after=N replay)
    \\  POST   /api/sessions/:id/{mode,model,thinking,compact,rewind,fork}
    \\
    \\Non-loopback binds require a bearer token. See docs/HTTP-API.md.
    \\
;

pub const auth_help =
    \\jig login — save provider credentials (<agent-dir>/auth.json)
    \\
    \\Usage:
    \\  jig login [provider] [--oauth --device-url URL --token-url URL
    \\                       --client-id ID [--client-secret SECRET] [--scope SCOPE]]
    \\  jig login [provider] --oauth --authorize-url URL --redirect-uri URL
    \\                       --token-url URL --client-id ID [--client-secret SECRET]
    \\                       [--scope SCOPE]
    \\                       [--model REF] [--base-url URL] [--thinking LEVEL] [--agent-dir DIR]
    \\  jig auth logout <provider> [--agent-dir DIR]
    \\  jig auth check [provider] [--json] [--agent-dir DIR]
    \\  jig auth status [--json] [--agent-dir DIR]
    \\  jig auth list [--agent-dir DIR]
    \\  jig auth login ...                Alias for `jig login`
    \\
    \\Preset providers: deepseek, openai, anthropic
    \\
    \\Scripts: pipe the key on stdin so it never appears in shell history or
    \\process arguments:
    \\  printenv DEEPSEEK_API_KEY | jig login deepseek
    \\  printenv OPENAI_API_KEY | jig login openai
    \\`--api-key KEY` is still accepted for compatibility (`'$ENV_VAR'` expands
    \\an environment variable), but piped stdin is preferred.
    \\
    \\Custom providers (any OpenAI-compatible, Anthropic Messages, or OpenAI
    \\Responses endpoint):
    \\  jig login <name> --base-url URL --model MODEL [--wire WIRE] < key.txt
    \\  jig login other   # interactive: provider id, base URL, model, format, key
    \\`--wire` is completions (default), anthropic, or responses. Login stores
    \\the key and base URL in auth.json (0600) and the provider definition
    \\(base_url, model, wire) under `providers.<name>` in config.json. You can
    \\also edit config.json directly:
    \\  {"provider":"myp","model":"myp/my-model","providers":{"myp":{
    \\    "base_url":"https://api.example.com/v1","model":"my-model",
    \\    "wire":"completions","context_window":128000,"max_output":16384,
    \\    "reasoning":true,"vision":false,"env":"MYP_API_KEY"}}}
    \\
    \\Interactive login (terminal, no provider or --api-key): choose from a
    \\numbered provider list (default: deepseek), then enter the API key without
    \\echo. Pressing Enter on the key prompt uses the provider's environment
    \\variable. In the TUI, use /login [provider] and /logout.
    \\
    \\`--oauth` runs the OAuth 2.0 device authorization grant (endpoints may also
    \\come from JIG_OAUTH_DEVICE_URL, JIG_OAUTH_TOKEN_URL, JIG_OAUTH_CLIENT_ID,
    \\JIG_OAUTH_CLIENT_SECRET, and JIG_OAUTH_SCOPE). When `--authorize-url` (or
    \\JIG_OAUTH_AUTHORIZE_URL) is provided, jig uses the authorization-code flow
    \\with PKCE (S256): it prints the authorization URL, reads the pasted redirect
    \\URL or code from stdin, verifies `state`, and exchanges the code at
    \\`--token-url` with `--redirect-uri` (or JIG_OAUTH_REDIRECT_URI). Access and
    \\refresh tokens are stored in auth.json (0600), and expired access tokens are
    \\refreshed automatically with the refresh_token grant when credentials load; it
    \\works with Bearer-token (OpenAI-compatible) providers.
    \\
    \\Login saves the key to <agent-dir>/auth.json (mode 0600) and the active
    \\provider, default model, thinking level, and base URL to
    \\<agent-dir>/config.json. Use /model in the TUI (or -m/--model) to switch
    \\models later. `check` prints ready/not_ready (exit 0/1); `status` shows
    \\the resolved model and credential source; `list` shows stored/environment
    \\credentials with keys masked.
    \\
;

pub const doctor_help =
    \\jig doctor — diagnose the installation
    \\
    \\Usage: jig doctor [options]
    \\
    \\Prints: version, cwd, agent dir, resolved model and base URL, credential
    \\status, installed skills, configured MCP servers, sandbox and permission
    \\modes, and the audit hash-chain status.
    \\Honors: --agent-dir, --provider, -m/--model, --thinking, --permission,
    \\--yolo, --sandbox, --no-mcp, --no-skills, --no-plugins, --no-context-files.
    \\
;

pub const mcp_help =
    \\jig mcp — inspect configured MCP servers
    \\
    \\Usage: jig mcp list [--agent-dir DIR]
    \\
    \\Reads <agent-dir>/mcp.json (mcpServers map with command, args, env,
    \\exposure "direct" | "deferred"). Project-local MCP config is not
    \\auto-loaded; pass --agent-dir or JIG_AGENT_DIR to choose a config.
    \\
;

pub const skills_help =
    \\jig skills — inspect installed Agent Skills
    \\
    \\Usage: jig skills list [--agent-dir DIR]
    \\
    \\Discovers SKILL.md files in <agent-dir>/skills, <cwd>/.jig/skills,
    \\and <cwd>/.agents/skills. The model loads a skill with the `skill` tool.
    \\
;

pub const sessions_help =
    \\jig sessions — inspect saved sessions
    \\
    \\Usage: jig sessions list [--agent-dir DIR]
    \\       jig sessions search <query> [--agent-dir DIR]
    \\       jig sessions rename <id> <new title...> [--agent-dir DIR]
    \\       jig sessions export <id> [--agent-dir DIR]
    \\
    \\Sessions live in <agent-dir>/sessions/<id>.json and can be resumed
    \\with `jig --resume <id>`, `jig -c`, or the TUI `/resume` command.
    \\`search` matches titles, cwd, model, and message text (case-insensitive).
    \\`export` writes a Markdown transcript of the saved session to stdout.
    \\Use the TUI `/rewind` or `POST /api/sessions/:id/rewind` to restore files.
    \\
;

pub const audit_help =
    \\jig audit — verify the append-only audit log
    \\
    \\Usage: jig audit verify [path] [--agent-dir DIR]
    \\
    \\Verifies the SHA-256 hash chain in <agent-dir>/audit/audit.log
    \\when no path is given. Exits 0 when the chain is intact, 1 when it is
    \\missing or broken. Entries record tool calls, results, permission
    \\denials, hook blocks, file changes, and turn boundaries (secrets redacted).
    \\
;

pub const rpc_help =
    \\jig rpc — bidirectional JSONL RPC over stdio
    \\
    \\Usage: jig --mode rpc [--agent-dir DIR] [options]
    \\
    \\Speaks one JSON object per line. Requests: initialize, prompt, cancel,
    \\status, set_mode, compact, new_session, shutdown.
    \\"type":"ack" acknowledges input; events stream as JSONL.
    \\
;

pub const acp_help =
    \\jig acp — Agent Client Protocol v1 over stdio
    \\
    \\Usage: jig --acp [--agent-dir DIR] [options]
    \\
    \\Methods: initialize, session/new, session/load, session/prompt,
    \\session/cancel, session/set_mode. Emits session/update notifications
    \\for editor integrations. Only auto and yolo permission modes exist.
    \\
;

pub fn helpFor(topic: []const u8) []const u8 {
    if (std.mem.eql(u8, topic, "serve")) return serve_help;
    if (std.mem.eql(u8, topic, "auth") or std.mem.eql(u8, topic, "login")) return auth_help;
    if (std.mem.eql(u8, topic, "doctor")) return doctor_help;
    if (std.mem.eql(u8, topic, "mcp")) return mcp_help;
    if (std.mem.eql(u8, topic, "skills")) return skills_help;
    if (std.mem.eql(u8, topic, "sessions")) return sessions_help;
    if (std.mem.eql(u8, topic, "audit")) return audit_help;
    if (std.mem.eql(u8, topic, "rpc")) return rpc_help;
    if (std.mem.eql(u8, topic, "acp")) return acp_help;
    return help_text;
}

const Mode = enum { text, jsonl, json_single, rpc, acp };
const Command = enum { run, help, version, auth, doctor, mcp, skills, sessions, audit, serve, list_models };

const Options = struct {
    command: Command = .run,
    help_topic: []const u8 = "",
    sub_args: std.ArrayList([]const u8) = .empty,
    prompt_parts: std.ArrayList([]const u8) = .empty,
    image_paths: std.ArrayList([]const u8) = .empty,
    model: []const u8 = "",
    provider: []const u8 = "",
    thinking: []const u8 = "",
    agent_dir: []const u8 = "",
    mode_flag: []const u8 = "",
    output_format: []const u8 = "",
    json_single: bool = false,
    yolo: bool = false,
    permission: []const u8 = "",
    sandbox: []const u8 = "",
    sandbox_net: []const u8 = "",
    no_mcp: bool = false,
    no_skills: bool = false,
    no_plugins: bool = false,
    no_session: bool = false,
    no_context_files: bool = false,
    no_prompt_templates: bool = false,
    max_turns: u32 = 100,
    timeout_sec: u32 = 0,
    max_cost: f64 = 0,
    api_key: []const u8 = "",
    base_url: []const u8 = "",
    wire: ?config.Wire = null,
    oauth: bool = false,
    oauth_device_url: []const u8 = "",
    oauth_authorize_url: []const u8 = "",
    oauth_redirect_uri: []const u8 = "",
    oauth_token_url: []const u8 = "",
    oauth_client_id: []const u8 = "",
    oauth_client_secret: []const u8 = "",
    oauth_scope: []const u8 = "",
    output_schema: []const u8 = "",
    output_file: []const u8 = "",
    serve_port: u16 = 4096,
    serve_host: []const u8 = "",
    serve_web: bool = false,
    serve_token: bool = false,
    serve_workspace_root: []const u8 = "",
    model_override: []const u8 = "", // raw model id for subcommands
    continue_session: bool = false,
    resume_id: []const u8 = "",
    session_id: []const u8 = "",
    goal: []const u8 = "",
    subagents: bool = false,
    web_tools: bool = false,
    no_web_tools: bool = false,
    browser_tools: bool = false,
    codemode: bool = false,
    allow_project_hooks: bool = false,
};

fn stdout(io: Io, s: []const u8) void {
    Io.File.stdout().writeStreamingAll(io, s) catch {};
}
fn stderr(io: Io, s: []const u8) void {
    Io.File.stderr().writeStreamingAll(io, s) catch {};
}
fn eprint(io: Io, comptime fmt: []const u8, args: anytype) void {
    var buf: [2048]u8 = undefined;
    const s = std.mem.print(&buf, fmt, args) catch return;
    stderr(io, s);
}

fn argValue(args: []const []const u8, i: *usize, inline_val: ?[]const u8) ?[]const u8 {
    if (inline_val) |v| return v;
    if (i.* + 1 >= args.len) return null;
    i.* += 1;
    return args[i.*];
}

fn isSubcommand(s: []const u8) bool {
    const cmds = [_][]const u8{ "serve", "auth", "doctor", "mcp", "skills", "sessions", "audit", "acp", "rpc", "version", "help", "login" };
    for (cmds) |c| if (std.mem.eql(u8, s, c)) return true;
    return false;
}

const ParseResult = union(enum) { ok: Options, err: []const u8 };

fn parseArgs(gpa: Allocator, args: []const []const u8) !ParseResult {
    var o: Options = .{};
    // Resolve help requests early: `jig help [topic]` and `jig <command> --help`.
    if (args.len > 0) {
        if (std.mem.eql(u8, args[0], "help")) {
            o.command = .help;
            if (args.len > 1 and !std.mem.startsWith(u8, args[1], "-")) o.help_topic = args[1];
            return .{ .ok = o };
        }
        if (isSubcommand(args[0])) {
            for (args[1..]) |a| {
                if (std.mem.eql(u8, a, "-h") or std.mem.eql(u8, a, "--help")) {
                    o.command = .help;
                    o.help_topic = args[0];
                    return .{ .ok = o };
                }
            }
        }
    }
    var i: usize = 0;
    var end_flags = false;
    var saw_prompt_flag = false;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (!end_flags and std.mem.eql(u8, a, "--")) {
            end_flags = true;
            continue;
        }
        if (!end_flags and a.len > 1 and a[0] == '-') {
            var name = a;
            var inline_val: ?[]const u8 = null;
            if (std.mem.startsWith(u8, a, "--")) {
                if (std.mem.findScalar(u8, a, '=')) |eq| {
                    name = a[0..eq];
                    inline_val = a[eq + 1 ..];
                }
            }
            if (std.mem.eql(u8, name, "-h") or std.mem.eql(u8, name, "--help")) {
                o.command = .help;
                return .{ .ok = o };
            }
            if (std.mem.eql(u8, name, "--version") or std.mem.eql(u8, name, "-V")) {
                o.command = .version;
                return .{ .ok = o };
            }
            if (std.mem.eql(u8, name, "--list-models")) {
                o.command = .list_models;
                return .{ .ok = o };
            }
            if (std.mem.eql(u8, name, "-p") or std.mem.eql(u8, name, "--print")) {
                const v = argValue(args, &i, inline_val) orelse return .{ .err = "option -p/--print requires a value" };
                try o.prompt_parts.append(gpa, v);
                saw_prompt_flag = true;
                continue;
            }
            if (std.mem.eql(u8, name, "-m") or std.mem.eql(u8, name, "--model")) {
                o.model = argValue(args, &i, inline_val) orelse return .{ .err = "option --model requires a value" };
                continue;
            }
            if (std.mem.eql(u8, name, "--provider")) {
                o.provider = argValue(args, &i, inline_val) orelse return .{ .err = "option --provider requires a value" };
                continue;
            }
            if (std.mem.eql(u8, name, "--thinking") or std.mem.eql(u8, name, "--effort")) {
                o.thinking = argValue(args, &i, inline_val) orelse return .{ .err = "option --thinking requires a value" };
                continue;
            }
            if (std.mem.eql(u8, name, "--agent-dir")) {
                o.agent_dir = argValue(args, &i, inline_val) orelse return .{ .err = "option --agent-dir requires a value" };
                continue;
            }
            if (std.mem.eql(u8, name, "--mode")) {
                o.mode_flag = argValue(args, &i, inline_val) orelse return .{ .err = "option --mode requires a value" };
                continue;
            }
            if (std.mem.eql(u8, name, "--output-format")) {
                o.output_format = argValue(args, &i, inline_val) orelse return .{ .err = "option --output-format requires a value" };
                continue;
            }
            if (std.mem.eql(u8, name, "--json")) {
                o.json_single = true;
                continue;
            }
            if (std.mem.eql(u8, name, "--yolo") or std.mem.eql(u8, name, "--full-access")) {
                o.yolo = true;
                continue;
            }
            if (std.mem.eql(u8, name, "--permission")) {
                const v = argValue(args, &i, inline_val) orelse return .{ .err = "option --permission requires a value" };
                if (policy_mod.parseMode(v) == null) return .{ .err = "invalid permission mode: use auto or yolo (ask and plan modes were removed)" };
                o.permission = v;
                continue;
            }
            if (std.mem.eql(u8, name, "--sandbox")) {
                o.sandbox = argValue(args, &i, inline_val) orelse return .{ .err = "option --sandbox requires a value" };
                continue;
            }
            if (std.mem.eql(u8, name, "--sandbox-net")) {
                const v = argValue(args, &i, inline_val) orelse return .{ .err = "option --sandbox-net requires a value" };
                if (!std.mem.eql(u8, v, "on") and !std.mem.eql(u8, v, "off") and !std.mem.eql(u8, v, "auto")) return .{ .err = "option --sandbox-net must be on, off, or auto" };
                o.sandbox_net = v;
                continue;
            }
            if (std.mem.eql(u8, name, "--no-mcp") or std.mem.eql(u8, name, "--no-extensions")) {
                o.no_mcp = true;
                continue;
            }
            if (std.mem.eql(u8, name, "--no-skills")) {
                o.no_skills = true;
                continue;
            }
            if (std.mem.eql(u8, name, "--no-plugins")) {
                o.no_plugins = true;
                continue;
            }
            if (std.mem.eql(u8, name, "--no-session")) {
                o.no_session = true;
                continue;
            }
            if (std.mem.eql(u8, name, "--no-context-files")) {
                o.no_context_files = true;
                continue;
            }
            if (std.mem.eql(u8, name, "--no-prompt-templates")) {
                o.no_prompt_templates = true;
                continue;
            }
            if (std.mem.eql(u8, name, "--max-turns")) {
                const v = argValue(args, &i, inline_val) orelse return .{ .err = "option --max-turns requires a value" };
                o.max_turns = std.fmt.parseInt(u32, v, 10) catch return .{ .err = "invalid --max-turns value" };
                continue;
            }
            if (std.mem.eql(u8, name, "--timeout")) {
                const v = argValue(args, &i, inline_val) orelse return .{ .err = "option --timeout requires a value" };
                o.timeout_sec = std.fmt.parseInt(u32, v, 10) catch return .{ .err = "invalid --timeout value" };
                continue;
            }
            if (std.mem.eql(u8, name, "--max-cost")) {
                const v = argValue(args, &i, inline_val) orelse return .{ .err = "option --max-cost requires a value" };
                o.max_cost = std.fmt.parseFloat(f64, v) catch return .{ .err = "invalid --max-cost value" };
                continue;
            }
            if (std.mem.eql(u8, name, "--api-key")) {
                o.api_key = argValue(args, &i, inline_val) orelse return .{ .err = "option --api-key requires a value" };
                continue;
            }
            if (std.mem.eql(u8, name, "--base-url")) {
                o.base_url = argValue(args, &i, inline_val) orelse return .{ .err = "option --base-url requires a value" };
                continue;
            }
            if (std.mem.eql(u8, name, "--wire")) {
                const v = argValue(args, &i, inline_val) orelse return .{ .err = "option --wire requires a value" };
                o.wire = config.parseWire(v) orelse return .{ .err = "invalid --wire value: use completions, anthropic, or responses" };
                continue;
            }
            if (std.mem.eql(u8, name, "--oauth")) {
                o.oauth = true;
                continue;
            }
            if (std.mem.eql(u8, name, "--device-url")) {
                o.oauth_device_url = argValue(args, &i, inline_val) orelse return .{ .err = "option --device-url requires a value" };
                continue;
            }
            if (std.mem.eql(u8, name, "--authorize-url")) {
                o.oauth_authorize_url = argValue(args, &i, inline_val) orelse return .{ .err = "option --authorize-url requires a value" };
                continue;
            }
            if (std.mem.eql(u8, name, "--redirect-uri")) {
                o.oauth_redirect_uri = argValue(args, &i, inline_val) orelse return .{ .err = "option --redirect-uri requires a value" };
                continue;
            }
            if (std.mem.eql(u8, name, "--token-url")) {
                o.oauth_token_url = argValue(args, &i, inline_val) orelse return .{ .err = "option --token-url requires a value" };
                continue;
            }
            if (std.mem.eql(u8, name, "--client-id")) {
                o.oauth_client_id = argValue(args, &i, inline_val) orelse return .{ .err = "option --client-id requires a value" };
                continue;
            }
            if (std.mem.eql(u8, name, "--client-secret")) {
                o.oauth_client_secret = argValue(args, &i, inline_val) orelse return .{ .err = "option --client-secret requires a value" };
                continue;
            }
            if (std.mem.eql(u8, name, "--scope")) {
                o.oauth_scope = argValue(args, &i, inline_val) orelse return .{ .err = "option --scope requires a value" };
                continue;
            }
            if (std.mem.eql(u8, name, "--output-schema")) {
                o.output_schema = argValue(args, &i, inline_val) orelse return .{ .err = "option --output-schema requires a value" };
                continue;
            }
            if (std.mem.eql(u8, name, "--output-file")) {
                o.output_file = argValue(args, &i, inline_val) orelse return .{ .err = "option --output-file requires a value" };
                continue;
            }
            if (std.mem.eql(u8, name, "--port")) {
                const v = argValue(args, &i, inline_val) orelse return .{ .err = "option --port requires a value" };
                o.serve_port = std.fmt.parseInt(u16, v, 10) catch return .{ .err = "invalid --port value" };
                continue;
            }
            if (std.mem.eql(u8, name, "--host")) {
                o.serve_host = argValue(args, &i, inline_val) orelse return .{ .err = "option --host requires a value" };
                continue;
            }
            if (std.mem.eql(u8, name, "--web")) {
                o.serve_web = true;
                continue;
            }
            if (std.mem.eql(u8, name, "--token")) {
                o.serve_token = true;
                continue;
            }
            if (std.mem.eql(u8, name, "--workspace-root")) {
                o.serve_workspace_root = argValue(args, &i, inline_val) orelse return .{ .err = "option --workspace-root requires a value" };
                continue;
            }
            if (std.mem.eql(u8, name, "-c") or std.mem.eql(u8, name, "--continue")) {
                o.continue_session = true;
                continue;
            }
            if (std.mem.eql(u8, name, "--resume")) {
                o.resume_id = argValue(args, &i, inline_val) orelse return .{ .err = "option --resume requires a value" };
                continue;
            }
            if (std.mem.eql(u8, name, "--session")) {
                o.session_id = argValue(args, &i, inline_val) orelse return .{ .err = "option --session requires a value" };
                continue;
            }
            if (std.mem.eql(u8, name, "--goal")) {
                o.goal = argValue(args, &i, inline_val) orelse return .{ .err = "option --goal requires a value" };
                continue;
            }
            if (std.mem.eql(u8, name, "--image")) {
                const v = argValue(args, &i, inline_val) orelse return .{ .err = "option --image requires a file path" };
                try o.image_paths.append(gpa, v);
                continue;
            }
            if (std.mem.eql(u8, name, "--subagents")) {
                o.subagents = true;
                continue;
            }
            if (std.mem.eql(u8, name, "--web-tools")) {
                o.web_tools = true;
                o.no_web_tools = false;
                continue;
            }
            if (std.mem.eql(u8, name, "--no-web-tools")) {
                o.web_tools = false;
                o.no_web_tools = true;
                continue;
            }
            if (std.mem.eql(u8, name, "--browser-tools")) {
                o.browser_tools = true;
                continue;
            }
            if (std.mem.eql(u8, name, "--codemode")) {
                o.codemode = true;
                continue;
            }
            if (std.mem.eql(u8, name, "--allow-project-hooks")) {
                o.allow_project_hooks = true;
                continue;
            }
            if (std.mem.eql(u8, name, "--acp")) {
                o.mode_flag = "acp";
                continue;
            }
            if (std.mem.eql(u8, name, "--rpc")) {
                o.mode_flag = "rpc";
                continue;
            }
            return .{ .err = try gpa.print("unknown option: {s}", .{a}) };
        }
        // Positional: subcommand at start, otherwise part of the prompt.
        if (o.prompt_parts.items.len == 0 and !saw_prompt_flag and o.sub_args.items.len == 0) {
            if (isSubcommand(a)) {
                if (std.mem.eql(u8, a, "version")) {
                    o.command = .version;
                    return .{ .ok = o };
                }
                if (std.mem.eql(u8, a, "help")) {
                    o.command = .help;
                    return .{ .ok = o };
                }
                if (std.mem.eql(u8, a, "login")) o.command = .auth else if (std.mem.eql(u8, a, "acp")) {
                    o.command = .run;
                    o.mode_flag = "acp";
                } else if (std.mem.eql(u8, a, "rpc")) {
                    o.command = .run;
                    o.mode_flag = "rpc";
                } else if (std.mem.eql(u8, a, "serve")) o.command = .serve else if (std.mem.eql(u8, a, "auth")) o.command = .auth else if (std.mem.eql(u8, a, "doctor")) o.command = .doctor else if (std.mem.eql(u8, a, "mcp")) o.command = .mcp else if (std.mem.eql(u8, a, "skills")) o.command = .skills else if (std.mem.eql(u8, a, "sessions")) o.command = .sessions else if (std.mem.eql(u8, a, "audit")) o.command = .audit;
                continue;
            }
        }
        if (o.command != .run) {
            try o.sub_args.append(gpa, a);
        } else {
            try o.prompt_parts.append(gpa, a);
        }
    }
    return .{ .ok = o };
}

fn buildSettings(o: Options, env: *const std.process.Environ.Map, agent_dir: []const u8, cwd: []const u8) config.Settings {
    var mode: []const u8 = "auto";
    if (o.permission.len > 0) mode = o.permission;
    if (o.yolo) mode = "yolo";
    const sbox = sandbox_mod.defaultForMode(mode, o.sandbox);
    const net_raw = if (o.sandbox_net.len > 0) o.sandbox_net else util.trimSpace(util.getenv(env, "JIG_SANDBOX_NET"));
    const web_default = o.web_tools or (!o.no_web_tools and sandbox_mod.networkEnabled(sandbox_mod.parseMode(sbox), sandbox_mod.parseNet(net_raw)));
    return .{
        .agent_dir = agent_dir,
        .cwd = cwd,
        .model_ref = o.model,
        .provider = o.provider,
        .model_explicit = o.model.len > 0 or o.provider.len > 0,
        .effort = if (o.thinking.len > 0) o.thinking else "high",
        .effort_explicit = o.thinking.len > 0,
        .max_tokens = 0,
        .api_key = o.api_key,
        .base_url = o.base_url,
        .wire = o.wire,
        .mode = mode,
        .mode_explicit = o.permission.len > 0 or o.yolo,
        .goal = o.goal,
        .goal_explicit = o.goal.len > 0,
        .sandbox = sbox,
        .sandbox_net = o.sandbox_net,
        .no_mcp = o.no_mcp,
        .no_skills = o.no_skills,
        .no_plugins = o.no_plugins,
        .no_session = o.no_session,
        .no_context_files = o.no_context_files,
        .max_turns = o.max_turns,
        .max_cost = o.max_cost,
        .subagents = o.subagents,
        .web_tools = web_default,
        .browser_tools = o.browser_tools,
        .codemode = o.codemode,
        .hook_allow_project = o.allow_project_hooks,
        .timeout_ms = if (o.timeout_sec > 0 and o.timeout_sec < 86_400) o.timeout_sec * 1000 else 0,
    };
}

fn readStdin(a: Allocator, io: Io, limit: usize) []const u8 {
    var out: std.ArrayList(u8) = .empty;
    var buf: [8192]u8 = undefined;
    var r = Io.File.stdin().readerStreaming(io, &buf);
    while (out.items.len < limit) {
        const n = r.interface.readSliceShort(buf[0..@min(buf.len, limit - out.items.len)]) catch break;
        if (n == 0) break;
        out.appendSlice(a, buf[0..n]) catch break;
    }
    return out.items;
}

fn buildChildEnv(a: Allocator, base: *const std.process.Environ.Map, cfg: config.ConfigFile, agent_dir: []const u8, cwd: []const u8) !std.process.Environ.Map {
    var env = try base.clone(a);
    try env.put("AI_AGENT", "jig");
    try env.put("JIG_WORKSPACE", cwd);
    try env.put("JIG_AGENT_DIR", agent_dir);
    try env.put("PAGER", "cat");
    try env.put("GIT_PAGER", "cat");
    // Never hand provider secrets to shell children.
    config.stripProviderEnv(&env, cfg);
    return env;
}

pub const Context = struct {
    gpa: Allocator,
    io: Io,
    env: *const std.process.Environ.Map,
    cwd: []const u8,
    agent_dir: []const u8,
    cfg_file: config.ConfigFile,
    auth: config.Auth,
    model: config.Model,
    settings: config.Settings,
    auth_missing: bool,
    child_env: std.process.Environ.Map,
};

pub fn initContext(o: Options, gpa: Allocator, io: Io, env: *const std.process.Environ.Map) !Context {
    const a = gpa;
    const cwd = try std.process.currentPathAlloc(io, a);
    const agent_dir = try config.resolveAgentDir(a, io, env, o.agent_dir);
    const cfg_file = config.loadConfigFile(a, io, agent_dir);
    var auth = config.loadAuth(a, io, env, agent_dir);
    errdefer auth.deinit();
    const settings = buildSettings(o, env, agent_dir, cwd);
    const resolved = try config.resolveModel(a, env, &auth, cfg_file, settings);
    const child_env = try buildChildEnv(a, env, cfg_file, agent_dir, cwd);
    return .{
        .gpa = gpa,
        .io = io,
        .env = env,
        .cwd = cwd,
        .agent_dir = agent_dir,
        .cfg_file = cfg_file,
        .auth = auth,
        .model = resolved.model,
        .settings = settings,
        .auth_missing = resolved.auth_missing,
        .child_env = child_env,
    };
}

fn validateOutputSchema(a: Allocator, text: []const u8, schema_path: []const u8, io: Io) ?[]const u8 {
    const schema_raw = util.readFile(a, io, schema_path, 1 << 20) orelse return "cannot read output schema file";
    const schema = json.parse(a, schema_raw) catch return "output schema is not valid JSON";
    const v = json.parse(a, text) catch return "final output is not valid JSON";
    if (schema == .object) {
        if (json.get(schema, "type")) |t| {
            if (json.asStr(t)) |ts| {
                if (std.mem.eql(u8, ts, "object") and v != .object) return "final output must be a JSON object";
                if (std.mem.eql(u8, ts, "array") and v != .array) return "final output must be a JSON array";
                if (std.mem.eql(u8, ts, "string") and v != .string) return "final output must be a string";
            }
        }
        if (json.get(schema, "required")) |req| {
            if (v == .object) {
                for (json.items(req)) |r| {
                    const key = json.asStr(r) orelse continue;
                    if (v.object.get(key) == null) return a.print("final output is missing required field '{s}'", .{key}) catch "missing required field";
                }
            }
        }
    }
    return null;
}

const SessionHook = struct {
    sess: *session_mod.Session,
    agent: *agent_mod.Agent,
    fn onChange(ctx: ?*anyopaque, ch: @import("../coding/tools.zig").Change) void {
        const self: *SessionHook = @ptrCast(@alignCast(ctx.?));
        self.sess.addChangeWithId(ch, self.agent.messageCount(), self.agent.lastMessageId(), self.agent.lastChangeId());
    }
};

fn runHeadless(o: Options, gpa: Allocator, io: Io, env: *const std.process.Environ.Map) u8 {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var ctx = initContext(o, a, io, env) catch |e| {
        eprint(io, "jig: initialization failed: {s}\n", .{@errorName(e)});
        return 1;
    };
    defer ctx.auth.deinit();

    // Resolve the persisted session before model resolution so restored
    // provider/model/effort/mode/goal participate in hydration. Explicit
    // `--resume`/`--session` ids must exist and never silently create a file.
    var loaded_session: ?*session_mod.Session = null;
    defer if (loaded_session) |s| s.deinit();
    if (!o.no_session) {
        var requested_id: []const u8 = "";
        var explicit_lookup = false;
        if (o.resume_id.len > 0) {
            requested_id = o.resume_id;
            explicit_lookup = true;
        } else if (o.session_id.len > 0) {
            requested_id = o.session_id;
            explicit_lookup = true;
        } else if (o.continue_session) {
            requested_id = session_mod.latestForCwd(a, io, ctx.agent_dir, ctx.cwd) orelse "";
        }
        if (requested_id.len > 0) {
            if (session_mod.Session.load(gpa, io, ctx.agent_dir, requested_id)) |s| {
                loaded_session = s;
            } else |e| {
                if (explicit_lookup) {
                    eprint(io, "error: cannot resume session '{s}': {s}\n", .{ requested_id, @errorName(e) });
                    return 1;
                }
                // `-c` with no saved history for this workspace starts a fresh session.
            }
        }
    }

    var hydrated = host_mod.hydrate(a, env, &ctx.auth, ctx.cfg_file, ctx.settings, loaded_session) catch |e| {
        eprint(io, "jig: initialization failed: {s}\n", .{@errorName(e)});
        return 1;
    };
    {
        const sbox = sandbox_mod.defaultForMode(hydrated.settings.mode, o.sandbox);
        hydrated.settings.sandbox = sbox;
        const net = if (hydrated.settings.sandbox_net.len > 0) hydrated.settings.sandbox_net else util.trimSpace(util.getenv(env, "JIG_SANDBOX_NET"));
        hydrated.settings.web_tools = o.web_tools or (!o.no_web_tools and sandbox_mod.networkEnabled(sandbox_mod.parseMode(sbox), sandbox_mod.parseNet(net)));
    }
    ctx.model = hydrated.model;
    ctx.settings = hydrated.settings;
    ctx.auth_missing = hydrated.auth_missing;

    // Modes that own stdio must start before any stdin prompt reading.
    if (std.mem.eql(u8, o.mode_flag, "rpc")) {
        const init_sess = loaded_session;
        loaded_session = null;
        return rpc_mod.run(&ctx, init_sess);
    }
    if (std.mem.eql(u8, o.mode_flag, "acp")) return acp_mod.run(&ctx);

    if (config.authMissing(ctx.model)) {
        const msg = config.missingAuthMessage(a, ctx.model.provider) catch "no API key configured for the selected provider";
        eprint(io, "error: {s}\n", .{msg});
        return 1;
    }

    // Determine prompt.
    var prompt: []const u8 = "";
    if (o.prompt_parts.items.len > 0) {
        prompt = std.mem.join(a, " ", o.prompt_parts.items) catch return 1;
    } else {
        prompt = readStdin(a, io, 10 << 20);
        const trimmed = std.mem.trim(u8, prompt, " \t\r\n");
        if (trimmed.len == 0) {
            eprint(io, "error: no prompt provided. Use -p \"...\" or pipe text on stdin. Run `jig --help`.\n", .{});
            return 2;
        }
        prompt = trimmed;
    }

    var mode: Mode = .text;
    if (o.mode_flag.len > 0) {
        if (std.mem.eql(u8, o.mode_flag, "json")) mode = .jsonl else if (std.mem.eql(u8, o.mode_flag, "text")) mode = .text else if (std.mem.eql(u8, o.mode_flag, "rpc")) {
            const init_sess = loaded_session;
            loaded_session = null;
            return rpc_mod.run(&ctx, init_sess);
        } else if (std.mem.eql(u8, o.mode_flag, "acp")) {
            return acp_mod.run(&ctx);
        } else {
            eprint(io, "error: unknown --mode '{s}' (expected text, json, rpc, or acp)\n", .{o.mode_flag});
            return 2;
        }
    }
    if (o.output_format.len > 0) {
        if (std.mem.eql(u8, o.output_format, "json")) {
            mode = .json_single;
        } else if (std.mem.eql(u8, o.output_format, "stream-json")) {
            mode = .jsonl;
        } else if (std.mem.eql(u8, o.output_format, "text")) {
            mode = .text;
        } else {
            eprint(io, "error: unknown --output-format '{s}'\n", .{o.output_format});
            return 2;
        }
    }
    if (o.json_single) mode = .json_single;

    var cancel: Cancel = .{};
    const agent = agent_mod.Agent.init(.{
        .gpa = gpa,
        .io = io,
        .env = env,
        .child_env = &ctx.child_env,
        .cwd = ctx.cwd,
        .agent_dir = ctx.agent_dir,
        .settings = ctx.settings,
        .model = ctx.model,
    }, &cancel) catch |e| {
        eprint(io, "jig: cannot initialize agent: {s}\n", .{@errorName(e)});
        return 1;
    };
    defer agent.deinit();

    // Session persistence and rewind snapshots (skipped for --no-session).
    var sess: ?*session_mod.Session = null;
    defer if (sess) |sp| sp.deinit();
    var sess_hook: SessionHook = undefined;
    if (!o.no_session) {
        if (loaded_session) |loaded| {
            sess = loaded;
            loaded_session = null;
            agent.importMessages(loaded.messages.items);
            for (loaded.changes.items) |c| agent.recordTrackedChange(c.id, c.msg_id, c.path);
        } else {
            const preview = util.firstLine(std.mem.trim(u8, prompt, " \t\r\n"), 160);
            sess = session_mod.Session.initWith(.{
                .gpa = gpa,
                .io = io,
                .agent_dir = ctx.agent_dir,
                .cwd = ctx.cwd,
                .provider = ctx.model.provider,
                .model = ctx.model.id,
                .settings = host_mod.sessionSettings(hydrated),
                .title = prompt,
                .preview = preview,
            }) catch null;
        }
        if (sess) |sp| {
            _ = ctx.child_env.put("JIG_SESSION_ID", sp.id) catch {};
            sp.notePrompt(prompt);
            sess_hook = .{ .sess = sp, .agent = agent };
            agent.on_change_ctx = &sess_hook;
            agent.on_change = SessionHook.onChange;
        }
    }

    var text_obs: observer_mod.Text = .{ .gpa = gpa, .io = io };
    var jsonl_obs: observer_mod.Jsonl = undefined;
    const use_jsonl = mode == .jsonl or mode == .json_single;
    if (use_jsonl) {
        jsonl_obs = observer_mod.Jsonl.init(gpa, io);
        jsonl_obs.stream_deltas = mode == .jsonl;
        jsonl_obs.quiet = mode == .json_single;
        jsonl_obs.verbose = false;
        agent.observer = jsonl_obs.emitters();
    } else {
        agent.observer = text_obs.emitters();
    }
    defer if (use_jsonl) jsonl_obs.deinit();

    var images: std.ArrayList(provider_mod.ImageAttachment) = .empty;
    if (o.image_paths.items.len > provider_mod.max_images_per_prompt) {
        eprint(io, "error: too many --image attachments (maximum {d})\n", .{provider_mod.max_images_per_prompt});
        return 2;
    }
    for (o.image_paths.items) |img_p| {
        const img_abs = util.canonicalPath(a, io, env, ctx.cwd, img_p) catch img_p;
        const att = provider_mod.loadImageFile(a, io, img_abs) catch |e| {
            eprint(io, "error: cannot attach image '{s}': {s}\n", .{ img_p, @errorName(e) });
            return 2;
        };
        images.append(a, att) catch return 1;
    }

    const result = agent.runTurnWithImages(prompt, images.items);
    if (sess) |sp| {
        sp.syncMessages(agent.messages.items);
        sp.save() catch {};
    }
    if (o.output_file.len > 0) {
        util.writeFile(io, o.output_file, result.final_text) catch |e| {
            eprint(io, "error: cannot write output file: {s}\n", .{@errorName(e)});
            return 1;
        };
    }
    var exit_code: u8 = if (result.err.len > 0) 1 else 0;
    if (mode == .json_single) {
        observer_mod.singleResult(gpa, io, result, &jsonl_obs);
    }
    if (result.err.len > 0 and mode != .text) {
        eprint(io, "error: {s}\n", .{result.err});
    }
    if (o.output_schema.len > 0 and exit_code == 0) {
        if (validateOutputSchema(a, result.final_text, o.output_schema, io)) |msg| {
            eprint(io, "schema error: {s}\n", .{msg});
            exit_code = 6;
        }
    }
    if (o.max_cost > 0 and result.cost_usd > o.max_cost) {
        eprint(io, "error: cost budget exceeded (${d:.4} > ${d:.4})\n", .{ result.cost_usd, o.max_cost });
        exit_code = 1;
    }
    return exit_code;
}

const rpc_mod = @import("rpc.zig");
const acp_mod = @import("acp.zig");
const server_mod = @import("server.zig");
const session_mod = @import("../agent/session.zig");
const sandbox_mod = @import("../coding/sandbox.zig");
const audit_mod = @import("../coding/audit.zig");
const term = @import("../tui/term.zig");

fn lowerDup(a: Allocator, s: []const u8) []const u8 {
    const out = a.alloc(u8, s.len) catch return s;
    for (s, 0..) |ch, i| out[i] = std.ascii.toLower(ch);
    return out;
}

fn maskKey(a: Allocator, key: []const u8) []const u8 {
    if (key.len == 0) return "(none)";
    if (key.len <= 8) return "••••";
    return a.print("{s}…{s}", .{ key[0..@min(3, key.len)], key[key.len - 4 ..] }) catch "••••";
}

fn promptLine(io: Io, prompt: []const u8) void {
    stdout(io, prompt);
}

fn promptReadLine(a: Allocator, io: Io, prompt: []const u8, secret: bool) []const u8 {
    promptLine(io, prompt);
    const raw = (if (secret) term.readSecretFromStdin(a, io) else term.readLineFromStdin(a, io)) orelse return "";
    if (secret) stdout(io, "\n");
    return std.mem.trim(u8, raw, " \t\r\n");
}

fn expandKey(env: *const std.process.Environ.Map, raw_in: []const u8) []const u8 {
    const raw = std.mem.trim(u8, raw_in, " \t\r\n");
    if (raw.len > 1 and raw[0] == '$') {
        return util.trimSpace(util.getenv(env, std.mem.trim(u8, raw[1..], " \t\r\n")));
    }
    return raw;
}

fn providerEnvName(cfg: config.ConfigFile, provider: []const u8) []const u8 {
    if (config.preset(provider)) |p| {
        if (p.env.len > 0) return p.env;
    }
    if (cfg.providers.get(provider)) |c| {
        if (c.env.len > 0) return c.env;
    }
    return "";
}

fn promptProvider(a: Allocator, io: Io) []const u8 {
    var out: std.ArrayList(u8) = .empty;
    out.appendSlice(a, "Select provider:\n") catch {};
    for (config.presets, 0..) |p, idx| {
        const pad_spaces = "            ";
        const name_pad = if (p.name.len < 12) pad_spaces[0 .. 12 - p.name.len] else "";
        out.print(a, "  {d}) {s}{s} (default model: {s})\n", .{ idx + 1, p.name, name_pad, p.default_model }) catch {};
    }
    const other_idx = config.presets.len + 1;
    out.print(a, "  {d}) {s} (custom provider: base URL, model, API format)\n", .{ other_idx, "other" }) catch {};
    out.print(a, "Choice [1-{d}] (default 1): ", .{other_idx}) catch {};
    promptLine(io, out.items);
    const line = std.mem.trim(u8, term.readLineFromStdin(a, io) orelse "", " \t\r\n");
    if (line.len == 0) return "deepseek";
    if (std.fmt.parseInt(usize, line, 10)) |n| {
        if (n >= 1 and n <= config.presets.len) return config.presets[n - 1].name;
        if (n == other_idx) return "other";
        return "deepseek";
    } else |_| {}
    return lowerDup(a, line);
}

fn promptWire(a: Allocator, io: Io) config.Wire {
    promptLine(io, "API format [1] OpenAI-compatible (default) [2] Anthropic Messages [3] OpenAI Responses: ");
    const line = std.mem.trim(u8, term.readLineFromStdin(a, io) orelse "", " \t\r\n");
    if (std.mem.eql(u8, line, "2") or std.ascii.eqlIgnoreCase(line, "anthropic") or std.ascii.eqlIgnoreCase(line, "messages")) return .anthropic;
    if (std.mem.eql(u8, line, "3") or std.ascii.eqlIgnoreCase(line, "responses")) return .responses;
    return .completions;
}

fn qualifyModelRef(a: Allocator, provider: []const u8, model_ref: []const u8) []const u8 {
    if (model_ref.len == 0) return "";
    if (std.mem.startsWith(u8, model_ref, provider) and model_ref.len > provider.len and model_ref[provider.len] == '/') return model_ref;
    return a.print("{s}/{s}", .{ provider, model_ref }) catch model_ref;
}

fn oauthFormEncode(a: Allocator, s: []const u8) Allocator.Error![]const u8 {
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

fn oauthPostJson(a: Allocator, io: Io, env: *const std.process.Environ.Map, url: []const u8, form: []const u8) ?json.Value {
    var http = http_mod.Http.init(io, std.heap.c_allocator);
    defer http.deinit();
    http.loadEnvProxies(env);
    const fetched = http.fetch(a, .POST, url, &.{
        .{ .name = "accept", .value = "application/json" },
        .{ .name = "content-type", .value = "application/x-www-form-urlencoded" },
    }, form, 1 << 20);
    if (fetched.err.len > 0) {
        eprint(io, "oauth: request to {s} failed: {s}\n", .{ url, fetched.err });
        return null;
    }
    return json.parse(a, fetched.body) catch {
        eprint(io, "oauth: {s} returned invalid JSON (HTTP {d})\n", .{ url, fetched.status });
        return null;
    };
}

fn oauthPercentDecode(a: Allocator, s: []const u8) []const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] == '%' and i + 2 < s.len) {
            const h = std.fmt.charToDigit(s[i + 1], 16) catch {
                out.append(a, s[i]) catch {};
                continue;
            };
            const l = std.fmt.charToDigit(s[i + 2], 16) catch {
                out.append(a, s[i]) catch {};
                continue;
            };
            out.append(a, @intCast(h * 16 + l)) catch {};
            i += 2;
        } else if (s[i] == '+') {
            out.append(a, ' ') catch {};
        } else {
            out.append(a, s[i]) catch {};
        }
    }
    return out.toOwnedSlice(a) catch "";
}

fn oauthQueryParam(a: Allocator, input: []const u8, name: []const u8) ?[]const u8 {
    var s = input;
    if (std.mem.findScalar(u8, s, '?')) |q| s = s[q + 1 ..];
    if (std.mem.findScalar(u8, s, '#')) |h| s = s[0..h];
    var it = std.mem.splitScalar(u8, s, '&');
    while (it.next()) |kv| {
        const eq = std.mem.findScalar(u8, kv, '=') orelse continue;
        if (std.mem.eql(u8, kv[0..eq], name)) return oauthPercentDecode(a, kv[eq + 1 ..]);
    }
    return null;
}

fn oauthPkceLogin(a: Allocator, io: Io, env: *const std.process.Environ.Map, o: Options, provider: []const u8) ?config.OAuthCredentials {
    _ = provider;
    const authorize_url = if (o.oauth_authorize_url.len > 0) o.oauth_authorize_url else util.trimSpace(util.getenv(env, "JIG_OAUTH_AUTHORIZE_URL"));
    const token_url = if (o.oauth_token_url.len > 0) o.oauth_token_url else util.trimSpace(util.getenv(env, "JIG_OAUTH_TOKEN_URL"));
    const client_id = if (o.oauth_client_id.len > 0) o.oauth_client_id else util.trimSpace(util.getenv(env, "JIG_OAUTH_CLIENT_ID"));
    const client_secret = if (o.oauth_client_secret.len > 0) o.oauth_client_secret else util.trimSpace(util.getenv(env, "JIG_OAUTH_CLIENT_SECRET"));
    const redirect_uri = if (o.oauth_redirect_uri.len > 0) o.oauth_redirect_uri else util.trimSpace(util.getenv(env, "JIG_OAUTH_REDIRECT_URI"));
    const scope = if (o.oauth_scope.len > 0) o.oauth_scope else util.trimSpace(util.getenv(env, "JIG_OAUTH_SCOPE"));
    if (authorize_url.len == 0 or token_url.len == 0 or client_id.len == 0 or redirect_uri.len == 0) {
        eprint(io, "error: --authorize-url requires --token-url, --client-id, and --redirect-uri (or JIG_OAUTH_* env vars)\n", .{});
        return null;
    }
    var verifier_rand: [32]u8 = undefined;
    io.random(&verifier_rand);
    var verifier_buf: [64]u8 = undefined;
    const verifier = std.base64.url_safe_no_pad.Encoder.encode(&verifier_buf, &verifier_rand);
    var sha = std.crypto.hash.sha2.Sha256.init(.{});
    sha.update(verifier);
    var digest: [32]u8 = undefined;
    sha.final(&digest);
    var challenge_buf: [64]u8 = undefined;
    const challenge = std.base64.url_safe_no_pad.Encoder.encode(&challenge_buf, &digest);
    var state_rand: [16]u8 = undefined;
    io.random(&state_rand);
    const state = a.print("{s}", .{std.fmt.bytesToHex(state_rand, .lower)}) catch return null;
    const enc_cid = oauthFormEncode(a, client_id) catch return null;
    const enc_redirect = oauthFormEncode(a, redirect_uri) catch return null;
    const enc_state = oauthFormEncode(a, state) catch return null;
    const enc_challenge = oauthFormEncode(a, challenge) catch return null;
    var url: std.ArrayList(u8) = .empty;
    url.appendSlice(a, authorize_url) catch return null;
    url.append(a, if (std.mem.findScalar(u8, authorize_url, '?') != null) '&' else '?') catch return null;
    url.print(a, "response_type=code&client_id={s}&redirect_uri={s}&state={s}&code_challenge={s}&code_challenge_method=S256", .{ enc_cid, enc_redirect, enc_state, enc_challenge }) catch return null;
    if (scope.len > 0) url.print(a, "&scope={s}", .{oauthFormEncode(a, scope) catch return null}) catch return null;
    eprint(io, "oauth: open {s}\n", .{url.items});
    eprint(io, "oauth: paste the full redirect URL (or just the code): ", .{});
    const pasted = std.mem.trim(u8, term.readLineFromStdin(a, io) orelse "", " \t\r\n");
    if (pasted.len == 0) {
        eprint(io, "\noauth: no redirect URL or code received\n", .{});
        return null;
    }
    if (oauthQueryParam(a, pasted, "error")) |err| {
        eprint(io, "\noauth: authorization failed ({s})\n", .{err});
        return null;
    }
    if (oauthQueryParam(a, pasted, "state")) |state_in| {
        if (!std.mem.eql(u8, state_in, state)) {
            eprint(io, "\noauth: state mismatch; aborting\n", .{});
            return null;
        }
    }
    const code_raw = oauthQueryParam(a, pasted, "code") orelse pasted;
    if (code_raw.len == 0) {
        eprint(io, "\noauth: missing authorization code\n", .{});
        return null;
    }
    var form: std.ArrayList(u8) = .empty;
    form.print(a, "grant_type=authorization_code&code={s}&redirect_uri={s}&client_id={s}&code_verifier={s}", .{
        oauthFormEncode(a, code_raw) catch return null,
        enc_redirect,
        enc_cid,
        oauthFormEncode(a, verifier) catch return null,
    }) catch return null;
    if (client_secret.len > 0) form.print(a, "&client_secret={s}", .{oauthFormEncode(a, client_secret) catch return null}) catch return null;
    const body = oauthPostJson(a, io, env, token_url, form.items) orelse return null;
    const token = json.str(body, "access_token");
    if (token.len == 0) {
        const err = json.str(body, "error");
        eprint(io, "\noauth: token exchange failed ({s})\n", .{if (err.len > 0) err else "missing access_token"});
        return null;
    }
    const expires_in = json.intOr(body, "expires_in", 0);
    const now_ms = @divTrunc(util.nowNs(io), 1_000_000);
    const refresh_raw = json.str(body, "refresh_token");
    return .{
        .access_token = a.dupe(u8, token) catch return null,
        .refresh_token = a.dupe(u8, refresh_raw) catch "",
        .expires_at_ms = if (expires_in > 0) now_ms + expires_in * 1000 else 0,
        .token_url = token_url,
        .client_id = client_id,
        .client_secret = client_secret,
        .scope = scope,
    };
}

fn oauthDeviceLogin(a: Allocator, io: Io, env: *const std.process.Environ.Map, o: Options, provider: []const u8) ?config.OAuthCredentials {
    _ = provider;
    const device_url_raw = if (o.oauth_device_url.len > 0) o.oauth_device_url else util.trimSpace(util.getenv(env, "JIG_OAUTH_DEVICE_URL"));
    const token_url_raw = if (o.oauth_token_url.len > 0) o.oauth_token_url else util.trimSpace(util.getenv(env, "JIG_OAUTH_TOKEN_URL"));
    const client_id_raw = if (o.oauth_client_id.len > 0) o.oauth_client_id else util.trimSpace(util.getenv(env, "JIG_OAUTH_CLIENT_ID"));
    const client_secret_raw = if (o.oauth_client_secret.len > 0) o.oauth_client_secret else util.trimSpace(util.getenv(env, "JIG_OAUTH_CLIENT_SECRET"));
    const scope_raw = if (o.oauth_scope.len > 0) o.oauth_scope else util.trimSpace(util.getenv(env, "JIG_OAUTH_SCOPE"));
    if (device_url_raw.len == 0 or token_url_raw.len == 0 or client_id_raw.len == 0) {
        eprint(io, "error: --oauth requires --device-url, --token-url, and --client-id (or JIG_OAUTH_* env vars)\n", .{});
        return null;
    }
    const cid = oauthFormEncode(a, client_id_raw) catch return null;
    var form: std.ArrayList(u8) = .empty;
    form.print(a, "client_id={s}", .{cid}) catch return null;
    if (client_secret_raw.len > 0) form.print(a, "&client_secret={s}", .{oauthFormEncode(a, client_secret_raw) catch return null}) catch return null;
    if (scope_raw.len > 0) form.print(a, "&scope={s}", .{oauthFormEncode(a, scope_raw) catch return null}) catch return null;
    const device = oauthPostJson(a, io, env, device_url_raw, form.items) orelse return null;
    const device_code = json.str(device, "device_code");
    if (device_code.len == 0) {
        const err = json.str(device, "error");
        eprint(io, "oauth: device authorization failed ({s})\n", .{if (err.len > 0) err else "missing device_code"});
        return null;
    }
    const user_code = json.str(device, "user_code");
    const verify_uri = json.str(device, "verification_uri");
    const complete_uri = json.str(device, "verification_uri_complete");
    if (complete_uri.len > 0) {
        eprint(io, "oauth: open {s}\n", .{complete_uri});
    } else if (verify_uri.len > 0) {
        eprint(io, "oauth: open {s} and enter code {s}\n", .{ verify_uri, user_code });
    } else if (user_code.len > 0) {
        eprint(io, "oauth: enter code {s}\n", .{user_code});
    }
    const expires_raw = json.intOr(device, "expires_in", 900);
    const expires_sec: i64 = std.math.clamp(expires_raw, 1, 3600);
    const interval_raw = json.intOr(device, "interval", 5);
    var interval_ms: i64 = std.math.clamp(interval_raw, 0, 60) * 1000;
    if (interval_ms < 100) interval_ms = 100;
    const deadline = util.monoMs(io) + expires_sec * 1000;
    const dc_enc = oauthFormEncode(a, device_code) catch return null;
    while (util.monoMs(io) < deadline) {
        const poll_form = if (client_secret_raw.len > 0)
            (a.print("grant_type=urn%3Aietf%3Aparams%3Aoauth%3Agrant-type%3Adevice_code&device_code={s}&client_id={s}&client_secret={s}", .{ dc_enc, cid, oauthFormEncode(a, client_secret_raw) catch return null }) catch return null)
        else
            (a.print("grant_type=urn%3Aietf%3Aparams%3Aoauth%3Agrant-type%3Adevice_code&device_code={s}&client_id={s}", .{ dc_enc, cid }) catch return null);
        if (oauthPostJson(a, io, env, token_url_raw, poll_form)) |body| {
            const token = json.str(body, "access_token");
            if (token.len > 0) {
                const expires_in = json.intOr(body, "expires_in", 0);
                const now_ms = @divTrunc(util.nowNs(io), 1_000_000);
                const refresh_raw = json.str(body, "refresh_token");
                return .{
                    .access_token = a.dupe(u8, token) catch return null,
                    .refresh_token = a.dupe(u8, refresh_raw) catch "",
                    .expires_at_ms = if (expires_in > 0) now_ms + expires_in * 1000 else 0,
                    .token_url = token_url_raw,
                    .client_id = client_id_raw,
                    .client_secret = client_secret_raw,
                    .scope = scope_raw,
                };
            }
            const err = json.str(body, "error");
            if (std.mem.eql(u8, err, "authorization_pending")) {
                Io.sleep(io, Io.Duration.fromMilliseconds(interval_ms), .awake) catch {};
                continue;
            }
            if (std.mem.eql(u8, err, "slow_down")) {
                interval_ms += 1000;
                Io.sleep(io, Io.Duration.fromMilliseconds(interval_ms), .awake) catch {};
                continue;
            }
            eprint(io, "oauth: token request failed ({s})\n", .{if (err.len > 0) err else "missing access_token"});
            return null;
        }
        return null;
    }
    eprint(io, "oauth: device authorization timed out\n", .{});
    return null;
}

fn authLogin(o: Options, a: Allocator, io: Io, env: *const std.process.Environ.Map, agent_dir: []const u8, provider_in: []const u8) u8 {
    const tty = isTty();
    const cfg_file = config.loadConfigFile(a, io, agent_dir);
    var provider = lowerDup(a, std.mem.trim(u8, provider_in, " \t\r\n"));
    if (provider.len == 0) {
        if (!tty) {
            var choices: std.ArrayList(u8) = .empty;
            for (config.presets, 0..) |p, idx| {
                if (idx > 0) choices.appendSlice(a, ", ") catch {};
                choices.appendSlice(a, p.name) catch {};
            }
            var custom_names: std.ArrayList([]const u8) = .empty;
            var pit = cfg_file.providers.iterator();
            while (pit.next()) |e| {
                if (config.preset(e.key_ptr.*) != null) continue;
                custom_names.append(a, e.key_ptr.*) catch {};
            }
            std.mem.sort([]const u8, custom_names.items, {}, struct {
                fn less(_: void, x: []const u8, y: []const u8) bool {
                    return std.mem.lessThan(u8, x, y);
                }
            }.less);
            for (custom_names.items) |name| {
                choices.appendSlice(a, ", ") catch {};
                choices.appendSlice(a, name) catch {};
            }
            eprint(io, "error: provider is required when stdin/stdout is not a terminal\n", .{});
            eprint(io, "providers: {s}\n", .{choices.items});
            eprint(io, "usage: jig login <provider> [options] (or run `jig login` interactively)\n", .{});
            return 2;
        }
        provider = promptProvider(a, io);
    }
    if (provider.len == 0) return 2;
    if (std.mem.eql(u8, provider, "other") or (std.mem.eql(u8, provider, "custom") and tty)) {
        if (!tty) {
            eprint(io, "error: 'other' requires an interactive terminal; pass a provider name instead\n", .{});
            return 2;
        }
        const name = promptReadLine(a, io, "Provider ID (e.g. moonshot): ", false);
        if (name.len == 0) return 2;
        provider = lowerDup(a, name);
    }
    const preset = config.preset(provider);
    const custom_cfg = cfg_file.providers.get(provider);
    var base_url = util.trimSpace(o.base_url);
    var model_ref = util.trimSpace(o.model);
    var wire: ?config.Wire = o.wire;
    if (custom_cfg) |c| {
        if (base_url.len == 0) base_url = c.base_url;
        if (model_ref.len == 0) model_ref = c.model;
        if (wire == null) wire = c.wire;
    }
    if (base_url.len == 0 and std.ascii.eqlIgnoreCase(cfg_file.provider, provider)) base_url = cfg_file.base_url;
    if (preset == null and tty) {
        if (base_url.len == 0) {
            base_url = promptReadLine(a, io, "Base URL (e.g. https://api.example.com/v1): ", false);
            if (base_url.len == 0) {
                eprint(io, "error: base URL is required for custom provider '{s}' (pass --base-url)\n", .{provider});
                return 2;
            }
        }
        if (model_ref.len == 0) {
            model_ref = promptReadLine(a, io, "Model ID: ", false);
            if (model_ref.len == 0) {
                eprint(io, "error: model id is required for custom provider '{s}' (pass --model)\n", .{provider});
                return 2;
            }
        }
    }
    if (preset == null and wire == null) {
        wire = if (tty) promptWire(a, io) else .completions;
    }
    if (model_ref.len == 0) {
        if (preset) |p| {
            model_ref = qualifyModelRef(a, provider, p.default_model);
        }
    }
    if (preset == null and base_url.len == 0) {
        eprint(io, "error: base URL is required for custom provider '{s}' (pass --base-url)\n", .{provider});
        return 2;
    }

    var env_name: []const u8 = if (preset) |p| p.env else "";
    if (custom_cfg) |c| {
        if (c.env.len > 0) env_name = c.env;
    }
    const env_key = if (env_name.len > 0) util.trimSpace(util.getenv(env, env_name)) else "";
    var key = expandKey(env, o.api_key);
    var save_key = key.len > 0;
    var used_env = false;
    var oauth_creds: ?config.OAuthCredentials = null;
    if (o.oauth) {
        const authorize_url = if (o.oauth_authorize_url.len > 0) o.oauth_authorize_url else util.trimSpace(util.getenv(env, "JIG_OAUTH_AUTHORIZE_URL"));
        oauth_creds = if (authorize_url.len > 0)
            (oauthPkceLogin(a, io, env, o, provider) orelse return 1)
        else
            (oauthDeviceLogin(a, io, env, o, provider) orelse return 1);
        key = oauth_creds.?.access_token;
        save_key = true;
    } else {
        if (key.len == 0 and tty) {
            const prompt = if (env_key.len > 0)
                a.print("Enter {s} API key (Enter to use {s}): ", .{ provider, env_name }) catch "Enter API key: "
            else
                a.print("Enter {s} API key: ", .{provider}) catch "Enter API key: ";
            const entered = promptReadLine(a, io, prompt, true);
            if (entered.len > 0) {
                key = entered;
                save_key = true;
            } else if (env_key.len > 0) {
                key = env_key;
                used_env = true;
                save_key = false;
            }
        } else if (key.len == 0 and !tty) {
            const stdin_tty = stdinIsTty();
            if (!stdin_tty) {
                const piped = std.mem.trim(u8, term.readLineFromStdin(a, io) orelse "", " \t\r\n");
                if (piped.len > 0) {
                    key = piped;
                    save_key = true;
                }
            }
            if (key.len == 0 and env_key.len > 0) {
                key = env_key;
                used_env = true;
                save_key = false;
            }
        } else if (key.len > 0 and env_name.len > 0 and std.mem.eql(u8, key, env_key) and o.api_key.len == 0) {
            // Piped key equals env; still save it when explicitly supplied on stdin.
        }
    }
    if (key.len == 0) {
        const env_hint = if (env_name.len > 0) env_name else "YOUR_API_KEY";
        eprint(io, "error: no API key supplied. Pipe it on stdin (e.g. printenv {s} | jig login {s}), set {s}, or pass --api-key.\n", .{
            env_hint,
            provider,
            if (env_name.len > 0) env_name else "JIG_API_KEY",
        });
        return 1;
    }
    if (model_ref.len == 0) {
        eprint(io, "error: model id is required for custom provider '{s}' (pass --model)\n", .{provider});
        return 2;
    }
    model_ref = qualifyModelRef(a, provider, model_ref);

    if (save_key) {
        if (oauth_creds) |*creds| {
            creds.base_url = base_url;
            config.saveOAuthCredentials(a, io, agent_dir, provider, creds.*) catch |e| {
                eprint(io, "error: cannot save credentials: {s}\n", .{@errorName(e)});
                return 1;
            };
        } else {
            config.saveApiKeyWithBase(a, io, agent_dir, provider, key, base_url) catch |e| {
                eprint(io, "error: cannot save credentials: {s}\n", .{@errorName(e)});
                return 1;
            };
        }
    }
    const save_wire: ?config.Wire = if (preset == null) (wire orelse .completions) else wire;
    const effort = std.mem.trim(u8, o.thinking, " \t\r\n");
    config.saveLoginConfig(a, io, agent_dir, provider, model_ref, effort, base_url, save_wire) catch |e| {
        eprint(io, "error: cannot write config: {s}\n", .{@errorName(e)});
        return 1;
    };

    var out: std.ArrayList(u8) = .empty;
    const auth_path = util.join(a, &.{ agent_dir, "auth.json" }) catch "";
    const cfg_path = util.join(a, &.{ agent_dir, "config.json" }) catch "";
    if (save_key and o.oauth) {
        const has_refresh = oauth_creds != null and oauth_creds.?.refresh_token.len > 0;
        out.print(a, "✓ Saved {s} OAuth {s}token to {s} (0600)\n", .{ provider, if (has_refresh) "access+refresh " else "access ", auth_path }) catch {};
    } else if (save_key) {
        out.print(a, "✓ Saved {s} API key to {s} (0600)\n", .{ provider, auth_path }) catch {};
    } else if (used_env) {
        out.print(a, "✓ Using {s} from environment ({s}); no key written to disk\n", .{ provider, env_name }) catch {};
    } else {
        out.print(a, "✓ {s} configured\n", .{provider}) catch {};
    }
    out.print(a, "  Active provider: {s} | Model: {s}", .{ provider, model_ref }) catch {};
    if (effort.len > 0) out.print(a, " | Thinking: {s}", .{effort}) catch {};
    if (base_url.len > 0) out.print(a, " | Base URL: {s}", .{base_url}) catch {};
    if (save_wire) |w| out.print(a, " | Wire: {s}", .{config.wireName(w)}) catch {};
    out.print(a, "\n  Config: {s}\n", .{cfg_path}) catch {};
    out.appendSlice(a, "  Tip: use /model in the TUI (or -m/--model) to switch models.\n") catch {};
    stdout(io, out.items);
    return 0;
}
fn authLogout(a: Allocator, io: Io, env: *const std.process.Environ.Map, agent_dir: []const u8, provider_in: []const u8) u8 {
    const provider = lowerDup(a, std.mem.trim(u8, provider_in, " \t\r\n"));
    if (provider.len == 0) {
        eprint(io, "usage: jig auth logout <provider> [--agent-dir DIR]\n", .{});
        return 2;
    }
    const removed = config.removeApiKey(a, io, agent_dir, provider) catch false;
    const path = util.join(a, &.{ agent_dir, "auth.json" }) catch "";
    var out: std.ArrayList(u8) = .empty;
    if (removed) {
        out.print(a, "✓ Removed stored {s} credentials from {s}\n", .{ provider, path }) catch {};
    } else {
        out.print(a, "No stored credentials for '{s}' in {s}\n", .{ provider, path }) catch {};
    }
    stdout(io, out.items);
    _ = env;
    return 0;
}

const CredStatus = struct {
    provider: []const u8,
    key: []const u8,
    base_url: []const u8,
    source: []const u8,
    ready: bool,
};

fn credentialSource(a: Allocator, env: *const std.process.Environ.Map, cfg: config.ConfigFile, provider: []const u8, key: []const u8, flag_key: []const u8) []const u8 {
    if (key.len == 0) return "missing";
    if (flag_key.len > 0 and std.mem.eql(u8, flag_key, key)) return "flag";
    const env_name = providerEnvName(cfg, provider);
    if (env_name.len > 0) {
        const ev = util.trimSpace(util.getenv(env, env_name));
        if (ev.len > 0 and std.mem.eql(u8, ev, key)) return a.print("environment ({s})", .{env_name}) catch "environment";
    }
    if (cfg.providers.get(provider)) |c| {
        if (c.api_key.len > 0 and std.mem.eql(u8, c.api_key, key)) return "config.json";
    }
    if ((cfg.provider.len == 0 or std.ascii.eqlIgnoreCase(cfg.provider, provider)) and cfg.api_key.len > 0 and std.mem.eql(u8, cfg.api_key, key)) return "config.json";
    const jig = util.trimSpace(util.getenv(env, "JIG_API_KEY"));
    if (jig.len > 0 and std.mem.eql(u8, jig, key)) return "environment (JIG_API_KEY)";
    return "auth.json";
}

fn isLocalUrl(url: []const u8) bool {
    return std.mem.startsWith(u8, url, "http://127.0.0.1") or std.mem.startsWith(u8, url, "http://localhost") or std.mem.startsWith(u8, url, "http://[::1]");
}

fn providerCred(a: Allocator, io: Io, env: *const std.process.Environ.Map, agent_dir: []const u8, provider_in: []const u8, flag_key: []const u8, flag_base: []const u8) CredStatus {
    const provider = lowerDup(a, std.mem.trim(u8, provider_in, " \t\r\n"));
    const cfg_file = config.loadConfigFile(a, io, agent_dir);
    var auth = config.loadAuth(a, io, env, agent_dir);
    defer auth.deinit();
    const entry = auth.get(provider);
    const preset = config.preset(provider);
    const custom = cfg_file.providers.get(provider);
    const env_name = providerEnvName(cfg_file, provider);
    const env_key = if (env_name.len > 0) util.trimSpace(util.getenv(env, env_name)) else "";
    const jig_key = util.trimSpace(util.getenv(env, "JIG_API_KEY"));
    var key: []const u8 = "";
    if (flag_key.len > 0) {
        key = flag_key;
    } else if (entry) |e| {
        if (e.api_key.len > 0) key = a.dupe(u8, e.api_key) catch "";
    }
    if (key.len == 0) {
        if (custom) |c| {
            if (c.api_key.len > 0) key = c.api_key;
        }
    }
    if (key.len == 0 and env_key.len > 0) key = env_key;
    if (key.len == 0 and jig_key.len > 0) key = jig_key;
    var base_url: []const u8 = "";
    if (flag_base.len > 0) {
        base_url = flag_base;
    } else if (entry) |e| {
        if (e.base_url.len > 0) base_url = a.dupe(u8, e.base_url) catch "";
    }
    const active_top = cfg_file.provider.len == 0 or std.ascii.eqlIgnoreCase(cfg_file.provider, provider);
    if (base_url.len == 0 and active_top and cfg_file.base_url.len > 0) base_url = cfg_file.base_url;
    if (base_url.len == 0) {
        if (custom) |c| {
            if (c.base_url.len > 0) base_url = c.base_url;
        }
    }
    if (base_url.len == 0) {
        if (preset) |p| base_url = p.base_url;
    }
    const source = credentialSource(a, env, cfg_file, provider, key, flag_key);
    const ready = key.len > 0 or isLocalUrl(base_url);
    return .{ .provider = provider, .key = key, .base_url = base_url, .source = source, .ready = ready };
}

fn cmdAuthCheck(o: Options, a: Allocator, io: Io, env: *const std.process.Environ.Map, agent_dir: []const u8, provider_in: []const u8) u8 {
    const target = std.mem.trim(u8, provider_in, " \t\r\n");
    var status: CredStatus = undefined;
    if (target.len > 0) {
        status = providerCred(a, io, env, agent_dir, target, o.api_key, o.base_url);
    } else {
        const cfg_file = config.loadConfigFile(a, io, agent_dir);
        var auth = config.loadAuth(a, io, env, agent_dir);
        defer auth.deinit();
        const settings: config.Settings = .{
            .agent_dir = agent_dir,
            .cwd = ".",
            .model_ref = o.model,
            .provider = o.provider,
            .effort = if (o.thinking.len > 0) o.thinking else "high",
            .api_key = o.api_key,
            .base_url = o.base_url,
            .wire = o.wire,
        };
        const resolved = config.resolveModel(a, env, &auth, cfg_file, settings) catch {
            eprint(io, "error: cannot resolve model\n", .{});
            return 1;
        };
        const provider = resolved.model.provider;
        const source = credentialSource(a, env, cfg_file, provider, resolved.model.api_key, o.api_key);
        status = .{
            .provider = provider,
            .key = resolved.model.api_key,
            .base_url = resolved.model.base_url,
            .source = source,
            .ready = !resolved.auth_missing,
        };
    }
    if (o.json_single) {
        const obj = json.object(a, .{
            .provider = status.provider,
            .status = if (status.ready) "ready" else "not_ready",
            .source = status.source,
            .base_url = status.base_url,
        }) catch return 1;
        const txt = json.stringifyOpts(a, obj, .{}) catch return 1;
        stdout(io, txt);
        stdout(io, "\n");
    } else {
        var out: std.ArrayList(u8) = .empty;
        out.print(a, "{s}\n", .{if (status.ready) "ready" else "not_ready"}) catch {};
        stdout(io, out.items);
    }
    return if (status.ready) 0 else 1;
}

fn cmdAuthStatus(o: Options, a: Allocator, io: Io, env: *const std.process.Environ.Map, agent_dir: []const u8) u8 {
    const cfg_file = config.loadConfigFile(a, io, agent_dir);
    var auth = config.loadAuth(a, io, env, agent_dir);
    defer auth.deinit();
    const settings: config.Settings = .{
        .agent_dir = agent_dir,
        .cwd = ".",
        .model_ref = o.model,
        .provider = o.provider,
        .effort = if (o.thinking.len > 0) o.thinking else "high",
        .api_key = o.api_key,
        .base_url = o.base_url,
        .wire = o.wire,
    };
    const resolved = config.resolveModel(a, env, &auth, cfg_file, settings) catch {
        eprint(io, "error: cannot resolve model\n", .{});
        return 1;
    };
    const provider = resolved.model.provider;
    const source = credentialSource(a, env, cfg_file, provider, resolved.model.api_key, o.api_key);
    const ready = !resolved.auth_missing;
    const path = util.join(a, &.{ agent_dir, "auth.json" }) catch "";
    if (o.json_single) {
        const obj = json.object(a, .{
            .provider = provider,
            .model = resolved.model.id,
            .base_url = resolved.model.base_url,
            .thinking = settings.effort,
            .status = if (ready) "ready" else "not_ready",
            .source = source,
            .agent_dir = agent_dir,
            .auth_path = path,
        }) catch return 1;
        const txt = json.stringifyOpts(a, obj, .{}) catch return 1;
        stdout(io, txt);
        stdout(io, "\n");
    } else {
        var out: std.ArrayList(u8) = .empty;
        out.print(a, "provider: {s}\nmodel: {s}/{s}\nbase_url: {s}\nthinking: {s}\ncredential: {s} ({s})\nagent_dir: {s}\nauth_file: {s}\n", .{
            provider, provider, resolved.model.id, resolved.model.base_url, settings.effort, if (ready) "ready" else "not_ready", source, agent_dir, path,
        }) catch {};
        stdout(io, out.items);
    }
    return if (ready) 0 else 1;
}

fn authList(a: Allocator, io: Io, env: *const std.process.Environ.Map, agent_dir: []const u8) u8 {
    const cfg_file = config.loadConfigFile(a, io, agent_dir);
    var auth = config.loadAuth(a, io, env, agent_dir);
    defer auth.deinit();
    var names: std.ArrayList([]const u8) = .empty;
    var it = auth.entries.iterator();
    while (it.next()) |e| {
        if (e.value_ptr.api_key.len > 0 or e.value_ptr.base_url.len > 0) names.append(a, e.key_ptr.*) catch {};
    }
    // Custom providers defined only in config.json (key or env name).
    var pit = cfg_file.providers.iterator();
    while (pit.next()) |e| {
        if (auth.entries.contains(e.key_ptr.*)) continue;
        const c = e.value_ptr.*;
        const has_env = c.env.len > 0 and util.trimSpace(util.getenv(env, c.env)).len > 0;
        if (c.api_key.len == 0 and !has_env) continue;
        names.append(a, e.key_ptr.*) catch {};
    }
    std.mem.sort([]const u8, names.items, {}, struct {
        fn less(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.less);
    var out: std.ArrayList(u8) = .empty;
    if (names.items.len == 0) {
        out.appendSlice(a, "No credentials configured. Run `jig login <provider>`.\n") catch {};
    }
    for (names.items) |name| {
        var key: []const u8 = "";
        var base_url: []const u8 = "";
        if (auth.get(name)) |entry| {
            key = entry.api_key;
            base_url = entry.base_url;
        }
        if (cfg_file.providers.get(name)) |c| {
            if (key.len == 0) {
                if (c.api_key.len > 0) key = c.api_key else if (c.env.len > 0) key = util.trimSpace(util.getenv(env, c.env));
            }
            if (base_url.len == 0) base_url = c.base_url;
        }
        const source = credentialSource(a, env, cfg_file, name, key, "");
        out.print(a, "{s}\t{s}\t{s}", .{ name, maskKey(a, key), source }) catch {};
        if (base_url.len > 0) out.print(a, "\tbase_url={s}", .{base_url}) catch {};
        out.append(a, '\n') catch {};
    }
    stdout(io, out.items);
    return 0;
}

fn cmdAuth(o: Options, gpa: Allocator, io: Io, env: *const std.process.Environ.Map) u8 {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const agent_dir = config.resolveAgentDir(a, io, env, o.agent_dir) catch return 1;
    const sub = o.sub_args.items;
    var action: []const u8 = "login";
    var provider: []const u8 = o.provider;
    if (sub.len > 0) {
        const first = lowerDup(a, sub[0]);
        if (std.mem.eql(u8, first, "login") or std.mem.eql(u8, first, "logout") or std.mem.eql(u8, first, "check") or
            std.mem.eql(u8, first, "status") or std.mem.eql(u8, first, "list") or std.mem.eql(u8, first, "whoami"))
        {
            action = first;
            if (sub.len > 1 and provider.len == 0) provider = sub[1];
        } else {
            provider = sub[0];
        }
    }
    if (std.mem.eql(u8, action, "login")) return authLogin(o, a, io, env, agent_dir, provider);
    if (std.mem.eql(u8, action, "logout") or std.mem.eql(u8, action, "remove")) return authLogout(a, io, env, agent_dir, provider);
    if (std.mem.eql(u8, action, "check")) return cmdAuthCheck(o, a, io, env, agent_dir, provider);
    if (std.mem.eql(u8, action, "status") or std.mem.eql(u8, action, "whoami")) return cmdAuthStatus(o, a, io, env, agent_dir);
    if (std.mem.eql(u8, action, "list")) return authList(a, io, env, agent_dir);
    eprint(io, "usage: jig auth <login|logout|check|status|list> [options]\n", .{});
    return 2;
}

fn cmdDoctor(o: Options, gpa: Allocator, io: Io, env: *const std.process.Environ.Map) u8 {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var ctx = initContext(o, gpa, io, env) catch |e| {
        eprint(io, "jig doctor: initialization failed: {s}\n", .{@errorName(e)});
        return 1;
    };
    defer ctx.auth.deinit();
    var out: std.ArrayList(u8) = .empty;
    out.print(a, "jig {s} doctor\n", .{version}) catch {};
    out.print(a, "cwd: {s}\nagent dir: {s}\nmodel: {s}/{s} ({s})\n", .{ ctx.cwd, ctx.agent_dir, ctx.model.provider, ctx.model.id, @tagName(ctx.model.wire) }) catch {};
    out.print(a, "base url: {s}\napi key: {s}\ncredential source: {s}\n", .{ ctx.model.base_url, if (ctx.model.api_key.len > 0) "configured" else "missing", credentialSource(a, env, ctx.cfg_file, ctx.model.provider, ctx.model.api_key, o.api_key) }) catch {};
    if (ctx.auth_missing) out.appendSlice(a, "warning: no API key for this provider\n") catch {};
    var sk = skills_mod.Registry.init(gpa);
    defer sk.deinit();
    if (!ctx.settings.no_skills) sk.load(io, ctx.agent_dir, ctx.cwd);
    out.print(a, "skills: {d}\n", .{sk.list.items.len}) catch {};
    for (sk.list.items) |s| out.print(a, "  - {s}\n", .{s.name}) catch {};
    const mcp_path = util.join(a, &.{ ctx.agent_dir, "mcp.json" }) catch "";
    if (mcp_path.len > 0) {
        if (util.readFile(a, io, mcp_path, 4 << 20)) |raw| {
            if (mcp_mod.parseConfig(a, raw)) |cfgs| {
                out.print(a, "mcp servers: {d}\n", .{cfgs.len}) catch {};
                for (cfgs) |c| {
                    const target = if (c.transport == .http) c.url else c.command;
                    out.print(a, "  - {s} ({s}, {s}): {s}\n", .{ c.name, @tagName(c.transport), @tagName(c.exposure), target }) catch {};
                }
            } else |_| {}
        }
    }
    const sbox_net_raw = if (ctx.settings.sandbox_net.len > 0) ctx.settings.sandbox_net else util.trimSpace(util.getenv(ctx.env, "JIG_SANDBOX_NET"));
    const sbox_net_on = sandbox_mod.networkEnabled(sandbox_mod.parseMode(ctx.settings.sandbox), sandbox_mod.parseNet(sbox_net_raw));
    out.print(a, "sandbox mode: {s}\npermission mode: {s}\nsandbox network: {s}\n", .{ ctx.settings.sandbox, ctx.settings.mode, if (sbox_net_on) "on" else "off" }) catch {};
    const audit_path = util.join(a, &.{ ctx.agent_dir, "audit", "audit.log" }) catch "";
    if (audit_path.len > 0) {
        if (util.readFile(a, io, audit_path, 64 << 20)) |raw| {
            if (raw.len == 0) {
                out.appendSlice(a, "audit: empty\n") catch {};
            } else if (audit_mod.Log.verify(a, io, audit_path)) |v| {
                if (v.ok) out.print(a, "audit: ok ({d} entries)\n", .{v.entries}) catch {} else out.print(a, "audit: BROKEN at line {d} ({s})\n", .{ v.bad_line, audit_path }) catch {};
            } else |_| out.appendSlice(a, "audit: unreadable\n") catch {};
        } else out.appendSlice(a, "audit: none yet\n") catch {};
    }
    stdout(io, out.items);
    return 0;
}

fn cmdAudit(o: Options, gpa: Allocator, io: Io, env: *const std.process.Environ.Map) u8 {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const sub = o.sub_args.items;
    if (sub.len > 0 and !std.mem.eql(u8, sub[0], "verify")) {
        eprint(io, "usage: jig audit verify [path] [--agent-dir DIR]\n", .{});
        return 2;
    }
    var path: []const u8 = "";
    if (sub.len > 1) {
        path = sub[1];
    } else {
        const agent_dir = config.resolveAgentDir(a, io, env, o.agent_dir) catch return 1;
        path = util.join(a, &.{ agent_dir, "audit", "audit.log" }) catch return 1;
    }
    if (util.readFile(a, io, path, 64 << 20) == null) {
        eprint(io, "audit: missing or unreadable: {s}\n", .{path});
        return 1;
    }
    const res = audit_mod.Log.verify(a, io, path) catch {
        eprint(io, "audit: cannot verify {s}\n", .{path});
        return 1;
    };
    if (res.ok) {
        var out: std.ArrayList(u8) = .empty;
        out.print(a, "audit chain OK: {s} ({d} entries)\n", .{ path, res.entries }) catch {};
        stdout(io, out.items);
        return 0;
    }
    eprint(io, "audit: BROKEN at line {d}: {s}\n", .{ res.bad_line, path });
    return 1;
}

fn cmdMcp(o: Options, gpa: Allocator, io: Io, env: *const std.process.Environ.Map) u8 {
    const a = gpa;
    const agent_dir = config.resolveAgentDir(a, io, env, o.agent_dir) catch return 1;
    const p = util.join(a, &.{ agent_dir, "mcp.json" }) catch return 1;
    const raw = util.readFile(a, io, p, 4 << 20) orelse {
        eprint(io, "No MCP servers configured ({s} missing).\n", .{p});
        return 0;
    };
    const cfgs = mcp_mod.parseConfig(a, raw) catch {
        eprint(io, "error: invalid mcp.json\n", .{});
        return 1;
    };
    var out: std.ArrayList(u8) = .empty;
    if (cfgs.len == 0) out.appendSlice(a, "No MCP servers configured.\n") catch {};
    for (cfgs) |c| {
        if (c.transport == .http) {
            out.print(a, "{s}\thttp\t{s}\t{s}\n", .{ c.name, @tagName(c.exposure), c.url }) catch {};
        } else {
            out.print(a, "{s}\tstdio\t{s}\t{s}", .{ c.name, @tagName(c.exposure), c.command }) catch {};
            for (c.args) |arg| out.print(a, " {s}", .{arg}) catch {};
            out.append(a, '\n') catch {};
        }
    }
    stdout(io, out.items);
    return 0;
}

fn cmdSkills(o: Options, gpa: Allocator, io: Io, env: *const std.process.Environ.Map) u8 {
    const a = gpa;
    const agent_dir = config.resolveAgentDir(a, io, env, o.agent_dir) catch return 1;
    const cwd = std.process.currentPathAlloc(io, a) catch ".";
    var reg = skills_mod.Registry.init(gpa);
    defer reg.deinit();
    reg.load(io, agent_dir, cwd);
    var out: std.ArrayList(u8) = .empty;
    if (reg.list.items.len == 0) out.appendSlice(a, "No skills installed.\n") catch {};
    for (reg.list.items) |s| out.print(a, "{s}\t{s}\t{s}\n", .{ s.name, util.firstLine(s.description, 120), s.path }) catch {};
    stdout(io, out.items);
    return 0;
}

fn joinArgs(a: Allocator, args: []const []const u8) []const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (args, 0..) |arg, i| {
        if (i > 0) out.append(a, ' ') catch {};
        out.appendSlice(a, arg) catch {};
    }
    return out.items;
}

fn cmdSessions(o: Options, gpa: Allocator, io: Io, env: *const std.process.Environ.Map) u8 {
    const a = gpa;
    const agent_dir = config.resolveAgentDir(a, io, env, o.agent_dir) catch return 1;
    const sub = o.sub_args.items;
    const action = if (sub.len > 0) sub[0] else "list";
    if (std.mem.eql(u8, action, "list")) {
        const infos = session_mod.list(a, io, agent_dir);
        if (infos.len == 0) {
            eprint(io, "No saved sessions.\n", .{});
            return 0;
        }
        var out: std.ArrayList(u8) = .empty;
        for (infos) |inf| {
            out.print(a, "{s}\t{s}\t{d} msgs\tmodel={s}\tcwd={s}\n", .{ inf.id, inf.title, inf.message_count, inf.model, inf.cwd }) catch {};
        }
        stdout(io, out.items);
        return 0;
    }
    if (std.mem.eql(u8, action, "search")) {
        if (sub.len < 2) {
            eprint(io, "error: sessions search requires a query\n", .{});
            return 2;
        }
        const query = joinArgs(a, sub[1..]);
        const hits = session_mod.search(a, io, agent_dir, query);
        if (hits.len == 0) {
            eprint(io, "No matching sessions.\n", .{});
            return 0;
        }
        var out: std.ArrayList(u8) = .empty;
        for (hits) |hit| {
            out.print(a, "{s}\t{s}\t{d} msgs\tmodel={s}\tcwd={s}\n", .{ hit.info.id, hit.info.title, hit.info.message_count, hit.info.model, hit.info.cwd }) catch {};
            if (hit.snippet.len > 0) out.print(a, "  {s}\n", .{hit.snippet}) catch {};
        }
        stdout(io, out.items);
        return 0;
    }
    if (std.mem.eql(u8, action, "rename")) {
        if (sub.len < 3) {
            eprint(io, "error: sessions rename requires <id> <new title>\n", .{});
            return 2;
        }
        const title = joinArgs(a, sub[2..]);
        session_mod.rename(a, io, agent_dir, sub[1], title) catch |e| {
            eprint(io, "error: cannot rename session: {s}\n", .{@errorName(e)});
            return 1;
        };
        var out: std.ArrayList(u8) = .empty;
        out.print(a, "Renamed {s} to {s}\n", .{ sub[1], title }) catch {};
        stdout(io, out.items);
        return 0;
    }
    if (std.mem.eql(u8, action, "export")) {
        if (sub.len < 2) {
            eprint(io, "error: sessions export requires <id>\n", .{});
            return 2;
        }
        const sess = session_mod.Session.load(gpa, io, agent_dir, sub[1]) catch |e| {
            eprint(io, "error: cannot load session: {s}\n", .{@errorName(e)});
            return 1;
        };
        defer sess.deinit();
        const md = session_mod.exportMarkdown(a, sess.messages.items) catch {
            eprint(io, "error: out of memory\n", .{});
            return 1;
        };
        stdout(io, md);
        return 0;
    }
    eprint(io, "error: unknown sessions action '{s}' (use list, search, rename, or export)\n", .{action});
    return 2;
}

fn cmdListModels(io: Io, a: Allocator, env: *const std.process.Environ.Map, o: Options) u8 {
    var out: std.ArrayList(u8) = .empty;
    for (config.presets) |p| {
        if (p.models.len == 0) {
            out.print(a, "{s}/{s} (default wire {s}, base {s})\n", .{ p.name, p.default_model, config.wireName(p.wire), p.base_url }) catch {};
            continue;
        }
        for (p.models) |m| {
            var buf: [64]u8 = undefined;
            const ctx = util.humanTokens(&buf, m.context_window);
            out.print(a, "{s}/{s}\tctx {s}\tmax_out {d}{s}\n", .{ p.name, m.id, ctx, m.max_output, if (m.reasoning) "\treasoning" else "" }) catch {};
        }
    }
    const agent_dir = config.resolveAgentDir(a, io, env, o.agent_dir) catch "";
    if (agent_dir.len > 0) {
        const cfg = config.loadConfigFile(a, io, agent_dir);
        var names: std.ArrayList([]const u8) = .empty;
        var it = cfg.providers.iterator();
        while (it.next()) |e| {
            if (config.preset(e.key_ptr.*) != null) continue;
            names.append(a, e.key_ptr.*) catch {};
        }
        std.mem.sort([]const u8, names.items, {}, struct {
            fn less(_: void, x: []const u8, y: []const u8) bool {
                return std.mem.lessThan(u8, x, y);
            }
        }.less);
        for (names.items) |name| {
            const c = cfg.providers.get(name) orelse continue;
            const model = if (c.model.len > 0) c.model else "?";
            out.print(a, "{s}/{s}\tctx {d}\tmax_out {d}\twire {s}\tbase {s}{s}\n", .{
                name,                                                    model,
                if (c.context_window > 0) c.context_window else 128_000, if (c.max_output > 0) c.max_output else 16_384,
                config.wireName(c.wire orelse .completions),             c.base_url,
                if (c.reasoning orelse true) "\treasoning" else "",
            }) catch {};
        }
    }
    stdout(io, out.items);
    return 0;
}

pub fn run(init: std.process.Init) u8 {
    const gpa = init.gpa;
    const io = init.io;
    const env = init.environ_map;
    const arena = init.arena.allocator();
    const args = init.minimal.args.toSlice(arena) catch return 1;
    if (args.len > 1 and std.mem.eql(u8, args[1], "__sandbox")) return sandbox_mod.helperMain(arena, io, args[2..]);
    term.consoleInit();
    const argv = if (args.len > 1) args[1..] else args[0..0];
    const parsed = parseArgs(arena, argv) catch |e| {
        eprint(io, "jig: {s}\n", .{@errorName(e)});
        return 1;
    };
    const o = switch (parsed) {
        .ok => |v| v,
        .err => |msg| {
            eprint(io, "error: {s}\n", .{msg});
            eprint(io, "Usage: jig [options] [prompt...]\nRun `jig --help` for the full option list.\n", .{});
            return 2;
        },
    };
    switch (o.command) {
        .help => {
            stdout(io, helpFor(o.help_topic));
            return 0;
        },
        .version => {
            eprint(io, "jig {s}\n", .{version});
            return 0;
        },
        .list_models => return cmdListModels(io, arena, env, o),
        .auth => return cmdAuth(o, arena, io, env),
        .doctor => return cmdDoctor(o, arena, io, env),
        .mcp => return cmdMcp(o, arena, io, env),
        .skills => return cmdSkills(o, arena, io, env),
        .sessions => return cmdSessions(o, arena, io, env),
        .audit => return cmdAudit(o, arena, io, env),
        .serve => return server_mod.run(o, gpa, io, env),
        .run => {
            if (o.mode_flag.len == 0 and o.prompt_parts.items.len == 0) {
                // No prompt: interactive TUI when attached to a terminal, else stdin headless.
                if (isTty()) {
                    const tui_mod = @import("tui.zig");
                    return tui_mod.run(o, gpa, io, env);
                }
            }
            return runHeadless(o, gpa, io, env);
        },
    }
}

fn isTty() bool {
    return term.stdinIsTty() and term.stdoutIsTty();
}

fn stdinIsTty() bool {
    return term.stdinIsTty();
}
