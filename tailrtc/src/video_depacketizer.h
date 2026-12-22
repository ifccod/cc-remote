#ifndef TAILRTC_VIDEO_DEPACKETIZER_H
#define TAILRTC_VIDEO_DEPACKETIZER_H

#include "tailrtc.h"

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Hard memory and packet bounds (all buffers are pre-allocated at create time). */
#define TAILRTC_VDEP_DEFAULT_MAX_FRAME_BYTES  (2u * 1024u * 1024u) /* 2 MiB */
#define TAILRTC_VDEP_HARD_MAX_FRAME_BYTES     (8u * 1024u * 1024u) /* 8 MiB */
#define TAILRTC_VDEP_DEFAULT_MAX_PACKETS      256u
#define TAILRTC_VDEP_MIN_PACKETS              4u
#define TAILRTC_VDEP_HARD_MAX_PACKETS         1024u
#define TAILRTC_VDEP_MIN_FRAME_BYTES          64u
#define TAILRTC_VDEP_MAX_RTP_PACKET_BYTES     1500u

/* Return codes for tailrtc_vdep_push_rtp(). */
enum {
    TAILRTC_VDEP_OK              =  0, /* Packet accepted and buffered; frame not yet complete */
    TAILRTC_VDEP_FRAME_READY     =  1, /* Packet accepted; call tailrtc_vdep_pop_frame() in a loop */
    TAILRTC_VDEP_DUPLICATE       =  2, /* Duplicate RTP sequence number ignored */
    TAILRTC_VDEP_STALE           =  3, /* Stale/late RTP sequence number ignored */
    TAILRTC_VDEP_FILTERED        =  4, /* Valid RTP header ignored due to PT or SSRC filter */
    TAILRTC_VDEP_ERR_INVALID_ARG = -1, /* Invalid API argument */
    TAILRTC_VDEP_ERR_MALFORMED   = -2, /* Malformed RTP header or H.264/H.265 payload framing */
    TAILRTC_VDEP_ERR_TOO_LARGE   = -3  /* Single RTP packet exceeds TAILRTC_VDEP_MAX_RTP_PACKET_BYTES */
};

typedef struct tailrtc_vdep_s tailrtc_vdep_t;

typedef struct tailrtc_vdep_config_s {
    tailrtc_video_codec_t codec; /* TAILRTC_CODEC_H264 or TAILRTC_CODEC_H265 */
    uint8_t expected_pt;         /* 0 = accept any dynamic/non-RTCP PT; 1..127 = enforce exact PT */
    uint32_t expected_ssrc;      /* 0 = accept any SSRC; non-zero = enforce exact SSRC */
    size_t max_frame_bytes;      /* 0 = default (2 MiB); else [64 .. 8 MiB] */
    size_t max_packets;          /* 0 = default (256); else [4 .. 1024] */
} tailrtc_vdep_config_t;

typedef struct tailrtc_vdep_frame_s {
    const uint8_t *data;         /* Annex B bitstream (00 00 00 01 prefixed NALs) */
    size_t len;                  /* Total byte length of data */
    tailrtc_video_codec_t codec; /* Codec of this frame */
    uint32_t rtp_timestamp;      /* 90 kHz RTP timestamp */
    uint32_t ssrc;               /* RTP SSRC of the assembled frame */
    uint16_t first_seq;          /* First RTP sequence number in the frame */
    uint16_t last_seq;           /* Last RTP sequence number in the frame */
    uint32_t nal_count;          /* Number of Annex B NAL units emitted */
    int is_keyframe;             /* 1 if IDR (H.264 type 5) or IRAP (H.265 types 16..21) */
    int has_param_sets;          /* 1 if SPS/PPS (H.264 7/8) or VPS/SPS/PPS (H.265 32..34) */
    int discontinuous;           /* 1 if packet loss/drop/eviction preceded this frame */
} tailrtc_vdep_frame_t;

typedef struct tailrtc_vdep_stats_s {
    uint64_t packets_received;
    uint64_t packets_accepted;
    uint64_t packets_duplicate;
    uint64_t packets_stale;
    uint64_t packets_filtered;
    uint64_t packets_malformed;
    uint64_t packets_lost;
    uint64_t packets_evicted;
    uint64_t frames_assembled;
    uint64_t keyframes_assembled;
    uint64_t frames_dropped;
    uint64_t frame_overflows;
    size_t buffered_packets;
    size_t max_frame_bytes;
    size_t max_packets;
    size_t memory_bytes;
} tailrtc_vdep_stats_t;

/*
 * Creates a bounded H.264/H.265 RTP video depacketizer.
 * Pre-allocates all packet and Annex B frame buffers up front (zero hot-path malloc).
 * Returns NULL if config is invalid or exceeds hard memory ceilings.
 */
tailrtc_vdep_t *tailrtc_vdep_create(const tailrtc_vdep_config_t *config);

/*
 * Destroys the depacketizer and frees all pre-allocated buffers. Safe with NULL.
 */
void tailrtc_vdep_destroy(tailrtc_vdep_t *vdep);

/*
 * Clears buffered packets and sequence tracking state while preserving configuration,
 * pre-allocated buffers, and cumulative counters.
 */
void tailrtc_vdep_reset(tailrtc_vdep_t *vdep);

/*
 * Feeds a single ALREADY-AUTHENTICATED AND DECRYPTED RTP packet into the depacketizer.
 * Returns TAILRTC_VDEP_OK (0), TAILRTC_VDEP_FRAME_READY (1), DUPLICATE/STALE/FILTERED (>1),
 * or a negative TAILRTC_VDEP_ERR_* code on malformed/invalid input.
 */
int tailrtc_vdep_push_rtp(tailrtc_vdep_t *vdep, const uint8_t *pkt, size_t len);

/*
 * Pops the next complete Annex B video frame.
 * Returned frame->data points to an internal buffer valid until the next call to
 * tailrtc_vdep_pop_frame(), tailrtc_vdep_push_rtp(), tailrtc_vdep_reset(), or destroy().
 * Returns 1 if a frame was produced, 0 if no complete frame is available, or <0 on invalid args.
 */
int tailrtc_vdep_pop_frame(tailrtc_vdep_t *vdep, tailrtc_vdep_frame_t *out_frame);

/*
 * As above, but before dropping an incomplete access unit to reach a later
 * inter frame, return TAILRTC_VDEP_GAP and its first missing sequence number.
 * The caller can wait for a pending retransmission, or call the normal pop
 * immediately. Self-contained keyframes and a 75% full ring bypass this wait.
 */
#define TAILRTC_VDEP_GAP 5
int tailrtc_vdep_pop_frame_guarded(tailrtc_vdep_t *vdep, tailrtc_vdep_frame_t *out_frame,
                                   uint16_t *missing_seq);

/*
 * Copies current counters and memory bounds into *out_stats.
 */
void tailrtc_vdep_get_stats(const tailrtc_vdep_t *vdep, tailrtc_vdep_stats_t *out_stats);

#ifdef __cplusplus
}
#endif

#endif /* TAILRTC_VIDEO_DEPACKETIZER_H */
