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
    printf("C ABI smoke ok: jig %s status=%s\n", version, status);
    jig_free(status);
    jig_close(client);
    return 0;
}
