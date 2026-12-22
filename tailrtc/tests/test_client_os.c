/*
 * Standalone offline loopback unit tests for tailrtc_client_os
 * (macOS / Linux / Windows). Requires no external crypto libraries.
 */
#include "tailrtc_client_os.h"
#include "test_common.h"

#include <stdatomic.h>
#include <stdio.h>
#include <string.h>

#if !defined(_WIN32)
#include <fcntl.h>
#endif

typedef struct rmutex_worker_ctx_s {
    tailrtc_os_rmutex_t *mu;
    int *shared_counter;
    int iterations;
} rmutex_worker_ctx_t;

static void rmutex_worker_fn(void *arg)
{
    rmutex_worker_ctx_t *ctx = (rmutex_worker_ctx_t *)arg;
    for (int i = 0; i < ctx->iterations; i++) {
        tailrtc_os_rmutex_lock(ctx->mu);
        tailrtc_os_rmutex_lock(ctx->mu); /* nested re-entry on same thread */
        (*ctx->shared_counter)++;
        tailrtc_os_rmutex_unlock(ctx->mu);
        tailrtc_os_rmutex_unlock(ctx->mu);
    }
}

static void test_rmutex_reentrant_and_contended(void)
{
    tailrtc_os_rmutex_t mu;
    CHECK(tailrtc_os_rmutex_init(&mu) == 0);

    /* Same-thread recursive acquisition (callback re-entry) */
    tailrtc_os_rmutex_lock(&mu);
    tailrtc_os_rmutex_lock(&mu);
    tailrtc_os_rmutex_lock(&mu);
    tailrtc_os_rmutex_unlock(&mu);
    tailrtc_os_rmutex_unlock(&mu);
    tailrtc_os_rmutex_unlock(&mu);

    /* Cross-thread mutual exclusion with nested re-entry */
    int counter = 0;
    rmutex_worker_ctx_t wctx = { &mu, &counter, 5000 };
    tailrtc_os_thread_t th;
    CHECK(tailrtc_os_thread_start(&th, rmutex_worker_fn, &wctx) == 0);
    rmutex_worker_fn(&wctx);
    CHECK(tailrtc_os_thread_join(&th) == 0);
    CHECK(counter == 10000);

    tailrtc_os_rmutex_destroy(&mu);
    tailrtc_os_rmutex_destroy(&mu); /* idempotent */
}

typedef struct self_check_ctx_s {
    tailrtc_os_thread_t *th;
    atomic_int saw_is_current;
    atomic_int self_join_rc;
} self_check_ctx_t;

static void self_check_fn(void *arg)
{
    self_check_ctx_t *ctx = (self_check_ctx_t *)arg;
    atomic_store(&ctx->saw_is_current, tailrtc_os_thread_is_current(ctx->th));
    atomic_store(&ctx->self_join_rc, tailrtc_os_thread_join(ctx->th));
}

static void test_thread_self_guard(void)
{
    tailrtc_os_thread_t th;
    memset(&th, 0, sizeof(th));
    CHECK(tailrtc_os_thread_is_current(&th) == 0);
    CHECK(tailrtc_os_thread_join(&th) == 0); /* unstarted join is safe no-op */

    self_check_ctx_t ctx;
    memset(&ctx, 0, sizeof(ctx));
    ctx.th = &th;
    atomic_init(&ctx.saw_is_current, 0);
    atomic_init(&ctx.self_join_rc, 0);

    CHECK(tailrtc_os_thread_start(&th, self_check_fn, &ctx) == 0);
    CHECK(tailrtc_os_thread_is_current(&th) == 0);
    CHECK(tailrtc_os_thread_join(&th) == 0);

    CHECK(atomic_load(&ctx.saw_is_current) == 1);
    CHECK(atomic_load(&ctx.self_join_rc) == -1);
    CHECK(tailrtc_os_thread_join(&th) == 0); /* second join is safe no-op */
}

typedef struct poll_loop_ctx_s {
    tailrtc_sock_t sock;
    atomic_int stop;
    atomic_int ticks;
} poll_loop_ctx_t;

static void poll_loop_fn(void *arg)
{
    poll_loop_ctx_t *ctx = (poll_loop_ctx_t *)arg;
    while (!atomic_load_explicit(&ctx->stop, memory_order_acquire)) {
        int rc = tailrtc_os_wait_sock(ctx->sock, 5);
        CHECK(rc >= 0);
        atomic_fetch_add(&ctx->ticks, 1);
    }
}

static void test_udp_v4_loopback_and_bounded_wait(void)
{
    CHECK(tailrtc_os_net_init() == 0);
    CHECK(tailrtc_os_net_init() == 0); /* idempotent */

    tailrtc_sock_t rx_sock = TAILRTC_INVALID_SOCK;
    tailrtc_sock_t tx_sock = TAILRTC_INVALID_SOCK;
    uint16_t rx_port = 0;
    uint16_t tx_port = 0;

    CHECK(tailrtc_os_udp_open_v4(&rx_sock, &rx_port, 1024 * 1024) == 0);
    CHECK(tailrtc_os_udp_open_v4(&tx_sock, &tx_port, 0) == 0);
    CHECK(tailrtc_sock_is_valid(rx_sock) && rx_port != 0);
    CHECK(tailrtc_sock_is_valid(tx_sock) && tx_port != 0);

#if !defined(_WIN32) && defined(FD_CLOEXEC)
    {
        int fd_flags = fcntl(rx_sock, F_GETFD, 0);
        CHECK(fd_flags >= 0 && (fd_flags & FD_CLOEXEC) != 0);
    }
#endif
#if defined(SO_NOSIGPIPE)
    {
        int nosig = 0;
        socklen_t nlen = (socklen_t)sizeof(nosig);
        CHECK(getsockopt(rx_sock, SOL_SOCKET, SO_NOSIGPIPE, &nosig, &nlen) == 0);
        CHECK(nosig != 0);
    }
#endif

    /* Non-blocking empty socket must return WOULDBLOCK */
    uint8_t buf[64];
    struct sockaddr_in from;
    socklen_t flen = (socklen_t)sizeof(from);
    ssize_t n = tailrtc_recvfrom(rx_sock, buf, sizeof(buf), 0, (struct sockaddr *)&from, &flen);
    CHECK(n < 0);
    CHECK(tailrtc_os_classify_rx_error() == TAILRTC_OS_RX_WOULDBLOCK);

    /* Bounded timeout enforcement & invalid socket rejection */
    CHECK(tailrtc_os_wait_sock(rx_sock, -1) == -1);
    CHECK(tailrtc_os_wait_sock(TAILRTC_INVALID_SOCK, 0) == -1);
    CHECK(tailrtc_os_wait_sock(rx_sock, 0) == 0);

    uint64_t t0 = tailrtc_os_mono_ms();
    CHECK(tailrtc_os_wait_sock(rx_sock, 25) == 0);
    uint64_t elapsed = tailrtc_os_mono_ms() - t0;
    CHECK(elapsed >= 10);

    /* UDP IPv4 loopback packet wakes wait_sock */
    struct sockaddr_in dst;
    memset(&dst, 0, sizeof(dst));
    dst.sin_family = AF_INET;
    dst.sin_port = htons(rx_port);
    CHECK(inet_pton(AF_INET, "127.0.0.1", &dst.sin_addr) == 1);

    const char payload[] = "tailrtc-os-ping";
    CHECK(tailrtc_os_udp_sendto(tx_sock, payload, sizeof(payload),
                                (const struct sockaddr *)&dst,
                                (socklen_t)sizeof(dst)) == (ssize_t)sizeof(payload));

    CHECK(tailrtc_os_wait_sock(rx_sock, 500) == 1);
    flen = (socklen_t)sizeof(from);
    n = tailrtc_recvfrom(rx_sock, buf, sizeof(buf), 0, (struct sockaddr *)&from, &flen);
    CHECK(n == (ssize_t)sizeof(payload));
    CHECK(memcmp(buf, payload, sizeof(payload)) == 0);
    CHECK(ntohs(from.sin_port) == tx_port);
    CHECK(tailrtc_os_wait_sock(rx_sock, 0) == 0);

    /* 5 ms poll loop shuts down promptly (bounded close without extra wake pipe/sock) */
    poll_loop_ctx_t lctx;
    lctx.sock = rx_sock;
    atomic_init(&lctx.stop, 0);
    atomic_init(&lctx.ticks, 0);
    tailrtc_os_thread_t lth;
    CHECK(tailrtc_os_thread_start(&lth, poll_loop_fn, &lctx) == 0);
    tailrtc_os_sleep_ms(20);
    CHECK(atomic_load(&lctx.ticks) >= 1);
    t0 = tailrtc_os_mono_ms();
    atomic_store_explicit(&lctx.stop, 1, memory_order_release);
    CHECK(tailrtc_os_thread_join(&lth) == 0);
    elapsed = tailrtc_os_mono_ms() - t0;
    CHECK(elapsed < 500);

    tailrtc_sock_close(tx_sock);
    tailrtc_sock_close(rx_sock);
}

static void test_sleep_and_clock(void)
{
    uint64_t t0 = tailrtc_os_mono_ms();
    tailrtc_os_sleep_ms(20);
    uint64_t t1 = tailrtc_os_mono_ms();
    CHECK(t1 >= t0);
    CHECK(t1 - t0 >= 10);

    uint64_t t2 = tailrtc_os_mono_ms();
    tailrtc_os_sleep_us(5000);
    uint64_t t3 = tailrtc_os_mono_ms();
    CHECK(t3 >= t2);
}

int main(void)
{
    test_rmutex_reentrant_and_contended();
    test_thread_self_guard();
    test_udp_v4_loopback_and_bounded_wait();
    test_sleep_and_clock();
    printf("test_client_os OK\n");
    return 0;
}
