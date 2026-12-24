/*
 * A still screen delivers no new frames, so a keyframe request must also make the capture repeat its last one.
 * The request can arrive on the encoding thread itself, while a frame that could not be sent is being handled.
 */
#include "../src/host/tr_host_media.c"

#include <unistd.h>

#undef NDEBUG
#include <assert.h>

static tr_session_t session;
static tailrtc_config_t rtc;
static int settles, keyframes, failing_sends;

/* The capture: repeats its picture only when asked to. */
void tr_capture_request_settle(tr_capture_t *cap) { assert(cap == session.cap); settles++; }
static void capture_frame(void) {
    const tr_frame_t frame = {.width = 640, .height = 360, .stride = 2560, .dmabuf_fd = -1};
    on_capture_frame(&frame, &session);
}

tailrtc_t *tailrtc_create(const tailrtc_config_t *config) { rtc = *config; return (tailrtc_t *)&rtc; }
int tailrtc_send_video_frame_ex(tailrtc_t *t, const tailrtc_video_frame_t *frame) {
    keyframes += frame->is_keyframe;
    if (failing_sends > 0) {
        failing_sends--;
        rtc.on_request_keyframe(rtc.user_data); /* as tailrtc does, on the calling thread */
        return -1;
    }
    return 1;
}

tr_encoder_t *tr_encoder_create(const tr_encoder_cfg_t *cfg, tr_packet_cb cb, void *userdata) {
    return (tr_encoder_t *)&rtc;
}
int tr_encoder_encode(tr_encoder_t *enc, const tr_frame_t *frame, bool idr) {
    static const uint8_t data[] = {0, 0, 0, 1, 0x65};
    const tr_encoded_pkt_t packet = {.data = data, .size = sizeof(data), .is_keyframe = idr};
    on_encoded_packet(&packet, &session);
    return 0;
}

/* Linked, but not reached by these tests. */
#define UNREACHED { abort(); }
void tr_encoder_destroy(tr_encoder_t *e) UNREACHED
int tr_encoder_set_bitrate(tr_encoder_t *e, uint32_t bps) UNREACHED
const char *tr_encoder_backend_name(const tr_encoder_t *e) { return "test"; }
tr_capture_t *tr_capture_create(const char *id, int fps, tr_frame_cb cb, void *userdata) UNREACHED
void tr_capture_stop(tr_capture_t *c) UNREACHED
void tr_capture_destroy(tr_capture_t *c) UNREACHED
void tr_capture_set_show_cursor(tr_capture_t *c, bool show) UNREACHED
void tr_capture_disable_dmabuf(tr_capture_t *c) UNREACHED
tr_audio_t *tr_audio_create(tr_audio_pkt_cb cb, void *userdata) UNREACHED
int tr_audio_start(tr_audio_t *a) UNREACHED
void tr_audio_stop(tr_audio_t *a) UNREACHED
void tr_audio_destroy(tr_audio_t *a) UNREACHED
void tr_input_destroy(tr_input_t *in) UNREACHED
void tr_input_mouse_move(tr_input_t *in, double x, double y) UNREACHED
void tr_input_mouse_button(tr_input_t *in, uint32_t button, bool down) UNREACHED
void tr_input_mouse_wheel(tr_input_t *in, double dx, double dy) UNREACHED
void tr_input_magnify(tr_input_t *in, tr_magnify_phase_t phase, bool has_pos, double x, double y, double amount) UNREACHED
void tr_input_key(tr_input_t *in, const char *code, bool down, uint8_t mods) UNREACHED
void tr_input_release_all(tr_input_t *in) UNREACHED
void tailrtc_destroy(tailrtc_t *t) UNREACHED
int tailrtc_send_datachannel(tailrtc_t *t, const char *utf8, size_t len) UNREACHED
int tailrtc_send_audio_packet(tailrtc_t *t, const uint8_t *opus, size_t len, uint32_t ts) UNREACHED
void tailhttp_pacer_session_started(void) UNREACHED
void tailhttp_pacer_session_ended(void) UNREACHED
void tailhttp_pacer_note_congestion(void) UNREACHED
uint64_t tr_host_now_ms(void) UNREACHED
void tr_host_refresh_idle_inhibit_locked(tr_host_t *host) UNREACHED
void tr_host_sync_sleep_inhibit(tr_host_t *host) UNREACHED

int main(void) {
    alarm(10); /* a deadlock has to fail, not hang */
    session.fps = 60;
    session.codec = TR_CODEC_H264;
    session.max_bitrate_bps = 12000000;
    session.cap = (tr_capture_t *)&settles;
    static tr_host_t host;
    session.host = &host;
    atomic_init(&session.connected, true);
    tr_host_init_media_lock(&session);
    session.rtc = tr_host_create_rtc(&session);

    capture_frame();
    assert(keyframes == 1 && settles == 0);
    capture_frame();
    assert(keyframes == 1);

    /* The viewer lost that keyframe and says so over RTCP; nothing on screen moves. */
    rtc.on_request_keyframe(rtc.user_data);
    assert(settles == 1);
    capture_frame();
    assert(keyframes == 2);

    /* So does one that asks over the data channel. */
    rtc.on_datachannel_message(rtc.user_data, (const uint8_t *)"request-keyframe", 16);
    assert(settles == 2);
    capture_frame();
    assert(keyframes == 3);

    failing_sends = 1;
    capture_frame();
    assert(settles == 3);
    capture_frame();
    assert(keyframes == 4);

    /* While the display is being switched there is no capture; the next one starts with a keyframe. */
    session.cap = NULL;
    rtc.on_request_keyframe(rtc.user_data);
    assert(settles == 3 && atomic_load(&session.force_idr));
    puts("PASS test_host_keyframe");
    return 0;
}
