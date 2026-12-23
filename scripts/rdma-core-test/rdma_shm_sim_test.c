// 跨进程共享内存异步 DMA 仿真器（RDMAShmSimulator.c）与 QP1→QP2 类雷电等时（Isochronous）信用抢占测试。
// 不依赖 fake_verbs.c 静态符号替换，直接走 RDMABridgeCore.c 内置的 UTERM_FAKE_RDMA 仿真路径，
// 覆盖：fork() 双进程端到端（QP0 控制/输入/RTT + QP1 BGRA/LZ4 画面 + QP2 Merkle-SHA256 文件）、
// SIGKILL 僵尸进程 QP 自动回收、硬件 1024-MTU 描述符环上限与异步飞行中源内存篡改检测（Canary Hash）、
// 以及受限带宽下 QP1 画面帧对同向/反向 QP2 大文件流的动态信用抢占与防饿死验证。

#include "RDMABridgeCore.h"
#include "RDMAShmSimulator.h"

#include <CommonCrypto/CommonDigest.h>
#include <CoreFoundation/CoreFoundation.h>
#include <IOSurface/IOSurface.h>
#include <errno.h>
#include <fcntl.h>
#include <mach/mach_time.h>
#include <pthread.h>
#include <signal.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

extern char **environ;
static const char *g_self_exe = NULL;

#if defined(__has_feature)
#if __has_feature(thread_sanitizer)
#define RUNNING_UNDER_TSAN 1
#endif
#endif
#if defined(__SANITIZE_THREAD__) && !defined(RUNNING_UNDER_TSAN)
#define RUNNING_UNDER_TSAN 1
#endif

static int g_failures = 0;
static const char *g_current = "";

#define CHECK(cond)                                                                                       \
    do {                                                                                                  \
        if (!(cond)) {                                                                                    \
            fprintf(stderr, "  FAIL %s:%d [%s] %s\n", __FILE__, __LINE__, g_current, #cond);              \
            g_failures++;                                                                                 \
        }                                                                                                 \
    } while (0)

#define CHECK_EQ(a, b)                                                                                    \
    do {                                                                                                  \
        long long _a = (long long)(a), _b = (long long)(b);                                               \
        if (_a != _b) {                                                                                   \
            fprintf(stderr, "  FAIL %s:%d [%s] %s == %s (%lld vs %lld)\n", __FILE__, __LINE__, g_current, \
                    #a, #b, _a, _b);                                                                      \
            g_failures++;                                                                                 \
        }                                                                                                 \
    } while (0)

static uint64_t test_now_ns(void) {
    static mach_timebase_info_data_t tb;
    if (tb.denom == 0) mach_timebase_info(&tb);
    return (uint64_t)((__uint128_t)mach_absolute_time() * tb.numer / tb.denom);
}

static void to_peer(const UTermRDMALocalEndpoint *l, UTermRDMAPeerEndpoint *p) {
    memset(p, 0, sizeof(*p));
    p->port_num = l->port_num;
    p->gid_index = l->gid_index;
    memcpy(p->gid_hex, l->gid_hex, sizeof(p->gid_hex));
    p->control_qpn = l->control_qpn;
    p->control_psn = l->control_psn;
    p->pixel_qpn = l->pixel_qpn;
    p->pixel_psn = l->pixel_psn;
    p->mtu = l->mtu;
    p->bulk_qpn = l->bulk_qpn;
    p->bulk_psn = l->bulk_psn;
}

static IOSurfaceRef make_test_surface(uint32_t w, uint32_t h, uint8_t seed, uint32_t *out_bpr, uint32_t *out_total) {
    uint32_t bpr = ((w * 4U) + 63U) & ~63U;
    uint32_t total = bpr * h;
    int32_t wi = (int32_t)w, hi = (int32_t)h, bpe = 4, bpri = (int32_t)bpr, fmt = 0x42475241; // 'BGRA'
    CFNumberRef cfw = CFNumberCreate(NULL, kCFNumberSInt32Type, &wi);
    CFNumberRef cfh = CFNumberCreate(NULL, kCFNumberSInt32Type, &hi);
    CFNumberRef cfbpe = CFNumberCreate(NULL, kCFNumberSInt32Type, &bpe);
    CFNumberRef cfbpr = CFNumberCreate(NULL, kCFNumberSInt32Type, &bpri);
    CFNumberRef cffmt = CFNumberCreate(NULL, kCFNumberSInt32Type, &fmt);
    const void *keys[5] = { kIOSurfaceWidth, kIOSurfaceHeight, kIOSurfaceBytesPerElement, kIOSurfaceBytesPerRow, kIOSurfacePixelFormat };
    const void *vals[5] = { cfw, cfh, cfbpe, cfbpr, cffmt };
    CFDictionaryRef dict = CFDictionaryCreate(NULL, keys, vals, 5, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    CFRelease(cfw); CFRelease(cfh); CFRelease(cfbpe); CFRelease(cfbpr); CFRelease(cffmt);
    IOSurfaceRef surf = IOSurfaceCreate(dict);
    CFRelease(dict);
    if (!surf) return NULL;

    IOSurfaceLock(surf, 0, NULL);
    uint8_t *base = (uint8_t *)IOSurfaceGetBaseAddress(surf);
    // Structured compressible + deterministic pattern (exercises both raw BGRA and parallel LZ4 paths).
    for (uint32_t i = 0; i < total; i++) {
        base[i] = (uint8_t)(seed + ((i >> 6) & 0x1FU) + (i & 3U));
    }
    IOSurfaceUnlock(surf, 0, NULL);
    if (out_bpr) *out_bpr = bpr;
    if (out_total) *out_total = total;
    return surf;
}

static bool verify_surface_pattern(IOSurfaceRef surf, uint32_t total, uint8_t seed) {
    IOSurfaceLock(surf, kIOSurfaceLockReadOnly, NULL);
    const uint8_t *base = (const uint8_t *)IOSurfaceGetBaseAddress(surf);
    bool ok = true;
    for (uint32_t i = 0; i < total; i += 97) {
        uint8_t want = (uint8_t)(seed + ((i >> 6) & 0x1FU) + (i & 3U));
        if (base[i] != want) {
            ok = false;
            break;
        }
    }
    IOSurfaceUnlock(surf, kIOSurfaceLockReadOnly, NULL);
    return ok;
}

static ssize_t write_all(int fd, const void *buf, size_t len) {
    const uint8_t *p = (const uint8_t *)buf;
    size_t done = 0;
    while (done < len) {
        ssize_t n = write(fd, p + done, len - done);
        if (n < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        done += (size_t)n;
    }
    return (ssize_t)done;
}

static ssize_t read_all(int fd, void *buf, size_t len) {
    uint8_t *p = (uint8_t *)buf;
    size_t done = 0;
    while (done < len) {
        ssize_t n = read(fd, p + done, len - done);
        if (n <= 0) {
            if (n < 0 && errno == EINTR) continue;
            return -1;
        }
        done += (size_t)n;
    }
    return (ssize_t)done;
}

// MARK: - 1. Cross-process posix_spawn() full-stack E2E over shared-memory async DMA (distinct ASLR address spaces!)

static int run_worker_e2e_host(int rx_fd, int tx_fd, const char *src_path, size_t bulk_bytes) {
    setenv("UTERM_FAKE_RDMA_NODE", "0", 1);

    UTermRDMAPortSummary ports[4];
    int np = uterm_rdma_query_ports(ports, 4);
    if (np < 1 || strcmp(ports[0].device_name, "rdma_sim0") != 0 || !ports[0].is_active) return 10;

    UTermRDMALocalEndpoint host_ep;
    char err[256] = {0};
    int code = 0;
    UTermRDMASessionRef host = uterm_rdma_session_prepare("rdma_sim0", true, 0, &host_ep, &code, err, sizeof(err));
    if (!host) return 11;

    if (write_all(tx_fd, &host_ep, sizeof(host_ep)) != (ssize_t)sizeof(host_ep)) return 12;
    UTermRDMALocalEndpoint ctrl_ep;
    if (read_all(rx_fd, &ctrl_ep, sizeof(ctrl_ep)) != (ssize_t)sizeof(ctrl_ep)) return 13;

    UTermRDMAPeerEndpoint peer;
    to_peer(&ctrl_ep, &peer);
    if (uterm_rdma_session_connect(host, &peer, 1500, err, sizeof(err)) != 0) return 14;

    uint32_t bpr = 0, total = 0;
    IOSurfaceRef surf0 = make_test_surface(1280, 800, 0x20, &bpr, &total);
    if (!surf0) return 15;
    UTermRDMAFrameSendParams fp = {
        .channel = 7, .slot = 0, .sequence = 1,
        .width = 1280, .height = 800, .bytes_per_row = bpr,
        .pixel_format = 0x42475241U, .total_bytes = total,
        .dirty_strip_mask = 0x1FULL, .capture_nanos = 123456789ULL,
    };
    UTermRDMAFrameSendResult fres;
    if (uterm_rdma_session_send_surface(host, surf0, &fp, &fres, err, sizeof(err)) != 0) return 16;
    CFRelease(surf0);

    UTermRDMAInputEvent iev;
    if (uterm_rdma_session_receive_input(host, 1500, &iev, err, sizeof(err)) != 1) return 17;
    if (iev.channel != 7 || iev.sequence != 42 || iev.length != 5 || memcmp(iev.payload, "HELLO", 5) != 0) return 18;

    uint64_t token = 0; // 接收端预挂好之后把令牌送过来（真协议里在 TCP 的 rdmaBulkRequest 里）
    if (read_all(rx_fd, &token, sizeof(token)) != (ssize_t)sizeof(token)) return 19;
    int bfd = open(src_path, O_RDONLY);
    if (bfd < 0) return 20;
    UTermRDMABulkResult bres;
    if (uterm_rdma_bulk_send_fd(host, bfd, 0, bulk_bytes, token, 5000, &bres, err, sizeof(err)) != 0) return 21;
    close(bfd);
    if (write_all(tx_fd, &bres, sizeof(bres)) != (ssize_t)sizeof(bres)) return 22;

    uint8_t bye = 0;
    (void)read_all(rx_fd, &bye, 1);
    uterm_rdma_session_close(host);
    if (uterm_rdma_sim_live_mr_count() != 0) return 23;
    return 0;
}

static int run_worker_hold_qps(int tx_fd) {
    UTermRDMALocalEndpoint ep;
    char err[128] = {0};
    int code = 0;
    UTermRDMASessionRef s = uterm_rdma_session_prepare("rdma_sim0", true, 0, &ep, &code, err, sizeof(err));
    if (!s) return 2;
    uint8_t ok = 1;
    (void)write_all(tx_fd, &ok, 1);
    for (;;) pause();
    return 0;
}

static void test_cross_process_fork_e2e(void) {
    CHECK_EQ(uterm_rdma_sim_reset(2, 80, 2500, 10000), 0);
    CHECK(uterm_rdma_is_simulated());

    char src_path[128], dst_path[128];
    snprintf(src_path, sizeof(src_path), "/tmp/uterm_sim_bulk_src_%d.bin", (int)getpid());
    snprintf(dst_path, sizeof(dst_path), "/tmp/uterm_sim_bulk_dst_%d.bin", (int)getpid());
    const size_t bulk_bytes = 6 * 1024 * 1024 + 12345; // 7 chunks (non-multiple tail!)
    uint8_t *pattern = malloc(bulk_bytes);
    CHECK(pattern != NULL);
    for (size_t i = 0; i < bulk_bytes; i++) {
        pattern[i] = (uint8_t)((i * 131U + 17U) & 0xFFU);
    }
    int sfd = open(src_path, O_CREAT | O_TRUNC | O_RDWR, 0600);
    CHECK(sfd >= 0);
    CHECK_EQ(write_all(sfd, pattern, bulk_bytes), (ssize_t)bulk_bytes);
    close(sfd);

    int h2c[2], c2h[2];
    CHECK_EQ(pipe(h2c), 0);
    CHECK_EQ(pipe(c2h), 0);

    char rx_arg[32], tx_arg[32], len_arg[32];
    snprintf(rx_arg, sizeof(rx_arg), "%d", c2h[0]);
    snprintf(tx_arg, sizeof(tx_arg), "%d", h2c[1]);
    snprintf(len_arg, sizeof(len_arg), "%zu", bulk_bytes);

    posix_spawn_file_actions_t fa;
    posix_spawn_file_actions_init(&fa);
    posix_spawn_file_actions_addclose(&fa, h2c[0]);
    posix_spawn_file_actions_addclose(&fa, c2h[1]);

    char *child_argv[] = { (char *)g_self_exe, "--worker-e2e-host", rx_arg, tx_arg, src_path, len_arg, NULL };
    pid_t pid = -1;
    CHECK_EQ(posix_spawn(&pid, g_self_exe, &fa, NULL, child_argv, environ), 0);
    posix_spawn_file_actions_destroy(&fa);

    // Parent = Controller process (Node 1 -> rdma_sim1)
    close(h2c[1]);
    close(c2h[0]);
    setenv("UTERM_FAKE_RDMA_NODE", "1", 1);

    UTermRDMALocalEndpoint host_ep, ctrl_ep;
    CHECK_EQ(read_all(h2c[0], &host_ep, sizeof(host_ep)), (ssize_t)sizeof(host_ep));

    char err[256] = {0};
    int code = 0;
    UTermRDMASessionRef ctrl = uterm_rdma_session_prepare("rdma_sim1", false, host_ep.strip_bytes, &ctrl_ep, &code, err, sizeof(err));
    CHECK(ctrl != NULL);
    UTermRDMAPeerEndpoint peer;
    to_peer(&host_ep, &peer);
    CHECK_EQ(uterm_rdma_session_connect(ctrl, &peer, 0, err, sizeof(err)), 0);
    CHECK_EQ(write_all(c2h[1], &ctrl_ep, sizeof(ctrl_ep)), (ssize_t)sizeof(ctrl_ep));

    UTermRDMAFrameReceiveResult rx_frame;
    CHECK_EQ(uterm_rdma_session_receive_frame(ctrl, 2000, &rx_frame, err, sizeof(err)), 1);
    CHECK_EQ(rx_frame.channel, 7);
    CHECK_EQ(rx_frame.width, 1280);
    CHECK_EQ(rx_frame.height, 800);
    CHECK(rx_frame.surface != NULL);
    if (rx_frame.surface) {
        CHECK(verify_surface_pattern(rx_frame.surface, rx_frame.total_bytes, 0x20));
        CFRelease(rx_frame.surface);
    }

    uint32_t rtt_us = 0;
    CHECK_EQ(uterm_rdma_session_measure_rtt(ctrl, 500, &rtt_us, err, sizeof(err)), 0);
    CHECK(rtt_us >= 1 && rtt_us < 200000);

    CHECK_EQ(uterm_rdma_session_send_input(ctrl, 7, 42, (const uint8_t *)"HELLO", 5, err, sizeof(err)), 0);

    int dfd = open(dst_path, O_CREAT | O_TRUNC | O_RDWR, 0600);
    CHECK(dfd >= 0);
    uint64_t tok = 0;
    CHECK_EQ(uterm_rdma_bulk_prepare_receive(ctrl, dfd, 0, bulk_bytes, &tok, err, sizeof(err)), 0);
    CHECK_EQ(write_all(c2h[1], &tok, sizeof(tok)), (ssize_t)sizeof(tok));

    UTermRDMABulkResult rx_bulk, tx_bulk;
    CHECK_EQ(uterm_rdma_bulk_finish_receive(ctrl, tok, 5000, &rx_bulk, err, sizeof(err)), 0);
    CHECK_EQ(read_all(h2c[0], &tx_bulk, sizeof(tx_bulk)), (ssize_t)sizeof(tx_bulk));
    CHECK_EQ(rx_bulk.bytes_transferred, bulk_bytes);
    CHECK_EQ(strcmp(rx_bulk.sha256_hex, tx_bulk.sha256_hex), 0);

    uint8_t *got_buf = malloc(bulk_bytes);
    CHECK(got_buf != NULL);
    CHECK_EQ(lseek(dfd, 0, SEEK_SET), 0);
    CHECK_EQ(read_all(dfd, got_buf, bulk_bytes), (ssize_t)bulk_bytes);
    CHECK_EQ(memcmp(got_buf, pattern, bulk_bytes), 0);
    free(got_buf);
    close(dfd);

    uint8_t done_byte = 1;
    (void)write_all(c2h[1], &done_byte, 1);
    close(c2h[1]);
    close(h2c[0]);

    int status = 0;
    CHECK_EQ(waitpid(pid, &status, 0), pid);
    CHECK(WIFEXITED(status) && WEXITSTATUS(status) == 0);

    uterm_rdma_session_close(ctrl);
    unsetenv("UTERM_FAKE_RDMA_NODE");

    CHECK_EQ(uterm_rdma_sim_violations(), 0);
    CHECK_EQ(uterm_rdma_sim_qp_count(0), 0);
    CHECK_EQ(uterm_rdma_sim_qp_count(1), 0);
    CHECK_EQ(uterm_rdma_sim_live_mr_count(), 0);

    unlink(src_path);
    unlink(dst_path);
    free(pattern);
}

// MARK: - 2. Dead PID (SIGKILL) automatic QP & bounce-buffer reclamation

static void test_sigkill_dead_owner_qp_reclamation(void) {
    CHECK_EQ(uterm_rdma_sim_reset(2, 80, 1000, 0), 0);

    int pfd[2];
    CHECK_EQ(pipe(pfd), 0);
    char tx_arg[32];
    snprintf(tx_arg, sizeof(tx_arg), "%d", pfd[1]);

    posix_spawn_file_actions_t fa;
    posix_spawn_file_actions_init(&fa);
    posix_spawn_file_actions_addclose(&fa, pfd[0]);
    char *child_argv[] = { (char *)g_self_exe, "--worker-hold-qps", tx_arg, NULL };
    pid_t pid = -1;
    CHECK_EQ(posix_spawn(&pid, g_self_exe, &fa, NULL, child_argv, environ), 0);
    posix_spawn_file_actions_destroy(&fa);

    close(pfd[1]);
    uint8_t ready = 0;
    CHECK_EQ(read_all(pfd[0], &ready, 1), 1);
    close(pfd[0]);

    // While child is alive, rdma_sim0 has 3/3 QPs occupied -> second session on rdma_sim0 must fail with ENOMEM.
    UTermRDMALocalEndpoint ep_fail;
    char err[256] = {0};
    int code = 0;
    UTermRDMASessionRef blocked = uterm_rdma_session_prepare("rdma_sim0", true, 0, &ep_fail, &code, err, sizeof(err));
    CHECK(blocked == NULL);
    CHECK_EQ(code, ENOMEM);

    // Simulate Xcode Stop / sudden crash via SIGKILL.
    CHECK_EQ(kill(pid, SIGKILL), 0);
    int st = 0;
    CHECK_EQ(waitpid(pid, &st, 0), pid);

    // Next prepare on rdma_sim0 must automatically reap the dead PID's 3 QPs and succeed immediately!
    UTermRDMALocalEndpoint ep_ok;
    code = 0;
    UTermRDMASessionRef recovered = uterm_rdma_session_prepare("rdma_sim0", true, 0, &ep_ok, &code, err, sizeof(err));
    CHECK(recovered != NULL);
    if (recovered) uterm_rdma_session_close(recovered);
    CHECK_EQ(uterm_rdma_sim_qp_count(0), 0);
    CHECK_EQ(uterm_rdma_sim_violations(), 0);
}

// MARK: - 3. Hardware 1024-MTU SQ ring depth & In-Flight DMA Canary Hash detector

static void test_sq_ring_limit_and_async_canary_trap(void) {
    // Slow 1 Gbps wire so 1 MiB stays in-flight in the async DMA engine for ~8.3 ms.
    CHECK_EQ(uterm_rdma_sim_reset(2, 1, 2000, 0), 0);

    int num_devs = 0;
    struct ibv_device **devs = uterm_rdma_sim_get_device_list(&num_devs);
    CHECK(devs != NULL && num_devs >= 2);
    struct ibv_context *ctx0 = uterm_rdma_sim_open_device(devs[0]);
    struct ibv_context *ctx1 = uterm_rdma_sim_open_device(devs[1]);
    CHECK(ctx0 != NULL && ctx1 != NULL);

    struct ibv_pd *pd0 = uterm_rdma_sim_alloc_pd(ctx0);
    struct ibv_pd *pd1 = uterm_rdma_sim_alloc_pd(ctx1);
    struct ibv_cq *cq0 = uterm_rdma_sim_create_cq(ctx0, 32, NULL, NULL, 0);
    struct ibv_cq *cq1 = uterm_rdma_sim_create_cq(ctx1, 32, NULL, NULL, 0);

    struct ibv_qp_init_attr qia;
    memset(&qia, 0, sizeof(qia));
    qia.send_cq = cq0;
    qia.recv_cq = cq0;
    qia.qp_type = IBV_QPT_UC;
    struct ibv_qp *qp0 = uterm_rdma_sim_create_qp(pd0, &qia);
    qia.send_cq = cq1;
    qia.recv_cq = cq1;
    struct ibv_qp *qp1 = uterm_rdma_sim_create_qp(pd1, &qia);
    CHECK(qp0 != NULL && qp1 != NULL);

    union ibv_gid gid0, gid1;
    CHECK_EQ(uterm_rdma_sim_query_gid(ctx0, 1, 0, &gid0), 0);
    CHECK_EQ(uterm_rdma_sim_query_gid(ctx1, 1, 0, &gid1), 0);

    struct ibv_qp_attr qa;
    memset(&qa, 0, sizeof(qa));
    qa.qp_state = IBV_QPS_INIT;
    qa.port_num = 1;
    CHECK_EQ(uterm_rdma_sim_modify_qp(qp0, &qa, IBV_QP_STATE | IBV_QP_PORT), 0);
    CHECK_EQ(uterm_rdma_sim_modify_qp(qp1, &qa, IBV_QP_STATE | IBV_QP_PORT), 0);

    memset(&qa, 0, sizeof(qa));
    qa.qp_state = IBV_QPS_RTR;
    qa.dest_qp_num = qp1->qp_num;
    qa.ah_attr.grh.dgid = gid1;
    CHECK_EQ(uterm_rdma_sim_modify_qp(qp0, &qa, IBV_QP_STATE | IBV_QP_DEST_QPN | IBV_QP_AV), 0);
    qa.dest_qp_num = qp0->qp_num;
    qa.ah_attr.grh.dgid = gid0;
    CHECK_EQ(uterm_rdma_sim_modify_qp(qp1, &qa, IBV_QP_STATE | IBV_QP_DEST_QPN | IBV_QP_AV), 0);

    memset(&qa, 0, sizeof(qa));
    qa.qp_state = IBV_QPS_RTS;
    CHECK_EQ(uterm_rdma_sim_modify_qp(qp0, &qa, IBV_QP_STATE), 0);
    CHECK_EQ(uterm_rdma_sim_modify_qp(qp1, &qa, IBV_QP_STATE), 0);

    const size_t chunk = 1024 * 1024;
    uint8_t *tx_buf = calloc(4, chunk);
    CHECK(tx_buf != NULL);
    struct ibv_mr *mr0 = uterm_rdma_sim_reg_mr(pd0, tx_buf, 4 * chunk, IBV_ACCESS_LOCAL_WRITE);
    CHECK(mr0 != NULL);

    // Post 3 x 1 MiB sends (768 <= 1023 MTU descriptors): all 3 succeed and remain genuinely in-flight!
    for (int i = 0; i < 3; i++) {
        struct ibv_sge sge = { .addr = (uintptr_t)(tx_buf + (size_t)i * chunk), .length = (uint32_t)chunk, .lkey = mr0->lkey };
        struct ibv_send_wr wr = { .wr_id = (uint64_t)(100 + i), .sg_list = &sge, .num_sge = 1, .opcode = IBV_WR_SEND, .send_flags = IBV_SEND_SIGNALED };
        struct ibv_send_wr *bad = NULL;
        CHECK_EQ(ibv_post_send(qp0, &wr, &bad), 0);
    }

    // Immediate CQ poll right after post_send must still return 0 (truly asynchronous DMA, NOT instant memcpy!).
    struct ibv_wc wc;
    CHECK_EQ(ibv_poll_cq(cq0, 1, &wc), 0);

    // 4th 1 MiB WQE overflows the 1023-descriptor hardware ring (1024 > 1023) -> ENOMEM!
    {
        struct ibv_sge sge = { .addr = (uintptr_t)(tx_buf + 3 * chunk), .length = (uint32_t)chunk, .lkey = mr0->lkey };
        struct ibv_send_wr wr = { .wr_id = 103, .sg_list = &sge, .num_sge = 1, .opcode = IBV_WR_SEND, .send_flags = IBV_SEND_SIGNALED };
        struct ibv_send_wr *bad = NULL;
        CHECK_EQ(ibv_post_send(qp0, &wr, &bad), ENOMEM);
    }

#if !defined(RUNNING_UNDER_TSAN)
    // Intentionally mutate byte 42 of in-flight slot 2 BEFORE TX CQE completes to verify Canary Hash catches it!
    // (Skipped under TSan because this intentional user-buffer race ALSO trips TSan's race detector by design.)
    tx_buf[2 * chunk + 42] ^= 0xFF;
#endif

    // Drain all 3 TX completions (~25 ms at 1 Gbps).
    int done = 0;
    uint64_t dl = test_now_ns() + 500000000ULL;
    while (done < 3 && test_now_ns() < dl) {
        int n = ibv_poll_cq(cq0, 1, &wc);
        if (n > 0) done += n;
        else usleep(500);
    }
    CHECK_EQ(done, 3);

#if !defined(RUNNING_UNDER_TSAN)
    CHECK_EQ(uterm_rdma_sim_violations(), 1);
#else
    CHECK_EQ(uterm_rdma_sim_violations(), 0);
#endif

    CHECK_EQ(uterm_rdma_sim_destroy_qp(qp0), 0);
    CHECK_EQ(uterm_rdma_sim_destroy_qp(qp1), 0);
    CHECK_EQ(uterm_rdma_sim_destroy_cq(cq0), 0);
    CHECK_EQ(uterm_rdma_sim_destroy_cq(cq1), 0);
    CHECK_EQ(uterm_rdma_sim_dereg_mr(mr0), 0);
    CHECK_EQ(uterm_rdma_sim_dealloc_pd(pd0), 0);
    CHECK_EQ(uterm_rdma_sim_dealloc_pd(pd1), 0);
    CHECK_EQ(uterm_rdma_sim_close_device(ctx0), 0);
    CHECK_EQ(uterm_rdma_sim_close_device(ctx1), 0);
    free(tx_buf);
}

// MARK: - 4. Isochronous QP1 Visual Preemption over Concurrent QP2 Bulk File Transfer

typedef struct {
    UTermRDMASessionRef sender;
    UTermRDMASessionRef receiver;
    int src_fd;
    uint64_t token;
    size_t length;
    int send_rc;
    int recv_rc;
    UTermRDMABulkResult send_res;
    UTermRDMABulkResult recv_res;
} BulkPairCtx;

static void *bulk_sender_thread(void *arg) {
    BulkPairCtx *c = (BulkPairCtx *)arg;
    char err[256] = {0};
    c->send_rc = uterm_rdma_bulk_send_fd(c->sender, c->src_fd, 0, c->length, c->token, 8000, &c->send_res, err, sizeof(err));
    return NULL;
}

static void *bulk_receiver_thread(void *arg) {
    BulkPairCtx *c = (BulkPairCtx *)arg;
    char err[256] = {0};
    c->recv_rc = uterm_rdma_bulk_finish_receive(c->receiver, c->token, 8000, &c->recv_res, err, sizeof(err));
    return NULL;
}

static void run_isoch_contention_case(bool reverse_bulk_direction) {
    // Constrained 4 Gbps link (~2.1 ms per 1 MiB chunk) so QP1 + QP2 genuinely contend on the shared wire!
    CHECK_EQ(uterm_rdma_sim_reset(2, 4, 2000, 2000), 0);

    UTermRDMALocalEndpoint host_ep, ctrl_ep;
    char err[256] = {0};
    int code = 0;
    UTermRDMASessionRef host = uterm_rdma_session_prepare("rdma_sim0", true, 0, &host_ep, &code, err, sizeof(err));
    UTermRDMASessionRef ctrl = uterm_rdma_session_prepare("rdma_sim1", false, host_ep.strip_bytes, &ctrl_ep, &code, err, sizeof(err));
    CHECK(host != NULL && ctrl != NULL);

    UTermRDMAPeerEndpoint p_for_ctrl, p_for_host;
    to_peer(&host_ep, &p_for_ctrl);
    to_peer(&ctrl_ep, &p_for_host);
    CHECK_EQ(uterm_rdma_session_connect(ctrl, &p_for_ctrl, 0, err, sizeof(err)), 0);
    CHECK_EQ(uterm_rdma_session_connect(host, &p_for_host, 1500, err, sizeof(err)), 0);

    char src_path[128], dst_path[128];
    snprintf(src_path, sizeof(src_path), "/tmp/uterm_isoch_src_%d_%d.bin", (int)getpid(), reverse_bulk_direction ? 1 : 0);
    snprintf(dst_path, sizeof(dst_path), "/tmp/uterm_isoch_dst_%d_%d.bin", (int)getpid(), reverse_bulk_direction ? 1 : 0);
    const size_t bulk_len = 24 * 1024 * 1024; // 24 x 1 MiB chunks (~50 ms wire time at 4 Gbps)
    uint8_t *buf = malloc(bulk_len);
    CHECK(buf != NULL);
    for (size_t i = 0; i < bulk_len; i++) buf[i] = (uint8_t)((i * 73U + 9U) & 0xFFU);
    int sfd = open(src_path, O_CREAT | O_TRUNC | O_RDWR, 0600);
    int dfd = open(dst_path, O_CREAT | O_TRUNC | O_RDWR, 0600);
    CHECK(sfd >= 0 && dfd >= 0);
    CHECK_EQ(write_all(sfd, buf, bulk_len), (ssize_t)bulk_len);
    free(buf);

    UTermRDMASessionRef bulk_tx = reverse_bulk_direction ? ctrl : host;
    UTermRDMASessionRef bulk_rx = reverse_bulk_direction ? host : ctrl;
    uint64_t token = 0;
    CHECK_EQ(uterm_rdma_bulk_prepare_receive(bulk_rx, dfd, 0, bulk_len, &token, err, sizeof(err)), 0);

    BulkPairCtx bctx = {
        .sender = bulk_tx,
        .receiver = bulk_rx,
        .src_fd = sfd,
        .token = token,
        .length = bulk_len,
        .send_rc = -1,
        .recv_rc = -1,
    };

    pthread_t t_tx, t_rx;
    CHECK_EQ(pthread_create(&t_rx, NULL, bulk_receiver_thread, &bctx), 0);
    CHECK_EQ(pthread_create(&t_tx, NULL, bulk_sender_thread, &bctx), 0);

    // Concurrently push 16 visual frames (both 120Hz-paced interactive dirty frames AND back-to-back burst frames!)
    uint32_t bpr = 0, total = 0;
    IOSurfaceRef surf = make_test_surface(800, 600, 0x44, &bpr, &total); // ~1.92 MiB (2 strips)
    CHECK(surf != NULL);
    uint64_t max_frame_us = 0;

    for (uint32_t seq = 1; seq <= 16; seq++) {
        UTermRDMAFrameSendParams fp = {
            .channel = 1, .slot = seq & 1U, .sequence = seq,
            .width = 800, .height = 600, .bytes_per_row = bpr,
            .pixel_format = 0x42475241U, .total_bytes = total,
            .dirty_strip_mask = (seq <= 2) ? 0x3ULL : 0x1ULL, // Full seed on slots 0/1, then 1-strip interactive echo!
            .capture_nanos = test_now_ns(),
        };
        UTermRDMAFrameSendResult sres;
        uint64_t t0 = test_now_ns();
        CHECK_EQ(uterm_rdma_session_send_surface(host, surf, &fp, &sres, err, sizeof(err)), 0);
        uint64_t dt_us = (test_now_ns() - t0) / 1000ULL;
        if (seq > 2 && dt_us > max_frame_us) max_frame_us = dt_us;

        UTermRDMAFrameReceiveResult rframe;
        CHECK_EQ(uterm_rdma_session_receive_frame(ctrl, 2000, &rframe, err, sizeof(err)), 1);
        if (rframe.surface) CFRelease(rframe.surface);

        // First 8 frames have a short 2 ms VBlank gap; last 8 frames are zero-gap continuous burst (anti-starvation test).
        if (seq <= 8) usleep(2000);
    }
    CFRelease(surf);

    pthread_join(t_tx, NULL);
    pthread_join(t_rx, NULL);
    close(sfd);
    close(dfd);
    unlink(src_path);
    unlink(dst_path);

    CHECK_EQ(bctx.send_rc, 0);
    CHECK_EQ(bctx.recv_rc, 0);
    CHECK_EQ(bctx.recv_res.bytes_transferred, bulk_len);
    CHECK_EQ(strcmp(bctx.send_res.sha256_hex, bctx.recv_res.sha256_hex), 0);

    // Confirm Isochronous QoS actively preempted QP2 during QP1 visual frames without starving QP2!
    uint64_t host_yields = uterm_rdma_session_isoch_preempt_count(host);
    uint64_t ctrl_yields = uterm_rdma_session_isoch_preempt_count(ctrl);
    CHECK((host_yields + ctrl_yields) > 0);

    uterm_rdma_session_close(host);
    uterm_rdma_session_close(ctrl);
    CHECK_EQ(uterm_rdma_sim_violations(), 0);
}

static void test_isoch_preemption_same_and_reverse_direction(void) {
    run_isoch_contention_case(false); // Host QP1 video TX + Host QP2 bulk TX (download)
    run_isoch_contention_case(true);  // Host QP1 video TX + Host QP2 bulk RX / Ctrl QP2 bulk TX (upload)
}

// MARK: - Runner

int main(int argc, char **argv) {
    g_self_exe = argv[0];
    if (argc >= 6 && strcmp(argv[1], "--worker-e2e-host") == 0) {
        return run_worker_e2e_host(atoi(argv[2]), atoi(argv[3]), argv[4], (size_t)strtoull(argv[5], NULL, 10));
    }
    if (argc >= 3 && strcmp(argv[1], "--worker-hold-qps") == 0) {
        return run_worker_hold_qps(atoi(argv[2]));
    }

    const char *filter = argc > 1 ? argv[1] : NULL;
    char shm_tag[64];
    snprintf(shm_tag, sizeof(shm_tag), "simtest_%d", (int)getpid());
    setenv("UTERM_FAKE_RDMA", "1", 1);
    setenv("UTERM_FAKE_RDMA_SHM", shm_tag, 1);

    struct {
        const char *name;
        void (*fn)(void);
    } cases[] = {
        { "cross_process_fork_e2e", test_cross_process_fork_e2e },
        { "sigkill_dead_owner_qp_reclamation", test_sigkill_dead_owner_qp_reclamation },
        { "sq_ring_limit_and_async_canary_trap", test_sq_ring_limit_and_async_canary_trap },
        { "isoch_preemption_same_and_reverse_direction", test_isoch_preemption_same_and_reverse_direction },
    };

    int ran = 0;
    for (size_t i = 0; i < sizeof(cases) / sizeof(cases[0]); i++) {
        if (filter && !strstr(cases[i].name, filter)) continue;
        g_current = cases[i].name;
        int before = g_failures;
        cases[i].fn();
        printf("  %s %s\n", (g_failures == before) ? "PASS" : "FAIL", cases[i].name);
        ran++;
    }

    char shm_file[256];
    snprintf(shm_file, sizeof(shm_file), "/tmp/uterm_rdma_sim_%u_%s.shm", (unsigned)getuid(), shm_tag);
    unlink(shm_file);

    printf("rdma_shm_sim_test: %d/%d passed (%d failures)\n", ran - g_failures, ran, g_failures);
    return g_failures == 0 ? 0 : 1;
}
