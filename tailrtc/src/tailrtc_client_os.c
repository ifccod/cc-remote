#if !defined(_WIN32) && !defined(__APPLE__) && !defined(_POSIX_C_SOURCE)
#define _POSIX_C_SOURCE 200809L
#endif

#include "tailrtc_client_os.h"

#include <limits.h>
#include <stdatomic.h>
#include <string.h>
#include <time.h>

#if defined(_WIN32)
#include <mswsock.h>
#ifndef SIO_UDP_CONNRESET
#define SIO_UDP_CONNRESET _WSAIOW(IOC_VENDOR, 12)
#endif
#define TAILRTC_OS_SOCKLEN_ARG(n) ((int)(n))
#else
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#define TAILRTC_OS_SOCKLEN_ARG(n) ((socklen_t)(n))
#endif

/* ---- Network subsystem initialization ---- */

#if defined(_WIN32)
static tailrtc_once_t g_client_wsa_once = TAILRTC_ONCE_INIT;
static int g_client_wsa_status = -1;

static void client_wsa_init_once(void)
{
    WSADATA wsa;
    g_client_wsa_status = (WSAStartup(MAKEWORD(2, 2), &wsa) == 0) ? 0 : -1;
}

int tailrtc_os_net_init(void)
{
    tailrtc_once(&g_client_wsa_once, client_wsa_init_once);
    return g_client_wsa_status;
}
#else
int tailrtc_os_net_init(void)
{
    return 0;
}
#endif

/* ---- Recursive mutex ---- */

int tailrtc_os_rmutex_init(tailrtc_os_rmutex_t *m)
{
    if (!m) {
        return -1;
    }
    memset(m, 0, sizeof(*m));
#if defined(_WIN32)
    InitializeCriticalSection(&m->cs);
    m->initialized = 1;
    return 0;
#else
    pthread_mutexattr_t attr;
    if (pthread_mutexattr_init(&attr) != 0) {
        return -1;
    }
    if (pthread_mutexattr_settype(&attr, PTHREAD_MUTEX_RECURSIVE) != 0) {
        (void)pthread_mutexattr_destroy(&attr);
        return -1;
    }
    int rc = pthread_mutex_init(&m->mu, &attr);
    (void)pthread_mutexattr_destroy(&attr);
    if (rc != 0) {
        return -1;
    }
    m->initialized = 1;
    return 0;
#endif
}

void tailrtc_os_rmutex_destroy(tailrtc_os_rmutex_t *m)
{
    if (!m || !m->initialized) {
        return;
    }
#if defined(_WIN32)
    DeleteCriticalSection(&m->cs);
#else
    (void)pthread_mutex_destroy(&m->mu);
#endif
    m->initialized = 0;
}

void tailrtc_os_rmutex_lock(tailrtc_os_rmutex_t *m)
{
    if (!m || !m->initialized) {
        return;
    }
#if defined(_WIN32)
    EnterCriticalSection(&m->cs);
#else
    (void)pthread_mutex_lock(&m->mu);
#endif
}

void tailrtc_os_rmutex_unlock(tailrtc_os_rmutex_t *m)
{
    if (!m || !m->initialized) {
        return;
    }
#if defined(_WIN32)
    LeaveCriticalSection(&m->cs);
#else
    (void)pthread_mutex_unlock(&m->mu);
#endif
}

/* ---- Thread handle ---- */

#if defined(_WIN32)
static DWORD WINAPI win32_thread_trampoline(LPVOID param)
{
    tailrtc_os_thread_t *t = (tailrtc_os_thread_t *)param;
    EnterCriticalSection(&t->start_mu);
    LeaveCriticalSection(&t->start_mu);
    t->fn(t->arg);
    return 0;
}

int tailrtc_os_thread_start(tailrtc_os_thread_t *t, tailrtc_os_thread_fn_t fn, void *arg)
{
    if (!t || !fn) {
        return -1;
    }
    memset(t, 0, sizeof(*t));
    t->fn = fn;
    t->arg = arg;

    /* Publish the handle before the worker may inspect its identity.
     * A suspended thread and forced termination on resume failure are unnecessary. */
    InitializeCriticalSection(&t->start_mu);
    EnterCriticalSection(&t->start_mu);
    t->handle = CreateThread(NULL, 0, win32_thread_trampoline, t, 0, &t->tid);
    if (!t->handle) {
        LeaveCriticalSection(&t->start_mu);
        DeleteCriticalSection(&t->start_mu);
        return -1;
    }
    t->started = 1;
    LeaveCriticalSection(&t->start_mu);
    return 0;
}

int tailrtc_os_thread_is_current(const tailrtc_os_thread_t *t)
{
    if (!t || !t->started) {
        return 0;
    }
    return GetCurrentThreadId() == t->tid && WaitForSingleObject(t->handle, 0) == WAIT_TIMEOUT;
}

int tailrtc_os_thread_join(tailrtc_os_thread_t *t)
{
    if (!t || !t->started) {
        return 0;
    }
    if (tailrtc_os_thread_is_current(t)) {
        return -1;
    }
    if (WaitForSingleObject(t->handle, INFINITE) != WAIT_OBJECT_0) return -1;
    CloseHandle(t->handle);
    DeleteCriticalSection(&t->start_mu);
    t->handle = NULL;
    t->tid = 0;
    t->started = 0;
    return 0;
}
#else
static void *posix_thread_trampoline(void *param)
{
    tailrtc_os_thread_t *t = (tailrtc_os_thread_t *)param;
    /* Synchronize with tailrtc_os_thread_start so t->handle and t->started are visible. */
    (void)pthread_mutex_lock(&t->start_mu);
    (void)pthread_mutex_unlock(&t->start_mu);
    t->fn(t->arg);
    return NULL;
}

int tailrtc_os_thread_start(tailrtc_os_thread_t *t, tailrtc_os_thread_fn_t fn, void *arg)
{
    if (!t || !fn) {
        return -1;
    }
    memset(t, 0, sizeof(*t));
    t->fn = fn;
    t->arg = arg;
    if (pthread_mutex_init(&t->start_mu, NULL) != 0) {
        return -1;
    }
    (void)pthread_mutex_lock(&t->start_mu);
    int rc = pthread_create(&t->handle, NULL, posix_thread_trampoline, t);
    if (rc != 0) {
        (void)pthread_mutex_unlock(&t->start_mu);
        (void)pthread_mutex_destroy(&t->start_mu);
        return -1;
    }
    t->started = 1;
    (void)pthread_mutex_unlock(&t->start_mu);
    return 0;
}

int tailrtc_os_thread_is_current(const tailrtc_os_thread_t *t)
{
    if (!t || !t->started) {
        return 0;
    }
    return pthread_equal(pthread_self(), t->handle) ? 1 : 0;
}

int tailrtc_os_thread_join(tailrtc_os_thread_t *t)
{
    if (!t || !t->started) {
        return 0;
    }
    if (tailrtc_os_thread_is_current(t)) {
        return -1;
    }
    if (pthread_join(t->handle, NULL) != 0) return -1;
    t->started = 0;
    (void)pthread_mutex_destroy(&t->start_mu);
    return 0;
}
#endif

/* ---- IPv4 UDP socket helpers ---- */

#if !defined(_WIN32)
static int set_cloexec(tailrtc_sock_t sock)
{
#ifdef FD_CLOEXEC
    int flags = fcntl(sock, F_GETFD, 0);
    if (flags < 0) {
        return -1;
    }
    if ((flags & FD_CLOEXEC) != 0) {
        return 0;
    }
    return (fcntl(sock, F_SETFD, flags | FD_CLOEXEC) == 0) ? 0 : -1;
#else
    (void)sock;
    return 0;
#endif
}
#endif

int tailrtc_os_sock_set_nonblocking(tailrtc_sock_t sock)
{
    if (!tailrtc_sock_is_valid(sock)) {
        return -1;
    }
#if defined(_WIN32)
    u_long one = 1;
    return (ioctlsocket(sock, FIONBIO, &one) == 0) ? 0 : -1;
#else
    int flags = fcntl(sock, F_GETFL, 0);
    if (flags < 0) {
        return -1;
    }
    return (fcntl(sock, F_SETFL, flags | O_NONBLOCK) == 0) ? 0 : -1;
#endif
}

void tailrtc_os_sock_disable_udp_connreset(tailrtc_sock_t sock)
{
#if defined(_WIN32)
    if (!tailrtc_sock_is_valid(sock)) {
        return;
    }
    BOOL new_behavior = FALSE;
    DWORD bytes = 0;
    (void)WSAIoctl(sock, SIO_UDP_CONNRESET, &new_behavior, sizeof(new_behavior),
                   NULL, 0, &bytes, NULL, NULL);
#else
    (void)sock;
#endif
}

int tailrtc_os_udp_open_v4(tailrtc_sock_t *out_sock, uint16_t *out_port, int rcvbuf_bytes)
{
    if (!out_sock) {
        return -1;
    }
    *out_sock = TAILRTC_INVALID_SOCK;
    if (out_port) {
        *out_port = 0;
    }
    if (tailrtc_os_net_init() != 0) {
        return -1;
    }

#if !defined(_WIN32) && defined(SOCK_CLOEXEC)
    tailrtc_sock_t s = socket(AF_INET, SOCK_DGRAM | SOCK_CLOEXEC, IPPROTO_UDP);
    if (!tailrtc_sock_is_valid(s) && (errno == EINVAL || errno == EPROTONOSUPPORT)) {
        s = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
    }
#else
    tailrtc_sock_t s = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
#endif
    if (!tailrtc_sock_is_valid(s)) {
        return -1;
    }

#if !defined(_WIN32)
    if (set_cloexec(s) != 0) {
        tailrtc_sock_close(s);
        return -1;
    }
#endif

#if defined(SO_NOSIGPIPE)
    {
        int one = 1;
        if (tailrtc_setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &one, (socklen_t)sizeof(one)) != 0) {
            tailrtc_sock_close(s);
            return -1;
        }
    }
#endif

    struct sockaddr_in bind4;
    memset(&bind4, 0, sizeof(bind4));
    bind4.sin_family = AF_INET;
    bind4.sin_addr.s_addr = htonl(INADDR_ANY);
    bind4.sin_port = 0;
    socklen_t alen = (socklen_t)sizeof(bind4);

    if (bind(s, (const struct sockaddr *)&bind4, TAILRTC_OS_SOCKLEN_ARG(sizeof(bind4))) != 0 ||
        getsockname(s, (struct sockaddr *)&bind4, &alen) != 0 ||
        tailrtc_os_sock_set_nonblocking(s) != 0) {
        tailrtc_sock_close(s);
        return -1;
    }

    if (rcvbuf_bytes > 0) {
        (void)tailrtc_setsockopt(s, SOL_SOCKET, SO_RCVBUF, &rcvbuf_bytes, (socklen_t)sizeof(rcvbuf_bytes));
    }
    tailrtc_os_sock_disable_udp_connreset(s);
    tailrtc_sock_mark_realtime(s);

    *out_sock = s;
    if (out_port) {
        *out_port = ntohs(bind4.sin_port);
    }
    return 0;
}

ssize_t tailrtc_os_udp_sendto(tailrtc_sock_t sock,
                              const void *buf,
                              size_t len,
                              const struct sockaddr *addr,
                              socklen_t alen)
{
    if (!tailrtc_sock_is_valid(sock) || (!buf && len > 0u) || !addr) {
        return -1;
    }
#if defined(_WIN32)
    if (len > (size_t)INT_MAX) {
        return -1;
    }
    return tailrtc_sendto(sock, buf, len, 0, addr, alen);
#elif defined(MSG_NOSIGNAL)
    return tailrtc_sendto(sock, buf, len, MSG_NOSIGNAL, addr, alen);
#else
    return tailrtc_sendto(sock, buf, len, 0, addr, alen);
#endif
}

tailrtc_os_rx_status_t tailrtc_os_classify_rx_error(void)
{
#if defined(_WIN32)
    int err = WSAGetLastError();
    if (err == WSAEWOULDBLOCK) {
        return TAILRTC_OS_RX_WOULDBLOCK;
    }
    if (err == WSAEINTR || err == WSAEMSGSIZE || err == WSAECONNRESET) {
        return TAILRTC_OS_RX_RETRY;
    }
    return TAILRTC_OS_RX_ERROR;
#else
    int err = errno;
    if (err == EAGAIN || err == EWOULDBLOCK) {
        return TAILRTC_OS_RX_WOULDBLOCK;
    }
    if (err == EINTR) {
        return TAILRTC_OS_RX_RETRY;
    }
    return TAILRTC_OS_RX_ERROR;
#endif
}

int tailrtc_os_wait_sock(tailrtc_sock_t sock, int timeout_ms)
{
    if (!tailrtc_sock_is_valid(sock) || timeout_ms < 0) {
        return -1;
    }

#if defined(_WIN32)
    WSAPOLLFD pfd;
    pfd.fd = sock;
    pfd.events = POLLRDNORM;
    pfd.revents = 0;

    int pr = WSAPoll(&pfd, 1, timeout_ms);
    if (pr == SOCKET_ERROR) {
        return (WSAGetLastError() == WSAEINTR) ? 0 : -1;
    }
    if (pr == 0) {
        return 0;
    }
    if (pfd.revents & POLLNVAL) {
        return -1;
    }
    return (pfd.revents & (POLLRDNORM | POLLERR | POLLHUP)) ? 1 : 0;
#else
    struct pollfd pfd;
    pfd.fd = sock;
    pfd.events = POLLIN;
    pfd.revents = 0;

    int pr = poll(&pfd, 1, timeout_ms);
    if (pr < 0) {
        return (errno == EINTR) ? 0 : -1;
    }
    if (pr == 0) {
        return 0;
    }
    if (pfd.revents & POLLNVAL) {
        return -1;
    }
    return (pfd.revents & (POLLIN | POLLERR | POLLHUP)) ? 1 : 0;
#endif
}

/* ---- Monotonic clock & portable sleep ---- */

#if defined(_WIN32)
static uint64_t os_qpc_freq_hz(void)
{
    static _Atomic uint64_t freq = 0;
    uint64_t f = atomic_load_explicit(&freq, memory_order_relaxed);
    if (f == 0) {
        LARGE_INTEGER li;
        QueryPerformanceFrequency(&li);
        f = (li.QuadPart > 0) ? (uint64_t)li.QuadPart : 10000000ULL;
        atomic_store_explicit(&freq, f, memory_order_relaxed);
    }
    return f;
}

uint64_t tailrtc_os_mono_ms(void)
{
    LARGE_INTEGER now;
    QueryPerformanceCounter(&now);
    uint64_t f = os_qpc_freq_hz();
    uint64_t c = (uint64_t)now.QuadPart;
    return (c / f) * 1000ULL + ((c % f) * 1000ULL) / f;
}

void tailrtc_os_sleep_ms(uint32_t ms)
{
    Sleep((DWORD)ms);
}

void tailrtc_os_sleep_us(uint32_t us)
{
    if (us == 0u) {
        return;
    }
    DWORD ms = (DWORD)(us / 1000u + (us % 1000u != 0));
    Sleep(ms);
}
#else
uint64_t tailrtc_os_mono_ms(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000ULL + (uint64_t)(ts.tv_nsec / 1000000L);
}

static void posix_nanosleep_loop(struct timespec req)
{
    struct timespec rem;
    while (nanosleep(&req, &rem) == -1 && errno == EINTR) {
        req = rem;
    }
}

void tailrtc_os_sleep_ms(uint32_t ms)
{
    if (ms == 0u) {
        return;
    }
    struct timespec req;
    req.tv_sec = (time_t)(ms / 1000u);
    req.tv_nsec = (long)(ms % 1000u) * 1000000L;
    posix_nanosleep_loop(req);
}

void tailrtc_os_sleep_us(uint32_t us)
{
    if (us == 0u) {
        return;
    }
    struct timespec req;
    req.tv_sec = (time_t)(us / 1000000u);
    req.tv_nsec = (long)(us % 1000000u) * 1000L;
    posix_nanosleep_loop(req);
}
#endif
