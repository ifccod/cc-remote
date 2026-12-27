/* End-to-end loopback: TailRTC host <-> TailRTC client (viewer) on 127.0.0.1.
 * Covers offer/answer, ICE controlling, DTLS client, SRTP receive, H.264 depacketizing,
 * PLI on connect, data channels both ways, transport-cc feedback reaching the host BWE,
 * audio + video sender reports, stats, misuse of destroy from a callback, and clean teardown.
 * White-box: includes the client source for the SR parser and sequence accounting. */
#include "tailrtc_internal.h" /* the real tailrtc_random_bytes prototype, before the seam */
#include <stdatomic.h>

/* RNG seam for the client translation unit only: fail the Nth call (1-based, 0 = never). */
static atomic_int rng_fail_at, rng_calls;
static int test_random_bytes(uint8_t *out, size_t len);
#define tailrtc_random_bytes test_random_bytes
#include "tailrtc_client.c"
#undef tailrtc_random_bytes
static int test_random_bytes(uint8_t *out, size_t len)
{
    if (atomic_fetch_add(&rng_calls, 1) + 1 == atomic_load(&rng_fail_at)) return -1;
    return tailrtc_random_bytes(out, len);
}

#include "sctp_internal.h"
#include "test_common.h"

#include <string.h>

typedef struct {
    atomic_int connected, keyframe_req, dc_open, dc_msgs, bitrate_cbs;
    char last_msg[64];
    /* Set before tailrtc_handle_offer starts the host I/O thread. */
    tailrtc_t *host;
    /* Written only from h_dc_msg, which runs on the host I/O thread like the BWE. */
    atomic_int twcc_seen, twcc_probes;
    atomic_int mouse_msgs;
} host_state_t;

#define MOUSE_PING "mouse-ping"
#define MOUSE_PONG "mouse-pong"

#define TWCC_PROBE "__tailrtc_test_twcc_probe__"

typedef struct {
    atomic_int connected, disconnected, frames, keyframes, dc_open, dc_msgs;
    size_t last_len;
    char last_msg[64];
    tailrtc_video_codec_t expect_codec;
    atomic_int key_has_params, key_has_irap; /* NAL types seen in delivered keyframes */
    atomic_int mouse_msgs;
    char last_label[16];
    tailrtc_client_t *self;   /* set when destroy_in_cb */
    atomic_int destroy_in_cb, destroyed_in_cb;
    atomic_int audio_pkts;
} client_state_t;

/* First NAL type after each 4-byte start code. */
static void scan_nals(client_state_t *s, const uint8_t *d, size_t n, tailrtc_video_codec_t codec)
{
    for (size_t i = 0; i + 4 < n; i++) {
        if (d[i] || d[i + 1] || d[i + 2] || d[i + 3] != 1) continue;
        unsigned t = codec == TAILRTC_CODEC_H265 ? (d[i + 4] >> 1) & 0x3F : d[i + 4] & 0x1F;
        if (codec == TAILRTC_CODEC_H265 ? t == 32 : t == 7) atomic_store(&s->key_has_params, 1);
        if (codec == TAILRTC_CODEC_H265 ? (t >= 16 && t <= 21) : t == 5) atomic_store(&s->key_has_irap, 1);
    }
}

static void h_connected(void *u) { atomic_fetch_add(&((host_state_t *)u)->connected, 1); }
static void h_disconnected(void *u) { (void)u; }
static void h_keyframe(void *u) { atomic_fetch_add(&((host_state_t *)u)->keyframe_req, 1); }
static void h_bitrate(void *u, uint32_t bps) { (void)bps; atomic_fetch_add(&((host_state_t *)u)->bitrate_cbs, 1); }
static void h_dc_open(void *u, const char *label) { (void)label; atomic_fetch_add(&((host_state_t *)u)->dc_open, 1); }
static void h_dc_msg(void *u, const uint8_t *d, size_t n)
{
    host_state_t *s = (host_state_t *)u;
    /* Data channel delivery (drain_dtls_rx) and TWCC handling (tailrtc_handle_rtcp_packet) both run
     * on io_thread_main (tailrtc_transport.c), so reading the BWE here is not a cross-thread read.
     * has_ref_time and ack_count only change inside tailrtc_bwe_on_twcc_feedback. */
    if (n == strlen(TWCC_PROBE) && memcmp(d, TWCC_PROBE, n) == 0) {
        if (s->host && s->host->bwe.has_ref_time && s->host->bwe.ack_count > 0) atomic_store(&s->twcc_seen, 1);
        atomic_fetch_add(&s->twcc_probes, 1);
        return; /* probes do not touch dc_msgs / last_msg */
    }
    if (n == strlen(MOUSE_PING) && memcmp(d, MOUSE_PING, n) == 0) {
        /* in_ssn is advanced before dispatch (sctp_data.c), so a mouse-stream delivery shows up here */
        /* stream 2 has carried the DCEP OPEN plus one ordered message per ping so far, so this
         * exact count proves the ping arrived on the mouse stream and not on input (stream 0) */
        CHECK(s->host->sctp->in_ssn[2] == (uint16_t)(2 + atomic_load(&s->mouse_msgs)));
        /* reply on the mouse stream from the host I/O thread (enqueue only, like the DCEP ACK) */
        CHECK(tailrtc_sctp_send_message(s->host->sctp, 2, 51u, (const uint8_t *)MOUSE_PONG, strlen(MOUSE_PONG),
                                        tailrtc_now_ms()) == 0);
        atomic_fetch_add(&s->mouse_msgs, 1);
        return;
    }
    size_t k = n < sizeof(s->last_msg) - 1 ? n : sizeof(s->last_msg) - 1;
    memcpy(s->last_msg, d, k);
    s->last_msg[k] = 0;
    atomic_fetch_add(&s->dc_msgs, 1);
}

static void c_connected(void *u) { atomic_fetch_add(&((client_state_t *)u)->connected, 1); }
static void c_disconnected(void *u) { atomic_fetch_add(&((client_state_t *)u)->disconnected, 1); }
static void c_frame(void *u, tailrtc_video_codec_t codec, const uint8_t *d, size_t n, uint32_t ts, int key)
{
    client_state_t *s = (client_state_t *)u;
    (void)ts;
    CHECK(codec == s->expect_codec);
    CHECK(n > 4 && d[0] == 0 && d[1] == 0 && d[2] == 0 && d[3] == 1);
    s->last_len = n;
    if (key) scan_nals(s, d, n, codec);
    atomic_fetch_add(&s->frames, 1);
    if (key) atomic_fetch_add(&s->keyframes, 1);
    if (atomic_exchange(&s->destroy_in_cb, 0)) { /* contract misuse: must only stop */
        tailrtc_client_destroy(s->self);
        atomic_store(&s->destroyed_in_cb, 1);
    }
}
static void c_audio(void *u, const uint8_t *d, size_t n, uint16_t seq, uint32_t ts)
{
    (void)d; (void)seq; (void)ts;
    CHECK(n > 0);
    atomic_fetch_add(&((client_state_t *)u)->audio_pkts, 1);
}
static void c_dc_open(void *u, const char *label) { (void)label; atomic_fetch_add(&((client_state_t *)u)->dc_open, 1); }
static void c_dc_msg(void *u, const char *label, const uint8_t *d, size_t n, int bin)
{
    client_state_t *s = (client_state_t *)u;
    (void)bin;
    if (strcmp(label, "mouse") == 0) {
        CHECK(n == strlen(MOUSE_PONG) && memcmp(d, MOUSE_PONG, n) == 0);
        atomic_fetch_add(&s->mouse_msgs, 1);
        return;
    }
    snprintf(s->last_label, sizeof(s->last_label), "%s", label);
    size_t k = n < sizeof(s->last_msg) - 1 ? n : sizeof(s->last_msg) - 1;
    memcpy(s->last_msg, d, k);
    s->last_msg[k] = 0;
    atomic_fetch_add(&s->dc_msgs, 1);
}

static int wait_for(atomic_int *v, int target, int ms)
{
    for (int i = 0; i < ms; i++) {
        if (atomic_load(v) >= target) return 1;
        tailrtc_os_sleep_us(1000);
    }
    return atomic_load(v) >= target;
}

static int send_frame(tailrtc_t *rtc, uint32_t ts, int key, size_t payload)
{
    static uint8_t avcc[4 + 6000];
    uint8_t sps[8] = {0x67, 0x64, 0x00, 0x32, 0xAC, 0xD9, 0x40, 0x50};
    uint8_t pps[4] = {0x68, 0xEB, 0xEC, 0xB2};
    avcc[0] = (uint8_t)(payload >> 24); avcc[1] = (uint8_t)(payload >> 16);
    avcc[2] = (uint8_t)(payload >> 8); avcc[3] = (uint8_t)payload;
    avcc[4] = key ? 0x65 : 0x41;
    memset(avcc + 5, 0xAB, payload - 1);
    tailrtc_video_frame_t vf;
    memset(&vf, 0, sizeof(vf));
    vf.codec = TAILRTC_CODEC_H264;
    vf.data = avcc;
    vf.len = 4 + payload;
    vf.is_avcc = 1;
    vf.rtp_timestamp_90khz = ts;
    vf.is_keyframe = key;
    if (key) { vf.sps = sps; vf.sps_len = sizeof(sps); vf.pps = pps; vf.pps_len = sizeof(pps); }
    return tailrtc_send_video_frame_ex(rtc, &vf);
}


/* Removes every line containing `needle` from sdp in place (used to build a no-RTX offer). */
static int send_h265_frame(tailrtc_t *rtc, uint32_t ts, int key, size_t payload)
{
    static uint8_t hvcc[4 + 6000];
    uint8_t vps[12] = {0x40, 0x01, 0x0C, 0x01, 0xFF, 0xFF, 0x01, 0x60, 0x00, 0x00, 0x03, 0x00};
    uint8_t sps[10] = {0x42, 0x01, 0x01, 0x01, 0x60, 0x00, 0x00, 0x03, 0x00, 0x90};
    uint8_t pps[8] = {0x44, 0x01, 0xC1, 0x72, 0xB4, 0x62, 0x40, 0x00};
    hvcc[0] = (uint8_t)(payload >> 24); hvcc[1] = (uint8_t)(payload >> 16);
    hvcc[2] = (uint8_t)(payload >> 8); hvcc[3] = (uint8_t)payload;
    hvcc[4] = key ? (uint8_t)(19u << 1) : (uint8_t)(1u << 1); /* IDR_W_RADL / TRAIL_R */
    hvcc[5] = 0x01;
    for (size_t i = 2; i < payload; i++) hvcc[4 + i] = (uint8_t)(i & 0xFF);
    tailrtc_video_frame_t vf;
    memset(&vf, 0, sizeof(vf));
    vf.codec = TAILRTC_CODEC_H265;
    vf.data = hvcc;
    vf.len = 4 + payload;
    vf.is_avcc = 1;
    vf.rtp_timestamp_90khz = ts;
    vf.is_keyframe = key;
    if (key) {
        vf.vps = vps; vf.vps_len = sizeof(vps);
        vf.sps = sps; vf.sps_len = sizeof(sps);
        vf.pps = pps; vf.pps_len = sizeof(pps);
    }
    return tailrtc_send_video_frame_ex(rtc, &vf);
}

/* H.265 end to end on a fresh session. */
static void test_h265_receive(void)
{
    host_state_t hs;
    client_state_t cs;
    memset(&hs, 0, sizeof(hs));
    memset(&cs, 0, sizeof(cs));
    cs.expect_codec = TAILRTC_CODEC_H265;
    tailrtc_config_t hc;
    memset(&hc, 0, sizeof(hc));
    hc.user_data = &hs;
    hc.on_connected = h_connected;
    hc.on_request_keyframe = h_keyframe;
    hc.max_bitrate_bps = 20000000;
    hc.min_bitrate_bps = 500000;
    tailrtc_t *host = tailrtc_create(&hc);
    CHECK(host);
    hs.host = host;
    tailrtc_set_preferred_codec(host, "H265");
    tailrtc_client_config_t cc;
    memset(&cc, 0, sizeof(cc));
    cc.user_data = &cs;
    cc.on_connected = c_connected;
    cc.on_disconnected = c_disconnected;
    cc.on_video_frame = c_frame;
    tailrtc_client_t *client = tailrtc_client_create(&cc);
    CHECK(client);
    static char offer[8192], answer[8192];
    CHECK(tailrtc_client_create_offer(client, "H265", 0, NULL, offer, sizeof(offer)) > 0);
    const char *ips[] = { "127.0.0.1" };
    CHECK(tailrtc_handle_offer(host, offer, ips, 1, answer, sizeof(answer)) == 0);
    CHECK(strstr(answer, "H265/90000") != NULL && strstr(answer, "H264/90000") == NULL);
    CHECK(tailrtc_client_apply_answer(client, answer) == 0);
    CHECK(wait_for(&cs.connected, 1, 5000));
    CHECK(wait_for(&hs.keyframe_req, 1, 2000));
    uint32_t ts = 3000;
    for (int i = 0; i < 30; i++, ts += 3000) {
        CHECK(send_h265_frame(host, ts, i % 15 == 0, i % 15 == 0 ? 5000 : 1200) > 0);
        tailrtc_os_sleep_us(16000);
    }
    CHECK(wait_for(&cs.frames, 28, 2000));
    CHECK(atomic_load(&cs.keyframes) >= 2);
    CHECK(atomic_load(&cs.key_has_params) == 1 && atomic_load(&cs.key_has_irap) == 1);
    tailrtc_client_stats_t st;
    tailrtc_client_get_stats(client, &st);
    CHECK(st.codec == TAILRTC_CODEC_H265 && st.frames_dropped == 0);
    CHECK(atomic_load(&cs.disconnected) == 0);
    /* destroy from a callback only stops: no deadlock, no free, no more callbacks */
    cs.self = client;
    atomic_store(&cs.destroy_in_cb, 1);
    CHECK(send_h265_frame(host, ts, 1, 5000) > 0);
    ts += 3000;
    CHECK(wait_for(&cs.destroyed_in_cb, 1, 2000));
    int frames_after = atomic_load(&cs.frames);
    CHECK(send_h265_frame(host, ts, 1, 5000) > 0);
    tailrtc_os_sleep_us(200000);
    CHECK(atomic_load(&cs.frames) == frames_after && atomic_load(&cs.disconnected) == 0);
    tailrtc_client_get_stats(client, &st); /* still alive and lockable */
    tailrtc_client_destroy(client);         /* the owner joins and frees */
    tailrtc_destroy(host);
    printf("test_client H.265: frames=%d keyframes=%d\n", atomic_load(&cs.frames), atomic_load(&cs.keyframes));
}

static void strip_lines(char *sdp, const char *needle)
{
    char *out = sdp;
    for (char *line = sdp; *line;) {
        char *eol = strchr(line, '\n');
        size_t n = eol ? (size_t)(eol - line + 1) : strlen(line);
        char saved = line[n];
        line[n] = '\0';
        int drop = strstr(line, needle) != NULL;
        line[n] = saved;
        if (!drop) { memmove(out, line, n); out += n; }
        line += n;
    }
    *out = '\0';
}

static uint32_t audio_ssrc_of(const char *sdp)
{
    const char *a = strstr(sdp, "m=audio ");
    const char *s = a ? strstr(a, "a=ssrc:") : NULL;
    const char *next_m = a ? strstr(a + 1, "\nm=") : NULL;
    if (!s || (next_m && s > next_m)) return 0;
    return (uint32_t)strtoul(s + 7, NULL, 10);
}

static void test_video_ssrc_parsing(void)
{
    /* synthetic: SSRCs in other sections must never be picked */
    CHECK(tailrtc_client_answer_video_ssrc(
        "v=0\r\nm=audio 9 UDP/TLS/RTP/SAVPF 111\r\na=ssrc:111 cname:x\r\n"
        "m=video 9 UDP/TLS/RTP/SAVPF 96 97\r\na=ssrc-group:FID 222 333\r\na=ssrc:222 cname:x\r\na=ssrc:333 cname:x\r\n"
        "m=application 9 UDP/DTLS/SCTP webrtc-datachannel\r\n") == 222);
    CHECK(tailrtc_client_answer_video_ssrc(
        "v=0\r\nm=video 9 UDP/TLS/RTP/SAVPF 96\r\na=ssrc:444 cname:x\r\na=ssrc:444 msid:a b\r\n"
        "m=audio 9 UDP/TLS/RTP/SAVPF 111\r\na=ssrc-group:FID 9 10\r\na=ssrc:555 cname:x\r\n") == 444);
    /* RTX line order: FID wins even if the RTX ssrc line came first */
    CHECK(tailrtc_client_answer_video_ssrc(
        "m=video 9 UDP/TLS/RTP/SAVPF 96 97\na=ssrc:333 cname:x\na=ssrc-group:FID 222 333\n") == 222);
    CHECK(tailrtc_client_answer_video_ssrc(
        "m=audio 9 UDP/TLS/RTP/SAVPF 111\r\na=ssrc-group:FID 9 10\r\na=ssrc:9 cname:x\r\n"
        "m=video 9 UDP/TLS/RTP/SAVPF 96\r\na=recvonly\r\n") == 0);
    CHECK(tailrtc_client_answer_video_ssrc("m=audio 9 RTP/AVP 0\r\na=ssrc:7 cname:x\r\n") == 0);
    CHECK(tailrtc_client_answer_video_ssrc("m=video 9 RTP/AVP 96\r\na=ssrc:abc cname:x\r\na=ssrc:-1 cname:x\r\n"
                                           "a=ssrc:99999999999 cname:x\r\n") == 0);
    CHECK(tailrtc_client_answer_video_ssrc(NULL) == 0);
    /* malformed FID lines are not FID: fall back to the first video a=ssrc */
    CHECK(tailrtc_client_answer_video_ssrc(
        "m=video 9 RTP/AVP 96\r\na=ssrc-group:FID 222\r\na=ssrc:444 cname:x\r\n") == 444);
    CHECK(tailrtc_client_answer_video_ssrc(
        "m=video 9 RTP/AVP 96\r\na=ssrc-group:FID 222 \r\na=ssrc:444 cname:x\r\n") == 444);
    CHECK(tailrtc_client_answer_video_ssrc(
        "m=video 9 RTP/AVP 96\r\na=ssrc-group:FID 222 0\r\na=ssrc:444 cname:x\r\n") == 444);
    CHECK(tailrtc_client_answer_video_ssrc(
        "m=video 9 RTP/AVP 96\r\na=ssrc-group:FID 222 222\r\na=ssrc:444 cname:x\r\n") == 444);
    CHECK(tailrtc_client_answer_video_ssrc(
        "m=video 9 RTP/AVP 96\r\na=ssrc-group:FID 222 -3\r\na=ssrc:444 cname:x\r\n") == 444);
    CHECK(tailrtc_client_answer_video_ssrc(
        "m=video 9 RTP/AVP 96\r\na=ssrc-group:FID 222 99999999999\r\na=ssrc:444 cname:x\r\n") == 444);
    CHECK(tailrtc_client_answer_video_ssrc(
        "m=video 9 RTP/AVP 96\r\na=ssrc-group:FID 222 333 444\r\na=ssrc:444 cname:x\r\n") == 444);
    /* strict numbers (32-bit unsigned long on Windows): range, sign, spaces, trailing bytes */
    CHECK(tailrtc_client_answer_video_ssrc("m=video 9 RTP/AVP 96\r\na=ssrc:4294967295 cname:x\r\n") == 4294967295u);
    CHECK(tailrtc_client_answer_video_ssrc("m=video 9 RTP/AVP 96\r\na=ssrc:4294967296 cname:x\r\n") == 0);
    CHECK(tailrtc_client_answer_video_ssrc("m=video 9 RTP/AVP 96\r\na=ssrc:18446744073709551615 cname:x\r\n") == 0);
    CHECK(tailrtc_client_answer_video_ssrc("m=video 9 RTP/AVP 96\r\na=ssrc:00000000001 cname:x\r\n") == 0);
    CHECK(tailrtc_client_answer_video_ssrc("m=video 9 RTP/AVP 96\r\na=ssrc:-1 cname:x\r\n") == 0);
    CHECK(tailrtc_client_answer_video_ssrc("m=video 9 RTP/AVP 96\r\na=ssrc:+5 cname:x\r\n") == 0);
    CHECK(tailrtc_client_answer_video_ssrc("m=video 9 RTP/AVP 96\r\na=ssrc: 5 cname:x\r\n") == 0);
    CHECK(tailrtc_client_answer_video_ssrc("m=video 9 RTP/AVP 96\r\na=ssrc:5x cname:x\r\n") == 0);
    CHECK(tailrtc_client_answer_video_ssrc("m=video 9 RTP/AVP 96\r\na=ssrc:0 cname:x\r\n") == 0);
    CHECK(tailrtc_client_answer_video_ssrc("m=video 9 RTP/AVP 96\r\na=ssrc:5\r\n") == 0);
    CHECK(tailrtc_client_answer_video_ssrc(
        "m=video 9 RTP/AVP 96\r\na=ssrc-group:FID 4294967295 1\r\n") == 4294967295u);
    static const char *const bad_fid[] = {
        "a=ssrc-group:FID 4294967296 1", "a=ssrc-group:FID 1 4294967296", "a=ssrc-group:FID -1 2",
        "a=ssrc-group:FID 1 -2", "a=ssrc-group:FID +1 2", "a=ssrc-group:FID 1  2", "a=ssrc-group:FID 1 2 ",
        "a=ssrc-group:FID 1 2x", "a=ssrc-group:FID 1 2\r\r", "a=ssrc-group:FID 12345678901 2",
        "a=ssrc-group:FID 1\t2", "a=ssrc-group:FID  1 2",
    };
    for (size_t i = 0; i < sizeof(bad_fid) / sizeof(bad_fid[0]); i++) {
        char sdp[160];
        snprintf(sdp, sizeof(sdp), "m=video 9 RTP/AVP 96\r\n%s\na=ssrc:444 cname:x\r\n", bad_fid[i]);
        CHECK(tailrtc_client_answer_video_ssrc(sdp) == 444);
    }

    /* real host answers, with and without RTX */
    for (int rtx = 1; rtx >= 0; rtx--) {
        tailrtc_config_t hc;
        memset(&hc, 0, sizeof(hc));
        tailrtc_t *host = tailrtc_create(&hc);
        tailrtc_client_t *client = tailrtc_client_create(NULL);
        CHECK(host && client);
        static char offer[8192], answer[8192];
        CHECK(tailrtc_client_create_offer(client, "H264", 1, NULL, offer, sizeof(offer)) > 0);
        if (!rtx) { strip_lines(offer, "rtx/90000"); strip_lines(offer, "apt="); }
        const char *ips[] = { "127.0.0.1" };
        CHECK(tailrtc_handle_offer(host, offer, ips, 1, answer, sizeof(answer)) == 0);
        CHECK((strstr(answer, "a=ssrc-group:FID ") != NULL) == rtx);
        uint32_t v = tailrtc_client_answer_video_ssrc(answer);
        CHECK(v != 0 && v != audio_ssrc_of(answer));
        if (rtx) {
            unsigned long fid_v = 0, fid_r = 0;
            CHECK(sscanf(strstr(answer, "a=ssrc-group:FID ") + 17, "%lu %lu", &fid_v, &fid_r) == 2);
            CHECK(v == fid_v && v != fid_r);
        }
        tailrtc_client_destroy(client);
        tailrtc_destroy(host);
    }
}

static void sr_at(uint8_t *out, uint32_t id, unsigned rate, uint32_t start, unsigned delay, uint64_t wall)
{
    tailrtc_rtp_sender_t s;
    memset(&s, 0, sizeof(s));
    s.ssrc = id; s.last_rtp_ts = start; s.last_rtp_mono_ms = 1000 + delay;
    CHECK(tailrtc_rtcp_build_sr_clock(&s, rate, wall, 1500, out, 28) == 28);
    CHECK(rd32(out + 16) == start + (500 - delay) * (rate / 1000));
}

static double ntp_at(const tailrtc_clock_t *t, uint32_t stamp, unsigned rate)
{
    return (double)(t->ntp >> 32) + (uint32_t)t->ntp / 4294967296.0 + (int32_t)(stamp - t->rtp) / (double)rate;
}

static double absd(double v) { return v < 0 ? -v : v; }

/* SR parser: both streams on one wall clock, rejection of every malformed or foreign report. */
static void test_sr_reports(void)
{
    tailrtc_client_t *c = calloc(1, sizeof(*c));
    CHECK(c);
    c->media_ssrc = 11; c->audio_ssrc = 22;
    const uint32_t v = UINT32_MAX - 8999, a = UINT32_MAX - 9599; /* both wrap */
    uint8_t p[80] = {0x80, 201, 0, 1, 0, 0, 0, 33};
    uint64_t wall = 1700000000500000ULL;
    sr_at(p + 8, 11, 90000, v, 0, wall);
    sr_at(p + 36, 22, 48000, a, 0, wall + 1);
    CHECK(update_reports(c, p, 64, 700) == 0);
    CHECK(c->stats.video_clock.ssrc == 11 && c->stats.audio_clock.ssrc == 22);
    CHECK(c->stats.video_clock.ntp == (((UINT64_C(1700000000) + 2208988800u) << 32) | 0x80000000u));
    CHECK(c->stats.video_clock.count == 1 && c->stats.audio_clock.count == 1);
    double clean = ntp_at(&c->stats.audio_clock, a, 48000) - ntp_at(&c->stats.video_clock, v, 90000);
    CHECK(absd(clean) < 0.000002);
    uint32_t lsr = c->lsr;
    CHECK(lsr == (uint32_t)(c->stats.video_clock.ntp >> 16));
    sr_at(p, 22, 48000, a, 0, wall + 200000);              /* audio SR does not move the RR's LSR */
    CHECK(!update_reports(c, p, 28, 800));
    CHECK(c->lsr == lsr && c->lsr_recv_us == 700 && c->stats.audio_clock.count == 2);
    sr_at(p, 33, 90000, v, 0, wall + 300000);              /* unknown SSRC ignored */
    CHECK(!update_reports(c, p, 28, 900) && c->lsr_recv_us == 700);
    sr_at(p, 11, 90000, v, 0, wall - 1);                   /* NTP going back ignored */
    CHECK(!update_reports(c, p, 28, 901) && c->lsr_recv_us == 700);
    sr_at(p, 11, 90000, v, 10, wall + 500000);
    sr_at(p + 28, 22, 48000, a, 40, wall + 500000);
    for (size_t n = 0; n < 56; n++) {                      /* 55 truncations: nothing applied */
        if (n == 28) continue;
        CHECK(update_reports(c, p, n, 999) == -1);
        CHECK(c->lsr_recv_us == 700 && c->stats.video_clock.count == 1 && c->stats.audio_clock.count == 2);
    }
    p[28] = 0x81; CHECK(update_reports(c, p, 56, 999) == -1);           /* RC claims a block */
    p[28] = 0x40; CHECK(update_reports(c, p, 56, 999) == -1);           /* version 1 */
    p[28] = 0xa0; p[55] = 0; CHECK(update_reports(c, p, 56, 999) == -1); /* zero padding */
    p[55] = 4; CHECK(update_reports(c, p, 56, 999) == -1);              /* padding not on last packet */
    p[31] = 7; p[59] = 4; CHECK(update_reports(c, p, 60, 1000) == 0);
    CHECK(c->lsr_recv_us == 1000 && c->stats.video_clock.count == 2 && c->stats.audio_clock.count == 3);
    double bias = ntp_at(&c->stats.audio_clock, a, 48000) - ntp_at(&c->stats.video_clock, v, 90000);
    CHECK(absd(bias - 0.030) < 0.000002);                  /* 10 vs 40 ms send lag shows up as 30 ms */
    CHECK(!update_reports(c, p, 60, 1001) && c->lsr_recv_us == 1000); /* same NTP: not a new report */
    c->audio_ssrc = 11;                                    /* ambiguous SSRCs: no update */
    sr_at(p, 11, 90000, v, 0, wall + 900000);
    CHECK(!update_reports(c, p, 28, 1100) && c->stats.video_clock.count == 2);
    free(c);
    printf("test_client SR: same-clock diff %.3f ms, simulated send lag %.3f ms\n", clean * 1000, bias * 1000);
}

/* Video accounting: each sequence number counted once, as received or as lost. */
static void test_seq_accounting(void)
{
    tailrtc_client_t *c = calloc(1, sizeof(*c));
    CHECK(c);
    record_video_jitter(c, UINT32_MAX - 899u, 1000000);
    CHECK(!c->stats.video_jitter_valid);
    record_video_jitter(c, 0, 1020000);
    CHECK(c->stats.video_jitter_valid && absd(c->stats.video_jitter_ms - 0.625) < 0.00001);
    record_video_jitter(c, 1800, 1040000);
    CHECK(absd(c->stats.video_jitter_ms - 0.5859375) < 0.00001);
    uint64_t t = 1000;
    count_video(c, track_seq(c, 65534, t), 100);
    count_video(c, track_seq(c, 65535, t), 100);
    count_video(c, track_seq(c, 2, t), 100);              /* wraps; 0 and 1 missing */
    CHECK(c->nnack == 2 && c->seq_cycles == 0x10000u);
    count_video(c, track_seq(c, 0, t), 50);               /* NACK filled (e.g. by RTX) */
    count_video(c, track_seq(c, 0, t), 50);               /* duplicate */
    count_video(c, track_seq(c, 2, t), 50);               /* duplicate */
    CHECK(c->stats.video_packets_received == 4 && c->stats.video_bytes_received == 350 && c->nnack == 1);
    c->media_ssrc = 1;
    for (unsigned i = 0; i <= CLIENT_NACK_MAX_TRIES; i++) { t += 1000; send_nacks(c, t); }
    CHECK(c->nnack == 0 && c->stats.packets_lost == 1 && c->pli_requested);
    count_video(c, track_seq(c, 1, t), 50);               /* given up: stays lost */
    CHECK(c->stats.video_packets_received == 4 && c->stats.packets_lost == 1);
    count_video(c, track_seq(c, 3 + 200, t), 10);         /* burst beyond the NACK list */
    CHECK(c->nnack == 0 && c->stats.packets_lost == 201 && c->stats.video_packets_received == 5);
    free(c);
}

static void count_frame(void *u, tailrtc_video_codec_t codec, const uint8_t *d, size_t n, uint32_t ts, int key)
{
    (void)codec; (void)d; (void)n; (void)ts; (void)key;
    ++*(int *)u;
}

static void gap_packet(tailrtc_client_t *c, uint16_t seq, uint64_t now)
{
    /* one single-NAL picture per packet; the first is an IDR */
    uint8_t p[] = { 0x80, 0x80 | 96, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, seq == 101 ? 0x65 : 0x41, 0x88, 0x84, 0x21 };
    wr16(p + 2, seq);
    wr32(p + 4, seq * 1500u);
    track_seq(c, seq, now);
    CHECK(tailrtc_vdep_push_rtp(c->vdep, p, sizeof(p)) >= 0);
    deliver_frames(c, now);
}

/* A repair that queued behind a stalled link must still save the picture; one
 * that never comes must not hold the stream for long. */
static void test_late_repair(void)
{
    for (int repaired = 0; repaired < 2; repaired++) {
        int frames = 0;
        tailrtc_client_t *c = calloc(1, sizeof(*c));
        CHECK(c);
        tailrtc_vdep_config_t vc;
        memset(&vc, 0, sizeof(vc));
        vc.codec = TAILRTC_CODEC_H264;
        c->vdep = tailrtc_vdep_create(&vc);
        CHECK(c->vdep);
        c->cfg.on_video_frame = count_frame;
        c->cfg.user_data = &frames;
        c->stats.rtt_ms = 8;
        gap_packet(c, 101, 1000);
        CHECK(frames == 1);
        gap_packet(c, 103, 1000); /* 102 missing */
        gap_packet(c, 104, 1120);
        CHECK(frames == 1 && !c->waiting_keyframe && c->gap_deadline_ms);
        if (repaired) {
            gap_packet(c, 102, 1130);
            CHECK(frames == 4 && !c->waiting_keyframe && !c->stats.frames_dropped);
        } else {
            deliver_frames(c, 1200);
            CHECK(frames == 1 && c->waiting_keyframe && c->pli_requested && !c->gap_deadline_ms);
        }
        tailrtc_vdep_destroy(c->vdep);
        free(c);
    }
}

static void test_path_class(void)
{
    static const struct { const char *ip; tailrtc_client_path_t want; } k[] = {
        { "127.0.0.1", TAILRTC_PATH_LOOPBACK }, { "127.255.0.9", TAILRTC_PATH_LOOPBACK },
        { "100.64.0.1", TAILRTC_PATH_TAILNET }, { "100.127.255.254", TAILRTC_PATH_TAILNET },
        { "100.63.255.255", TAILRTC_PATH_IPV4 }, { "100.128.0.0", TAILRTC_PATH_IPV4 },
        { "10.1.2.3", TAILRTC_PATH_LAN }, { "172.16.0.1", TAILRTC_PATH_LAN }, { "172.31.255.1", TAILRTC_PATH_LAN },
        { "172.32.0.1", TAILRTC_PATH_IPV4 }, { "192.168.0.1", TAILRTC_PATH_LAN }, { "169.254.1.1", TAILRTC_PATH_LAN },
        { "203.0.113.7", TAILRTC_PATH_IPV4 },
    };
    for (size_t i = 0; i < sizeof(k) / sizeof(k[0]); i++) {
        struct sockaddr_in a;
        memset(&a, 0, sizeof(a));
        CHECK(inet_pton(AF_INET, k[i].ip, &a.sin_addr) == 1);
        CHECK(classify_path(&a) == k[i].want);
    }
}

/* Every RNG use in create fails closed; a failed transaction id sends nothing. */
static void test_rng_failure(void)
{
    for (int k = 1; k <= 4; k++) {
        atomic_store(&rng_calls, 0);
        atomic_store(&rng_fail_at, k);
        CHECK(tailrtc_client_create(NULL) == NULL);
    }
    atomic_store(&rng_calls, 0);
    atomic_store(&rng_fail_at, 5); /* create uses exactly four */
    tailrtc_client_t *c = tailrtc_client_create(NULL);
    CHECK(c && atomic_load(&rng_calls) == 4);
    struct sockaddr_in to;
    memset(&to, 0, sizeof(to));
    to.sin_family = AF_INET;
    to.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    to.sin_port = htons(9);
    send_check(c, &to, 0, 1);
    CHECK(c->ntx == 0);
    atomic_store(&rng_fail_at, 0);
    tailrtc_client_destroy(c);
}

/* A failed apply_answer leaves nothing behind; the retry starts clean. */
static void test_answer_retry(void)
{
    tailrtc_config_t hc;
    memset(&hc, 0, sizeof(hc));
    tailrtc_t *host = tailrtc_create(&hc);
    tailrtc_client_t *client = tailrtc_client_create(NULL);
    CHECK(host && client);
    static char offer[8192], answer[8192], bad[8192];
    CHECK(tailrtc_client_create_offer(client, "H264", 0, NULL, offer, sizeof(offer)) > 0);
    const char *ips[] = { "127.0.0.1" };
    CHECK(tailrtc_handle_offer(host, offer, ips, 1, answer, sizeof(answer)) == 0);
    memcpy(bad, answer, sizeof(bad));
    strip_lines(bad, "a=candidate:");
    CHECK(tailrtc_client_apply_answer(client, bad) == -1);
    CHECK(client->ncands == 0 && !client->vdep && !client->media_ssrc && !client->rtx_ssrc);
    CHECK(tailrtc_client_apply_answer(client, answer) == 0);
    tailrtc_os_rmutex_lock(&client->lock);
    CHECK(client->ncands == 1 && client->vdep && client->media_ssrc && client->rtx_ssrc &&
          client->rtx_ssrc != client->media_ssrc);
    tailrtc_vdep_t *live = client->vdep;
    tailrtc_os_rmutex_unlock(&client->lock);
    /* a second apply after success is refused and must not touch the live session */
    CHECK(tailrtc_client_apply_answer(client, answer) == -1);
    CHECK(tailrtc_client_apply_answer(client, bad) == -1);
    tailrtc_os_rmutex_lock(&client->lock);
    CHECK(client->answered && client->vdep == live && client->ncands == 1 && client->media_ssrc);
    tailrtc_os_rmutex_unlock(&client->lock);
    tailrtc_client_destroy(client);
    tailrtc_destroy(host);
}

static tailrtc_client_t *open_session(host_state_t *hs, client_state_t *cs, tailrtc_t **host_out, int defer_pli)
{
    memset(hs, 0, sizeof(*hs));
    memset(cs, 0, sizeof(*cs));
    cs->expect_codec = TAILRTC_CODEC_H264;
    tailrtc_config_t hc;
    memset(&hc, 0, sizeof(hc));
    hc.user_data = hs;
    hc.on_connected = h_connected;
    hc.on_request_keyframe = h_keyframe;
    hc.on_datachannel_open = h_dc_open;
    hc.on_datachannel_message = h_dc_msg;
    tailrtc_t *host = tailrtc_create(&hc);
    CHECK(host);
    hs->host = host;
    tailrtc_client_config_t cc;
    memset(&cc, 0, sizeof(cc));
    cc.user_data = cs;
    cc.defer_initial_pli = defer_pli;
    cc.on_connected = c_connected;
    cc.on_disconnected = c_disconnected;
    cc.on_video_frame = c_frame;
    cc.on_datachannel_open = c_dc_open;
    cc.on_datachannel_message = c_dc_msg;
    tailrtc_client_t *client = tailrtc_client_create(&cc);
    CHECK(client);
    static char offer[8192], answer[8192];
    CHECK(tailrtc_client_create_offer(client, "H264", 0, NULL, offer, sizeof(offer)) > 0);
    const char *ips[] = { "127.0.0.1" };
    CHECK(tailrtc_handle_offer(host, offer, ips, 1, answer, sizeof(answer)) == 0);
    CHECK(tailrtc_client_apply_answer(client, answer) == 0);
    int connected = wait_for(&cs->connected, 1, 5000);
    if (!connected) {
        tailrtc_client_stats_t st;
        tailrtc_client_get_stats(client, &st);
        fprintf(stderr, "loopback timeout: ICE client=%d host=%d DTLS client=%d host=%d disconnected=%d\n",
                st.ice_connected, atomic_load(&host->ice_connected), st.dtls_connected,
                atomic_load(&host->dtls_connected), atomic_load(&cs->disconnected));
    }
    CHECK(connected);
    CHECK(wait_for(&cs->dc_open, 2, 5000));
    *host_out = host;
    return client;
}

static void test_initial_keyframe(void)
{
    host_state_t hs;
    client_state_t cs;
    tailrtc_t *host;
    tailrtc_client_stats_t st;
    tailrtc_client_t *client = open_session(&hs, &cs, &host, 1);
    CHECK(send_frame(host, 3000, 1, 5000) > 0);
    CHECK(wait_for(&cs.frames, 1, 1500));
    tailrtc_os_sleep_ms(CLIENT_PLI_RETRY_MS + 20);
    tailrtc_client_get_stats(client, &st);
    CHECK(st.plis_sent == 0 && atomic_load(&hs.keyframe_req) == 0);
    tailrtc_client_request_keyframe(client);
    CHECK(wait_for(&hs.keyframe_req, 1, 1000));
    /* Pictures dropped while waiting re-arm the request inside its rate limit.
     * The IDR that answers it must cancel that request, not trigger another. */
    CHECK(send_frame(host, 6000, 0, 5000) > 0);
    for (int i = 0; i < 100; i++) {
        tailrtc_client_get_stats(client, &st);
        if (st.frames_dropped) break;
        tailrtc_os_sleep_ms(1);
    }
    CHECK(st.frames_dropped == 1);
    CHECK(send_frame(host, 9000, 1, 5000) > 0);
    CHECK(wait_for(&cs.frames, 2, 1500));
    tailrtc_os_sleep_ms(CLIENT_PLI_RETRY_MS + 20);
    /* Count at the client: the host callback hides repeats within 300 ms. */
    tailrtc_client_get_stats(client, &st);
    CHECK(st.plis_sent == 1);
    tailrtc_client_request_keyframe(client);
    CHECK(wait_for(&hs.keyframe_req, 2, 1000));
    tailrtc_client_destroy(client);
    tailrtc_destroy(host);

    /* A host that never sends the first IDR still gets a recovery request. */
    client = open_session(&hs, &cs, &host, 1);
    CHECK(wait_for(&hs.keyframe_req, 1, 2000));
    tailrtc_os_rmutex_lock(&client->lock);
    CHECK(client->last_pli_ms >= client->dtls_ok_ms + CLIENT_PLI_RETRY_MS);
    tailrtc_os_rmutex_unlock(&client->lock);
    CHECK(send_frame(host, 3000, 1, 5000) > 0);
    CHECK(wait_for(&cs.frames, 1, 1500));
    tailrtc_client_destroy(client);
    tailrtc_destroy(host);
    puts("test_client: initial IDR, explicit recovery and missing-IDR PLI fallback passed");
}

/* No partial service: a data channel association that closes or never comes up ends the session. */
static void test_sctp_failure(void)
{
    host_state_t hs;
    client_state_t cs;
    tailrtc_t *host;
    tailrtc_client_t *client = open_session(&hs, &cs, &host, 0);
    tailrtc_os_rmutex_lock(&client->lock);
    CHECK(client->sctp_was_up && client->stats.sctp_connected);
    client->sctp->state = SCTP_STATE_CLOSED; /* what an ABORT or SHUTDOWN from the host leaves */
    atomic_store(&client->sctp->established_atomic, 0);
    tailrtc_os_rmutex_unlock(&client->lock);
    CHECK(wait_for(&cs.disconnected, 1, 1000));
    tailrtc_client_stats_t st;
    tailrtc_client_get_stats(client, &st);
    CHECK(!st.ice_connected && !st.dtls_connected && !st.sctp_connected);
    CHECK(tailrtc_client_send(client, "input", (const uint8_t *)"x", 1, 0) == -1);
    tailrtc_client_destroy(client);
    tailrtc_destroy(host);

    client = open_session(&hs, &cs, &host, 0);
    tailrtc_os_rmutex_lock(&client->lock); /* never established within the deadline after DTLS */
    client->sctp->state = SCTP_STATE_COOKIE_WAIT;
    atomic_store(&client->sctp->established_atomic, 0);
    client->sctp_was_up = 0;
    client->stats.sctp_connected = 0;
    client->dtls_ok_ms -= CLIENT_SCTP_TIMEOUT_MS + 1u;
    tailrtc_os_rmutex_unlock(&client->lock);
    CHECK(wait_for(&cs.disconnected, 1, 1000));
    CHECK(atomic_load(&cs.disconnected) == 1);
    tailrtc_client_destroy(client);
    tailrtc_destroy(host);
}

/* ---- two-path loopback: UDP relays with asymmetric delays, optional video loss ---- */

typedef struct { uint64_t due_us; size_t len; uint8_t buf[1600]; } relay_pkt_t;
typedef struct { relay_pkt_t q[256]; size_t head, tail; } relay_fifo_t;
typedef struct {
    tailrtc_sock_t lsock, usock;            /* client-facing (advertised candidate), host-facing */
    uint16_t lport, uport;
    struct sockaddr_in client, host;
    int has_client;
    atomic_uint up_ms, down_ms;  /* client->host, host->client */
    relay_fifo_t up, down;
    _Atomic uint8_t video_pt;
    atomic_int drop_budget;      /* host->client video RTP with seq % 4 == 1, each seq once */
    atomic_int dropped;
    uint8_t seen_drop[65536 / 8];
} relay_t;
static relay_t g_relay[2];
static atomic_int relay_stop;

static tailrtc_sock_t relay_socket(uint16_t *port)
{
    tailrtc_sock_t s = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
    struct sockaddr_in a;
    memset(&a, 0, sizeof(a));
    a.sin_family = AF_INET;
    a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    socklen_t al = sizeof(a);
    CHECK(tailrtc_sock_is_valid(s) && bind(s, (struct sockaddr *)&a, (socklen_t)sizeof(a)) == 0 && getsockname(s, (struct sockaddr *)&a, &al) == 0);
    CHECK(tailrtc_os_sock_set_nonblocking(s) == 0);
    tailrtc_os_sock_disable_udp_connreset(s);
    *port = ntohs(a.sin_port);
    return s;
}

static void fifo_push(relay_fifo_t *f, const uint8_t *b, size_t n, uint64_t due)
{
    if (f->tail - f->head == 256 || n > sizeof(f->q[0].buf)) return; /* full: drop, like a router */
    relay_pkt_t *p = &f->q[f->tail++ % 256];
    p->due_us = due; p->len = n;
    memcpy(p->buf, b, n);
}

static void fifo_flush(relay_fifo_t *f, tailrtc_sock_t sock, const struct sockaddr_in *to, uint64_t now)
{
    while (f->head != f->tail && f->q[f->head % 256].due_us <= now) {
        relay_pkt_t *p = &f->q[f->head++ % 256];
        (void)tailrtc_os_udp_sendto(sock, p->buf, p->len, (const struct sockaddr *)to, (socklen_t)sizeof(*to));
    }
}

static void relay_main(void *arg)
{
    (void)arg;
    uint8_t b[2048];
    while (!atomic_load(&relay_stop)) {
        /* Nonblocking sockets. The same 1 ms tick also releases delayed packets. */
        tailrtc_os_sleep_ms(1);
        uint64_t now = tailrtc_now_us();
        for (int i = 0; i < 2; i++) {
            relay_t *r = &g_relay[i];
            struct sockaddr_in from;
            socklen_t fl;
            ssize_t n;
            while ((fl = sizeof(from)), (n = tailrtc_recvfrom(r->lsock, b, sizeof(b), 0, (struct sockaddr *)&from, &fl)) > 0) {
                r->client = from; r->has_client = 1;
                fifo_push(&r->up, b, (size_t)n, now + atomic_load(&r->up_ms) * 1000u);
            }
            while ((n = tailrtc_recvfrom(r->usock, b, sizeof(b), 0, NULL, NULL)) > 0) {
                uint8_t vpt = atomic_load(&r->video_pt);
                if (n > 12 && (b[0] >> 6) == 2 && vpt && (b[1] & 0x7F) == vpt) {
                    uint16_t seq = rd16(b + 2);
                    if (seq % 4 == 1 && !(r->seen_drop[seq >> 3] & (1u << (seq & 7))) &&
                        atomic_load(&r->drop_budget) > 0) {
                        r->seen_drop[seq >> 3] |= (uint8_t)(1u << (seq & 7));
                        atomic_fetch_sub(&r->drop_budget, 1);
                        atomic_fetch_add(&r->dropped, 1);
                        continue;
                    }
                }
                fifo_push(&r->down, b, (size_t)n, now + atomic_load(&r->down_ms) * 1000u);
            }
            fifo_flush(&r->up, r->usock, &r->host, now);
            if (r->has_client) fifo_flush(&r->down, r->lsock, &r->client, now);
        }
    }
}

/* The host locks onto the first request it sees, the client onto the first response. With
 * request/response orders crossed over two paths both ends must still end up on one path,
 * without adding a round trip; then NACK/RTX repairs loss on it. */
static void test_dual_path(int wan)
{
    host_state_t hs;
    client_state_t cs;
    memset(&hs, 0, sizeof(hs));
    memset(&cs, 0, sizeof(cs));
    cs.expect_codec = TAILRTC_CODEC_H264;
    tailrtc_config_t hc;
    memset(&hc, 0, sizeof(hc));
    hc.user_data = &hs;
    hc.on_connected = h_connected;
    hc.on_request_keyframe = h_keyframe;
    tailrtc_t *host = tailrtc_create(&hc);
    CHECK(host);
    hs.host = host;
    tailrtc_client_config_t cc;
    memset(&cc, 0, sizeof(cc));
    cc.user_data = &cs;
    cc.on_connected = c_connected;
    cc.on_disconnected = c_disconnected;
    cc.on_video_frame = c_frame;
    tailrtc_client_t *client = tailrtc_client_create(&cc);
    CHECK(client);
    static char offer[8192], answer[8192];
    CHECK(tailrtc_client_create_offer(client, "H264", 0, NULL, offer, sizeof(offer)) > 0);
    const char *ips[] = { "127.0.0.1" };
    CHECK(tailrtc_handle_offer(host, offer, ips, 1, answer, sizeof(answer)) == 0);
    const char *cl = strstr(answer, "a=candidate:");
    unsigned hport = 0;
    CHECK(cl && sscanf(cl, "a=candidate:%*s %*u %*s %*u %*s %u", &hport) == 1 && hport);

    memset(g_relay, 0, sizeof(g_relay));
    atomic_store(&relay_stop, 0);
    for (int i = 0; i < 2; i++) {
        relay_t *r = &g_relay[i];
        r->lsock = relay_socket(&r->lport);
        r->usock = relay_socket(&r->uport);
        r->host.sin_family = AF_INET;
        r->host.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
        r->host.sin_port = htons((uint16_t)hport);
    }
    atomic_store(&g_relay[0].up_ms, wan ? 40 : 30);
    atomic_store(&g_relay[0].down_ms, wan ? 40 : 0);
    atomic_store(&g_relay[1].down_ms, wan ? 145 : 60); /* first request, last response */
    strip_lines(answer, "a=candidate:");
    char extra[200];
    snprintf(extra, sizeof(extra),
             "a=candidate:1 1 udp 2130706431 127.0.0.1 %u typ host\r\na=candidate:2 1 udp 2130706431 127.0.0.1 %u typ host\r\n",
             g_relay[0].lport, g_relay[1].lport);
    CHECK(strlen(answer) + strlen(extra) < sizeof(answer));
    strcat(answer, extra);
    tailrtc_os_thread_t rt;
    CHECK(tailrtc_os_thread_start(&rt, relay_main, NULL) == 0);

    uint64_t t0 = tailrtc_now_ms();
    CHECK(tailrtc_client_apply_answer(client, answer) == 0);
    CHECK(wait_for(&cs.connected, 1, 5000));
    uint64_t connect_ms = tailrtc_now_ms() - t0;
    CHECK(wait_for(&hs.keyframe_req, 1, 2000));
    /* the host saw relay 1 first, the client heard relay 0 first: both must now use relay 0 */
    CHECK(((const struct sockaddr_in *)&host->remote_addr)->sin_port == htons(g_relay[0].uport));
    tailrtc_os_rmutex_lock(&client->lock);
    CHECK(client->remote.sin_port == htons(g_relay[0].lport));
    atomic_store(&g_relay[0].video_pt, client->ans.video_pt);
    tailrtc_os_rmutex_unlock(&client->lock);

    /* Short path and 80 ms RTT. Three FU packets per delta frame make the
     * six controlled drops cover both middle fragments and frame markers. */
    if (!wan) atomic_store(&g_relay[0].up_ms, 0);
    uint32_t ts = 3000;
    tailrtc_client_stats_t before = {0}, st = {0};
    for (int i = 0; i < 60; i++, ts += 3000) {
        if (i == 6) {
            tailrtc_client_get_stats(client, &before);
            atomic_store(&g_relay[0].drop_budget, 6);
        }
        CHECK(send_frame(host, ts, i % 30 == 0, i % 30 == 0 ? 5000 : (wan ? 2800 : 1200)) > 0);
        tailrtc_os_sleep_us(wan ? 33333 : 16000);
    }
    (void)wait_for(&cs.frames, 60, 1000);
    tailrtc_os_sleep_ms(200);
    tailrtc_client_get_stats(client, &st);
    fprintf(stderr, "dual path (WAN=%d): %d/60 frames, waiting-key drops=%llu, extra PLI=%llu, NACK=%llu\n",
            wan, atomic_load(&cs.frames), (unsigned long long)st.frames_dropped,
            (unsigned long long)(st.plis_sent - before.plis_sent), (unsigned long long)st.nacks_sent);
    CHECK(atomic_load(&g_relay[0].dropped) == 6);
    CHECK(st.nacks_sent > 0 && st.packets_lost == 0);
    CHECK(atomic_load(&cs.frames) >= 50);
    if (wan) CHECK(atomic_load(&cs.frames) == 60 && st.frames_dropped == 0 && st.plis_sent == before.plis_sent);
    tailrtc_os_rmutex_lock(&client->lock);
    CHECK(client->nnack == 0);
    tailrtc_os_rmutex_unlock(&client->lock);
    CHECK(st.path == TAILRTC_PATH_LOOPBACK && atomic_load(&cs.disconnected) == 0);
    tailrtc_client_destroy(client);
    tailrtc_destroy(host);
    atomic_store(&relay_stop, 1);
    CHECK(tailrtc_os_thread_join(&rt) == 0);
    for (int i = 0; i < 2; i++) { tailrtc_sock_close(g_relay[i].lsock); tailrtc_sock_close(g_relay[i].usock); }
    printf("test_client dual path: connected in %llu ms, %d video packets dropped and repaired, nacks=%llu, "
           "frames=%d dropped_waiting_keyframe=%llu\n",
           (unsigned long long)connect_ms, atomic_load(&g_relay[0].dropped), (unsigned long long)st.nacks_sent,
           atomic_load(&cs.frames), (unsigned long long)st.frames_dropped);
}

int main(void)
{
    CHECK(tailrtc_os_net_init() == 0);
    test_rng_failure();
    test_sr_reports();
    test_seq_accounting();
    test_late_repair();
    test_path_class();
    test_video_ssrc_parsing();
    test_answer_retry();
    test_sctp_failure();
    test_initial_keyframe();
    test_dual_path(0);
    test_dual_path(1);
    test_h265_receive();
    host_state_t hs;
    client_state_t cs;
    memset(&hs, 0, sizeof(hs));
    memset(&cs, 0, sizeof(cs));
    cs.expect_codec = TAILRTC_CODEC_H264;

    tailrtc_config_t hc;
    memset(&hc, 0, sizeof(hc));
    hc.user_data = &hs;
    hc.on_connected = h_connected;
    hc.on_disconnected = h_disconnected;
    hc.on_request_keyframe = h_keyframe;
    hc.on_target_bitrate = h_bitrate;
    hc.on_datachannel_open = h_dc_open;
    hc.on_datachannel_message = h_dc_msg;
    hc.max_bitrate_bps = 20000000;
    hc.min_bitrate_bps = 500000;
    tailrtc_t *host = tailrtc_create(&hc);
    CHECK(host);
    hs.host = host; /* before tailrtc_handle_offer starts the I/O thread */

    tailrtc_client_config_t cc;
    memset(&cc, 0, sizeof(cc));
    cc.user_data = &cs;
    cc.on_connected = c_connected;
    cc.on_disconnected = c_disconnected;
    cc.on_video_frame = c_frame;
    cc.on_audio_packet = c_audio;
    cc.on_datachannel_open = c_dc_open;
    cc.on_datachannel_message = c_dc_msg;
    tailrtc_client_t *client = tailrtc_client_create(&cc);
    CHECK(client);

    static char offer[8192], answer[8192];
    CHECK(tailrtc_client_create_offer(client, "H264", 1, "127.0.0.1", offer, sizeof(offer)) > 0);
    const char *ips[] = { "127.0.0.1" };
    CHECK(tailrtc_handle_offer(host, offer, ips, 1, answer, sizeof(answer)) == 0);
    CHECK(strstr(answer, "a=setup:passive") != NULL);
    uint64_t t0 = tailrtc_now_ms();
    CHECK(tailrtc_client_apply_answer(client, answer) == 0);
    CHECK(tailrtc_client_apply_answer(client, answer) == -1); /* only once; the live session is untouched */

    CHECK(wait_for(&cs.connected, 1, 5000));
    uint64_t connect_ms = tailrtc_now_ms() - t0;
    CHECK(wait_for(&hs.connected, 1, 5000));
    CHECK(wait_for(&hs.keyframe_req, 1, 2000)); /* client PLIs until the first keyframe */

    /* frames before the first keyframe are dropped, then everything flows */
    CHECK(send_frame(host, 1000, 0, 800) > 0);
    tailrtc_os_sleep_us(50000);
    CHECK(atomic_load(&cs.frames) == 0);
    uint32_t ts = 3000;
    for (int i = 0; i < 60; i++, ts += 3000) {
        CHECK(send_frame(host, ts, i % 30 == 0, i % 30 == 0 ? 5000 : 1200) > 0);
        tailrtc_os_sleep_us(16000);
    }
    CHECK(wait_for(&cs.frames, 55, 2000));
    CHECK(atomic_load(&cs.keyframes) >= 2);
    CHECK(atomic_load(&cs.key_has_params) == 1 && atomic_load(&cs.key_has_irap) == 1);

    /* explicit keyframe request: new PLI reaches the host, deltas are dropped until the next keyframe */
    tailrtc_os_sleep_us(300000); /* past the client's 250 ms PLI rate limit */
    int req_before = atomic_load(&hs.keyframe_req);
    int frames_before = atomic_load(&cs.frames);
    tailrtc_client_stats_t kst;
    tailrtc_client_get_stats(client, &kst);
    uint64_t plis_before = kst.plis_sent, dropped_before = kst.frames_dropped;
    tailrtc_client_request_keyframe(client);
    CHECK(wait_for(&hs.keyframe_req, req_before + 1, 1000));
    CHECK(send_frame(host, ts, 0, 1200) > 0);
    ts += 3000;
    tailrtc_os_sleep_us(100000);
    CHECK(atomic_load(&cs.frames) == frames_before);
    CHECK(send_frame(host, ts, 1, 5000) > 0);
    ts += 3000;
    CHECK(wait_for(&cs.frames, frames_before + 1, 1000));
    tailrtc_client_get_stats(client, &kst);
    CHECK(kst.plis_sent > plis_before && kst.frames_dropped > dropped_before);

    /* data channels: client opens both, host sees them; messages both ways */
    CHECK(wait_for(&cs.dc_open, 2, 5000));
    CHECK(wait_for(&hs.dc_open, 2, 5000));
    CHECK(tailrtc_client_send(client, "input", (const uint8_t *)"{\"type\":\"ping\"}", 15, 0) == 0);
    CHECK(wait_for(&hs.dc_msgs, 1, 2000));
    CHECK(strcmp(hs.last_msg, "{\"type\":\"ping\"}") == 0);
    CHECK(tailrtc_client_send(client, "nope", (const uint8_t *)"x", 1, 0) == -1);
    CHECK(tailrtc_send_datachannel(host, "pong", 4) == 0);
    CHECK(wait_for(&cs.dc_msgs, 1, 2000));
    CHECK(strcmp(cs.last_msg, "pong") == 0 && strcmp(cs.last_label, "input") == 0);

    /* mouse channel both ways: client -> host on stream 2, host replies on stream 2 */
    for (int i = 1; i <= 3; i++) {
        CHECK(tailrtc_client_send(client, "mouse", (const uint8_t *)MOUSE_PING, strlen(MOUSE_PING), 0) == 0);
        CHECK(wait_for(&hs.mouse_msgs, i, 2000));
        CHECK(wait_for(&cs.mouse_msgs, i, 2000));
    }
    CHECK(atomic_load(&hs.dc_msgs) == 1 && atomic_load(&cs.dc_msgs) == 1); /* input counts untouched */

    /* live audio goes out unordered on the same stream; ordered mouse messages keep their numbering */
    CHECK(tailrtc_client_send_droppable(client, (const uint8_t *)"\x0B\x00\x01\x01mic", 7) == 0);
    CHECK(wait_for(&hs.dc_msgs, 2, 2000));
    CHECK(memcmp(hs.last_msg, "\x0B\x00\x01\x01mic", 7) == 0);
    atomic_store(&hs.dc_msgs, 1);
    CHECK(tailrtc_client_send(client, "input", (const uint8_t *)"{\"type\":\"ping\"}", 15, 0) == 0);
    CHECK(wait_for(&hs.dc_msgs, 2, 2000));
    atomic_store(&hs.dc_msgs, 1);
    CHECK(tailrtc_client_send(client, "mouse", (const uint8_t *)MOUSE_PING, strlen(MOUSE_PING), 0) == 0);
    CHECK(wait_for(&hs.mouse_msgs, 4, 2000));

    /* RR: counted only for PT=201 (tailrtc_media.c); the start-up RTT bitrate callback is not evidence. */
    tailrtc_stats_t hst;
    memset(&hst, 0, sizeof(hst));
    for (int i = 0; i < 300 && hst.rtcp_rr_received == 0; i++) {
        tailrtc_get_stats(host, &hst);
        if (hst.rtcp_rr_received == 0) tailrtc_os_sleep_us(10000);
    }
    CHECK(hst.rtcp_rr_received > 0);

    /* transport-cc: the host BWE parsed at least one feedback packet, observed on the host I/O thread */
    for (int i = 0; i < 30 && !atomic_load(&hs.twcc_seen); i++) {
        int before = atomic_load(&hs.twcc_probes);
        CHECK(tailrtc_client_send(client, "input", (const uint8_t *)TWCC_PROBE, strlen(TWCC_PROBE), 0) == 0);
        CHECK(wait_for(&hs.twcc_probes, before + 1, 1000));
        if (!atomic_load(&hs.twcc_seen)) tailrtc_os_sleep_us(100000);
    }
    CHECK(atomic_load(&hs.twcc_seen) == 1);
    CHECK(atomic_load(&hs.dc_msgs) == 1 && strcmp(hs.last_msg, "{\"type\":\"ping\"}") == 0);

    /* audio flows and both streams' sender reports arrive on one host wall clock */
    static const uint8_t opus[3] = {0xFC, 0xFF, 0xFE};
    tailrtc_client_stats_t cst;
    memset(&cst, 0, sizeof(cst));
    uint32_t ats = 48000;
    for (int i = 0; i < 150 && (cst.video_clock.count < 2 || cst.audio_clock.count < 2); i++, ats += 960) {
        CHECK(tailrtc_send_audio_packet(host, opus, sizeof(opus), ats) == 0);
        if (i % 3 == 0) { CHECK(send_frame(host, ts, 0, 1200) > 0); ts += 3000; }
        tailrtc_os_sleep_us(20000);
        tailrtc_client_get_stats(client, &cst);
    }
    CHECK(atomic_load(&cs.audio_pkts) > 0);
    CHECK(cst.video_clock.count >= 2 && cst.audio_clock.count >= 2);
    CHECK(cst.video_clock.ssrc == tailrtc_client_answer_video_ssrc(answer));
    CHECK(cst.audio_clock.ssrc == audio_ssrc_of(answer) && cst.audio_clock.ssrc != cst.video_clock.ssrc);
    {
        /* NTP elapsed between the two reports matches local receive time elapsed */
        double dn = ((int64_t)(cst.audio_clock.ntp - cst.video_clock.ntp)) / 4294967296.0;
        double dr = ((int64_t)(cst.audio_clock.received_us - cst.video_clock.received_us)) / 1e6;
        CHECK(absd(dn - dr) < 0.05);
    }

    tailrtc_client_get_stats(client, &cst);
    CHECK(cst.path == TAILRTC_PATH_LOOPBACK);
    CHECK(cst.video_packets_received > 0 && cst.video_bytes_received > 0);
    CHECK(cst.video_bytes_received < cst.bytes_received);
    CHECK(cst.video_packets_received + cst.audio_packets_received <= cst.packets_received);
    CHECK(cst.audio_packets_received >= (uint64_t)atomic_load(&cs.audio_pkts));
    CHECK(cst.ice_connected && cst.dtls_connected && cst.sctp_connected);
    CHECK(cst.codec == TAILRTC_CODEC_H264);
    CHECK(cst.plis_sent >= 1);
    CHECK(cst.frames_dropped >= 1);
    CHECK(atomic_load(&cs.disconnected) == 0);

    tailrtc_client_destroy(client);
    tailrtc_destroy(host);
    printf("test_client OK: single path connected in %llu ms, frames=%d keyframes=%d plis=%llu rtt=%.1fms\n",
           (unsigned long long)connect_ms, atomic_load(&cs.frames), atomic_load(&cs.keyframes),
           (unsigned long long)cst.plis_sent, cst.rtt_ms);
    return 0;
}
