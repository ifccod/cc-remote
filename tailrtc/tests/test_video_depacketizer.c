#include "tailrtc_internal.h"
#include "test_common.h"
#include "video_depacketizer.h"

#include <string.h>

static void wr_be16(uint8_t *p, uint16_t v)
{
    p[0] = (uint8_t)((v >> 8) & 0xFFu);
    p[1] = (uint8_t)(v & 0xFFu);
}

static void wr_be32(uint8_t *p, uint32_t v)
{
    p[0] = (uint8_t)((v >> 24) & 0xFFu);
    p[1] = (uint8_t)((v >> 16) & 0xFFu);
    p[2] = (uint8_t)((v >> 8) & 0xFFu);
    p[3] = (uint8_t)(v & 0xFFu);
}

/* ---- Capture harness for real tailrtc_h264/h265_packetize_frame() round-trips ---- */
#define MAX_CAP_PKTS 128u

typedef struct pkt_capture_s {
    uint8_t pkts[MAX_CAP_PKTS][1500];
    size_t lens[MAX_CAP_PKTS];
    size_t count;
} pkt_capture_t;

static uint8_t *cap_acquire(void *vctx, size_t *out_cap)
{
    pkt_capture_t *c = (pkt_capture_t *)vctx;
    CHECK(c->count < MAX_CAP_PKTS);
    *out_cap = sizeof(c->pkts[0]);
    return c->pkts[c->count];
}

static int cap_commit(void *vctx, size_t len)
{
    pkt_capture_t *c = (pkt_capture_t *)vctx;
    CHECK(c->count < MAX_CAP_PKTS);
    CHECK(len <= sizeof(c->pkts[0]));
    c->lens[c->count] = len;
    c->count++;
    return 0;
}

static size_t append_annexb_nal(uint8_t *dst, size_t cap, size_t off, const uint8_t *nal, size_t nlen)
{
    CHECK(off + 4u + nlen <= cap);
    dst[off + 0u] = 0x00u;
    dst[off + 1u] = 0x00u;
    dst[off + 2u] = 0x00u;
    dst[off + 3u] = 0x01u;
    memcpy(dst + off + 4u, nal, nlen);
    return off + 4u + nlen;
}

static size_t build_raw_rtp(uint8_t *out,
                            size_t cap,
                            uint8_t b0,
                            int marker,
                            uint8_t pt,
                            uint16_t seq,
                            uint32_t ts,
                            uint32_t ssrc,
                            const uint8_t *payload,
                            size_t payload_len)
{
    CHECK(12u + payload_len <= cap);
    out[0] = b0;
    out[1] = (uint8_t)((marker ? 0x80u : 0x00u) | (pt & 0x7Fu));
    wr_be16(out + 2u, seq);
    wr_be32(out + 4u, ts);
    wr_be32(out + 8u, ssrc);
    if (payload_len > 0u) {
        memcpy(out + 12u, payload, payload_len);
    }
    return 12u + payload_len;
}

/* ---- 1. Real H.264 sender round-trip (STAP-A + FU-A + Annex B multi-NAL + fallback) ---- */
static void test_h264_sender_roundtrip(void)
{
    tailrtc_rtp_sender_t sender;
    tailrtc_rtp_sender_init(&sender, 0x11223344u, 104u, 1180u);
    tailrtc_rtp_sender_set_playout_delay(&sender, 5u);
    tailrtc_rtp_sender_set_twcc(&sender, 3u);

    tailrtc_vdep_config_t cfg;
    memset(&cfg, 0, sizeof(cfg));
    cfg.codec = TAILRTC_CODEC_H264;
    cfg.expected_pt = 104u;
    cfg.expected_ssrc = 0x11223344u;
    tailrtc_vdep_t *vdep = tailrtc_vdep_create(&cfg);
    CHECK(vdep != NULL);

    pkt_capture_t *cap = (pkt_capture_t *)calloc(1u, sizeof(*cap));
    CHECK(cap != NULL);

    /* 1a. Keyframe: SPS + PPS (STAP-A) + 3200-byte IDR (3 FU-A packets) */
    uint8_t sps[16];
    uint8_t pps[8];
    memset(sps, 0x42, sizeof(sps));
    sps[0] = 0x67u; /* NRI=3, SPS=7 */
    memset(pps, 0x24, sizeof(pps));
    pps[0] = 0x68u; /* NRI=3, PPS=8 */

    uint8_t avcc_idr[4u + 3200u];
    wr_be32(avcc_idr, 3200u);
    avcc_idr[4] = 0x65u; /* IDR slice */
    for (size_t i = 1u; i < 3200u; i++) {
        avcc_idr[4u + i] = (uint8_t)((i * 37u) & 0xFFu);
    }

    int pkts = tailrtc_h264_packetize_frame(
        &sender, avcc_idr, sizeof(avcc_idr), 1, 90000u, 1,
        sps, sizeof(sps), pps, sizeof(pps),
        cap_acquire, cap_commit, cap);
    CHECK(pkts == 4 && cap->count == 4u);

    for (size_t i = 0u; i < cap->count; i++) {
        int rc = tailrtc_vdep_push_rtp(vdep, cap->pkts[i], cap->lens[i]);
        CHECK(rc == (i + 1u == cap->count ? TAILRTC_VDEP_FRAME_READY : TAILRTC_VDEP_OK));
    }

    tailrtc_vdep_frame_t frame;
    CHECK(tailrtc_vdep_pop_frame(vdep, &frame) == 1);
    CHECK(frame.codec == TAILRTC_CODEC_H264);
    CHECK(frame.rtp_timestamp == 90000u);
    CHECK(frame.ssrc == 0x11223344u);
    CHECK(frame.first_seq == 1u && frame.last_seq == 4u);
    CHECK(frame.nal_count == 3u);
    CHECK(frame.is_keyframe == 1);
    CHECK(frame.has_param_sets == 1);
    CHECK(frame.discontinuous == 0);

    uint8_t expected[4096];
    size_t elen = 0u;
    elen = append_annexb_nal(expected, sizeof(expected), elen, sps, sizeof(sps));
    elen = append_annexb_nal(expected, sizeof(expected), elen, pps, sizeof(pps));
    elen = append_annexb_nal(expected, sizeof(expected), elen, avcc_idr + 4u, 3200u);
    CHECK(frame.len == elen);
    CHECK(memcmp(frame.data, expected, elen) == 0);
    CHECK(tailrtc_vdep_pop_frame(vdep, &frame) == 0);

    /* 1b. Multi-NAL P-frame from Annex B (3-byte + 4-byte start codes, single NAL + FU-A) */
    uint8_t nal_aud[2] = {0x09u, 0x30u};
    uint8_t nal_sei[12];
    nal_sei[0] = 0x06u;
    memset(nal_sei + 1u, 0x5Au, sizeof(nal_sei) - 1u);
    uint8_t nal_p[1500];
    nal_p[0] = 0x41u;
    for (size_t i = 1u; i < sizeof(nal_p); i++) {
        nal_p[i] = (uint8_t)((i ^ 0xA5u) & 0xFFu);
    }
    uint8_t annexb_in[2048];
    size_t in_len = 0u;
    /* 3-byte start code for AUD */
    annexb_in[in_len++] = 0x00u; annexb_in[in_len++] = 0x00u; annexb_in[in_len++] = 0x01u;
    memcpy(annexb_in + in_len, nal_aud, sizeof(nal_aud)); in_len += sizeof(nal_aud);
    in_len = append_annexb_nal(annexb_in, sizeof(annexb_in), in_len, nal_sei, sizeof(nal_sei));
    in_len = append_annexb_nal(annexb_in, sizeof(annexb_in), in_len, nal_p, sizeof(nal_p));

    cap->count = 0u;
    pkts = tailrtc_h264_packetize_frame(
        &sender, annexb_in, in_len, 0, 93000u, 0,
        NULL, 0u, NULL, 0u, cap_acquire, cap_commit, cap);
    CHECK(pkts == 4 && cap->count == 4u); /* AUD + SEI + 2 FU-A */

    for (size_t i = 0u; i < cap->count; i++) {
        CHECK(tailrtc_vdep_push_rtp(vdep, cap->pkts[i], cap->lens[i]) >= 0);
    }
    CHECK(tailrtc_vdep_pop_frame(vdep, &frame) == 1);
    CHECK(frame.rtp_timestamp == 93000u);
    CHECK(frame.nal_count == 3u);
    CHECK(frame.is_keyframe == 0);
    CHECK(frame.has_param_sets == 0);
    CHECK(frame.discontinuous == 0);

    elen = 0u;
    elen = append_annexb_nal(expected, sizeof(expected), elen, nal_aud, sizeof(nal_aud));
    elen = append_annexb_nal(expected, sizeof(expected), elen, nal_sei, sizeof(nal_sei));
    elen = append_annexb_nal(expected, sizeof(expected), elen, nal_p, sizeof(nal_p));
    CHECK(frame.len == elen);
    CHECK(memcmp(frame.data, expected, elen) == 0);

    /* 1c. Oversized SPS+PPS fallback (> max_payload -> separate single NALs + IDR) */
    uint8_t big_sps[700], big_pps[700];
    memset(big_sps, 0x11, sizeof(big_sps)); big_sps[0] = 0x67u;
    memset(big_pps, 0x22, sizeof(big_pps)); big_pps[0] = 0x68u;
    uint8_t small_idr[4u + 32u];
    wr_be32(small_idr, 32u);
    small_idr[4] = 0x65u;
    memset(small_idr + 5u, 0xCC, 31u);

    cap->count = 0u;
    pkts = tailrtc_h264_packetize_frame(
        &sender, small_idr, sizeof(small_idr), 1, 96000u, 1,
        big_sps, sizeof(big_sps), big_pps, sizeof(big_pps),
        cap_acquire, cap_commit, cap);
    CHECK(pkts == 3 && cap->count == 3u);

    for (size_t i = 0u; i < cap->count; i++) {
        CHECK(tailrtc_vdep_push_rtp(vdep, cap->pkts[i], cap->lens[i]) >= 0);
    }
    CHECK(tailrtc_vdep_pop_frame(vdep, &frame) == 1);
    CHECK(frame.rtp_timestamp == 96000u && frame.is_keyframe == 1 && frame.has_param_sets == 1);
    CHECK(frame.nal_count == 3u);
    elen = 0u;
    elen = append_annexb_nal(expected, sizeof(expected), elen, big_sps, sizeof(big_sps));
    elen = append_annexb_nal(expected, sizeof(expected), elen, big_pps, sizeof(big_pps));
    elen = append_annexb_nal(expected, sizeof(expected), elen, small_idr + 4u, 32u);
    CHECK(frame.len == elen && memcmp(frame.data, expected, elen) == 0);

    free(cap);
    tailrtc_vdep_destroy(vdep);
}

/* ---- 2. Real H.265 sender round-trip (AP + FU + LayerId/TID + fallback) ---- */
static void test_h265_sender_roundtrip(void)
{
    tailrtc_rtp_sender_t sender;
    tailrtc_rtp_sender_init(&sender, 0xCAFEBABEu, 108u, 1180u);
    tailrtc_rtp_sender_set_playout_delay(&sender, 5u);
    tailrtc_rtp_sender_set_twcc(&sender, 3u);

    tailrtc_vdep_config_t cfg;
    memset(&cfg, 0, sizeof(cfg));
    cfg.codec = TAILRTC_CODEC_H265;
    cfg.expected_pt = 108u;
    cfg.expected_ssrc = 0xCAFEBABEu;
    tailrtc_vdep_t *vdep = tailrtc_vdep_create(&cfg);
    CHECK(vdep != NULL);

    pkt_capture_t *cap = (pkt_capture_t *)calloc(1u, sizeof(*cap));
    CHECK(cap != NULL);

    uint8_t vps[12] = {0x40, 0x01, 0x0C, 0x01, 0xFF, 0xFF, 0x01, 0x60, 0x00, 0x00, 0x03, 0x00};
    uint8_t sps[10] = {0x42, 0x01, 0x01, 0x01, 0x60, 0x00, 0x00, 0x03, 0x00, 0x90};
    uint8_t pps[8]  = {0x44, 0x01, 0xC1, 0x72, 0xB4, 0x62, 0x40, 0x00};

    /* 2a. Keyframe with AP (VPS+SPS+PPS) + 2700-byte IDR_W_RADL with non-zero LayerId=21 and TID=3 */
    uint8_t hvcc_idr[4u + 2700u];
    wr_be32(hvcc_idr, 2700u);
    /* F=0, type=19 (IDR_W_RADL), layer_id=21 (0b010101 -> hi=0, lo=21), tid=3 */
    /* Also test layer_id_hi=1 -> layer_id=53 (0b110101 -> b0_bit0=1, b1_top5=21) */
    hvcc_idr[4] = (uint8_t)((19u << 1) | 0x01u);
    hvcc_idr[5] = (uint8_t)((21u << 3) | 3u);
    for (size_t i = 2u; i < 2700u; i++) {
        hvcc_idr[4u + i] = (uint8_t)((i * 13u + 7u) & 0xFFu);
    }

    int pkts = tailrtc_h265_packetize_frame(
        &sender, hvcc_idr, sizeof(hvcc_idr), 1, 180000u, 1,
        vps, sizeof(vps), sps, sizeof(sps), pps, sizeof(pps),
        cap_acquire, cap_commit, cap);
    CHECK(pkts == 4 && cap->count == 4u); /* 1 AP + 3 FU */

    for (size_t i = 0u; i < cap->count; i++) {
        CHECK(tailrtc_vdep_push_rtp(vdep, cap->pkts[i], cap->lens[i]) >= 0);
    }

    tailrtc_vdep_frame_t frame;
    CHECK(tailrtc_vdep_pop_frame(vdep, &frame) == 1);
    CHECK(frame.codec == TAILRTC_CODEC_H265);
    CHECK(frame.rtp_timestamp == 180000u);
    CHECK(frame.nal_count == 4u);
    CHECK(frame.is_keyframe == 1);
    CHECK(frame.has_param_sets == 1);

    uint8_t expected[4096];
    size_t elen = 0u;
    elen = append_annexb_nal(expected, sizeof(expected), elen, vps, sizeof(vps));
    elen = append_annexb_nal(expected, sizeof(expected), elen, sps, sizeof(sps));
    elen = append_annexb_nal(expected, sizeof(expected), elen, pps, sizeof(pps));
    elen = append_annexb_nal(expected, sizeof(expected), elen, hvcc_idr + 4u, 2700u);
    CHECK(frame.len == elen && memcmp(frame.data, expected, elen) == 0);

    /* 2b. Oversized VPS+SPS+PPS fallback -> 3 single NALs + CRA_NUT(21) */
    uint8_t big_vps[500], big_sps[500], big_pps[500];
    memset(big_vps, 0x55, sizeof(big_vps)); big_vps[0] = 0x40u; big_vps[1] = 0x01u;
    memset(big_sps, 0x66, sizeof(big_sps)); big_sps[0] = 0x42u; big_sps[1] = 0x01u;
    memset(big_pps, 0x77, sizeof(big_pps)); big_pps[0] = 0x44u; big_pps[1] = 0x01u;
    uint8_t cra_nal[4u + 24u];
    wr_be32(cra_nal, 24u);
    cra_nal[4] = (uint8_t)(21u << 1); /* CRA_NUT */
    cra_nal[5] = 0x01u;
    memset(cra_nal + 6u, 0x88, 22u);

    cap->count = 0u;
    pkts = tailrtc_h265_packetize_frame(
        &sender, cra_nal, sizeof(cra_nal), 1, 183000u, 1,
        big_vps, sizeof(big_vps), big_sps, sizeof(big_sps), big_pps, sizeof(big_pps),
        cap_acquire, cap_commit, cap);
    CHECK(pkts == 4 && cap->count == 4u);

    for (size_t i = 0u; i < cap->count; i++) {
        CHECK(tailrtc_vdep_push_rtp(vdep, cap->pkts[i], cap->lens[i]) >= 0);
    }
    CHECK(tailrtc_vdep_pop_frame(vdep, &frame) == 1);
    CHECK(frame.is_keyframe == 1 && frame.has_param_sets == 1 && frame.nal_count == 4u);
    elen = 0u;
    elen = append_annexb_nal(expected, sizeof(expected), elen, big_vps, sizeof(big_vps));
    elen = append_annexb_nal(expected, sizeof(expected), elen, big_sps, sizeof(big_sps));
    elen = append_annexb_nal(expected, sizeof(expected), elen, big_pps, sizeof(big_pps));
    elen = append_annexb_nal(expected, sizeof(expected), elen, cra_nal + 4u, 24u);
    CHECK(frame.len == elen && memcmp(frame.data, expected, elen) == 0);

    /* 2c. Non-IRAP TRAIL_R (type=1) single NAL */
    uint8_t trail[4u + 40u];
    wr_be32(trail, 40u);
    trail[4] = (uint8_t)(1u << 1);
    trail[5] = 0x01u;
    memset(trail + 6u, 0x33, 38u);
    cap->count = 0u;
    pkts = tailrtc_h265_packetize_frame(
        &sender, trail, sizeof(trail), 1, 186000u, 0,
        NULL, 0u, NULL, 0u, NULL, 0u, cap_acquire, cap_commit, cap);
    CHECK(pkts == 1 && cap->count == 1u);
    CHECK(tailrtc_vdep_push_rtp(vdep, cap->pkts[0], cap->lens[0]) == TAILRTC_VDEP_FRAME_READY);
    CHECK(tailrtc_vdep_pop_frame(vdep, &frame) == 1);
    CHECK(frame.is_keyframe == 0 && frame.has_param_sets == 0 && frame.nal_count == 1u);
    CHECK(frame.len == 44u && memcmp(frame.data + 4u, trail + 4u, 40u) == 0);

    free(cap);
    tailrtc_vdep_destroy(vdep);
}

/* ---- 3. Sequence wraparound (65534..2), timestamp wraparound, reordering, dup/stale ---- */
static void test_wraparound_reordering_and_dedup(void)
{
    tailrtc_rtp_sender_t sender;
    tailrtc_rtp_sender_init(&sender, 0x22334455u, 104u, 1180u);
    sender.seq = 65533u; /* Straddle 65535 -> 0 wraparound */

    tailrtc_vdep_config_t cfg;
    memset(&cfg, 0, sizeof(cfg));
    cfg.codec = TAILRTC_CODEC_H264;
    cfg.expected_pt = 104u;
    cfg.expected_ssrc = 0x22334455u;
    cfg.max_packets = 10u; /* Non-power-of-2 window to verify ring wraparound safety */
    tailrtc_vdep_t *vdep = tailrtc_vdep_create(&cfg);
    CHECK(vdep != NULL);

    pkt_capture_t *cap = (pkt_capture_t *)calloc(1u, sizeof(*cap));
    CHECK(cap != NULL);

    uint8_t sps[8] = {0x67, 0x64, 0x00, 0x32, 0xAC, 0xD9, 0x40, 0x50};
    uint8_t pps[4] = {0x68, 0xEB, 0xEC, 0xB2};
    uint8_t idr[4u + 3000u];
    wr_be32(idr, 3000u);
    idr[4] = 0x65u;
    for (size_t i = 1u; i < 3000u; i++) idr[4u + i] = (uint8_t)(i & 0xFFu);

    /* Frame 0: seq 65533; establishes next_seq = 65534 */
    uint8_t p0[4u + 20u];
    wr_be32(p0, 20u);
    p0[4] = 0x41u;
    memset(p0 + 5u, 0x11, 19u);
    CHECK(tailrtc_h264_packetize_frame(
        &sender, p0, sizeof(p0), 1, 0xFFFFE890u, 0,
        NULL, 0u, NULL, 0u, cap_acquire, cap_commit, cap) == 1);

    /* Frame 1: seqs 65534, 65535, 0, 1; ts = 0xFFFFF448 (near 32-bit wraparound) */
    int n1 = tailrtc_h264_packetize_frame(
        &sender, idr, sizeof(idr), 1, 0xFFFFF448u, 1,
        sps, sizeof(sps), pps, sizeof(pps), cap_acquire, cap_commit, cap);
    CHECK(n1 == 4);

    /* Frame 2: seq 2; ts = 0x00000000 (wrapped!) */
    uint8_t p1[4u + 64u];
    wr_be32(p1, 64u);
    p1[4] = 0x41u;
    memset(p1 + 5u, 0x77, 63u);
    int n2 = tailrtc_h264_packetize_frame(
        &sender, p1, sizeof(p1), 1, 0x00000000u, 0,
        NULL, 0u, NULL, 0u, cap_acquire, cap_commit, cap);
    CHECK(n2 == 1);

    /* Frame 3: seq 3; ts = 0x00000BB8 */
    uint8_t p2[4u + 48u];
    wr_be32(p2, 48u);
    p2[4] = 0x41u;
    memset(p2 + 5u, 0x99, 47u);
    int n3 = tailrtc_h264_packetize_frame(
        &sender, p2, sizeof(p2), 1, 0x00000BB8u, 0,
        NULL, 0u, NULL, 0u, cap_acquire, cap_commit, cap);
    CHECK(n3 == 1 && cap->count == 7u);

    /* Emit Frame 0 (seq 65533) */
    tailrtc_vdep_frame_t frame;
    CHECK(tailrtc_vdep_push_rtp(vdep, cap->pkts[0], cap->lens[0]) == TAILRTC_VDEP_FRAME_READY);
    CHECK(tailrtc_vdep_pop_frame(vdep, &frame) == 1 && frame.first_seq == 65533u);

    /* Deliver Frame 1 (65534..1) + Frame 2 (2) out-of-order across wraparound:
     * seq 0, dup seq 0, seq 65535, seq 65534, seq 2 (Frame 2 early!), seq 1 (M=1 of Frame 1 last!) */
    CHECK(tailrtc_vdep_push_rtp(vdep, cap->pkts[3], cap->lens[3]) == TAILRTC_VDEP_OK); /* seq 0 */
    CHECK(tailrtc_vdep_push_rtp(vdep, cap->pkts[3], cap->lens[3]) == TAILRTC_VDEP_DUPLICATE);
    CHECK(tailrtc_vdep_push_rtp(vdep, cap->pkts[2], cap->lens[2]) == TAILRTC_VDEP_OK); /* seq 65535 */
    CHECK(tailrtc_vdep_push_rtp(vdep, cap->pkts[1], cap->lens[1]) == TAILRTC_VDEP_OK); /* seq 65534 */
    CHECK(tailrtc_vdep_push_rtp(vdep, cap->pkts[5], cap->lens[5]) == TAILRTC_VDEP_OK); /* seq 2 (T2 early) */
    CHECK(tailrtc_vdep_push_rtp(vdep, cap->pkts[4], cap->lens[4]) == TAILRTC_VDEP_FRAME_READY); /* seq 1 (T1 M=1) */

    /* One packet (seq 1) unblocks BOTH Frame 1 and Frame 2 in order! */
    CHECK(tailrtc_vdep_pop_frame(vdep, &frame) == 1);
    CHECK(frame.rtp_timestamp == 0xFFFFF448u);
    CHECK(frame.first_seq == 65534u && frame.last_seq == 1u);
    CHECK(frame.is_keyframe == 1 && frame.discontinuous == 0);
    uint8_t expected[4096];
    size_t elen = 0u;
    elen = append_annexb_nal(expected, sizeof(expected), elen, sps, sizeof(sps));
    elen = append_annexb_nal(expected, sizeof(expected), elen, pps, sizeof(pps));
    elen = append_annexb_nal(expected, sizeof(expected), elen, idr + 4u, 3000u);
    CHECK(frame.len == elen && memcmp(frame.data, expected, elen) == 0);

    CHECK(tailrtc_vdep_pop_frame(vdep, &frame) == 1);
    CHECK(frame.rtp_timestamp == 0x00000000u);
    CHECK(frame.first_seq == 2u && frame.last_seq == 2u);
    CHECK(frame.len == 68u && memcmp(frame.data + 4u, p1 + 4u, 64u) == 0);
    CHECK(tailrtc_vdep_pop_frame(vdep, &frame) == 0);

    /* Re-sending wrapped stale packets 65535 and 1 must be rejected as STALE */
    CHECK(tailrtc_vdep_push_rtp(vdep, cap->pkts[2], cap->lens[2]) == TAILRTC_VDEP_STALE);
    CHECK(tailrtc_vdep_push_rtp(vdep, cap->pkts[4], cap->lens[4]) == TAILRTC_VDEP_STALE);

    /* Frame 3 (seq 3, ts 0x00000BB8) arrives cleanly */
    CHECK(tailrtc_vdep_push_rtp(vdep, cap->pkts[6], cap->lens[6]) == TAILRTC_VDEP_FRAME_READY);
    CHECK(tailrtc_vdep_pop_frame(vdep, &frame) == 1);
    CHECK(frame.rtp_timestamp == 0x00000BB8u && frame.first_seq == 3u && frame.discontinuous == 0);

    tailrtc_vdep_stats_t st;
    tailrtc_vdep_get_stats(vdep, &st);
    CHECK(st.frames_assembled == 4u && st.keyframes_assembled == 1u);
    CHECK(st.packets_duplicate == 1u && st.packets_stale == 2u);
    CHECK(st.frames_dropped == 0u && st.packets_lost == 0u);

    /* Also verify cold-start backward reorder across wraparound (seq 0 -> seq 65535 -> seq 65534 -> seq 1) */
    tailrtc_vdep_reset(vdep);
    CHECK(tailrtc_vdep_push_rtp(vdep, cap->pkts[3], cap->lens[3]) == TAILRTC_VDEP_OK); /* seq 0 */
    CHECK(tailrtc_vdep_push_rtp(vdep, cap->pkts[2], cap->lens[2]) == TAILRTC_VDEP_OK); /* seq 65535 */
    CHECK(tailrtc_vdep_push_rtp(vdep, cap->pkts[1], cap->lens[1]) == TAILRTC_VDEP_OK); /* seq 65534 */
    CHECK(tailrtc_vdep_push_rtp(vdep, cap->pkts[4], cap->lens[4]) == TAILRTC_VDEP_FRAME_READY); /* seq 1 M=1 */
    CHECK(tailrtc_vdep_pop_frame(vdep, &frame) == 1);
    CHECK(frame.first_seq == 65534u && frame.last_seq == 1u && frame.len == elen);
    CHECK(memcmp(frame.data, expected, elen) == 0);

    free(cap);
    tailrtc_vdep_destroy(vdep);
}

/* ---- 4. Packet loss scenarios: middle FU lost, start lost, marker lost + keyframe recovery ---- */
static void test_packet_loss_and_recovery(void)
{
    tailrtc_rtp_sender_t sender;
    tailrtc_rtp_sender_init(&sender, 0x33445566u, 104u, 1180u);

    tailrtc_vdep_config_t cfg;
    memset(&cfg, 0, sizeof(cfg));
    cfg.codec = TAILRTC_CODEC_H264;
    cfg.expected_pt = 104u;
    tailrtc_vdep_t *vdep = tailrtc_vdep_create(&cfg);
    CHECK(vdep != NULL);

    pkt_capture_t *cap = (pkt_capture_t *)calloc(1u, sizeof(*cap));
    CHECK(cap != NULL);

    uint8_t sps[8] = {0x67, 0x64, 0x00, 0x32, 0xAC, 0xD9, 0x40, 0x50};
    uint8_t pps[4] = {0x68, 0xEB, 0xEC, 0xB2};
    uint8_t big_p[4u + 3000u];
    wr_be32(big_p, 3000u);
    big_p[4] = 0x41u;
    memset(big_p + 5u, 0xAB, 2999u);

    /* 4a. Frame 1 (3 FU-A pkts: seq 1, 2, 3), drop middle packet seq 2, then send Frame 2 (seq 4) */
    CHECK(tailrtc_h264_packetize_frame(&sender, big_p, sizeof(big_p), 1, 1000u, 0,
                                       NULL, 0u, NULL, 0u, cap_acquire, cap_commit, cap) == 3);
    uint8_t small_p[4u + 32u];
    wr_be32(small_p, 32u);
    small_p[4] = 0x41u;
    memset(small_p + 5u, 0xCD, 31u);
    CHECK(tailrtc_h264_packetize_frame(&sender, small_p, sizeof(small_p), 1, 4000u, 0,
                                       NULL, 0u, NULL, 0u, cap_acquire, cap_commit, cap) == 1);

    CHECK(tailrtc_vdep_push_rtp(vdep, cap->pkts[0], cap->lens[0]) == TAILRTC_VDEP_OK); /* seq 1 */
    /* seq 2 dropped! */
    CHECK(tailrtc_vdep_push_rtp(vdep, cap->pkts[2], cap->lens[2]) == TAILRTC_VDEP_OK); /* seq 3 M=1 */
    tailrtc_vdep_frame_t frame;
    CHECK(tailrtc_vdep_pop_frame(vdep, &frame) == 0); /* waits in case seq 2 arrives late */

    /* Frame 2 (seq 4) arrives; predecessor seq 3 has ts=1000 != 4000 -> immediately drops Frame 1 & emits Frame 2 */
    CHECK(tailrtc_vdep_push_rtp(vdep, cap->pkts[3], cap->lens[3]) == TAILRTC_VDEP_FRAME_READY);
    uint16_t missing = 0;
    CHECK(tailrtc_vdep_pop_frame_guarded(vdep, &frame, &missing) == TAILRTC_VDEP_GAP);
    CHECK(missing == (uint16_t)((cap->pkts[1][2] << 8) | cap->pkts[1][3]));
    CHECK(tailrtc_vdep_pop_frame_guarded(vdep, &frame, &missing) == TAILRTC_VDEP_GAP);
    /* Expiring the wait preserves the original immediate-drop contract. */
    CHECK(tailrtc_vdep_pop_frame(vdep, &frame) == 1);
    CHECK(frame.rtp_timestamp == 4000u && frame.discontinuous == 1);
    CHECK(frame.len == 36u && memcmp(frame.data + 4u, small_p + 4u, 32u) == 0);

    tailrtc_vdep_stats_t st;
    tailrtc_vdep_get_stats(vdep, &st);
    CHECK(st.frames_dropped == 1u && st.packets_lost == 1u && st.frames_assembled == 1u);

    /* 4b. Frame 3 (3 FU-A pkts: seq 5, 6, 7), drop Marker packet seq 7, then recovery Keyframe Frame 4 (seq 8..11) */
    cap->count = 0u;
    CHECK(tailrtc_h264_packetize_frame(&sender, big_p, sizeof(big_p), 1, 7000u, 0,
                                       NULL, 0u, NULL, 0u, cap_acquire, cap_commit, cap) == 3);
    uint8_t idr[4u + 2500u];
    wr_be32(idr, 2500u);
    idr[4] = 0x65u;
    memset(idr + 5u, 0xEF, 2499u);
    CHECK(tailrtc_h264_packetize_frame(&sender, idr, sizeof(idr), 1, 10000u, 1,
                                       sps, sizeof(sps), pps, sizeof(pps),
                                       cap_acquire, cap_commit, cap) == 4);

    CHECK(tailrtc_vdep_push_rtp(vdep, cap->pkts[0], cap->lens[0]) == TAILRTC_VDEP_OK); /* seq 5 */
    CHECK(tailrtc_vdep_push_rtp(vdep, cap->pkts[1], cap->lens[1]) == TAILRTC_VDEP_OK); /* seq 6 */
    /* seq 7 (M=1 of Frame 3) LOST! */
    CHECK(tailrtc_vdep_push_rtp(vdep, cap->pkts[3], cap->lens[3]) == TAILRTC_VDEP_OK); /* seq 8 STAP-A */
    CHECK(tailrtc_vdep_push_rtp(vdep, cap->pkts[4], cap->lens[4]) == TAILRTC_VDEP_OK); /* seq 9 FU S=1 */
    CHECK(tailrtc_vdep_push_rtp(vdep, cap->pkts[5], cap->lens[5]) == TAILRTC_VDEP_OK); /* seq 10 FU */
    CHECK(tailrtc_vdep_push_rtp(vdep, cap->pkts[6], cap->lens[6]) == TAILRTC_VDEP_FRAME_READY); /* seq 11 FU E=1 M=1 */

    CHECK(tailrtc_vdep_pop_frame_guarded(vdep, &frame, &missing) == 1); /* standalone IDR bypasses wait */
    CHECK(frame.rtp_timestamp == 10000u && frame.is_keyframe == 1 && frame.has_param_sets == 1);
    CHECK(frame.discontinuous == 1 && frame.first_seq == 8u && frame.last_seq == 11u);

    /* 4c. Contiguous missing M=1: seq 12 (ts=13000, M=0), seq 13 (ts=16000, M=1) -> drop 12, emit 13 */
    uint8_t raw[64];
    uint8_t p_nal[16];
    p_nal[0] = 0x41u;
    memset(p_nal + 1u, 0x22, 15u);
    size_t rlen = build_raw_rtp(raw, sizeof(raw), 0x80u, 0, 104u, 12u, 13000u, 0x33445566u, p_nal, sizeof(p_nal));
    CHECK(tailrtc_vdep_push_rtp(vdep, raw, rlen) == TAILRTC_VDEP_OK);
    rlen = build_raw_rtp(raw, sizeof(raw), 0x80u, 1, 104u, 13u, 16000u, 0x33445566u, p_nal, sizeof(p_nal));
    CHECK(tailrtc_vdep_push_rtp(vdep, raw, rlen) == TAILRTC_VDEP_FRAME_READY);
    CHECK(tailrtc_vdep_pop_frame(vdep, &frame) == 1);
    CHECK(frame.rtp_timestamp == 16000u && frame.first_seq == 13u && frame.discontinuous == 1);

    /* 4d. Huge forward seq jump (+20000) resyncs cleanly */
    rlen = build_raw_rtp(raw, sizeof(raw), 0x80u, 1, 104u, 20013u, 25000u, 0x33445566u, p_nal, sizeof(p_nal));
    CHECK(tailrtc_vdep_push_rtp(vdep, raw, rlen) == TAILRTC_VDEP_FRAME_READY);
    CHECK(tailrtc_vdep_pop_frame(vdep, &frame) == 1);
    CHECK(frame.rtp_timestamp == 25000u && frame.first_seq == 20013u && frame.discontinuous == 1);

    /* 4e. While waiting for the missing FU, an inter frame is buffered and
     * then a complete IDR arrives. Don't let the inter frame hide the IDR. */
    tailrtc_vdep_reset(vdep);
    CHECK(tailrtc_vdep_push_rtp(vdep, cap->pkts[0], cap->lens[0]) == TAILRTC_VDEP_OK);
    CHECK(tailrtc_vdep_push_rtp(vdep, cap->pkts[2], cap->lens[2]) == TAILRTC_VDEP_OK);
    rlen = build_raw_rtp(raw, sizeof(raw), 0x80u, 1, 104u, 8u, 8500u, 0x33445566u, p_nal, sizeof(p_nal));
    CHECK(tailrtc_vdep_push_rtp(vdep, raw, rlen) == TAILRTC_VDEP_FRAME_READY);
    CHECK(tailrtc_vdep_pop_frame_guarded(vdep, &frame, &missing) == TAILRTC_VDEP_GAP && missing == 6u);
    for (size_t i = 3; i <= 6; i++) {
        wr_be16(cap->pkts[i] + 2, (uint16_t)(i + 6u));
        CHECK(tailrtc_vdep_push_rtp(vdep, cap->pkts[i], cap->lens[i]) == TAILRTC_VDEP_FRAME_READY);
        if (i < 6) CHECK(tailrtc_vdep_pop_frame_guarded(vdep, &frame, &missing) == TAILRTC_VDEP_GAP);
    }
    CHECK(tailrtc_vdep_pop_frame_guarded(vdep, &frame, &missing) == 1);
    CHECK(frame.is_keyframe && frame.has_param_sets && frame.discontinuous);
    CHECK(frame.rtp_timestamp == 10000u && frame.first_seq == 9u && frame.last_seq == 12u);
    CHECK(tailrtc_vdep_pop_frame(vdep, &frame) == 0);

    free(cap);
    tailrtc_vdep_destroy(vdep);
}

/* ---- 5. RTP header variants (padding, CSRC, extensions) & malformed header rejection ---- */
static void test_rtp_headers_and_filters(void)
{
    tailrtc_vdep_config_t cfg;
    memset(&cfg, 0, sizeof(cfg));
    cfg.codec = TAILRTC_CODEC_H264;
    cfg.expected_pt = 96u;
    cfg.expected_ssrc = 0xABCDEF01u;
    tailrtc_vdep_t *vdep = tailrtc_vdep_create(&cfg);
    CHECK(vdep != NULL);

    /* Valid packet with CC=2 (8 bytes CSRC) + X=1 (0x1000 2-byte ext, 1 word = 4B) + P=1 (5 bytes pad) */
    uint8_t pkt[128];
    memset(pkt, 0, sizeof(pkt));
    pkt[0] = (uint8_t)(0x80u | 0x20u | 0x10u | 2u); /* V=2, P=1, X=1, CC=2 */
    pkt[1] = (uint8_t)(0x80u | 96u);                /* M=1, PT=96 */
    wr_be16(pkt + 2u, 10u);
    wr_be32(pkt + 4u, 5000u);
    wr_be32(pkt + 8u, 0xABCDEF01u);
    /* 8B CSRC at 12..19 */
    /* 8B ext at 20..27: profile 0x1000, len=1 word */
    pkt[20] = 0x10u; pkt[21] = 0x00u;
    wr_be16(pkt + 22u, 1u);
    /* 6B H.264 NAL at 28..33 */
    pkt[28] = 0x41u; pkt[29] = 0xDEu; pkt[30] = 0xADu; pkt[31] = 0xBEu; pkt[32] = 0xEFu; pkt[33] = 0x42u;
    /* 5B padding at 34..38 (last byte = 5) */
    pkt[38] = 5u;

    CHECK(tailrtc_vdep_push_rtp(vdep, pkt, 39u) == TAILRTC_VDEP_FRAME_READY);
    tailrtc_vdep_frame_t frame;
    CHECK(tailrtc_vdep_pop_frame(vdep, &frame) == 1);
    CHECK(frame.len == 4u + 6u);
    CHECK(memcmp(frame.data + 4u, pkt + 28u, 6u) == 0);

    /* PT mismatch -> FILTERED */
    uint8_t valid_nal[4] = {0x41u, 1u, 2u, 3u};
    size_t rlen = build_raw_rtp(pkt, sizeof(pkt), 0x80u, 1, 97u, 11u, 6000u, 0xABCDEF01u, valid_nal, 4u);
    CHECK(tailrtc_vdep_push_rtp(vdep, pkt, rlen) == TAILRTC_VDEP_FILTERED);

    /* SSRC mismatch -> FILTERED */
    rlen = build_raw_rtp(pkt, sizeof(pkt), 0x80u, 1, 96u, 11u, 6000u, 0x01020304u, valid_nal, 4u);
    CHECK(tailrtc_vdep_push_rtp(vdep, pkt, rlen) == TAILRTC_VDEP_FILTERED);

    /* NULL / 0 len / oversized (>1500) */
    CHECK(tailrtc_vdep_push_rtp(NULL, pkt, rlen) == TAILRTC_VDEP_ERR_INVALID_ARG);
    CHECK(tailrtc_vdep_push_rtp(vdep, NULL, rlen) == TAILRTC_VDEP_ERR_INVALID_ARG);
    CHECK(tailrtc_vdep_push_rtp(vdep, pkt, 0u) == TAILRTC_VDEP_ERR_INVALID_ARG);
    uint8_t huge[TAILRTC_VDEP_MAX_RTP_PACKET_BYTES + 1u];
    memset(huge, 0x80, sizeof(huge));
    CHECK(tailrtc_vdep_push_rtp(vdep, huge, sizeof(huge)) == TAILRTC_VDEP_ERR_TOO_LARGE);

    /* < 12 bytes */
    CHECK(tailrtc_vdep_push_rtp(vdep, pkt, 11u) == TAILRTC_VDEP_ERR_MALFORMED);

    /* Bad RTP version (V=0, V=1, V=3) */
    rlen = build_raw_rtp(pkt, sizeof(pkt), 0x00u, 1, 96u, 11u, 6000u, 0xABCDEF01u, valid_nal, 4u);
    CHECK(tailrtc_vdep_push_rtp(vdep, pkt, rlen) == TAILRTC_VDEP_ERR_MALFORMED);
    pkt[0] = 0x40u;
    CHECK(tailrtc_vdep_push_rtp(vdep, pkt, rlen) == TAILRTC_VDEP_ERR_MALFORMED);
    pkt[0] = 0xC0u;
    CHECK(tailrtc_vdep_push_rtp(vdep, pkt, rlen) == TAILRTC_VDEP_ERR_MALFORMED);

    /* RTCP packet types (200 SR, 206 PLI) rejected */
    pkt[0] = 0x80u; pkt[1] = 200u;
    CHECK(tailrtc_vdep_push_rtp(vdep, pkt, rlen) == TAILRTC_VDEP_ERR_MALFORMED);
    pkt[1] = 206u;
    CHECK(tailrtc_vdep_push_rtp(vdep, pkt, rlen) == TAILRTC_VDEP_ERR_MALFORMED);

    /* Truncated CSRC (CC=5 needs 32 bytes, give 20) */
    rlen = build_raw_rtp(pkt, sizeof(pkt), 0x85u, 1, 96u, 11u, 6000u, 0xABCDEF01u, valid_nal, 4u);
    CHECK(tailrtc_vdep_push_rtp(vdep, pkt, rlen) == TAILRTC_VDEP_ERR_MALFORMED);

    /* Truncated extension header & overflowing ext_words=0xFFFF */
    pkt[0] = 0x90u; pkt[1] = (uint8_t)(0x80u | 96u);
    CHECK(tailrtc_vdep_push_rtp(vdep, pkt, 14u) == TAILRTC_VDEP_ERR_MALFORMED);
    pkt[12] = 0xBEu; pkt[13] = 0xDEu; pkt[14] = 0xFFu; pkt[15] = 0xFFu;
    CHECK(tailrtc_vdep_push_rtp(vdep, pkt, 20u) == TAILRTC_VDEP_ERR_MALFORMED);

    /* Invalid padding: pad_len=0, pad_len > rem, padding-only (0 payload left) */
    rlen = build_raw_rtp(pkt, sizeof(pkt), 0xA0u, 1, 96u, 11u, 6000u, 0xABCDEF01u, valid_nal, 4u);
    pkt[rlen - 1u] = 0u;
    CHECK(tailrtc_vdep_push_rtp(vdep, pkt, rlen) == TAILRTC_VDEP_ERR_MALFORMED);
    pkt[rlen - 1u] = 5u; /* > 4 remaining */
    CHECK(tailrtc_vdep_push_rtp(vdep, pkt, rlen) == TAILRTC_VDEP_ERR_MALFORMED);
    pkt[rlen - 1u] = 4u; /* 0 bytes payload left */
    CHECK(tailrtc_vdep_push_rtp(vdep, pkt, rlen) == TAILRTC_VDEP_ERR_MALFORMED);
    CHECK(tailrtc_vdep_push_rtp(vdep, pkt, 12u) == TAILRTC_VDEP_ERR_MALFORMED);

    tailrtc_vdep_destroy(vdep);
}

/* ---- 6. Adversarial H.264 & H.265 payload framing & cross-packet FU corruption ---- */
static void test_malformed_h264_and_h265_payloads(void)
{
    uint8_t pkt[128];
    tailrtc_vdep_frame_t frame;

    /* --- H.264 --- */
    tailrtc_vdep_config_t cfg4;
    memset(&cfg4, 0, sizeof(cfg4));
    cfg4.codec = TAILRTC_CODEC_H264;
    tailrtc_vdep_t *v4 = tailrtc_vdep_create(&cfg4);
    CHECK(v4 != NULL);

    /* F=1 forbidden bit */
    const uint8_t h264_f1[] = {0xC1u, 0x01u};
    CHECK(tailrtc_vdep_push_rtp(v4, pkt, build_raw_rtp(pkt, sizeof(pkt), 0x80u, 1, 104u, 1u, 100u, 1u, h264_f1, sizeof(h264_f1))) == TAILRTC_VDEP_ERR_MALFORMED);
    /* Reserved/unsupported types 0, 25, 29, 31 */
    const uint8_t bad_types[] = {0u, 25u, 29u, 31u};
    for (size_t i = 0u; i < sizeof(bad_types); i++) {
        uint8_t p[4] = {bad_types[i], 0x01u, 0x02u, 0x03u};
        CHECK(tailrtc_vdep_push_rtp(v4, pkt, build_raw_rtp(pkt, sizeof(pkt), 0x80u, 1, 104u, 1u, 100u, 1u, p, sizeof(p))) == TAILRTC_VDEP_ERR_MALFORMED);
    }
    /* STAP-A: empty, trailing 1 byte, 0-length unit, overflow unit, nested FU-A, nested F=1 */
    const uint8_t stap_empty[] = {0x58u};
    const uint8_t stap_trail[] = {0x58u, 0x00u};
    const uint8_t stap_zero[]  = {0x58u, 0x00u, 0x00u};
    const uint8_t stap_over[]  = {0x58u, 0x00u, 0x05u, 0x67u, 0x01u};
    const uint8_t stap_nest[]  = {0x58u, 0x00u, 0x02u, 0x7Cu, 0x85u}; /* nested FU-A type 28 */
    const uint8_t stap_f1[]    = {0x58u, 0x00u, 0x02u, 0xE7u, 0x01u}; /* nested F=1 */
    CHECK(tailrtc_vdep_push_rtp(v4, pkt, build_raw_rtp(pkt, sizeof(pkt), 0x80u, 1, 104u, 1u, 100u, 1u, stap_empty, sizeof(stap_empty))) == TAILRTC_VDEP_ERR_MALFORMED);
    CHECK(tailrtc_vdep_push_rtp(v4, pkt, build_raw_rtp(pkt, sizeof(pkt), 0x80u, 1, 104u, 1u, 100u, 1u, stap_trail, sizeof(stap_trail))) == TAILRTC_VDEP_ERR_MALFORMED);
    CHECK(tailrtc_vdep_push_rtp(v4, pkt, build_raw_rtp(pkt, sizeof(pkt), 0x80u, 1, 104u, 1u, 100u, 1u, stap_zero, sizeof(stap_zero))) == TAILRTC_VDEP_ERR_MALFORMED);
    CHECK(tailrtc_vdep_push_rtp(v4, pkt, build_raw_rtp(pkt, sizeof(pkt), 0x80u, 1, 104u, 1u, 100u, 1u, stap_over, sizeof(stap_over))) == TAILRTC_VDEP_ERR_MALFORMED);
    CHECK(tailrtc_vdep_push_rtp(v4, pkt, build_raw_rtp(pkt, sizeof(pkt), 0x80u, 1, 104u, 1u, 100u, 1u, stap_nest, sizeof(stap_nest))) == TAILRTC_VDEP_ERR_MALFORMED);
    CHECK(tailrtc_vdep_push_rtp(v4, pkt, build_raw_rtp(pkt, sizeof(pkt), 0x80u, 1, 104u, 1u, 100u, 1u, stap_f1, sizeof(stap_f1))) == TAILRTC_VDEP_ERR_MALFORMED);

    /* FU-A: len 2 (empty frag), R=1, S&&E, invalid orig_type=0/28 */
    const uint8_t fua_empty[] = {0x7Cu, 0x85u};
    const uint8_t fua_r1[]    = {0x7Cu, 0xA5u, 0x11u};
    const uint8_t fua_se[]    = {0x7Cu, 0xC5u, 0x11u};
    const uint8_t fua_t0[]    = {0x7Cu, 0x80u, 0x11u};
    const uint8_t fua_t28[]   = {0x7Cu, 0x9Cu, 0x11u};
    CHECK(tailrtc_vdep_push_rtp(v4, pkt, build_raw_rtp(pkt, sizeof(pkt), 0x80u, 0, 104u, 1u, 100u, 1u, fua_empty, sizeof(fua_empty))) == TAILRTC_VDEP_ERR_MALFORMED);
    CHECK(tailrtc_vdep_push_rtp(v4, pkt, build_raw_rtp(pkt, sizeof(pkt), 0x80u, 0, 104u, 1u, 100u, 1u, fua_r1, sizeof(fua_r1))) == TAILRTC_VDEP_ERR_MALFORMED);
    CHECK(tailrtc_vdep_push_rtp(v4, pkt, build_raw_rtp(pkt, sizeof(pkt), 0x80u, 0, 104u, 1u, 100u, 1u, fua_se, sizeof(fua_se))) == TAILRTC_VDEP_ERR_MALFORMED);
    CHECK(tailrtc_vdep_push_rtp(v4, pkt, build_raw_rtp(pkt, sizeof(pkt), 0x80u, 0, 104u, 1u, 100u, 1u, fua_t0, sizeof(fua_t0))) == TAILRTC_VDEP_ERR_MALFORMED);
    CHECK(tailrtc_vdep_push_rtp(v4, pkt, build_raw_rtp(pkt, sizeof(pkt), 0x80u, 0, 104u, 1u, 100u, 1u, fua_t28, sizeof(fua_t28))) == TAILRTC_VDEP_ERR_MALFORMED);

    /* Cross-packet FU-A errors: (a) orphan S=0, (b) mismatched type mid-FU, (c) unclosed FU at M=1 */
    const uint8_t fua_s1[]       = {0x7Cu, 0x85u, 0xAAu, 0xBBu};
    const uint8_t fua_e1_ok[]    = {0x7Cu, 0x45u, 0xCCu};
    const uint8_t fua_e1_badt[]  = {0x7Cu, 0x41u, 0xCCu}; /* type changed 5 -> 1 */
    const uint8_t fua_mid[]      = {0x7Cu, 0x05u, 0xDDu};
    /* (a) Orphan E=1 without S=1 */
    CHECK(tailrtc_vdep_push_rtp(v4, pkt, build_raw_rtp(pkt, sizeof(pkt), 0x80u, 1, 104u, 10u, 1000u, 1u, fua_e1_ok, sizeof(fua_e1_ok))) == TAILRTC_VDEP_FRAME_READY);
    CHECK(tailrtc_vdep_pop_frame(v4, &frame) == 0); /* Dropped cleanly */
    /* (b) Mismatched NAL type on E=1 */
    CHECK(tailrtc_vdep_push_rtp(v4, pkt, build_raw_rtp(pkt, sizeof(pkt), 0x80u, 0, 104u, 11u, 2000u, 1u, fua_s1, sizeof(fua_s1))) == TAILRTC_VDEP_OK);
    CHECK(tailrtc_vdep_push_rtp(v4, pkt, build_raw_rtp(pkt, sizeof(pkt), 0x80u, 1, 104u, 12u, 2000u, 1u, fua_e1_badt, sizeof(fua_e1_badt))) == TAILRTC_VDEP_FRAME_READY);
    CHECK(tailrtc_vdep_pop_frame(v4, &frame) == 0);
    /* (c) Unclosed FU-A at M=1 */
    CHECK(tailrtc_vdep_push_rtp(v4, pkt, build_raw_rtp(pkt, sizeof(pkt), 0x80u, 0, 104u, 13u, 3000u, 1u, fua_s1, sizeof(fua_s1))) == TAILRTC_VDEP_OK);
    CHECK(tailrtc_vdep_push_rtp(v4, pkt, build_raw_rtp(pkt, sizeof(pkt), 0x80u, 1, 104u, 14u, 3000u, 1u, fua_mid, sizeof(fua_mid))) == TAILRTC_VDEP_FRAME_READY);
    CHECK(tailrtc_vdep_pop_frame(v4, &frame) == 0);
    /* Next valid frame recovers cleanly */
    const uint8_t ok_nal[] = {0x41u, 0x11u, 0x22u};
    CHECK(tailrtc_vdep_push_rtp(v4, pkt, build_raw_rtp(pkt, sizeof(pkt), 0x80u, 1, 104u, 15u, 4000u, 1u, ok_nal, sizeof(ok_nal))) == TAILRTC_VDEP_FRAME_READY);
    CHECK(tailrtc_vdep_pop_frame(v4, &frame) == 1 && frame.rtp_timestamp == 4000u && frame.discontinuous == 1);

    tailrtc_vdep_stats_t st4;
    tailrtc_vdep_get_stats(v4, &st4);
    CHECK(st4.frames_dropped == 3u && st4.frames_assembled == 1u);
    tailrtc_vdep_destroy(v4);

    /* --- H.265 --- */
    tailrtc_vdep_config_t cfg5;
    memset(&cfg5, 0, sizeof(cfg5));
    cfg5.codec = TAILRTC_CODEC_H265;
    tailrtc_vdep_t *v5 = tailrtc_vdep_create(&cfg5);
    CHECK(v5 != NULL);

    /* 1-byte payload, F=1, TID=0, type=50 (PACI), type=63 */
    const uint8_t h5_1b[]   = {0x02u};
    const uint8_t h5_f1[]   = {0x82u, 0x01u};
    const uint8_t h5_tid0[] = {0x02u, 0x00u};
    const uint8_t h5_paci[] = {(uint8_t)(50u << 1), 0x01u, 0x00u, 0x00u};
    const uint8_t h5_t63[]  = {(uint8_t)(63u << 1), 0x01u, 0x00u};
    CHECK(tailrtc_vdep_push_rtp(v5, pkt, build_raw_rtp(pkt, sizeof(pkt), 0x80u, 1, 108u, 1u, 100u, 1u, h5_1b, sizeof(h5_1b))) == TAILRTC_VDEP_ERR_MALFORMED);
    CHECK(tailrtc_vdep_push_rtp(v5, pkt, build_raw_rtp(pkt, sizeof(pkt), 0x80u, 1, 108u, 1u, 100u, 1u, h5_f1, sizeof(h5_f1))) == TAILRTC_VDEP_ERR_MALFORMED);
    CHECK(tailrtc_vdep_push_rtp(v5, pkt, build_raw_rtp(pkt, sizeof(pkt), 0x80u, 1, 108u, 1u, 100u, 1u, h5_tid0, sizeof(h5_tid0))) == TAILRTC_VDEP_ERR_MALFORMED);
    CHECK(tailrtc_vdep_push_rtp(v5, pkt, build_raw_rtp(pkt, sizeof(pkt), 0x80u, 1, 108u, 1u, 100u, 1u, h5_paci, sizeof(h5_paci))) == TAILRTC_VDEP_ERR_MALFORMED);
    CHECK(tailrtc_vdep_push_rtp(v5, pkt, build_raw_rtp(pkt, sizeof(pkt), 0x80u, 1, 108u, 1u, 100u, 1u, h5_t63, sizeof(h5_t63))) == TAILRTC_VDEP_ERR_MALFORMED);

    /* HEVC AP: empty, 1-byte unit, overflow, nested FU(49), nested TID=0 */
    const uint8_t ap_empty[] = {0x60u, 0x01u};
    const uint8_t ap_1b[]    = {0x60u, 0x01u, 0x00u, 0x01u, 0x02u};
    const uint8_t ap_over[]  = {0x60u, 0x01u, 0x00u, 0x05u, 0x40u, 0x01u};
    const uint8_t ap_nest[]  = {0x60u, 0x01u, 0x00u, 0x03u, 0x62u, 0x01u, 0x93u};
    const uint8_t ap_tid0[]  = {0x60u, 0x01u, 0x00u, 0x02u, 0x40u, 0x00u};
    CHECK(tailrtc_vdep_push_rtp(v5, pkt, build_raw_rtp(pkt, sizeof(pkt), 0x80u, 1, 108u, 1u, 100u, 1u, ap_empty, sizeof(ap_empty))) == TAILRTC_VDEP_ERR_MALFORMED);
    CHECK(tailrtc_vdep_push_rtp(v5, pkt, build_raw_rtp(pkt, sizeof(pkt), 0x80u, 1, 108u, 1u, 100u, 1u, ap_1b, sizeof(ap_1b))) == TAILRTC_VDEP_ERR_MALFORMED);
    CHECK(tailrtc_vdep_push_rtp(v5, pkt, build_raw_rtp(pkt, sizeof(pkt), 0x80u, 1, 108u, 1u, 100u, 1u, ap_over, sizeof(ap_over))) == TAILRTC_VDEP_ERR_MALFORMED);
    CHECK(tailrtc_vdep_push_rtp(v5, pkt, build_raw_rtp(pkt, sizeof(pkt), 0x80u, 1, 108u, 1u, 100u, 1u, ap_nest, sizeof(ap_nest))) == TAILRTC_VDEP_ERR_MALFORMED);
    CHECK(tailrtc_vdep_push_rtp(v5, pkt, build_raw_rtp(pkt, sizeof(pkt), 0x80u, 1, 108u, 1u, 100u, 1u, ap_tid0, sizeof(ap_tid0))) == TAILRTC_VDEP_ERR_MALFORMED);

    /* HEVC FU: len 3 (empty), S&&E, fu_type=49, mid-FU TID mismatch */
    const uint8_t fu5_empty[] = {0x62u, 0x01u, 0x93u};
    const uint8_t fu5_se[]    = {0x62u, 0x01u, 0xD3u, 0xAAu};
    const uint8_t fu5_t49[]   = {0x62u, 0x01u, (uint8_t)(0x80u | 49u), 0xAAu};
    const uint8_t fu5_s1[]    = {0x62u, 0x01u, 0x93u, 0xAAu};
    const uint8_t fu5_e1_tid2[] = {0x62u, 0x02u, 0x53u, 0xBBu}; /* TID changed 1 -> 2 */
    CHECK(tailrtc_vdep_push_rtp(v5, pkt, build_raw_rtp(pkt, sizeof(pkt), 0x80u, 0, 108u, 1u, 100u, 1u, fu5_empty, sizeof(fu5_empty))) == TAILRTC_VDEP_ERR_MALFORMED);
    CHECK(tailrtc_vdep_push_rtp(v5, pkt, build_raw_rtp(pkt, sizeof(pkt), 0x80u, 0, 108u, 1u, 100u, 1u, fu5_se, sizeof(fu5_se))) == TAILRTC_VDEP_ERR_MALFORMED);
    CHECK(tailrtc_vdep_push_rtp(v5, pkt, build_raw_rtp(pkt, sizeof(pkt), 0x80u, 0, 108u, 1u, 100u, 1u, fu5_t49, sizeof(fu5_t49))) == TAILRTC_VDEP_ERR_MALFORMED);

    CHECK(tailrtc_vdep_push_rtp(v5, pkt, build_raw_rtp(pkt, sizeof(pkt), 0x80u, 0, 108u, 20u, 5000u, 1u, fu5_s1, sizeof(fu5_s1))) == TAILRTC_VDEP_OK);
    CHECK(tailrtc_vdep_push_rtp(v5, pkt, build_raw_rtp(pkt, sizeof(pkt), 0x80u, 1, 108u, 21u, 5000u, 1u, fu5_e1_tid2, sizeof(fu5_e1_tid2))) == TAILRTC_VDEP_FRAME_READY);
    CHECK(tailrtc_vdep_pop_frame(v5, &frame) == 0); /* Dropped due to TID mismatch */

    tailrtc_vdep_destroy(v5);
}

/* ---- 7. Hard memory caps, frame overflow, packet ring eviction, and reset() ---- */
static void test_hard_memory_caps_and_reset(void)
{
    tailrtc_vdep_config_t bad;
    memset(&bad, 0, sizeof(bad));
    bad.codec = TAILRTC_CODEC_H264;

    /* Invalid / over-ceiling configs must be rejected */
    CHECK(tailrtc_vdep_create(NULL) == NULL);
    bad.codec = (tailrtc_video_codec_t)99;
    CHECK(tailrtc_vdep_create(&bad) == NULL);
    bad.codec = TAILRTC_CODEC_H264;
    bad.expected_pt = 128u;
    CHECK(tailrtc_vdep_create(&bad) == NULL);
    bad.expected_pt = 104u;
    bad.max_frame_bytes = TAILRTC_VDEP_HARD_MAX_FRAME_BYTES + 1u;
    CHECK(tailrtc_vdep_create(&bad) == NULL);
    bad.max_frame_bytes = 32u;
    CHECK(tailrtc_vdep_create(&bad) == NULL);
    bad.max_frame_bytes = 1024u;
    bad.max_packets = TAILRTC_VDEP_HARD_MAX_PACKETS + 1u;
    CHECK(tailrtc_vdep_create(&bad) == NULL);
    bad.max_packets = 2u;
    CHECK(tailrtc_vdep_create(&bad) == NULL);

    /* Create tiny bounded depacketizer: max_frame_bytes = 512, max_packets = 8 */
    tailrtc_vdep_config_t cfg;
    memset(&cfg, 0, sizeof(cfg));
    cfg.codec = TAILRTC_CODEC_H264;
    cfg.expected_pt = 104u;
    cfg.max_frame_bytes = 512u;
    cfg.max_packets = 8u;
    tailrtc_vdep_t *vdep = tailrtc_vdep_create(&cfg);
    CHECK(vdep != NULL);

    tailrtc_vdep_stats_t st;
    tailrtc_vdep_get_stats(vdep, &st);
    CHECK(st.max_frame_bytes == 512u && st.max_packets == 8u);
    CHECK(st.memory_bytes > 0u && st.memory_bytes < 64u * 1024u);

    /* 7a. Oversized assembled frame (> 512 bytes) must be dropped without OOB write */
    uint8_t pkt[400];
    uint8_t fua1[302], fua2[302];
    fua1[0] = 0x7Cu; fua1[1] = 0x85u; memset(fua1 + 2u, 0xAA, 300u);
    fua2[0] = 0x7Cu; fua2[1] = 0x45u; memset(fua2 + 2u, 0xBB, 300u);
    CHECK(tailrtc_vdep_push_rtp(vdep, pkt, build_raw_rtp(pkt, sizeof(pkt), 0x80u, 0, 104u, 1u, 1000u, 1u, fua1, sizeof(fua1))) == TAILRTC_VDEP_OK);
    CHECK(tailrtc_vdep_push_rtp(vdep, pkt, build_raw_rtp(pkt, sizeof(pkt), 0x80u, 1, 104u, 2u, 1000u, 1u, fua2, sizeof(fua2))) == TAILRTC_VDEP_FRAME_READY);
    tailrtc_vdep_frame_t frame;
    CHECK(tailrtc_vdep_pop_frame(vdep, &frame) == 0);
    tailrtc_vdep_get_stats(vdep, &st);
    CHECK(st.frame_overflows == 1u && st.frames_dropped == 1u);

    /* Small frame right after overflow succeeds cleanly */
    uint8_t small[32];
    small[0] = 0x41u; memset(small + 1u, 0x33, 31u);
    CHECK(tailrtc_vdep_push_rtp(vdep, pkt, build_raw_rtp(pkt, sizeof(pkt), 0x80u, 1, 104u, 3u, 2000u, 1u, small, sizeof(small))) == TAILRTC_VDEP_FRAME_READY);
    CHECK(tailrtc_vdep_pop_frame(vdep, &frame) == 1 && frame.len == 36u && frame.discontinuous == 1);

    /* 7b. Flood 25 incomplete packets without popping -> buffered_packets NEVER exceeds 8 */
    for (uint16_t s = 4u; s < 29u; s++) {
        CHECK(tailrtc_vdep_push_rtp(vdep, pkt, build_raw_rtp(pkt, sizeof(pkt), 0x80u, 0, 104u, s, 3000u + (uint32_t)s * 10u, 1u, small, sizeof(small))) >= 0);
        tailrtc_vdep_get_stats(vdep, &st);
        CHECK(st.buffered_packets <= 8u);
    }
    CHECK(st.packets_evicted > 0u);

    /* 7c. reset() clears buffered state and allows restart from arbitrary seq 50000 */
    tailrtc_vdep_reset(vdep);
    tailrtc_vdep_get_stats(vdep, &st);
    CHECK(st.buffered_packets == 0u);
    CHECK(tailrtc_vdep_push_rtp(vdep, pkt, build_raw_rtp(pkt, sizeof(pkt), 0x80u, 1, 104u, 50000u, 90000u, 1u, small, sizeof(small))) == TAILRTC_VDEP_FRAME_READY);
    CHECK(tailrtc_vdep_pop_frame(vdep, &frame) == 1);
    CHECK(frame.first_seq == 50000u && frame.rtp_timestamp == 90000u && frame.discontinuous == 0);

    tailrtc_vdep_destroy(vdep);
}

int main(void)
{
    test_h264_sender_roundtrip();
    test_h265_sender_roundtrip();
    test_wraparound_reordering_and_dedup();
    test_packet_loss_and_recovery();
    test_rtp_headers_and_filters();
    test_malformed_h264_and_h265_payloads();
    test_hard_memory_caps_and_reset();

    printf("test_video_depacketizer: PASS\n");
    return 0;
}
