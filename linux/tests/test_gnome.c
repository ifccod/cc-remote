/* Runs against a private headless GNOME Shell started by test_gnome.sh, never a real desktop. */
#include "gnome/tr_gnome.h"
#include "tr_input.h"

#include <pthread.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define CHECK(x) do { if (!(x)) { fprintf(stderr, "FAIL %s:%d %s\n", __FILE__, __LINE__, #x); exit(1); } } while (0)

typedef struct {
    pthread_mutex_t mu;
    int frames, fresh, settled;
    uint32_t width, height, pixel; /* pixel under the probe */
    double px, py;
} seen_t;

static void on_frame(const tr_frame_t *f, void *userdata) {
    seen_t *s = userdata;
    const uint32_t x = (uint32_t)(s->px * (f->width - 1)), y = (uint32_t)(s->py * (f->height - 1));
    pthread_mutex_lock(&s->mu);
    s->frames++;
    if (f->is_settle) s->settled++; else s->fresh++;
    s->width = f->width;
    s->height = f->height;
    memcpy(&s->pixel, f->shm_data + (size_t)y * f->stride + x * 4u, 4);
    s->pixel &= 0xffffff;
    pthread_mutex_unlock(&s->mu);
}

static seen_t snap(seen_t *s) {
    pthread_mutex_lock(&s->mu);
    seen_t copy = *s;
    pthread_mutex_unlock(&s->mu);
    return copy;
}

#define WAIT(cond) do { int n_ = 0; while (!(cond) && n_++ < 100) usleep(50000); CHECK(cond); } while (0)

/* The helper window logs "<monitor> <event> ..." lines; look for one after a mark. */
static const char *g_log;
static long log_size(void) {
    FILE *f = fopen(g_log, "r");
    CHECK(f && fseek(f, 0, SEEK_END) == 0);
    long n = ftell(f);
    fclose(f);
    return n;
}
static bool logged(long from, const char *want) {
    char line[256];
    bool found = false;
    FILE *f = fopen(g_log, "r");
    CHECK(f && fseek(f, from, SEEK_SET) == 0);
    while (!found && fgets(line, sizeof(line), f)) found = strstr(line, want) != NULL;
    fclose(f);
    return found;
}

int main(int argc, char **argv) {
    CHECK(argc == 2);
    signal(SIGPIPE, SIG_IGN); /* as main() does */
    g_log = argv[1];
    CHECK(tr_gnome_detect() && !tr_gnome_locked());

    tr_display_t d[8];
    int n = tr_gnome_list_displays(d, 8);
    for (int i = 0; i < n; i++) {
        printf("%s \"%s\" %dx%d+%d+%d @%d x%.2f primary=%d\n", d[i].id, d[i].name, d[i].width, d[i].height,
               d[i].x, d[i].y, d[i].refresh_hz, (double)d[i].scale, d[i].primary);
    }
    CHECK(n == 2);
    const int a = d[0].width == 1280 ? 0 : 1, b = 1 - a;
    CHECK(d[a].width == 1280 && d[a].height == 720 && d[b].width == 1920 && d[b].height == 1080);
    CHECK(d[0].primary != d[1].primary && !d[0].headless && !d[1].headless);

    /* The helper fills each monitor with its own colour. */
    static const uint32_t colours[2] = {0x204060, 0x602040};
    seen_t seen[2];
    tr_gnome_capture_t *cap[2];
    for (int i = 0; i < 2; i++) {
        seen[i] = (seen_t){.mu = PTHREAD_MUTEX_INITIALIZER, .px = 0.3, .py = 0.6};
        cap[i] = tr_gnome_capture_create(d[i ? b : a].id, 60, on_frame, &seen[i]);
        CHECK(cap[i] && tr_gnome_capture_start(cap[i]) == 0);
    }
    for (int i = 0; i < 2; i++) {
        WAIT(snap(&seen[i]).fresh > 0);
        WAIT(snap(&seen[i]).pixel == colours[i]);
        seen_t s = snap(&seen[i]);
        CHECK(s.width == (i ? 1920u : 1280u) && s.height == (i ? 1080u : 720u));
        WAIT(snap(&seen[i]).settled >= 6);
    }
    /* A still picture must stop producing frames once it has settled. */
    sleep(1);
    int still = snap(&seen[0]).frames;
    sleep(1);
    CHECK(snap(&seen[0]).frames == still);
    tr_gnome_capture_settle(cap[0]);
    WAIT(snap(&seen[0]).frames > still);

    /* Pointer lands at the same relative spot of whichever monitor is selected. */
    tr_gnome_input_t *in = tr_gnome_input_create(d[a].id);
    CHECK(in);
    long mark = log_size();
    /* A freshly started shell misplaces the first pointer events, and GTK
     * reports entering a window without a motion event. */
    for (int i = 0; i < 4; i++, usleep(100000)) tr_gnome_input_move(in, 0.4 + i * 0.01, 0.4);
    tr_gnome_input_move(in, 0.25, 0.5);
    WAIT(logged(mark, "1280 motion 320 360"));
    tr_gnome_input_button(in, 0x110, true);
    tr_gnome_input_button(in, 0x110, false);
    WAIT(logged(mark, "1280 press 1"));
    WAIT(logged(mark, "1280 release 1"));
    tr_gnome_input_button(in, 0x111, true);
    tr_gnome_input_button(in, 0x111, false);
    WAIT(logged(mark, "1280 press 3"));
    tr_gnome_input_wheel(in, 0, 40);
    WAIT(logged(mark, "1280 scroll 0 +"));
    tr_gnome_input_wheel(in, 0, -40);
    WAIT(logged(mark, "1280 scroll 0 -"));

    mark = log_size();
    tr_gnome_input_key(in, 30, true, 0);
    tr_gnome_input_key(in, 30, false, 0);
    WAIT(logged(mark, "key a mods 0"));
    WAIT(logged(mark, "keyup a"));
    /* Modifier known only from the event mask, then a held one. */
    tr_gnome_input_key(in, 48, true, TR_MOD_SHIFT);
    tr_gnome_input_key(in, 48, false, TR_MOD_SHIFT);
    WAIT(logged(mark, "key B mods 1"));
    tr_gnome_input_key(in, 46, true, 0);
    tr_gnome_input_key(in, 46, false, 0);
    WAIT(logged(mark, "key c mods 0"));
    tr_gnome_input_key(in, 29, true, TR_MOD_CTRL);
    tr_gnome_input_key(in, 32, true, TR_MOD_CTRL);
    WAIT(logged(mark, "key d mods 4"));
    mark = log_size();
    tr_gnome_input_release_all(in);
    WAIT(logged(mark, "keyup d"));
    WAIT(logged(mark, "keyup Control_L"));

    mark = log_size();
    tr_gnome_input_set_output(in, d[b].id);
    tr_gnome_input_move(in, 0.4, 0.4);
    usleep(200000);
    tr_gnome_input_move(in, 0.25, 0.5);
    WAIT(logged(mark, "1920 motion 480 540"));
    tr_gnome_input_move(in, 1.0, 1.0);
    WAIT(logged(mark, "1920 motion 1919 1079"));

    /* The cursor is drawn into the picture only when asked for. */
    tr_gnome_input_move(in, 0.3, 0.6);
    sleep(1);
    CHECK(snap(&seen[1]).pixel == colours[1]);
    seen[1].px = 0.301; seen[1].py = 0.605; /* inside the arrow */
    int before = snap(&seen[1]).fresh;
    tr_gnome_capture_show_cursor(cap[1], true);
    WAIT(snap(&seen[1]).fresh > before && snap(&seen[1]).pixel != colours[1]);
    tr_gnome_capture_show_cursor(cap[1], false);
    WAIT(snap(&seen[1]).pixel == colours[1]);
    tr_gnome_input_idle_inhibit(in, true);
    tr_gnome_input_idle_inhibit(in, false);

    /* Virtual display: create, capture, resize while captured, point into it, remove. */
    char name[64] = "";
    bool created = false;
    CHECK(tr_gnome_ensure_virtual(1600, 1000, 60, 1.0f, name, sizeof(name), &created) == 0);
    CHECK(created && !strcmp(name, "TAILREMOTE"));
    CHECK(tr_gnome_list_displays(d, 8) == 3);
    int v = -1;
    for (int i = 0; i < 3; i++) if (d[i].headless) v = i;
    CHECK(v >= 0 && !strcmp(d[v].id, name) && d[v].width == 1600 && d[v].height == 1000);
    seen_t virt = {.mu = PTHREAD_MUTEX_INITIALIZER, .px = 0.5, .py = 0.5};
    tr_gnome_capture_t *vcap = tr_gnome_capture_create(name, 60, on_frame, &virt);
    CHECK(tr_gnome_capture_start(vcap) == 0);
    WAIT(snap(&virt).width == 1600 && snap(&virt).height == 1000);
    CHECK(tr_gnome_ensure_virtual(1280, 800, 60, 1.0f, name, sizeof(name), &created) == 0 && !created);
    WAIT(snap(&virt).width == 1280 && snap(&virt).height == 800);
    tr_gnome_input_set_output(in, name);
    tr_gnome_input_move(in, 0.5, 0.5);
    tr_gnome_capture_show_cursor(vcap, true);
    tr_gnome_capture_destroy(vcap);
    CHECK(tr_gnome_remove_virtual() == 0 && tr_gnome_remove_virtual() != 0);
    WAIT(tr_gnome_list_displays(d, 8) == 2);

    /* Clipboard: write, read back through another session, replace, hand over a large image. */
    char types[512] = "";
    uint8_t *data = NULL;
    size_t len = 0;
    CHECK(tr_gnome_clipboard_read(NULL, types, sizeof(types), 0, NULL, NULL) != 0);
    CHECK(tr_gnome_clipboard_write("text/plain;charset=utf-8", (const uint8_t *)"剪贴板 1", 11) == 0);
    CHECK(tr_gnome_clipboard_write("text/plain;charset=utf-8", (const uint8_t *)"剪贴板 2", 11) == 0);
    CHECK(tr_gnome_clipboard_read("UTF8_STRING", types, sizeof(types), 1 << 20, &data, &len) == 0);
    CHECK(len == 11 && !strcmp((char *)data, "剪贴板 2") && strstr(types, "text/plain;charset=utf-8\n"));
    free(data);
    const size_t big = 5u << 20;
    uint8_t *image = malloc(big);
    for (size_t i = 0; i < big; i++) image[i] = (uint8_t)(i * 31u >> 3);
    CHECK(tr_gnome_clipboard_write("image/png", image, big) == 0);
    CHECK(tr_gnome_clipboard_read("image/png", types, sizeof(types), 16u << 20, &data, &len) == 0);
    CHECK(len == big && !memcmp(data, image, big) && !strcmp(types, "image/png\n"));
    free(data);
    CHECK(tr_gnome_clipboard_read("image/png", NULL, 0, 1u << 20, &data, &len) != 0 && !data); /* over the limit */
    free(image);

    /* The physical monitors keep streaming after all that. */
    before = snap(&seen[0]).frames;
    tr_gnome_capture_settle(cap[0]);
    WAIT(snap(&seen[0]).frames > before);
    tr_gnome_input_destroy(in);
    tr_gnome_capture_destroy(cap[0]);
    tr_gnome_capture_destroy(cap[1]);
    puts("PASS test_gnome");
    return 0;
}
