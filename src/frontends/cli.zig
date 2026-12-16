//! Command-line interface: headless run, JSON/JSONL output, auth, doctor,
//! mcp/skills inspection, and dispatchers for TUI/server/RPC/ACP modes.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const builtin = @import("builtin");
const json = @import("../support/json.zig");
const util = @import("../support/util.zig");
const config = @import("../provider/config.zig");
const provider_mod = @import("../provider/provider.zig");
const agent_mod = @import("../agent/agent.zig");
const observer_mod = @import("../agent/observer.zig");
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
    \\  jig auth <login|logout|check|status|list>  Manage provider credentials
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
    \\      --provider <name>     deepseek, openai, anthropic, openrouter, gemini,
    \\                            xai, groq
    \\      --thinking <level>    off, minimal, low, medium, high, xhigh, max (default high)
    \\                            alias: --effort
    \\      --agent-dir <dir>     Config, auth, skills, MCP, sessions and audit directory
    \\      --mode <mode>         text | json | rpc | acp   (json = JSONL events)
    \\      --output-format <f>   text | json | stream-json
    \\      --json                Print a single JSON result object
    \\      --output-schema <f>   Validate final JSON output against a JSON Schema subset
    \\      --output-file <f>     Write final text (or JSON) to a file
    \\      --max-turns <n>       Maximum model steps per turn (default 100)
    \\      --max-cost <usd>      Exit non-zero if the run's cost exceeds this budget
    \\      --timeout <sec>       Overall run timeout in seconds
    \\      --goal <condition>    Verify the final answer against a condition before finishing
    \\      --api-key <key>       Override provider API key
    \\      --base-url <url>      Override provider base URL
    \\      --list-models         List built-in models and exit
    \\
    \\Safety and tools:
    \\      --permission <mode>   ask | auto | plan | yolo (default auto)
    \\                            alias: --approval
    \\      --yolo                Skip approval prompts (still blocks catastrophic commands)
    \\                            alias: --full-access
    \\      --sandbox <mode>      off | read-only | workspace-write (default off)
    \\      --no-mcp              Do not load MCP servers from mcp.json (alias: --no-extensions)
    \\      --no-skills           Do not load skills
    \\      --no-context-files    Do not load AGENTS.md / .jig/AGENTS.md into the prompt
    \\      --no-prompt-templates Accepted for Pi CLI compatibility (no prompt templates)
    \\      --subagents           Enable the `task` sub-agent tool (explore/worker, worktree isolation)
    \\      --web-tools           Enable web_fetch (SSRF-safe HTTP fetch)
    \\      --allow-project-hooks Allow .jig/hooks.json in the workspace
    \\
    \\Sessions:
    \\      --no-session          Do not save the session, file checkpoints, or audit log
    \\  -c, --continue            Resume the latest session for this workspace
    \\      --resume <id>         Resume a saved session by id
    \\      --session <id>        Use a specific session id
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
    \\  DEEPSEEK_API_KEY, OPENAI_API_KEY, ANTHROPIC_API_KEY, OPENROUTER_API_KEY,
    \\  GEMINI_API_KEY, XAI_API_KEY, GROQ_API_KEY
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
    \\  --provider <name>, -m/--model <ref>, --thinking <level>, --base-url <url>, --api-key <key>
    \\  --permission <mode>, --yolo, --sandbox <mode>, --no-mcp, --no-skills, --no-context-files
    \\  --subagents, --web-tools, --allow-project-hooks, --max-turns <n>, --goal <condition>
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
    \\  POST   /api/sessions/:id/{mode,model,thinking,permission,compact,rewind,fork}
    \\
    \\Non-loopback binds require a bearer token. See docs/HTTP-API.md.
    \\
;

pub const auth_help =
    \\jig auth — manage provider API credentials (<agent-dir>/auth.json)
    \\
    \\Usage:
    \\  jig auth login [provider] [--api-key KEY] [--model REF] [--base-url URL]
    \\                            [--thinking LEVEL] [--agent-dir DIR]
    \\  jig auth logout <provider> [--agent-dir DIR]
    \\  jig auth check [provider] [--json] [--agent-dir DIR]
    \\  jig auth status [--json] [--agent-dir DIR]
    \\  jig auth list [--agent-dir DIR]
    \\  jig login ...                     Alias for `jig auth login`
    \\
    \\Providers: deepseek, openai, anthropic, openrouter, gemini, xai, groq
    \\
    \\Interactive login (no provider or --api-key): choose from a numbered
    \\provider list (default: deepseek), then enter the API key without echo.
    \\Pressing Enter on the key prompt uses the provider's environment variable.
    \\`--api-key '$ENV_VAR'` expands an environment variable.
    \\
    \\Login saves the key to <agent-dir>/auth.json (mode 0600) and the active
    \\provider, default model, thinking level, and base URL to
    \\<agent-dir>/config.json. `check` prints ready/not_ready (exit 0/1);
    \\`status` shows the resolved model and credential source; `list` shows
    \\stored/environment credentials with keys masked.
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
    \\--yolo, --sandbox, --no-mcp, --no-skills, --no-context-files.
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
    \\
    \\Sessions live in <agent-dir>/sessions/<id>.json and can be resumed
    \\with `jig --resume <id>`, `jig -c`, or the TUI `/resume` command.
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
    \\permission, status, set_mode, compact, new_session, shutdown.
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
    \\and permission requests for editor integrations.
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
    sandbox: []const u8 = "off",
    no_mcp: bool = false,
    no_skills: bool = false,
    no_session: bool = false,
    no_context_files: bool = false,
    no_prompt_templates: bool = false,
    max_turns: u32 = 100,
    timeout_sec: u32 = 0,
    max_cost: f64 = 0,
    api_key: []const u8 = "",
    base_url: []const u8 = "",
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
            if (std.mem.eql(u8, name, "--permission") or std.mem.eql(u8, name, "--approval")) {
                o.permission = argValue(args, &i, inline_val) orelse return .{ .err = "option --permission requires a value" };
                continue;
            }
            if (std.mem.eql(u8, name, "--sandbox")) {
                o.sandbox = argValue(args, &i, inline_val) orelse return .{ .err = "option --sandbox requires a value" };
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

fn buildSettings(o: Options, agent_dir: []const u8, cwd: []const u8) config.Settings {
    var mode: []const u8 = "auto";
    if (o.permission.len > 0) mode = o.permission;
    if (o.yolo) mode = "yolo";
    return .{
        .agent_dir = agent_dir,
        .cwd = cwd,
        .model_ref = o.model,
        .provider = o.provider,
        .effort = if (o.thinking.len > 0) o.thinking else "high",
        .max_tokens = 0,
        .api_key = o.api_key,
        .base_url = o.base_url,
        .mode = mode,
        .sandbox = o.sandbox,
        .no_mcp = o.no_mcp,
        .no_skills = o.no_skills,
        .no_session = o.no_session,
        .no_context_files = o.no_context_files,
        .max_turns = o.max_turns,
        .subagents = o.subagents,
        .web_tools = o.web_tools,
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

fn buildChildEnv(a: Allocator, base: *const std.process.Environ.Map, agent_dir: []const u8, cwd: []const u8) !std.process.Environ.Map {
    var env = try base.clone(a);
    try env.put("AI_AGENT", "jig");
    try env.put("JIG_WORKSPACE", cwd);
    try env.put("JIG_AGENT_DIR", agent_dir);
    try env.put("PAGER", "cat");
    try env.put("GIT_PAGER", "cat");
    // Never hand provider secrets to shell children.
    const secret_names = [_][]const u8{ "DEEPSEEK_API_KEY", "OPENAI_API_KEY", "ANTHROPIC_API_KEY", "OPENROUTER_API_KEY", "GEMINI_API_KEY", "XAI_API_KEY", "GROQ_API_KEY", "JIG_API_KEY" };
    for (secret_names) |n| _ = env.swapRemove(n);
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
    const settings = buildSettings(o, agent_dir, cwd);
    const resolved = try config.resolveModel(a, env, &auth, cfg_file, settings);
    const child_env = try buildChildEnv(a, env, agent_dir, cwd);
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
    if (ctx.auth_missing and ctx.settings.api_key.len == 0) {
        eprint(io, "error: no API key configured for provider '{s}'. Set the provider environment variable or run `jig auth login {s}`.\n", .{ ctx.model.provider, ctx.model.provider });
        return 1;
    }

    // Modes that own stdio must start before any stdin prompt reading.
    if (std.mem.eql(u8, o.mode_flag, "rpc")) return rpc_mod.run(&ctx);
    if (std.mem.eql(u8, o.mode_flag, "acp")) return acp_mod.run(&ctx);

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
            return rpc_mod.run(&ctx);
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
        var existing_id: []const u8 = o.resume_id;
        if (existing_id.len == 0 and o.session_id.len > 0) existing_id = o.session_id;
        if (existing_id.len == 0 and o.continue_session) existing_id = session_mod.latestForCwd(a, io, ctx.agent_dir, ctx.cwd) orelse "";
        if (existing_id.len > 0) {
            if (session_mod.Session.load(gpa, io, ctx.agent_dir, existing_id)) |loaded| {
                sess = loaded;
                agent.importMessages(loaded.messages.items);
                for (loaded.changes.items) |c| agent.recordTrackedChange(c.id, c.msg_id, c.path);
            } else |_| {}
        }
        if (sess == null) {
            sess = session_mod.Session.init(gpa, io, ctx.agent_dir, ctx.cwd, ctx.model.id, prompt) catch null;
        }
        if (sess) |sp| {
            _ = ctx.child_env.put("JIG_SESSION_ID", sp.id) catch {};
            sess_hook = .{ .sess = sp, .agent = agent };
            agent.on_change_ctx = &sess_hook;
            agent.on_change = SessionHook.onChange;
        }
    }

    if (o.goal.len > 0) agent.goal = a.dupe(u8, o.goal) catch o.goal;

    var text_obs: observer_mod.Text = .{ .gpa = gpa, .io = io };
    var jsonl_obs: observer_mod.Jsonl = undefined;
    const use_jsonl = mode == .jsonl or mode == .json_single;
    if (use_jsonl) {
        jsonl_obs = observer_mod.Jsonl.init(gpa, io);
        jsonl_obs.stream_deltas = false;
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

fn presetEnvName(provider: []const u8) []const u8 {
    if (config.preset(provider)) |p| return p.env;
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
    out.print(a, "  {d}) {s} (custom OpenAI-compatible endpoint)\n", .{ other_idx, "other" }) catch {};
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

fn authLogin(o: Options, a: Allocator, io: Io, env: *const std.process.Environ.Map, agent_dir: []const u8, provider_in: []const u8) u8 {
    const tty = isTty();
    var provider = lowerDup(a, std.mem.trim(u8, provider_in, " \t\r\n"));
    if (provider.len == 0) {
        provider = if (tty) promptProvider(a, io) else "deepseek";
    }
    if (provider.len == 0) return 2;
    if (std.mem.eql(u8, provider, "other")) {
        if (!tty) {
            eprint(io, "error: 'other' requires an interactive terminal; pass a provider name instead\n", .{});
            return 2;
        }
        const name = promptReadLine(a, io, "Provider name (e.g. moonshot): ", false);
        if (name.len == 0) return 2;
        provider = lowerDup(a, name);
    }
    const preset = config.preset(provider);
    var base_url = std.mem.trim(u8, o.base_url, " \t\r\n");
    var model_ref = std.mem.trim(u8, o.model, " \t\r\n");
    if (preset == null and tty) {
        if (base_url.len == 0) base_url = promptReadLine(a, io, "Base URL (e.g. https://api.example.com/v1): ", false);
        if (model_ref.len == 0) model_ref = promptReadLine(a, io, "Model ID: ", false);
    }
    if (model_ref.len == 0) {
        if (preset) |p| {
            if (provider.len == 0) {
                if (tty) {
                    provider = promptReadLine(a, io, "Provider ID: ", false);
                    if (provider.len == 0) return 2;
                }
            }
            model_ref = a.print("{s}/{s}", .{ provider, p.default_model }) catch provider;
        }
    }

    const env_name = if (preset) |p| p.env else "";
    const env_key = if (env_name.len > 0) util.trimSpace(util.getenv(env, env_name)) else "";
    var key = expandKey(env, o.api_key);
    var save_key = key.len > 0;
    var used_env = false;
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
    if (key.len == 0) {
        eprint(io, "error: no API key supplied. Pass --api-key or set {s}.\n", .{if (env_name.len > 0) env_name else "JIG_API_KEY"});
        return 1;
    }
    if (model_ref.len == 0) {
        eprint(io, "error: model id is required for custom provider '{s}' (pass --model)\n", .{provider});
        return 2;
    }

    if (save_key) {
        config.saveApiKeyWithBase(a, io, agent_dir, provider, key, base_url) catch |e| {
            eprint(io, "error: cannot save credentials: {s}\n", .{@errorName(e)});
            return 1;
        };
    }
    config.saveLoginConfig(a, io, agent_dir, provider, model_ref, std.mem.trim(u8, o.thinking, " \t\r\n"), base_url) catch |e| {
        eprint(io, "error: cannot write config: {s}\n", .{@errorName(e)});
        return 1;
    };

    var out: std.ArrayList(u8) = .empty;
    const auth_path = util.join(a, &.{ agent_dir, "auth.json" }) catch "";
    const cfg_path = util.join(a, &.{ agent_dir, "config.json" }) catch "";
    if (save_key) {
        out.print(a, "✓ Saved {s} API key to {s} (0600)\n", .{ provider, auth_path }) catch {};
    } else if (used_env) {
        out.print(a, "✓ Using {s} from environment ({s}); no key written to disk\n", .{ provider, env_name }) catch {};
    } else {
        out.print(a, "✓ {s} configured\n", .{provider}) catch {};
    }
    out.print(a, "  Active provider: {s} | Model: {s}", .{ provider, model_ref }) catch {};
    const effort = std.mem.trim(u8, o.thinking, " \t\r\n");
    if (effort.len > 0) out.print(a, " | Thinking: {s}", .{effort}) catch {};
    if (base_url.len > 0) out.print(a, " | Base URL: {s}", .{base_url}) catch {};
    out.print(a, "\n  Config: {s}\n", .{cfg_path}) catch {};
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

fn credentialSource(a: Allocator, env: *const std.process.Environ.Map, provider: []const u8, key: []const u8, flag_key: []const u8) []const u8 {
    if (key.len == 0) return "missing";
    if (flag_key.len > 0 and std.mem.eql(u8, flag_key, key)) return "flag";
    if (config.preset(provider)) |p| {
        if (p.env.len > 0) {
            const ev = util.trimSpace(util.getenv(env, p.env));
            if (ev.len > 0 and std.mem.eql(u8, ev, key)) return a.print("environment ({s})", .{p.env}) catch "environment";
        }
    }
    const jig = util.trimSpace(util.getenv(env, "JIG_API_KEY"));
    if (jig.len > 0 and std.mem.eql(u8, jig, key)) return "environment (JIG_API_KEY)";
    return "auth.json";
}

fn isLocalUrl(url: []const u8) bool {
    return std.mem.startsWith(u8, url, "http://127.0.0.1") or std.mem.startsWith(u8, url, "http://localhost") or std.mem.startsWith(u8, url, "http://[::1]");
}

fn providerCred(a: Allocator, io: Io, env: *const std.process.Environ.Map, agent_dir: []const u8, provider_in: []const u8, flag_key: []const u8, flag_base: []const u8) CredStatus {
    const provider = lowerDup(a, std.mem.trim(u8, provider_in, " \t\r\n"));
    var auth = config.loadAuth(a, io, env, agent_dir);
    defer auth.deinit();
    const entry = auth.get(provider);
    const preset = config.preset(provider);
    const env_key = if (preset) |p| util.trimSpace(util.getenv(env, p.env)) else "";
    const jig_key = util.trimSpace(util.getenv(env, "JIG_API_KEY"));
    var key: []const u8 = "";
    if (flag_key.len > 0) {
        key = flag_key;
    } else if (entry) |e| {
        if (e.api_key.len > 0) key = a.dupe(u8, e.api_key) catch "";
    }
    if (key.len == 0 and env_key.len > 0) key = env_key;
    if (key.len == 0 and jig_key.len > 0) key = jig_key;
    var base_url: []const u8 = "";
    if (flag_base.len > 0) {
        base_url = flag_base;
    } else if (entry) |e| {
        if (e.base_url.len > 0) base_url = a.dupe(u8, e.base_url) catch "";
    }
    if (base_url.len == 0) {
        if (preset) |p| base_url = p.base_url;
    }
    const source = credentialSource(a, env, provider, key, flag_key);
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
        };
        const resolved = config.resolveModel(a, env, &auth, cfg_file, settings) catch {
            eprint(io, "error: cannot resolve model\n", .{});
            return 1;
        };
        const provider = resolved.model.provider;
        const source = credentialSource(a, env, provider, resolved.model.api_key, o.api_key);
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
    };
    const resolved = config.resolveModel(a, env, &auth, cfg_file, settings) catch {
        eprint(io, "error: cannot resolve model\n", .{});
        return 1;
    };
    const provider = resolved.model.provider;
    const source = credentialSource(a, env, provider, resolved.model.api_key, o.api_key);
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
    var auth = config.loadAuth(a, io, env, agent_dir);
    defer auth.deinit();
    var names: std.ArrayList([]const u8) = .empty;
    var it = auth.entries.iterator();
    while (it.next()) |e| {
        if (e.value_ptr.api_key.len > 0 or e.value_ptr.base_url.len > 0) names.append(a, e.key_ptr.*) catch {};
    }
    std.mem.sort([]const u8, names.items, {}, struct {
        fn less(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.less);
    var out: std.ArrayList(u8) = .empty;
    if (names.items.len == 0) {
        out.appendSlice(a, "No credentials configured. Run `jig auth login <provider>`.\n") catch {};
    }
    for (names.items) |name| {
        const entry = auth.get(name) orelse continue;
        const source = credentialSource(a, env, name, entry.api_key, "");
        out.print(a, "{s}\t{s}\t{s}", .{ name, maskKey(a, entry.api_key), source }) catch {};
        if (entry.base_url.len > 0) out.print(a, "\tbase_url={s}", .{entry.base_url}) catch {};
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
    out.print(a, "base url: {s}\napi key: {s}\ncredential source: {s}\n", .{ ctx.model.base_url, if (ctx.model.api_key.len > 0) "configured" else "missing", credentialSource(a, env, ctx.model.provider, ctx.model.api_key, o.api_key) }) catch {};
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
    out.print(a, "sandbox mode: {s}\npermission mode: {s}\n", .{ o.sandbox, ctx.settings.mode }) catch {};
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

fn cmdSessions(o: Options, gpa: Allocator, io: Io, env: *const std.process.Environ.Map) u8 {
    const a = gpa;
    const agent_dir = config.resolveAgentDir(a, io, env, o.agent_dir) catch return 1;
    const dir_path = util.join(a, &.{ agent_dir, "sessions" }) catch return 1;
    var dir = Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch {
        eprint(io, "No saved sessions.\n", .{});
        return 0;
    };
    defer dir.close(io);
    var out: std.ArrayList(u8) = .empty;
    var it = dir.iterate();
    while (it.next(io) catch null) |e| {
        if (e.kind != .file) continue;
        out.print(a, "{s}\n", .{e.name}) catch {};
    }
    if (out.items.len == 0) out.appendSlice(a, "No saved sessions.\n") catch {};
    stdout(io, out.items);
    return 0;
}

fn cmdListModels(io: Io, gpa: Allocator) u8 {
    var out: std.ArrayList(u8) = .empty;
    for (config.presets) |p| {
        if (p.models.len == 0) {
            out.print(gpa, "{s}/{s} (default wire {s}, base {s})\n", .{ p.name, p.default_model, @tagName(p.wire), p.base_url }) catch {};
            continue;
        }
        for (p.models) |m| {
            var buf: [64]u8 = undefined;
            const ctx = util.humanTokens(&buf, m.context_window);
            out.print(gpa, "{s}/{s}\tctx {s}\tmax_out {d}{s}\n", .{ p.name, m.id, ctx, m.max_output, if (m.reasoning) "\treasoning" else "" }) catch {};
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
        .list_models => return cmdListModels(io, arena),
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
    if (builtin.target.os.tag == .windows) return false;
    return std.c.isatty(0) == 1 and std.c.isatty(1) == 1;
}

fn stdinIsTty() bool {
    if (builtin.target.os.tag == .windows) return false;
    return std.c.isatty(0) == 1;
}
