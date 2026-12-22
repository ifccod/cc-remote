#include "tr_capture_internal.h"

#include <errno.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>
#include <wayland-client.h>

/* Use the same wl_output.name for the status list and the capture session.
 * Registry numbers are only meaningful for one connection. */
static void geometry(void *data, struct wl_output *o, int32_t x, int32_t y,
                     int32_t pw, int32_t ph, int32_t subpixel, const char *make,
                     const char *model, int32_t transform) {
    (void)o; (void)pw; (void)ph; (void)subpixel; (void)make; (void)model;
    wl_output_entry_t *entry = data;
    entry->x = x;
    entry->y = y;
    entry->rotated = transform == WL_OUTPUT_TRANSFORM_90 || transform == WL_OUTPUT_TRANSFORM_270 ||
                     transform == WL_OUTPUT_TRANSFORM_FLIPPED_90 || transform == WL_OUTPUT_TRANSFORM_FLIPPED_270;
}

static void mode(void *data, struct wl_output *o, uint32_t flags, int32_t width,
                 int32_t height, int32_t refresh) {
    (void)o;
    wl_output_entry_t *entry = data;
    if (flags & WL_OUTPUT_MODE_CURRENT) {
        entry->width = width;
        entry->height = height;
        entry->refresh_hz = refresh > 0 ? (int)(((int64_t)refresh + 500) / 1000) : 0;
    }
}

static void scale(void *data, struct wl_output *o, int32_t factor) {
    (void)o;
    wl_output_entry_t *entry = data;
    entry->scale = factor > 0 ? factor : 1;
}

static void output_name(void *data, struct wl_output *o, const char *name) {
    (void)o;
    wl_output_entry_t *entry = data;
    if (name && strlen(name) < sizeof(entry->name)) {
        memcpy(entry->name, name, strlen(name) + 1);
    }
}

static void done(void *data, struct wl_output *o) { (void)data; (void)o; }
static void description(void *data, struct wl_output *o, const char *desc) {
    (void)data; (void)o; (void)desc;
}

static const struct wl_output_listener output_events = {
    .geometry = geometry, .mode = mode, .done = done, .scale = scale,
    .name = output_name, .description = description,
};

bool tr_capture_bind_output(wl_output_entry_t *entry, struct wl_registry *registry,
                            uint32_t global, uint32_t version) {
    memset(entry, 0, sizeof(*entry));
    entry->scale = 1;
    entry->global_name = global;
    entry->output = wl_registry_bind(registry, global, &wl_output_interface, version < 4 ? version : 4);
    if (!entry->output) return false;
    if (wl_output_add_listener(entry->output, &output_events, entry) < 0) {
        wl_output_destroy(entry->output);
        entry->output = NULL;
        return false;
    }
    return true;
}

struct snapshot {
    wl_output_entry_t outputs[TR_MAX_OUTPUTS];
    int count;
    uint32_t screencopy, shm;
};

static void global_added(void *data, struct wl_registry *registry, uint32_t name,
                         const char *iface, uint32_t version) {
    struct snapshot *s = data;
    if (!strcmp(iface, "zwlr_screencopy_manager_v1")) s->screencopy = name;
    if (!strcmp(iface, wl_shm_interface.name)) s->shm = name;
    if (!strcmp(iface, wl_output_interface.name) && version >= 4 && s->count < TR_MAX_OUTPUTS &&
        tr_capture_bind_output(&s->outputs[s->count], registry, name, version)) {
        ++s->count;
    }
}

static void global_removed(void *data, struct wl_registry *registry, uint32_t name) {
    (void)registry;
    struct snapshot *s = data;
    if (name == s->screencopy) s->screencopy = 0;
    if (name == s->shm) s->shm = 0;
    for (int i = 0; i < s->count; i++) {
        if (s->outputs[i].global_name == name) s->outputs[i].removed = true;
    }
}

static const struct wl_registry_listener registry_events = {
    .global = global_added, .global_remove = global_removed,
};

static int64_t now_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (int64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}

static void sync_done(void *data, struct wl_callback *cb, uint32_t serial) {
    (void)cb; (void)serial;
    *(bool *)data = true;
}

/* The status handler owns this connection exclusively. A stalled compositor
 * should not indefinitely block a remote status request or capture startup. */
static bool sync_until(struct wl_display *display, int64_t deadline) {
    static const struct wl_callback_listener listener = {.done = sync_done};
    bool synced = false;
    struct wl_callback *cb = wl_display_sync(display);
    if (!cb) return false;
    if (wl_callback_add_listener(cb, &listener, &synced) < 0) goto out;
    while (!synced) {
        if (wl_display_dispatch_pending(display) < 0 || synced) break;
        int64_t left = deadline - now_ms();
        if (left <= 0) break;
        if (wl_display_prepare_read(display) < 0) continue;
        struct pollfd pfd = {.fd = wl_display_get_fd(display), .events = POLLIN};
        if (wl_display_flush(display) < 0) {
            if (errno != EAGAIN) { wl_display_cancel_read(display); break; }
            pfd.events |= POLLOUT;
        }
        int rc = poll(&pfd, 1, (int)left);
        if (rc > 0 && (pfd.revents & POLLIN)) {
            if (wl_display_read_events(display) < 0) break;
        } else {
            int saved = errno;
            wl_display_cancel_read(display);
            if ((rc < 0 && saved == EINTR) || (rc > 0 && (pfd.revents & POLLOUT))) continue;
            break;
        }
    }
out:
    wl_callback_destroy(cb);
    return synced;
}

bool tr_capture_sync_outputs(struct wl_display *display) {
    int64_t deadline = now_ms() + 1000;
    return sync_until(display, deadline) && sync_until(display, deadline);
}

int tr_capture_list_wayland(tr_display_t *out, int max_out) {
    const char *name = getenv("WAYLAND_DISPLAY");
    /* Do not consume a single-use inherited descriptor for a status query. */
    if (!out || max_out < 1 || !name || !name[0] || getenv("WAYLAND_SOCKET")) return -1;
    struct wl_display *display = wl_display_connect(name);
    if (!display) return -1;
    struct wl_registry *registry = wl_display_get_registry(display);
    struct snapshot s = {0};
    int count = -1, primary = 0;
    if (!registry || wl_registry_add_listener(registry, &registry_events, &s) < 0 ||
        !tr_capture_sync_outputs(display) || !s.screencopy || !s.shm) goto cleanup;
    count = 0;
    for (int i = 0; i < s.count && count < max_out; ++i) {
        const wl_output_entry_t *e = &s.outputs[i];
        if (e->removed || !e->name[0] || e->width <= 0 || e->height <= 0) continue;
        tr_display_t d = {.x = e->x, .y = e->y, .scale = (float)e->scale, .refresh_hz = e->refresh_hz,
                          .width = e->rotated ? e->height : e->width,
                          .height = e->rotated ? e->width : e->height};
        snprintf(d.id, sizeof(d.id), "%s", e->name);
        snprintf(d.name, sizeof(d.name), "%s", e->name);
        if (!e->x && !e->y) primary = count;
        out[count++] = d;
    }
    /* Wayland has no primary flag. Prefer the logical origin when available. */
    if (count > 0) out[primary].primary = true;
cleanup:
    for (int i = 0; i < s.count; ++i) wl_output_destroy(s.outputs[i].output);
    if (registry) wl_registry_destroy(registry);
    wl_display_disconnect(display);
    return count;
}
