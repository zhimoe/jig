/* Minimal C consumer of include/jig.h: verifies the header and shared library
 * agree on the ABI without network access. */
#include "jig.h"
#include <stdio.h>
#include <string.h>

int main(void) {
    const char *version = jig_version();
    if (!version || !version[0]) {
        fprintf(stderr, "jig_version returned empty\n");
        return 1;
    }
    char *err = NULL;
    const char *options =
        "{\"cwd\":\".\",\"agent_dir\":\"/tmp/jig-c-abi-smoke\","
        "\"provider\":\"deepseek\",\"model\":\"mock\",\"api_key\":\"k\","
        "\"base_url\":\"http://127.0.0.1:1\",\"mcp\":false,\"skills\":false,"
        "\"max_turns\":0}";
    jig_client *client = jig_open(options, &err);
    if (!client) {
        fprintf(stderr, "jig_open failed: %s\n", err ? err : "(no error)");
        jig_free(err);
        return 2;
    }
    char *status = jig_status(client);
    if (!status || !strstr(status, "\"provider\":\"deepseek\"") ||
        !strstr(status, "\"mode\":\"auto\"") || !strstr(status, "\"session_id\":")) {
        fprintf(stderr, "jig_status unexpected: %s\n", status ? status : "(null)");
        jig_free(status);
        jig_close(client);
        return 3;
    }
    /* Mode switching: only auto and yolo are accepted. */
    if (jig_set_mode(client, "yolo") != 0) {
        fprintf(stderr, "jig_set_mode(yolo) failed\n");
        jig_free(status);
        jig_close(client);
        return 4;
    }
    char *status2 = jig_status(client);
    if (!status2 || !strstr(status2, "\"mode\":\"yolo\"")) {
        fprintf(stderr, "jig_status after set_mode unexpected: %s\n", status2 ? status2 : "(null)");
        jig_free(status2);
        jig_free(status);
        jig_close(client);
        return 5;
    }
    if (jig_set_mode(client, "ask") == 0 || jig_set_mode(client, "plan") == 0) {
        fprintf(stderr, "legacy ask/plan modes were accepted\n");
        jig_free(status2);
        jig_free(status);
        jig_close(client);
        return 6;
    }
    printf("C ABI smoke ok: jig %s status=%s\n", version, status2);
    jig_free(status2);
    jig_free(status);
    jig_close(client);
    return 0;
}
