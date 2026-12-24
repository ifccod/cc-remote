#include "tr_tailscale.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

extern int tr_tailscale_query_with_bin(const char *ts_bin, tr_ts_status_t *out, uint16_t https_port);
extern int tr_tailscale_same_account_with_bin(const char *ts_bin, const char *peer_ip);
extern int tr_tailscale_serve_start_with_bin(const char *ts_bin, uint16_t local_port,
                                             uint16_t https_port, char *err_out, size_t err_cap);

#define CHECK(cond)                                                             \
    do {                                                                        \
        if (!(cond)) {                                                          \
            fprintf(stderr, "FAIL %s:%d: %s\n", __FILE__, __LINE__, #cond);     \
            return 1;                                                           \
        }                                                                       \
    } while (0)

static int write_script(const char *dir, const char *name, const char *body, char *out_path, size_t cap) {
    int n = snprintf(out_path, cap, "%s/%s", dir, name);
    if (n <= 0 || (size_t)n >= cap) return -1;
    FILE *f = fopen(out_path, "w");
    if (!f) return -1;
    if (fputs(body, f) == EOF) {
        fclose(f);
        return -1;
    }
    if (fclose(f) != 0) return -1;
    return chmod(out_path, 0700);
}

int main(void) {
    char tmpdir[] = "/tmp/tr-tailscale-test-XXXXXX";
    if (!mkdtemp(tmpdir)) {
        perror("mkdtemp");
        return 1;
    }

    char path[512];

    /* 1. Valid status JSON on stdout + version warning on stderr, exit 0 */
    const char *ok_warn_script =
        "#!/bin/sh\n"
        "echo 'Warning: client version \"1.104.7\" != tailscaled server version \"1.106.4\"' >&2\n"
        "cat <<'EOF'\n"
        "{\n"
        "  \"BackendState\": \"Running\",\n"
        "  \"Self\": {\n"
        "    \"HostName\": \"arch-box\",\n"
        "    \"DNSName\": \"arch-box.tailnet.ts.net.\",\n"
        "    \"TailscaleIPs\": [\"100.64.0.10\", \"fd7a:115c:a1e0::10\"]\n"
        "  },\n"
        "  \"Peer\": {\n"
        "    \"peer1\": {\n"
        "      \"ID\": \"p1\",\n"
        "      \"HostName\": \"laptop\",\n"
        "      \"DNSName\": \"laptop.tailnet.ts.net.\",\n"
        "      \"OS\": \"macOS\",\n"
        "      \"TailscaleIPs\": [\"100.64.0.11\"],\n"
        "      \"CurAddr\": \"192.168.1.5:41641\",\n"
        "      \"Online\": true\n"
        "    }\n"
        "  }\n"
        "}\n"
        "EOF\n";
    CHECK(write_script(tmpdir, "ts_ok_warn.sh", ok_warn_script, path, sizeof(path)) == 0);
    tr_ts_status_t st;
    CHECK(tr_tailscale_query_with_bin(path, &st, 7443) == 0);
    CHECK(st.available);
    CHECK(st.running);
    CHECK(strcmp(st.hostname, "arch-box") == 0);
    CHECK(strcmp(st.dns, "arch-box.tailnet.ts.net") == 0);
    CHECK(strcmp(st.ipv4, "100.64.0.10") == 0);
    CHECK(strcmp(st.url, "https://arch-box.tailnet.ts.net:7443") == 0);
    CHECK(st.peer_count == 1);
    CHECK(strcmp(st.peers[0].hostname, "laptop") == 0);
    CHECK(st.peers[0].online);
    unlink(path);

    /* 2. Malformed stdout, exit 0 */
    const char *bad_json_script =
        "#!/bin/sh\n"
        "echo 'not valid json'\n";
    CHECK(write_script(tmpdir, "ts_bad_json.sh", bad_json_script, path, sizeof(path)) == 0);
    CHECK(tr_tailscale_query_with_bin(path, &st, 7443) == -1);
    CHECK(st.available);
    CHECK(strcmp(st.error, "Invalid tailscale status JSON") == 0);
    unlink(path);

    /* 3. Nonzero exit (1 and 127) with stderr text and no stdout */
    const char *fail_script =
        "#!/bin/sh\n"
        "echo 'failed to connect to local tailscaled' >&2\n"
        "exit 1\n";
    CHECK(write_script(tmpdir, "ts_fail.sh", fail_script, path, sizeof(path)) == 0);
    CHECK(tr_tailscale_query_with_bin(path, &st, 7443) == -1);
    CHECK(strcmp(st.error, "tailscale is not running") == 0);
    unlink(path);

    const char *notfound_script =
        "#!/bin/sh\n"
        "exit 127\n";
    CHECK(write_script(tmpdir, "ts_127.sh", notfound_script, path, sizeof(path)) == 0);
    CHECK(tr_tailscale_query_with_bin(path, &st, 7443) == -1);
    CHECK(strcmp(st.error, "tailscale CLI not found") == 0);
    unlink(path);

    /* 4. Serve failure preserves stderr diagnostics with trailing newlines stripped */
    const char *serve_fail_script =
        "#!/bin/sh\n"
        "printf 'sending serve config: 401 Unauthorized: must be root to serve a path or Unix socket\\n\\n' >&2\n"
        "exit 1\n";
    CHECK(write_script(tmpdir, "ts_serve_fail.sh", serve_fail_script, path, sizeof(path)) == 0);
    char err[256] = {0};
    CHECK(tr_tailscale_serve_start_with_bin(path, 7442, 7443, err, sizeof(err)) == -1);
    CHECK(strcmp(err, "sending serve config: 401 Unauthorized: must be root to serve a path or Unix socket") == 0);
    unlink(path);

    /* 5. Serve success with stderr warning, exit 0 */
    const char *serve_ok_script =
        "#!/bin/sh\n"
        "echo 'Warning: client version mismatch' >&2\n"
        "exit 0\n";
    CHECK(write_script(tmpdir, "ts_serve_ok.sh", serve_ok_script, path, sizeof(path)) == 0);
    err[0] = '\0';
    CHECK(tr_tailscale_serve_start_with_bin(path, 7442, 7443, err, sizeof(err)) == 0);
    unlink(path);

    /* 6. Same account: equal owners, no tags, not shared in. IDs 1 apart are equal as doubles. */
#define ME "9007199254740992"
#define NEAR "9007199254740993"
    static const struct { const char *state, *self, *peer, *ip; int want; } accounts[] = {
        { "Running", "\"UserID\":" ME, "\"UserID\":" ME, "100.64.0.2", 1 },
        { "Running", "\"UserID\":" ME, "\"UserID\":" ME ",\"Tags\":[],\"ShareeNode\":false", "fd7a::2", 1 },
        { "Running", "\"UserID\":" ME, "\"UserID\":" NEAR, "100.64.0.2", 0 },
        { "Running", "\"UserID\":" ME, "\"UserID\":" ME ",\"Tags\":[\"tag:x\"]", "100.64.0.2", 0 },
        { "Running", "\"UserID\":" ME ",\"Tags\":[\"tag:x\"]", "\"UserID\":" ME, "100.64.0.2", 0 },
        { "Running", "\"UserID\":" ME, "\"UserID\":" ME ",\"ShareeNode\":true", "100.64.0.2", 0 },
        { "Running", "\"ID\":\"a\"", "\"ID\":\"b\"", "100.64.0.2", 0 },
        { "Running", "\"UserID\":" ME, "\"UserID\":" ME, "100.64.0.3", 0 },
        { "Stopped", "\"UserID\":" ME, "\"UserID\":" ME, "100.64.0.2", -1 },
    };
    for (size_t i = 0; i < sizeof(accounts) / sizeof(accounts[0]); ++i) {
        char script[1024];
        snprintf(script, sizeof(script),
                 "#!/bin/sh\necho '{\"BackendState\":\"%s\",\"Self\":{%s},\"Peer\":{\"k\":{%s,\"TailscaleIPs\":[\"100.64.0.2\",\"fd7a::2\"]}}}'\n",
                 accounts[i].state, accounts[i].self, accounts[i].peer);
        CHECK(write_script(tmpdir, "ts_account.sh", script, path, sizeof(path)) == 0);
        int got = tr_tailscale_same_account_with_bin(path, accounts[i].ip);
        if (got != accounts[i].want) fprintf(stderr, "account case %zu: got %d\n", i, got);
        CHECK(got == accounts[i].want);
        unlink(path);
    }
    CHECK(write_script(tmpdir, "ts_slow.sh", "#!/bin/sh\nexec sleep 20\n", path, sizeof(path)) == 0);
    CHECK(tr_tailscale_same_account_with_bin(path, "100.64.0.2") == -1);
    unlink(path);
    CHECK(write_script(tmpdir, "ts_bad.sh", "#!/bin/sh\necho oops\n", path, sizeof(path)) == 0);
    CHECK(tr_tailscale_same_account_with_bin(path, "100.64.0.2") == -1);
    unlink(path);
    CHECK(tr_tailscale_same_account_with_bin(NULL, "100.64.0.2") == -1);

    char plain[8][64], ordered[8][64];
    size_t n = tr_tailscale_local_ipv4s(plain, 7, NULL);
    CHECK(tr_tailscale_local_ipv4s(ordered, 8, "203.0.113.7") == n + 1);
    CHECK(strcmp(ordered[0], "203.0.113.7") == 0 && (n == 0 || strcmp(ordered[1], plain[0]) == 0));
    if (n > 0) { /* already one of ours: moved to the front, not listed twice */
        CHECK(tr_tailscale_local_ipv4s(ordered, 7, plain[n - 1]) == n);
        CHECK(strcmp(ordered[0], plain[n - 1]) == 0);
    }

    rmdir(tmpdir);
    puts("test_tailscale: all checks passed");
    return 0;
}
