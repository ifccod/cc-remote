#pragma once

/* GNOME backend: Mutter's ScreenCast and RemoteDesktop D-Bus APIs, the same ones
 * gnome-remote-desktop uses. No portal prompt, so it also works unattended.
 * Mutter closes every session while the screen is locked. */

#include "tr_capture.h"

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

typedef struct tr_gnome_capture tr_gnome_capture_t;
typedef struct tr_gnome_input tr_gnome_input_t;

#ifdef TAILREMOTE_HAS_GNOME

bool tr_gnome_detect(void);
bool tr_gnome_locked(void);
int tr_gnome_list_displays(tr_display_t *out, int max_out);
int tr_gnome_ensure_virtual(int width, int height, int fps, float scale,
                            char *out_name, size_t out_cap, bool *out_created);
int tr_gnome_remove_virtual(void);

tr_gnome_capture_t *tr_gnome_capture_create(const char *display_id, int fps,
                                            tr_frame_cb on_frame, void *userdata);
int tr_gnome_capture_start(tr_gnome_capture_t *cap);
void tr_gnome_capture_stop(tr_gnome_capture_t *cap);
void tr_gnome_capture_show_cursor(tr_gnome_capture_t *cap, bool show);
void tr_gnome_capture_settle(tr_gnome_capture_t *cap);
void tr_gnome_capture_destroy(tr_gnome_capture_t *cap);

tr_gnome_input_t *tr_gnome_input_create(const char *display_id);
void tr_gnome_input_set_output(tr_gnome_input_t *in, const char *display_id);
void tr_gnome_input_move(tr_gnome_input_t *in, double nx, double ny);
void tr_gnome_input_button(tr_gnome_input_t *in, uint32_t evdev_button, bool down);
void tr_gnome_input_wheel(tr_gnome_input_t *in, double dx, double dy);
void tr_gnome_input_key(tr_gnome_input_t *in, uint32_t evdev_key, bool down, uint8_t mods);
void tr_gnome_input_release_all(tr_gnome_input_t *in);
void tr_gnome_input_idle_inhibit(tr_gnome_input_t *in, bool active);
void tr_gnome_input_destroy(tr_gnome_input_t *in);

/* Fills types (newline separated) and, when mime is set, the data. -1 when empty. */
int tr_gnome_clipboard_read(const char *mime, char *types, size_t types_cap,
                            size_t max, uint8_t **data_out, size_t *len_out);
int tr_gnome_clipboard_write(const char *mime, const uint8_t *data, size_t len);

#else

static inline bool tr_gnome_detect(void) { return false; }
static inline bool tr_gnome_locked(void) { return false; }
static inline int tr_gnome_list_displays(tr_display_t *o, int m) { (void)o; (void)m; return -1; }
static inline int tr_gnome_ensure_virtual(int w, int h, int f, float s, char *n, size_t c, bool *r) {
    (void)w; (void)h; (void)f; (void)s; (void)n; (void)c; (void)r;
    return -1;
}
static inline int tr_gnome_remove_virtual(void) { return -1; }
static inline tr_gnome_capture_t *tr_gnome_capture_create(const char *d, int f, tr_frame_cb cb, void *u) {
    (void)d; (void)f; (void)cb; (void)u;
    return NULL;
}
static inline int tr_gnome_capture_start(tr_gnome_capture_t *c) { (void)c; return -1; }
static inline void tr_gnome_capture_stop(tr_gnome_capture_t *c) { (void)c; }
static inline void tr_gnome_capture_show_cursor(tr_gnome_capture_t *c, bool s) { (void)c; (void)s; }
static inline void tr_gnome_capture_settle(tr_gnome_capture_t *c) { (void)c; }
static inline void tr_gnome_capture_destroy(tr_gnome_capture_t *c) { (void)c; }
static inline tr_gnome_input_t *tr_gnome_input_create(const char *d) { (void)d; return NULL; }
static inline void tr_gnome_input_set_output(tr_gnome_input_t *i, const char *d) { (void)i; (void)d; }
static inline void tr_gnome_input_move(tr_gnome_input_t *i, double x, double y) { (void)i; (void)x; (void)y; }
static inline void tr_gnome_input_button(tr_gnome_input_t *i, uint32_t b, bool d) { (void)i; (void)b; (void)d; }
static inline void tr_gnome_input_wheel(tr_gnome_input_t *i, double x, double y) { (void)i; (void)x; (void)y; }
static inline void tr_gnome_input_key(tr_gnome_input_t *i, uint32_t k, bool d, uint8_t m) {
    (void)i; (void)k; (void)d; (void)m;
}
static inline void tr_gnome_input_release_all(tr_gnome_input_t *i) { (void)i; }
static inline void tr_gnome_input_idle_inhibit(tr_gnome_input_t *i, bool a) { (void)i; (void)a; }
static inline void tr_gnome_input_destroy(tr_gnome_input_t *i) { (void)i; }
static inline int tr_gnome_clipboard_read(const char *m, char *t, size_t c, size_t x, uint8_t **d, size_t *l) {
    (void)m; (void)t; (void)c; (void)x; (void)d; (void)l;
    return -1;
}
static inline int tr_gnome_clipboard_write(const char *m, const uint8_t *d, size_t l) {
    (void)m; (void)d; (void)l;
    return -1;
}

#endif
