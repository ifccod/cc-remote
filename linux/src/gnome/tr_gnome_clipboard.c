#include "tr_gnome.h"

#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <systemd/sd-bus.h>
#include <time.h>
#include <unistd.h>

/* Clipboard of a RemoteDesktop session that is never started, so the shell
 * shows no sharing indicator for it. Mutter has no data-control protocol and
 * wl-clipboard would have to steal the keyboard focus. */

#define RD_NAME "org.gnome.Mutter.RemoteDesktop"
#define RD_PATH "/org/gnome/Mutter/RemoteDesktop"
#define SESSION RD_NAME ".Session"

typedef struct {
    sd_bus *bus;
    char *path;
    bool known, own;   /* owner reported at least once; it is us */
    char types[8192];  /* newline separated */
    /* Offered data, only in a writer */
    char mime[128];
    uint8_t *data;
    size_t len;
    atomic_bool stop;
    pthread_t thread;
} clip_t;

static int64_t now_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (int64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}

static bool is_text(const char *mime) {
    return !strncmp(mime, "text/plain", 10) || !strcmp(mime, "UTF8_STRING");
}

static int on_owner(sd_bus_message *m, void *userdata, sd_bus_error *error) {
    (void)error;
    clip_t *c = userdata;
    int own = 0;
    size_t used = 0;
    c->types[0] = '\0';
    if (sd_bus_message_enter_container(m, 'a', "{sv}") < 0) return 0;
    while (sd_bus_message_enter_container(m, 'e', "sv") > 0) {
        const char *key = "", *type;
        sd_bus_message_read(m, "s", &key);
        if (!strcmp(key, "session-is-owner")) {
            sd_bus_message_read(m, "v", "b", &own);
        } else if (!strcmp(key, "mime-types") && sd_bus_message_enter_container(m, 'v', "(as)") > 0) {
            sd_bus_message_enter_container(m, 'r', "as");
            sd_bus_message_enter_container(m, 'a', "s");
            while (sd_bus_message_read(m, "s", &type) > 0) {
                int n = snprintf(c->types + used, sizeof(c->types) - used, "%s\n", type);
                if (n < 0 || (size_t)n >= sizeof(c->types) - used) break;
                used += (size_t)n;
            }
            c->types[used] = '\0';
            while (sd_bus_message_skip(m, "s") > 0) {}
            sd_bus_message_exit_container(m);
            sd_bus_message_exit_container(m);
            sd_bus_message_exit_container(m);
        } else {
            sd_bus_message_skip(m, "v");
        }
        sd_bus_message_exit_container(m);
    }
    c->own = own;
    c->known = true;
    return 0;
}

static bool pump_fd(int fd, bool write_side, uint8_t **buf, size_t *len, size_t max, int timeout_ms) {
    const int64_t end = now_ms() + timeout_ms;
    size_t done = 0, cap = write_side ? *len : 0;
    fcntl(fd, F_SETFL, fcntl(fd, F_GETFL, 0) | O_NONBLOCK);
    for (;;) {
        if (write_side && done == *len) return true;
        if (!write_side && done == cap) {
            size_t want = cap ? cap * 2 : 65536;
            if (want > max) want = max;
            uint8_t *grown = done < max ? realloc(*buf, want + 1) : NULL;
            if (!grown) return false;
            *buf = grown;
            cap = want;
        }
        ssize_t n = write_side ? write(fd, *buf + done, *len - done) : read(fd, *buf + done, cap - done);
        if (n > 0) {
            done += (size_t)n;
            continue;
        }
        if (n == 0) {
            if (write_side) return false;
            (*buf)[done] = 0;
            *len = done;
            return true;
        }
        const int64_t left = end - now_ms();
        if ((errno != EAGAIN && errno != EINTR) || left <= 0) return false;
        struct pollfd p = {.fd = fd, .events = write_side ? POLLOUT : POLLIN};
        poll(&p, 1, (int)left);
    }
}

static int on_transfer(sd_bus_message *m, void *userdata, sd_bus_error *error) {
    (void)error;
    clip_t *c = userdata;
    const char *mime = "";
    uint32_t serial = 0;
    sd_bus_message *reply = NULL;
    if (sd_bus_message_read(m, "su", &mime, &serial) < 0) return 0;
    bool ok = !strcmp(mime, c->mime) || (is_text(mime) && is_text(c->mime));
    int fd = -1;
    if (ok && sd_bus_call_method(c->bus, RD_NAME, c->path, SESSION, "SelectionWrite", NULL, &reply, "u", serial) >= 0 &&
        sd_bus_message_read(reply, "h", &fd) > 0) {
        int own_fd = fcntl(fd, F_DUPFD_CLOEXEC, 3);
        sd_bus_message_unref(reply); /* closes fd */
        reply = NULL;
        ok = own_fd >= 0 && pump_fd(own_fd, true, &c->data, &c->len, 0, 3000);
        if (own_fd >= 0) close(own_fd);
    } else {
        ok = false;
    }
    sd_bus_message_unref(reply);
    sd_bus_call_method(c->bus, RD_NAME, c->path, SESSION, "SelectionWriteDone", NULL, NULL, "ub", serial, (int)ok);
    return 0;
}

static void clip_close(clip_t *c) {
    if (!c) return;
    if (c->bus && c->path) sd_bus_call_method(c->bus, RD_NAME, c->path, SESSION, "Stop", NULL, NULL, "");
    sd_bus_flush_close_unref(c->bus);
    free(c->path);
    free(c->data);
    free(c);
}

static clip_t *clip_open(void) {
    clip_t *c = calloc(1, sizeof(*c));
    sd_bus_message *reply = NULL;
    const char *path = NULL;
    if (!c || sd_bus_open_user(&c->bus) < 0) goto fail;
    sd_bus_set_method_call_timeout(c->bus, 2000000);
    if (sd_bus_call_method(c->bus, RD_NAME, RD_PATH, RD_NAME, "CreateSession", NULL, &reply, "") < 0 ||
        sd_bus_message_read(reply, "o", &path) <= 0 || !(c->path = strdup(path)) ||
        sd_bus_match_signal(c->bus, NULL, RD_NAME, c->path, SESSION, "SelectionOwnerChanged", on_owner, c) < 0 ||
        sd_bus_match_signal(c->bus, NULL, RD_NAME, c->path, SESSION, "SelectionTransfer", on_transfer, c) < 0 ||
        sd_bus_call_method(c->bus, RD_NAME, c->path, SESSION, "EnableClipboard", NULL, NULL, "a{sv}", 0) < 0) goto fail;
    sd_bus_message_unref(reply);
    return c;
fail:
    sd_bus_message_unref(reply);
    clip_close(c);
    return NULL;
}

static void clip_run(clip_t *c, int timeout_ms, bool until_known) {
    for (const int64_t end = now_ms() + timeout_ms; !(until_known && c->known);) {
        int r = sd_bus_process(c->bus, NULL);
        if (r < 0) return;
        if (r > 0) continue;
        const int64_t left = end - now_ms();
        if (left <= 0) return;
        sd_bus_wait(c->bus, (uint64_t)left * 1000u);
    }
}

int tr_gnome_clipboard_read(const char *mime, char *types, size_t types_cap,
                            size_t max, uint8_t **data_out, size_t *len_out) {
    clip_t *c = clip_open();
    int result = -1;
    if (!c) return -1;
    clip_run(c, 300, true); /* Mutter reports a current owner at once and says nothing for an empty clipboard */
    if (types) snprintf(types, types_cap, "%s", c->types);
    if (types && c->types[0]) result = 0;
    if (mime && c->types[0]) {
        sd_bus_message *reply = NULL;
        int fd = -1;
        if (sd_bus_call_method(c->bus, RD_NAME, c->path, SESSION, "SelectionRead", NULL, &reply, "s", mime) >= 0 &&
            sd_bus_message_read(reply, "h", &fd) > 0) {
            *data_out = NULL;
            *len_out = 0;
            result = pump_fd(fd, false, data_out, len_out, max, 1500) ? 0 : -1;
            if (result) {
                free(*data_out);
                *data_out = NULL;
            }
        }
        sd_bus_message_unref(reply);
    }
    clip_close(c);
    return result;
}

static pthread_mutex_t g_writer_mu = PTHREAD_MUTEX_INITIALIZER;
static clip_t *g_writer; /* serves our data until someone else copies */

static void *writer_main(void *arg) {
    clip_t *c = arg;
    /* ponytail: polls the stop flag; only a new copy or shutdown ever waits for it. */
    while (!atomic_load(&c->stop) && c->own && sd_bus_is_open(c->bus) > 0) clip_run(c, 200, false);
    return NULL;
}

static void writer_drop(clip_t *c) {
    if (!c) return;
    atomic_store(&c->stop, true);
    pthread_join(c->thread, NULL);
    clip_close(c);
}

int tr_gnome_clipboard_write(const char *mime, const uint8_t *data, size_t len) {
    clip_t *c = clip_open();
    if (!c) return -1;
    snprintf(c->mime, sizeof(c->mime), "%s", mime);
    c->data = malloc(len + 1);
    c->len = len;
    if (!c->data) {
        clip_close(c);
        return -1;
    }
    if (len) memcpy(c->data, data, len);
    const int r = is_text(mime)
        ? sd_bus_call_method(c->bus, RD_NAME, c->path, SESSION, "SetSelection", NULL, NULL, "a{sv}", 1, "mime-types",
                             "as", 3, "text/plain;charset=utf-8", "text/plain", "UTF8_STRING")
        : sd_bus_call_method(c->bus, RD_NAME, c->path, SESSION, "SetSelection", NULL, NULL, "a{sv}", 1, "mime-types",
                             "as", 1, mime);
    /* The previous owner may be reported first. */
    for (int64_t end = now_ms() + 1000; r >= 0 && !c->own && now_ms() < end;) clip_run(c, 20, false);
    if (r < 0 || !c->own || pthread_create(&c->thread, NULL, writer_main, c) != 0) {
        clip_close(c);
        return -1;
    }
    pthread_mutex_lock(&g_writer_mu);
    clip_t *old = g_writer;
    g_writer = c;
    pthread_mutex_unlock(&g_writer_mu);
    writer_drop(old);
    return 0;
}
