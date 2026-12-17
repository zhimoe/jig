/* libjig — embed the jig agent kernel over a C ABI.
 *
 * Build with `zig build lib` -> zig-out/lib/libjig.{so,dylib,dll} and
 * zig-out/include/jig.h. The Python SDK exposes this same ABI through
 * `jig_sdk.FfiClient` (ctypes, no third-party dependencies).
 *
 * Returned char* strings are malloc'd; release them with jig_free().
 * jig_prompt()/jig_prompt_with_images() block for the whole turn. A handle
 * must be used from one thread at a time; jig_cancel() may be called from
 * another thread to stop an active turn.
 *
 * Event strings are valid only for the duration of the callback and are
 * never NULL (unused fields are ""). Permission modes are `auto` (safe
 * autonomous, no prompts) and `yolo` (full access with hard safety denials);
 * interactive approvals do not exist.
 */
#ifndef JIG_H
#define JIG_H
#include <stddef.h>
#ifdef __cplusplus
extern "C" {
#endif

typedef struct jig_client jig_client;

enum jig_event_kind {
    JIG_EVENT_TEXT = 0,
    JIG_EVENT_THINKING = 1,
    JIG_EVENT_TOOL_START = 2,
    JIG_EVENT_TOOL_END = 3,
    JIG_EVENT_TURN_END = 4,
    JIG_EVENT_AGENT_END = 5,
    JIG_EVENT_STATUS = 6
};

struct jig_event {
    int kind;                   /* enum jig_event_kind */
    int is_error;               /* tool_end: tool failed */
    const char *session_id;
    const char *tool_id;        /* tool_start / tool_end */
    const char *tool_name;
    const char *text;           /* text / thinking / status / tool_end content */
    const char *input_json;     /* tool_start input */
    const char *stop_reason;    /* turn_end / agent_end */
    const char *error;          /* agent_end error, "" when none */
    const char *final_text;     /* agent_end */
    long long tokens_in;        /* turn_end / agent_end */
    long long tokens_out;
    long long cache_read;
    double cost_usd;
    int steps;                  /* agent_end */
};

typedef void (*jig_event_cb)(void *user, const struct jig_event *event);

const char *jig_version(void);

/* options_json keys (all optional):
 *   cwd, agent_dir, provider, model, base_url, api_key,
 *   mode (auto|yolo, default auto), effort, sandbox, sandbox_net (on|off|auto), goal,
 *   max_turns (default 80), max_cost (USD budget, 0 = off), system_prompt,
 *   persist_session (bool), resume_session_id (must exist when provided; restores
 *   session provider/model/effort/mode/goal unless explicit options override),
 *   mcp, skills, context_files, project_hooks, subagents, web_tools,
 *   browser_tools, codemode (bool).
 * On failure returns NULL and, when err_out != NULL, stores a malloc'd message. */
jig_client *jig_open(const char *options_json, char **err_out);
void jig_close(jig_client *client);
void jig_free(void *ptr);

/* Runs one turn and returns a malloc'd JSON result:
 *   {"stop_reason","error","final_text","steps","tokens_in","tokens_out",
 *    "cache_read","cost_usd"}. NULL on out-of-memory. */
char *jig_prompt(jig_client *client, const char *text, jig_event_cb cb, void *user);
/* images_json: JSON array of {"media_type","data"} (base64), or NULL. */
char *jig_prompt_with_images(jig_client *client, const char *text, const char *images_json,
                             jig_event_cb cb, void *user);

void jig_cancel(jig_client *client);

/* -> {"model":{"provider","id","ref"},"mode","effort","goal","auth_missing",
 *      "messages","session_id","vision","usage":{...},"skills","mcp_servers"}
 * or NULL */
char *jig_status(jig_client *client);
/* Returns 0 on success, -1 for an invalid mode (only auto and yolo exist). */
int jig_set_mode(jig_client *client, const char *mode);
/* -> {"compacted":bool,"messages":N} or NULL */
char *jig_compact(jig_client *client);
/* Non-blocking preflight when dry_run != 0; returns a malloc'd JSON
 * RewindResult (ok/pending/conflicts/failures/...). NULL on OOM. */
char *jig_rewind(jig_client *client, size_t keep_len, int dry_run);
/* -> malloc'd session id, or "" when sessions are disabled. */
char *jig_session_id(jig_client *client);

#ifdef __cplusplus
}
#endif
#endif
