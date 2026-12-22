#include "../../../tailrtc/src/tailrtc.c"

/* The enqueue side is serialized by packetizeLock. The consumer can
 * drain while we sample it. Never access the payload of a live slot. */
uint32_t tr_mac_pending_video_packets(const tailrtc_t *rtc)
{
    if (rtc == NULL) return 0;
    uint32_t head = atomic_load_explicit(&rtc->tx_slab.head, memory_order_relaxed);
    uint32_t tail = atomic_load_explicit(&rtc->tx_slab.tail, memory_order_acquire);
    uint32_t count = head - tail;
    return count <= TAILRTC_SLAB_SLOTS ? count : 0;
}
