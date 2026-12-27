/*
 * TailRTC client (viewer side). See include/tailrtc_client.h.
 *
 * IPv4 only. tailrtc_client_os owns the Win32/POSIX differences.
 * One I/O thread does everything; a recursive mutex serializes it against the
 * public API so callbacks may call back into the client.
 */
#include "tailrtc_client.h"
#include "tailrtc_internal.h"
#include "video_depacketizer.h"

#include "tailrtc_client_os.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define CLIENT_SCTP_PORT 5000u
#define CLIENT_MAX_NACK 128u
#define CLIENT_TWCC_CAP 1024u
#define CLIENT_ICE_TIMEOUT_MS 15000u
#define CLIENT_IDLE_TIMEOUT_MS 15000u
#define CLIENT_DTLS_TIMEOUT_MS 10000u /* from DTLS start */
#define CLIENT_SCTP_TIMEOUT_MS 10000u /* from DTLS done */
#define CLIENT_CONSENT_MS 5000u
#define CLIENT_PLI_MIN_MS 250u
#define CLIENT_PLI_RETRY_MS 500u
#define CLIENT_TWCC_MS 50u
#define CLIENT_RR_MS 1000u
#define CLIENT_NACK_MAX_TRIES 5u
/* A retransmission joins the back of the queue that caused the loss, so on a
 * congested or stalling link it arrives long after one RTT. Giving up early
 * costs every frame until the next keyframe. */
#define CLIENT_REPAIR_QUEUE_MS 150u

enum { DC_INPUT = 0, DC_MOUSE = 1, DC_COUNT = 2 };
static const char *const k_dc_labels[DC_COUNT] = { "input", "mouse" };
/* RFC 8832: the DTLS client uses even stream ids. */
static const uint16_t k_dc_streams[DC_COUNT] = { 0, 2 };

typedef struct { uint16_t seq; uint8_t tries; uint64_t last_ms, first_ms; } nack_entry_t;
typedef struct { int64_t seq; uint64_t arrival_us; } twcc_entry_t;

struct tailrtc_client_s {
    tailrtc_client_config_t cfg;
    tailrtc_os_rmutex_t lock;
    tailrtc_os_thread_t thread;
    atomic_int stop;
    int disconnected;

    tailrtc_sock_t sock;
    uint16_t local_port;
    struct sockaddr_in cands[TAILRTC_MAX_CANDIDATES];
    size_t ncands;
    struct sockaddr_in remote;
    int has_remote;

    char lufrag[17];
    char lpwd[33];
    uint64_t tiebreaker;
    int answered;
    tailrtc_sdp_offer_t ans; /* the answer, parsed with the offer parser */
    uint8_t audio_pt;

    /* ICE */
    tailrtc_stun_tx_t txs[2 * TAILRTC_MAX_CANDIDATES];
    size_t ntx;
    uint64_t ice_start_ms, last_check_ms, last_consent_ms, last_rx_ms, dtls_start_ms, dtls_ok_ms;
    unsigned checks_sent;

    /* DTLS / SRTP / SCTP */
    tailrtc_dtls_t *dtls;
    int dtls_started, dtls_ok;
    tailrtc_srtp_t *srtp;
    tailrtc_sctp_t *sctp;
    int dc_open[DC_COUNT];
    int sctp_was_up;

    /* Video receive */
    tailrtc_vdep_t *vdep;
    uint32_t local_ssrc, media_ssrc, audio_ssrc, rtx_ssrc;
    int seq_init;
    uint16_t max_seq;
    uint32_t seq_cycles;
    uint32_t base_seq;
    nack_entry_t nacks[CLIENT_MAX_NACK];
    size_t nnack;
    int nack_due;
    uint64_t gap_deadline_ms;
    int waiting_keyframe;
    uint64_t last_pli_ms, last_nack_ms;
    int pli_requested;

    /* Transport-wide CC */
    twcc_entry_t twcc[CLIENT_TWCC_CAP];
    size_t ntwcc;
    int64_t twcc_last_seq; /* unwrapped */
    int twcc_init;
    int64_t twcc_next_base; /* first seq not yet reported */
    uint8_t twcc_fb_count;
    uint64_t last_twcc_ms;

    /* RR */
    int have_transit;
    uint32_t last_transit;
    double jitter_ticks;
    uint32_t lsr;
    uint64_t lsr_recv_us;
    uint64_t last_rr_ms;
    uint64_t expected_prior, received_prior, received_count;

    tailrtc_client_stats_t stats;
};

/* ---------- small helpers ---------- */

static uint16_t rd16(const uint8_t *p) { return (uint16_t)((p[0] << 8) | p[1]); }
static uint32_t rd32(const uint8_t *p) { return ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) | ((uint32_t)p[2] << 8) | p[3]; }
static void wr16(uint8_t *p, uint16_t v) { p[0] = (uint8_t)(v >> 8); p[1] = (uint8_t)v; }
static void wr24(uint8_t *p, uint32_t v) { p[0] = (uint8_t)(v >> 16); p[1] = (uint8_t)(v >> 8); p[2] = (uint8_t)v; }
static void wr32(uint8_t *p, uint32_t v) { p[0] = (uint8_t)(v >> 24); p[1] = (uint8_t)(v >> 16); p[2] = (uint8_t)(v >> 8); p[3] = (uint8_t)v; }

static int random_token(char *out, size_t n)
{
    static const char alphabet[] = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    uint8_t raw[64];
    if (n > sizeof(raw) || tailrtc_random_bytes(raw, n) != 0) return -1;
    for (size_t i = 0; i < n; i++) out[i] = alphabet[raw[i] & 63u];
    out[n] = '\0';
    tailrtc_zeroize(raw, sizeof(raw));
    return 0;
}

static void send_raw(tailrtc_client_t *c, const uint8_t *buf, size_t len, const struct sockaddr_in *to)
{
    (void)tailrtc_os_udp_sendto(c->sock, buf, len, (const struct sockaddr *)to, (socklen_t)sizeof(*to));
}

static void notify_disconnected(tailrtc_client_t *c)
{
    if (c->disconnected) return;
    c->disconnected = 1;
    c->stats.ice_connected = c->stats.dtls_connected = c->stats.sctp_connected = 0;
    memset(c->dc_open, 0, sizeof(c->dc_open));
    atomic_store(&c->stop, 1);
    if (c->cfg.on_disconnected) c->cfg.on_disconnected(c->cfg.user_data);
}

static void send_check(tailrtc_client_t *c, const struct sockaddr_in *to, int use_candidate, uint64_t now_us);

static int dtls_send_cb(void *ctx, const uint8_t *buf, size_t len)
{
    tailrtc_client_t *c = (tailrtc_client_t *)ctx;
    if (!c->has_remote) return -1;
    /* Regular nomination, at no extra round trip: checks carry no USE-CANDIDATE, and until DTLS is
     * up every handshake datagram is preceded by one on the selected path. The host moves its
     * active peer to a nominated path while it has not seen DTLS (tailrtc_transport.c), so both
     * ends agree even when the first request and the first response took different paths.
     * Retransmitted flights repeat the nomination if it was lost. */
    if (!c->dtls_ok) send_check(c, &c->remote, 1, tailrtc_now_us());
    send_raw(c, buf, len, &c->remote);
    return (int)len;
}

static int sctp_send_cb(void *ctx, const uint8_t *buf, size_t len)
{
    tailrtc_client_t *c = (tailrtc_client_t *)ctx;
    if (!c->dtls_ok) return -1;
    return tailrtc_dtls_write_app_data(c->dtls, buf, len);
}

static int dc_index_for_stream(uint16_t stream)
{
    for (int i = 0; i < DC_COUNT; i++) if (k_dc_streams[i] == stream) return i;
    return -1;
}

static void sctp_open_cb(void *ctx, uint16_t stream_id, const char *label)
{
    (void)ctx; (void)stream_id; (void)label; /* the host does not open channels */
}

static void sctp_msg_cb(void *ctx, uint16_t stream_id, uint32_t ppid, const uint8_t *data, size_t len)
{
    tailrtc_client_t *c = (tailrtc_client_t *)ctx;
    int idx = dc_index_for_stream(stream_id);
    if (!c->cfg.on_datachannel_message) return;
    int binary = (ppid == 53u || ppid == 57u);
    c->cfg.on_datachannel_message(c->cfg.user_data, idx >= 0 ? k_dc_labels[idx] : "", data, len, binary);
}

/* ---------- RTCP out ---------- */

static void send_rtcp(tailrtc_client_t *c, uint8_t *pkt, size_t len)
{
    if (!c->srtp || !c->has_remote) return;
    int n = (int)len;
    if (tailrtc_srtp_protect_rtcp(c->srtp, pkt, &n, 1500) == 0) send_raw(c, pkt, (size_t)n, &c->remote);
}

static void send_pli(tailrtc_client_t *c, uint64_t now)
{
    if (!c->media_ssrc || now - c->last_pli_ms < CLIENT_PLI_MIN_MS) return;
    uint8_t p[1500];
    p[0] = 0x81; p[1] = 206; wr16(p + 2, 2);
    wr32(p + 4, c->local_ssrc);
    wr32(p + 8, c->media_ssrc);
    send_rtcp(c, p, 12);
    c->last_pli_ms = now;
    c->pli_requested = 0;
    c->stats.plis_sent++;
}

static void send_rr(tailrtc_client_t *c, uint64_t now_us)
{
    uint8_t p[1500];
    p[0] = 0x81; p[1] = 201; wr16(p + 2, 7);
    wr32(p + 4, c->local_ssrc);
    wr32(p + 8, c->media_ssrc);
    uint32_t ext_max = c->seq_cycles + c->max_seq;
    uint64_t expected = c->seq_init ? (uint64_t)(ext_max - c->base_seq + 1u) : 0;
    uint64_t exp_int = expected - c->expected_prior, rcv_int = c->received_count - c->received_prior;
    c->expected_prior = expected;
    c->received_prior = c->received_count;
    int64_t lost_int = (int64_t)exp_int - (int64_t)rcv_int;
    uint8_t fraction = (exp_int == 0 || lost_int <= 0) ? 0 : (uint8_t)((lost_int << 8) / (int64_t)exp_int);
    int64_t cum = (int64_t)expected - (int64_t)c->received_count;
    if (cum < 0) cum = 0;
    if (cum > 0x7FFFFF) cum = 0x7FFFFF;
    p[12] = fraction;
    wr24(p + 13, (uint32_t)cum);
    wr32(p + 16, ext_max);
    wr32(p + 20, (uint32_t)c->jitter_ticks);
    wr32(p + 24, c->lsr);
    uint32_t dlsr = c->lsr ? (uint32_t)(((now_us - c->lsr_recv_us) * 65536u) / 1000000u) : 0;
    wr32(p + 28, dlsr);
    send_rtcp(c, p, 32);
}

static void send_nacks(tailrtc_client_t *c, uint64_t now)
{
    if (!c->nnack || !c->media_ssrc) return;
    double rtt = c->stats.rtt_ms > 0 ? c->stats.rtt_ms : 50.0;
    uint64_t gap = (uint64_t)(rtt * 1.5) + 5u;
    uint8_t p[1500];
    p[0] = 0x81; p[1] = 205;
    wr32(p + 4, c->local_ssrc);
    wr32(p + 8, c->media_ssrc);
    size_t pos = 12;
    size_t keep = 0;
    int gave_up = 0;
    for (size_t i = 0; i < c->nnack; i++) {
        nack_entry_t e = c->nacks[i];
        if (e.tries >= CLIENT_NACK_MAX_TRIES && now - e.last_ms >= gap) { gave_up = 1; c->stats.packets_lost++; continue; }
        if (e.tries == 0 || now - e.last_ms >= gap) {
            if (pos + 4 <= 12 + 4 * 64) { /* one FCI per seq; at most 64 per packet */
                wr16(p + pos, e.seq); wr16(p + pos + 2, 0);
                pos += 4;
                e.tries++;
                e.last_ms = now;
            }
        }
        c->nacks[keep++] = e;
    }
    c->nnack = keep;
    if (gave_up) c->pli_requested = 1;
    if (pos > 12) {
        wr16(p + 2, (uint16_t)(pos / 4 - 1));
        send_rtcp(c, p, pos);
        c->stats.nacks_sent++;
    }
}

/* draft-holmer-rmcat-transport-wide-cc-extensions-01 feedback, 2-bit status vector chunks. */
static void send_twcc(tailrtc_client_t *c)
{
    if (!c->ntwcc || !c->media_ssrc) return;
    /* insertion sort by seq; arrivals are nearly ordered */
    for (size_t i = 1; i < c->ntwcc; i++) {
        twcc_entry_t e = c->twcc[i];
        size_t j = i;
        while (j > 0 && c->twcc[j - 1].seq > e.seq) { c->twcc[j] = c->twcc[j - 1]; j--; }
        c->twcc[j] = e;
    }
    int64_t base = c->twcc[0].seq;
    int64_t last = c->twcc[c->ntwcc - 1].seq;
    if (last - base + 1 > 0xFFFF) base = last - 0xFFFE;
    uint16_t count = (uint16_t)(last - base + 1);

    uint8_t p[1500];
    p[0] = 0x80 | 15; p[1] = 205;
    wr32(p + 4, c->local_ssrc);
    wr32(p + 8, c->media_ssrc);
    wr16(p + 12, (uint16_t)base);
    wr16(p + 14, count);
    uint64_t ref_us = c->twcc[0].arrival_us;
    uint32_t ref64 = (uint32_t)(ref_us / 64000u);
    wr24(p + 16, ref64 & 0xFFFFFFu);
    p[19] = c->twcc_fb_count++;

    size_t chunks_pos = 20;
    size_t max_chunks = (count + 6u) / 7u;
    size_t deltas_pos = chunks_pos + max_chunks * 2u;
    if (deltas_pos + count * 2u + 4u > sizeof(p)) {
        /* too much at once: drop the oldest half and try next tick */
        size_t drop = c->ntwcc / 2u;
        memmove(c->twcc, c->twcc + drop, (c->ntwcc - drop) * sizeof(twcc_entry_t));
        c->ntwcc -= drop;
        return;
    }
    size_t dpos = deltas_pos;
    int64_t prev_us = (int64_t)ref64 * 64000;
    size_t k = 0;
    uint16_t chunk = 0;
    unsigned in_chunk = 0;
    size_t cpos = chunks_pos;
    for (int64_t s = base; s <= last; s++) {
        unsigned symbol = 0;
        while (k < c->ntwcc && c->twcc[k].seq < s) k++;
        if (k < c->ntwcc && c->twcc[k].seq == s) {
            int64_t delta = ((int64_t)c->twcc[k].arrival_us - prev_us) / 250;
            if (delta >= 0 && delta <= 255) {
                symbol = 1;
                p[dpos++] = (uint8_t)delta;
            } else {
                if (delta < -32768) delta = -32768;
                if (delta > 32767) delta = 32767;
                symbol = 2;
                wr16(p + dpos, (uint16_t)(int16_t)delta);
                dpos += 2;
            }
            prev_us += delta * 250;
            k++;
        }
        chunk |= (uint16_t)(symbol << (12u - 2u * in_chunk));
        if (++in_chunk == 7) {
            wr16(p + cpos, (uint16_t)(0xC000u | chunk));
            cpos += 2; chunk = 0; in_chunk = 0;
        }
    }
    if (in_chunk) { wr16(p + cpos, (uint16_t)(0xC000u | chunk)); cpos += 2; }
    /* chunks were reserved for the worst case; close the gap */
    memmove(p + cpos, p + deltas_pos, dpos - deltas_pos);
    size_t len = cpos + (dpos - deltas_pos);
    size_t pad = (4u - (len & 3u)) & 3u;
    if (pad) {
        memset(p + len, 0, pad);
        len += pad;
        p[len - 1] = (uint8_t)pad;
        p[0] |= 0x20; /* P bit */
    }
    wr16(p + 2, (uint16_t)(len / 4 - 1));
    send_rtcp(c, p, len);
    c->twcc_next_base = last + 1;
    c->ntwcc = 0;
}

/* ---------- RTP / RTCP in ---------- */

static void deliver_frames(tailrtc_client_t *c, uint64_t now)
{
    tailrtc_vdep_frame_t f;
    c->gap_deadline_ms = 0;
    while (!atomic_load(&c->stop)) {
        uint16_t missing = 0;
        int rc = tailrtc_vdep_pop_frame_guarded(c->vdep, &f, c->nnack ? &missing : NULL);
        if (rc == TAILRTC_VDEP_GAP) {
            /* Wait only for the actual hole blocking the next frame. Measure
             * from the first observation, never from the most recent retry.
             * Beyond 130 ms RTT a new keyframe is preferable to queuing more. */
            double rtt = c->stats.rtt_ms;
            if (rtt <= 130.0) {
                for (size_t i = 0; i < c->nnack; i++) {
                    if (c->nacks[i].seq != missing) continue;
                    uint64_t until = c->nacks[i].first_ms + (uint64_t)rtt + CLIENT_REPAIR_QUEUE_MS;
                    if (now < until) c->gap_deadline_ms = until;
                    break;
                }
            }
            if (c->gap_deadline_ms) break;
            rc = tailrtc_vdep_pop_frame(c->vdep, &f);
        }
        if (rc != 1) break;
        if (f.discontinuous) {
            /* A fresh IDR, ring pressure or an expired repair has advanced the
             * playout cursor. Retrying older packets can only cause stale PLIs. */
            size_t keep = 0;
            for (size_t i = 0; i < c->nnack; i++) {
                if ((int16_t)(c->nacks[i].seq - f.first_seq) < 0) c->stats.packets_lost++;
                else c->nacks[keep++] = c->nacks[i];
            }
            c->nnack = keep;
        }
        if (f.discontinuous && !f.is_keyframe) c->waiting_keyframe = 1;
        if (f.is_keyframe) {
            c->waiting_keyframe = 0;
            /* This picture answers every request made while waiting for it. A
             * later loss still surfaces as a discontinuity after this frame.
             * Keep the first PLI: older hosts use it to select their pacing. */
            if (c->stats.plis_sent) c->pli_requested = 0;
        }
        if (c->waiting_keyframe) {
            c->stats.frames_dropped++;
            c->pli_requested = 1;
        } else {
            c->stats.frames_received++;
            if (c->cfg.on_video_frame)
                c->cfg.on_video_frame(c->cfg.user_data, f.codec, f.data, f.len, f.rtp_timestamp, f.is_keyframe);
        }
    }
    if (c->pli_requested) send_pli(c, now);
}

/* 1 when seq is new or a pending NACK is filled; 0 for duplicates and given-up numbers. */
static int track_seq(tailrtc_client_t *c, uint16_t seq, uint64_t now)
{
    c->received_count++;
    if (!c->seq_init) {
        c->seq_init = 1;
        c->max_seq = seq;
        c->base_seq = seq;
        return 1;
    }
    int16_t diff = (int16_t)(seq - c->max_seq);
    if (diff > 0) {
        if (diff > 1) {
            if ((size_t)diff - 1 + c->nnack > CLIENT_MAX_NACK) {
                c->stats.packets_lost += (uint64_t)(diff - 1) + c->nnack;
                c->nnack = 0;
                c->pli_requested = 1; /* burst too large to repair */
            } else {
                for (uint16_t s = (uint16_t)(c->max_seq + 1); s != seq; s++) {
                    c->nacks[c->nnack++] = (nack_entry_t){ s, 0, now, now };
                    c->nack_due = 1;
                }
            }
        }
        if (seq < c->max_seq) c->seq_cycles += 0x10000u;
        c->max_seq = seq;
        return 1;
    }
    for (size_t i = 0; i < c->nnack; i++) {
        if (c->nacks[i].seq == seq) { c->nacks[i] = c->nacks[--c->nnack]; return 1; }
    }
    return 0;
}

static int nack_pending(const tailrtc_client_t *c, uint16_t seq)
{
    for (size_t i = 0; i < c->nnack; i++) if (c->nacks[i].seq == seq) return 1;
    return 0;
}

static void count_video(tailrtc_client_t *c, int fresh, size_t payload)
{
    if (!fresh) return;
    c->stats.video_packets_received++;
    c->stats.video_bytes_received += payload;
}

static void record_twcc(tailrtc_client_t *c, uint16_t wire_seq, uint64_t now_us)
{
    int64_t seq;
    if (!c->twcc_init) {
        c->twcc_init = 1;
        seq = wire_seq;
        c->twcc_next_base = seq;
    } else {
        seq = c->twcc_last_seq + (int16_t)(wire_seq - (uint16_t)c->twcc_last_seq);
    }
    if (seq > c->twcc_last_seq || c->ntwcc == 0) c->twcc_last_seq = seq;
    if (seq < c->twcc_next_base) return; /* already reported */
    if (c->ntwcc == CLIENT_TWCC_CAP) send_twcc(c);
    if (c->ntwcc < CLIENT_TWCC_CAP) c->twcc[c->ntwcc++] = (twcc_entry_t){ seq, now_us };
}

/* Arrival and RTP timestamps have unrelated origins. Difference the transit
 * times modulo 2^32, in the video clock, before converting to milliseconds. */
static void record_video_jitter(tailrtc_client_t *c, uint32_t timestamp, uint64_t arrival_us)
{
    uint32_t transit = (uint32_t)(arrival_us * 9u / 100u) - timestamp;
    if (c->have_transit) {
        int64_t change = (int32_t)(transit - c->last_transit);
        if (change < 0) change = -change;
        c->jitter_ticks += ((double)change - c->jitter_ticks) / 16.0;
        c->stats.video_jitter_ms = c->jitter_ticks / 90.0;
        c->stats.video_jitter_valid = 1;
    }
    c->last_transit = transit;
    c->have_transit = 1;
}

static void handle_rtp(tailrtc_client_t *c, uint8_t *pkt, size_t len, uint64_t now)
{
    int n = (int)len;
    if (!c->srtp || tailrtc_srtp_unprotect_rtp(c->srtp, pkt, &n) != 0 || n < 12) return;
    c->last_rx_ms = now;
    len = (size_t)n;
    c->stats.packets_received++;
    c->stats.bytes_received += len;
    uint8_t pt = pkt[1] & 0x7F;
    uint16_t seq = rd16(pkt + 2);
    uint32_t ssrc = rd32(pkt + 8);
    size_t hdr = 12u + 4u * (pkt[0] & 0x0F);
    if (hdr > len) return;
    if (pkt[0] & 0x10) {
        if (hdr + 4 > len) return;
        uint16_t profile = rd16(pkt + hdr);
        size_t ext_len = 4u * rd16(pkt + hdr + 2);
        size_t ext = hdr + 4;
        if (ext + ext_len > len) return;
        if (profile == 0xBEDE && c->ans.twcc_ext_id) {
            for (size_t i = ext; i < ext + ext_len;) {
                uint8_t b = pkt[i];
                if (b == 0) { i++; continue; }
                uint8_t id = b >> 4, l = (uint8_t)((b & 0x0F) + 1);
                if (id == 15) break;
                if (id == c->ans.twcc_ext_id && l == 2 && i + 3 <= ext + ext_len) {
                    record_twcc(c, rd16(pkt + i + 1), tailrtc_now_us());
                }
                i += 1u + l;
            }
        }
        hdr = ext + ext_len;
    }
    size_t end = len;
    if (pkt[0] & 0x20) {
        uint8_t pad = pkt[len - 1];
        if (pad == 0 || pad > len - hdr) return;
        end -= pad;
    }

    if (c->audio_pt && pt == c->audio_pt) {
        if (end > hdr && ssrc && ssrc != c->media_ssrc && c->audio_ssrc != ssrc) {
            c->audio_ssrc = ssrc;
            c->stats.audio_clock = (tailrtc_clock_t){0};
        }
        c->stats.audio_packets_received++;
        if (c->cfg.on_audio_packet && end > hdr)
            c->cfg.on_audio_packet(c->cfg.user_data, pkt + hdr, end - hdr, seq, rd32(pkt + 4));
        return;
    }
    if (c->ans.rtx_pt && pt == c->ans.rtx_pt) {
        if (end <= hdr + 2) return; /* padding-only probe */
        if (c->rtx_ssrc && ssrc != c->rtx_ssrc) return;
        uint16_t osn = rd16(pkt + hdr);
        /* RTX only repairs: a number we are still NACKing. Anything else (duplicate, given up,
         * ahead of max_seq) is dropped so it cannot move the sequence state. */
        if (!nack_pending(c, osn)) return;
        /* rebuild as the original packet in place: header without extension, shifted payload */
        uint8_t orig[1600];
        size_t plen = end - hdr - 2;
        if (12 + plen > sizeof(orig)) return;
        memcpy(orig, pkt, 12);
        orig[0] &= 0xC0; /* drop P, X, CC */
        orig[1] = (uint8_t)((pkt[1] & 0x80) | c->ans.video_pt);
        wr16(orig + 2, osn);
        wr32(orig + 8, c->media_ssrc ? c->media_ssrc : ssrc);
        memcpy(orig + 12, pkt + hdr + 2, plen);
        count_video(c, track_seq(c, osn, now), plen);
        (void)tailrtc_vdep_push_rtp(c->vdep, orig, 12 + plen);
        deliver_frames(c, now);
        return;
    }
    if (pt != c->ans.video_pt) return;
    if (!ssrc || (c->media_ssrc && ssrc != c->media_ssrc) || end == hdr) return;
    if (!c->media_ssrc) c->media_ssrc = ssrc;
    int fresh = track_seq(c, seq, now);
    if (fresh) record_video_jitter(c, rd32(pkt + 4), tailrtc_now_us());
    count_video(c, fresh, end - hdr);
    if (end < len) pkt[0] &= (uint8_t)~0x20; /* depacketizer sees the trimmed packet */
    (void)tailrtc_vdep_push_rtp(c->vdep, pkt, end);
    deliver_frames(c, now);
}

/* Sender reports: only from an SRTCP-authenticated compound packet that parses
 * completely, only for the known video/audio SSRCs, NTP strictly increasing.
 * The RR's LSR/DLSR follow the video SR only. */
static int update_reports(tailrtc_client_t *c, const uint8_t *p, size_t len, uint64_t now_us)
{
    tailrtc_clock_t video = c->stats.video_clock, audio = c->stats.audio_clock;
    if (!len) return -1;
    while (len) {
        if (len < 4 || p[0] >> 6 != 2) return -1;
        size_t size = 4u * (rd16(p + 2) + 1u);
        if (size > len) return -1;
        size_t body = size;
        if (p[0] & 0x20) {
            size_t pad = p[size - 1];
            if (size != len || !pad || pad % 4 || pad > size - 4) return -1;
            body -= pad;
        }
        unsigned rc = p[0] & 31;
        if (p[1] == 201 && body < 8u + 24u * rc) return -1;
        if (p[1] == 200) {
            if (body < 28u + 24u * rc) return -1;
            uint32_t ssrc = rd32(p + 4);
            uint64_t ntp = ((uint64_t)rd32(p + 8) << 32) | rd32(p + 12);
            tailrtc_clock_t *dst = ssrc == c->media_ssrc ? &video :
                                  ssrc == c->audio_ssrc ? &audio : NULL;
            if (dst && ssrc && ntp && c->media_ssrc != c->audio_ssrc &&
                (!dst->ntp || (ntp != dst->ntp && ntp - dst->ntp < (UINT64_C(1) << 63)))) {
                *dst = (tailrtc_clock_t){ .ntp = ntp, .rtp = rd32(p + 16), .received_us = now_us,
                                          .ssrc = ssrc, .count = dst->count + 1 };
            }
        }
        p += size;
        len -= size;
    }
    if (video.count != c->stats.video_clock.count) {
        c->lsr = (uint32_t)(video.ntp >> 16);
        c->lsr_recv_us = now_us;
    }
    c->stats.video_clock = video;
    c->stats.audio_clock = audio;
    return 0;
}

static void handle_rtcp(tailrtc_client_t *c, uint8_t *pkt, size_t len, uint64_t now)
{
    int n = (int)len;
    if (!c->srtp || tailrtc_srtp_unprotect_rtcp(c->srtp, pkt, &n) != 0 || n <= 0) return;
    c->last_rx_ms = now;
    (void)update_reports(c, pkt, (size_t)n, tailrtc_now_us());
}

/* ---------- ICE ---------- */

static tailrtc_client_path_t classify_path(const struct sockaddr_in *a)
{
    uint32_t ip = ntohl(a->sin_addr.s_addr);
    if ((ip >> 24) == 127u) return TAILRTC_PATH_LOOPBACK;
    if ((ip & 0xFFC00000u) == 0x64400000u) return TAILRTC_PATH_TAILNET;
    if ((ip >> 24) == 10u || (ip & 0xFFF00000u) == 0xAC100000u ||
        (ip & 0xFFFF0000u) == 0xC0A80000u || (ip & 0xFFFF0000u) == 0xA9FE0000u) return TAILRTC_PATH_LAN;
    return TAILRTC_PATH_IPV4;
}

static void send_check(tailrtc_client_t *c, const struct sockaddr_in *to, int use_candidate, uint64_t now_us)
{
    tailrtc_stun_tx_t tx;
    memset(&tx, 0, sizeof(tx));
    if (tailrtc_random_bytes(tx.id, sizeof(tx.id)) != 0) return; /* never reuse or zero a transaction id */
    uint8_t buf[512];
    int n = tailrtc_stun_build_binding_request_ex(c->ans.remote_ufrag, c->lufrag, c->ans.remote_pwd,
                                                  c->tiebreaker, 1, use_candidate, tx.id, buf, sizeof(buf));
    if (n <= 0) return;
    memcpy(&tx.dest, to, sizeof(*to));
    tx.sent_us = now_us;
    if (c->ntx == sizeof(c->txs) / sizeof(c->txs[0])) {
        memmove(c->txs, c->txs + 1, (c->ntx - 1) * sizeof(c->txs[0]));
        c->ntx--;
    }
    c->txs[c->ntx++] = tx;
    send_raw(c, buf, (size_t)n, to);
}

static void handle_stun(tailrtc_client_t *c, const uint8_t *pkt, size_t len, const struct sockaddr_in *from, uint64_t now)
{
    uint8_t resp[512];
    int is_req = 0, use_cand = 0, is_resp = 0, idx = -1, err = 0;
    int rlen = tailrtc_stun_handle_packet(pkt, len, (const struct sockaddr *)from, c->lufrag, c->lpwd,
                                          c->ans.remote_ufrag, c->ans.remote_pwd, c->txs, c->ntx,
                                          resp, sizeof(resp), &is_req, &use_cand, &is_resp, &idx, &err);
    if (is_req && rlen > 0) {
        send_raw(c, resp, (size_t)rlen, from);
        if (!c->has_remote) { c->remote = *from; c->has_remote = 1; }
        if (c->stats.ice_connected && from->sin_addr.s_addr == c->remote.sin_addr.s_addr &&
            from->sin_port == c->remote.sin_port) c->last_rx_ms = now;
    }
    if (is_resp && idx >= 0 && idx < (int)c->ntx) {
        uint64_t elapsed = tailrtc_now_us() - c->txs[idx].sent_us;
        c->txs[idx] = c->txs[--c->ntx];
        /* A late reply from a losing candidate must not skew this path's RTT. */
        if (elapsed > CLIENT_CONSENT_MS * 1000u ||
            (c->stats.ice_connected && (from->sin_addr.s_addr != c->remote.sin_addr.s_addr ||
                                        from->sin_port != c->remote.sin_port))) return;
        double rtt = (double)elapsed / 1000.0;
        c->stats.rtt_ms = c->stats.rtt_ms > 0 ? c->stats.rtt_ms * 0.8 + rtt * 0.2 : rtt;
        if (!c->stats.ice_connected) {
            c->remote = *from;
            c->has_remote = 1;
            c->stats.ice_connected = 1;
            c->stats.path = classify_path(from);
        }
        c->last_consent_ms = c->last_rx_ms = now;
    }
}

/* ---------- DTLS / SCTP ---------- */

static void open_channels(tailrtc_client_t *c, uint64_t now)
{
    for (int i = 0; i < DC_COUNT; i++) {
        if (c->dc_open[i]) continue;
        const char *label = k_dc_labels[i];
        size_t llen = strlen(label);
        uint8_t msg[64];
        msg[0] = 0x03; /* DATA_CHANNEL_OPEN */
        msg[1] = 0x00; /* reliable ordered: TailRTC SCTP has no partial reliability on send */
        wr16(msg + 2, 0);
        wr32(msg + 4, 0);
        wr16(msg + 8, (uint16_t)llen);
        wr16(msg + 10, 0);
        memcpy(msg + 12, label, llen);
        if (tailrtc_sctp_send_message(c->sctp, k_dc_streams[i], 50u, msg, 12 + llen, now) < 0) return;
        c->dc_open[i] = 1;
        /* WebRTC allows sending right after OPEN; ordering on the stream keeps it after OPEN. */
        if (c->cfg.on_datachannel_open) c->cfg.on_datachannel_open(c->cfg.user_data, label);
    }
}

static void on_keys(tailrtc_client_t *c, const tailrtc_srtp_keys_t *keys, uint64_t now)
{
    c->srtp = tailrtc_srtp_create(keys);
    if (!c->srtp) { notify_disconnected(c); return; }
    c->dtls_ok = 1;
    c->dtls_ok_ms = c->last_rx_ms = now;
    c->stats.dtls_connected = 1;
    c->waiting_keyframe = 1;
    /* An unsolicited PLI also tells older hosts to switch to impaired-path
     * pacing. The native viewer already requests an IDR on the input channel. */
    c->pli_requested = !c->cfg.defer_initial_pli || !c->ans.has_application;
    if (c->ans.has_application) {
        tailrtc_sctp_config_t sc;
        memset(&sc, 0, sizeof(sc));
        sc.local_port = CLIENT_SCTP_PORT;
        sc.remote_port = c->ans.sctp_port ? c->ans.sctp_port : CLIENT_SCTP_PORT;
        sc.is_client = 1;
        sc.cb_ctx = c;
        sc.send_cb = sctp_send_cb;
        sc.on_dc_open = sctp_open_cb;
        sc.on_dc_message = sctp_msg_cb;
        c->sctp = tailrtc_sctp_create(&sc);
        if (!c->sctp) { notify_disconnected(c); return; }
        tailrtc_sctp_start(c->sctp, now);
    }
    if (c->cfg.on_connected) c->cfg.on_connected(c->cfg.user_data);
}

static void drain_app_data(tailrtc_client_t *c, uint64_t now)
{
    uint8_t buf[1600];
    for (;;) {
        int n = tailrtc_dtls_read_app_data(c->dtls, buf, sizeof(buf));
        if (n > 0) {
            c->last_rx_ms = now;
            if (c->sctp) (void)tailrtc_sctp_feed_packet(c->sctp, buf, (size_t)n, now);
            continue;
        }
        if (n < 0) notify_disconnected(c);
        break;
    }
}

static void handle_dtls(tailrtc_client_t *c, const uint8_t *pkt, size_t len, uint64_t now)
{
    if (!c->dtls_started) return;
    tailrtc_srtp_keys_t keys;
    memset(&keys, 0, sizeof(keys));
    int r = tailrtc_dtls_feed_packet(c->dtls, pkt, len, &keys);
    if (r < 0) { notify_disconnected(c); return; }
    if (r == 1 && !c->dtls_ok) on_keys(c, &keys, now);
    if (c->dtls_ok && tailrtc_dtls_has_pending_rx(c->dtls)) drain_app_data(c, now);
}

/* ---------- I/O thread ---------- */

static void tick(tailrtc_client_t *c, uint64_t now)
{
    uint64_t now_us = tailrtc_now_us();
    if (!c->stats.ice_connected) {
        if (now - c->ice_start_ms > CLIENT_ICE_TIMEOUT_MS) { notify_disconnected(c); return; }
        uint64_t interval = c->checks_sent < 50 ? 100u : 500u;
        if (now - c->last_check_ms >= interval) {
            for (size_t i = 0; i < c->ncands; i++) send_check(c, &c->cands[i], 0, now_us);
            if (c->has_remote) send_check(c, &c->remote, 0, now_us);
            c->last_check_ms = now;
            c->checks_sent++;
        }
        return;
    }
    if (!c->dtls_started) {
        c->dtls_started = 1;
        c->dtls_start_ms = now;
        c->last_rx_ms = now;
        if (tailrtc_dtls_start(c->dtls, 0, c->ans.remote_fingerprint, dtls_send_cb, c) != 0) {
            notify_disconnected(c);
            return;
        }
    }
    if (!c->dtls_ok) {
        tailrtc_srtp_keys_t keys;
        memset(&keys, 0, sizeof(keys));
        int r = tailrtc_dtls_tick(c->dtls, &keys);
        if (r < 0) { notify_disconnected(c); return; }
        if (r == 1) on_keys(c, &keys, now);
        if (!c->dtls_ok && now - c->dtls_start_ms > CLIENT_DTLS_TIMEOUT_MS) { notify_disconnected(c); return; }
        if (!c->dtls_ok) return;
    }
    if (now - c->last_rx_ms > CLIENT_IDLE_TIMEOUT_MS) { notify_disconnected(c); return; }
    if (now - c->last_consent_ms >= CLIENT_CONSENT_MS) {
        send_check(c, &c->remote, 0, now_us);
        c->last_consent_ms = now;
    }
    if (c->ans.has_application) {
        /* No partial service: input is part of the session. A data channel that never comes up,
         * or an association the host aborted or shut down, ends the session; the owner reconnects. */
        if (c->sctp) tailrtc_sctp_tick(c->sctp, now);
        int up = c->sctp && tailrtc_sctp_is_established(c->sctp);
        if (up) {
            c->sctp_was_up = 1;
            c->stats.sctp_connected = 1;
            open_channels(c, now);
        } else if (c->sctp_was_up || now - c->dtls_ok_ms > CLIENT_SCTP_TIMEOUT_MS) {
            notify_disconnected(c);
            return;
        }
    }
    (void)tailrtc_dtls_flush_tx(c->dtls);
    if (c->nack_due || now - c->last_nack_ms >= 10u) {
        c->nack_due = 0;
        send_nacks(c, now);
        c->last_nack_ms = now;
    }
    if (c->gap_deadline_ms && (now >= c->gap_deadline_ms || !c->nnack)) deliver_frames(c, now);
    uint64_t since = c->stats.plis_sent ? c->last_pli_ms : c->dtls_ok_ms;
    if (c->pli_requested || (c->waiting_keyframe && now >= since && now - since >= CLIENT_PLI_RETRY_MS)) send_pli(c, now);
    if (now - c->last_twcc_ms >= CLIENT_TWCC_MS) { send_twcc(c); c->last_twcc_ms = now; }
    if (now - c->last_rr_ms >= CLIENT_RR_MS && c->media_ssrc) { send_rr(c, now_us); c->last_rr_ms = now; }
}

static void io_thread(void *arg)
{
    tailrtc_client_t *c = (tailrtc_client_t *)arg;
    uint8_t buf[2048];
    tailrtc_os_rmutex_lock(&c->lock);
    c->ice_start_ms = tailrtc_now_ms();
    tailrtc_os_rmutex_unlock(&c->lock);
    while (!atomic_load(&c->stop)) {
        /* Wake for transport feedback and shutdown even on a silent path. */
        int ready = tailrtc_os_wait_sock(c->sock, 5);
        tailrtc_os_rmutex_lock(&c->lock);
        if (ready < 0 && !atomic_load(&c->stop)) notify_disconnected(c);
        for (int burst = 0; ready > 0 && burst < 256 && !atomic_load(&c->stop); burst++) {
            struct sockaddr_in from;
            socklen_t flen = sizeof(from);
            ssize_t n = tailrtc_recvfrom(c->sock, buf, sizeof(buf), 0, (struct sockaddr *)&from, &flen);
            if (n < 0) {
                tailrtc_os_rx_status_t error = tailrtc_os_classify_rx_error();
                if (error == TAILRTC_OS_RX_RETRY) continue;
                if (error == TAILRTC_OS_RX_ERROR) notify_disconnected(c);
                break;
            }
            if (n == 0) continue;
            uint64_t now = tailrtc_now_ms();
            /* after selection only the chosen address may talk to us */
            if (c->stats.ice_connected && (from.sin_addr.s_addr != c->remote.sin_addr.s_addr ||
                                           from.sin_port != c->remote.sin_port)) {
                if (tailrtc_demux_packet(buf, (size_t)n) == TAILRTC_PKT_STUN) handle_stun(c, buf, (size_t)n, &from, now);
                continue;
            }
            /* Refresh the idle timeout only in the protocol handlers after
             * validation, never on an arbitrary datagram from the same port. */
            switch (tailrtc_demux_packet(buf, (size_t)n)) {
            case TAILRTC_PKT_STUN: handle_stun(c, buf, (size_t)n, &from, now); break;
            case TAILRTC_PKT_DTLS: handle_dtls(c, buf, (size_t)n, now); break;
            case TAILRTC_PKT_RTP: handle_rtp(c, buf, (size_t)n, now); break;
            case TAILRTC_PKT_RTCP: handle_rtcp(c, buf, (size_t)n, now); break;
            default: break;
            }
        }
        if (!atomic_load(&c->stop)) tick(c, tailrtc_now_ms());
        tailrtc_os_rmutex_unlock(&c->lock);
    }
}

/* ---------- public API ---------- */

tailrtc_client_t *tailrtc_client_create(const tailrtc_client_config_t *config)
{
    if (tailrtc_srtp_global_init() != 0) return NULL;
    tailrtc_client_t *c = (tailrtc_client_t *)calloc(1, sizeof(*c));
    if (!c) return NULL;
    if (config) c->cfg = *config;
    c->sock = TAILRTC_INVALID_SOCK;
    atomic_init(&c->stop, 0);
    if (tailrtc_os_rmutex_init(&c->lock) != 0 ||
        tailrtc_os_udp_open_v4(&c->sock, &c->local_port, 4 * 1024 * 1024) != 0) {
        tailrtc_client_destroy(c);
        return NULL;
    }
    /* ICE credentials and identifiers must be random: no session on RNG failure. */
    if (random_token(c->lufrag, 16) != 0 || random_token(c->lpwd, 32) != 0 ||
        tailrtc_random_bytes((uint8_t *)&c->tiebreaker, sizeof(c->tiebreaker)) != 0 ||
        tailrtc_random_bytes((uint8_t *)&c->local_ssrc, sizeof(c->local_ssrc)) != 0) {
        tailrtc_client_destroy(c);
        return NULL;
    }
    c->dtls = tailrtc_dtls_create();
    if (!c->dtls) { tailrtc_client_destroy(c); return NULL; }
    return c;
}

void tailrtc_client_destroy(tailrtc_client_t *c)
{
    if (!c) return;
    atomic_store(&c->stop, 1);
    /* Misuse from a callback: stop only. The owner's later destroy joins and frees. */
    if (tailrtc_os_thread_is_current(&c->thread)) return;
    /* A failed join gives no ownership of the thread's data. Never free it underneath it. */
    if (tailrtc_os_thread_join(&c->thread) != 0) return;
    if (c->dtls_ok) (void)tailrtc_dtls_send_close_notify(c->dtls);
    if (c->sctp) tailrtc_sctp_destroy(c->sctp);
    if (c->srtp) tailrtc_srtp_destroy(c->srtp);
    if (c->dtls) tailrtc_dtls_destroy(c->dtls);
    if (c->vdep) tailrtc_vdep_destroy(c->vdep);
    if (tailrtc_sock_is_valid(c->sock)) tailrtc_sock_close(c->sock);
    tailrtc_os_rmutex_destroy(&c->lock);
    tailrtc_zeroize(c, sizeof(*c));
    free(c);
}

int tailrtc_client_create_offer(tailrtc_client_t *c, const char *preferred_codec, int audio,
                                const char *local_ip, char *out, size_t cap)
{
    if (!c || !out || !cap) return -1;
    int h265_first = preferred_codec && (strcmp(preferred_codec, "H265") == 0 || strcmp(preferred_codec, "HEVC") == 0);
    const char *fp = tailrtc_dtls_fingerprint(c->dtls);
    if (!fp) return -1;
    char cand[160] = "";
    struct in_addr ip;
    if (local_ip && inet_pton(AF_INET, local_ip, &ip) == 1) {
        snprintf(cand, sizeof(cand), "a=candidate:1 1 udp 2130706431 %s %u typ host\r\n", local_ip, c->local_port);
    }
    char common[512];
    snprintf(common, sizeof(common),
             "c=IN IP4 0.0.0.0\r\na=rtcp:9 IN IP4 0.0.0.0\r\n"
             "a=ice-ufrag:%s\r\na=ice-pwd:%s\r\na=ice-options:trickle\r\n"
             "a=fingerprint:sha-256 %s\r\na=setup:actpass\r\n",
             c->lufrag, c->lpwd, fp);
    /* PT 96/97 = H.265 + RTX, 98/99 = H.264 High + RTX, 100/101 = H.264 Constrained Baseline + RTX */
    const char *h265 =
        "a=rtpmap:96 H265/90000\r\na=rtcp-fb:96 nack\r\na=rtcp-fb:96 nack pli\r\na=rtcp-fb:96 ccm fir\r\n"
        "a=rtcp-fb:96 transport-cc\r\na=fmtp:96 level-id=153;profile-id=1;tier-flag=0;tx-mode=SRST\r\n"
        "a=rtpmap:97 rtx/90000\r\na=fmtp:97 apt=96\r\n";
    const char *h264 =
        "a=rtpmap:98 H264/90000\r\na=rtcp-fb:98 nack\r\na=rtcp-fb:98 nack pli\r\na=rtcp-fb:98 ccm fir\r\n"
        "a=rtcp-fb:98 transport-cc\r\na=fmtp:98 level-asymmetry-allowed=1;packetization-mode=1;profile-level-id=640c34\r\n"
        "a=rtpmap:99 rtx/90000\r\na=fmtp:99 apt=98\r\n"
        "a=rtpmap:100 H264/90000\r\na=rtcp-fb:100 nack\r\na=rtcp-fb:100 nack pli\r\na=rtcp-fb:100 ccm fir\r\n"
        "a=rtcp-fb:100 transport-cc\r\na=fmtp:100 level-asymmetry-allowed=1;packetization-mode=1;profile-level-id=42e01f\r\n"
        "a=rtpmap:101 rtx/90000\r\na=fmtp:101 apt=100\r\n";
    int n = snprintf(out, cap,
        "v=0\r\no=- %llu 2 IN IP4 127.0.0.1\r\ns=-\r\nt=0 0\r\n"
        "a=group:BUNDLE 0%s 2\r\na=msid-semantic: WMS\r\n"
        "m=video 9 UDP/TLS/RTP/SAVPF %s\r\n%s%s"
        "a=mid:0\r\na=extmap:3 http://www.ietf.org/id/draft-holmer-rmcat-transport-wide-cc-extensions-01\r\n"
        "a=extmap:12 http://www.webrtc.org/experiments/rtp-hdrext/playout-delay\r\n"
        "a=recvonly\r\na=rtcp-mux\r\na=rtcp-rsize\r\n%s%s"
        "%s%s%s%s"
        "m=application 9 UDP/DTLS/SCTP webrtc-datachannel\r\n%sa=mid:2\r\na=sctp-port:%u\r\na=max-message-size:262144\r\n",
        (unsigned long long)(c->tiebreaker & 0x7FFFFFFFFFFFull),
        audio ? " 1" : "",
        h265_first ? "96 97 98 99 100 101" : "98 99 100 101 96 97",
        common, cand,
        h265_first ? h265 : h264, h265_first ? h264 : h265,
        audio ? "m=audio 9 UDP/TLS/RTP/SAVPF 111\r\n" : "", audio ? common : "",
        audio ? "a=mid:1\r\na=extmap:3 http://www.ietf.org/id/draft-holmer-rmcat-transport-wide-cc-extensions-01\r\n"
                "a=recvonly\r\na=rtcp-mux\r\na=rtpmap:111 opus/48000/2\r\na=rtcp-fb:111 transport-cc\r\n"
                "a=fmtp:111 minptime=10;useinbandfec=1;stereo=1\r\n" : "",
        "",
        common, CLIENT_SCTP_PORT);
    if (n < 0 || (size_t)n >= cap) return -1;
    return n;
}

/* Strict decimal SSRC: 1-10 digits, no sign or spaces, <= UINT32_MAX. Returns the digits
 * consumed, 0 if invalid. Not sscanf: %lu accepts "-3" and overflows a 32-bit long (Windows). */
static size_t parse_ssrc(const char *s, uint32_t *out)
{
    uint64_t v = 0;
    size_t n = 0;
    while (s[n] >= '0' && s[n] <= '9') {
        if (++n > 10) return 0;
        v = v * 10u + (uint64_t)(s[n - 1] - '0');
    }
    if (!n || v > UINT32_MAX) return 0;
    *out = (uint32_t)v;
    return n;
}

/* Video SSRC from the video m-section only. With RTX the host writes
 * "a=ssrc-group:FID <video> <rtx>"; without RTX only "a=ssrc:<video> ...". Audio and RTX SSRCs
 * are never returned. 0 if absent or malformed. *rtx gets the FID's RTX SSRC, 0 without FID. */
static uint32_t answer_ssrcs(const char *sdp, uint32_t *rtx_out)
{
    *rtx_out = 0;
    if (!sdp) return 0;
    const char *start = NULL;
    for (const char *p = sdp; p && *p;) {
        if (strncmp(p, "m=video ", 8) == 0) { start = p; break; }
        p = strchr(p, '\n');
        if (p) p++;
    }
    if (!start) return 0;
    const char *end = start + strlen(start);
    for (const char *p = strchr(start, '\n'); p; p = strchr(p + 1, '\n')) {
        if (strncmp(p + 1, "m=", 2) == 0) { end = p + 1; break; }
    }
    static const char fid[] = "a=ssrc-group:FID ", one[] = "a=ssrc:";
    uint32_t first_ssrc = 0;
    for (const char *line = start; line < end;) {
        const char *eol = memchr(line, '\n', (size_t)(end - line));
        size_t n = eol ? (size_t)(eol - line) : (size_t)(end - line);
        char buf[128];
        if (n >= sizeof(buf)) n = sizeof(buf) - 1;
        memcpy(buf, line, n);
        buf[n] = '\0';
        line = eol ? eol + 1 : end;
        uint32_t v = 0, rtx = 0;
        size_t k;
        /* A valid FID has exactly two distinct non-zero SSRCs: "<video> <rtx>", then end of line. */
        if (strncmp(buf, fid, sizeof(fid) - 1) == 0) {
            const char *q = buf + sizeof(fid) - 1;
            if ((k = parse_ssrc(q, &v)) && q[k] == ' ' && (k = parse_ssrc(q += k + 1, &rtx)) &&
                (q[k] == '\0' || (q[k] == '\r' && q[k + 1] == '\0')) && v && rtx && v != rtx) {
                *rtx_out = rtx;
                return v;
            }
            continue;
        }
        if (!first_ssrc && strncmp(buf, one, sizeof(one) - 1) == 0 &&
            (k = parse_ssrc(buf + sizeof(one) - 1, &v)) && buf[sizeof(one) - 1 + k] == ' ' && v)
            first_ssrc = v;
    }
    return first_ssrc;
}

uint32_t tailrtc_client_answer_video_ssrc(const char *sdp)
{
    uint32_t rtx;
    return answer_ssrcs(sdp, &rtx);
}

int tailrtc_client_apply_answer(tailrtc_client_t *c, const char *sdp)
{
    if (!c || !sdp) return -1;
    tailrtc_os_rmutex_lock(&c->lock);
    int rc = -1;
    if (c->answered) goto out;
    /* The offer parser reads every field we need from an answer; it picks the single answered codec. */
    if (tailrtc_sdp_parse_offer(sdp, &c->ans) != 0) goto out;
    if (c->ans.remote_setup == TAILRTC_SETUP_ACTIVE) goto out; /* we only implement the DTLS client role */
    if (c->ans.audio_mline_idx >= 0) c->audio_pt = c->ans.audio_pt;
    /* The video SSRC must be known before the first RTP packet: the first PLI is what makes the
     * host send its first keyframe. */
    c->media_ssrc = answer_ssrcs(sdp, &c->rtx_ssrc);
    for (size_t i = 0; i < c->ans.candidate_count && c->ncands < TAILRTC_MAX_CANDIDATES; i++) {
        struct sockaddr_in a;
        memset(&a, 0, sizeof(a));
        a.sin_family = AF_INET;
        a.sin_port = htons(c->ans.candidates[i].port);
        if (inet_pton(AF_INET, c->ans.candidates[i].ip, &a.sin_addr) == 1 && a.sin_port) c->cands[c->ncands++] = a;
    }
    if (!c->ncands) goto out;
    tailrtc_vdep_config_t vc;
    memset(&vc, 0, sizeof(vc));
    vc.codec = c->ans.video_codec;
    vc.expected_pt = c->ans.video_pt;
    vc.max_frame_bytes = TAILRTC_VDEP_HARD_MAX_FRAME_BYTES;
    vc.max_packets = TAILRTC_VDEP_HARD_MAX_PACKETS;
    c->vdep = tailrtc_vdep_create(&vc);
    if (!c->vdep) goto out;
    c->stats.codec = c->ans.video_codec;
    if (tailrtc_os_thread_start(&c->thread, io_thread, c) != 0) goto out;
    c->answered = 1;
    rc = 0;
out:
    if (rc != 0 && !c->answered) { /* failed negotiation: leave nothing behind for a retry */
        if (c->vdep) tailrtc_vdep_destroy(c->vdep);
        c->vdep = NULL;
        c->ncands = 0;
        c->audio_pt = 0;
        c->media_ssrc = c->rtx_ssrc = 0;
    }
    tailrtc_os_rmutex_unlock(&c->lock);
    return rc;
}

int tailrtc_client_send(tailrtc_client_t *c, const char *label, const uint8_t *data, size_t len, int is_binary)
{
    if (!c || !label || (!data && len)) return -1;
    tailrtc_os_rmutex_lock(&c->lock);
    int rc = -1;
    for (int i = 0; i < DC_COUNT && !atomic_load(&c->stop); i++) {
        if (strcmp(label, k_dc_labels[i]) != 0 || !c->dc_open[i] || !c->sctp) continue;
        uint32_t ppid = is_binary ? (len ? 53u : 57u) : (len ? 51u : 56u);
        static const uint8_t zero = 0;
        rc = tailrtc_sctp_send_message(c->sctp, k_dc_streams[i], ppid, len ? data : &zero, len ? len : 1u,
                                       tailrtc_now_ms()) < 0 ? -1 : 0;
        if (rc == 0) (void)tailrtc_dtls_flush_tx(c->dtls);
    }
    tailrtc_os_rmutex_unlock(&c->lock);
    return rc;
}

int tailrtc_client_send_droppable(tailrtc_client_t *c, const uint8_t *data, size_t len)
{
    if (!c) return -1;
    tailrtc_os_rmutex_lock(&c->lock);
    int rc = -1;
    if (!atomic_load(&c->stop) && c->dc_open[DC_MOUSE] && c->sctp) {
        rc = tailrtc_sctp_send_droppable(c->sctp, k_dc_streams[DC_MOUSE], data, len, tailrtc_now_ms()) < 0 ? -1 : 0;
        if (rc == 0) (void)tailrtc_dtls_flush_tx(c->dtls);
    }
    tailrtc_os_rmutex_unlock(&c->lock);
    return rc;
}

void tailrtc_client_request_keyframe(tailrtc_client_t *c)
{
    if (!c) return;
    tailrtc_os_rmutex_lock(&c->lock);
    c->waiting_keyframe = 1;
    c->pli_requested = 1;
    tailrtc_os_rmutex_unlock(&c->lock);
}

void tailrtc_client_get_stats(tailrtc_client_t *c, tailrtc_client_stats_t *out)
{
    if (!c || !out) return;
    tailrtc_os_rmutex_lock(&c->lock);
    *out = c->stats;
    tailrtc_os_rmutex_unlock(&c->lock);
}

uint16_t tailrtc_client_local_port(const tailrtc_client_t *c) { return c ? c->local_port : 0; }
