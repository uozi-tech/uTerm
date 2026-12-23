// RDMABridgeCore.c 的硬件无关测试：两个会话在同一进程里经假 verbs（fake_verbs.c）连起来。
// 直接 #include 被测的 .c，测试可以用它的内部类型（拼控制包、改帧状态），生产代码不为测试加任何抽象。
//
// 跑法：make test-rdma-core（ASan + UBSan 一遍、TSan 一遍）。单独跑某一条：./rdma_core_test <名字的子串>。
#include "RDMABridgeCore.c"

#include "fake_verbs.h"

#include <sys/mman.h>
#include <sys/resource.h>

static int g_failures;
static const char *g_current;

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

static void sleep_ms(unsigned ms) { usleep(ms * 1000U); }

typedef struct {
    UTermRDMASessionRef host;  // 被控端：发像素、收输入
    UTermRDMASessionRef ctrl;  // 主控端：收像素、发输入
    UTermRDMALocalEndpoint host_ep;
    UTermRDMALocalEndpoint ctrl_ep;
} Pair;

static void to_peer(const UTermRDMALocalEndpoint *l, UTermRDMAPeerEndpoint *p) {
    memset(p, 0, sizeof(*p));
    memcpy(p->gid_hex, l->gid_hex, sizeof(p->gid_hex));
    p->control_qpn = l->control_qpn;
    p->control_psn = l->control_psn;
    p->pixel_qpn = l->pixel_qpn;
    p->pixel_psn = l->pixel_psn;
    p->mtu = l->mtu;
    p->bulk_qpn = l->bulk_qpn;
    p->bulk_psn = l->bulk_psn;
}

static bool prepare_pair(Pair *pr) {
    memset(pr, 0, sizeof(*pr));
    char err[256] = {0};
    int e = 0;
    pr->host = uterm_rdma_session_prepare("rdma_fake0", true, 0, &pr->host_ep, &e, err, sizeof(err));
    if (!pr->host) {
        fprintf(stderr, "  host prepare failed: %s (%d)\n", err, e);
        return false;
    }
    pr->ctrl = uterm_rdma_session_prepare("rdma_fake1", false, pr->host_ep.strip_bytes, &pr->ctrl_ep, &e, err,
                                          sizeof(err));
    if (!pr->ctrl) {
        fprintf(stderr, "  ctrl prepare failed: %s (%d)\n", err, e);
        uterm_rdma_session_close(pr->host);
        return false;
    }
    return true;
}

static bool connect_pair(Pair *pr) {
    if (!prepare_pair(pr)) return false;
    char err[256] = {0};
    UTermRDMAPeerEndpoint p;
    to_peer(&pr->host_ep, &p);
    int rc = uterm_rdma_session_connect(pr->ctrl, &p, 0, err, sizeof(err));
    if (rc != 0) {
        fprintf(stderr, "  ctrl connect failed: %s (%d)\n", err, rc);
        return false;
    }
    to_peer(&pr->ctrl_ep, &p);
    rc = uterm_rdma_session_connect(pr->host, &p, 1000, err, sizeof(err));
    if (rc != 0) {
        fprintf(stderr, "  host connect failed: %s (%d)\n", err, rc);
        return false;
    }
    return true;
}

static void close_pair(Pair *pr) {
    if (pr->ctrl) uterm_rdma_session_close(pr->ctrl);
    if (pr->host) uterm_rdma_session_close(pr->host);
    pr->ctrl = pr->host = NULL;
}

static void check_clean_fabric(void) {
    CHECK_EQ(fake_qp_count(0), 0);
    CHECK_EQ(fake_qp_count(1), 0);
    CHECK_EQ(fake_live_mr_count(), 0);
    CHECK_EQ(atomic_load(&fake_violations), 0);
}

static IOSurfaceRef make_surface(uint32_t w, uint32_t h) {
    int32_t wv = (int32_t)w, hv = (int32_t)h, bpe = 4, bpr = (int32_t)(w * 4), fmt = (int32_t)RDMA_PIXEL_FORMAT_BGRA;
    CFNumberRef n[5] = {
        CFNumberCreate(NULL, kCFNumberSInt32Type, &wv), CFNumberCreate(NULL, kCFNumberSInt32Type, &hv),
        CFNumberCreate(NULL, kCFNumberSInt32Type, &bpe), CFNumberCreate(NULL, kCFNumberSInt32Type, &bpr),
        CFNumberCreate(NULL, kCFNumberSInt32Type, &fmt),
    };
    const void *keys[5] = {kIOSurfaceWidth, kIOSurfaceHeight, kIOSurfaceBytesPerElement, kIOSurfaceBytesPerRow,
                           kIOSurfacePixelFormat};
    CFDictionaryRef d = CFDictionaryCreate(NULL, keys, (const void **)n, 5, &kCFTypeDictionaryKeyCallBacks,
                                           &kCFTypeDictionaryValueCallBacks);
    for (int i = 0; i < 5; i++) CFRelease(n[i]);
    IOSurfaceRef s = IOSurfaceCreate(d);
    CFRelease(d);
    return s;
}

static void fill_surface(IOSurfaceRef s, uint8_t seed, size_t from, size_t len) {
    IOSurfaceLock(s, 0, NULL);
    uint8_t *b = IOSurfaceGetBaseAddress(s);
    for (size_t i = 0; i < len; i++) b[from + i] = (uint8_t)(seed + (i * 7) % 251);
    IOSurfaceUnlock(s, 0, NULL);
}

static bool surface_matches(IOSurfaceRef got, IOSurfaceRef want, size_t len) {
    IOSurfaceLock(got, kIOSurfaceLockReadOnly, NULL);
    IOSurfaceLock(want, kIOSurfaceLockReadOnly, NULL);
    bool same = memcmp(IOSurfaceGetBaseAddress(got), IOSurfaceGetBaseAddress(want), len) == 0;
    IOSurfaceUnlock(want, kIOSurfaceLockReadOnly, NULL);
    IOSurfaceUnlock(got, kIOSurfaceLockReadOnly, NULL);
    return same;
}

static UTermRDMAFrameSendParams params_for(IOSurfaceRef s, uint32_t channel, uint32_t slot, uint32_t seq, uint64_t mask) {
    UTermRDMAFrameSendParams p;
    memset(&p, 0, sizeof(p));
    p.channel = channel;
    p.slot = slot;
    p.sequence = seq;
    p.width = (uint32_t)IOSurfaceGetWidth(s);
    p.height = (uint32_t)IOSurfaceGetHeight(s);
    p.bytes_per_row = (uint32_t)IOSurfaceGetBytesPerRow(s);
    p.pixel_format = RDMA_PIXEL_FORMAT_BGRA;
    p.total_bytes = p.bytes_per_row * p.height;
    p.dirty_strip_mask = mask;
    p.capture_nanos = now_ns();
    return p;
}

static int send_frame(Pair *pr, IOSurfaceRef s, uint32_t channel, uint32_t slot, uint32_t seq, uint64_t mask,
                      UTermRDMAFrameSendResult *res) {
    UTermRDMAFrameSendParams p = params_for(s, channel, slot, seq, mask);
    char err[256] = {0};
    int rc = uterm_rdma_session_send_surface(pr->host, s, &p, res, err, sizeof(err));
    if (rc != 0) fprintf(stderr, "  (send rc=%d %s)\n", rc, err);
    return rc;
}

static int recv_frame(Pair *pr, uint32_t timeout_ms, UTermRDMAFrameReceiveResult *f) {
    char err[256] = {0};
    return uterm_rdma_session_receive_frame(pr->ctrl, timeout_ms, f, err, sizeof(err));
}

// MARK: - Frames

static void test_frame_roundtrip_and_needs_full(void) {
    Pair pr;
    CHECK(connect_pair(&pr));
    IOSurfaceRef src = make_surface(1024, 1024); // 4 MiB = 4 strips
    fill_surface(src, 11, 0, 4u << 20);
    UTermRDMAFrameSendResult res;
    CHECK_EQ(send_frame(&pr, src, 1, 0, 1, UINT64_MAX, &res), 0);
    CHECK_EQ(res.flags, 0);
    UTermRDMAFrameReceiveResult f;
    CHECK_EQ(recv_frame(&pr, 1000, &f), 1);
    CHECK(f.surface && surface_matches(f.surface, src, 4u << 20));
    if (f.surface) CFRelease(f.surface);

    // 槽位 1 第一次用、只发 1 条：新 surface 不能交出半帧，ACK 要求发全帧。
    fill_surface(src, 99, 1u << 20, 1u << 20);
    CHECK_EQ(send_frame(&pr, src, 1, 1, 2, 0x2, &res), 0);
    CHECK(res.flags & UTERM_RDMA_SEND_NEEDS_FULL_FRAME);
    CHECK_EQ(recv_frame(&pr, 100, &f), 0);

    CHECK_EQ(send_frame(&pr, src, 1, 1, 3, UINT64_MAX, &res), 0);
    CHECK_EQ(res.flags, 0);
    CHECK_EQ(recv_frame(&pr, 1000, &f), 1);
    CHECK_EQ(f.slot, 1);
    CHECK(f.surface && surface_matches(f.surface, src, 4u << 20));
    if (f.surface) CFRelease(f.surface);

    // 已有全帧的槽位：局部更新照常交付。
    fill_surface(src, 5, 3u << 20, 1u << 20);
    CHECK_EQ(send_frame(&pr, src, 1, 0, 4, 0x8, &res), 0);
    CHECK_EQ(res.flags, 0);
    CHECK_EQ(recv_frame(&pr, 1000, &f), 1);
    if (f.surface) {
        IOSurfaceLock(f.surface, kIOSurfaceLockReadOnly, NULL);
        IOSurfaceLock(src, kIOSurfaceLockReadOnly, NULL);
        CHECK(memcmp((uint8_t *)IOSurfaceGetBaseAddress(f.surface) + (3u << 20),
                     (uint8_t *)IOSurfaceGetBaseAddress(src) + (3u << 20), 1u << 20) == 0);
        IOSurfaceUnlock(src, kIOSurfaceLockReadOnly, NULL);
        IOSurfaceUnlock(f.surface, kIOSurfaceLockReadOnly, NULL);
        CFRelease(f.surface);
    }
    CFRelease(src);
    close_pair(&pr);
    check_clean_fabric();
}

static void test_small_frame_staging(void) {
    Pair pr;
    CHECK(connect_pair(&pr));
    IOSurfaceRef src = make_surface(64, 64);
    fill_surface(src, 3, 0, 64 * 64 * 4);
    UTermRDMAFrameSendResult res;
    CHECK_EQ(send_frame(&pr, src, 7, 0, 1, 0, &res), 0);
    UTermRDMAFrameReceiveResult f;
    CHECK_EQ(recv_frame(&pr, 1000, &f), 1);
    CHECK(f.surface && surface_matches(f.surface, src, 64 * 64 * 4));
    if (f.surface) CFRelease(f.surface);
    CFRelease(src);
    close_pair(&pr);
    check_clean_fabric();
}

static void test_receiver_pool_overflow_forces_full_frame(void) {
    Pair pr;
    CHECK(connect_pair(&pr));
    IOSurfaceRef src = make_surface(64, 64);
    fill_surface(src, 1, 0, 64 * 64 * 4);
    UTermRDMAFrameSendResult res;
    uint32_t seq = 1;
    // 50 路 × 2 槽 = 100 > 池子 84 格：小画面没登记 MR，最早的会被放掉腾格子。
    for (uint32_t ch = 0; ch < 50; ch++) {
        for (uint32_t slot = 0; slot < 2; slot++) {
            CHECK_EQ(send_frame(&pr, src, ch, slot, seq++, UINT64_MAX, &res), 0);
            UTermRDMAFrameReceiveResult f;
            if (recv_frame(&pr, 1000, &f) == 1 && f.surface) CFRelease(f.surface);
        }
    }
    // 通道 0 槽 0 已被淘汰：小帧本身只有 1 条，算全帧，所以用一个 4 MiB 的帧验局部更新。
    IOSurfaceRef big = make_surface(1024, 1024);
    fill_surface(big, 2, 0, 4u << 20);
    CHECK_EQ(send_frame(&pr, big, 0, 0, seq++, UINT64_MAX, &res), 0); // 换尺寸 → 新 surface，全帧 → 交付
    UTermRDMAFrameReceiveResult f;
    CHECK_EQ(recv_frame(&pr, 1000, &f), 1);
    if (f.surface) CFRelease(f.surface);
    // 换成小尺寸再换回来：拿回的是备用块，内容早过时了。这时发局部帧必须要求全帧、不交付。
    CHECK_EQ(send_frame(&pr, src, 0, 0, seq++, UINT64_MAX, &res), 0);
    if (recv_frame(&pr, 1000, &f) == 1 && f.surface) CFRelease(f.surface);
    CHECK_EQ(send_frame(&pr, big, 0, 0, seq++, 0x1, &res), 0);
    CHECK(res.flags & UTERM_RDMA_SEND_NEEDS_FULL_FRAME);
    CHECK_EQ(recv_frame(&pr, 100, &f), 0);
    CFRelease(big);
    CFRelease(src);
    close_pair(&pr);
    check_clean_fabric();
}

static void test_busy_surface_is_not_overwritten(void) {
    Pair pr;
    CHECK(connect_pair(&pr));
    IOSurfaceRef src = make_surface(1024, 1024);
    fill_surface(src, 40, 0, 4u << 20);
    UTermRDMAFrameSendResult res;
    CHECK_EQ(send_frame(&pr, src, 1, 0, 1, UINT64_MAX, &res), 0);
    UTermRDMAFrameReceiveResult held;
    CHECK_EQ(recv_frame(&pr, 1000, &held), 1);
    if (!held.surface) {
        close_pair(&pr);
        return;
    }
    // App 正在显示这一块（CVPixelBuffer / 图层会这样递增 use count）。
    IOSurfaceIncrementUseCount(held.surface);
    IOSurfaceRef snapshot = make_surface(1024, 1024);
    fill_surface(snapshot, 40, 0, 4u << 20);

    fill_surface(src, 77, 0, 1u << 20);
    CHECK_EQ(send_frame(&pr, src, 1, 0, 2, 0x1, &res), 0);
    UTermRDMAFrameReceiveResult next;
    CHECK_EQ(recv_frame(&pr, 1000, &next), 1);
    CHECK(surface_matches(held.surface, snapshot, 4u << 20)); // 在用的那块一个字节都没被改
    CHECK(next.surface && next.surface != held.surface);
    if (next.surface) {
        CHECK(surface_matches(next.surface, src, 4u << 20)); // 新块 = 旧内容 + 这次的脏条带
        CFRelease(next.surface);
    }
    IOSurfaceDecrementUseCount(held.surface);
    CFRelease(held.surface);
    CFRelease(snapshot);
    CFRelease(src);
    close_pair(&pr);
    check_clean_fabric();
}

/// App 一直攥着画面时接收端要反复换块：备用的轮着用，不注销、也不越换越多。
/// 注销后再登记会重用登记号，真驱动随即打断整条通道（刚接上 RDMA 约 1 s 就掉回 HEVC 6 s 的原因，2026-12-17）。
static void test_surface_swaps_never_recycle_registrations(void) {
    Pair pr;
    CHECK(connect_pair(&pr));
    IOSurfaceRef src = make_surface(1024, 1024);
    fill_surface(src, 3, 0, 4u << 20);
    UTermRDMAFrameSendResult res;
    UTermRDMAFrameReceiveResult held = {0};
    int settled = 0;
    for (uint32_t seq = 1; seq <= 40; seq++) {
        fill_surface(src, (uint8_t)seq, (seq % 4) * (1u << 20), 1u << 20);
        CHECK_EQ(send_frame(&pr, src, 1, seq % 2, seq, seq <= 2 ? UINT64_MAX : 0xF, &res), 0);
        UTermRDMAFrameReceiveResult f;
        CHECK_EQ(recv_frame(&pr, 1000, &f), 1);
        if (!f.surface) break;
        CHECK(surface_matches(f.surface, src, 4u << 20));
        // 显示着这一块，直到下一块上屏。
        IOSurfaceIncrementUseCount(f.surface);
        if (held.surface) {
            IOSurfaceDecrementUseCount(held.surface);
            CFRelease(held.surface);
        }
        held = f;
        if (seq == 10) settled = fake_live_mr_count();
    }
    CHECK_EQ(fake_live_mr_count(), settled); // 头几帧之后不再登记新的
    if (held.surface) {
        IOSurfaceDecrementUseCount(held.surface);
        CFRelease(held.surface);
    }
    CFRelease(src);
    close_pair(&pr);
    check_clean_fabric();
}

/// 窗口一直拖着改尺寸：两端每个尺寸都是新 surface。登记名额用光之前照常收发，用光时这一帧明确失败
/// （上层换一条新会话），绝不靠注销旧的腾位置。
static void test_endless_resizing_keeps_streaming_after_registrations_run_out(void) {
    Pair pr;
    CHECK(connect_pair(&pr));
    UTermRDMAFrameSendResult res;
    // 一直拖着改窗口尺寸：登记名额早就用光了，两个方向都还要能出画面（条带经已登记的缓冲转一道），会话不断、不回收登记号。
    for (uint32_t step = 0; step < 120; step++) {
        IOSurfaceRef src = make_surface(1024, 512 + step * 8);
        fill_surface(src, (uint8_t)step, 0, IOSurfaceGetAllocSize(src));
        const bool reverse = step & 1;
        UTermRDMAFrameSendParams p = params_for(src, reverse ? 2 : 1, 0, step + 1, UINT64_MAX);
        char err[128] = {0};
        CHECK_EQ(uterm_rdma_session_send_surface(reverse ? pr.ctrl : pr.host, src, &p, &res, err, sizeof(err)), 0);
        UTermRDMAFrameReceiveResult f;
        CHECK_EQ(uterm_rdma_session_receive_frame(reverse ? pr.host : pr.ctrl, 1000, &f, err, sizeof(err)), 1);
        if (f.surface) {
            CHECK(surface_matches(f.surface, src, p.total_bytes));
            CFRelease(f.surface);
        }
        CFRelease(src);
        if (g_failures) break;
    }
    CHECK(atomic_load(&pr.host->sender_mr_total) + atomic_load(&pr.host->rx_mr_total) <= RDMA_MR_CACHE_BUDGET);
    // 名额用光之后，局部脏帧也对：只发一条带，其余沿用上一帧。
    IOSurfaceRef src = make_surface(1024, 1900);
    fill_surface(src, 3, 0, IOSurfaceGetAllocSize(src));
    CHECK_EQ(send_frame(&pr, src, 5, 0, 500, UINT64_MAX, &res), 0);
    UTermRDMAFrameReceiveResult f;
    CHECK_EQ(recv_frame(&pr, 1000, &f), 1);
    if (f.surface) CFRelease(f.surface);
    fill_surface(src, 9, 2u << 20, 1u << 20);
    CHECK_EQ(send_frame(&pr, src, 5, 0, 501, 1u << 2, &res), 0);
    CHECK_EQ(res.transferred_bytes, 1u << 20);
    CHECK_EQ(recv_frame(&pr, 1000, &f), 1);
    if (f.surface) {
        CHECK(surface_matches(f.surface, src, 1024u * 4u * 1900u));
        CFRelease(f.surface);
    }
    CFRelease(src);
    close_pair(&pr);
    check_clean_fabric();
}

static void test_error_cqe_on_pixel_recv_fails_frame(void) {
    Pair pr;
    CHECK(connect_pair(&pr));
    IOSurfaceRef src = make_surface(1024, 1024);
    atomic_store(&fake_error_next_recv_min_len, 1 << 20);
    UTermRDMAFrameSendResult res;
    int rc = send_frame(&pr, src, 1, 0, 1, UINT64_MAX, &res);
    CHECK(rc != 0);
    UTermRDMAFrameReceiveResult f;
    CHECK(recv_frame(&pr, 2000, &f) < 0);
    atomic_store(&fake_error_next_recv_min_len, 0);
    CFRelease(src);
    close_pair(&pr);
    check_clean_fabric();
}

static void test_short_strip_fails_frame(void) {
    Pair pr;
    CHECK(connect_pair(&pr));
    IOSurfaceRef src = make_surface(1024, 1024);
    atomic_store(&fake_shorten_next_send_min_len, 1 << 20);
    UTermRDMAFrameSendResult res;
    CHECK(send_frame(&pr, src, 1, 0, 1, UINT64_MAX, &res) != 0);
    UTermRDMAFrameReceiveResult f;
    CHECK(recv_frame(&pr, 2000, &f) < 0);
    atomic_store(&fake_shorten_next_send_min_len, 0);
    CFRelease(src);
    close_pair(&pr);
    check_clean_fabric();
}

// MARK: - Hostile peer values

/// 从被控端会话直接发一个拼好的 FRAME_BEGIN，看主控端会不会拒绝（会话报错，而不是越界写）。
static void expect_begin_rejected(void (*mutate)(RDMACtrlPacket *), const char *what) {
    Pair pr;
    CHECK(connect_pair(&pr));
    RDMACtrlPacket b;
    init_ctrl_packet(&b, RDMA_PKT_FRAME_BEGIN);
    b.channel = 1;
    b.sequence = 1;
    b.width = 64;
    b.height = 64;
    b.bytes_per_row = 256;
    b.pixel_format = RDMA_PIXEL_FORMAT_BGRA;
    b.total_bytes = 64 * 256;
    b.strip_bytes = pr.host->strip_bytes;
    b.strip_count = 1;
    mutate(&b);
    CHECK_EQ(send_ctrl_packet(pr.host, &b), 0);
    UTermRDMAFrameReceiveResult f;
    char err[256] = {0};
    int rc = uterm_rdma_session_receive_frame(pr.ctrl, 2000, &f, err, sizeof(err));
    if (rc >= 0) fprintf(stderr, "  [%s] not rejected (rc=%d)\n", what, rc);
    CHECK(rc < 0);
    close_pair(&pr);
    check_clean_fabric();
}

static void m_zero_width(RDMACtrlPacket *b) { b->width = 0; }
static void m_huge_total(RDMACtrlPacket *b) { b->total_bytes = 0xFFFFFFF0u; }
static void m_total_beyond_rows(RDMACtrlPacket *b) { b->total_bytes = b->bytes_per_row * b->height + 4; }
static void m_wrong_strip(RDMACtrlPacket *b) { b->strip_bytes = 4096; }
static void m_bad_format(RDMACtrlPacket *b) { b->pixel_format = 0x12345678; }
static void m_bad_slot(RDMACtrlPacket *b) { b->slot = 9; }
static void m_narrow_rows(RDMACtrlPacket *b) { b->bytes_per_row = 8; }
static void m_unknown_flag(RDMACtrlPacket *b) { b->flags = 0x80; }
static void m_lz4_status_beyond(RDMACtrlPacket *b) {
    b->flags = RDMA_FRAME_FLAG_LZ4_PACKED;
    b->strip_count = 1;
    b->status = 2u << 20;
}

static void test_hostile_frame_headers_rejected(void) {
    expect_begin_rejected(m_zero_width, "zero width");
    expect_begin_rejected(m_huge_total, "huge total");
    expect_begin_rejected(m_total_beyond_rows, "total beyond rows");
    expect_begin_rejected(m_wrong_strip, "wrong strip");
    expect_begin_rejected(m_bad_format, "bad format");
    expect_begin_rejected(m_bad_slot, "bad slot");
    expect_begin_rejected(m_narrow_rows, "narrow rows");
    expect_begin_rejected(m_unknown_flag, "unknown flag");
    expect_begin_rejected(m_lz4_status_beyond, "lz4 status beyond strips");
}

/// LZ4 打包里的条目写出界：拼一个合法帧头 + 一条打包数据，条目的 dst_offset 指到帧外。
static void test_hostile_lz4_entry_rejected(void) {
    Pair pr;
    CHECK(connect_pair(&pr));
    UTermRDMASessionRef h = pr.host;
    uint32_t strip = h->strip_bytes;
    RDMALZ4PackHeader ph = {.magic = RDMA_LZ4_PACK_MAGIC, .num_entries = 1};
    // 条目本身完整（4 KiB 原样数据都在包里），只有落点越界：只有 dst 边界检查能拦住它。
    RDMALZ4EntryHeader eh = {.dst_offset = 60u << 20, .raw_len = 4096, .cmp_len = 0};
    memset(h->lz4_buf, 0, strip);
    memcpy(h->lz4_buf, &ph, sizeof(ph));
    memcpy(h->lz4_buf + sizeof(ph), &eh, sizeof(eh));

    RDMACtrlPacket b;
    init_ctrl_packet(&b, RDMA_PKT_FRAME_BEGIN);
    b.flags = RDMA_FRAME_FLAG_LZ4_PACKED;
    b.channel = 1;
    b.sequence = 42;
    b.width = 1024;
    b.height = 1024;
    b.bytes_per_row = 4096;
    b.pixel_format = RDMA_PIXEL_FORMAT_BGRA;
    b.total_bytes = 4u << 20;
    b.strip_bytes = strip;
    b.strip_count = 1;
    b.status = (uint32_t)(sizeof(ph) + sizeof(eh) + 4096);
    b.dirty_strip_mask = UINT64_MAX;
    atomic_store(&h->active_frame_credits, 0);
    atomic_store(&h->active_frame_seq, 42);
    CHECK_EQ(send_ctrl_packet(h, &b), 0);
    uint64_t dl = now_ns() + 1000000000ULL;
    while (atomic_load(&h->active_frame_credits) == 0 && now_ns() < dl) {}
    CHECK(atomic_load(&h->active_frame_credits) > 0);
    CHECK_EQ(post_send_buf(h, h->pixel_qp, h->lz4_mr, h->lz4_buf, strip, 0x3000), 0);
    UTermRDMAFrameReceiveResult f;
    char err[256] = {0};
    CHECK(uterm_rdma_session_receive_frame(pr.ctrl, 2000, &f, err, sizeof(err)) < 0);
    atomic_store(&h->active_frame_seq, 0);
    close_pair(&pr);
    check_clean_fabric();
}

static void test_invalid_peer_endpoint_rejected(void) {
    Pair pr;
    CHECK(prepare_pair(&pr));
    char err[256];
    UTermRDMAPeerEndpoint p;
    to_peer(&pr.host_ep, &p);
    p.mtu = 12345;
    CHECK_EQ(uterm_rdma_session_connect(pr.ctrl, &p, 0, err, sizeof(err)), -EINVAL);
    to_peer(&pr.host_ep, &p);
    memcpy(p.gid_hex, "zz000000000000000000000000000000", 33);
    CHECK_EQ(uterm_rdma_session_connect(pr.ctrl, &p, 0, err, sizeof(err)), -EINVAL);
    to_peer(&pr.host_ep, &p);
    p.control_qpn = 0x1000000;
    CHECK_EQ(uterm_rdma_session_connect(pr.ctrl, &p, 0, err, sizeof(err)), -EINVAL);
    close_pair(&pr);
    check_clean_fabric();
}

// MARK: - Version gate

/// 模拟旧版本主控端：QP 迁到 RTS，但不起新版控制线程，由测试线程回一个不带 v2 位的 PONG。
typedef struct {
    UTermRDMASessionRef s;
    atomic_bool stop;
} OldPeer;

static void *old_controller_main(void *arg) {
    OldPeer *op = arg;
    while (!atomic_load(&op->stop)) {
        RDMACtrlPacket pkt;
        if (poll_ctrl_packet(op->s, &pkt) > 0 && pkt.type == RDMA_PKT_PING) {
            RDMACtrlPacket pong;
            init_ctrl_packet(&pong, RDMA_PKT_PONG);
            pong.flags = RDMA_CAP_LZ4_PACKED | RDMA_CAP_BULK_MERKLE_V2; // 2043 版的标志
            pong.sequence = pkt.sequence;
            send_ctrl_packet(op->s, &pong);
        }
    }
    return NULL;
}

static void raw_rts(UTermRDMASessionRef s, const UTermRDMALocalEndpoint *peer) {
    union ibv_gid g;
    hex_to_gid(peer->gid_hex, &g);
    transition_qp_to_rtr_rts(s->ctrl_qp, 1, 0, &g, peer->control_qpn, peer->control_psn, s->local_ctrl_psn, 4096);
    transition_qp_to_rtr_rts(s->pixel_qp, 1, 0, &g, peer->pixel_qpn, peer->pixel_psn, s->local_pixel_psn, 4096);
}

static void test_old_peer_versions_fall_back(void) {
    // 新被控端 ↔ 旧主控端：探活收到没有 v2 位的 PONG → -EPROTONOSUPPORT。
    Pair pr;
    CHECK(prepare_pair(&pr));
    raw_rts(pr.ctrl, &pr.host_ep);
    OldPeer op = {.s = pr.ctrl};
    pthread_t t;
    pthread_create(&t, NULL, old_controller_main, &op);
    char err[256];
    UTermRDMAPeerEndpoint p;
    to_peer(&pr.ctrl_ep, &p);
    CHECK_EQ(uterm_rdma_session_connect(pr.host, &p, 500, err, sizeof(err)), -EPROTONOSUPPORT);
    atomic_store(&op.stop, true);
    pthread_join(t, NULL);
    close_pair(&pr);
    check_clean_fabric();

    // 旧被控端 ↔ 新主控端：PING 没有 v2 位，新主控端不回 PONG（旧被控端探活超时、退回 HEVC）。
    CHECK(prepare_pair(&pr));
    to_peer(&pr.host_ep, &p);
    CHECK_EQ(uterm_rdma_session_connect(pr.ctrl, &p, 0, err, sizeof(err)), 0);
    raw_rts(pr.host, &pr.ctrl_ep);
    RDMACtrlPacket ping;
    init_ctrl_packet(&ping, RDMA_PKT_PING);
    ping.flags = RDMA_CAP_LZ4_PACKED | RDMA_CAP_BULK_MERKLE_V2;
    ping.sequence = 9;
    CHECK_EQ(send_ctrl_packet(pr.host, &ping), 0);
    bool got_pong = false;
    uint64_t dl = now_ns() + 300000000ULL;
    while (now_ns() < dl) {
        RDMACtrlPacket r;
        if (poll_ctrl_packet(pr.host, &r) > 0 && r.type == RDMA_PKT_PONG) got_pong = true;
    }
    CHECK(!got_pong);
    close_pair(&pr);
    check_clean_fabric();
}

// MARK: - Lifetime

typedef struct {
    Pair *pr;
    int rc;
    uint64_t token;
    int fd;
    uint64_t length;
    UTermRDMABulkResult result;
} Job;

static void *job_receive_frame(void *arg) {
    Job *j = arg;
    UTermRDMAFrameReceiveResult f;
    char err[128];
    j->rc = uterm_rdma_session_receive_frame(j->pr->ctrl, 5000, &f, err, sizeof(err));
    if (j->rc == 1 && f.surface) CFRelease(f.surface);
    return NULL;
}

static void *job_receive_input(void *arg) {
    Job *j = arg;
    UTermRDMAInputEvent ev;
    char err[128];
    j->rc = uterm_rdma_session_receive_input(j->pr->host, 5000, &ev, err, sizeof(err));
    return NULL;
}

static void *job_bulk_finish(void *arg) {
    Job *j = arg;
    char err[128];
    j->rc = uterm_rdma_bulk_finish_receive(j->pr->ctrl, j->token, 5000, &j->result, err, sizeof(err));
    return NULL;
}

static void *job_bulk_send(void *arg) {
    Job *j = arg;
    char err[128];
    j->rc = uterm_rdma_bulk_send_fd(j->pr->host, j->fd, 0, j->length, j->token, 5000, &j->result, err, sizeof(err));
    return NULL;
}

static void *job_measure_rtt(void *arg) {
    Job *j = arg;
    char err[128];
    uint32_t us = 0;
    j->rc = uterm_rdma_session_measure_rtt(j->pr->ctrl, 3000, &us, err, sizeof(err));
    return NULL;
}

static void test_close_while_calls_blocked(void) {
    Pair pr;
    CHECK(connect_pair(&pr));
    char path[] = "/tmp/uterm-rdma-test-XXXXXX";
    int fd = mkstemp(path);
    unlink(path);
    char err[128];
    Job rf = {.pr = &pr}, ri = {.pr = &pr}, bf = {.pr = &pr, .fd = fd};
    CHECK_EQ(uterm_rdma_bulk_prepare_receive(pr.ctrl, fd, 0, 8u << 20, &bf.token, err, sizeof(err)), 0);
    pthread_t t1, t2, t3;
    pthread_create(&t1, NULL, job_receive_frame, &rf);
    pthread_create(&t2, NULL, job_receive_input, &ri);
    pthread_create(&t3, NULL, job_bulk_finish, &bf);
    sleep_ms(150);
    uint64_t start = now_ns();
    close_pair(&pr); // 别的线程都还阻塞在会话里
    uint64_t took_ms = (now_ns() - start) / 1000000ULL;
    pthread_join(t1, NULL);
    pthread_join(t2, NULL);
    pthread_join(t3, NULL);
    CHECK_EQ(rf.rc, -ECANCELED);
    CHECK_EQ(ri.rc, -ECANCELED);
    CHECK(bf.rc < 0);
    CHECK(took_ms < 500);
    close(fd);
    check_clean_fabric();
}

/// 主控端正在收一帧（像素接收已经挂在 surface 的 MR 上）时关掉：必须先让 QP 停下（ERR / 销毁），再注销 MR。
/// 假 verbs 在「注销 MR 时还有接收挂在上面」时记违规（真硬件上就是 DMA 写进已经解除映射的内存）。
static void test_close_mid_frame_with_posted_receives(void) {
    Pair pr;
    CHECK(connect_pair(&pr));
    RDMACtrlPacket b;
    init_ctrl_packet(&b, RDMA_PKT_FRAME_BEGIN);
    b.channel = 1;
    b.sequence = 5;
    b.width = 1024;
    b.height = 1024;
    b.bytes_per_row = 4096;
    b.pixel_format = RDMA_PIXEL_FORMAT_BGRA;
    b.total_bytes = 4u << 20;
    b.strip_bytes = pr.host->strip_bytes;
    b.strip_count = 4;
    b.dirty_strip_mask = UINT64_MAX;
    CHECK_EQ(send_ctrl_packet(pr.host, &b), 0); // 只发帧头、不发条带：主控端挂好 3 个接收后一直等
    sleep_ms(100);
    uterm_rdma_session_close(pr.ctrl);
    pr.ctrl = NULL;
    CHECK_EQ(atomic_load(&fake_violations), 0);
    close_pair(&pr);
    check_clean_fabric();
}

static int make_random_file(size_t len) {
    char path[] = "/tmp/uterm-rdma-src-XXXXXX";
    int fd = mkstemp(path);
    unlink(path);
    uint8_t *buf = malloc(1 << 20);
    for (size_t off = 0; off < len; off += 1 << 20) {
        arc4random_buf(buf, 1 << 20);
        size_t n = len - off < (1u << 20) ? len - off : (1u << 20);
        if (pwrite(fd, buf, n, (off_t)off) != (ssize_t)n) abort();
    }
    free(buf);
    return fd;
}

static int make_empty_file(void) {
    char path[] = "/tmp/uterm-rdma-dst-XXXXXX";
    int fd = mkstemp(path);
    unlink(path);
    return fd;
}

static bool files_equal(int a, int b, size_t len) {
    uint8_t *x = malloc(1 << 20), *y = malloc(1 << 20);
    bool same = true;
    for (size_t off = 0; off < len && same; off += 1 << 20) {
        size_t n = len - off < (1u << 20) ? len - off : (1u << 20);
        if (pread(a, x, n, (off_t)off) != (ssize_t)n || pread(b, y, n, (off_t)off) != (ssize_t)n ||
            memcmp(x, y, n) != 0) {
            same = false;
        }
    }
    free(x);
    free(y);
    return same;
}

static void run_bulk(Pair *pr, int src, int dst, size_t len, Job *tx, Job *rx) {
    char err[128];
    memset(tx, 0, sizeof(*tx));
    memset(rx, 0, sizeof(*rx));
    tx->pr = rx->pr = pr;
    tx->fd = src;
    tx->length = len;
    rx->fd = dst;
    CHECK_EQ(uterm_rdma_bulk_prepare_receive(pr->ctrl, dst, 0, len, &rx->token, err, sizeof(err)), 0);
    tx->token = rx->token;
    pthread_t a, b;
    pthread_create(&a, NULL, job_bulk_finish, rx);
    pthread_create(&b, NULL, job_bulk_send, tx);
    pthread_join(a, NULL);
    pthread_join(b, NULL);
}

static void test_bulk_roundtrip_and_hash(void) {
    Pair pr;
    CHECK(connect_pair(&pr));
    size_t len = (5u << 20) + 777; // 不是整 MiB：最后一块要补齐等长发送
    int src = make_random_file(len), dst = make_empty_file();
    Job tx, rx;
    run_bulk(&pr, src, dst, len, &tx, &rx);
    CHECK_EQ(tx.rc, 0);
    CHECK_EQ(rx.rc, 0);
    CHECK_EQ(rx.result.bytes_transferred, len);
    CHECK(strcmp(tx.result.sha256_hex, rx.result.sha256_hex) == 0);
    struct stat st;
    fstat(dst, &st);
    CHECK_EQ(st.st_size, (long long)len);
    CHECK(files_equal(src, dst, len));
    close(src);
    close(dst);

    // 链路上翻了一个字节：两端都报成功，但 SHA-256 对不上（上层据此判失败、回退 TCP）。
    src = make_random_file(3u << 20);
    dst = make_empty_file();
    atomic_store(&fake_corrupt_next_big_send, 1);
    run_bulk(&pr, src, dst, 3u << 20, &tx, &rx);
    CHECK_EQ(tx.rc, 0);
    CHECK_EQ(rx.rc, 0);
    CHECK(strcmp(tx.result.sha256_hex, rx.result.sha256_hex) != 0);
    close(src);
    close(dst);
    close_pair(&pr);
    check_clean_fabric();
}

static void test_bulk_short_packet_fails(void) {
    Pair pr;
    CHECK(connect_pair(&pr));
    int src = make_random_file(4u << 20), dst = make_empty_file();
    atomic_store(&fake_shorten_next_send_min_len, 1 << 20);
    Job tx, rx;
    run_bulk(&pr, src, dst, 4u << 20, &tx, &rx);
    CHECK(rx.rc != 0);
    CHECK(tx.rc != 0);
    atomic_store(&fake_shorten_next_send_min_len, 0);
    // 出过错的 QP2 停用：后面的传输直接 ENOTCONN，不会带着残留的 WQE 收错长度。
    uint64_t tok;
    char err[128];
    CHECK_EQ(uterm_rdma_bulk_prepare_receive(pr.ctrl, dst, 0, 1 << 20, &tok, err, sizeof(err)), -ENOTCONN);
    close(src);
    close(dst);
    close_pair(&pr);
    check_clean_fabric();
}

static void test_bulk_first_chunk_timeout_is_short(void) {
    Pair pr;
    CHECK(connect_pair(&pr));
    int dst = make_empty_file();
    char err[128];
    Job rx = {.pr = &pr, .fd = dst};
    CHECK_EQ(uterm_rdma_bulk_prepare_receive(pr.ctrl, dst, 0, 4u << 20, &rx.token, err, sizeof(err)), 0);
    uint64_t start = now_ns();
    char e2[128];
    rx.rc = uterm_rdma_bulk_finish_receive(pr.ctrl, rx.token, 10000, &rx.result, e2, sizeof(e2));
    uint64_t took_ms = (now_ns() - start) / 1000000ULL;
    CHECK_EQ(rx.rc, -ETIMEDOUT);
    CHECK(took_ms >= 2900 && took_ms < 4500);
    close(dst);
    close_pair(&pr);
    check_clean_fabric();
}

static void test_close_during_inflight_bulk(void) {
    Pair pr;
    CHECK(connect_pair(&pr));
    size_t len = 128u << 20;
    int src = make_random_file(len), dst = make_empty_file();
    char err[128];
    Job tx = {.pr = &pr, .fd = src, .length = len}, rx = {.pr = &pr, .fd = dst};
    CHECK_EQ(uterm_rdma_bulk_prepare_receive(pr.ctrl, dst, 0, len, &rx.token, err, sizeof(err)), 0);
    tx.token = rx.token;
    pthread_t a, b;
    pthread_create(&a, NULL, job_bulk_finish, &rx);
    pthread_create(&b, NULL, job_bulk_send, &tx);
    sleep_ms(3);
    atomic_store(&fake_cut_link, 1); // 传到一半断流，两端都卡在等数据 / 等 ACK
    sleep_ms(20);
    uterm_rdma_session_close(pr.ctrl); // 接收端在途时关掉（后台 pwrite / SHA 还可能在跑）
    pr.ctrl = NULL;
    pthread_join(a, NULL);
    uterm_rdma_session_close(pr.host); // 发送端也在途时关掉
    pr.host = NULL;
    pthread_join(b, NULL);
    atomic_store(&fake_cut_link, 0);
    CHECK(rx.rc != 0);
    CHECK(tx.rc != 0);
    close_pair(&pr);
    close(src);
    close(dst);
    check_clean_fabric();
}

// MARK: - QP2 两条道

typedef struct {
    UTermRDMASessionRef tx, rx;
    int src, dst;
    size_t len;
    int prep_rc, tx_rc, rx_rc;
    uint64_t token;
    UTermRDMABulkResult tx_res, rx_res;
} Transfer;

static void *transfer_rx(void *arg) {
    Transfer *t = arg;
    char err[128];
    t->rx_rc = uterm_rdma_bulk_finish_receive(t->rx, t->token, 5000, &t->rx_res, err, sizeof(err));
    return NULL;
}

/// 和 App 里的顺序一样：接收端预挂 → 两端并行收发 → 发送端没成就取消接收。
static void *transfer_main(void *arg) {
    Transfer *t = arg;
    char err[128];
    t->tx_rc = t->rx_rc = 1;
    t->prep_rc = uterm_rdma_bulk_prepare_receive(t->rx, t->dst, 0, t->len, &t->token, err, sizeof(err));
    if (t->prep_rc != 0) return NULL;
    pthread_t r;
    pthread_create(&r, NULL, transfer_rx, t);
    t->tx_rc = uterm_rdma_bulk_send_fd(t->tx, t->src, 0, t->len, t->token, 5000, &t->tx_res, err, sizeof(err));
    if (t->tx_rc != 0) uterm_rdma_bulk_cancel_receive(t->rx, t->token);
    pthread_join(r, NULL);
    return NULL;
}

static void check_transfer(const Transfer *t) {
    CHECK_EQ(t->prep_rc, 0);
    CHECK_EQ(t->tx_rc, 0);
    CHECK_EQ(t->rx_rc, 0);
    CHECK(strcmp(t->tx_res.sha256_hex, t->rx_res.sha256_hex) == 0);
    CHECK(files_equal(t->src, t->dst, t->len));
}

static Transfer make_transfer(UTermRDMASessionRef tx, UTermRDMASessionRef rx, size_t len) {
    return (Transfer){.tx = tx, .rx = rx, .src = make_random_file(len), .dst = make_empty_file(), .len = len};
}

static void end_transfer(Transfer *t) {
    close(t->src);
    close(t->dst);
}

/// 两台 Mac 同时互传：都要走 QP2、都要对（旧实现两边都 EBUSY，然后把 QP2 永久停用）。
static void test_bulk_both_directions_at_once(void) {
    Pair pr;
    CHECK(connect_pair(&pr));
    for (int round = 0; round < 4; round++) {
        Transfer a = make_transfer(pr.host, pr.ctrl, (24u << 20) + 123), b = make_transfer(pr.ctrl, pr.host, (17u << 20) + 9);
        pthread_t ta, tb;
        pthread_create(&ta, NULL, transfer_main, &a);
        pthread_create(&tb, NULL, transfer_main, &b);
        pthread_join(ta, NULL);
        pthread_join(tb, NULL);
        check_transfer(&a);
        check_transfer(&b);
        end_transfer(&a);
        end_transfer(&b);
    }
    CHECK(uterm_rdma_bulk_is_usable(pr.host) && uterm_rdma_bulk_is_usable(pr.ctrl));
    close_pair(&pr);
    check_clean_fabric();
}

/// 同方向上几个文件一起来（含两端各自发起的）：排队，一个接一个都走 QP2。
static void test_bulk_same_direction_queues(void) {
    Pair pr;
    CHECK(connect_pair(&pr));
    Transfer t[4];
    pthread_t th[4];
    for (int i = 0; i < 4; i++) t[i] = make_transfer(pr.host, pr.ctrl, (size_t)(40 + i) << 20);
    for (int i = 0; i < 4; i++) pthread_create(&th[i], NULL, transfer_main, &t[i]);
    for (int i = 0; i < 4; i++) pthread_join(th[i], NULL);
    for (int i = 0; i < 4; i++) {
        check_transfer(&t[i]);
        end_transfer(&t[i]);
    }
    // 道一直被占着（预挂了没人来发）：小文件只等一小会儿就让上层走 TCP，而且不算坏。
    char err[128];
    uint64_t held, tok;
    int fd = make_empty_file();
    CHECK_EQ(uterm_rdma_bulk_prepare_receive(pr.ctrl, fd, 0, 4u << 20, &held, err, sizeof(err)), 0);
    uint64_t t0 = now_ns();
    CHECK_EQ(uterm_rdma_bulk_prepare_receive(pr.ctrl, fd, 0, 1u << 20, &tok, err, sizeof(err)), -EBUSY);
    CHECK((now_ns() - t0) / 1000000ULL < 400);
    CHECK(uterm_rdma_bulk_is_usable(pr.ctrl));
    uterm_rdma_bulk_cancel_receive(pr.ctrl, held);
    CHECK(uterm_rdma_bulk_is_usable(pr.ctrl));
    close(fd);
    close_pair(&pr);
    check_clean_fabric();
}

static void check_next_transfer_works(Pair *pr) {
    CHECK(uterm_rdma_bulk_is_usable(pr->host) && uterm_rdma_bulk_is_usable(pr->ctrl));
    Transfer t = make_transfer(pr->host, pr->ctrl, (9u << 20) + 5);
    transfer_main(&t);
    check_transfer(&t);
    end_transfer(&t);
}

/// 一次没传成不能把 QP2 停用：对端没来、源文件半路变短、本地写不进去、收到一半取消，之后照样能传。
static void test_bulk_failures_leave_lane_usable(void) {
    Pair pr;
    CHECK(connect_pair(&pr));
    char err[128];
    UTermRDMABulkResult res;

    // 预挂了，对端说传不了（文件打不开 / 忙）：取消。
    int dst = make_empty_file();
    uint64_t tok;
    CHECK_EQ(uterm_rdma_bulk_prepare_receive(pr.ctrl, dst, 0, 8u << 20, &tok, err, sizeof(err)), 0);
    uterm_rdma_bulk_cancel_receive(pr.ctrl, tok);
    check_next_transfer_works(&pr);

    // 对端根本没来发：约 3 s 后超时。
    CHECK_EQ(uterm_rdma_bulk_prepare_receive(pr.ctrl, dst, 0, 8u << 20, &tok, err, sizeof(err)), 0);
    CHECK_EQ(uterm_rdma_bulk_finish_receive(pr.ctrl, tok, 5000, &res, err, sizeof(err)), -ETIMEDOUT);
    check_next_transfer_works(&pr);

    // 源文件比说好的短：发送端读到一半停下，接收端马上知道，不用等超时。
    Transfer t = make_transfer(pr.host, pr.ctrl, 32u << 20);
    CHECK_EQ(ftruncate(t.src, 20 << 20), 0);
    uint64_t t0 = now_ns();
    transfer_main(&t);
    CHECK(t.tx_rc != 0 && t.rx_rc != 0);
    CHECK((now_ns() - t0) / 1000000ULL < 1500);
    struct stat st;
    fstat(t.dst, &st);
    CHECK_EQ(st.st_size, 0); // 预先撑大的目标文件要还原
    end_transfer(&t);
    check_next_transfer_works(&pr);

    // 目标写不进去（只读 fd）：叫停发送端。
    t = make_transfer(pr.host, pr.ctrl, 64u << 20);
    char path[] = "/tmp/uterm-rdma-ro-XXXXXX";
    int rw = mkstemp(path);
    close(t.dst);
    t.dst = open(path, O_RDONLY);
    close(rw);
    unlink(path);
    t0 = now_ns();
    transfer_main(&t);
    CHECK(t.tx_rc != 0 && t.rx_rc != 0);
    CHECK((now_ns() - t0) / 1000000ULL < 1500);
    end_transfer(&t);
    check_next_transfer_works(&pr);

    // 收到一半取消（用户点了取消）：两端都马上停。
    t = make_transfer(pr.host, pr.ctrl, 512u << 20);
    pthread_t th;
    t0 = now_ns();
    pthread_create(&th, NULL, transfer_main, &t);
    while (atomic_load(&pr.ctrl->bulk_tx_active) == false && atomic_load(&pr.host->bulk_tx_active) == false) usleep(100);
    sleep_ms(5);
    pthread_mutex_lock(&pr.ctrl->bulk_mutex);
    tok = pr.ctrl->bulk_rx_token;
    pthread_mutex_unlock(&pr.ctrl->bulk_mutex);
    uterm_rdma_bulk_cancel_receive(pr.ctrl, tok);
    pthread_join(th, NULL);
    CHECK_EQ(t.rx_rc, -ECANCELED);
    CHECK(t.tx_rc != 0);
    end_transfer(&t);
    check_next_transfer_works(&pr);

    close(dst);
    close_pair(&pr);
    check_clean_fabric();
}

/// 取消之后对端才处理到那个旧请求：旧文件的数据不能混进下一个传输。
static void test_bulk_stale_request_cannot_reach_next_transfer(void) {
    Pair pr;
    CHECK(connect_pair(&pr));
    char err[128];
    UTermRDMABulkResult res;
    int stale_src = make_random_file(16u << 20), dst = make_empty_file();
    uint64_t stale;
    CHECK_EQ(uterm_rdma_bulk_prepare_receive(pr.ctrl, dst, 0, 16u << 20, &stale, err, sizeof(err)), 0);
    uterm_rdma_bulk_cancel_receive(pr.ctrl, stale);
    // 旧请求在下一个传输之前到、和下一个传输同时到，都要马上被拒。
    uint64_t t0 = now_ns();
    CHECK(uterm_rdma_bulk_send_fd(pr.host, stale_src, 0, 16u << 20, stale, 5000, &res, err, sizeof(err)) != 0);
    CHECK((now_ns() - t0) / 1000000ULL < 500);
    for (int i = 0; i < 8; i++) {
        Transfer t = make_transfer(pr.host, pr.ctrl, 12u << 20);
        pthread_t th;
        pthread_create(&th, NULL, transfer_main, &t);
        CHECK(uterm_rdma_bulk_send_fd(pr.host, stale_src, 0, 16u << 20, stale, 5000, &res, err, sizeof(err)) != 0);
        pthread_join(th, NULL);
        check_transfer(&t);
        end_transfer(&t);
    }
    close(stale_src);
    close(dst);
    close_pair(&pr);
    check_clean_fabric();
}

/// 传到一半拔线：靠推流节奏的心跳半秒多就报错，不等 5 s 的单块超时。
static void test_bulk_unplug_is_noticed_fast(void) {
    Pair pr;
    CHECK(connect_pair(&pr));
    sleep_ms(1800); // 过了刚连上那 2 s 宽限
    Transfer t = make_transfer(pr.host, pr.ctrl, 512u << 20);
    pthread_t th;
    pthread_create(&th, NULL, transfer_main, &t);
    while (!atomic_load(&pr.ctrl->bulk_rx_active) || !atomic_load(&pr.host->bulk_tx_active)) usleep(100);
    sleep_ms(130); // 至少换过一次 100 ms 的心跳
    atomic_store(&fake_cut_link, 1);
    uint64_t t0 = now_ns();
    pthread_join(th, NULL);
    uint64_t took_ms = (now_ns() - t0) / 1000000ULL;
    atomic_store(&fake_cut_link, 0);
    if (t.rx_rc != 0) {
        CHECK(took_ms < 2500);
        CHECK(!uterm_rdma_bulk_is_usable(pr.ctrl));
        CHECK_EQ(uterm_rdma_session_state(pr.ctrl), UTERM_RDMA_SESSION_DEAD);
    } // 机器太快、拔线前就传完了也不算错
    end_transfer(&t);
    close_pair(&pr);
    check_clean_fabric();
}

/// 对端是旧版本（QP2 上混发 64 字节 ACK）：不碰 QP2，上层走 TCP。
static void test_bulk_with_old_peer_is_refused(void) {
    Pair pr;
    CHECK(connect_pair(&pr));
    atomic_store(&pr.ctrl->peer_supports_bulk_lanes, false);
    int fd = make_empty_file();
    uint64_t tok;
    char err[128];
    CHECK_EQ(uterm_rdma_bulk_prepare_receive(pr.ctrl, fd, 0, 1u << 20, &tok, err, sizeof(err)), -ENOTSUP);
    CHECK(!uterm_rdma_bulk_is_usable(pr.ctrl));
    close(fd);
    close_pair(&pr);
    check_clean_fabric();
}

typedef struct {
    Pair *pr;
    bool reverse;
    atomic_bool *stop;
    int frames, bad;
} VideoJob;

static void *video_job(void *arg) {
    VideoJob *j = arg;
    UTermRDMASessionRef tx = j->reverse ? j->pr->ctrl : j->pr->host, rx = j->reverse ? j->pr->host : j->pr->ctrl;
    IOSurfaceRef src = make_surface(1024, 768);
    char err[128];
    while (!atomic_load(j->stop) || j->frames < 5) {
        fill_surface(src, (uint8_t)j->frames, 0, 3u << 20);
        UTermRDMAFrameSendParams p = params_for(src, j->reverse ? 8 : 7, 0, (uint32_t)++j->frames, UINT64_MAX);
        UTermRDMAFrameSendResult r;
        UTermRDMAFrameReceiveResult f;
        if (uterm_rdma_session_send_surface(tx, src, &p, &r, err, sizeof(err)) != 0 ||
            uterm_rdma_session_receive_frame(rx, 2000, &f, err, sizeof(err)) != 1) {
            fprintf(stderr, "  (video %d: %s)\n", j->reverse, err);
            j->bad++;
            break;
        }
        if (!surface_matches(f.surface, src, 3u << 20)) j->bad++;
        CFRelease(f.surface);
        usleep(2000);
    }
    CFRelease(src);
    return NULL;
}

/// 全都一起来：两个方向的画面 + 两个方向的文件。
static void test_bulk_and_video_both_ways(void) {
    Pair pr;
    CHECK(connect_pair(&pr));
    atomic_bool stop = false;
    VideoJob va = {.pr = &pr, .stop = &stop}, vb = {.pr = &pr, .reverse = true, .stop = &stop};
    Transfer a = make_transfer(pr.host, pr.ctrl, 48u << 20), b = make_transfer(pr.ctrl, pr.host, 48u << 20);
    pthread_t t1, t2, t3, t4;
    pthread_create(&t1, NULL, video_job, &va);
    pthread_create(&t2, NULL, video_job, &vb);
    pthread_create(&t3, NULL, transfer_main, &a);
    pthread_create(&t4, NULL, transfer_main, &b);
    pthread_join(t3, NULL);
    pthread_join(t4, NULL);
    atomic_store(&stop, true);
    pthread_join(t1, NULL);
    pthread_join(t2, NULL);
    CHECK_EQ(va.bad, 0);
    CHECK_EQ(vb.bad, 0);
    check_transfer(&a);
    check_transfer(&b);
    end_transfer(&a);
    end_transfer(&b);
    close_pair(&pr);
    check_clean_fabric();
}

static void test_shutdown_mid_frame_reports_cancelled(void) {
    Pair pr;
    CHECK(connect_pair(&pr));
    IOSurfaceRef src = make_surface(1024, 1024);
    atomic_store(&fake_cut_link, 1); // 对端收不到，帧卡在等 credit
    Job dummy = {.pr = &pr};
    (void)dummy;
    UTermRDMAFrameSendResult res;
    UTermRDMAFrameSendParams p = params_for(src, 1, 0, 1, UINT64_MAX);
    __block int rc = 1;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    UTermRDMASessionRef host = pr.host;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
        char err[128];
        UTermRDMAFrameSendResult r;
        rc = uterm_rdma_session_send_surface(host, src, &p, &r, err, sizeof(err));
        dispatch_semaphore_signal(done);
    });
    sleep_ms(100);
    uterm_rdma_session_shutdown(pr.host);
    dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
    CHECK_EQ(rc, -ECANCELED);
    (void)res;
    atomic_store(&fake_cut_link, 0);
    CFRelease(src);
    close_pair(&pr);
    check_clean_fabric();
}

static void test_calls_after_shutdown_are_rejected(void) {
    Pair pr;
    CHECK(connect_pair(&pr));
    uterm_rdma_session_shutdown(pr.host);
    uterm_rdma_session_shutdown(pr.host); // 可重复
    IOSurfaceRef src = make_surface(64, 64);
    UTermRDMAFrameSendResult res;
    UTermRDMAFrameSendParams p = params_for(src, 1, 0, 1, 0);
    char err[128];
    CHECK_EQ(uterm_rdma_session_send_surface(pr.host, src, &p, &res, err, sizeof(err)), -ECANCELED);
    UTermRDMAInputEvent ev;
    CHECK_EQ(uterm_rdma_session_receive_input(pr.host, 10, &ev, err, sizeof(err)), -ECANCELED);
    CFRelease(src);
    close_pair(&pr);
    check_clean_fabric();
}

// MARK: - Heartbeat, idle CPU, RTT, input

static void test_heartbeat_detects_unplug(void) {
    Pair pr;
    CHECK(connect_pair(&pr));
    Job rf = {.pr = &pr}, ri = {.pr = &pr};
    atomic_store(&fake_cut_link, 1);
    uint64_t start = now_ns();
    // 空闲时对端宣告 1 s 间隔：3 个间隔 + 余量 ≈ 3.25 s 内判死，不靠下一次发送。
    while ((rf.rc = 0, job_receive_frame(&rf), rf.rc == 0) && now_ns() - start < 8000000000ULL) {}
    uint64_t ctrl_ms = (now_ns() - start) / 1000000ULL;
    while ((ri.rc = 0, job_receive_input(&ri), ri.rc == 0) && now_ns() - start < 8000000000ULL) {}
    CHECK_EQ(rf.rc, -ETIMEDOUT);
    CHECK_EQ(ri.rc, -ETIMEDOUT);
    CHECK(ctrl_ms >= 3000 && ctrl_ms < 4600);
    atomic_store(&fake_cut_link, 0);
    close_pair(&pr);
    check_clean_fabric();
}

/// 拔线时驱动当场收回门铃页，正在发心跳 / 输入 / 画面的线程会踩空。进程不能死，会话要马上报错（上层立刻退回 HEVC，
/// 不等心跳判死），之后还能正常关闭、重新建会话。
static void unplug_doorbell(Pair *pr, bool streaming) {
    size_t page = (size_t)getpagesize();
    void *bell = mmap(NULL, page, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
    CHECK(bell != MAP_FAILED);
    atomic_store(&fake_doorbell_page, bell);
    CHECK(connect_pair(pr));
    sleep_ms(50);
    atomic_store(&fake_cut_link, 1);
    uint64_t start = now_ns();
    munmap(bell, page);
    char err[256];
    if (streaming) {
        IOSurfaceRef src = make_surface(1024, 1024);
        UTermRDMAFrameSendResult res;
        UTermRDMAFrameSendParams p = params_for(src, 1, 0, 1, UINT64_MAX);
        CHECK(uterm_rdma_session_send_surface(pr->host, src, &p, &res, err, sizeof(err)) < 0);
        CFRelease(src);
    } else {
        uint8_t payload[16] = {0};
        CHECK(uterm_rdma_session_send_input(pr->ctrl, 1, 1, payload, sizeof(payload), err, sizeof(err)) < 0);
    }
    CHECK(now_ns() - start < 300000000ULL);
}

static void test_unplug_while_sending_input_fails_session_without_crashing(void) {
    Pair pr;
    unplug_doorbell(&pr, false);
    close_pair(&pr);
    atomic_store(&fake_cut_link, 0);
    atomic_store(&fake_doorbell_page, NULL);
    check_clean_fabric();
    CHECK(connect_pair(&pr)); // 插回来：同一个进程里照样能再建
    close_pair(&pr);
    check_clean_fabric();
}

static void test_unplug_while_streaming_fails_frame_without_crashing(void) {
    Pair pr;
    unplug_doorbell(&pr, true);
    close_pair(&pr);
    atomic_store(&fake_cut_link, 0);
    atomic_store(&fake_doorbell_page, NULL);
    check_clean_fabric();
}

/// 没人在发业务数据时，踩空的是控制线程自己的心跳：两端都要当场报错，不等 3 s 判死。
static void test_unplug_hits_heartbeat_thread_and_reports_at_once(void) {
    Pair pr;
    size_t page = (size_t)getpagesize();
    void *bell = mmap(NULL, page, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
    atomic_store(&fake_doorbell_page, bell);
    CHECK(connect_pair(&pr));
    sleep_ms(2500); // 进入空闲：心跳 1 s 一个
    atomic_store(&fake_cut_link, 1);
    uint64_t start = now_ns();
    munmap(bell, page);
    Job rf = {.pr = &pr}, ri = {.pr = &pr};
    while ((rf.rc = 0, job_receive_frame(&rf), rf.rc == 0) && now_ns() - start < 5000000000ULL) {}
    uint64_t first_ms = (now_ns() - start) / 1000000ULL;
    while ((ri.rc = 0, job_receive_input(&ri), ri.rc == 0) && now_ns() - start < 8000000000ULL) {}
    CHECK(rf.rc < 0);
    CHECK(ri.rc < 0);
    CHECK(first_ms < 1600 || ri.rc == -ENODEV);
    close_pair(&pr);
    atomic_store(&fake_cut_link, 0);
    atomic_store(&fake_doorbell_page, NULL);
    check_clean_fabric();
}

static void test_heartbeat_keeps_idle_link_alive(void) {
    Pair pr;
    CHECK(connect_pair(&pr));
    Job rf = {.pr = &pr};
    uint64_t start = now_ns();
    while (now_ns() - start < 5000000000ULL) {
        rf.rc = 0;
        job_receive_frame(&rf);
        if (rf.rc != 0) break;
    }
    CHECK_EQ(rf.rc, 0); // 5 s 空闲没被误判
    close_pair(&pr);
    check_clean_fabric();
}

static double process_cpu_seconds(void) {
    struct rusage ru;
    getrusage(RUSAGE_SELF, &ru);
    return (double)ru.ru_utime.tv_sec + ru.ru_utime.tv_usec / 1e6 + (double)ru.ru_stime.tv_sec +
           ru.ru_stime.tv_usec / 1e6;
}

static void test_idle_cpu_near_zero_even_with_rtt(void) {
    Pair pr;
    CHECK(connect_pair(&pr));
    sleep_ms(2500); // 过了连接后的 1.6 s 自旋与 250 ms 活动窗口
    char err[128];
    uint32_t us = 0;
    CHECK_EQ(uterm_rdma_session_measure_rtt(pr.ctrl, 200, &us, err, sizeof(err)), 0);
    CHECK(us >= 1);
    sleep_ms(100);
    double before = process_cpu_seconds();
    sleep_ms(2000);
    CHECK_EQ(uterm_rdma_session_measure_rtt(pr.ctrl, 200, &us, err, sizeof(err)), 0);
    sleep_ms(1000);
    double used = process_cpu_seconds() - before;
    fprintf(stderr, "  idle CPU over 3 s (2 threads + 1 RTT): %.1f ms\n", used * 1000.0);
    // 旧实现每次 RTT 让两端各纯自旋 250 ms（≈ 500 ms CPU）；现在只该有毫秒级。
    CHECK(used < 0.15);
    close_pair(&pr);
    check_clean_fabric();
}

static void test_input_fast_path(void) {
    Pair pr;
    CHECK(connect_pair(&pr));
    uint8_t payload[176];
    for (int i = 0; i < 176; i++) payload[i] = (uint8_t)i;
    char err[128];
    CHECK_EQ(uterm_rdma_session_send_input(pr.ctrl, 3, 77, payload, 176, err, sizeof(err)), 0);
    CHECK_EQ(uterm_rdma_session_send_input(pr.ctrl, 3, 78, payload, 177, err, sizeof(err)), -EINVAL);
    UTermRDMAInputEvent ev;
    CHECK_EQ(uterm_rdma_session_receive_input(pr.host, 1000, &ev, err, sizeof(err)), 1);
    CHECK_EQ(ev.sequence, 77);
    CHECK_EQ(ev.length, 176);
    CHECK(memcmp(ev.payload, payload, 176) == 0);
    close_pair(&pr);
    check_clean_fabric();
}

static void test_qp_quota_and_strict_port(void) {
    UTermRDMALocalEndpoint ep1, ep2;
    char err[256];
    int e = 0;
    UTermRDMASessionRef a = uterm_rdma_session_prepare("rdma_fake0", true, 0, &ep1, &e, err, sizeof(err));
    CHECK(a != NULL);
    UTermRDMASessionRef b = uterm_rdma_session_prepare("rdma_fake0", true, 0, &ep2, &e, err, sizeof(err));
    CHECK(b == NULL);
    CHECK_EQ(e, ENOMEM); // 每口 3 条 QP 已被第一条会话用完
    if (b) uterm_rdma_session_close(b);
    // 指定的口不存在 / 不活跃：不悄悄换到别的口。
    UTermRDMASessionRef c = uterm_rdma_session_prepare("rdma_fake3", true, 0, &ep2, &e, err, sizeof(err));
    CHECK(c == NULL);
    CHECK_EQ(e, ENODEV);
    if (c) uterm_rdma_session_close(c);
    uterm_rdma_session_close(a);
    check_clean_fabric();
}

static void test_concurrent_rtt_input_and_frames(void) {
    Pair pr;
    CHECK(connect_pair(&pr));
    IOSurfaceRef src = make_surface(1024, 1024);
    fill_surface(src, 9, 0, 4u << 20);
    Job rtt = {.pr = &pr};
    pthread_t t;
    pthread_create(&t, NULL, job_measure_rtt, &rtt);
    UTermRDMAFrameSendResult res;
    for (uint32_t i = 0; i < 20; i++) {
        CHECK_EQ(send_frame(&pr, src, 1, i & 1, i + 1, UINT64_MAX, &res), 0);
        UTermRDMAFrameReceiveResult f;
        CHECK_EQ(recv_frame(&pr, 1000, &f), 1);
        if (f.surface) CFRelease(f.surface);
        uint8_t in[8] = {1, 2, 3, 4, 5, 6, 7, (uint8_t)i};
        char err[64];
        uterm_rdma_session_send_input(pr.ctrl, 1, i, in, sizeof(in), err, sizeof(err));
    }
    pthread_join(t, NULL);
    CHECK_EQ(rtt.rc, 0);
    CFRelease(src);
    close_pair(&pr);
    check_clean_fabric();
}

typedef struct {
    UTermRDMASessionRef tx;
    UTermRDMASessionRef rx;
    uint32_t channel;
    uint8_t seed_base;
    int frames;
    int rc;
} DuplexLaneJob;

static void *duplex_lane_send_thread(void *arg) {
    DuplexLaneJob *j = (DuplexLaneJob *)arg;
    IOSurfaceRef src = make_surface(1024, 1024);
    char err[256];
    for (int i = 0; i < j->frames; i++) {
        uint8_t seed = (uint8_t)(j->seed_base + i);
        fill_surface(src, seed, 0, 4u << 20);
        UTermRDMAFrameSendParams p = {
            .channel = j->channel,
            .slot = (uint32_t)(i & 1),
            .sequence = (uint32_t)(i + 1),
            .width = 1024,
            .height = 1024,
            .bytes_per_row = 4096,
            .pixel_format = 0x42475241U,
            .total_bytes = 4u << 20,
            .dirty_strip_mask = UINT64_MAX,
            .capture_nanos = (uint64_t)(i + 1),
        };
        UTermRDMAFrameSendResult res;
        int rc = uterm_rdma_session_send_surface(j->tx, src, &p, &res, err, sizeof(err));
        if (rc != 0) {
            j->rc = rc;
            CFRelease(src);
            return NULL;
        }
        uint8_t in[16];
        memset(in, seed, sizeof(in));
        rc = uterm_rdma_session_send_input(j->tx, j->channel, (uint32_t)(i + 1), in, sizeof(in), err, sizeof(err));
        if (rc != 0) {
            j->rc = rc;
            CFRelease(src);
            return NULL;
        }
    }
    CFRelease(src);
    j->rc = 0;
    return NULL;
}

static void *duplex_lane_recv_thread(void *arg) {
    DuplexLaneJob *j = (DuplexLaneJob *)arg;
    char err[256];
    for (int i = 0; i < j->frames; i++) {
        uint8_t expected_seed = (uint8_t)(j->seed_base + i);
        UTermRDMAFrameReceiveResult f;
        int rc = uterm_rdma_session_receive_frame(j->rx, 3000, &f, err, sizeof(err));
        if (rc != 1 || !f.surface || f.channel != j->channel || f.sequence != (uint32_t)(i + 1)) {
            if (f.surface) CFRelease(f.surface);
            j->rc = rc <= 0 ? (rc == 0 ? -ETIMEDOUT : rc) : -EPROTO;
            return NULL;
        }
        IOSurfaceLock(f.surface, kIOSurfaceLockReadOnly, NULL);
        const uint8_t *p = (const uint8_t *)IOSurfaceGetBaseAddress(f.surface);
        size_t last = (4u << 20) - 1;
        bool match = (p != NULL && p[0] == expected_seed && p[last] == (uint8_t)(expected_seed + (last * 7) % 251));
        IOSurfaceUnlock(f.surface, kIOSurfaceLockReadOnly, NULL);
        CFRelease(f.surface);
        if (!match) {
            j->rc = -EILSEQ;
            return NULL;
        }
        UTermRDMAInputEvent ev;
        rc = uterm_rdma_session_receive_input(j->rx, 3000, &ev, err, sizeof(err));
        if (rc != 1 || ev.channel != j->channel || ev.sequence != (uint32_t)(i + 1) || ev.length != 16 || ev.payload[0] != expected_seed) {
            j->rc = rc <= 0 ? (rc == 0 ? -ETIMEDOUT : rc) : -EPROTO;
            return NULL;
        }
    }
    j->rc = 0;
    return NULL;
}

static void test_full_duplex_simultaneous_bidirectional_frames_and_inputs(void) {
    Pair pr;
    CHECK(connect_pair(&pr));
    CHECK(uterm_rdma_session_supports_full_duplex(pr.host));
    CHECK(uterm_rdma_session_supports_full_duplex(pr.ctrl));

    // Both directions stream 4 MiB frames + QP0 inputs simultaneously on the SINGLE 3-QP session (0 extra QPs).
    DuplexLaneJob ab_tx = { .tx = pr.host, .rx = pr.ctrl, .channel = 10, .seed_base = 0x11, .frames = 24, .rc = -1 };
    DuplexLaneJob ab_rx = { .tx = pr.host, .rx = pr.ctrl, .channel = 10, .seed_base = 0x11, .frames = 24, .rc = -1 };
    DuplexLaneJob ba_tx = { .tx = pr.ctrl, .rx = pr.host, .channel = 20, .seed_base = 0x61, .frames = 24, .rc = -1 };
    DuplexLaneJob ba_rx = { .tx = pr.ctrl, .rx = pr.host, .channel = 20, .seed_base = 0x61, .frames = 24, .rc = -1 };

    pthread_t t_ab_tx, t_ab_rx, t_ba_tx, t_ba_rx;
    pthread_create(&t_ab_rx, NULL, duplex_lane_recv_thread, &ab_rx);
    pthread_create(&t_ba_rx, NULL, duplex_lane_recv_thread, &ba_rx);
    pthread_create(&t_ab_tx, NULL, duplex_lane_send_thread, &ab_tx);
    pthread_create(&t_ba_tx, NULL, duplex_lane_send_thread, &ba_tx);

    pthread_join(t_ab_tx, NULL);
    pthread_join(t_ba_tx, NULL);
    pthread_join(t_ab_rx, NULL);
    pthread_join(t_ba_rx, NULL);

    CHECK_EQ(ab_tx.rc, 0);
    CHECK_EQ(ba_tx.rc, 0);
    CHECK_EQ(ab_rx.rc, 0);
    CHECK_EQ(ba_rx.rc, 0);

    // Also confirm small-frame staging (< 1 MiB) works simultaneously in both directions using separate TX/RX staging MRs.
    IOSurfaceRef small_a = make_surface(256, 256);
    IOSurfaceRef small_b = make_surface(256, 256);
    fill_surface(small_a, 0x3A, 0, 256u * 256u * 4u);
    fill_surface(small_b, 0x7C, 0, 256u * 256u * 4u);
    UTermRDMAFrameSendParams pa = { .channel = 31, .slot = 0, .sequence = 1, .width = 256, .height = 256, .bytes_per_row = 1024, .pixel_format = 0x42475241U, .total_bytes = 256u * 256u * 4u, .dirty_strip_mask = 1 };
    UTermRDMAFrameSendParams pb = pa; pb.channel = 32;
    UTermRDMAFrameSendResult ra, rb;
    char err[256];
    CHECK_EQ(uterm_rdma_session_send_surface(pr.host, small_a, &pa, &ra, err, sizeof(err)), 0);
    CHECK_EQ(uterm_rdma_session_send_surface(pr.ctrl, small_b, &pb, &rb, err, sizeof(err)), 0);
    UTermRDMAFrameReceiveResult fa, fb;
    CHECK_EQ(uterm_rdma_session_receive_frame(pr.ctrl, 2000, &fa, err, sizeof(err)), 1);
    CHECK_EQ(uterm_rdma_session_receive_frame(pr.host, 2000, &fb, err, sizeof(err)), 1);
    if (fa.surface) CFRelease(fa.surface);
    if (fb.surface) CFRelease(fb.surface);
    CFRelease(small_a);
    CFRelease(small_b);

    close_pair(&pr);
    check_clean_fabric();
}

typedef struct {
    const char *name;
    void (*fn)(void);
} TestCase;

int main(int argc, char **argv) {
    TestCase tests[] = {
        {"frame_roundtrip_and_needs_full", test_frame_roundtrip_and_needs_full},
        {"small_frame_staging", test_small_frame_staging},
        {"receiver_pool_overflow_forces_full_frame", test_receiver_pool_overflow_forces_full_frame},
        {"busy_surface_is_not_overwritten", test_busy_surface_is_not_overwritten},
        {"error_cqe_on_pixel_recv_fails_frame", test_error_cqe_on_pixel_recv_fails_frame},
        {"short_strip_fails_frame", test_short_strip_fails_frame},
        {"hostile_frame_headers_rejected", test_hostile_frame_headers_rejected},
        {"hostile_lz4_entry_rejected", test_hostile_lz4_entry_rejected},
        {"invalid_peer_endpoint_rejected", test_invalid_peer_endpoint_rejected},
        {"old_peer_versions_fall_back", test_old_peer_versions_fall_back},
        {"close_while_calls_blocked", test_close_while_calls_blocked},
        {"close_during_inflight_bulk", test_close_during_inflight_bulk},
        {"close_mid_frame_with_posted_receives", test_close_mid_frame_with_posted_receives},
        {"bulk_roundtrip_and_hash", test_bulk_roundtrip_and_hash},
        {"bulk_short_packet_fails", test_bulk_short_packet_fails},
        {"bulk_first_chunk_timeout_is_short", test_bulk_first_chunk_timeout_is_short},
        {"shutdown_mid_frame_reports_cancelled", test_shutdown_mid_frame_reports_cancelled},
        {"calls_after_shutdown_are_rejected", test_calls_after_shutdown_are_rejected},
        {"input_fast_path", test_input_fast_path},
        {"qp_quota_and_strict_port", test_qp_quota_and_strict_port},
        {"concurrent_rtt_input_and_frames", test_concurrent_rtt_input_and_frames},
        {"full_duplex_simultaneous_bidirectional_frames_and_inputs", test_full_duplex_simultaneous_bidirectional_frames_and_inputs},
        {"heartbeat_keeps_idle_link_alive", test_heartbeat_keeps_idle_link_alive},
        {"surface_swaps_never_recycle_registrations", test_surface_swaps_never_recycle_registrations},
        {"endless_resizing_keeps_streaming", test_endless_resizing_keeps_streaming_after_registrations_run_out},
        {"bulk_both_directions_at_once", test_bulk_both_directions_at_once},
        {"bulk_same_direction_queues", test_bulk_same_direction_queues},
        {"bulk_failures_leave_lane_usable", test_bulk_failures_leave_lane_usable},
        {"bulk_stale_request_cannot_reach_next_transfer", test_bulk_stale_request_cannot_reach_next_transfer},
        {"bulk_unplug_is_noticed_fast", test_bulk_unplug_is_noticed_fast},
        {"bulk_with_old_peer_is_refused", test_bulk_with_old_peer_is_refused},
        {"bulk_and_video_both_ways", test_bulk_and_video_both_ways},
        {"heartbeat_detects_unplug", test_heartbeat_detects_unplug},
        {"unplug_while_sending_input", test_unplug_while_sending_input_fails_session_without_crashing},
        {"unplug_while_streaming", test_unplug_while_streaming_fails_frame_without_crashing},
        {"unplug_hits_heartbeat", test_unplug_hits_heartbeat_thread_and_reports_at_once},
        {"idle_cpu_near_zero_even_with_rtt", test_idle_cpu_near_zero_even_with_rtt},
    };
    int ran = 0;
    for (size_t i = 0; i < sizeof(tests) / sizeof(tests[0]); i++) {
        if (argc > 1 && !strstr(tests[i].name, argv[1])) continue;
        g_current = tests[i].name;
        int before = g_failures;
        uint64_t t0 = now_ns();
        tests[i].fn();
        fprintf(stderr, "%s %s (%llu ms)\n", g_failures == before ? "ok  " : "FAIL", tests[i].name,
                (unsigned long long)((now_ns() - t0) / 1000000ULL));
        ran++;
    }
    fprintf(stderr, "%d test(s), %d failure(s)\n", ran, g_failures);
    return g_failures == 0 && ran > 0 ? 0 : 1;
}
