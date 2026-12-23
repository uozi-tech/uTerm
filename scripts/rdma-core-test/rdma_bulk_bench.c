// QP2 大文件通道的性能探针（假 verbs 的异步线速模式，两条会话在同一进程里互连）。不进 make test-rdma-core，手动跑：
//   scripts/rdma-core-test/bench.sh [线速 Gbps，默认 80] [文件 MiB，默认 2048]
// 量的是我们自己的代码（流控、线程交接、哈希、读写盘、画面抢占）。两端挤在一台 Mac 上，「线」是一次内存拷贝加等到
// 线速该到的时刻，QP 之间先来先走；真驱动怎么在 QP 之间分带宽没有实测过，绝对值只用来比改动前后。
#include "RDMABridgeCore.h"
#include "fake_verbs.h"

#include <errno.h>
#include <fcntl.h>
#include <mach/mach_time.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <unistd.h>

static uint64_t ns(void) {
    static mach_timebase_info_data_t tb;
    if (tb.denom == 0) mach_timebase_info(&tb);
    return (uint64_t)((__uint128_t)mach_absolute_time() * tb.numer / tb.denom);
}

static double cpu_seconds(void) {
    struct rusage u;
    getrusage(RUSAGE_SELF, &u);
    return (double)(u.ru_utime.tv_sec + u.ru_stime.tv_sec) + (double)(u.ru_utime.tv_usec + u.ru_stime.tv_usec) / 1e6 -
           (double)atomic_load(&fake_wire_cpu_ns) / 1e9;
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

typedef struct {
    UTermRDMASessionRef tx, rx;
    int src, dst;
    size_t len;
    uint64_t token;
    int prep_rc, tx_rc, rx_rc;
    UTermRDMABulkResult tx_res, rx_res;
    double seconds;
} Lane;

static void *lane_rx(void *arg) {
    Lane *l = arg;
    char err[256];
    l->rx_rc = uterm_rdma_bulk_finish_receive(l->rx, l->token, 10000, &l->rx_res, err, sizeof(err));
    return NULL;
}

/// 一趟完整的传输：接收端预挂 → 两端并行收发（和 App 里的顺序一样）。
static void *lane_main(void *arg) {
    Lane *l = arg;
    char err[256] = {0};
    uint64_t t0 = ns();
    l->prep_rc = uterm_rdma_bulk_prepare_receive(l->rx, l->dst, 0, l->len, &l->token, err, sizeof(err));
    if (l->prep_rc == 0) {
        pthread_t t;
        pthread_create(&t, NULL, lane_rx, l);
        l->tx_rc = uterm_rdma_bulk_send_fd(l->tx, l->src, 0, l->len, l->token, 10000, &l->tx_res, err, sizeof(err));
        if (l->tx_rc != 0) uterm_rdma_bulk_cancel_receive(l->rx, l->token);
        pthread_join(t, NULL);
    }
    l->seconds = (double)(ns() - t0) / 1e9;
    return NULL;
}

static bool lane_ok(const Lane *l) {
    return l->prep_rc == 0 && l->tx_rc == 0 && l->rx_rc == 0 && strcmp(l->tx_res.sha256_hex, l->rx_res.sha256_hex) == 0;
}

static int temp_file(size_t len) {
    char path[] = "/tmp/uterm-rdma-bench-XXXXXX";
    int fd = mkstemp(path);
    unlink(path);
    uint8_t *buf = malloc(1 << 20);
    arc4random_buf(buf, 1 << 20);
    for (size_t off = 0; off < len; off += 1 << 20) {
        memcpy(buf, &off, sizeof(off));
        if (pwrite(fd, buf, 1 << 20, (off_t)off) != 1 << 20) abort();
    }
    free(buf);
    return fd;
}

static int by_u64(const void *a, const void *b) {
    uint64_t x = *(const uint64_t *)a, y = *(const uint64_t *)b;
    return x < y ? -1 : x > y;
}

typedef struct {
    UTermRDMASessionRef host, ctrl;
    IOSurfaceRef surf;
    atomic_bool stop;
    uint64_t frame_us[4096], input_us[4096];
    int frames, inputs, errors;
} Video;

static uint32_t g_seq;

/// 120 Hz 推帧（每帧全脏）+ 每帧一条反向输入，量「发出到对端确认」与「输入到达」的耗时。
static void *video_main(void *arg) {
    Video *v = arg;
    char err[256];
    uint32_t w = (uint32_t)IOSurfaceGetWidth(v->surf), h = (uint32_t)IOSurfaceGetHeight(v->surf);
    uint32_t bpr = (uint32_t)IOSurfaceGetBytesPerRow(v->surf);
    while (!atomic_load(&v->stop) && v->frames < 4096) {
        uint64_t t0 = ns();
        UTermRDMAFrameSendParams p = {
            .channel = 1, .slot = v->frames % 3, .sequence = ++g_seq, .width = w, .height = h, .bytes_per_row = bpr,
            .pixel_format = 0x42475241U, .total_bytes = bpr * h, .dirty_strip_mask = UINT64_MAX, .capture_nanos = t0,
        };
        UTermRDMAFrameSendResult r;
        if (uterm_rdma_session_send_surface(v->host, v->surf, &p, &r, err, sizeof(err)) != 0) {
            v->errors++;
            break;
        }
        v->frame_us[v->frames++] = (ns() - t0) / 1000;
        UTermRDMAFrameReceiveResult f;
        if (uterm_rdma_session_receive_frame(v->ctrl, 1000, &f, err, sizeof(err)) == 1 && f.surface) CFRelease(f.surface);
        uint64_t t1 = ns();
        uint8_t in[32] = {1};
        UTermRDMAInputEvent ev;
        if (uterm_rdma_session_send_input(v->ctrl, 1, g_seq, in, sizeof(in), err, sizeof(err)) == 0 &&
            uterm_rdma_session_receive_input(v->host, 1000, &ev, err, sizeof(err)) == 1) {
            v->input_us[v->inputs++] = (ns() - t1) / 1000;
        }
        uint64_t next = t0 + 8333333ULL, now = ns();
        if (now < next) usleep((useconds_t)((next - now) / 1000));
    }
    return NULL;
}

static void report_video(const char *name, Video *v) {
    if (v->frames == 0) return;
    qsort(v->frame_us, (size_t)v->frames, sizeof(uint64_t), by_u64);
    qsort(v->input_us, (size_t)v->inputs, sizeof(uint64_t), by_u64);
    printf("%-34s %d 帧：帧 p50 %llu µs / p95 %llu µs / 最长 %llu µs；输入 p50 %llu µs / p95 %llu µs；出错 %d\n", name, v->frames,
           v->frame_us[v->frames / 2], v->frame_us[v->frames * 95 / 100], v->frame_us[v->frames - 1],
           v->inputs ? v->input_us[v->inputs / 2] : 0, v->inputs ? v->input_us[v->inputs * 95 / 100] : 0, v->errors);
}

static IOSurfaceRef make_surface(int32_t w, int32_t h) {
    int32_t bpe = 4;
    CFNumberRef n[3] = {CFNumberCreate(NULL, kCFNumberSInt32Type, &w), CFNumberCreate(NULL, kCFNumberSInt32Type, &h),
                        CFNumberCreate(NULL, kCFNumberSInt32Type, &bpe)};
    const void *k[3] = {kIOSurfaceWidth, kIOSurfaceHeight, kIOSurfaceBytesPerElement};
    CFDictionaryRef d = CFDictionaryCreate(NULL, k, (const void **)n, 3, &kCFTypeDictionaryKeyCallBacks,
                                           &kCFTypeDictionaryValueCallBacks);
    IOSurfaceRef s = IOSurfaceCreate(d);
    CFRelease(d);
    for (int i = 0; i < 3; i++) CFRelease(n[i]);
    IOSurfaceLock(s, 0, NULL);
    arc4random_buf(IOSurfaceGetBaseAddress(s), IOSurfaceGetAllocSize(s)); // 压不动，逼它走裸条带
    IOSurfaceUnlock(s, 0, NULL);
    return s;
}

static UTermRDMASessionRef g_host, g_ctrl;

static bool open_pair(int gbps) {
    atomic_store(&fake_wire_gbps, gbps);
    UTermRDMALocalEndpoint he, ce;
    UTermRDMAPeerEndpoint p;
    char err[256] = {0};
    int code = 0;
    g_host = uterm_rdma_session_prepare("rdma_fake0", true, 0, &he, &code, err, sizeof(err));
    g_ctrl = uterm_rdma_session_prepare("rdma_fake1", false, he.strip_bytes, &ce, &code, err, sizeof(err));
    if (!g_host || !g_ctrl) return false;
    to_peer(&he, &p);
    if (uterm_rdma_session_connect(g_ctrl, &p, 0, err, sizeof(err)) != 0) return false;
    to_peer(&ce, &p);
    return uterm_rdma_session_connect(g_host, &p, 1500, err, sizeof(err)) == 0;
}

static void close_pair(void) {
    uterm_rdma_session_close(g_ctrl);
    uterm_rdma_session_close(g_host);
}

static void run_lanes(const char *name, int gbps, size_t len, bool forward, bool backward, bool with_video) {
    if (!open_pair(gbps)) {
        printf("%s：建链失败\n", name);
        return;
    }
    int src = temp_file(len);
    char p1[] = "/tmp/uterm-rdma-bench-XXXXXX", p2[] = "/tmp/uterm-rdma-bench-XXXXXX";
    int d1 = mkstemp(p1), d2 = mkstemp(p2);
    unlink(p1);
    unlink(p2);
    Lane a = {.tx = g_host, .rx = g_ctrl, .src = src, .dst = d1, .len = len, .tx_rc = 1, .rx_rc = 1};
    Lane b = {.tx = g_ctrl, .rx = g_host, .src = src, .dst = d2, .len = len, .tx_rc = 1, .rx_rc = 1};
    static Video v;
    memset(&v, 0, sizeof(v));
    pthread_t ta, tb, tv;
    if (with_video) {
        v.host = g_host;
        v.ctrl = g_ctrl;
        v.surf = make_surface(2048, 1280); // 10 MiB
        pthread_create(&tv, NULL, video_main, &v);
        usleep(100000);
    }
    double cpu0 = cpu_seconds();
    uint64_t t0 = ns();
    if (forward) pthread_create(&ta, NULL, lane_main, &a);
    if (backward) pthread_create(&tb, NULL, lane_main, &b);
    if (forward) pthread_join(ta, NULL);
    if (backward) pthread_join(tb, NULL);
    double secs = (double)(ns() - t0) / 1e9, cpu = cpu_seconds() - cpu0;
    if (!forward && !backward) {
        usleep(1000000);
    }
    if (with_video) {
        atomic_store(&v.stop, true);
        pthread_join(tv, NULL);
        CFRelease(v.surf);
    }
    size_t moved = (forward && lane_ok(&a) ? len : 0) + (backward && lane_ok(&b) ? len : 0);
    if (forward || backward) {
        printf("%-34s ", name);
        if (forward) printf("去程 %s ", lane_ok(&a) ? "成" : "失败");
        if (backward) printf("回程 %s ", lane_ok(&b) ? "成" : "失败");
        printf("合计 %.2f GB/s（%.0f ms，CPU %.2f s）\n", (double)moved / secs / 1e9, secs * 1000, cpu);
    }
    report_video(name, &v);
    close(src);
    close(d1);
    close(d2);
    close_pair();
}

static void run_small_files(int gbps) {
    if (!open_pair(gbps)) return;
    size_t len = 2 << 20;
    int src = temp_file(len);
    char p1[] = "/tmp/uterm-rdma-bench-XXXXXX";
    int dst = mkstemp(p1);
    unlink(p1);
    int ok = 0;
    uint64_t t0 = ns();
    for (int i = 0; i < 200; i++) {
        Lane a = {.tx = g_host, .rx = g_ctrl, .src = src, .dst = dst, .len = len, .tx_rc = 1, .rx_rc = 1};
        lane_main(&a);
        ok += lane_ok(&a);
    }
    printf("%-34s %d/200 成，每个 %.0f µs\n", "连续 200 个 2 MiB 小文件", ok, (double)(ns() - t0) / 200e3);
    close(src);
    close(dst);
    close_pair();
}

static void run_idle(int gbps) {
    if (!open_pair(gbps)) return;
    int src = temp_file(4 << 20), dst = temp_file(4 << 20);
    Lane a = {.tx = g_host, .rx = g_ctrl, .src = src, .dst = dst, .len = 4 << 20, .tx_rc = 1, .rx_rc = 1};
    lane_main(&a);
    usleep(2500000);
    double cpu0 = cpu_seconds();
    usleep(5000000);
    printf("%-34s 5 s 用 CPU %.0f ms（两端合计）\n", "传完之后空闲", (cpu_seconds() - cpu0) * 1000);
    close(src);
    close(dst);
    close_pair();
}

int main(int argc, char **argv) {
    int gbps = argc > 1 ? atoi(argv[1]) : 80;
    size_t len = (size_t)(argc > 2 ? atoi(argv[2]) : 2048) << 20;
    printf("仿真线速 %d Gbps，文件 %zu MiB\n", gbps, len >> 20);
    for (int i = 0; i < 3; i++) run_lanes("单向", gbps, len, true, false, false);
    for (int i = 0; i < 3; i++) run_lanes("双向同时", gbps, len, true, true, false);
    run_lanes("只有画面", gbps, len, false, false, true);
    run_lanes("画面 + 同向文件", gbps, len, true, false, true);
    run_lanes("画面 + 反向文件", gbps, len, false, true, true);
    run_lanes("画面 + 双向文件", gbps, len, true, true, true);
    run_small_files(gbps);
    run_idle(gbps);
    return 0;
}
