#include "tr_encoder_x264.h"
#include "tr_nv12.h"

#include <stdlib.h>
#include <time.h>
#include <x264.h>

typedef struct {
    x264_t *codec;
    x264_picture_t input;
    uint32_t width, height;
    int64_t next_pts;
    tr_packet_cb on_packet;
    void *userdata;
} software_encoder_t;

static double monotonic_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec * 1000.0 + (double)ts.tv_nsec / 1e6;
}

static void set_rate(x264_param_t *p, uint32_t bps) {
    int kbps = (int)(bps / 1000u);
    p->rc.i_rc_method = X264_RC_ABR;
    p->rc.i_bitrate = kbps;
    p->rc.i_vbv_max_bitrate = kbps;
    p->rc.i_vbv_buffer_size = kbps / 4;
}

void *tr_x264_create(const tr_encoder_cfg_t *cfg, tr_packet_cb on_pkt, void *userdata) {
    if (!cfg || !on_pkt || cfg->codec != TR_CODEC_H264 ||
        cfg->width < 2 || cfg->height < 2 || cfg->width > 4096 || cfg->height > 4096 ||
        ((cfg->width | cfg->height) & 1u) || !cfg->fps || cfg->fps > 240 ||
        (cfg->bitrate_bps && cfg->bitrate_bps < 4000u)) return NULL;
    x264_param_t p;
    if (x264_param_default_preset(&p, "ultrafast", "zerolatency") < 0) return NULL;
    p.i_width = (int)cfg->width;
    p.i_height = (int)cfg->height;
    p.i_csp = X264_CSP_NV12;
    p.i_fps_num = p.i_timebase_den = cfg->fps;
    p.i_fps_den = p.i_timebase_num = 1;
    p.i_threads = 2;
    p.i_keyint_max = (int)cfg->fps * 2;
    p.b_repeat_headers = 1;
    p.b_annexb = 1;
    p.i_log_level = X264_LOG_ERROR;
    p.vui.i_colorprim = p.vui.i_transfer = p.vui.i_colmatrix = 1; /* BT.709 */
    p.vui.b_fullrange = 0;
    set_rate(&p, cfg->bitrate_bps ? cfg->bitrate_bps : 4000000u);
    const char *profile = cfg->h264_profile_idc == 66 ? "baseline" :
                          cfg->h264_profile_idc == 77 ? "main" : "high";
    if (x264_param_apply_profile(&p, profile) < 0) return NULL;

    software_encoder_t *enc = calloc(1, sizeof(*enc));
    if (!enc) return NULL;
    enc->codec = x264_encoder_open(&p);
    if (!enc->codec || x264_picture_alloc(&enc->input, p.i_csp, p.i_width, p.i_height) < 0) {
        if (enc->codec) x264_encoder_close(enc->codec);
        free(enc);
        return NULL;
    }
    enc->width = cfg->width;
    enc->height = cfg->height;
    enc->on_packet = on_pkt;
    enc->userdata = userdata;
    return enc;
}

int tr_x264_encode(void *ctx, const tr_frame_t *frame, bool force_idr) {
    software_encoder_t *enc = ctx;
    if (!enc || !frame || frame->is_dmabuf || !frame->shm_data || frame->y_invert ||
        !frame->width || !frame->height || frame->width > UINT32_MAX / 4u) return -1;
    switch (frame->drm_format) {
        case TR_DRM_FORMAT_ARGB8888: case TR_DRM_FORMAT_XRGB8888:
        case TR_DRM_FORMAT_ABGR8888: case TR_DRM_FORMAT_XBGR8888: break;
        default: return -1;
    }
    uint32_t stride = frame->stride ? frame->stride : frame->width * 4u;
    if (stride < frame->width * 4u || frame->height > frame->shm_size / stride) return -1;

    double start = monotonic_ms();
    x264_image_t *img = &enc->input.img;
    if (frame->width == enc->width && frame->height == enc->height) {
        rgb32_to_nv12_bt709(frame->shm_data, stride, frame->width, frame->height,
                            frame->drm_format, img->plane[0], img->i_stride[0],
                            img->plane[1], img->i_stride[1]);
    } else {
        rgb32_to_nv12_bt709_scaled(frame->shm_data, stride, frame->width, frame->height,
                                   enc->width, enc->height, frame->drm_format,
                                   img->plane[0], img->i_stride[0], img->plane[1], img->i_stride[1]);
    }
    enc->input.i_type = force_idr ? X264_TYPE_IDR : X264_TYPE_AUTO;
    enc->input.i_pts = enc->next_pts++;
    x264_picture_t out;
    x264_nal_t *nals = NULL;
    int count = 0;
    int bytes = x264_encoder_encode(enc->codec, &nals, &count, &enc->input, &out);
    /* No B-frames, frame threads or lookahead. The callback borrows x264's
     * contiguous Annex B data until this call returns. */
    if (bytes <= 0 || !count || !nals || out.i_pts != enc->input.i_pts) return -1;
    tr_encoded_pkt_t pkt = {
        .data = nals[0].p_payload, .size = (size_t)bytes, .pts_us = frame->pts_us,
        .is_keyframe = out.b_keyframe != 0, .encode_ms = monotonic_ms() - start,
    };
    enc->on_packet(&pkt, enc->userdata);
    return 0;
}

int tr_x264_set_bitrate(void *ctx, uint32_t bitrate_bps) {
    software_encoder_t *enc = ctx;
    if (!enc || bitrate_bps < 4000u) return -1;
    x264_param_t p;
    x264_encoder_parameters(enc->codec, &p);
    set_rate(&p, bitrate_bps);
    return x264_encoder_reconfig(enc->codec, &p);
}

const char *tr_x264_backend_name(const void *ctx) {
    (void)ctx;
    return "x264";
}

void tr_x264_destroy(void *ctx) {
    software_encoder_t *enc = ctx;
    if (!enc) return;
    x264_encoder_close(enc->codec);
    x264_picture_clean(&enc->input);
    free(enc);
}
