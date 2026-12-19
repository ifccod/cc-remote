// 仅用于合成回环，把实际发送器的输出逐包送给原生重组器。
#include "tailrtc_internal.h"
#include "video_depacketizer.h"

typedef struct {
    tailrtc_vdep_t *receiver;
    uint8_t bytes[1500];
} cc_video_pipe;

static inline uint8_t *cc_acquire(void *context, size_t *capacity) {
    cc_video_pipe *pipe = context;
    *capacity = sizeof(pipe->bytes);
    return pipe->bytes;
}

static inline int cc_push(void *context, size_t len) {
    cc_video_pipe *pipe = context;
    int result = tailrtc_vdep_push_rtp(pipe->receiver, pipe->bytes, len);
    return result == TAILRTC_VDEP_OK || result == TAILRTC_VDEP_FRAME_READY ? 0 : -1;
}

static inline int cc_packetize(tailrtc_vdep_t *receiver, tailrtc_video_codec_t codec,
                               const uint8_t *frame, size_t length, uint32_t timestamp, uint16_t *seq) {
    cc_video_pipe pipe = {.receiver = receiver};
    tailrtc_rtp_sender_t sender;
    tailrtc_rtp_sender_init(&sender, 17, 96, 300);
    tailrtc_rtp_sender_set_playout_delay(&sender, 5);
    sender.seq = *seq;
    int n = codec == TAILRTC_CODEC_H264
        ? tailrtc_h264_packetize_frame(&sender, frame, length, 0, timestamp, 0, NULL, 0, NULL, 0, cc_acquire, cc_push, &pipe)
        : tailrtc_h265_packetize_frame(&sender, frame, length, 0, timestamp, 0, NULL, 0, NULL, 0, NULL, 0, cc_acquire, cc_push, &pipe);
    *seq = sender.seq;
    return n;
}
