/* Run only through test_wayland_capture.sh in a private headless compositor.
 * The callback checks geometry and ownership, never copies or saves pixels. */
#include "capture/tr_capture_internal.h"
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>
#ifdef TAILREMOTE_TEST_MEDIA
#include "encoder/tr_encoder_x264.h"
#endif

#define CHECK(expr) do { if (!(expr)) { \
    fprintf(stderr, "Wayland fixture failed at line %d: %s\n", __LINE__, #expr); exit(1); \
} } while (0)

typedef struct {
    uint32_t width, height;
    atomic_int frames;
#ifdef TAILREMOTE_TEST_MEDIA
    void *encoder;
    int encoded;
#endif
} sink_t;

#ifdef TAILREMOTE_TEST_MEDIA
static void packet(const tr_encoded_pkt_t *p, void *data) {
    sink_t *sink = data;
    CHECK(p->data && p->size > 4 && p->pts_us > 0);
    CHECK(sink->encoded || p->is_keyframe);
    ++sink->encoded;
}
#endif

static void frame(const tr_frame_t *f, void *data) {
    sink_t *sink = data;
    CHECK(f->width == sink->width && f->height == sink->height);
    CHECK(!f->is_dmabuf && f->shm_data && f->stride >= f->width * 4u);
    CHECK(f->shm_size >= (size_t)f->stride * f->height);
#ifdef TAILREMOTE_TEST_MEDIA
    if (!sink->encoder) {
        tr_encoder_cfg_t cfg = {
            .codec = TR_CODEC_H264, .width = sink->width, .height = sink->height,
            .fps = 30, .bitrate_bps = 2000000, .h264_profile_idc = 100,
        };
        sink->encoder = tr_x264_create(&cfg, packet, sink);
        CHECK(sink->encoder);
    }
    CHECK(tr_x264_encode(sink->encoder, f, !sink->encoded) == 0);
    CHECK(sink->encoded == atomic_load(&sink->frames) + 1);
#endif
    atomic_fetch_add(&sink->frames, 1);
}

static tr_capture_t *start(const char *id, sink_t *sink) {
    tr_capture_t *cap = tr_capture_create(id, 30, frame, sink);
    CHECK(cap);
    tr_capture_disable_dmabuf(cap);
    CHECK(tr_capture_start(cap) == 0);
    return cap;
}

int main(void) {
    const char *isolated = getenv("WLR_BACKENDS");
    CHECK(isolated && !strcmp(isolated, "headless") && !getenv("WAYLAND_SOCKET"));
    tr_display_t displays[3] = {0};
    CHECK(tr_capture_list_displays(displays, 3) == 2);
    CHECK(displays[0].primary != displays[1].primary);
    sink_t one = {.width = 1280, .height = 720};
    sink_t two = {.width = 960, .height = 540};
    for (int i = 0; i < 2; ++i) {
        tr_display_t *d = &displays[i];
        CHECK(!strcmp(d->id, "HEADLESS-1") || !strcmp(d->id, "HEADLESS-2"));
        sink_t *expected = !strcmp(d->id, "HEADLESS-1") ? &one : &two;
        CHECK((uint32_t)d->width == expected->width && (uint32_t)d->height == expected->height);
        CHECK(d->refresh_hz == 60 && d->scale == 1.0f);
    }
    CHECK(strcmp(displays[0].id, displays[1].id) != 0);
    tr_capture_t *a = start("HEADLESS-1", &one);
    tr_capture_t *b = start("HEADLESS-2", &two);
    for (int i = 0; i < 300 && (!atomic_load(&one.frames) || !atomic_load(&two.frames)); ++i) usleep(10000);
    CHECK(atomic_load(&one.frames) > 0 && atomic_load(&two.frames) > 0);

    puts("ready");
    fflush(stdout);
    CHECK(getchar() == 'X');
    for (int i = 0; i < 200 && atomic_load(&b->active); ++i) usleep(10000);
    CHECK(!atomic_load(&b->active) && atomic_load(&a->active));
    CHECK(tr_capture_list_displays(displays, 3) == 1 && !strcmp(displays[0].id, "HEADLESS-1"));
    int before = atomic_load(&one.frames);
    tr_capture_request_settle(a);
    for (int i = 0; i < 150 && atomic_load(&one.frames) == before; ++i) usleep(10000);
    CHECK(atomic_load(&one.frames) > before);
    tr_capture_destroy(b);

    int previous = atomic_load(&two.frames);
    tr_capture_t *missing = start("HEADLESS-2", &two);
    for (int i = 0; i < 200 && atomic_load(&missing->active); ++i) usleep(10000);
    CHECK(!atomic_load(&missing->active) && atomic_load(&two.frames) == previous);
    tr_capture_destroy(missing);
    tr_capture_destroy(a);
#ifdef TAILREMOTE_TEST_MEDIA
    CHECK(one.encoded > before && two.encoded == previous);
    tr_x264_destroy(one.encoder);
    tr_x264_destroy(two.encoder);
    fprintf(stderr, "H.264 encoded both blank outputs and the surviving output after unplug\n");
#endif
    puts("Wayland capture passed: two outputs, unplug, surviving output, stale target rejected");
    return 0;
}
