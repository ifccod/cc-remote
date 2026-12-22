#ifndef TAILRTC_CLIENT_OS_H
#define TAILRTC_CLIENT_OS_H

/*
 * Minimal cross-platform OS adaptation layer for the TailRTC client
 * (macOS, Linux, Windows). Locked to the existing IPv4-only client contract.
 *
 * Keeps POSIX/Win32 differences (Winsock initialization, recursive mutexes,
 * threads with self-join protection, non-blocking IPv4 UDP setup with
 * FD_CLOEXEC / SIGPIPE safety / SIO_UDP_CONNRESET, bounded poll/WSAPoll,
 * recv error classification, monotonic clock, and portable sleep) out of
 * tailrtc_client.c and client unit tests.
 */

#include "tailrtc_platform.h"

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* ---- Network subsystem initialization (Winsock on Windows, no-op on POSIX) ---- */

int tailrtc_os_net_init(void);

/* ---- Recursive mutex (safe for callback re-entry on I/O thread) ---- */

typedef struct tailrtc_os_rmutex_s {
#if defined(_WIN32)
    CRITICAL_SECTION cs;
#else
    pthread_mutex_t mu;
#endif
    int initialized;
} tailrtc_os_rmutex_t;

int tailrtc_os_rmutex_init(tailrtc_os_rmutex_t *m);
void tailrtc_os_rmutex_destroy(tailrtc_os_rmutex_t *m);
void tailrtc_os_rmutex_lock(tailrtc_os_rmutex_t *m);
void tailrtc_os_rmutex_unlock(tailrtc_os_rmutex_t *m);

/* ---- Thread handle with self-thread detection ---- */

typedef void (*tailrtc_os_thread_fn_t)(void *arg);

typedef struct tailrtc_os_thread_s {
#if defined(_WIN32)
    HANDLE handle;
    DWORD tid;
    CRITICAL_SECTION start_mu;
#else
    pthread_t handle;
    pthread_mutex_t start_mu;
#endif
    tailrtc_os_thread_fn_t fn;
    void *arg;
    int started;
} tailrtc_os_thread_t;

/* Starts a worker thread. The struct must remain valid until joined. */
int tailrtc_os_thread_start(tailrtc_os_thread_t *t, tailrtc_os_thread_fn_t fn, void *arg);

/* Joins a started thread. Idempotent if not started.
 * Returns -1 without deadlocking if called from the thread itself. */
int tailrtc_os_thread_join(tailrtc_os_thread_t *t);

/* Returns 1 if called on the thread represented by t, 0 otherwise. */
int tailrtc_os_thread_is_current(const tailrtc_os_thread_t *t);

/* ---- IPv4 UDP socket helpers (no Win64 SOCKET -> int truncation) ---- */

int tailrtc_os_sock_set_nonblocking(tailrtc_sock_t sock);
void tailrtc_os_sock_disable_udp_connreset(tailrtc_sock_t sock);

/* Opens an ephemeral non-blocking IPv4 UDP socket (calls tailrtc_os_net_init).
 * Enforces FD_CLOEXEC on POSIX, SO_NOSIGPIPE where available, SIO_UDP_CONNRESET=FALSE
 * on Windows, and best-effort SO_RCVBUF when rcvbuf_bytes > 0.
 * Returns 0 on success, -1 on error. */
int tailrtc_os_udp_open_v4(tailrtc_sock_t *out_sock, uint16_t *out_port, int rcvbuf_bytes);

/* SIGPIPE-safe sendto wrapper (uses MSG_NOSIGNAL where available; guards Win32 int length). */
ssize_t tailrtc_os_udp_sendto(tailrtc_sock_t sock,
                              const void *buf,
                              size_t len,
                              const struct sockaddr *addr,
                              socklen_t alen);

typedef enum tailrtc_os_rx_status_e {
    TAILRTC_OS_RX_OK = 0,
    TAILRTC_OS_RX_WOULDBLOCK = 1,
    TAILRTC_OS_RX_RETRY = 2,
    TAILRTC_OS_RX_ERROR = -1
} tailrtc_os_rx_status_t;

/* Classifies the thread-local socket error after recvfrom() returns < 0. */
tailrtc_os_rx_status_t tailrtc_os_classify_rx_error(void);

/* Bounded wait for socket readability (poll on POSIX, WSAPoll on Windows).
 * Rejects timeout_ms < 0 to guarantee bounded shutdown.
 * Returns 1 if readable (or error/hup to drain), 0 on timeout/EINTR, -1 on invalid/fatal error. */
int tailrtc_os_wait_sock(tailrtc_sock_t sock, int timeout_ms);

/* ---- Monotonic clock & portable sleep ---- */

uint64_t tailrtc_os_mono_ms(void);
void tailrtc_os_sleep_ms(uint32_t ms);
void tailrtc_os_sleep_us(uint32_t us);

#ifdef __cplusplus
}
#endif

#endif /* TAILRTC_CLIENT_OS_H */
