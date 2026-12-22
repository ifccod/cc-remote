#include "video_depacketizer.h"

#include <stdlib.h>
#include <string.h>

#define RTP_MIN_HDR_LEN 12u
#define ANNEXB_SC_LEN   4u

static const uint8_t k_annexb_sc[ANNEXB_SC_LEN] = {0x00u, 0x00u, 0x00u, 0x01u};

/* Per-slot metadata for one buffered RTP video payload. */
typedef struct vdep_slot_s {
    uint8_t used;
    uint8_t marker;
    uint8_t starts_param_set; /* 1 if payload starts with SPS (H.264) or VPS/SPS (H.265) */
    uint8_t has_keyframe_nal; /* 1 if payload carries IDR (H.264) or IRAP (H.265) start/NAL */
    uint16_t seq;
    uint16_t payload_len;
    uint32_t ts;
    uint32_t ssrc;
    uint8_t *payload;
} vdep_slot_t;

struct tailrtc_vdep_s {
    tailrtc_vdep_config_t config;
    size_t max_frame_bytes;
    size_t max_packets;
    size_t ring_cap;    /* power of two >= max_packets (<= TAILRTC_VDEP_HARD_MAX_PACKETS) */
    size_t ring_mask;   /* ring_cap - 1 */
    size_t memory_bytes;

    vdep_slot_t *slots;
    uint8_t *pkt_arena; /* ring_cap * TAILRTC_VDEP_MAX_RTP_PACKET_BYTES */
    uint8_t *frame_buf; /* max_frame_bytes */

    int has_next_seq;
    uint16_t next_seq;
    int has_high_seq;
    uint16_t high_seq;
    int has_advanced_seq;
    int discontinuous_next;
    size_t buffered_count;

    tailrtc_vdep_stats_t stats;
};

static uint16_t rd_be16(const uint8_t *p)
{
    return (uint16_t)(((uint16_t)p[0] << 8) | (uint16_t)p[1]);
}

static uint32_t rd_be32(const uint8_t *p)
{
    return ((uint32_t)p[0] << 24) |
           ((uint32_t)p[1] << 16) |
           ((uint32_t)p[2] << 8)  |
           (uint32_t)p[3];
}

/* Wraparound-safe signed difference (a - b) in [-32768, 32767] without signed-cast UB. */
static int32_t seq_diff(uint16_t a, uint16_t b)
{
    uint16_t d = (uint16_t)(a - b);
    return (d < 0x8000u) ? (int32_t)d : ((int32_t)d - 0x10000);
}

static size_t next_pow2(size_t v)
{
    size_t p = 1u;
    while (p < v && p < TAILRTC_VDEP_HARD_MAX_PACKETS) {
        p <<= 1u;
    }
    return p;
}

/* ---- RTP header parsing (RFC 3550 + RFC 8285 + RFC 5761 guard) ---- */
typedef struct parsed_rtp_s {
    uint8_t marker;
    uint8_t pt;
    uint16_t seq;
    uint32_t ts;
    uint32_t ssrc;
    const uint8_t *payload;
    size_t payload_len;
} parsed_rtp_t;

static int parse_rtp_packet(const uint8_t *pkt, size_t len, parsed_rtp_t *out)
{
    if (!pkt || len < RTP_MIN_HDR_LEN) {
        return -1;
    }
    uint8_t b0 = pkt[0];
    uint8_t b1 = pkt[1];
    uint8_t version = (uint8_t)(b0 >> 6);
    if (version != 2u) {
        return -1;
    }
    /* RFC 5761 §4: reject RTCP packet types (192..223) if not already demuxed. */
    if (b1 >= 192u && b1 <= 223u) {
        return -1;
    }

    int has_pad = (b0 & 0x20u) != 0u;
    int has_ext = (b0 & 0x10u) != 0u;
    size_t csrc_count = (size_t)(b0 & 0x0Fu);

    size_t off = RTP_MIN_HDR_LEN + csrc_count * 4u;
    if (off > len) {
        return -1;
    }

    if (has_ext) {
        if (off + 4u > len) {
            return -1;
        }
        uint16_t ext_words = rd_be16(pkt + off + 2u);
        size_t ext_bytes = (size_t)ext_words * 4u;
        off += 4u;
        if (ext_bytes > len - off) {
            return -1;
        }
        off += ext_bytes;
    }

    size_t end = len;
    if (has_pad) {
        if (end <= off) {
            return -1;
        }
        uint8_t pad_len = pkt[end - 1u];
        if (pad_len == 0u || (size_t)pad_len > end - off) {
            return -1;
        }
        end -= (size_t)pad_len;
    }

    if (end <= off) {
        return -1;
    }

    out->marker = (uint8_t)((b1 & 0x80u) != 0u ? 1u : 0u);
    out->pt = (uint8_t)(b1 & 0x7Fu);
    out->seq = rd_be16(pkt + 2u);
    out->ts = rd_be32(pkt + 4u);
    out->ssrc = rd_be32(pkt + 8u);
    out->payload = pkt + off;
    out->payload_len = end - off;
    return 0;
}

/* ---- Single-packet payload framing validation & quick NAL hints ---- */
static int validate_h264_payload(const uint8_t *pay,
                                 size_t len,
                                 uint8_t *out_starts_ps,
                                 uint8_t *out_has_kf)
{
    *out_starts_ps = 0u;
    *out_has_kf = 0u;
    if (!pay || len < 1u) {
        return -1;
    }
    uint8_t b0 = pay[0];
    if ((b0 & 0x80u) != 0u) { /* forbidden_zero_bit must be 0 */
        return -1;
    }
    uint8_t ntype = (uint8_t)(b0 & 0x1Fu);

    if (ntype >= 1u && ntype <= 23u) {
        if (ntype == 7u) {
            *out_starts_ps = 1u;
        } else if (ntype == 5u) {
            *out_has_kf = 1u;
        }
        return 0;
    }

    if (ntype == 24u) { /* STAP-A (RFC 6184 §5.7.1) */
        size_t off = 1u;
        size_t units = 0u;
        while (off < len) {
            if (off + 2u > len) {
                return -1;
            }
            uint16_t nsize = rd_be16(pay + off);
            off += 2u;
            if (nsize == 0u || (size_t)nsize > len - off) {
                return -1;
            }
            uint8_t nb0 = pay[off];
            if ((nb0 & 0x80u) != 0u) {
                return -1;
            }
            uint8_t inner_type = (uint8_t)(nb0 & 0x1Fu);
            if (inner_type < 1u || inner_type > 23u) {
                return -1;
            }
            if (units == 0u && inner_type == 7u) {
                *out_starts_ps = 1u;
            }
            if (inner_type == 5u) {
                *out_has_kf = 1u;
            }
            off += (size_t)nsize;
            units++;
        }
        return units > 0u ? 0 : -1;
    }

    if (ntype == 28u) { /* FU-A (RFC 6184 §5.8) */
        if (len < 3u) { /* 1B indicator + 1B FU header + >=1B fragment */
            return -1;
        }
        uint8_t fu_hdr = pay[1];
        int s = (fu_hdr & 0x80u) != 0u;
        int e = (fu_hdr & 0x40u) != 0u;
        int r = (fu_hdr & 0x20u) != 0u;
        uint8_t orig_type = (uint8_t)(fu_hdr & 0x1Fu);
        if (r || (s && e) || orig_type < 1u || orig_type > 23u) {
            return -1;
        }
        if (s && orig_type == 7u) {
            *out_starts_ps = 1u;
        }
        if (s && orig_type == 5u) {
            *out_has_kf = 1u;
        }
        return 0;
    }

    return -1;
}

static int hevc_is_irap(uint8_t ntype)
{
    return (ntype >= 16u && ntype <= 21u) ? 1 : 0;
}

static int validate_h265_payload(const uint8_t *pay,
                                 size_t len,
                                 uint8_t *out_starts_ps,
                                 uint8_t *out_has_kf)
{
    *out_starts_ps = 0u;
    *out_has_kf = 0u;
    if (!pay || len < 2u) {
        return -1;
    }
    uint8_t b0 = pay[0];
    uint8_t b1 = pay[1];
    if ((b0 & 0x80u) != 0u) { /* forbidden_zero_bit must be 0 */
        return -1;
    }
    uint8_t tid = (uint8_t)(b1 & 0x07u);
    if (tid == 0u) { /* nuh_temporal_id_plus1 must be >= 1 */
        return -1;
    }
    uint8_t ntype = (uint8_t)((b0 >> 1) & 0x3Fu);

    if (ntype <= 47u) { /* Single NAL unit */
        if (ntype == 32u || ntype == 33u) {
            *out_starts_ps = 1u;
        } else if (hevc_is_irap(ntype)) {
            *out_has_kf = 1u;
        }
        return 0;
    }

    if (ntype == 48u) { /* AP (RFC 7798 §4.4.2, DONL absent) */
        size_t off = 2u;
        size_t units = 0u;
        while (off < len) {
            if (off + 2u > len) {
                return -1;
            }
            uint16_t nsize = rd_be16(pay + off);
            off += 2u;
            if (nsize < 2u || (size_t)nsize > len - off) {
                return -1;
            }
            uint8_t nb0 = pay[off];
            uint8_t nb1 = pay[off + 1u];
            if ((nb0 & 0x80u) != 0u || (nb1 & 0x07u) == 0u) {
                return -1;
            }
            uint8_t inner_type = (uint8_t)((nb0 >> 1) & 0x3Fu);
            if (inner_type > 47u) {
                return -1;
            }
            if (units == 0u && (inner_type == 32u || inner_type == 33u)) {
                *out_starts_ps = 1u;
            }
            if (hevc_is_irap(inner_type)) {
                *out_has_kf = 1u;
            }
            off += (size_t)nsize;
            units++;
        }
        return units > 0u ? 0 : -1;
    }

    if (ntype == 49u) { /* FU (RFC 7798 §4.4.3, DONL absent) */
        if (len < 4u) { /* 2B PayloadHdr + 1B FU hdr + >=1B fragment */
            return -1;
        }
        uint8_t fu_hdr = pay[2];
        int s = (fu_hdr & 0x80u) != 0u;
        int e = (fu_hdr & 0x40u) != 0u;
        uint8_t fu_type = (uint8_t)(fu_hdr & 0x3Fu);
        if ((s && e) || fu_type > 47u) {
            return -1;
        }
        if (s && (fu_type == 32u || fu_type == 33u)) {
            *out_starts_ps = 1u;
        }
        if (s && hevc_is_irap(fu_type)) {
            *out_has_kf = 1u;
        }
        return 0;
    }

    return -1;
}

/* ---- Bounded Annex B writer helpers ---- */
typedef struct frame_writer_s {
    uint8_t *buf;
    size_t cap;
    size_t len;
    uint32_t nal_count;
    int is_keyframe;
    int has_param_sets;
    int overflowed;
} frame_writer_t;

static int writer_append(frame_writer_t *w, const uint8_t *src, size_t n)
{
    if (n > w->cap - w->len) {
        w->overflowed = 1;
        return -1;
    }
    if (n > 0u) {
        memcpy(w->buf + w->len, src, n);
        w->len += n;
    }
    return 0;
}

static int writer_append_byte(frame_writer_t *w, uint8_t b)
{
    if (1u > w->cap - w->len) {
        w->overflowed = 1;
        return -1;
    }
    w->buf[w->len++] = b;
    return 0;
}

static int writer_append_start_code(frame_writer_t *w)
{
    return writer_append(w, k_annexb_sc, ANNEXB_SC_LEN);
}

/* ---- Cross-packet Annex B frame assembly ---- */
static int assemble_h264_run(tailrtc_vdep_t *vdep,
                             uint16_t start_seq,
                             uint16_t end_seq,
                             frame_writer_t *w)
{
    int in_fu = 0;
    uint8_t fu_nri = 0u;
    uint8_t fu_type = 0u;

    uint32_t count = (uint32_t)(uint16_t)(end_seq - start_seq) + 1u;
    for (uint32_t i = 0u; i < count; i++) {
        uint16_t s = (uint16_t)(start_seq + i);
        const vdep_slot_t *slot = &vdep->slots[s & vdep->ring_mask];
        const uint8_t *pay = slot->payload;
        size_t plen = (size_t)slot->payload_len;
        uint8_t b0 = pay[0];
        uint8_t ntype = (uint8_t)(b0 & 0x1Fu);

        if (ntype >= 1u && ntype <= 23u) {
            if (in_fu) {
                return -1; /* Previous FU-A never closed with E=1 */
            }
            if (writer_append_start_code(w) != 0 || writer_append(w, pay, plen) != 0) {
                return -2;
            }
            w->nal_count++;
            if (ntype == 5u) w->is_keyframe = 1;
            if (ntype == 7u || ntype == 8u) w->has_param_sets = 1;
        } else if (ntype == 24u) {
            if (in_fu) {
                return -1;
            }
            size_t off = 1u;
            while (off < plen) {
                uint16_t nsize = rd_be16(pay + off);
                off += 2u;
                const uint8_t *nal = pay + off;
                uint8_t inner_type = (uint8_t)(nal[0] & 0x1Fu);
                if (writer_append_start_code(w) != 0 || writer_append(w, nal, (size_t)nsize) != 0) {
                    return -2;
                }
                w->nal_count++;
                if (inner_type == 5u) w->is_keyframe = 1;
                if (inner_type == 7u || inner_type == 8u) w->has_param_sets = 1;
                off += (size_t)nsize;
            }
        } else if (ntype == 28u) {
            uint8_t nri = (uint8_t)(b0 & 0x60u);
            uint8_t fu_hdr = pay[1];
            int s_bit = (fu_hdr & 0x80u) != 0u;
            int e_bit = (fu_hdr & 0x40u) != 0u;
            uint8_t orig_type = (uint8_t)(fu_hdr & 0x1Fu);

            if (s_bit) {
                if (in_fu) {
                    return -1; /* Nested/unclosed FU-A */
                }
                in_fu = 1;
                fu_nri = nri;
                fu_type = orig_type;
                uint8_t recon_hdr = (uint8_t)(nri | orig_type);
                if (writer_append_start_code(w) != 0 ||
                    writer_append_byte(w, recon_hdr) != 0 ||
                    writer_append(w, pay + 2u, plen - 2u) != 0) {
                    return -2;
                }
                w->nal_count++;
                if (orig_type == 5u) w->is_keyframe = 1;
                if (orig_type == 7u || orig_type == 8u) w->has_param_sets = 1;
            } else {
                if (!in_fu || nri != fu_nri || orig_type != fu_type) {
                    return -1; /* Orphan or mismatched continuation fragment */
                }
                if (writer_append(w, pay + 2u, plen - 2u) != 0) {
                    return -2;
                }
                if (e_bit) {
                    in_fu = 0;
                }
            }
        } else {
            return -1;
        }
    }

    if (in_fu || w->nal_count == 0u) {
        return -1; /* Unclosed FU-A at frame boundary */
    }
    return 0;
}

static int assemble_h265_run(tailrtc_vdep_t *vdep,
                             uint16_t start_seq,
                             uint16_t end_seq,
                             frame_writer_t *w)
{
    int in_fu = 0;
    uint8_t fu_h0_mask = 0u; /* F | LayerId_hi (b0 & 0x81) */
    uint8_t fu_h1 = 0u;      /* LayerId_lo | TID */
    uint8_t fu_type = 0u;

    uint32_t count = (uint32_t)(uint16_t)(end_seq - start_seq) + 1u;
    for (uint32_t i = 0u; i < count; i++) {
        uint16_t s = (uint16_t)(start_seq + i);
        const vdep_slot_t *slot = &vdep->slots[s & vdep->ring_mask];
        const uint8_t *pay = slot->payload;
        size_t plen = (size_t)slot->payload_len;
        uint8_t b0 = pay[0];
        uint8_t b1 = pay[1];
        uint8_t ntype = (uint8_t)((b0 >> 1) & 0x3Fu);

        if (ntype <= 47u) {
            if (in_fu) {
                return -1; /* Previous FU never closed with E=1 */
            }
            if (writer_append_start_code(w) != 0 || writer_append(w, pay, plen) != 0) {
                return -2;
            }
            w->nal_count++;
            if (hevc_is_irap(ntype)) w->is_keyframe = 1;
            if (ntype == 32u || ntype == 33u || ntype == 34u) w->has_param_sets = 1;
        } else if (ntype == 48u) {
            if (in_fu) {
                return -1;
            }
            size_t off = 2u;
            while (off < plen) {
                uint16_t nsize = rd_be16(pay + off);
                off += 2u;
                const uint8_t *nal = pay + off;
                uint8_t inner_type = (uint8_t)((nal[0] >> 1) & 0x3Fu);
                if (writer_append_start_code(w) != 0 || writer_append(w, nal, (size_t)nsize) != 0) {
                    return -2;
                }
                w->nal_count++;
                if (hevc_is_irap(inner_type)) w->is_keyframe = 1;
                if (inner_type == 32u || inner_type == 33u || inner_type == 34u) w->has_param_sets = 1;
                off += (size_t)nsize;
            }
        } else if (ntype == 49u) {
            uint8_t h0_mask = (uint8_t)(b0 & 0x81u);
            uint8_t fu_hdr = pay[2];
            int s_bit = (fu_hdr & 0x80u) != 0u;
            int e_bit = (fu_hdr & 0x40u) != 0u;
            uint8_t orig_type = (uint8_t)(fu_hdr & 0x3Fu);

            if (s_bit) {
                if (in_fu) {
                    return -1;
                }
                in_fu = 1;
                fu_h0_mask = h0_mask;
                fu_h1 = b1;
                fu_type = orig_type;
                uint8_t recon_h0 = (uint8_t)(h0_mask | (orig_type << 1));
                uint8_t recon_h1 = b1;
                if (writer_append_start_code(w) != 0 ||
                    writer_append_byte(w, recon_h0) != 0 ||
                    writer_append_byte(w, recon_h1) != 0 ||
                    writer_append(w, pay + 3u, plen - 3u) != 0) {
                    return -2;
                }
                w->nal_count++;
                if (hevc_is_irap(orig_type)) w->is_keyframe = 1;
                if (orig_type == 32u || orig_type == 33u || orig_type == 34u) w->has_param_sets = 1;
            } else {
                if (!in_fu || h0_mask != fu_h0_mask || b1 != fu_h1 || orig_type != fu_type) {
                    return -1;
                }
                if (writer_append(w, pay + 3u, plen - 3u) != 0) {
                    return -2;
                }
                if (e_bit) {
                    in_fu = 0;
                }
            }
        } else {
            return -1;
        }
    }

    if (in_fu || w->nal_count == 0u) {
        return -1;
    }
    return 0;
}

/* ---- Ring buffer helpers ---- */
static const vdep_slot_t *slot_at_const(const tailrtc_vdep_t *vdep, uint16_t seq)
{
    const vdep_slot_t *s = &vdep->slots[seq & vdep->ring_mask];
    return (s->used && s->seq == seq) ? s : NULL;
}

static void release_seq_range(tailrtc_vdep_t *vdep, uint16_t start_seq, uint16_t end_seq_inclusive)
{
    uint32_t count = (uint32_t)(uint16_t)(end_seq_inclusive - start_seq) + 1u;
    for (uint32_t i = 0u; i < count; i++) {
        uint16_t seq = (uint16_t)(start_seq + i);
        vdep_slot_t *s = &vdep->slots[seq & vdep->ring_mask];
        if (s->used && s->seq == seq) {
            s->used = 0u;
            if (vdep->buffered_count > 0u) {
                vdep->buffered_count--;
            }
        }
    }
}

/* Drops [next_seq .. target_seq - 1], accounting for lost seqs and incomplete frames. */
static void drop_prefix_to(tailrtc_vdep_t *vdep, uint16_t target_seq, int is_eviction)
{
    uint32_t skip = (uint32_t)(uint16_t)(target_seq - vdep->next_seq);
    if (skip == 0u) {
        return;
    }

    if (skip > vdep->ring_cap) {
        uint64_t evicted_here = 0u;
        int has_ts = 0;
        uint32_t last_ts = 0u;
        for (size_t i = 0u; i < vdep->ring_cap; i++) {
            vdep_slot_t *s = &vdep->slots[i];
            if (s->used) {
                if (!has_ts || s->ts != last_ts) {
                    vdep->stats.frames_dropped++;
                    has_ts = 1;
                    last_ts = s->ts;
                }
                s->used = 0u;
                evicted_here++;
            }
        }
        vdep->buffered_count = 0u;
        if (is_eviction) {
            vdep->stats.packets_evicted += evicted_here;
        }
        if (skip > evicted_here) {
            vdep->stats.packets_lost += (uint64_t)skip - evicted_here;
        }
    } else {
        int has_ts = 0;
        uint32_t last_ts = 0u;
        for (uint32_t i = 0u; i < skip; i++) {
            uint16_t seq = (uint16_t)(vdep->next_seq + i);
            vdep_slot_t *s = &vdep->slots[seq & vdep->ring_mask];
            if (s->used && s->seq == seq) {
                if (!has_ts || s->ts != last_ts) {
                    vdep->stats.frames_dropped++;
                    has_ts = 1;
                    last_ts = s->ts;
                }
                s->used = 0u;
                if (vdep->buffered_count > 0u) {
                    vdep->buffered_count--;
                }
                if (is_eviction) {
                    vdep->stats.packets_evicted++;
                }
            } else {
                vdep->stats.packets_lost++;
            }
        }
    }

    vdep->next_seq = target_seq;
    vdep->has_advanced_seq = 1;
    vdep->discontinuous_next = 1;
}

typedef enum {
    SCAN_NONE = 0,
    SCAN_COMPLETE_AT_NEXT,   /* [next_seq .. out_end] is a complete frame */
    SCAN_BROKEN_AT_NEXT,     /* [next_seq .. out_end] ended without M=1 before new ts/ssrc */
    SCAN_DEFER_GAP,          /* caller may have an outstanding NACK */
    SCAN_RECOVER_PAST_GAP    /* later proven-complete frame starts at out_start */
} scan_result_t;

static scan_result_t scan_ring(const tailrtc_vdep_t *vdep,
                               uint16_t *out_start,
                               uint16_t *out_end,
                               uint16_t *missing_seq)
{
    if (!vdep->has_next_seq || vdep->buffered_count == 0u) {
        return SCAN_NONE;
    }

    /* 1. Try walking contiguously from next_seq. */
    uint16_t first_gap = vdep->next_seq;
    const vdep_slot_t *first = slot_at_const(vdep, vdep->next_seq);
    if (first) {
        uint32_t frame_ts = first->ts;
        uint32_t frame_ssrc = first->ssrc;
        uint16_t cur = vdep->next_seq;
        for (size_t step = 0u; step < vdep->max_packets; step++) {
            const vdep_slot_t *s = slot_at_const(vdep, cur);
            if (!s) {
                first_gap = cur;
                break;
            }
            if (s->ts != frame_ts || s->ssrc != frame_ssrc) {
                /* Previous contiguous run ended without M=1. */
                *out_start = vdep->next_seq;
                *out_end = (uint16_t)(cur - 1u);
                return SCAN_BROKEN_AT_NEXT;
            }
            if (s->marker) {
                *out_start = vdep->next_seq;
                *out_end = cur;
                return SCAN_COMPLETE_AT_NEXT;
            }
            cur = (uint16_t)(cur + 1u);
            first_gap = cur;
        }
    }

    /* 2. Scan past first_gap for a later proven-complete frame. */
    if (!vdep->has_high_seq) {
        return SCAN_NONE;
    }
    uint16_t scan_begin = (uint16_t)(first_gap + 1u);
    int32_t span = seq_diff(vdep->high_seq, scan_begin);
    if (span < 0 || span >= (int32_t)vdep->max_packets) {
        return SCAN_NONE;
    }

    uint32_t limit = (uint32_t)span + 1u;
    uint32_t offset = 0u;
    int deferred = 0;
    while (offset < limit) {
        uint16_t run_start = (uint16_t)(scan_begin + offset);
        const vdep_slot_t *rs = slot_at_const(vdep, run_start);
        if (!rs) {
            offset++;
            continue;
        }

        uint32_t run_ts = rs->ts;
        uint32_t run_ssrc = rs->ssrc;
        int has_marker = 0;
        int has_kf = 0;
        uint32_t run_len = 0u;
        uint16_t run_end = run_start;

        while (offset + run_len < limit) {
            uint16_t cur = (uint16_t)(run_start + run_len);
            const vdep_slot_t *cs = slot_at_const(vdep, cur);
            if (!cs || cs->ts != run_ts || cs->ssrc != run_ssrc) {
                break;
            }
            if (cs->has_keyframe_nal) {
                has_kf = 1;
            }
            run_end = cur;
            run_len++;
            if (cs->marker) {
                has_marker = 1;
                break;
            }
        }

        if (has_marker) {
            /* Proven start if predecessor exists with different ts/ssrc, OR self-contained param-set + keyframe. */
            const vdep_slot_t *prev = slot_at_const(vdep, (uint16_t)(run_start - 1u));
            int prev_boundary = (prev != NULL && (prev->ts != run_ts || prev->ssrc != run_ssrc));
            int kf_boundary = (rs->starts_param_set && has_kf);
            if (prev_boundary || kf_boundary) {
                if (missing_seq && !kf_boundary && vdep->buffered_count * 4u < vdep->max_packets * 3u) {
                    /* Keep looking: an independent keyframe may already be
                     * complete behind one or more dependent pictures. */
                    deferred = 1;
                } else {
                    *out_start = run_start;
                    *out_end = run_end;
                    return SCAN_RECOVER_PAST_GAP;
                }
            }
        }

        offset += run_len > 0u ? run_len : 1u;
    }

    if (deferred) {
        *missing_seq = first_gap;
        return SCAN_DEFER_GAP;
    }
    return SCAN_NONE;
}

/* ---- Public API ---- */
tailrtc_vdep_t *tailrtc_vdep_create(const tailrtc_vdep_config_t *config)
{
    if (!config) {
        return NULL;
    }
    if (config->codec != TAILRTC_CODEC_H264 && config->codec != TAILRTC_CODEC_H265) {
        return NULL;
    }
    if (config->expected_pt > 127u) {
        return NULL;
    }

    size_t max_frame_bytes = config->max_frame_bytes
        ? config->max_frame_bytes
        : TAILRTC_VDEP_DEFAULT_MAX_FRAME_BYTES;
    if (max_frame_bytes < TAILRTC_VDEP_MIN_FRAME_BYTES ||
        max_frame_bytes > TAILRTC_VDEP_HARD_MAX_FRAME_BYTES) {
        return NULL;
    }

    size_t max_packets = config->max_packets
        ? config->max_packets
        : TAILRTC_VDEP_DEFAULT_MAX_PACKETS;
    if (max_packets < TAILRTC_VDEP_MIN_PACKETS ||
        max_packets > TAILRTC_VDEP_HARD_MAX_PACKETS) {
        return NULL;
    }

    size_t ring_cap = next_pow2(max_packets);
    if (ring_cap < TAILRTC_VDEP_MIN_PACKETS || ring_cap > TAILRTC_VDEP_HARD_MAX_PACKETS) {
        return NULL;
    }

    tailrtc_vdep_t *vdep = (tailrtc_vdep_t *)calloc(1u, sizeof(*vdep));
    if (!vdep) {
        return NULL;
    }

    vdep->config = *config;
    vdep->max_frame_bytes = max_frame_bytes;
    vdep->max_packets = max_packets;
    vdep->ring_cap = ring_cap;
    vdep->ring_mask = ring_cap - 1u;

    size_t slots_bytes = ring_cap * sizeof(vdep_slot_t);
    size_t arena_bytes = ring_cap * TAILRTC_VDEP_MAX_RTP_PACKET_BYTES;

    vdep->slots = (vdep_slot_t *)calloc(ring_cap, sizeof(vdep_slot_t));
    vdep->pkt_arena = (uint8_t *)malloc(arena_bytes);
    vdep->frame_buf = (uint8_t *)malloc(max_frame_bytes);
    if (!vdep->slots || !vdep->pkt_arena || !vdep->frame_buf) {
        tailrtc_vdep_destroy(vdep);
        return NULL;
    }

    for (size_t i = 0u; i < ring_cap; i++) {
        vdep->slots[i].payload = vdep->pkt_arena + i * TAILRTC_VDEP_MAX_RTP_PACKET_BYTES;
    }

    vdep->memory_bytes = sizeof(*vdep) + slots_bytes + arena_bytes + max_frame_bytes;
    vdep->stats.max_frame_bytes = max_frame_bytes;
    vdep->stats.max_packets = max_packets;
    vdep->stats.memory_bytes = vdep->memory_bytes;
    return vdep;
}

void tailrtc_vdep_destroy(tailrtc_vdep_t *vdep)
{
    if (!vdep) {
        return;
    }
    free(vdep->frame_buf);
    free(vdep->pkt_arena);
    free(vdep->slots);
    free(vdep);
}

void tailrtc_vdep_reset(tailrtc_vdep_t *vdep)
{
    if (!vdep) {
        return;
    }
    for (size_t i = 0u; i < vdep->ring_cap; i++) {
        vdep->slots[i].used = 0u;
    }
    vdep->has_next_seq = 0;
    vdep->next_seq = 0u;
    vdep->has_high_seq = 0;
    vdep->high_seq = 0u;
    vdep->has_advanced_seq = 0;
    vdep->discontinuous_next = 0;
    vdep->buffered_count = 0u;
    vdep->stats.buffered_packets = 0u;
}

int tailrtc_vdep_push_rtp(tailrtc_vdep_t *vdep, const uint8_t *pkt, size_t len)
{
    if (!vdep || !pkt || len == 0u) {
        return TAILRTC_VDEP_ERR_INVALID_ARG;
    }

    vdep->stats.packets_received++;

    if (len > TAILRTC_VDEP_MAX_RTP_PACKET_BYTES) {
        vdep->stats.packets_malformed++;
        return TAILRTC_VDEP_ERR_TOO_LARGE;
    }

    parsed_rtp_t rtp;
    if (parse_rtp_packet(pkt, len, &rtp) != 0) {
        vdep->stats.packets_malformed++;
        return TAILRTC_VDEP_ERR_MALFORMED;
    }

    if ((vdep->config.expected_pt != 0u && rtp.pt != vdep->config.expected_pt) ||
        (vdep->config.expected_ssrc != 0u && rtp.ssrc != vdep->config.expected_ssrc)) {
        vdep->stats.packets_filtered++;
        return TAILRTC_VDEP_FILTERED;
    }

    uint8_t starts_ps = 0u;
    uint8_t has_kf = 0u;
    int valid_rc = (vdep->config.codec == TAILRTC_CODEC_H265)
        ? validate_h265_payload(rtp.payload, rtp.payload_len, &starts_ps, &has_kf)
        : validate_h264_payload(rtp.payload, rtp.payload_len, &starts_ps, &has_kf);
    if (valid_rc != 0) {
        vdep->stats.packets_malformed++;
        return TAILRTC_VDEP_ERR_MALFORMED;
    }

    if (!vdep->has_next_seq) {
        vdep->has_next_seq = 1;
        vdep->next_seq = rtp.seq;
        vdep->has_high_seq = 1;
        vdep->high_seq = rtp.seq;
    } else {
        int32_t diff = seq_diff(rtp.seq, vdep->next_seq);
        if (diff < 0) {
            /* Before first frame emit/advance, allow small backward reorder on cold start. */
            if (!vdep->has_advanced_seq &&
                vdep->has_high_seq &&
                seq_diff(vdep->high_seq, rtp.seq) >= 0 &&
                seq_diff(vdep->high_seq, rtp.seq) < (int32_t)vdep->max_packets) {
                vdep->next_seq = rtp.seq;
            } else {
                vdep->stats.packets_stale++;
                return TAILRTC_VDEP_STALE;
            }
        } else if (diff >= (int32_t)vdep->max_packets) {
            if (diff >= 16384) {
                /* Huge forward jump (e.g., stream restart): drop everything and resync. */
                if (vdep->buffered_count > 0u) {
                    int has_ts = 0;
                    uint32_t last_ts = 0u;
                    for (size_t i = 0u; i < vdep->ring_cap; i++) {
                        if (vdep->slots[i].used) {
                            if (!has_ts || vdep->slots[i].ts != last_ts) {
                                vdep->stats.frames_dropped++;
                                has_ts = 1;
                                last_ts = vdep->slots[i].ts;
                            }
                            vdep->slots[i].used = 0u;
                            vdep->stats.packets_evicted++;
                        }
                    }
                    vdep->buffered_count = 0u;
                }
                vdep->next_seq = rtp.seq;
                vdep->high_seq = rtp.seq;
                vdep->has_advanced_seq = 1;
                vdep->discontinuous_next = 1;
            } else {
                uint16_t new_next = (uint16_t)(rtp.seq - (uint16_t)(vdep->max_packets - 1u));
                drop_prefix_to(vdep, new_next, 1);
            }
        }
    }

    vdep_slot_t *slot = &vdep->slots[rtp.seq & vdep->ring_mask];
    if (slot->used && slot->seq == rtp.seq) {
        vdep->stats.packets_duplicate++;
        return TAILRTC_VDEP_DUPLICATE;
    }

    /* Defensive check: slot should never be occupied by another in-window seq. */
    if (slot->used) {
        vdep->stats.packets_evicted++;
        if (vdep->buffered_count > 0u) {
            vdep->buffered_count--;
        }
    }

    slot->used = 1u;
    slot->marker = rtp.marker;
    slot->starts_param_set = starts_ps;
    slot->has_keyframe_nal = has_kf;
    slot->seq = rtp.seq;
    slot->payload_len = (uint16_t)rtp.payload_len;
    slot->ts = rtp.ts;
    slot->ssrc = rtp.ssrc;
    memcpy(slot->payload, rtp.payload, rtp.payload_len);

    vdep->buffered_count++;
    vdep->stats.packets_accepted++;
    vdep->stats.buffered_packets = vdep->buffered_count;

    if (!vdep->has_high_seq || seq_diff(rtp.seq, vdep->high_seq) > 0) {
        vdep->has_high_seq = 1;
        vdep->high_seq = rtp.seq;
    }

    uint16_t dummy_s = 0u, dummy_e = 0u;
    scan_result_t sr = scan_ring(vdep, &dummy_s, &dummy_e, NULL);
    return (sr != SCAN_NONE) ? TAILRTC_VDEP_FRAME_READY : TAILRTC_VDEP_OK;
}

int tailrtc_vdep_pop_frame(tailrtc_vdep_t *vdep, tailrtc_vdep_frame_t *out_frame)
{
    return tailrtc_vdep_pop_frame_guarded(vdep, out_frame, NULL);
}

int tailrtc_vdep_pop_frame_guarded(tailrtc_vdep_t *vdep, tailrtc_vdep_frame_t *out_frame,
                                   uint16_t *missing_seq)
{
    if (!vdep || !out_frame) {
        return TAILRTC_VDEP_ERR_INVALID_ARG;
    }
    memset(out_frame, 0, sizeof(*out_frame));

    for (;;) {
        uint16_t start_seq = 0u;
        uint16_t end_seq = 0u;
        scan_result_t sr = scan_ring(vdep, &start_seq, &end_seq, missing_seq);
        if (sr == SCAN_DEFER_GAP) return TAILRTC_VDEP_GAP;

        if (sr == SCAN_NONE) {
            vdep->stats.buffered_packets = vdep->buffered_count;
            return 0;
        }

        if (sr == SCAN_BROKEN_AT_NEXT) {
            release_seq_range(vdep, start_seq, end_seq);
            vdep->next_seq = (uint16_t)(end_seq + 1u);
            vdep->has_advanced_seq = 1;
            vdep->discontinuous_next = 1;
            vdep->stats.frames_dropped++;
            vdep->stats.buffered_packets = vdep->buffered_count;
            continue;
        }

        if (sr == SCAN_RECOVER_PAST_GAP) {
            drop_prefix_to(vdep, start_seq, 0);
            vdep->stats.buffered_packets = vdep->buffered_count;
            continue;
        }

        /* SCAN_COMPLETE_AT_NEXT: assemble [start_seq .. end_seq] into Annex B frame_buf. */
        const vdep_slot_t *first = slot_at_const(vdep, start_seq);
        uint32_t frame_ts = first->ts;
        uint32_t frame_ssrc = first->ssrc;

        frame_writer_t writer;
        memset(&writer, 0, sizeof(writer));
        writer.buf = vdep->frame_buf;
        writer.cap = vdep->max_frame_bytes;

        int arc = (vdep->config.codec == TAILRTC_CODEC_H265)
            ? assemble_h265_run(vdep, start_seq, end_seq, &writer)
            : assemble_h264_run(vdep, start_seq, end_seq, &writer);

        release_seq_range(vdep, start_seq, end_seq);
        vdep->next_seq = (uint16_t)(end_seq + 1u);
        vdep->has_advanced_seq = 1;
        vdep->stats.buffered_packets = vdep->buffered_count;

        if (arc != 0) {
            vdep->stats.frames_dropped++;
            if (writer.overflowed) {
                vdep->stats.frame_overflows++;
            } else {
                vdep->stats.packets_malformed++;
            }
            vdep->discontinuous_next = 1;
            continue;
        }

        out_frame->data = vdep->frame_buf;
        out_frame->len = writer.len;
        out_frame->codec = vdep->config.codec;
        out_frame->rtp_timestamp = frame_ts;
        out_frame->ssrc = frame_ssrc;
        out_frame->first_seq = start_seq;
        out_frame->last_seq = end_seq;
        out_frame->nal_count = writer.nal_count;
        out_frame->is_keyframe = writer.is_keyframe;
        out_frame->has_param_sets = writer.has_param_sets;
        out_frame->discontinuous = vdep->discontinuous_next;

        vdep->discontinuous_next = 0;
        vdep->stats.frames_assembled++;
        if (writer.is_keyframe) {
            vdep->stats.keyframes_assembled++;
        }
        return 1;
    }
}

void tailrtc_vdep_get_stats(const tailrtc_vdep_t *vdep, tailrtc_vdep_stats_t *out_stats)
{
    if (!out_stats) {
        return;
    }
    memset(out_stats, 0, sizeof(*out_stats));
    if (!vdep) {
        return;
    }
    *out_stats = vdep->stats;
    out_stats->buffered_packets = vdep->buffered_count;
}
