#include "../../../../tailrtc/include/tailrtc.h"
#include "../../../../shared/transfer_pacer.h"

/* Snapshot for the Mac host. Call while the video packetizer holds the
 * producer lock and the session pointer is valid. */
#ifdef __cplusplus
extern "C" {
#endif
uint32_t tr_mac_pending_video_packets(const tailrtc_t *rtc);
#ifdef __cplusplus
}
#endif
