#include "tr_gnome.h"

#include "tr_input.h"

#include <errno.h>
#include <math.h>
#include <pipewire/pipewire.h>
#include <pthread.h>
#include <spa/param/video/format-utils.h>
#include <stdarg.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <systemd/sd-bus.h>
#include <time.h>
#include <unistd.h>

#define SC_NAME "org.gnome.Mutter.ScreenCast"
#define SC_PATH "/org/gnome/Mutter/ScreenCast"
#define RD_NAME "org.gnome.Mutter.RemoteDesktop"
#define RD_PATH "/org/gnome/Mutter/RemoteDesktop"
#define DC_NAME "org.gnome.Mutter.DisplayConfig"
#define DC_PATH "/org/gnome/Mutter/DisplayConfig"
#define VIRTUAL_ID "TAILREMOTE"

enum { CALL_TIMEOUT_US = 3000000, MAX_HEADS = 16, MAX_HELD = 8 };

static int64_t mono_us(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (int64_t)ts.tv_sec * 1000000LL + (int64_t)ts.tv_nsec / 1000LL;
}

static struct timespec deadline_at(int64_t us) {
    return (struct timespec){.tv_sec = us / 1000000LL, .tv_nsec = (us % 1000000LL) * 1000LL};
}

static void cond_init_mono(pthread_cond_t *cv) {
    pthread_condattr_t attr;
    pthread_condattr_init(&attr);
    pthread_condattr_setclock(&attr, CLOCK_MONOTONIC);
    pthread_cond_init(cv, &attr);
    pthread_condattr_destroy(&attr);
}

static sd_bus *open_bus(void) {
    sd_bus *bus = NULL;
    if (sd_bus_open_user(&bus) < 0) return NULL;
    sd_bus_set_method_call_timeout(bus, CALL_TIMEOUT_US);
    return bus;
}

/* ---- Queries: one shared connection ---- */

static pthread_mutex_t g_query_mu = PTHREAD_MUTEX_INITIALIZER;
static sd_bus *g_query_bus;

static sd_bus *query_bus_locked(void) {
    if (g_query_bus && sd_bus_is_open(g_query_bus) <= 0) g_query_bus = sd_bus_flush_close_unref(g_query_bus);
    if (!g_query_bus) g_query_bus = open_bus();
    if (g_query_bus) while (sd_bus_process(g_query_bus, NULL) > 0) {}
    return g_query_bus;
}

static bool name_owned_locked(sd_bus *bus, const char *name) {
    sd_bus_message *reply = NULL;
    int owned = 0;
    if (sd_bus_call_method(bus, "org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus",
                           "NameHasOwner", NULL, &reply, "s", name) >= 0) {
        sd_bus_message_read(reply, "b", &owned);
    }
    sd_bus_message_unref(reply);
    return owned != 0;
}

bool tr_gnome_detect(void) {
    pthread_mutex_lock(&g_query_mu);
    sd_bus *bus = query_bus_locked();
    bool found = bus && name_owned_locked(bus, SC_NAME) && name_owned_locked(bus, RD_NAME);
    pthread_mutex_unlock(&g_query_mu);
    return found;
}

bool tr_gnome_locked(void) {
    int active = 0;
    pthread_mutex_lock(&g_query_mu);
    sd_bus *bus = query_bus_locked();
    if (bus && name_owned_locked(bus, "org.gnome.ScreenSaver")) {
        sd_bus_message *reply = NULL;
        if (sd_bus_call_method(bus, "org.gnome.ScreenSaver", "/org/gnome/ScreenSaver", "org.gnome.ScreenSaver",
                               "GetActive", NULL, &reply, "") >= 0) {
            sd_bus_message_read(reply, "b", &active);
        }
        sd_bus_message_unref(reply);
    }
    pthread_mutex_unlock(&g_query_mu);
    return active != 0;
}

typedef struct {
    char connector[64], label[128];
    int width, height, x, y;
    double hz, scale;
    uint32_t transform;
    bool primary, active;
} head_t;

/* Mode props carry the flags we need; everything else in a{sv} is skipped. */
static int read_flag(sd_bus_message *m, const char *want, int *flag, char *text, size_t cap) {
    int r = sd_bus_message_enter_container(m, 'a', "{sv}");
    while (r >= 0 && (r = sd_bus_message_enter_container(m, 'e', "sv")) > 0) {
        const char *key = NULL, *type = NULL, *s = NULL;
        sd_bus_message_read(m, "s", &key);
        sd_bus_message_peek_type(m, NULL, &type);
        if (key && type && !strcmp(key, want) && flag && !strcmp(type, "b")) {
            sd_bus_message_read(m, "v", "b", flag);
        } else if (key && type && !strcmp(key, want) && text && !strcmp(type, "s")) {
            if (sd_bus_message_read(m, "v", "s", &s) > 0 && s) snprintf(text, cap, "%s", s);
        } else {
            sd_bus_message_skip(m, "v");
        }
        r = sd_bus_message_exit_container(m);
    }
    return r < 0 ? r : sd_bus_message_exit_container(m);
}

static int read_heads(sd_bus_message *m, head_t *heads, int max) {
    int count = 0;
    uint32_t serial;
    if (sd_bus_message_read(m, "u", &serial) < 0 ||
        sd_bus_message_enter_container(m, 'a', "((ssss)a(siiddada{sv})a{sv})") < 0) return -1;
    while (sd_bus_message_enter_container(m, 'r', "(ssss)a(siiddada{sv})a{sv}") > 0) {
        const char *connector = "", *vendor, *product = "", *sn;
        head_t h = {.scale = 1.0};
        if (sd_bus_message_read(m, "(ssss)", &connector, &vendor, &product, &sn) < 0) return -1;
        snprintf(h.connector, sizeof(h.connector), "%s", connector);
        snprintf(h.label, sizeof(h.label), "%s", product[0] ? product : connector);
        if (sd_bus_message_enter_container(m, 'a', "(siiddada{sv})") < 0) return -1;
        while (sd_bus_message_enter_container(m, 'r', "siiddada{sv}") > 0) {
            const char *id;
            int w = 0, ht = 0, current = 0;
            double hz = 0, preferred = 0;
            if (sd_bus_message_read(m, "siidd", &id, &w, &ht, &hz, &preferred) < 0 ||
                sd_bus_message_skip(m, "ad") < 0 ||
                read_flag(m, "is-current", &current, NULL, 0) < 0) return -1;
            if (current) { h.width = w; h.height = ht; h.hz = hz; }
            sd_bus_message_exit_container(m);
        }
        sd_bus_message_exit_container(m);
        if (read_flag(m, "display-name", NULL, h.label, sizeof(h.label)) < 0) return -1;
        sd_bus_message_exit_container(m);
        if (count < max) heads[count++] = h;
    }
    sd_bus_message_exit_container(m);

    if (sd_bus_message_enter_container(m, 'a', "(iiduba(ssss)a{sv})") < 0) return -1;
    while (sd_bus_message_enter_container(m, 'r', "iiduba(ssss)a{sv}") > 0) {
        int x = 0, y = 0, primary = 0;
        double scale = 1.0;
        uint32_t transform = 0;
        if (sd_bus_message_read(m, "iidub", &x, &y, &scale, &transform, &primary) < 0 ||
            sd_bus_message_enter_container(m, 'a', "(ssss)") < 0) return -1;
        const char *connector, *vendor, *product, *sn;
        while (sd_bus_message_read(m, "(ssss)", &connector, &vendor, &product, &sn) > 0) {
            for (int i = 0; i < count; i++) {
                head_t *h = &heads[i];
                if (strcmp(h->connector, connector)) continue;
                h->x = x; h->y = y; h->scale = scale; h->transform = transform;
                h->primary = primary; h->active = h->width > 0 && h->height > 0;
            }
        }
        sd_bus_message_exit_container(m);
        sd_bus_message_skip(m, "a{sv}");
        sd_bus_message_exit_container(m);
    }
    return count;
}

static int query_heads(head_t *heads, int max) {
    int count = -1;
    sd_bus_message *reply = NULL;
    pthread_mutex_lock(&g_query_mu);
    sd_bus *bus = query_bus_locked();
    if (bus && sd_bus_call_method(bus, DC_NAME, DC_PATH, DC_NAME, "GetCurrentState", NULL, &reply, "") >= 0) {
        count = read_heads(reply, heads, max);
    }
    sd_bus_message_unref(reply);
    pthread_mutex_unlock(&g_query_mu);
    return count;
}

/* ---- A ScreenCast stream, optionally tied to a RemoteDesktop session ---- */

typedef struct {
    sd_bus *bus;
    char *cast, *stream, *remote; /* object paths */
    uint32_t node;
    bool closed;
} cast_t;

static int on_node(sd_bus_message *m, void *userdata, sd_bus_error *error) {
    (void)error;
    sd_bus_message_read(m, "u", &((cast_t *)userdata)->node);
    return 0;
}

static int on_closed(sd_bus_message *m, void *userdata, sd_bus_error *error) {
    (void)m; (void)error;
    ((cast_t *)userdata)->closed = true;
    return 0;
}

static void cast_close(cast_t *c) {
    if (c->bus) {
        const char *dest = c->remote ? RD_NAME : SC_NAME;
        const char *path = c->remote ? c->remote : c->cast;
        if (path && !c->closed) {
            sd_bus_call_method(c->bus, dest, path, c->remote ? RD_NAME ".Session" : SC_NAME ".Session",
                               "Stop", NULL, NULL, "");
        }
        sd_bus_flush_close_unref(c->bus);
    }
    free(c->cast); free(c->stream); free(c->remote);
    memset(c, 0, sizeof(*c));
}

/* Runs queued signals. Returns false once Mutter has ended the session. */
static bool cast_alive(cast_t *c) {
    while (c->bus && sd_bus_process(c->bus, NULL) > 0) {}
    return c->bus && !c->closed && sd_bus_is_open(c->bus) > 0;
}

static bool take_path(sd_bus_message *reply, char **out) {
    const char *path = NULL;
    bool ok = sd_bus_message_read(reply, "o", &path) > 0 && (*out = strdup(path)) != NULL;
    sd_bus_message_unref(reply);
    return ok;
}

/* connector NULL records a new virtual monitor. */
static bool cast_open(cast_t *c, const char *connector, bool remote, bool cursor) {
    memset(c, 0, sizeof(*c));
    sd_bus_error error = SD_BUS_ERROR_NULL;
    sd_bus_message *reply = NULL;
    char *session_id = NULL;
    const char *step = "bus";
    if (!(c->bus = open_bus())) goto fail;

    if (remote) {
        step = "RemoteDesktop.CreateSession";
        if (sd_bus_call_method(c->bus, RD_NAME, RD_PATH, RD_NAME, "CreateSession", &error, &reply, "") < 0 ||
            !take_path(reply, &c->remote) ||
            sd_bus_get_property_string(c->bus, RD_NAME, c->remote, RD_NAME ".Session", "SessionId",
                                       &error, &session_id) < 0) goto fail;
        step = "ScreenCast.CreateSession";
        if (sd_bus_call_method(c->bus, SC_NAME, SC_PATH, SC_NAME, "CreateSession", &error, &reply, "a{sv}", 1,
                               "remote-desktop-session-id", "s", session_id) < 0) goto fail;
    } else {
        step = "ScreenCast.CreateSession";
        if (sd_bus_call_method(c->bus, SC_NAME, SC_PATH, SC_NAME, "CreateSession", &error, &reply,
                               "a{sv}", 0) < 0) goto fail;
    }
    if (!take_path(reply, &c->cast)) goto fail;

    step = connector ? "RecordMonitor" : "RecordVirtual";
    const uint32_t mode = cursor ? 1u : 0u; /* embedded or hidden */
    int r = connector
        ? sd_bus_call_method(c->bus, SC_NAME, c->cast, SC_NAME ".Session", step, &error, &reply, "sa{sv}",
                             connector, 1, "cursor-mode", "u", mode)
        : sd_bus_call_method(c->bus, SC_NAME, c->cast, SC_NAME ".Session", step, &error, &reply, "a{sv}",
                             2, "cursor-mode", "u", mode, "is-platform", "b", 1);
    if (r < 0 || !take_path(reply, &c->stream)) goto fail;

    step = "Start";
    const char *owner = remote ? c->remote : c->cast, *iface = remote ? RD_NAME ".Session" : SC_NAME ".Session";
    if (sd_bus_match_signal(c->bus, NULL, SC_NAME, c->stream, SC_NAME ".Stream", "PipeWireStreamAdded",
                            on_node, c) < 0 ||
        sd_bus_match_signal(c->bus, NULL, NULL, owner, iface, "Closed", on_closed, c) < 0 ||
        sd_bus_call_method(c->bus, remote ? RD_NAME : SC_NAME, owner, iface, "Start", &error, NULL, "") < 0) goto fail;

    step = "PipeWireStreamAdded";
    for (int64_t end = mono_us() + CALL_TIMEOUT_US; !c->node;) {
        if (!cast_alive(c)) goto fail;
        int64_t left = end - mono_us();
        if (c->node) break;
        if (left <= 0) goto fail;
        sd_bus_wait(c->bus, (uint64_t)left);
    }
    free(session_id);
    return true;

fail:
    fprintf(stderr, "[gnome] %s failed: %s\n", step, error.message ? error.message : "timed out or closed");
    sd_bus_error_free(&error);
    free(session_id);
    cast_close(c);
    return false;
}

/* ---- PipeWire ---- */

typedef struct {
    struct pw_thread_loop *loop;
    struct pw_stream *stream;
    struct spa_hook hook;
} pipe_t;

static void init_pipewire(void) { pw_init(NULL, NULL); }

static const struct spa_pod *video_params(struct spa_pod_builder *b, int width, int height, int fps) {
    struct spa_pod_frame frame;
    spa_pod_builder_push_object(b, &frame, SPA_TYPE_OBJECT_Format, SPA_PARAM_EnumFormat);
    spa_pod_builder_add(b, SPA_FORMAT_mediaType, SPA_POD_Id(SPA_MEDIA_TYPE_video),
                        SPA_FORMAT_mediaSubtype, SPA_POD_Id(SPA_MEDIA_SUBTYPE_raw),
                        SPA_FORMAT_VIDEO_format, SPA_POD_CHOICE_ENUM_Id(3, SPA_VIDEO_FORMAT_BGRx,
                            SPA_VIDEO_FORMAT_BGRx, SPA_VIDEO_FORMAT_BGRA), 0);
    if (width > 0) {
        spa_pod_builder_add(b, SPA_FORMAT_VIDEO_size,
                            SPA_POD_Rectangle(&SPA_RECTANGLE((uint32_t)width, (uint32_t)height)), 0);
    } else {
        spa_pod_builder_add(b, SPA_FORMAT_VIDEO_size, SPA_POD_CHOICE_RANGE_Rectangle(
            &SPA_RECTANGLE(1920, 1080), &SPA_RECTANGLE(1, 1), &SPA_RECTANGLE(16384, 16384)), 0);
    }
    /* Variable rate: frames come with damage, capped at fps. */
    spa_pod_builder_add(b, SPA_FORMAT_VIDEO_framerate, SPA_POD_Fraction(&SPA_FRACTION(0, 1)),
                        SPA_FORMAT_VIDEO_maxFramerate, SPA_POD_CHOICE_RANGE_Fraction(
                            &SPA_FRACTION((uint32_t)fps, 1), &SPA_FRACTION(1, 1), &SPA_FRACTION((uint32_t)fps, 1)), 0);
    return spa_pod_builder_pop(b, &frame);
}

static void pipe_close(pipe_t *p) {
    if (!p->loop) return;
    if (p->stream) {
        pw_thread_loop_lock(p->loop);
        pw_stream_destroy(p->stream);
        pw_thread_loop_unlock(p->loop);
    }
    pw_thread_loop_stop(p->loop);
    pw_thread_loop_destroy(p->loop);
    memset(p, 0, sizeof(*p));
}

static bool pipe_open(pipe_t *p, uint32_t node, int width, int height, int fps,
                      const struct pw_stream_events *events, void *userdata) {
    static pthread_once_t once = PTHREAD_ONCE_INIT;
    pthread_once(&once, init_pipewire);
    memset(p, 0, sizeof(*p));
    p->loop = pw_thread_loop_new("tailremote-video", NULL);
    if (!p->loop) return false;
    if (pw_thread_loop_start(p->loop) < 0) {
        pw_thread_loop_destroy(p->loop);
        p->loop = NULL;
        return false;
    }
    pw_thread_loop_lock(p->loop);
    p->stream = pw_stream_new_simple(pw_thread_loop_get_loop(p->loop), "tailremote-video",
        pw_properties_new(PW_KEY_MEDIA_TYPE, "Video", PW_KEY_MEDIA_CATEGORY, "Capture",
                          PW_KEY_MEDIA_ROLE, "Screen", NULL), events, userdata);
    int r = -1;
    if (p->stream) {
        uint8_t buf[1024];
        struct spa_pod_builder b = SPA_POD_BUILDER_INIT(buf, sizeof(buf));
        const struct spa_pod *params[] = {video_params(&b, width, height, fps)};
        r = pw_stream_connect(p->stream, PW_DIRECTION_INPUT, node,
                              PW_STREAM_FLAG_AUTOCONNECT | PW_STREAM_FLAG_MAP_BUFFERS, params, 1);
    }
    pw_thread_loop_unlock(p->loop);
    if (r < 0) pipe_close(p);
    return r >= 0;
}

/* ---- Virtual display: our own stream keeps the monitor alive ---- */

static struct {
    pthread_mutex_t mu;
    cast_t cast;
    pipe_t pipe;
    char connector[64];
} g_virtual = {.mu = PTHREAD_MUTEX_INITIALIZER};

static void virtual_params(void *userdata, uint32_t id, const struct spa_pod *param) {
    (void)userdata;
    if (id != SPA_PARAM_Format || !param) return;
    uint8_t buf[512];
    struct spa_pod_builder b = SPA_POD_BUILDER_INIT(buf, sizeof(buf));
    const struct spa_pod *params[] = {spa_pod_builder_add_object(&b, SPA_TYPE_OBJECT_ParamBuffers, SPA_PARAM_Buffers,
        SPA_PARAM_BUFFERS_dataType, SPA_POD_CHOICE_FLAGS_Int((1 << SPA_DATA_MemFd) | (1 << SPA_DATA_MemPtr)))};
    pw_stream_update_params(g_virtual.pipe.stream, params, 1);
}

static void virtual_process(void *userdata) {
    (void)userdata;
    struct pw_buffer *b;
    while ((b = pw_stream_dequeue_buffer(g_virtual.pipe.stream))) pw_stream_queue_buffer(g_virtual.pipe.stream, b);
}

static const struct pw_stream_events virtual_events = {
    PW_VERSION_STREAM_EVENTS, .param_changed = virtual_params, .process = virtual_process,
};

static void virtual_close_locked(void) {
    pipe_close(&g_virtual.pipe);
    cast_close(&g_virtual.cast);
    g_virtual.connector[0] = '\0';
}

static bool virtual_connector(char *out, size_t cap) {
    pthread_mutex_lock(&g_virtual.mu);
    if (g_virtual.connector[0] && !cast_alive(&g_virtual.cast)) virtual_close_locked();
    snprintf(out, cap, "%s", g_virtual.connector);
    pthread_mutex_unlock(&g_virtual.mu);
    return out[0] != '\0';
}

int tr_gnome_ensure_virtual(int width, int height, int fps, float scale,
                            char *out_name, size_t out_cap, bool *out_created) {
    (void)scale; /* ponytail: Mutter picks the scale for the size; ApplyMonitorsConfig if that is not enough. */
    head_t before[MAX_HEADS], now[MAX_HEADS];
    int result = -1;
    if (out_created) *out_created = false;
    pthread_mutex_lock(&g_virtual.mu);
    if (g_virtual.connector[0] && !cast_alive(&g_virtual.cast)) virtual_close_locked();
    const bool existed = g_virtual.connector[0] != '\0';
    int known = query_heads(before, MAX_HEADS);
    if (known < 0) goto out;
    if (existed) {
        uint8_t buf[1024];
        struct spa_pod_builder b = SPA_POD_BUILDER_INIT(buf, sizeof(buf));
        const struct spa_pod *params[] = {video_params(&b, width, height, fps)};
        pw_thread_loop_lock(g_virtual.pipe.loop);
        pw_stream_update_params(g_virtual.pipe.stream, params, 1);
        pw_thread_loop_unlock(g_virtual.pipe.loop);
    } else if (!cast_open(&g_virtual.cast, NULL, false, false) ||
               !pipe_open(&g_virtual.pipe, g_virtual.cast.node, width, height, fps, &virtual_events, NULL)) {
        virtual_close_locked();
        goto out;
    }
    for (int64_t end = mono_us() + CALL_TIMEOUT_US; result && mono_us() < end; usleep(20000)) {
        int n = query_heads(now, MAX_HEADS);
        for (int i = 0; i < n && result; i++) {
            bool ours = existed ? !strcmp(now[i].connector, g_virtual.connector) : true;
            for (int k = 0; !existed && k < known; k++) ours = ours && strcmp(now[i].connector, before[k].connector);
            if (!ours || !now[i].active || now[i].width != width || now[i].height != height) continue;
            snprintf(g_virtual.connector, sizeof(g_virtual.connector), "%s", now[i].connector);
            result = 0;
        }
    }
    if (result) {
        fprintf(stderr, "[gnome] timed out waiting for a %dx%d virtual monitor\n", width, height);
        if (!existed) virtual_close_locked();
    } else {
        if (out_name && out_cap) snprintf(out_name, out_cap, VIRTUAL_ID);
        if (out_created) *out_created = !existed;
    }
out:
    pthread_mutex_unlock(&g_virtual.mu);
    return result;
}

int tr_gnome_remove_virtual(void) {
    pthread_mutex_lock(&g_virtual.mu);
    const int result = g_virtual.connector[0] ? 0 : -1;
    virtual_close_locked();
    pthread_mutex_unlock(&g_virtual.mu);
    return result;
}

int tr_gnome_list_displays(tr_display_t *out, int max_out) {
    head_t heads[MAX_HEADS];
    char ours[64];
    if (!out || max_out <= 0) return -1;
    virtual_connector(ours, sizeof(ours));
    int n = query_heads(heads, MAX_HEADS), count = 0;
    if (n < 0) return -1;
    for (int i = 0; i < n && count < max_out; i++) {
        const head_t *h = &heads[i];
        if (!h->active) continue;
        const bool turned = h->transform & 1u;
        tr_display_t d = {.x = h->x, .y = h->y, .width = turned ? h->height : h->width,
                          .height = turned ? h->width : h->height, .refresh_hz = (int32_t)lround(h->hz),
                          .scale = (float)h->scale, .primary = h->primary,
                          .headless = ours[0] && !strcmp(h->connector, ours)};
        snprintf(d.id, sizeof(d.id), "%s", d.headless ? VIRTUAL_ID : h->connector);
        snprintf(d.name, sizeof(d.name), "%s", d.headless ? VIRTUAL_ID : h->label);
        out[count++] = d;
    }
    return count;
}

/* Empty means the primary display. */
static bool resolve_display(const char *display_id, char *connector, size_t cap, int *width, int *height) {
    tr_display_t list[MAX_HEADS];
    int n = tr_gnome_list_displays(list, MAX_HEADS), pick = -1;
    for (int i = 0; i < n; i++) {
        if (display_id && display_id[0] ? !strcmp(list[i].id, display_id) : list[i].primary) pick = i;
    }
    if (pick < 0) {
        if (n <= 0 || (display_id && display_id[0])) return false;
        pick = 0;
    }
    if (width) *width = list[pick].width;
    if (height) *height = list[pick].height;
    if (list[pick].headless) return virtual_connector(connector, cap);
    snprintf(connector, cap, "%s", list[pick].id);
    return true;
}

/* ---- Capture ---- */

#define SETTLE_STEPS 6
static const int k_settle_ms[SETTLE_STEPS] = {35, 50, 70, 95, 120, 150};

struct tr_gnome_capture {
    char display_id[64];
    int fps;
    tr_frame_cb on_frame;
    void *userdata;
    pthread_t thread;
    bool started;
    atomic_bool show_cursor;

    cast_t cast; /* worker thread only */
    pipe_t pipe;

    pthread_mutex_t mu;
    pthread_cond_t cv;
    bool stop, restart, settle, failed;
    /* Buffers held back from Mutter: the next one to encode, the one being
     * encoded, the newest finished one (re-encoded while the picture is still)
     * and those waiting to go back, which only the PipeWire thread may do. */
    struct pw_buffer *next, *busy, *last, *done[MAX_HELD];
    int done_count;
    int64_t next_pts;
    uint32_t width, height;
};

static void capture_state(void *userdata, enum pw_stream_state old, enum pw_stream_state state, const char *error) {
    tr_gnome_capture_t *cap = userdata;
    (void)old;
    if (state != PW_STREAM_STATE_ERROR && state != PW_STREAM_STATE_UNCONNECTED) return;
    if (error) fprintf(stderr, "[gnome] stream error: %s\n", error);
    pthread_mutex_lock(&cap->mu);
    cap->failed = true;
    pthread_cond_broadcast(&cap->cv);
    pthread_mutex_unlock(&cap->mu);
}

static void capture_params(void *userdata, uint32_t id, const struct spa_pod *param) {
    tr_gnome_capture_t *cap = userdata;
    struct spa_video_info_raw info = {0};
    if (id != SPA_PARAM_Format || !param || spa_format_video_raw_parse(param, &info) < 0) return;
    pthread_mutex_lock(&cap->mu);
    cap->width = info.size.width;
    cap->height = info.size.height;
    pthread_mutex_unlock(&cap->mu);

    uint8_t buf[1024];
    struct spa_pod_builder b = SPA_POD_BUILDER_INIT(buf, sizeof(buf));
    const struct spa_pod *params[] = {
        spa_pod_builder_add_object(&b, SPA_TYPE_OBJECT_ParamBuffers, SPA_PARAM_Buffers,
            SPA_PARAM_BUFFERS_buffers, SPA_POD_CHOICE_RANGE_Int(MAX_HELD, 5, MAX_HELD),
            SPA_PARAM_BUFFERS_dataType, SPA_POD_CHOICE_FLAGS_Int((1 << SPA_DATA_MemFd) | (1 << SPA_DATA_MemPtr))),
        spa_pod_builder_add_object(&b, SPA_TYPE_OBJECT_ParamMeta, SPA_PARAM_Meta,
            SPA_PARAM_META_type, SPA_POD_Id(SPA_META_Header),
            SPA_PARAM_META_size, SPA_POD_Int((int)sizeof(struct spa_meta_header))),
    };
    pw_stream_update_params(cap->pipe.stream, params, 2);
}

static bool buffer_ok(struct pw_buffer *b) {
    struct spa_data *d = &b->buffer->datas[0];
    struct spa_meta_header *h = spa_buffer_find_meta_data(b->buffer, SPA_META_Header, sizeof(*h));
    return b->buffer->n_datas > 0 && d->data && d->chunk->size > 0 && !(d->chunk->flags & SPA_CHUNK_FLAG_CORRUPTED) &&
           !(h && (h->flags & SPA_META_HEADER_FLAG_CORRUPTED));
}

static void capture_process(void *userdata) {
    tr_gnome_capture_t *cap = userdata;
    struct pw_stream *stream = cap->pipe.stream;
    struct pw_buffer *b, *newest = NULL, *back[MAX_HELD + 1];
    int count = 0;
    while ((b = pw_stream_dequeue_buffer(stream))) {
        if (!buffer_ok(b)) {
            pw_stream_queue_buffer(stream, b);
            continue;
        }
        if (newest) pw_stream_queue_buffer(stream, newest);
        newest = b;
    }
    pthread_mutex_lock(&cap->mu);
    while (cap->done_count) back[count++] = cap->done[--cap->done_count];
    if (newest) {
        if (cap->next) back[count++] = cap->next;
        cap->next = newest;
        cap->next_pts = mono_us();
        pthread_cond_broadcast(&cap->cv);
    }
    pthread_mutex_unlock(&cap->mu);
    while (count) pw_stream_queue_buffer(stream, back[--count]);
}

static void capture_remove(void *userdata, struct pw_buffer *b) {
    tr_gnome_capture_t *cap = userdata;
    pthread_mutex_lock(&cap->mu);
    while (cap->busy == b) pthread_cond_wait(&cap->cv, &cap->mu);
    if (cap->next == b) cap->next = NULL;
    if (cap->last == b) cap->last = NULL;
    for (int i = 0; i < cap->done_count; i++) {
        if (cap->done[i] == b) cap->done[i--] = cap->done[--cap->done_count];
    }
    pthread_mutex_unlock(&cap->mu);
}

static const struct pw_stream_events capture_events = {
    PW_VERSION_STREAM_EVENTS, .state_changed = capture_state, .param_changed = capture_params,
    .process = capture_process, .remove_buffer = capture_remove,
};

static void emit(tr_gnome_capture_t *cap, struct pw_buffer *b, uint32_t width, uint32_t height,
                 int64_t pts, bool settle) {
    const struct spa_data *d = &b->buffer->datas[0];
    const uint32_t stride = d->chunk->stride > 0 ? (uint32_t)d->chunk->stride : width * 4u;
    const size_t offset = d->chunk->offset, need = (size_t)stride * height;
    if (!width || !height || stride < width * 4u || offset > d->maxsize || need > d->maxsize - offset) return;
    const tr_frame_t f = {
        .width = width, .height = height, .stride = stride, .drm_format = 0x34325258u /* XR24 */, .dmabuf_fd = -1,
        .shm_data = (const uint8_t *)d->data + offset, .shm_size = need, .pts_us = pts, .is_settle = settle,
    };
    cap->on_frame(&f, cap->userdata);
}

static bool capture_open(tr_gnome_capture_t *cap) {
    char connector[64];
    pthread_mutex_lock(&cap->mu);
    cap->failed = cap->restart = false;
    cap->width = cap->height = 0;
    pthread_mutex_unlock(&cap->mu);
    if (!resolve_display(cap->display_id, connector, sizeof(connector), NULL, NULL)) return false;
    if (!cast_open(&cap->cast, connector, false, atomic_load(&cap->show_cursor))) return false;
    if (pipe_open(&cap->pipe, cap->cast.node, 0, 0, cap->fps, &capture_events, cap)) return true;
    cast_close(&cap->cast);
    return false;
}

static void *capture_main(void *arg) {
    tr_gnome_capture_t *cap = arg;
    bool open = false;
    int settle_left = 0;
    int64_t last_emit = 0, retry_at = 0;

    pthread_mutex_lock(&cap->mu);
    while (!cap->stop) {
        if (open && (cap->restart || cap->failed || !cast_alive(&cap->cast))) {
            const bool wanted = cap->restart;
            pthread_mutex_unlock(&cap->mu);
            pipe_close(&cap->pipe);
            cast_close(&cap->cast);
            open = false;
            /* Locking the screen, a monitor change or "stop sharing" all end
             * the session. Try again calmly, except right after our own restart. */
            retry_at = wanted ? 0 : mono_us() + 1000000;
            pthread_mutex_lock(&cap->mu);
            continue;
        }
        if (!open && mono_us() >= retry_at) {
            pthread_mutex_unlock(&cap->mu);
            open = !tr_gnome_locked() && capture_open(cap);
            if (!open) retry_at = mono_us() + 1000000;
            pthread_mutex_lock(&cap->mu);
            continue;
        }

        const int64_t now = mono_us();
        if (cap->settle) {
            cap->settle = false;
            settle_left = SETTLE_STEPS;
            last_emit = now - k_settle_ms[0] * 1000LL;
        }
        const int64_t settle_at = settle_left && cap->last
            ? last_emit + k_settle_ms[SETTLE_STEPS - settle_left] * 1000LL : INT64_MAX;
        if (!cap->next && now < settle_at) {
            const int64_t limit = now + 250000; /* also how often a closed session is noticed */
            struct timespec until = deadline_at(settle_at < limit ? settle_at : limit);
            pthread_cond_timedwait(&cap->cv, &cap->mu, &until);
            continue;
        }

        const bool fresh = cap->next != NULL;
        struct pw_buffer *b = fresh ? cap->next : cap->last;
        const uint32_t width = cap->width, height = cap->height;
        const int64_t pts = fresh ? cap->next_pts : now;
        if (fresh) {
            cap->next = NULL;
            if (cap->last && cap->done_count < MAX_HELD) cap->done[cap->done_count++] = cap->last;
            cap->last = NULL;
        }
        cap->busy = b;
        pthread_mutex_unlock(&cap->mu);
        emit(cap, b, width, height, pts, !fresh);
        pthread_mutex_lock(&cap->mu);
        cap->busy = NULL;
        cap->last = b; /* capture_remove waits on busy, so b is still valid here */
        pthread_cond_broadcast(&cap->cv);
        settle_left = fresh ? SETTLE_STEPS : settle_left - 1;
        last_emit = fresh ? pts : now;
    }
    pthread_mutex_unlock(&cap->mu);
    if (open) {
        pipe_close(&cap->pipe);
        cast_close(&cap->cast);
    }
    return NULL;
}

tr_gnome_capture_t *tr_gnome_capture_create(const char *display_id, int fps, tr_frame_cb on_frame, void *userdata) {
    tr_gnome_capture_t *cap = on_frame ? calloc(1, sizeof(*cap)) : NULL;
    if (!cap) return NULL;
    snprintf(cap->display_id, sizeof(cap->display_id), "%s", display_id ? display_id : "");
    cap->fps = fps > 0 ? fps : 60;
    cap->on_frame = on_frame;
    cap->userdata = userdata;
    pthread_mutex_init(&cap->mu, NULL);
    cond_init_mono(&cap->cv);
    return cap;
}

int tr_gnome_capture_start(tr_gnome_capture_t *cap) {
    if (!cap || cap->started) return -1;
    cap->stop = false;
    if (pthread_create(&cap->thread, NULL, capture_main, cap) != 0) return -1;
    cap->started = true;
    return 0;
}

static void capture_poke(tr_gnome_capture_t *cap, bool *flag) {
    pthread_mutex_lock(&cap->mu);
    *flag = true;
    pthread_cond_broadcast(&cap->cv);
    pthread_mutex_unlock(&cap->mu);
}

void tr_gnome_capture_stop(tr_gnome_capture_t *cap) {
    if (!cap || !cap->started) return;
    capture_poke(cap, &cap->stop);
    pthread_join(cap->thread, NULL);
    cap->started = false;
}

void tr_gnome_capture_show_cursor(tr_gnome_capture_t *cap, bool show) {
    if (atomic_exchange(&cap->show_cursor, show) != show) capture_poke(cap, &cap->restart);
}

void tr_gnome_capture_settle(tr_gnome_capture_t *cap) { capture_poke(cap, &cap->settle); }

void tr_gnome_capture_destroy(tr_gnome_capture_t *cap) {
    if (!cap) return;
    tr_gnome_capture_stop(cap);
    pthread_cond_destroy(&cap->cv);
    pthread_mutex_destroy(&cap->mu);
    free(cap);
}

/* ---- Input ---- */

struct tr_gnome_input {
    pthread_mutex_t mu;
    char display_id[64];
    cast_t cast; /* without a display, opened by the first event: an idle host shows no sharing indicator */
    int width, height;
    int64_t retry_at;
    uint32_t buttons;    /* bits from BTN_LEFT */
    uint64_t keys[4];
    uint8_t synthetic;   /* modifiers pressed only because an event asked for them */
    sd_bus *idle_bus;
    uint32_t idle_cookie;
};

static void notify(tr_gnome_input_t *in, const char *method, const char *types, ...);

static bool input_ready_locked(tr_gnome_input_t *in) {
    if (in->cast.bus && cast_alive(&in->cast)) return true;
    if (in->cast.bus) {
        cast_close(&in->cast);
        in->buttons = 0; /* Mutter releases what a closed session held */
        in->synthetic = 0;
        memset(in->keys, 0, sizeof(in->keys));
    }
    if (mono_us() < in->retry_at) return false;
    char connector[64];
    if (!tr_gnome_locked() &&
        resolve_display(in->display_id, connector, sizeof(connector), &in->width, &in->height) &&
        cast_open(&in->cast, connector, true, false)) {
        /* Mutter adds its virtual devices on first use. On a machine without a
         * keyboard or mouse, applications would miss that first event. 240 is
         * KEY_UNKNOWN: no symbol, and input methods do not react to it. */
        notify(in, "NotifyKeyboardKeycode", "ub", 240u, 1);
        notify(in, "NotifyKeyboardKeycode", "ub", 240u, 0);
        notify(in, "NotifyPointerMotionRelative", "dd", 0.0, 0.0);
        return true;
    }
    in->retry_at = mono_us() + 1000000;
    return false;
}

/* Input must not wait for the shell, so no reply is requested. */
static void notify(tr_gnome_input_t *in, const char *method, const char *types, ...) {
    sd_bus_message *m = NULL;
    va_list args;
    va_start(args, types);
    if (sd_bus_message_new_method_call(in->cast.bus, &m, RD_NAME, in->cast.remote, RD_NAME ".Session", method) >= 0 &&
        sd_bus_message_appendv(m, types, args) >= 0 && sd_bus_message_set_expect_reply(m, 0) >= 0) {
        sd_bus_send(in->cast.bus, m, NULL);
        sd_bus_flush(in->cast.bus);
    }
    va_end(args);
    sd_bus_message_unref(m);
}

static const struct { uint8_t mod; uint8_t left, right; } k_mods[] = {
    {TR_MOD_SHIFT, 42, 54}, {TR_MOD_CTRL, 29, 97}, {TR_MOD_ALT, 56, 100}, {TR_MOD_META, 125, 126},
};

static bool key_down(const tr_gnome_input_t *in, uint32_t key) { return in->keys[key >> 6] >> (key & 63u) & 1u; }

static void send_key(tr_gnome_input_t *in, uint32_t key, bool down) {
    notify(in, "NotifyKeyboardKeycode", "ub", key, (int)down);
}

static void drop_synthetic(tr_gnome_input_t *in, uint8_t keep) {
    for (size_t i = 0; i < sizeof(k_mods) / sizeof(k_mods[0]); i++) {
        if (!(in->synthetic & k_mods[i].mod) || (keep & k_mods[i].mod)) continue;
        in->synthetic &= (uint8_t)~k_mods[i].mod;
        if (!key_down(in, k_mods[i].left)) send_key(in, k_mods[i].left, false);
    }
}

void tr_gnome_input_key(tr_gnome_input_t *in, uint32_t key, bool down, uint8_t mods) {
    if (key == 0 || key >= 256) return;
    pthread_mutex_lock(&in->mu);
    if (input_ready_locked(in)) {
        bool is_mod = false;
        for (size_t i = 0; i < sizeof(k_mods) / sizeof(k_mods[0]); i++) {
            is_mod = is_mod || key == k_mods[i].left || key == k_mods[i].right;
        }
        drop_synthetic(in, down && !is_mod ? mods : 0);
        for (size_t i = 0; !is_mod && down && i < sizeof(k_mods) / sizeof(k_mods[0]); i++) {
            if (!(mods & k_mods[i].mod) || (in->synthetic & k_mods[i].mod) ||
                key_down(in, k_mods[i].left) || key_down(in, k_mods[i].right)) continue;
            in->synthetic |= k_mods[i].mod;
            send_key(in, k_mods[i].left, true);
        }
        /* A held key repeats in the shell, so a second press carries nothing new. */
        if (key_down(in, key) != down) {
            in->keys[key >> 6] ^= 1ULL << (key & 63u);
            send_key(in, key, down);
        }
    }
    pthread_mutex_unlock(&in->mu);
}

void tr_gnome_input_move(tr_gnome_input_t *in, double nx, double ny) {
    pthread_mutex_lock(&in->mu);
    if (input_ready_locked(in)) {
        /* The far edge itself lies on the neighbouring monitor. */
        notify(in, "NotifyPointerMotionAbsolute", "sdd", in->cast.stream,
               fmin(nx * in->width, in->width - 1.0), fmin(ny * in->height, in->height - 1.0));
    }
    pthread_mutex_unlock(&in->mu);
}

void tr_gnome_input_button(tr_gnome_input_t *in, uint32_t button, bool down) {
    if (button < 0x110 || button > 0x117) return;
    const uint32_t bit = 1u << (button - 0x110);
    pthread_mutex_lock(&in->mu);
    if (input_ready_locked(in) && !(in->buttons & bit) == down) {
        in->buttons ^= bit;
        notify(in, "NotifyPointerButton", "ib", (int)button, (int)down);
    }
    pthread_mutex_unlock(&in->mu);
}

void tr_gnome_input_wheel(tr_gnome_input_t *in, double dx, double dy) {
    pthread_mutex_lock(&in->mu);
    if (input_ready_locked(in)) notify(in, "NotifyPointerAxis", "ddu", dx, dy, 0u);
    pthread_mutex_unlock(&in->mu);
}

static void release_locked(tr_gnome_input_t *in) {
    if (!in->cast.bus || !cast_alive(&in->cast)) return;
    drop_synthetic(in, 0);
    for (uint32_t key = 0; key < 256; key++) if (key_down(in, key)) send_key(in, key, false);
    memset(in->keys, 0, sizeof(in->keys));
    for (int i = 0; i < 8; i++) {
        if (in->buttons >> i & 1u) notify(in, "NotifyPointerButton", "ib", 0x110 + i, 0);
    }
    in->buttons = 0;
}

void tr_gnome_input_release_all(tr_gnome_input_t *in) {
    pthread_mutex_lock(&in->mu);
    release_locked(in);
    pthread_mutex_unlock(&in->mu);
}

void tr_gnome_input_set_output(tr_gnome_input_t *in, const char *display_id) {
    pthread_mutex_lock(&in->mu);
    release_locked(in);
    cast_close(&in->cast);
    in->retry_at = 0;
    snprintf(in->display_id, sizeof(in->display_id), "%s", display_id ? display_id : "");
    if (in->display_id[0]) input_ready_locked(in);
    pthread_mutex_unlock(&in->mu);
}

void tr_gnome_input_idle_inhibit(tr_gnome_input_t *in, bool active) {
    pthread_mutex_lock(&in->mu);
    if (active && !in->idle_bus && (in->idle_bus = open_bus())) {
        sd_bus_message *reply = NULL;
        /* 8 = idle: neither blank nor lock, because a locked shell ends the session. */
        if (sd_bus_call_method(in->idle_bus, "org.gnome.SessionManager", "/org/gnome/SessionManager",
                               "org.gnome.SessionManager", "Inhibit", NULL, &reply, "susu", "tailremote", 0u,
                               "Remote session", 8u) < 0) in->idle_bus = sd_bus_flush_close_unref(in->idle_bus);
        else sd_bus_message_read(reply, "u", &in->idle_cookie);
        sd_bus_message_unref(reply);
    } else if (!active && in->idle_bus) {
        sd_bus_call_method(in->idle_bus, "org.gnome.SessionManager", "/org/gnome/SessionManager",
                           "org.gnome.SessionManager", "Uninhibit", NULL, NULL, "u", in->idle_cookie);
        in->idle_bus = sd_bus_flush_close_unref(in->idle_bus);
    }
    pthread_mutex_unlock(&in->mu);
}

tr_gnome_input_t *tr_gnome_input_create(const char *display_id) {
    tr_gnome_input_t *in = calloc(1, sizeof(*in));
    if (!in) return NULL;
    snprintf(in->display_id, sizeof(in->display_id), "%s", display_id ? display_id : "");
    pthread_mutex_init(&in->mu, NULL);
    if (in->display_id[0]) input_ready_locked(in);
    return in;
}

void tr_gnome_input_destroy(tr_gnome_input_t *in) {
    if (!in) return;
    tr_gnome_input_idle_inhibit(in, false);
    tr_gnome_input_release_all(in);
    cast_close(&in->cast);
    pthread_mutex_destroy(&in->mu);
    free(in);
}
