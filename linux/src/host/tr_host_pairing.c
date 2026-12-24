#include "tr_host_internal.h"
#include "tr_proc.h"
#include "tr_settings.h"
#include "tr_tailscale.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

/* Lock order: host->mu, then host->pair_mu. */

static cc_pair_time_t pair_now(void) {
    cc_pair_time_t now = { .unix_s = (int64_t)time(NULL), .mono_s = tr_host_now_ms() / 1000 };
    return now;
}

static bool pair_random(uint8_t *out, size_t len) {
    return tr_host_random_bytes(out, len);
}

static bool pair_save(void *ctx, const char *text, size_t len) {
    (void)ctx;
    return tr_settings_write_pairing(text, len);
}

/* ---------- confirmation on this machine ---------- */

static bool prefer_chinese(void) {
    static const char *const vars[] = { "LC_ALL", "LC_MESSAGES", "LANG" };
    for (size_t i = 0; i < 3; ++i) {
        const char *v = getenv(vars[i]);
        if (v && v[0]) return strncmp(v, "zh", 2) == 0;
    }
    return false;
}

/* 1 = allow, 0 = reject, -1 = no answer (the request stays open until it expires). */
static int pair_ask(tr_host_t *host, const cc_pair_pending_t *item) {
    bool zh = prefer_chinese();
    const char *title = zh ? "CC 远程配对" : "CC Remote pairing";
    const char *allow = zh ? "允许" : "Allow";
    const char *deny = zh ? "拒绝" : "Reject";
    char text[CC_PAIR_NAME_CAP + 512];
    snprintf(text, sizeof(text),
             zh ? "“%s”请求控制这台电脑。\n\n配对码：%s\n\n请确认对方屏幕上显示的是同一个配对码，再点允许。"
                : "“%s” wants to control this computer.\n\nPairing code: %s\n\n"
                  "Allow only if the other device shows the same code.",
             item->name, item->code);

    int exit_code = -1;
    char *out = NULL;
    int answer = -1;
    if (tr_proc_find_in_path("zenity")) {
        char title_arg[96], text_arg[sizeof(text) + 16], ok_arg[64], cancel_arg[64];
        snprintf(title_arg, sizeof(title_arg), "--title=%s", title);
        snprintf(text_arg, sizeof(text_arg), "--text=%s", text);
        snprintf(ok_arg, sizeof(ok_arg), "--ok-label=%s", allow);
        snprintf(cancel_arg, sizeof(cancel_arg), "--cancel-label=%s", deny);
        const char *argv[] = { "zenity", "--question", "--no-markup", "--default-cancel", "--width=420",
                               title_arg, text_arg, ok_arg, cancel_arg, NULL };
        if (tr_proc_capture_cancellable(argv, CC_PAIR_PENDING_TTL_S * 1000, 4096, true, &host->pair_dismiss,
                                        &out, NULL, &exit_code) == 0) {
            /* 1 is also what zenity returns when it cannot reach a display, but then it says so. */
            if (exit_code == 0) answer = 1;
            else if (exit_code == 1 && !(out && strstr(out, "display"))) answer = 0;
        }
        free(out);
        out = NULL;
        if (answer >= 0 || atomic_load(&host->pair_dismiss)) return answer;
    }

    /* Notification bodies may be parsed as markup. */
    for (char *p = text; *p; ++p) {
        if (*p == '<' || *p == '>' || *p == '&') *p = ' ';
    }
    char allow_arg[64], deny_arg[64];
    snprintf(allow_arg, sizeof(allow_arg), "--action=allow=%s", allow);
    snprintf(deny_arg, sizeof(deny_arg), "--action=deny=%s", deny);
    const char *argv[] = { "notify-send", "-a", "CC Remote", "-u", "critical", allow_arg, deny_arg,
                           "--", title, text, NULL };
    if (tr_proc_capture_cancellable(argv, CC_PAIR_PENDING_TTL_S * 1000, 4096, false, &host->pair_dismiss,
                                    &out, NULL, &exit_code) == 0 && exit_code == 0 && out) {
        if (strncmp(out, "allow", 5) == 0) answer = 1;
        else if (strncmp(out, "deny", 4) == 0) answer = 0;
    }
    free(out);
    if (answer < 0 && !atomic_load(&host->pair_dismiss)) {
        fprintf(stderr, "[pairing] request not answered; run 'tailremote pair' on this machine to review it\n");
    }
    return answer;
}

static void close_device_sessions(tr_host_t *host, const char *device_id);

/* Tell whoever sits here that a device now connects without the passcode. True: remove it.
 * The notification stays until someone reacts, so it is still there when they come back. */
static bool pair_announce(tr_host_t *host, const char *name) {
    bool zh = prefer_chinese();
    const char *title = zh ? "已记住一台设备" : "Device remembered";
    char text[CC_PAIR_NAME_CAP + 256];
    snprintf(text, sizeof(text),
             zh ? "“%s”以后连接不用口令。不认识的话，请移除并重置口令。"
                : "“%s” can now connect without the passcode. If you don't recognize it, remove it and reset the passcode.",
             name);
    for (char *p = text; *p; ++p) {
        if (*p == '<' || *p == '>' || *p == '&') *p = ' ';
    }
    fprintf(stderr, "[pairing] remembered \"%s\"; 'tailremote pair' lists and removes devices\n", name);
    const char *argv[] = { "notify-send", "-a", "CC Remote", "-u", "critical",
                           zh ? "--action=remove=移除" : "--action=remove=Remove",
                           zh ? "--action=ok=知道了" : "--action=ok=OK", "--", title, text, NULL };
    int exit_code = -1;
    char *out = NULL;
    bool remove = false;
    if (tr_proc_capture_cancellable(argv, 12 * 3600 * 1000, 4096, false, &host->pair_dismiss, &out, NULL, &exit_code) == 0) {
        if (exit_code == 0) remove = out && strncmp(out, "remove", 6) == 0;
        else if (!atomic_load(&host->pair_dismiss)) tr_omarchy_notify(title, text); /* no action support */
    }
    free(out);
    return remove;
}

static void *pair_thread_main(void *arg) {
    tr_host_t *host = (tr_host_t *)arg;
    pthread_mutex_lock(&host->pair_mu);
    while (!host->pair_stop) {
        cc_pair_pending_t item;
        bool found = false;
        cc_pair_prune(&host->pair, pair_now());
        for (size_t i = 0; !found && i < host->pair.npending; ++i) {
            if (host->pair.pending[i].revealed && !host->pair.pending[i].prompted) {
                host->pair.pending[i].prompted = true;
                item = host->pair.pending[i];
                found = true;
            }
        }
        if (!found && host->pair_news_count > 0) {
            char id[CC_PAIR_ID_CAP], name[CC_PAIR_NAME_CAP];
            memcpy(id, host->pair_news[0].id, sizeof(id));
            memcpy(name, host->pair_news[0].name, sizeof(name));
            memmove(host->pair_news, host->pair_news + 1, --host->pair_news_count * sizeof(host->pair_news[0]));
            host->pair_announcing = true;
            atomic_store(&host->pair_dismiss, false);
            pthread_mutex_unlock(&host->pair_mu);
            bool remove = pair_announce(host, name);
            pthread_mutex_lock(&host->pair_mu);
            host->pair_announcing = false;
            if (remove && !host->pair_stop) {
                int status = cc_pair_revoke(&host->pair, id);
                pthread_mutex_unlock(&host->pair_mu);
                if (status == 200) close_device_sessions(host, id);
                else if (status != 404) tr_omarchy_notify("CC Remote", prefer_chinese() ? "没能移除这台设备。" : "The device could not be removed.");
                pthread_mutex_lock(&host->pair_mu);
            }
            continue;
        }
        if (!found) {
            pthread_cond_wait(&host->pair_cv, &host->pair_mu);
            continue;
        }
        snprintf(host->pair_asking, sizeof(host->pair_asking), "%s", item.id);
        atomic_store(&host->pair_dismiss, false);
        pthread_mutex_unlock(&host->pair_mu);
        int answer = pair_ask(host, &item);
        pthread_mutex_lock(&host->pair_mu);
        host->pair_asking[0] = '\0';
        if (host->pair_stop) break;
        if (answer == 1) {
            const cc_pair_device_t *device = NULL;
            int status = cc_pair_confirm(&host->pair, pair_now(), item.id, NULL, &device);
            if (status != 200) {
                bool zh = prefer_chinese();
                tr_omarchy_notify(zh ? "CC 远程配对" : "CC Remote pairing",
                                  status == 404 ? (zh ? "配对请求已过期，请在对方设备上重试。"
                                                      : "The pairing request expired. Try again on the other device.")
                                                : (zh ? "没能保存可信设备。" : "The trusted device could not be saved."));
            }
        } else if (answer == 0) {
            (void)cc_pair_reject(&host->pair, item.id);
        }
    }
    pthread_mutex_unlock(&host->pair_mu);
    return NULL;
}

/* After any change to the pending list: close a dialog whose request is gone, show the next one. */
static void pair_changed_locked(tr_host_t *host) {
    bool asking = false;
    for (size_t i = 0; i < host->pair.npending; ++i) {
        if (strcmp(host->pair.pending[i].id, host->pair_asking) == 0) asking = true;
    }
    if (host->pair_asking[0] && !asking) atomic_store(&host->pair_dismiss, true);
    /* A request that needs an answer, or another new device, must not wait behind an open notice. */
    bool waiting = host->pair_news_count > 0;
    for (size_t i = 0; i < host->pair.npending; ++i) {
        if (host->pair.pending[i].revealed && !host->pair.pending[i].prompted) waiting = true;
    }
    if (host->pair_announcing && waiting) atomic_store(&host->pair_dismiss, true);
    pthread_cond_signal(&host->pair_cv);
}

void tr_host_pairing_start(tr_host_t *host) {
    char *text = NULL;
    size_t len = 0;
    bool missing = false;
    bool readable = tr_settings_read_pairing(&text, &len, &missing);
    pthread_mutex_lock(&host->pair_mu);
    /* ponytail: one host process per user owns this file; add a reload if that ever changes. */
    if (!(readable || missing) ||
        !cc_pair_load(&host->pair, text, len, pair_random, pair_save, NULL)) {
        fprintf(stderr, "[pairing] stored identity is unreadable; pairing is unavailable\n");
    }
    host->pair_stop = false;
    if (host->pair.ready && pthread_create(&host->pair_thread, NULL, pair_thread_main, host) == 0) {
        host->pair_thread_started = true;
    }
    pthread_mutex_unlock(&host->pair_mu);
    if (text) {
        memset(text, 0, len);
        free(text);
    }
}

void tr_host_pairing_stop(tr_host_t *host) {
    pthread_mutex_lock(&host->pair_mu);
    host->pair_stop = true;
    atomic_store(&host->pair_dismiss, true);
    pthread_cond_signal(&host->pair_cv);
    pthread_mutex_unlock(&host->pair_mu);
    if (host->pair_thread_started) {
        pthread_join(host->pair_thread, NULL);
        host->pair_thread_started = false;
    }
    pthread_mutex_lock(&host->pair_mu);
    cc_pair_wipe(&host->pair);
    pthread_mutex_unlock(&host->pair_mu);
}

/* ---------- request proof and session identity ---------- */

tr_host_proof_t tr_host_check_proof(tr_host_t *host, const tailhttp_req_t *req) {
    const char *id = tailhttp_header(req, "X-TailRemote-Device-ID");
    const char *timestamp = tailhttp_header(req, "X-TailRemote-Device-Timestamp");
    const char *nonce = tailhttp_header(req, "X-TailRemote-Device-Nonce");
    const char *signature = tailhttp_header(req, "X-TailRemote-Device-Signature");
    pthread_mutex_lock(&host->pair_mu);
    bool ready = host->pair.ready;
    cc_pair_proof_t proof = CC_PROOF_INVALID;
    if (ready && id && timestamp && nonce && signature) {
        proof = cc_pair_verify(&host->pair, pair_now(), id, timestamp, nonce, req->method, req->raw_target,
                               req->body ? req->body : "", req->body_len, signature, true);
    }
    pthread_mutex_unlock(&host->pair_mu);
    if (!ready) return TR_PROOF_UNAVAILABLE;
    return proof == CC_PROOF_VALID ? TR_PROOF_VALID : proof == CC_PROOF_REVOKED ? TR_PROOF_REVOKED : TR_PROOF_INVALID;
}

bool tr_host_device_is_paired(tr_host_t *host, const char *device_id) {
    pthread_mutex_lock(&host->pair_mu);
    bool paired = cc_pair_find(&host->pair, device_id) != NULL;
    pthread_mutex_unlock(&host->pair_mu);
    return paired;
}

bool tr_host_sign_answer(tr_host_t *host, const char *session_id, const char *offer, const char *answer,
                         const char *request_nonce, char out[CC_B64_64]) {
    pthread_mutex_lock(&host->pair_mu);
    bool ok = cc_pair_sign_answer(&host->pair, session_id, offer, answer, request_nonce, out);
    pthread_mutex_unlock(&host->pair_mu);
    return ok;
}

void tr_host_write_pairing_status(tr_host_t *host, tr_jb_t *jb, bool direct, bool tailnet) {
    uint8_t digest[32];
    char hex[CC_HEX_32];
    pthread_mutex_lock(&host->pair_mu);
    bool ready = host->pair.ready;
    if (ready) cc_sha256(host->pair.key, 32, digest);
    pthread_mutex_unlock(&host->pair_mu);
    tr_jb_kv_bool(jb, "pairingSupported", ready);
    tr_jb_kv_str(jb, "pairingState", ready ? "ready" : "unavailable");
    if (ready) {
        cc_hex32(digest, hex);
        tr_jb_kv_str(jb, "pairingHostFingerprint", hex);
        if (direct) tr_jb_kv_bool(jb, "pairingByPasscode", true);
        if (tailnet) tr_jb_kv_bool(jb, "pairingByAccount", true);
    }
}

/* ---------- routes ---------- */

static void kv_key(tr_jb_t *jb, const char *name, const char *fingerprint_name, const uint8_t key[32]) {
    char text[CC_HEX_32];
    uint8_t digest[32];
    if (name) {
        cc_b64_encode(key, 32, text);
        tr_jb_kv_str(jb, name, text);
    }
    cc_sha256(key, 32, digest);
    cc_hex32(digest, text);
    tr_jb_kv_str(jb, fingerprint_name, text);
}

static void kv_time(tr_jb_t *jb, const char *name, int64_t unix_s) {
    char text[21];
    cc_iso8601(unix_s, text);
    tr_jb_kv_str(jb, name, text);
}

static void write_device(tr_jb_t *jb, const cc_pair_device_t *d, bool with_key) {
    tr_jb_obj_begin(jb);
    tr_jb_kv_str(jb, "id", d->id);
    tr_jb_kv_str(jb, "name", d->name);
    kv_key(jb, with_key ? "publicKey" : NULL, "fingerprint", d->key);
    kv_time(jb, "pairedAt", d->paired_at);
    tr_jb_obj_end(jb);
}

static void write_list(tr_host_t *host, tr_jb_t *jb, bool local, const char *caller) {
    tr_jb_kv_bool(jb, "supported", true);
    kv_key(jb, "hostPublicKey", "hostFingerprint", host->pair.key);
    const cc_pair_device_t *self = local ? NULL : cc_pair_find(&host->pair, caller);
    tr_jb_kv_arr_begin(jb, "devices");
    for (size_t i = 0; local && i < host->pair.ndevices; ++i) write_device(jb, &host->pair.devices[i], true);
    if (self) write_device(jb, self, false);
    tr_jb_arr_end(jb);
    if (!local) {
        tr_jb_kv_bool(jb, "trusted", self != NULL);
        return;
    }
    tr_jb_kv_arr_begin(jb, "pending");
    for (size_t i = 0; i < host->pair.npending; ++i) {
        const cc_pair_pending_t *p = &host->pair.pending[i];
        tr_jb_obj_begin(jb);
        tr_jb_kv_str(jb, "id", p->id);
        tr_jb_kv_str(jb, "deviceID", p->device_id);
        tr_jb_kv_str(jb, "name", p->name);
        kv_key(jb, NULL, "fingerprint", p->key);
        tr_jb_kv_str(jb, "code", p->code);
        kv_time(jb, "expiresAt", p->expires_at);
        tr_jb_obj_end(jb);
    }
    tr_jb_arr_end(jb);
}

static void close_device_sessions(tr_host_t *host, const char *device_id) {
    tr_session_t *to_close[TR_MAX_SESSIONS];
    int count = 0;
    bool need_wake = false;
    pthread_mutex_lock(&host->mu);
    for (int i = 0; i < TR_MAX_SESSIONS; ++i) {
        tr_session_t *s = host->sessions[i];
        if (s && strcmp(s->pair_device, device_id) == 0) {
            tr_host_detach_session_locked(host, s);
            to_close[count++] = s;
        }
    }
    if (count > 0) {
        tr_host_refresh_idle_inhibit_locked(host);
        need_wake = tr_host_update_idle_state_locked(host);
    }
    pthread_mutex_unlock(&host->mu);
    if (count > 0) tr_host_sync_sleep_inhibit(host);
    for (int i = 0; i < count; ++i) {
        /* Otherwise the viewer sees a frozen picture until its media times out. */
        if (to_close[i]->rtc) tailrtc_send_datachannel(to_close[i]->rtc, "pairing-revoked", 15);
        tr_host_teardown_session_resources(to_close[i]);
    }
    if (need_wake) tr_host_wake_reaper(host);
}

bool tr_host_forget_devices(tr_host_t *host) {
    for (;;) {
        char id[CC_PAIR_ID_CAP] = {0};
        int status = 200;
        pthread_mutex_lock(&host->pair_mu);
        size_t n = host->pair.ready ? host->pair.ndevices : 0;
        if (n > 0) {
            snprintf(id, sizeof(id), "%s", host->pair.devices[n - 1].id);
            status = cc_pair_revoke(&host->pair, id);
        }
        pthread_mutex_unlock(&host->pair_mu);
        if (n == 0) return true;
        if (status != 200) return false;
        close_device_sessions(host, id);
    }
}

/* Called with pair_mu held. why: the reason to refuse, NULL once the passcode or the account was checked. */
static const char *remember_locked(tr_host_t *host, const tr_jv_t *body, const char *id, const char *why) {
    if (why) {
        (void)cc_pair_reject(&host->pair, id);
        return why;
    }
    const cc_pair_device_t *fresh = NULL;
    why = cc_pair_remember(&host->pair, pair_now(), id, tr_jv_num(tr_jv_get(body, "timestamp"), -1), &fresh);
    if (fresh) {
        const size_t cap = sizeof(host->pair_news) / sizeof(host->pair_news[0]);
        if (host->pair_news_count == cap) memmove(host->pair_news, host->pair_news + 1, --host->pair_news_count * sizeof(host->pair_news[0]));
        memcpy(host->pair_news[host->pair_news_count].id, fresh->id, sizeof(fresh->id));
        memcpy(host->pair_news[host->pair_news_count++].name, fresh->name, sizeof(fresh->name));
    }
    return why;
}

static const char *status_message(int status, const char *action) {
    if (status == 400) return "Invalid pairing device identity.";
    if (status == 403) return strcmp(action, "reveal") == 0 ? "Pairing commitment does not match."
                                                            : "Pairing confirmation code does not match.";
    if (status == 404) return strcmp(action, "revoke") == 0 ? "Trusted device not found." : "Pairing request expired.";
    if (status == 409) return strcmp(action, "reveal") == 0 ? "Pairing request was already revealed."
                                                            : "Too many trusted devices. Remove one first.";
    return "The pairing change could not be saved.";
}

void tr_host_handle_pairing(tr_host_t *host, tailhttp_conn_t *conn, const tailhttp_req_t *req,
                            bool local, bool direct, const char *paired_device) {
    char id[CC_PAIR_ID_CAP] = {0};
    char action[16] = {0};
    bool get = strcmp(req->method, "GET") == 0, post = strcmp(req->method, "POST") == 0;
    const char *rest = req->path + strlen("/api/pairing");
    if (get && rest[0] == '\0') {
        snprintf(action, sizeof(action), "list");
    } else if (post && strcmp(rest, "/request") == 0) {
        snprintf(action, sizeof(action), "request");
    } else {
        const char *slash = rest[0] == '/' ? strchr(rest + 1, '/') : NULL;
        size_t len = slash ? (size_t)(slash - rest - 1) : 0;
        if (len > 0 && len < sizeof(id)) {
            memcpy(id, rest + 1, len);
            if ((post && (strcmp(slash + 1, "reveal") == 0 || strcmp(slash + 1, "confirm") == 0)) ||
                (strcmp(req->method, "DELETE") == 0 && strcmp(slash + 1, "revoke") == 0)) {
                snprintf(action, sizeof(action), "%s", slash + 1);
            }
        }
    }
    if (!action[0]) {
        tailhttp_send_error(conn, 404, "Unknown pairing endpoint.", NULL, false);
        return;
    }
    if (!local && (strcmp(action, "confirm") == 0 || strcmp(action, "revoke") == 0)) {
        tailhttp_send_error(conn, 403, "This must be done on the host.", NULL, false);
        return;
    }
    tr_jv_t *body = post ? tr_json_parse(req->body ? req->body : "", req->body_len) : NULL;
    if (post && !tr_jv_is_obj(body)) {
        tr_json_free(body);
        tailhttp_send_error(conn, 400, "Invalid JSON body", NULL, false);
        return;
    }
    const tr_jv_t *passcode = strcmp(action, "reveal") == 0 ? tr_jv_get(body, "passcode") : NULL;
    if (passcode && !tr_jv_is_str(passcode)) {
        tr_json_free(body);
        tailhttp_send_error(conn, 400, "Invalid passcode.", NULL, false);
        return;
    }
    const tr_jv_t *account = strcmp(action, "reveal") == 0 ? tr_jv_get(body, "account") : NULL;
    if (account && (passcode || !tr_jv_bool(account, false))) {
        tr_json_free(body);
        tailhttp_send_error(conn, 400, "Invalid account.", NULL, false);
        return;
    }
    const char *refused = "unavailable";
    if (account && !local && !direct && !host->cfg.direct_mode && !paired_device) {
        char ip[64];
        tr_host_get_caller_ip(host, req, direct, ip, sizeof(ip)); /* set by tailscaled, not by the caller */
        int same = tr_tailscale_same_account(ip); /* before any lock is taken */
        refused = same == 1 ? NULL : same == 0 ? "account" : "unavailable";
    }

    tr_jb_t jb;
    tr_jb_init(&jb, 1024);
    tr_jb_obj_begin(&jb);
    int status = 200;
    if (passcode) pthread_mutex_lock(&host->mu); /* so the passcode cannot change halfway */
    pthread_mutex_lock(&host->pair_mu);
    bool ready = host->pair.ready;
    if (!ready) {
        status = 503;
    } else if (strcmp(action, "list") == 0) {
        const char *caller = tailhttp_header(req, "X-TailRemote-Pairing-Device-ID");
        cc_pair_prune(&host->pair, pair_now());
        write_list(host, &jb, local, caller ? caller : paired_device);
    } else if (strcmp(action, "request") == 0) {
        const cc_pair_pending_t *p = NULL;
        status = cc_pair_request(&host->pair, pair_now(), tr_jv_str(tr_jv_get(body, "deviceID"), NULL),
                                 tr_jv_str(tr_jv_get(body, "name"), NULL),
                                 tr_jv_str(tr_jv_get(body, "publicKey"), NULL),
                                 tr_jv_str(tr_jv_get(body, "commitment"), NULL), &p);
        if (status == 200) {
            char nonce[CC_B64_32];
            cc_b64_encode(p->host_nonce, 32, nonce);
            tr_jb_kv_str(&jb, "requestID", p->id);
            tr_jb_kv_str(&jb, "deviceID", p->device_id);
            tr_jb_kv_str(&jb, "name", p->name);
            kv_key(&jb, "hostPublicKey", "hostFingerprint", host->pair.key);
            kv_key(&jb, NULL, "deviceFingerprint", p->key);
            tr_jb_kv_str(&jb, "hostNonce", nonce);
            kv_time(&jb, "expiresAt", p->expires_at);
        }
    } else if (strcmp(action, "reveal") == 0) {
        const cc_pair_pending_t *p = NULL;
        status = cc_pair_reveal(&host->pair, pair_now(), id, tr_jv_str(tr_jv_get(body, "nonce"), NULL), &p);
        tr_jb_kv_str(&jb, "requestID", id);
        tr_jb_kv_bool(&jb, "revealed", true);
        if (status == 200 && (passcode || account)) {
            /* Tailnet and signed requests never proved the passcode; they must not get to guess it here. */
            if (passcode && direct && !local && !paired_device)
                refused = tr_host_direct_token_matches(tr_jv_str(passcode, ""), host->direct_token) ? NULL : "passcode";
            const char *why = remember_locked(host, body, id, refused);
            tr_jb_kv_bool(&jb, "trusted", why == NULL);
            if (why) tr_jb_kv_str(&jb, "reason", why);
        }
    } else if (strcmp(action, "confirm") == 0) {
        const cc_pair_device_t *d = NULL;
        status = cc_pair_confirm(&host->pair, pair_now(), id, tr_jv_str(tr_jv_get(body, "code"), NULL), &d);
        if (status == 200) {
            tr_jb_kv_bool(&jb, "ok", true);
            tr_jb_key(&jb, "device");
            write_device(&jb, d, true);
        }
    } else {
        status = cc_pair_revoke(&host->pair, id);
        tr_jb_kv_bool(&jb, "ok", true);
        tr_jb_kv_str(&jb, "revoked", id);
    }
    pair_changed_locked(host);
    pthread_mutex_unlock(&host->pair_mu);
    if (passcode) pthread_mutex_unlock(&host->mu);
    tr_json_free(body);
    if (status == 200 && strcmp(action, "revoke") == 0) close_device_sessions(host, id);

    tr_jb_obj_end(&jb);
    size_t len = 0;
    char *json = tr_jb_take(&jb, &len);
    if (status != 200) {
        tailhttp_send_error(conn, status, ready ? status_message(status, action) : "Pairing identity is unavailable.",
                            ready ? NULL : "pairing_unavailable", false);
    } else {
        tailhttp_send_json(conn, 200, json, len, NULL);
    }
    free(json);
}
