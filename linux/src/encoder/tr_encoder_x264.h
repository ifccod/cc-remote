#pragma once
#include "tr_encoder.h"

/* Optional, SHM-only H.264 backend. It never claims DMA-BUF or HEVC support. */
void *tr_x264_create(const tr_encoder_cfg_t *cfg, tr_packet_cb on_pkt, void *userdata);
int tr_x264_encode(void *ctx, const tr_frame_t *frame, bool force_idr);
int tr_x264_set_bitrate(void *ctx, uint32_t bitrate_bps);
const char *tr_x264_backend_name(const void *ctx);
void tr_x264_destroy(void *ctx);
