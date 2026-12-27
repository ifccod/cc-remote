#ifndef TAILRTC_CLIENT_H
#define TAILRTC_CLIENT_H

/*
 * TailRTC client: the receiving side used by the CC Remote viewer in place of
 * libwebrtc. It is the SDP offerer, the ICE controlling agent and the DTLS
 * client; it receives H.264/H.265 video and Opus audio, sends RTCP feedback
 * (RR, generic NACK, PLI, transport-wide CC) and opens the "input"/"mouse"
 * data channels. It does not send media.
 *
 * Threading: one internal I/O thread. All callbacks run on that thread while
 * the client lock is held. Pointers passed to callbacks are valid only during
 * the call: copy the bytes and hand them to a non-blocking bounded queue; never
 * block or decode inside a callback. Callbacks may call send, get_stats or
 * request_keyframe (the lock is recursive). The owner serializes negotiation
 * and must stop admitting API calls and drain all in-flight calls before
 * destroy. Never destroy the client from an I/O callback.
 *
 * IPv4 on macOS, Linux and Windows. Needs the DTLS client role, so it
 * is not available in TAILRTC_DTLS_SERVER_ONLY builds.
 */

#include "tailrtc.h"

#ifdef __cplusplus
extern "C" {
#endif

typedef struct tailrtc_client_s tailrtc_client_t;

typedef struct tailrtc_client_config_s {
    void *user_data;
    void (*on_connected)(void *user_data);    /* DTLS-SRTP established; media may flow */
    /* Fired at most once: ICE not up in 15 s, DTLS not up 10 s after ICE, data channels not up
     * 10 s after DTLS or their association closed by the host, no valid traffic on the selected
     * path for 15 s, or a DTLS/SRTP failure. Destroy it and create a new one (there is
     * no ICE restart; the owner reconnects with backoff). */
    void (*on_disconnected)(void *user_data);
    /* Complete Annex B access unit. Delivery restarts at a keyframe after any loss. */
    void (*on_video_frame)(void *user_data, tailrtc_video_codec_t codec,
                           const uint8_t *annexb, size_t len,
                           uint32_t rtp_timestamp_90khz, int is_keyframe);
    /* One Opus packet (RTP payload) at 48 kHz. */
    void (*on_audio_packet)(void *user_data, const uint8_t *opus, size_t len,
                            uint16_t seq, uint32_t rtp_timestamp_48khz);
    void (*on_datachannel_open)(void *user_data, const char *label);
    void (*on_datachannel_message)(void *user_data, const char *label,
                                   const uint8_t *data, size_t len, int is_binary);
    /* Set only when the application already requests its first keyframe on
     * the data channel. Wait at most 500 ms for it before sending a PLI.
     * Loss or a decoder request still triggers immediate recovery. Zero
     * keeps the default PLI on connect, including for media-only clients. */
    int defer_initial_pli;
} tailrtc_client_config_t;

/* Last accepted RTCP sender report of one stream. The NTP/RTP pair is the
 * host's send-time anchor, not the capture time. count == 0: none yet. */
typedef struct tailrtc_clock_s {
    uint64_t ntp;          /* 32.32 NTP */
    uint64_t received_us;  /* local monotonic receive time (tailrtc_now_us) */
    uint32_t ssrc, rtp, count;
} tailrtc_clock_t;

/* Address class of the selected ICE path (the address itself is not exposed). */
typedef enum {
    TAILRTC_PATH_UNKNOWN = 0,  /* not selected yet */
    TAILRTC_PATH_LOOPBACK,     /* 127.0.0.0/8 */
    TAILRTC_PATH_TAILNET,      /* 100.64.0.0/10 (Tailscale CGNAT range) */
    TAILRTC_PATH_LAN,          /* 10/8, 172.16/12, 192.168/16, 169.254/16 */
    TAILRTC_PATH_IPV4          /* any other IPv4 */
} tailrtc_client_path_t;

typedef struct tailrtc_client_stats_s {
    int ice_connected;
    int dtls_connected;
    int sctp_connected;
    tailrtc_video_codec_t codec;
    tailrtc_client_path_t path;
    double rtt_ms;
    int video_jitter_valid;
    double video_jitter_ms;    /* RFC 3550 interarrival jitter, primary video only */
    /* All SRTP-authenticated RTP packets: video, RTX, audio and padding probes.
     * Bytes are the decrypted RTP size (header, extensions, padding included;
     * SRTP tag excluded). RTCP, STUN and DTLS are not counted. */
    uint64_t packets_received;
    uint64_t bytes_received;
    /* Video sequence numbers abandoned after retries, playout advancing
     * past a gap, or gaps too large for the NACK list. Never decremented by late arrivals. Audio loss
     * is not counted here (see the seq passed to on_audio_packet). */
    uint64_t packets_lost;
    /* Main video stream only, for per-video ratios: RTP payload bytes (after
     * header, extensions and padding) of the first useful copy of each
     * sequence number, whether original or RTX-recovered. Duplicates, copies
     * of numbers already given up (packets_lost), audio and padding probes are
     * not counted, so video_packets_received + packets_lost covers each
     * sequence number at most once. */
    uint64_t video_packets_received;
    uint64_t video_bytes_received;
    uint64_t nacks_sent;
    uint64_t plis_sent;
    uint64_t frames_received;   /* delivered to on_video_frame */
    uint64_t frames_dropped;    /* dropped while waiting for a keyframe */
    uint64_t audio_packets_received;
    tailrtc_clock_t video_clock, audio_clock; /* reset when the audio SSRC changes */
} tailrtc_client_stats_t;

/* NULL on failure, including when the system RNG fails. */
tailrtc_client_t *tailrtc_client_create(const tailrtc_client_config_t *config);

/* Stops the I/O thread and frees everything. No callbacks run after it returns.
 * Must not be called from a callback. Misuse from a callback only stops the
 * client (no join, no free); the owner must still call destroy from outside. */
void tailrtc_client_destroy(tailrtc_client_t *client);

/*
 * Writes the SDP offer. preferred_codec: "H265" or "H264" (the other codec is
 * offered too as a fallback). local_ip may be NULL; when set it is advertised
 * as the host candidate (the TailRTC host does not need it to connect).
 * Returns the SDP length or -1.
 */
int tailrtc_client_create_offer(tailrtc_client_t *client, const char *preferred_codec,
                                int audio, const char *local_ip, char *out_sdp, size_t out_cap);

/* Parses the host's answer and starts ICE/DTLS. Returns 0 or -1. Call once. */
int tailrtc_client_apply_answer(tailrtc_client_t *client, const char *answer_sdp);

/* Both "input" and "mouse" are reliable ordered. Returns 0 on success, -1 on failure. */
int tailrtc_client_send(tailrtc_client_t *client, const char *label,
                        const uint8_t *data, size_t len, int is_binary);

/* Unordered binary message on "mouse" for live audio: at most one packet long.
 * Returns -1 when it was dropped (not open, too long, or the link is backed up). */
int tailrtc_client_send_droppable(tailrtc_client_t *client, const uint8_t *data, size_t len);

/* Asks the host for a keyframe (e.g. after a decoder error). Rate limited. */
void tailrtc_client_request_keyframe(tailrtc_client_t *client);

void tailrtc_client_get_stats(tailrtc_client_t *client, tailrtc_client_stats_t *out);

/* Local UDP port, for diagnostics and tests. */
uint16_t tailrtc_client_local_port(const tailrtc_client_t *client);

#ifdef __cplusplus
}
#endif

#endif
