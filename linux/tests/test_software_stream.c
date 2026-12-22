/* Headless synthetic RGB -> x264 -> TailRTC -> client -> H.264 decoder.
 * Only the test target links libavcodec. No files, screen or input events. */
#include "encoder/tr_encoder_x264.h"
#include "tailrtc_client.h"
#include "test_common.h"

#include <libavcodec/avcodec.h>
#include <stdatomic.h>
#include <string.h>
#include <unistd.h>

enum { W = 320, H = 180, FRAMES = 16 };
static const char *loopback = "127.0.0.1";
static atomic_bool connected, ready;
static struct {
    uint8_t bytes[256 * 1024];
    size_t length;
    uint32_t timestamp;
    int key;
} received;

static void wait_for(atomic_bool *flag) {
    for (int i = 0; i < 3000 && !atomic_load(flag); ++i) usleep(1000);
    CHECK(atomic_load(flag));
}

static void opened(void *ctx, const char *name) {
    (void)ctx;
    if (!strcmp(name, "input")) atomic_store(&connected, true);
}

static void receive(void *ctx, tailrtc_video_codec_t codec, const uint8_t *data,
                    size_t size, uint32_t timestamp, int key) {
    (void)ctx;
    CHECK(!atomic_load(&ready) && codec == TAILRTC_CODEC_H264);
    CHECK(size && size <= sizeof(received.bytes));
    memcpy(received.bytes, data, size);
    received.length = size;
    received.timestamp = timestamp;
    received.key = key;
    atomic_store(&ready, true);
}

static void send_packet(const tr_encoded_pkt_t *pkt, void *ctx) {
    CHECK(pkt->data && pkt->size > 4 && pkt->encode_ms >= 0);
    tailrtc_video_frame_t frame = {
        .codec = TAILRTC_CODEC_H264, .data = pkt->data, .len = pkt->size, .is_avcc = 0,
        .rtp_timestamp_90khz = (uint32_t)(pkt->pts_us * 90 / 1000),
        .is_keyframe = pkt->is_keyframe,
    };
    CHECK(tailrtc_send_video_frame_ex(ctx, &frame) > 0);
}

static void check_image(AVCodecContext *decoder, int index) {
    AVPacket *packet = av_packet_alloc();
    AVFrame *frame = av_frame_alloc();
    CHECK(packet && frame && av_new_packet(packet, (int)received.length) == 0);
    memcpy(packet->data, received.bytes, received.length);
    CHECK(avcodec_send_packet(decoder, packet) == 0);
    CHECK(avcodec_receive_frame(decoder, frame) == 0);
    CHECK(frame->width == W && frame->height == H && frame->format == AV_PIX_FMT_YUV420P);
    const uint8_t *y = frame->data[0] + (H / 2) * frame->linesize[0];
    const uint8_t *v = frame->data[2] + (H / 4) * frame->linesize[2];
    /* Alternating red/white ensures a stale image or a red/blue swap fails. */
    int red_x = (index & 1) ? W / 4 : 3 * W / 4;
    CHECK(y[red_x] > 47 && y[red_x] < 81 && y[W - red_x] > 210);
    CHECK(v[red_x / 2] > 200);
    av_frame_free(&frame);
    av_packet_free(&packet);
}

int main(void) {
    char offer[16384], answer[16384];
    tailrtc_config_t host_cfg = {.on_datachannel_open = opened};
    tailrtc_client_config_t client_cfg = {.on_video_frame = receive};
    tailrtc_t *host = tailrtc_create(&host_cfg);
    tailrtc_client_t *client = tailrtc_client_create(&client_cfg);
    CHECK(host && client);
    CHECK(tailrtc_client_create_offer(client, "H264", 0, loopback, offer, sizeof(offer)) > 0);
    tailrtc_set_preferred_codec(host, "H264");
    CHECK(tailrtc_handle_offer(host, offer, &loopback, 1, answer, sizeof(answer)) == 0);
    CHECK(tailrtc_client_apply_answer(client, answer) == 0);
    wait_for(&connected);

    const AVCodec *h264 = avcodec_find_decoder(AV_CODEC_ID_H264);
    CHECK(h264);
    AVCodecContext *decoder = avcodec_alloc_context3(h264);
    CHECK(decoder);
    decoder->thread_count = 1;
    CHECK(avcodec_open2(decoder, h264, NULL) == 0);
    tr_encoder_cfg_t cfg = {
        .codec = TR_CODEC_H264, .width = W, .height = H, .fps = 30,
        .bitrate_bps = 2000000, .h264_profile_idc = 66,
    };
    tr_encoder_cfg_t invalid = cfg;
    invalid.codec = TR_CODEC_HEVC;
    CHECK(!tr_x264_create(&invalid, send_packet, host));
    invalid = cfg;
    invalid.width++;
    CHECK(!tr_x264_create(&invalid, send_packet, host));
    void *enc = tr_x264_create(&cfg, send_packet, host);
    CHECK(enc && !strcmp(tr_x264_backend_name(enc), "x264"));
    CHECK(tr_x264_set_bitrate(enc, 0) != 0);
    for (int i = 0; i < FRAMES; ++i) {
        const bool scale = i >= FRAMES / 2;
        const bool rgb = (i & 2) != 0;
        uint32_t w = scale ? 2 * W + 1 : W, h = scale ? 2 * H + 1 : H;
        uint32_t stride = w * 4 + 12;
        uint8_t *pixels = calloc(h, stride);
        CHECK(pixels);
        for (uint32_t y = 0; y < h; ++y) {
            for (uint32_t x = 0; x < w; ++x) {
                uint8_t *p = pixels + y * stride + 4 * x;
                if ((x < w / 2) == (i & 1)) p[rgb ? 0 : 2] = 255;
                else memset(p, 255, 3);
            }
        }
        tr_frame_t source = {
            .width = w, .height = h, .stride = stride, .shm_data = pixels, .shm_size = h * stride,
            .pts_us = i * 1000000LL / 30, .drm_format = rgb ? 0x34324258u : 0x34325258u,
        };
        if (i == 0) {
            tr_frame_t bad = source;
            bad.shm_size--;
            CHECK(tr_x264_encode(enc, &bad, false) != 0);
            bad = source;
            bad.is_dmabuf = true;
            CHECK(tr_x264_encode(enc, &bad, false) != 0);
            bad = source;
            bad.drm_format = 0;
            CHECK(tr_x264_encode(enc, &bad, false) != 0);
        }
        if (i == 4 || i == 12) CHECK(tr_x264_set_bitrate(enc, i == 4 ? 500000 : 1500000) == 0);
        const bool force = i == 0 || i == 8;
        CHECK(tr_x264_encode(enc, &source, force) == 0);
        free(pixels);
        wait_for(&ready);
        CHECK(received.timestamp == (uint32_t)(source.pts_us * 90 / 1000));
        CHECK(!force || received.key);
        if (force) avcodec_flush_buffers(decoder);
        check_image(decoder, i);
        atomic_store(&ready, false);
    }
    tailrtc_client_stats_t stats = {0};
    tailrtc_client_get_stats(client, &stats);
    CHECK(stats.frames_received == FRAMES && !stats.packets_lost && !stats.frames_dropped);
    tr_x264_destroy(enc);
    avcodec_free_context(&decoder);
    tailrtc_client_destroy(client);
    tailrtc_destroy(host);
    puts("H.264 software loopback passed: 16 frames, two IDRs, padded RGB/BGR, scaling and bitrate changes");
    return 0;
}
