#include "RDMABridgeCore.h"

#include <CommonCrypto/CommonDigest.h>
#include <CoreFoundation/CoreFoundation.h>
#include <compression.h>
#include <dispatch/dispatch.h>
#include <errno.h>
#include <fcntl.h>
#include <infiniband/verbs.h>
#include <mach/mach_time.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <unistd.h>

// Weak-import check so macOS 26.0/26.1 without librdma.dylib gracefully returns unavailable.
extern struct ibv_device **ibv_get_device_list(int *num_devices) __attribute__((weak_import));

enum {
    RDMA_CTRL_BYTES = 256,
    RDMA_CTRL_RX_COUNT = 16,
    RDMA_CTRL_TX_COUNT = 16,
    RDMA_PIPE_SLOTS = 3,
    RDMA_MAX_STRIPS = 64,
    RDMA_SENDER_MR_CACHE = 16,
    RDMA_RECEIVER_POOL_MAX = 16,
    RDMA_MR_CACHE_BUDGET = 84, // Hardware max_mr = 100 minus fixed control/staging/bulk MRs + margin
    RDMA_READY_QUEUE_MAX = 8,
    RDMA_INPUT_QUEUE_MAX = 64,
    // Tiered adaptive polling: eliminates the 50 ms -> 500 ms sleep cliff that caused TCP rdmaWake jitter stalls.
    RDMA_ACTIVE_SPIN_NS = 250000000ULL,    // 0..250 ms: pure spin (0 us wake latency)
    RDMA_WARM_WINDOW_NS = 2000000000ULL,   // 250 ms..2 s: 500 us micro-sleep (<= 0.5 ms worst-case, <0.3% CPU)
    RDMA_WARM_SLEEP_US = 500ULL,
    RDMA_COOL_SLEEP_US = 4000ULL,          // > 2 s idle: 4 ms sleep (<= 4 ms worst-case even without TCP wake, <0.05% CPU)
    RDMA_FRAME_TIMEOUT_MS = 1500,
    RDMA_DEFAULT_STRIP_BYTES = 1024 * 1024,
    RDMA_MAX_MR_SAFE = 15728640ULL,
    RDMA_MAX_MR_SEGMENTS = 5,
    RDMA_MAX_FRAME_BYTES = 64 * 1024 * 1024,
    RDMA_BULK_CHUNK_BYTES = 1024 * 1024,
    RDMA_BULK_HW_WINDOW = 3, // AppleThunderboltRDMA per-QP ringSize=1024 x 4KiB MTU => max 3 x 1MiB (768 <= 1023) WQEs in HW ring
    RDMA_BULK_MR_COUNT = 2,
    RDMA_BULK_SLOTS_PER_MR = 15,
    RDMA_BULK_SLOTS = RDMA_BULK_MR_COUNT * RDMA_BULK_SLOTS_PER_MR, // 30 MiB pre-registered RAM pool (2 x 15 MiB MRs)
    RDMA_BULK_ACK_SLOTS = 32,
    RDMA_BULK_ACK_BYTES = 64,
    // B2: Parallel lossless LZ4_RAW strip packing (single 15 MiB MR < 15.625 MiB hardware limit)
    RDMA_FRAME_FLAG_LZ4_PACKED = (1U << 0),
    // Capability flags exchanged on QP0 PING/PONG so newer senders stay compatible with older receivers
    RDMA_CAP_LZ4_PACKED = (1U << 0),
    RDMA_CAP_BULK_MERKLE_V2 = (1U << 1),
    RDMA_LZ4_MIN_STRIPS = 4,
    RDMA_LZ4_MAX_PACKED_STRIPS = 15,
    RDMA_LZ4_MAX_PACKED_BYTES = 15 * 1024 * 1024,
    RDMA_LZ4_SCRATCH_STRIDE = (1024 * 1024) + 65536,
};

#define RDMA_LZ4_PACK_MAGIC 0x50345A4CU /* 'LZ4P' */

typedef struct __attribute__((packed)) {
    uint32_t magic;
    uint32_t num_entries;
} RDMALZ4PackHeader;

typedef struct __attribute__((packed)) {
    uint32_t dst_offset;
    uint32_t raw_len;
    uint32_t cmp_len; // >0 = LZ4_RAW compressed bytes; 0 = raw uncompressed strip of raw_len bytes
} RDMALZ4EntryHeader;

enum {
    RDMA_PKT_PING = 1,
    RDMA_PKT_PONG = 2,
    RDMA_PKT_FRAME_BEGIN = 3,
    RDMA_PKT_STRIP_CREDIT = 4,
    RDMA_PKT_FRAME_ACK = 5,
    RDMA_PKT_INPUT = 6,
};

typedef struct __attribute__((packed)) {
    uint32_t magic;
    uint16_t type;
    uint16_t flags;
    uint32_t channel;
    uint32_t slot;
    uint32_t sequence;
    uint32_t width;
    uint32_t height;
    uint32_t bytes_per_row;
    uint32_t pixel_format;
    uint32_t total_bytes;
    uint32_t strip_bytes;
    uint32_t strip_count;
    uint32_t credits;
    uint32_t status;
    uint32_t rx_micros;
    uint64_t dirty_strip_mask;
    uint64_t capture_nanos;
    uint8_t payload[UTERM_RDMA_INPUT_MAX_BYTES];
    uint8_t reserved[RDMA_CTRL_BYTES - 76 - UTERM_RDMA_INPUT_MAX_BYTES];
} RDMACtrlPacket;

_Static_assert(sizeof(RDMACtrlPacket) == RDMA_CTRL_BYTES, "RDMACtrlPacket must be exactly 256 bytes");

#define RDMA_PKT_MAGIC 0x5554524Du /* 'UTRM' */

typedef struct {
    size_t start;
    size_t end;
    struct ibv_mr *mr;
} RDMAMRSegment;

typedef struct {
    int count;
    RDMAMRSegment segs[RDMA_MAX_MR_SEGMENTS];
} RDMASegmentedMR;

typedef struct {
    IOSurfaceRef surface;
    IOSurfaceID surface_id;
    void *base;
    size_t alloc_size;
    RDMASegmentedMR smr;
    uint64_t last_used;
} SenderMREntry;

typedef struct {
    bool in_use;
    uint32_t channel;
    uint32_t slot;
    uint32_t width;
    uint32_t height;
    uint32_t bytes_per_row;
    uint32_t pixel_format;
    size_t alloc_size;
    IOSurfaceRef surface;
    void *base;
    RDMASegmentedMR smr;
    uint64_t last_used;
} ReceiverSurfaceEntry;

struct UTermRDMASession {
    bool is_sender;
    bool connected;
    bool peer_supports_lz4;
    bool peer_supports_bulk_v2;
    atomic_bool closed;
    uint32_t strip_bytes;
    uint64_t max_mr_bytes;
    int32_t link_gbps;

    struct ibv_context *ctx;
    struct ibv_pd *pd;
    struct ibv_cq *ctrl_tx_cq;
    struct ibv_cq *ctrl_rx_cq;
    struct ibv_cq *pixel_cq;
    struct ibv_qp *ctrl_qp;
    struct ibv_qp *pixel_qp;
    uint16_t local_lid;
    uint32_t local_ctrl_psn;
    uint32_t local_pixel_psn;
    uint32_t local_bulk_psn;
    uint8_t port_num;
    uint8_t gid_index;

    // QP2 bulk file transfer resources (isolated from QP0/QP1 video; 2 x 15 MiB MRs = 30 MiB window)
    struct ibv_cq *bulk_tx_cq;
    struct ibv_cq *bulk_rx_cq;
    struct ibv_qp *bulk_qp;
    bool bulk_connected;
    uint32_t bulk_chunk_bytes;
    uint8_t *bulk_bufs[RDMA_BULK_MR_COUNT];
    struct ibv_mr *bulk_mrs[RDMA_BULK_MR_COUNT];
    uint8_t *bulk_ack_buf;
    struct ibv_mr *bulk_ack_mr;
    pthread_mutex_t bulk_state_mutex;
    bool bulk_busy;
    bool bulk_rx_prepared;
    atomic_bool bulk_rx_cancelled;
    uint64_t bulk_token_seq;
    uint64_t bulk_rx_token;
    int bulk_rx_fd;
    uint64_t bulk_rx_offset;
    uint64_t bulk_rx_length;
    uint64_t bulk_rx_num_chunks;
    uint64_t bulk_rx_posted;

    uint8_t *ctrl_rx_buf;
    struct ibv_mr *ctrl_rx_mr;
    uint8_t *ctrl_tx_buf;
    struct ibv_mr *ctrl_tx_mr;
    uint32_t ctrl_tx_cursor;
    uint32_t ctrl_tx_inflight;
    pthread_mutex_t ctrl_tx_mutex;

    uint8_t *staging_buf;
    struct ibv_mr *staging_mr;

    // B2: Pre-registered 15 MiB LZ4 packed transport buffer (single MR) + sender scratch
    uint8_t *lz4_buf;
    struct ibv_mr *lz4_mr;
    uint8_t *lz4_scratch;
    size_t lz4_scratch_cap;

    // B3: Controller VBlank phase (local on controller, translated anchor on host)
    _Atomic uint64_t local_vblank_target_ns;
    _Atomic uint32_t local_vblank_period_ns;
    _Atomic uint64_t peer_vblank_anchor_ns;
    _Atomic uint32_t peer_vblank_period_ns;

    pthread_mutex_t send_mutex;
    SenderMREntry sender_cache[RDMA_SENDER_MR_CACHE];
    int sender_mr_total;
    uint64_t cache_clock;

    // Sender-side active frame sync (updated lock-free by sender_ctrl_rx_thread)
    _Atomic uint32_t active_frame_seq;
    _Atomic uint32_t active_frame_credits;
    _Atomic uint32_t active_frame_ack_seq;
    _Atomic uint32_t active_frame_rx_micros;
    _Atomic int sender_ctrl_error;

    bool rx_thread_started;
    pthread_t rx_thread;
    bool sender_ctrl_thread_started;
    pthread_t sender_ctrl_thread;
    pthread_mutex_t wake_mutex;
    pthread_cond_t wake_cond;
    bool wake_requested;
    uint64_t awake_until_ns;

    ReceiverSurfaceEntry rx_pool[RDMA_RECEIVER_POOL_MAX];
    int rx_mr_total;
    uint64_t rx_pool_clock;

    pthread_mutex_t queue_mutex;
    pthread_cond_t queue_cond;
    UTermRDMAFrameReceiveResult ready_queue[RDMA_READY_QUEUE_MAX];
    int queue_head;
    int queue_tail;
    int queue_count;
    int rx_error;
    char rx_error_msg[128];

    // Host-side incoming QP0 input event queue (Controller -> Host)
    pthread_mutex_t input_mutex;
    pthread_cond_t input_cond;
    UTermRDMAInputEvent input_queue[RDMA_INPUT_QUEUE_MAX];
    int input_head;
    int input_tail;
    int input_count;

    // Controller-side QP0 RTT measurement sync
    pthread_mutex_t rtt_mutex;
    pthread_cond_t rtt_cond;
    uint32_t rtt_seq_counter;
    uint32_t rtt_pending_seq;
    uint32_t rtt_completed_seq;
    uint32_t rtt_last_micros;
};

static mach_timebase_info_data_t g_tb;
static pthread_once_t g_tb_once = PTHREAD_ONCE_INIT;

static void init_timebase(void) {
    mach_timebase_info(&g_tb);
    if (g_tb.denom == 0) {
        g_tb.numer = 1;
        g_tb.denom = 1;
    }
}

static inline uint64_t now_ns(void) {
    pthread_once(&g_tb_once, init_timebase);
    return (uint64_t)((__uint128_t)mach_absolute_time() * g_tb.numer / g_tb.denom);
}

static void set_err(char *buf, size_t len, const char *fmt, ...) {
    if (!buf || len == 0) return;
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(buf, len, fmt, ap);
    va_end(ap);
}

static void gid_to_hex(const union ibv_gid *g, char out[33]) {
    for (int i = 0; i < 16; i++) {
        snprintf(out + i * 2, 3, "%02x", g->raw[i]);
    }
    out[32] = '\0';
}

static int hex_to_gid(const char *hex, union ibv_gid *g) {
    if (!hex || strlen(hex) < 32) return -EINVAL;
    for (int i = 0; i < 16; i++) {
        unsigned int v = 0;
        if (sscanf(hex + i * 2, "%02x", &v) != 1) return -EINVAL;
        g->raw[i] = (uint8_t)v;
    }
    return 0;
}

static int32_t port_link_gbps(const struct ibv_port_attr *pattr) {
    int lanes = 0;
    switch (pattr->active_width) {
        case 1: lanes = 1; break;
        case 2: lanes = 4; break;
        case 4: lanes = 8; break;
        case 8: lanes = 12; break;
        default: lanes = 0; break;
    }
    double per_lane = 0;
    switch (pattr->active_speed) {
        case 1: per_lane = 2.5; break;
        case 2: per_lane = 5.0; break;
        case 4: per_lane = 10.0; break;
        case 8: per_lane = 10.0; break;
        case 16: per_lane = 14.0; break;
        case 32: per_lane = 25.0; break;
        case 64: per_lane = 50.0; break;
        default: per_lane = 0; break;
    }
    if (lanes <= 0 || per_lane <= 0) return 0;
    return (int32_t)(lanes * per_lane + 0.5);
}

static enum ibv_mtu to_ibv_mtu(uint32_t mtu) {
    switch (mtu) {
        case 256: return IBV_MTU_256;
        case 512: return IBV_MTU_512;
        case 1024: return IBV_MTU_1024;
        case 2048: return IBV_MTU_2048;
        default: return IBV_MTU_4096;
    }
}

static uint32_t compute_strip_count(uint32_t total_bytes, uint32_t strip_bytes) {
    if (total_bytes == 0 || strip_bytes == 0) return 0;
    uint32_t raw = (total_bytes + strip_bytes - 1) / strip_bytes;
    if (raw == 0) return 1;
    return raw > RDMA_MAX_STRIPS ? RDMA_MAX_STRIPS : raw;
}

static uint32_t compute_strip_offset(uint32_t index, uint32_t total_bytes, uint32_t strip_bytes) {
    if (total_bytes <= strip_bytes) return 0;
    uint64_t off = (uint64_t)index * (uint64_t)strip_bytes;
    uint64_t max_off = (uint64_t)(total_bytes - strip_bytes);
    return (uint32_t)(off < max_off ? off : max_off);
}

static uint32_t build_strip_offsets(uint32_t total_bytes, uint32_t strip_bytes, uint64_t dirty_mask,
                                    uint32_t out_offsets[RDMA_MAX_STRIPS]) {
    uint32_t count = compute_strip_count(total_bytes, strip_bytes);
    if (count == 0) return 0;
    if (total_bytes <= strip_bytes) {
        out_offsets[0] = 0;
        return 1;
    }
    uint32_t n = 0;
    for (uint32_t i = 0; i < count; i++) {
        if ((dirty_mask & (1ULL << i)) != 0) {
            out_offsets[n++] = compute_strip_offset(i, total_bytes, strip_bytes);
        }
    }
    if (n == 0) {
        for (uint32_t i = 0; i < count; i++) {
            out_offsets[n++] = compute_strip_offset(i, total_bytes, strip_bytes);
        }
    }
    return n;
}

static int post_recv_buf(struct ibv_qp *qp, struct ibv_mr *mr, void *addr, uint32_t len, uint64_t wr_id) {
    struct ibv_sge sge = {
        .addr = (uintptr_t)addr,
        .length = len,
        .lkey = mr->lkey,
    };
    struct ibv_recv_wr wr = {
        .wr_id = wr_id,
        .sg_list = &sge,
        .num_sge = 1,
    };
    struct ibv_recv_wr *bad = NULL;
    return ibv_post_recv(qp, &wr, &bad);
}

static int post_send_buf(struct ibv_qp *qp, struct ibv_mr *mr, void *addr, uint32_t len, uint64_t wr_id) {
    struct ibv_sge sge = {
        .addr = (uintptr_t)addr,
        .length = len,
        .lkey = mr->lkey,
    };
    struct ibv_send_wr wr = {
        .wr_id = wr_id,
        .sg_list = &sge,
        .num_sge = 1,
        .opcode = IBV_WR_SEND,
        .send_flags = IBV_SEND_SIGNALED,
    };
    struct ibv_send_wr *bad = NULL;
    return ibv_post_send(qp, &wr, &bad);
}

/// Non-blocking pipelined QP0 control send: reclaims completed TX CQEs first and only waits
/// if all RDMA_CTRL_TX_COUNT slots are in flight. Eliminates 50+ synchronous CQ spin-waits per 5K frame.
static int send_ctrl_packet(UTermRDMASessionRef s, const RDMACtrlPacket *pkt) {
    pthread_mutex_lock(&s->ctrl_tx_mutex);
    if (atomic_load(&s->closed)) {
        pthread_mutex_unlock(&s->ctrl_tx_mutex);
        return -ECANCELED;
    }
    // Reclaim any already-completed TX CQEs without blocking.
    while (s->ctrl_tx_inflight > 0) {
        struct ibv_wc wcs[16];
        int n = ibv_poll_cq(s->ctrl_tx_cq, 16, wcs);
        if (n < 0) {
            pthread_mutex_unlock(&s->ctrl_tx_mutex);
            return -EIO;
        }
        if (n == 0) break;
        for (int i = 0; i < n; i++) {
            if (wcs[i].status != IBV_WC_SUCCESS) {
                pthread_mutex_unlock(&s->ctrl_tx_mutex);
                return -EIO;
            }
            if (s->ctrl_tx_inflight > 0) s->ctrl_tx_inflight--;
        }
    }
    // Only spin-wait if the 16-slot TX ring is completely full.
    if (s->ctrl_tx_inflight >= RDMA_CTRL_TX_COUNT) {
        uint64_t deadline = now_ns() + 200000000ULL;
        while (s->ctrl_tx_inflight >= RDMA_CTRL_TX_COUNT && !atomic_load(&s->closed)) {
            struct ibv_wc wc;
            int n = ibv_poll_cq(s->ctrl_tx_cq, 1, &wc);
            if (n < 0) {
                pthread_mutex_unlock(&s->ctrl_tx_mutex);
                return -EIO;
            }
            if (n == 0) {
                if (now_ns() > deadline) {
                    pthread_mutex_unlock(&s->ctrl_tx_mutex);
                    return -ETIMEDOUT;
                }
                continue;
            }
            if (wc.status != IBV_WC_SUCCESS) {
                pthread_mutex_unlock(&s->ctrl_tx_mutex);
                return -EIO;
            }
            s->ctrl_tx_inflight--;
        }
        if (atomic_load(&s->closed)) {
            pthread_mutex_unlock(&s->ctrl_tx_mutex);
            return -ECANCELED;
        }
    }
    uint32_t slot = s->ctrl_tx_cursor % RDMA_CTRL_TX_COUNT;
    s->ctrl_tx_cursor++;
    uint8_t *dst = s->ctrl_tx_buf + (size_t)slot * RDMA_CTRL_BYTES;
    memcpy(dst, pkt, RDMA_CTRL_BYTES);
    int rc = post_send_buf(s->ctrl_qp, s->ctrl_tx_mr, dst, RDMA_CTRL_BYTES, 0x1000ULL | slot);
    if (rc != 0) {
        pthread_mutex_unlock(&s->ctrl_tx_mutex);
        return -EIO;
    }
    s->ctrl_tx_inflight++;
    pthread_mutex_unlock(&s->ctrl_tx_mutex);
    return 0;
}

/// Polls ctrl_rx_cq once; if a packet arrived, copies it to out_pkt and immediately reposts the RX slot.
/// Returns 1 if packet received, 0 if empty, negative errno on error.
static int poll_ctrl_packet(UTermRDMASessionRef s, RDMACtrlPacket *out_pkt) {
    struct ibv_wc wc;
    int n = ibv_poll_cq(s->ctrl_rx_cq, 1, &wc);
    if (n < 0) return -EIO;
    if (n == 0) return 0;
    if (wc.status != IBV_WC_SUCCESS) return -EIO;
    uint32_t slot = (uint32_t)(wc.wr_id & 0xFFU);
    if (slot >= RDMA_CTRL_RX_COUNT) return -EPROTO;
    uint8_t *src = s->ctrl_rx_buf + (size_t)slot * RDMA_CTRL_BYTES;
    memcpy(out_pkt, src, RDMA_CTRL_BYTES);
    if (post_recv_buf(s->ctrl_qp, s->ctrl_rx_mr, src, RDMA_CTRL_BYTES, slot) != 0) {
        return -EIO;
    }
    if (out_pkt->magic != RDMA_PKT_MAGIC) return 0;
    return 1;
}

static int transition_qp_to_init(struct ibv_qp *qp, uint8_t port_num) {
    struct ibv_qp_attr qa;
    memset(&qa, 0, sizeof(qa));
    qa.qp_state = IBV_QPS_INIT;
    qa.pkey_index = 0;
    qa.port_num = port_num;
    qa.qp_access_flags = IBV_ACCESS_LOCAL_WRITE;
    return ibv_modify_qp(qp, &qa, IBV_QP_STATE | IBV_QP_PKEY_INDEX | IBV_QP_PORT | IBV_QP_ACCESS_FLAGS);
}

static int transition_qp_to_rtr_rts(struct ibv_qp *qp, uint8_t port_num, uint8_t sgid_index,
                                    const union ibv_gid *peer_gid, uint32_t dest_qpn,
                                    uint32_t rq_psn, uint32_t sq_psn, uint32_t mtu) {
    struct ibv_qp_attr qa;
    memset(&qa, 0, sizeof(qa));
    qa.qp_state = IBV_QPS_RTR;
    qa.path_mtu = to_ibv_mtu(mtu);
    qa.dest_qp_num = dest_qpn;
    qa.rq_psn = rq_psn;
    qa.ah_attr.is_global = 1;
    qa.ah_attr.grh.dgid = *peer_gid;
    qa.ah_attr.grh.sgid_index = sgid_index;
    qa.ah_attr.grh.hop_limit = 1;
    qa.ah_attr.dlid = 0;
    qa.ah_attr.port_num = port_num;
    int rc = ibv_modify_qp(qp, &qa, IBV_QP_STATE | IBV_QP_AV | IBV_QP_PATH_MTU | IBV_QP_DEST_QPN | IBV_QP_RQ_PSN);
    if (rc != 0) return rc;

    memset(&qa, 0, sizeof(qa));
    qa.qp_state = IBV_QPS_RTS;
    qa.sq_psn = sq_psn;
    return ibv_modify_qp(qp, &qa, IBV_QP_STATE | IBV_QP_SQ_PSN);
}

static void deregister_segmented_mr(RDMASegmentedMR *smr) {
    if (!smr) return;
    for (int i = 0; i < smr->count; i++) {
        if (smr->segs[i].mr) {
            ibv_dereg_mr(smr->segs[i].mr);
            smr->segs[i].mr = NULL;
        }
    }
    smr->count = 0;
}

/// Registers 1..RDMA_MAX_MR_SEGMENTS overlapping 16 KiB-aligned MR segments covering [0, alloc_size).
/// Each segment is <= max_mr_bytes and consecutive segments overlap by strip_bytes so EVERY strip
/// (including non-multiple tail strips) fits 100% inside a single MR with zero staging copy.
static int register_segmented_mr(struct ibv_pd *pd, void *base, size_t alloc_size,
                                 uint64_t max_mr_bytes, uint32_t strip_bytes,
                                 RDMASegmentedMR *out_smr) {
    memset(out_smr, 0, sizeof(*out_smr));
    if (!pd || !base || alloc_size == 0 || alloc_size > RDMA_MAX_FRAME_BYTES) return -E2BIG;

    size_t page_size = (size_t)getpagesize();
    if (page_size < 16384) page_size = 16384;
    size_t seg_max = (size_t)(max_mr_bytes & ~(uint64_t)(page_size - 1));
    size_t overlap = ((size_t)strip_bytes + page_size - 1) & ~(page_size - 1);
    if (seg_max < overlap) return -EINVAL;
    size_t seg_step = (seg_max > overlap) ? (seg_max - overlap) : seg_max;
    seg_step &= ~(page_size - 1);
    if (seg_step == 0) return -EINVAL;

    size_t off = 0;
    while (off < alloc_size) {
        if (out_smr->count >= RDMA_MAX_MR_SEGMENTS) {
            deregister_segmented_mr(out_smr);
            return -E2BIG;
        }
        size_t len = (alloc_size - off < seg_max) ? (alloc_size - off) : seg_max;
        struct ibv_mr *mr = ibv_reg_mr(pd, (uint8_t *)base + off, len, IBV_ACCESS_LOCAL_WRITE);
        if (!mr) {
            deregister_segmented_mr(out_smr);
            return -ENOMEM;
        }
        int idx = out_smr->count++;
        out_smr->segs[idx].start = off;
        out_smr->segs[idx].end = off + len;
        out_smr->segs[idx].mr = mr;
        if (off + len >= alloc_size) break;
        off += seg_step;
    }
    return 0;
}

static struct ibv_mr *segmented_mr_for_range(const RDMASegmentedMR *smr, size_t offset, size_t len) {
    for (int i = 0; i < smr->count; i++) {
        if (offset >= smr->segs[i].start && offset + len <= smr->segs[i].end) {
            return smr->segs[i].mr;
        }
    }
    return NULL;
}

static void release_sender_entry(UTermRDMASessionRef s, SenderMREntry *e) {
    if (e->smr.count > 0) {
        s->sender_mr_total -= e->smr.count;
        if (s->sender_mr_total < 0) s->sender_mr_total = 0;
    }
    deregister_segmented_mr(&e->smr);
    if (e->surface) {
        CFRelease(e->surface);
        e->surface = NULL;
    }
    e->surface_id = 0;
    e->base = NULL;
    e->alloc_size = 0;
    e->last_used = 0;
}

static void release_sender_cache(UTermRDMASessionRef s) {
    for (int i = 0; i < RDMA_SENDER_MR_CACHE; i++) {
        release_sender_entry(s, &s->sender_cache[i]);
    }
    s->sender_mr_total = 0;
}

static RDMASegmentedMR *sender_get_or_register_smr(UTermRDMASessionRef s, IOSurfaceRef surface,
                                                   void *base, size_t alloc_size) {
    IOSurfaceID sid = IOSurfaceGetID(surface);
    s->cache_clock++;
    int empty_idx = -1;
    int oldest_idx = 0;
    uint64_t oldest_time = UINT64_MAX;
    for (int i = 0; i < RDMA_SENDER_MR_CACHE; i++) {
        SenderMREntry *e = &s->sender_cache[i];
        if (e->smr.count > 0 && e->surface_id == sid && e->base == base && e->alloc_size == alloc_size) {
            e->last_used = s->cache_clock;
            return &e->smr;
        }
        if (e->smr.count == 0 && empty_idx < 0) empty_idx = i;
        if (e->smr.count > 0 && e->last_used < oldest_time) {
            oldest_time = e->last_used;
            oldest_idx = i;
        }
    }
    int slot = empty_idx >= 0 ? empty_idx : oldest_idx;
    SenderMREntry *target = &s->sender_cache[slot];
    release_sender_entry(s, target);

    // Enforce hardware max_mr=100 budget by evicting oldest entries if needed.
    int needed_est = (int)((alloc_size + s->max_mr_bytes - 1) / s->max_mr_bytes) + 1;
    if (needed_est > RDMA_MAX_MR_SEGMENTS) needed_est = RDMA_MAX_MR_SEGMENTS;
    while (s->sender_mr_total + needed_est > RDMA_MR_CACHE_BUDGET) {
        int evict_idx = -1;
        uint64_t evict_time = UINT64_MAX;
        for (int i = 0; i < RDMA_SENDER_MR_CACHE; i++) {
            if (i != slot && s->sender_cache[i].smr.count > 0 && s->sender_cache[i].last_used < evict_time) {
                evict_time = s->sender_cache[i].last_used;
                evict_idx = i;
            }
        }
        if (evict_idx < 0) break;
        release_sender_entry(s, &s->sender_cache[evict_idx]);
    }

    RDMASegmentedMR smr;
    if (register_segmented_mr(s->pd, base, alloc_size, s->max_mr_bytes, s->strip_bytes, &smr) != 0) {
        return NULL;
    }
    CFRetain(surface);
    target->surface = surface;
    target->surface_id = sid;
    target->base = base;
    target->alloc_size = alloc_size;
    target->smr = smr;
    target->last_used = s->cache_clock;
    s->sender_mr_total += smr.count;
    return &target->smr;
}

static void release_receiver_entry(UTermRDMASessionRef s, ReceiverSurfaceEntry *e) {
    if (e->smr.count > 0) {
        s->rx_mr_total -= e->smr.count;
        if (s->rx_mr_total < 0) s->rx_mr_total = 0;
    }
    deregister_segmented_mr(&e->smr);
    if (e->surface) {
        CFRelease(e->surface);
        e->surface = NULL;
    }
    e->base = NULL;
    e->alloc_size = 0;
    e->in_use = false;
    e->last_used = 0;
}

static void release_receiver_pool(UTermRDMASessionRef s) {
    for (int i = 0; i < RDMA_RECEIVER_POOL_MAX; i++) {
        release_receiver_entry(s, &s->rx_pool[i]);
    }
    s->rx_mr_total = 0;
}

static ReceiverSurfaceEntry *receiver_get_or_create_surface(UTermRDMASessionRef s,
                                                            uint32_t channel, uint32_t slot,
                                                            uint32_t width, uint32_t height,
                                                            uint32_t bytes_per_row,
                                                            uint32_t pixel_format,
                                                            uint32_t total_bytes) {
    s->rx_pool_clock++;
    int match_idx = -1;
    int empty_idx = -1;
    int oldest_idx = 0;
    uint64_t oldest_time = UINT64_MAX;
    for (int i = 0; i < RDMA_RECEIVER_POOL_MAX; i++) {
        ReceiverSurfaceEntry *e = &s->rx_pool[i];
        if (e->in_use && e->channel == channel && e->slot == slot) {
            match_idx = i;
            break;
        }
        if (!e->in_use && empty_idx < 0) empty_idx = i;
        if (e->in_use && e->last_used < oldest_time) {
            oldest_time = e->last_used;
            oldest_idx = i;
        }
    }
    if (match_idx >= 0) {
        ReceiverSurfaceEntry *e = &s->rx_pool[match_idx];
        if (e->width == width && e->height == height && e->bytes_per_row == bytes_per_row &&
            e->pixel_format == pixel_format && e->alloc_size >= total_bytes && e->surface && e->smr.count > 0) {
            e->last_used = s->rx_pool_clock;
            return e;
        }
        release_receiver_entry(s, e);
    }
    int idx = match_idx >= 0 ? match_idx : (empty_idx >= 0 ? empty_idx : oldest_idx);
    ReceiverSurfaceEntry *e = &s->rx_pool[idx];
    if (e->in_use) release_receiver_entry(s, e);

    int needed_est = (int)(((size_t)total_bytes + s->max_mr_bytes - 1) / s->max_mr_bytes) + 1;
    if (needed_est > RDMA_MAX_MR_SEGMENTS) needed_est = RDMA_MAX_MR_SEGMENTS;
    while (s->rx_mr_total + needed_est > RDMA_MR_CACHE_BUDGET) {
        int evict_idx = -1;
        uint64_t evict_time = UINT64_MAX;
        for (int i = 0; i < RDMA_RECEIVER_POOL_MAX; i++) {
            if (i != idx && s->rx_pool[i].in_use && s->rx_pool[i].last_used < evict_time) {
                evict_time = s->rx_pool[i].last_used;
                evict_idx = i;
            }
        }
        if (evict_idx < 0) break;
        release_receiver_entry(s, &s->rx_pool[evict_idx]);
    }

    int32_t w_val = (int32_t)width;
    int32_t h_val = (int32_t)height;
    int32_t bpe_val = 4;
    int32_t bpr_val = (int32_t)bytes_per_row;
    int32_t fmt_val = (int32_t)pixel_format;

    CFNumberRef cf_w = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt32Type, &w_val);
    CFNumberRef cf_h = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt32Type, &h_val);
    CFNumberRef cf_bpe = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt32Type, &bpe_val);
    CFNumberRef cf_bpr = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt32Type, &bpr_val);
    CFNumberRef cf_fmt = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt32Type, &fmt_val);

    const void *keys[6] = {
        kIOSurfaceWidth,
        kIOSurfaceHeight,
        kIOSurfaceBytesPerElement,
        kIOSurfaceBytesPerRow,
        kIOSurfacePixelFormat,
        CFSTR("IOSurfaceIsGlobal"),
    };
    const void *vals[6] = { cf_w, cf_h, cf_bpe, cf_bpr, cf_fmt, kCFBooleanTrue };
    CFDictionaryRef props = CFDictionaryCreate(kCFAllocatorDefault, keys, vals, 6,
                                               &kCFTypeDictionaryKeyCallBacks,
                                               &kCFTypeDictionaryValueCallBacks);
    CFRelease(cf_w);
    CFRelease(cf_h);
    CFRelease(cf_bpe);
    CFRelease(cf_bpr);
    CFRelease(cf_fmt);

    IOSurfaceRef surf = IOSurfaceCreate(props);
    CFRelease(props);
    if (!surf) return NULL;

    // Tag Display P3 color space so AVSampleBufferDisplayLayer matches ScreenCaptureKit output.
    IOSurfaceSetValue(surf, CFSTR("IOSurfaceColorSpace"), CFSTR("kCGColorSpaceDisplayP3"));

    IOSurfaceLock(surf, 0, NULL);
    void *base = IOSurfaceGetBaseAddress(surf);
    size_t alloc_size = IOSurfaceGetAllocSize(surf);
    IOSurfaceUnlock(surf, 0, NULL);
    if (!base || alloc_size < total_bytes || alloc_size > RDMA_MAX_FRAME_BYTES) {
        CFRelease(surf);
        return NULL;
    }
    RDMASegmentedMR smr;
    if (register_segmented_mr(s->pd, base, alloc_size, s->max_mr_bytes, s->strip_bytes, &smr) != 0) {
        CFRelease(surf);
        return NULL;
    }
    e->in_use = true;
    e->channel = channel;
    e->slot = slot;
    e->width = width;
    e->height = height;
    e->bytes_per_row = bytes_per_row;
    e->pixel_format = pixel_format;
    e->alloc_size = alloc_size;
    e->surface = surf;
    e->base = base;
    e->smr = smr;
    e->last_used = s->rx_pool_clock;
    s->rx_mr_total += smr.count;
    return e;
}

static void receiver_push_error(UTermRDMASessionRef s, int err, const char *msg) {
    pthread_mutex_lock(&s->queue_mutex);
    if (s->rx_error == 0) {
        s->rx_error = err;
        snprintf(s->rx_error_msg, sizeof(s->rx_error_msg), "%s", msg ? msg : "rdma rx error");
    }
    pthread_cond_broadcast(&s->queue_cond);
    pthread_mutex_unlock(&s->queue_mutex);
}

static void receiver_push_frame(UTermRDMASessionRef s, const UTermRDMAFrameReceiveResult *frame) {
    pthread_mutex_lock(&s->queue_mutex);
    if (s->queue_count == RDMA_READY_QUEUE_MAX) {
        // Drop oldest unconsumed frame to keep latency minimal.
        UTermRDMAFrameReceiveResult dropped = s->ready_queue[s->queue_head];
        if (dropped.surface) CFRelease(dropped.surface);
        s->queue_head = (s->queue_head + 1) % RDMA_READY_QUEUE_MAX;
        s->queue_count--;
    }
    s->ready_queue[s->queue_tail] = *frame;
    s->queue_tail = (s->queue_tail + 1) % RDMA_READY_QUEUE_MAX;
    s->queue_count++;
    pthread_cond_signal(&s->queue_cond);
    pthread_mutex_unlock(&s->queue_mutex);
}

static int receiver_handle_frame_begin(UTermRDMASessionRef s, const RDMACtrlPacket *begin) {
    uint64_t rx_start_ns = now_ns();
    if (begin->width == 0 || begin->height == 0 || begin->bytes_per_row == 0 ||
        begin->total_bytes == 0 || begin->total_bytes > RDMA_MAX_FRAME_BYTES ||
        begin->strip_bytes != s->strip_bytes) {
        return -EINVAL;
    }
    ReceiverSurfaceEntry *entry = receiver_get_or_create_surface(
        s, begin->channel, begin->slot, begin->width, begin->height,
        begin->bytes_per_row, begin->pixel_format, begin->total_bytes);
    if (!entry) return -ENOMEM;

    bool is_lz4 = (begin->flags & RDMA_FRAME_FLAG_LZ4_PACKED) != 0;
    uint32_t offsets[RDMA_MAX_STRIPS];
    uint32_t num_strips = 0;
    uint32_t lz4_packed_total = 0;
    if (is_lz4) {
        if (!s->lz4_buf || !s->lz4_mr ||
            begin->strip_count == 0 || begin->strip_count > RDMA_LZ4_MAX_PACKED_STRIPS ||
            begin->status < sizeof(RDMALZ4PackHeader) || begin->status > RDMA_LZ4_MAX_PACKED_BYTES ||
            (size_t)begin->strip_count * (size_t)s->strip_bytes > RDMA_LZ4_MAX_PACKED_BYTES) {
            return -EINVAL;
        }
        num_strips = begin->strip_count;
        lz4_packed_total = begin->status;
    } else {
        num_strips = build_strip_offsets(begin->total_bytes, s->strip_bytes, begin->dirty_strip_mask, offsets);
        if (num_strips == 0) return -EINVAL;
    }

    bool uses_staging = (!is_lz4 && begin->total_bytes < s->strip_bytes);
    uint32_t initial_credits = num_strips < RDMA_PIPE_SLOTS ? num_strips : RDMA_PIPE_SLOTS;

    IOSurfaceLock(entry->surface, 0, NULL);

    // Pre-post first batch of QP1 recvs BEFORE granting strip credits to sender!
    uint32_t posted = 0;
    for (uint32_t i = 0; i < initial_credits; i++) {
        void *dst = is_lz4
            ? (void *)(s->lz4_buf + (size_t)i * (size_t)s->strip_bytes)
            : (uses_staging ? (void *)s->staging_buf : (void *)((uint8_t *)entry->base + offsets[i]));
        struct ibv_mr *mr = is_lz4
            ? s->lz4_mr
            : (uses_staging ? s->staging_mr : segmented_mr_for_range(&entry->smr, offsets[i], s->strip_bytes));
        if (!mr || post_recv_buf(s->pixel_qp, mr, dst, s->strip_bytes, 0x2000ULL | i) != 0) {
            IOSurfaceUnlock(entry->surface, 0, NULL);
            return -EIO;
        }
        posted++;
    }

    RDMACtrlPacket credit;
    memset(&credit, 0, sizeof(credit));
    credit.magic = RDMA_PKT_MAGIC;
    credit.type = RDMA_PKT_STRIP_CREDIT;
    credit.channel = begin->channel;
    credit.slot = begin->slot;
    credit.sequence = begin->sequence;
    credit.credits = initial_credits;
    int rc = send_ctrl_packet(s, &credit);
    if (rc != 0) {
        IOSurfaceUnlock(entry->surface, 0, NULL);
        return rc;
    }

    uint32_t received = 0;
    uint64_t deadline = now_ns() + (uint64_t)RDMA_FRAME_TIMEOUT_MS * 1000000ULL;
    while (received < num_strips && !atomic_load(&s->closed)) {
        struct ibv_wc wcs[4];
        int n = ibv_poll_cq(s->pixel_cq, 4, wcs);
        if (n < 0) {
            IOSurfaceUnlock(entry->surface, 0, NULL);
            return -EIO;
        }
        if (n == 0) {
            if (now_ns() >= deadline) {
                IOSurfaceUnlock(entry->surface, 0, NULL);
                return -ETIMEDOUT;
            }
            continue;
        }
        uint32_t batch_reposted = 0;
        for (int wi = 0; wi < n; wi++) {
            if (wcs[wi].status != IBV_WC_SUCCESS) {
                IOSurfaceUnlock(entry->surface, 0, NULL);
                return -EIO;
            }
            received++;
            if (posted < num_strips) {
                void *dst = is_lz4
                    ? (void *)(s->lz4_buf + (size_t)posted * (size_t)s->strip_bytes)
                    : (uses_staging ? (void *)s->staging_buf : (void *)((uint8_t *)entry->base + offsets[posted]));
                struct ibv_mr *mr = is_lz4
                    ? s->lz4_mr
                    : (uses_staging ? s->staging_mr : segmented_mr_for_range(&entry->smr, offsets[posted], s->strip_bytes));
                if (!mr || post_recv_buf(s->pixel_qp, mr, dst, s->strip_bytes, 0x2000ULL | posted) != 0) {
                    IOSurfaceUnlock(entry->surface, 0, NULL);
                    return -EIO;
                }
                posted++;
                batch_reposted++;
            }
        }
        if (batch_reposted > 0) {
            credit.credits = batch_reposted;
            rc = send_ctrl_packet(s, &credit);
            if (rc != 0) {
                IOSurfaceUnlock(entry->surface, 0, NULL);
                return rc;
            }
        }
    }

    if (atomic_load(&s->closed)) {
        IOSurfaceUnlock(entry->surface, 0, NULL);
        return -ECANCELED;
    }

    if (is_lz4) {
        // Parse packed strip table and decompress all dirty strips in parallel directly into the locked IOSurface.
        RDMALZ4PackHeader pack_hdr;
        memcpy(&pack_hdr, s->lz4_buf, sizeof(pack_hdr));
        if (pack_hdr.magic != RDMA_LZ4_PACK_MAGIC || pack_hdr.num_entries == 0 || pack_hdr.num_entries > RDMA_MAX_STRIPS) {
            IOSurfaceUnlock(entry->surface, 0, NULL);
            return -EPROTO;
        }
        typedef struct {
            const uint8_t *src;
            uint32_t dst_offset;
            uint32_t raw_len;
            uint32_t cmp_len;
        } LZ4DecodeJob;
        LZ4DecodeJob jobs[RDMA_MAX_STRIPS];
        size_t cursor = sizeof(pack_hdr);
        for (uint32_t i = 0; i < pack_hdr.num_entries; i++) {
            if (cursor + sizeof(RDMALZ4EntryHeader) > lz4_packed_total) {
                IOSurfaceUnlock(entry->surface, 0, NULL);
                return -EPROTO;
            }
            RDMALZ4EntryHeader eh;
            memcpy(&eh, s->lz4_buf + cursor, sizeof(eh));
            cursor += sizeof(eh);
            size_t payload_len = eh.cmp_len > 0 ? (size_t)eh.cmp_len : (size_t)eh.raw_len;
            if (eh.raw_len == 0 || (size_t)eh.dst_offset + (size_t)eh.raw_len > entry->alloc_size ||
                cursor + payload_len > lz4_packed_total) {
                IOSurfaceUnlock(entry->surface, 0, NULL);
                return -EPROTO;
            }
            jobs[i].src = s->lz4_buf + cursor;
            jobs[i].dst_offset = eh.dst_offset;
            jobs[i].raw_len = eh.raw_len;
            jobs[i].cmp_len = eh.cmp_len;
            cursor += payload_len;
        }
        __block atomic_bool decode_failed = false;
        uint8_t *dst_base = (uint8_t *)entry->base;
        const LZ4DecodeJob *jobs_ptr = jobs;
        dispatch_apply(pack_hdr.num_entries, dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^(size_t idx) {
            const LZ4DecodeJob *j = &jobs_ptr[idx];
            uint8_t *dst = dst_base + j->dst_offset;
            if (j->cmp_len == 0) {
                memcpy(dst, j->src, j->raw_len);
            } else {
                size_t out_n = compression_decode_buffer(dst, j->raw_len, j->src, j->cmp_len, NULL, COMPRESSION_LZ4_RAW);
                if (out_n != j->raw_len) {
                    atomic_store(&decode_failed, true);
                }
            }
        });
        if (atomic_load(&decode_failed)) {
            IOSurfaceUnlock(entry->surface, 0, NULL);
            return -EPROTO;
        }
    } else if (uses_staging) {
        memcpy(entry->base, s->staging_buf, begin->total_bytes);
    }
    IOSurfaceUnlock(entry->surface, 0, NULL);

    uint32_t rx_micros = (uint32_t)((now_ns() - rx_start_ns) / 1000ULL);
    RDMACtrlPacket ack;
    memset(&ack, 0, sizeof(ack));
    ack.magic = RDMA_PKT_MAGIC;
    ack.type = RDMA_PKT_FRAME_ACK;
    ack.channel = begin->channel;
    ack.slot = begin->slot;
    ack.sequence = begin->sequence;
    ack.status = 0;
    ack.rx_micros = rx_micros;
    ack.capture_nanos = begin->capture_nanos;
    rc = send_ctrl_packet(s, &ack);
    if (rc != 0) return rc;

    CFRetain(entry->surface);
    UTermRDMAFrameReceiveResult frame;
    memset(&frame, 0, sizeof(frame));
    frame.channel = begin->channel;
    frame.slot = begin->slot;
    frame.sequence = begin->sequence;
    frame.width = begin->width;
    frame.height = begin->height;
    frame.bytes_per_row = begin->bytes_per_row;
    frame.pixel_format = begin->pixel_format;
    frame.total_bytes = begin->total_bytes;
    frame.transferred_bytes = is_lz4 ? lz4_packed_total : (num_strips * s->strip_bytes);
    frame.capture_nanos = begin->capture_nanos;
    frame.rx_micros = rx_micros;
    frame.surface = entry->surface;
    receiver_push_frame(s, &frame);
    return 0;
}

/// Tiered adaptive sleep for QP0 poll threads:
/// - 0..250 ms idle: return immediately (pure spin, 0 us latency)
/// - 250 ms..2 s idle: wait up to 500 us on wake_cond (<= 0.5 ms worst-case even without TCP wake)
/// - > 2 s idle: wait up to 4 ms on wake_cond (<= 4 ms worst-case, < 0.05% CPU)
static bool wait_ctrl_idle(UTermRDMASessionRef s, uint64_t now, uint64_t last_activity) {
    if (now <= last_activity) return false;
    uint64_t idle_ns = now - last_activity;
    if (idle_ns < RDMA_ACTIVE_SPIN_NS) return false;
    uint64_t sleep_us = idle_ns < RDMA_WARM_WINDOW_NS ? RDMA_WARM_SLEEP_US : RDMA_COOL_SLEEP_US;

    pthread_mutex_lock(&s->wake_mutex);
    bool woke_by_signal = false;
    if (!s->wake_requested && !atomic_load(&s->closed) && now >= s->awake_until_ns) {
        struct timespec ts;
        struct timeval tv;
        gettimeofday(&tv, NULL);
        uint64_t wake_us = (uint64_t)tv.tv_usec + sleep_us;
        ts.tv_sec = tv.tv_sec + (time_t)(wake_us / 1000000ULL);
        ts.tv_nsec = (long)((wake_us % 1000000ULL) * 1000ULL);
        pthread_cond_timedwait(&s->wake_cond, &s->wake_mutex, &ts);
    }
    if (s->wake_requested) {
        woke_by_signal = true;
        s->wake_requested = false;
    }
    pthread_mutex_unlock(&s->wake_mutex);
    return woke_by_signal;
}

static void sender_push_input(UTermRDMASessionRef s, const RDMACtrlPacket *pkt) {
    uint32_t len = pkt->total_bytes;
    if (len == 0 || len > UTERM_RDMA_INPUT_MAX_BYTES) return;
    pthread_mutex_lock(&s->input_mutex);
    if (s->input_count == RDMA_INPUT_QUEUE_MAX) {
        // Drop oldest queued input if consumer falls behind.
        s->input_head = (s->input_head + 1) % RDMA_INPUT_QUEUE_MAX;
        s->input_count--;
    }
    UTermRDMAInputEvent *slot = &s->input_queue[s->input_tail];
    slot->channel = pkt->channel;
    slot->sequence = pkt->sequence;
    slot->length = len;
    memcpy(slot->payload, pkt->payload, len);
    s->input_tail = (s->input_tail + 1) % RDMA_INPUT_QUEUE_MAX;
    s->input_count++;
    pthread_cond_signal(&s->input_cond);
    pthread_mutex_unlock(&s->input_mutex);
}

static void *sender_ctrl_rx_thread_main(void *arg) {
    UTermRDMASessionRef s = (UTermRDMASessionRef)arg;
    uint64_t last_activity = now_ns();

    while (!atomic_load(&s->closed)) {
        RDMACtrlPacket pkt;
        int rc = poll_ctrl_packet(s, &pkt);
        if (rc < 0) {
            atomic_store(&s->sender_ctrl_error, rc);
            pthread_mutex_lock(&s->input_mutex);
            pthread_cond_broadcast(&s->input_cond);
            pthread_mutex_unlock(&s->input_mutex);
            break;
        }
        if (rc > 0) {
            last_activity = now_ns();
            if (pkt.type == RDMA_PKT_STRIP_CREDIT) {
                if (pkt.sequence != 0 && pkt.sequence == atomic_load(&s->active_frame_seq)) {
                    atomic_fetch_add(&s->active_frame_credits, pkt.credits);
                }
            } else if (pkt.type == RDMA_PKT_FRAME_ACK) {
                if (pkt.sequence != 0 && pkt.sequence == atomic_load(&s->active_frame_seq)) {
                    atomic_store(&s->active_frame_rx_micros, pkt.rx_micros);
                    atomic_store(&s->active_frame_ack_seq, pkt.sequence);
                }
            } else if (pkt.type == RDMA_PKT_PING) {
                // B3: Capture peer VBlank lead & refresh period translated directly into host monotonic clock.
                if (pkt.width >= 3000000U && pkt.width <= 50000000U) {
                    atomic_store(&s->peer_vblank_anchor_ns, now_ns() + pkt.dirty_strip_mask);
                    atomic_store(&s->peer_vblank_period_ns, pkt.width);
                }
                RDMACtrlPacket pong;
                memset(&pong, 0, sizeof(pong));
                pong.magic = RDMA_PKT_MAGIC;
                pong.type = RDMA_PKT_PONG;
                pong.flags = RDMA_CAP_LZ4_PACKED | RDMA_CAP_BULK_MERKLE_V2;
                pong.sequence = pkt.sequence;
                pong.capture_nanos = pkt.capture_nanos;
                if (send_ctrl_packet(s, &pong) != 0) {
                    atomic_store(&s->sender_ctrl_error, -EIO);
                    break;
                }
            } else if (pkt.type == RDMA_PKT_INPUT) {
                sender_push_input(s, &pkt);
            }
            continue;
        }

        // Stay in pure spin whenever a frame send is actively in flight.
        if (atomic_load(&s->active_frame_seq) != 0) {
            last_activity = now_ns();
            continue;
        }

        if (wait_ctrl_idle(s, now_ns(), last_activity)) {
            last_activity = now_ns();
        }
    }
    return NULL;
}

static void *receiver_thread_main(void *arg) {
    UTermRDMASessionRef s = (UTermRDMASessionRef)arg;
    // Stay awake for initial 1.6 s so sender's connect PING is answered immediately even when
    // AppleThunderboltRDMA hardware QP bring-up takes 250-500 ms after RTR->RTS.
    uint64_t last_activity = now_ns() + 1600000000ULL;

    while (!atomic_load(&s->closed)) {
        RDMACtrlPacket pkt;
        int rc = poll_ctrl_packet(s, &pkt);
        if (rc < 0) {
            receiver_push_error(s, rc, "RDMA control CQ poll error");
            break;
        }
        if (rc > 0) {
            last_activity = now_ns();
            if (pkt.type == RDMA_PKT_PING) {
                if ((pkt.flags & RDMA_CAP_BULK_MERKLE_V2) != 0) {
                    s->peer_supports_bulk_v2 = true;
                }
                RDMACtrlPacket pong;
                memset(&pong, 0, sizeof(pong));
                pong.magic = RDMA_PKT_MAGIC;
                pong.type = RDMA_PKT_PONG;
                pong.flags = RDMA_CAP_LZ4_PACKED | RDMA_CAP_BULK_MERKLE_V2;
                pong.sequence = pkt.sequence;
                pong.capture_nanos = pkt.capture_nanos;
                if (send_ctrl_packet(s, &pong) != 0) {
                    receiver_push_error(s, -EIO, "RDMA PONG send failed");
                    break;
                }
            } else if (pkt.type == RDMA_PKT_PONG) {
                uint64_t now = now_ns();
                uint64_t rtt_us = (pkt.capture_nanos > 0 && now > pkt.capture_nanos)
                    ? (now - pkt.capture_nanos) / 1000ULL : 1ULL;
                if (rtt_us == 0) rtt_us = 1;
                pthread_mutex_lock(&s->rtt_mutex);
                if (pkt.sequence == s->rtt_pending_seq) {
                    s->rtt_last_micros = (uint32_t)(rtt_us > UINT32_MAX ? UINT32_MAX : rtt_us);
                    s->rtt_completed_seq = pkt.sequence;
                    pthread_cond_broadcast(&s->rtt_cond);
                }
                pthread_mutex_unlock(&s->rtt_mutex);
            } else if (pkt.type == RDMA_PKT_FRAME_BEGIN) {
                int frc = receiver_handle_frame_begin(s, &pkt);
                if (frc != 0) {
                    if (!atomic_load(&s->closed)) {
                        receiver_push_error(s, frc, "RDMA frame receive failed");
                    }
                    break;
                }
                last_activity = now_ns();
            }
            continue;
        }

        if (wait_ctrl_idle(s, now_ns(), last_activity)) {
            last_activity = now_ns();
        }
    }
    return NULL;
}

bool uterm_rdma_is_runtime_available(void) {
    return (&ibv_get_device_list != NULL);
}

int32_t uterm_rdma_cached_active_port(char *out_dev, size_t dev_len) {
    if (out_dev && dev_len > 0) out_dev[0] = '\0';
    if (!uterm_rdma_is_runtime_available()) return 0;

    static pthread_mutex_t cache_lock = PTHREAD_MUTEX_INITIALIZER;
    static uint64_t cached_at_ns = 0;
    static int32_t cached_gbps = 0;
    static char cached_dev[64] = {0};

    uint64_t now = now_ns();
    pthread_mutex_lock(&cache_lock);
    if (cached_at_ns != 0 && (now - cached_at_ns) < 5000000000ULL) {
        int32_t gbps = cached_gbps;
        if (gbps > 0 && out_dev && dev_len > 0) {
            snprintf(out_dev, dev_len, "%s", cached_dev);
        }
        pthread_mutex_unlock(&cache_lock);
        return gbps;
    }

    int32_t best_gbps = 0;
    char best_dev[64] = {0};
    int num_devices = 0;
    struct ibv_device **dev_list = ibv_get_device_list(&num_devices);
    if (dev_list && num_devices > 0) {
        for (int i = 0; i < num_devices; i++) {
            const char *name = ibv_get_device_name(dev_list[i]);
            if (!name) continue;
            struct ibv_context *ctx = ibv_open_device(dev_list[i]);
            if (!ctx) continue;
            struct ibv_port_attr pattr;
            memset(&pattr, 0, sizeof(pattr));
            if (ibv_query_port(ctx, 1, &pattr) == 0 && pattr.state == IBV_PORT_ACTIVE) {
                int32_t gbps = port_link_gbps(&pattr);
                if (gbps <= 0) gbps = 40;
                if (gbps > best_gbps) {
                    best_gbps = gbps;
                    snprintf(best_dev, sizeof(best_dev), "%s", name);
                }
            }
            ibv_close_device(ctx);
        }
    }
    if (dev_list) ibv_free_device_list(dev_list);

    cached_at_ns = now_ns();
    cached_gbps = best_gbps;
    snprintf(cached_dev, sizeof(cached_dev), "%s", best_dev);
    if (best_gbps > 0 && out_dev && dev_len > 0) {
        snprintf(out_dev, dev_len, "%s", best_dev);
    }
    pthread_mutex_unlock(&cache_lock);
    return best_gbps;
}

UTermRDMASessionRef uterm_rdma_session_prepare(const char *preferred_device,
                                               bool is_sender,
                                               uint32_t strip_bytes,
                                               UTermRDMALocalEndpoint *out_local,
                                               char *err_buf,
                                               size_t err_len) {
    if (!uterm_rdma_is_runtime_available()) {
        set_err(err_buf, err_len, "librdma unavailable on this macOS version");
        return NULL;
    }
    if (!out_local) {
        set_err(err_buf, err_len, "null out_local");
        return NULL;
    }
    memset(out_local, 0, sizeof(*out_local));
    if (strip_bytes == 0 || strip_bytes > 4 * 1024 * 1024) {
        strip_bytes = RDMA_DEFAULT_STRIP_BYTES;
    }

    int num_devices = 0;
    struct ibv_device **dev_list = ibv_get_device_list(&num_devices);
    if (!dev_list || num_devices <= 0) {
        if (dev_list) ibv_free_device_list(dev_list);
        set_err(err_buf, err_len, "no RDMA devices found");
        return NULL;
    }

    struct ibv_context *chosen_ctx = NULL;
    struct ibv_port_attr chosen_pattr;
    struct ibv_device_attr chosen_dattr;
    char chosen_name[64] = {0};

    // Pass 1: try preferred_device if given; Pass 2: first PORT_ACTIVE device.
    for (int pass = 0; pass < 2 && !chosen_ctx; pass++) {
        if (pass == 0 && (!preferred_device || preferred_device[0] == '\0')) continue;
        for (int i = 0; i < num_devices; i++) {
            const char *name = ibv_get_device_name(dev_list[i]);
            if (!name) continue;
            if (pass == 0 && strcmp(name, preferred_device) != 0) continue;
            struct ibv_context *ctx = ibv_open_device(dev_list[i]);
            if (!ctx) continue;
            struct ibv_port_attr pattr;
            struct ibv_device_attr dattr;
            memset(&pattr, 0, sizeof(pattr));
            memset(&dattr, 0, sizeof(dattr));
            if (ibv_query_port(ctx, 1, &pattr) == 0 && pattr.state == IBV_PORT_ACTIVE &&
                ibv_query_device(ctx, &dattr) == 0) {
                chosen_ctx = ctx;
                chosen_pattr = pattr;
                chosen_dattr = dattr;
                snprintf(chosen_name, sizeof(chosen_name), "%s", name);
                break;
            }
            ibv_close_device(ctx);
        }
    }
    ibv_free_device_list(dev_list);

    if (!chosen_ctx) {
        set_err(err_buf, err_len, "no active Thunderbolt RDMA port found");
        return NULL;
    }

    UTermRDMASessionRef s = (UTermRDMASessionRef)calloc(1, sizeof(struct UTermRDMASession));
    if (!s) {
        ibv_close_device(chosen_ctx);
        set_err(err_buf, err_len, "out of memory");
        return NULL;
    }
    s->is_sender = is_sender;
    atomic_init(&s->closed, false);
    s->strip_bytes = strip_bytes;
    uint64_t hw_mr = chosen_dattr.max_mr_size > 0 ? chosen_dattr.max_mr_size : RDMA_MAX_MR_SAFE;
    s->max_mr_bytes = hw_mr < RDMA_MAX_MR_SAFE ? hw_mr : RDMA_MAX_MR_SAFE;
    s->ctx = chosen_ctx;
    s->port_num = 1;
    s->gid_index = 0;
    s->local_lid = chosen_pattr.lid;

    pthread_mutex_init(&s->ctrl_tx_mutex, NULL);
    pthread_mutex_init(&s->send_mutex, NULL);
    pthread_mutex_init(&s->wake_mutex, NULL);
    pthread_cond_init(&s->wake_cond, NULL);
    pthread_mutex_init(&s->queue_mutex, NULL);
    pthread_cond_init(&s->queue_cond, NULL);
    pthread_mutex_init(&s->input_mutex, NULL);
    pthread_cond_init(&s->input_cond, NULL);
    pthread_mutex_init(&s->rtt_mutex, NULL);
    pthread_cond_init(&s->rtt_cond, NULL);
    pthread_mutex_init(&s->bulk_state_mutex, NULL);
    s->bulk_rx_fd = -1;

    s->pd = ibv_alloc_pd(s->ctx);
    s->ctrl_tx_cq = s->pd ? ibv_create_cq(s->ctx, 64, NULL, NULL, 0) : NULL;
    s->ctrl_rx_cq = s->pd ? ibv_create_cq(s->ctx, 64, NULL, NULL, 0) : NULL;
    s->pixel_cq = s->pd ? ibv_create_cq(s->ctx, 512, NULL, NULL, 0) : NULL;
    if (!s->pd || !s->ctrl_tx_cq || !s->ctrl_rx_cq || !s->pixel_cq) {
        set_err(err_buf, err_len, "failed to allocate PD/CQs (errno=%d)", errno);
        uterm_rdma_session_close(s);
        return NULL;
    }

    struct ibv_qp_init_attr qia;
    memset(&qia, 0, sizeof(qia));
    qia.send_cq = s->ctrl_tx_cq;
    qia.recv_cq = s->ctrl_rx_cq;
    qia.cap.max_send_wr = 64;
    qia.cap.max_recv_wr = 64;
    qia.cap.max_send_sge = 1;
    qia.cap.max_recv_sge = 1;
    qia.qp_type = IBV_QPT_UC;
    s->ctrl_qp = ibv_create_qp(s->pd, &qia);

    memset(&qia, 0, sizeof(qia));
    qia.send_cq = s->pixel_cq;
    qia.recv_cq = s->pixel_cq;
    qia.cap.max_send_wr = is_sender ? 128 : 4;
    qia.cap.max_recv_wr = is_sender ? 4 : 128;
    qia.cap.max_send_sge = 1;
    qia.cap.max_recv_sge = 1;
    qia.qp_type = IBV_QPT_UC;
    s->pixel_qp = ibv_create_qp(s->pd, &qia);
    if (!s->ctrl_qp || !s->pixel_qp) {
        set_err(err_buf, err_len, "failed to create 2 UC QPs (errno=%d)", errno);
        uterm_rdma_session_close(s);
        return NULL;
    }

    // Apple Silicon Thunderbolt RDMA requires 16 KiB page-aligned MR addresses and page-sized lengths.
    size_t page_size = (size_t)getpagesize();
    if (page_size < 16384) page_size = 16384;
    size_t ctrl_rx_bytes = ((size_t)RDMA_CTRL_RX_COUNT * RDMA_CTRL_BYTES + page_size - 1) & ~(page_size - 1);
    size_t ctrl_tx_bytes = ((size_t)RDMA_CTRL_TX_COUNT * RDMA_CTRL_BYTES + page_size - 1) & ~(page_size - 1);
    size_t staging_bytes = ((size_t)s->strip_bytes + page_size - 1) & ~(page_size - 1);
    if (posix_memalign((void **)&s->ctrl_rx_buf, page_size, ctrl_rx_bytes) != 0 ||
        posix_memalign((void **)&s->ctrl_tx_buf, page_size, ctrl_tx_bytes) != 0 ||
        posix_memalign((void **)&s->staging_buf, page_size, staging_bytes) != 0) {
        set_err(err_buf, err_len, "failed to allocate RDMA buffers");
        uterm_rdma_session_close(s);
        return NULL;
    }
    memset(s->ctrl_rx_buf, 0, ctrl_rx_bytes);
    memset(s->ctrl_tx_buf, 0, ctrl_tx_bytes);
    memset(s->staging_buf, 0, staging_bytes);

    s->ctrl_rx_mr = ibv_reg_mr(s->pd, s->ctrl_rx_buf, ctrl_rx_bytes, IBV_ACCESS_LOCAL_WRITE);
    s->ctrl_tx_mr = ibv_reg_mr(s->pd, s->ctrl_tx_buf, ctrl_tx_bytes, IBV_ACCESS_LOCAL_WRITE);
    s->staging_mr = ibv_reg_mr(s->pd, s->staging_buf, staging_bytes, IBV_ACCESS_LOCAL_WRITE);
    if (!s->ctrl_rx_mr || !s->ctrl_tx_mr || !s->staging_mr) {
        set_err(err_buf, err_len, "failed to register control/staging MRs (errno=%d)", errno);
        uterm_rdma_session_close(s);
        return NULL;
    }

    // Best-effort single 15 MiB MR for B2 parallel lossless LZ4 packed frames (stays within max_mr_size < 15.625 MiB).
    if (posix_memalign((void **)&s->lz4_buf, page_size, RDMA_LZ4_MAX_PACKED_BYTES) == 0) {
        memset(s->lz4_buf, 0, RDMA_LZ4_MAX_PACKED_BYTES);
        s->lz4_mr = ibv_reg_mr(s->pd, s->lz4_buf, RDMA_LZ4_MAX_PACKED_BYTES, IBV_ACCESS_LOCAL_WRITE);
        if (!s->lz4_mr) {
            free(s->lz4_buf);
            s->lz4_buf = NULL;
        }
    }

    if (transition_qp_to_init(s->ctrl_qp, s->port_num) != 0 ||
        transition_qp_to_init(s->pixel_qp, s->port_num) != 0) {
        set_err(err_buf, err_len, "failed to move QPs to INIT (errno=%d)", errno);
        uterm_rdma_session_close(s);
        return NULL;
    }

    // Pre-post all 16 QP0 RX buffers BEFORE moving to RTR!
    for (uint32_t i = 0; i < RDMA_CTRL_RX_COUNT; i++) {
        uint8_t *slot_buf = s->ctrl_rx_buf + (size_t)i * RDMA_CTRL_BYTES;
        if (post_recv_buf(s->ctrl_qp, s->ctrl_rx_mr, slot_buf, RDMA_CTRL_BYTES, i) != 0) {
            set_err(err_buf, err_len, "failed to pre-post QP0 recv buffers");
            uterm_rdma_session_close(s);
            return NULL;
        }
    }

    union ibv_gid gid;
    memset(&gid, 0, sizeof(gid));
    if (ibv_query_gid(s->ctx, s->port_num, s->gid_index, &gid) != 0) {
        set_err(err_buf, err_len, "ibv_query_gid(0) failed (errno=%d)", errno);
        uterm_rdma_session_close(s);
        return NULL;
    }

    s->local_ctrl_psn = arc4random() & 0x00FFFFFFU;
    s->local_pixel_psn = arc4random() & 0x00FFFFFFU;

    // Optional QP2 (bulk file transfer): 2 x 15 MiB MRs (30 MiB window), best-effort so QP0/QP1 video always works.
    s->bulk_tx_cq = ibv_create_cq(s->ctx, 128, NULL, NULL, 0);
    s->bulk_rx_cq = ibv_create_cq(s->ctx, 128, NULL, NULL, 0);
    if (s->bulk_tx_cq && s->bulk_rx_cq) {
        memset(&qia, 0, sizeof(qia));
        qia.send_cq = s->bulk_tx_cq;
        qia.recv_cq = s->bulk_rx_cq;
        qia.cap.max_send_wr = 128;
        qia.cap.max_recv_wr = 128;
        qia.cap.max_send_sge = 1;
        qia.cap.max_recv_sge = 1;
        qia.qp_type = IBV_QPT_UC;
        s->bulk_qp = ibv_create_qp(s->pd, &qia);
    }
    if (s->bulk_qp) {
        size_t per_mr_bytes = (size_t)RDMA_BULK_SLOTS_PER_MR * RDMA_BULK_CHUNK_BYTES; // 15 MiB (<= 15.625 MiB max_mr_size)
        size_t bulk_ack_bytes = page_size; // 16 KiB >= 64 * 64 B
        bool mrs_ok = true;
        for (int m = 0; m < RDMA_BULK_MR_COUNT; m++) {
            if (posix_memalign((void **)&s->bulk_bufs[m], page_size, per_mr_bytes) != 0) {
                mrs_ok = false;
                break;
            }
            memset(s->bulk_bufs[m], 0, per_mr_bytes);
            s->bulk_mrs[m] = ibv_reg_mr(s->pd, s->bulk_bufs[m], per_mr_bytes, IBV_ACCESS_LOCAL_WRITE);
            if (!s->bulk_mrs[m]) {
                mrs_ok = false;
                break;
            }
        }
        if (mrs_ok && posix_memalign((void **)&s->bulk_ack_buf, page_size, bulk_ack_bytes) == 0) {
            memset(s->bulk_ack_buf, 0, bulk_ack_bytes);
            s->bulk_ack_mr = ibv_reg_mr(s->pd, s->bulk_ack_buf, bulk_ack_bytes, IBV_ACCESS_LOCAL_WRITE);
        }
        if (mrs_ok && s->bulk_ack_mr && transition_qp_to_init(s->bulk_qp, s->port_num) == 0) {
            s->bulk_chunk_bytes = RDMA_BULK_CHUNK_BYTES;
            s->local_bulk_psn = arc4random() & 0x00FFFFFFU;
            out_local->bulk_qpn = s->bulk_qp->qp_num;
            out_local->bulk_psn = s->local_bulk_psn;
            out_local->bulk_chunk_bytes = s->bulk_chunk_bytes;
        } else {
            if (s->bulk_ack_mr) { ibv_dereg_mr(s->bulk_ack_mr); s->bulk_ack_mr = NULL; }
            free(s->bulk_ack_buf); s->bulk_ack_buf = NULL;
            for (int m = 0; m < RDMA_BULK_MR_COUNT; m++) {
                if (s->bulk_mrs[m]) { ibv_dereg_mr(s->bulk_mrs[m]); s->bulk_mrs[m] = NULL; }
                free(s->bulk_bufs[m]); s->bulk_bufs[m] = NULL;
            }
            ibv_destroy_qp(s->bulk_qp); s->bulk_qp = NULL;
        }
    }

    snprintf(out_local->device_name, sizeof(out_local->device_name), "%s", chosen_name);
    out_local->port_num = s->port_num;
    out_local->gid_index = s->gid_index;
    gid_to_hex(&gid, out_local->gid_hex);
    out_local->control_qpn = s->ctrl_qp->qp_num;
    out_local->control_psn = s->local_ctrl_psn;
    out_local->pixel_qpn = s->pixel_qp->qp_num;
    out_local->pixel_psn = s->local_pixel_psn;
    out_local->mtu = 4096;
    out_local->strip_bytes = s->strip_bytes;
    out_local->max_mr_bytes = s->max_mr_bytes;
    out_local->link_gbps = port_link_gbps(&chosen_pattr);
    s->link_gbps = out_local->link_gbps;
    return s;
}

int uterm_rdma_session_connect(UTermRDMASessionRef s,
                               const UTermRDMAPeerEndpoint *peer,
                               uint32_t probe_timeout_ms,
                               char *err_buf,
                               size_t err_len) {
    if (!s || !peer) {
        set_err(err_buf, err_len, "invalid arguments");
        return -EINVAL;
    }
    union ibv_gid peer_gid;
    if (hex_to_gid(peer->gid_hex, &peer_gid) != 0) {
        set_err(err_buf, err_len, "invalid peer GID hex");
        return -EINVAL;
    }

    if (transition_qp_to_rtr_rts(s->ctrl_qp, s->port_num, s->gid_index, &peer_gid,
                                 peer->control_qpn, peer->control_psn, s->local_ctrl_psn, peer->mtu) != 0) {
        set_err(err_buf, err_len, "control QP RTR/RTS failed (errno=%d)", errno);
        return -EIO;
    }
    if (transition_qp_to_rtr_rts(s->pixel_qp, s->port_num, s->gid_index, &peer_gid,
                                 peer->pixel_qpn, peer->pixel_psn, s->local_pixel_psn, peer->mtu) != 0) {
        set_err(err_buf, err_len, "pixel QP RTR/RTS failed (errno=%d)", errno);
        return -EIO;
    }
    if (s->bulk_qp && peer->bulk_qpn != 0) {
        if (transition_qp_to_rtr_rts(s->bulk_qp, s->port_num, s->gid_index, &peer_gid,
                                     peer->bulk_qpn, peer->bulk_psn, s->local_bulk_psn, peer->mtu) == 0) {
            s->bulk_connected = true;
        }
    }
    s->connected = true;

    if (!s->is_sender) {
        if (pthread_create(&s->rx_thread, NULL, receiver_thread_main, s) != 0) {
            set_err(err_buf, err_len, "failed to start RDMA receiver thread");
            return -errno;
        }
        s->rx_thread_started = true;
        return 0;
    }

    // Sender executes a fast QP0 PING/PONG probe to confirm physical Thunderbolt RDMA peer reachability.
    uint32_t timeout_ms = probe_timeout_ms > 0 ? probe_timeout_ms : 1500;
    uint64_t end_ns = now_ns() + (uint64_t)timeout_ms * 1000000ULL;
    uint32_t seq = 1;
    while (now_ns() < end_ns && !atomic_load(&s->closed)) {
        RDMACtrlPacket ping;
        memset(&ping, 0, sizeof(ping));
        ping.magic = RDMA_PKT_MAGIC;
        ping.type = RDMA_PKT_PING;
        ping.flags = RDMA_CAP_LZ4_PACKED | RDMA_CAP_BULK_MERKLE_V2;
        ping.sequence = seq++;
        int rc = send_ctrl_packet(s, &ping);
        if (rc != 0) {
            set_err(err_buf, err_len, "RDMA probe PING send failed (%d)", rc);
            return rc;
        }
        uint64_t step_deadline = now_ns() + 25000000ULL; // 25 ms per attempt
        if (step_deadline > end_ns) step_deadline = end_ns;
        while (now_ns() < step_deadline && !atomic_load(&s->closed)) {
            RDMACtrlPacket reply;
            int prc = poll_ctrl_packet(s, &reply);
            if (prc < 0) {
                set_err(err_buf, err_len, "RDMA probe poll error (%d)", prc);
                return prc;
            }
            if (prc > 0 && reply.type == RDMA_PKT_PONG) {
                s->peer_supports_lz4 = (reply.flags & RDMA_CAP_LZ4_PACKED) != 0;
                s->peer_supports_bulk_v2 = (reply.flags & RDMA_CAP_BULK_MERKLE_V2) != 0;
                // Probe succeeded: launch dedicated host QP0 RX thread for credits, ACK, RTT PONG, and sub-ms input.
                if (pthread_create(&s->sender_ctrl_thread, NULL, sender_ctrl_rx_thread_main, s) != 0) {
                    set_err(err_buf, err_len, "failed to start RDMA host ctrl RX thread");
                    return -errno;
                }
                s->sender_ctrl_thread_started = true;
                return 0;
            }
        }
    }
    set_err(err_buf, err_len, "RDMA peer probe timed out (peers not linked on Thunderbolt RDMA)");
    return -ETIMEDOUT;
}

int uterm_rdma_session_send_surface(UTermRDMASessionRef s,
                                    IOSurfaceRef surface,
                                    const UTermRDMAFrameSendParams *params,
                                    UTermRDMAFrameSendResult *out_result,
                                    char *err_buf,
                                    size_t err_len) {
    if (!s || !surface || !params || !out_result || !s->is_sender || !s->connected) {
        set_err(err_buf, err_len, "RDMA sender session not ready");
        return -EINVAL;
    }
    memset(out_result, 0, sizeof(*out_result));

    pthread_mutex_lock(&s->send_mutex);
    if (atomic_load(&s->closed)) {
        pthread_mutex_unlock(&s->send_mutex);
        return -ECANCELED;
    }

    IOSurfaceLock(surface, kIOSurfaceLockReadOnly, NULL);
    void *base = IOSurfaceGetBaseAddress(surface);
    size_t alloc_size = IOSurfaceGetAllocSize(surface);
    if (!base || params->total_bytes == 0 || params->total_bytes > alloc_size || alloc_size > RDMA_MAX_FRAME_BYTES) {
        IOSurfaceUnlock(surface, kIOSurfaceLockReadOnly, NULL);
        pthread_mutex_unlock(&s->send_mutex);
        set_err(err_buf, err_len, "IOSurface size %zu exceeds RDMA frame limit %u", alloc_size,
                (unsigned int)RDMA_MAX_FRAME_BYTES);
        return -E2BIG;
    }

    uint32_t offsets[RDMA_MAX_STRIPS];
    uint32_t num_strips = build_strip_offsets(params->total_bytes, s->strip_bytes, params->dirty_strip_mask, offsets);
    if (num_strips == 0) {
        IOSurfaceUnlock(surface, kIOSurfaceLockReadOnly, NULL);
        pthread_mutex_unlock(&s->send_mutex);
        return -EINVAL;
    }

    bool uses_staging = (params->total_bytes < s->strip_bytes);
    bool uses_lz4 = false;
    uint32_t wire_strips = num_strips;
    uint32_t lz4_packed_total = 0;

    // B2: Compress strips in parallel via Apple Silicon LZ4_RAW when wire savings beat CPU cost.
    // On 80 Gbps Thunderbolt 5 (>= 60 Gbps), 4..7 MiB partial frames go faster over zero-copy DMA (< 0.9 ms, 0% CPU),
    // so only engage LZ4 starting at 8 strips; on <= 40 Gbps engage at 4 strips. Abort early if incompressible > 15 MiB.
    uint32_t lz4_min_strips = (s->link_gbps >= 60) ? 8U : (uint32_t)RDMA_LZ4_MIN_STRIPS;
    if (s->peer_supports_lz4 && !uses_staging && num_strips >= lz4_min_strips && s->lz4_buf && s->lz4_mr &&
        s->strip_bytes <= (1024 * 1024)) {
        size_t need_scratch = (size_t)num_strips * (size_t)RDMA_LZ4_SCRATCH_STRIDE;
        if (s->lz4_scratch_cap < need_scratch) {
            uint8_t *grown = (uint8_t *)realloc(s->lz4_scratch, need_scratch);
            if (grown) {
                s->lz4_scratch = grown;
                s->lz4_scratch_cap = need_scratch;
            }
        }
        if (s->lz4_scratch && s->lz4_scratch_cap >= need_scratch) {
            uint32_t cmp_sizes[RDMA_MAX_STRIPS];
            uint32_t *cmp_sizes_ptr = cmp_sizes;
            const uint32_t *offsets_ptr = offsets;
            const uint8_t *src_base = (const uint8_t *)base;
            uint8_t *scratch_base = s->lz4_scratch;
            uint32_t strip_bytes = s->strip_bytes;
            uint32_t raw_cutoff = (strip_bytes * 85U) / 100U;
            __block _Atomic uint32_t running_packed_bytes = (uint32_t)sizeof(RDMALZ4PackHeader);
            __block _Atomic bool lz4_budget_exceeded = false;
            dispatch_apply(num_strips, dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^(size_t i) {
                if (atomic_load_explicit(&lz4_budget_exceeded, memory_order_relaxed)) {
                    cmp_sizes_ptr[i] = 0U;
                    return;
                }
                uint8_t *dst = scratch_base + i * (size_t)RDMA_LZ4_SCRATCH_STRIDE;
                const uint8_t *src = src_base + offsets_ptr[i];
                size_t cn = compression_encode_buffer(dst, RDMA_LZ4_SCRATCH_STRIDE, src, strip_bytes, NULL, COMPRESSION_LZ4_RAW);
                uint32_t eff = (cn > 0 && cn < raw_cutoff) ? (uint32_t)cn : 0U;
                cmp_sizes_ptr[i] = eff;
                uint32_t contrib = (uint32_t)sizeof(RDMALZ4EntryHeader) + (eff > 0 ? eff : strip_bytes);
                if (atomic_fetch_add_explicit(&running_packed_bytes, contrib, memory_order_relaxed) + contrib > RDMA_LZ4_MAX_PACKED_BYTES) {
                    atomic_store_explicit(&lz4_budget_exceeded, true, memory_order_relaxed);
                }
            });

            if (!atomic_load_explicit(&lz4_budget_exceeded, memory_order_relaxed)) {
                uint32_t entry_offsets[RDMA_MAX_STRIPS];
                size_t total = sizeof(RDMALZ4PackHeader);
                for (uint32_t i = 0; i < num_strips; i++) {
                    entry_offsets[i] = (uint32_t)total;
                    size_t payload_len = cmp_sizes[i] > 0 ? (size_t)cmp_sizes[i] : (size_t)strip_bytes;
                    total += sizeof(RDMALZ4EntryHeader) + payload_len;
                }
                uint32_t packed_strips = (uint32_t)((total + strip_bytes - 1) / strip_bytes);
                if (packed_strips == 0) packed_strips = 1;
                if (total <= RDMA_LZ4_MAX_PACKED_BYTES &&
                    packed_strips <= RDMA_LZ4_MAX_PACKED_STRIPS &&
                    packed_strips * 100U < num_strips * 70U) {
                    RDMALZ4PackHeader ph = { .magic = RDMA_LZ4_PACK_MAGIC, .num_entries = num_strips };
                    memcpy(s->lz4_buf, &ph, sizeof(ph));
                    uint8_t *pack_base = s->lz4_buf;
                    const uint32_t *entry_offs_ptr = entry_offsets;
                    dispatch_apply(num_strips, dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^(size_t i) {
                        uint8_t *out_p = pack_base + entry_offs_ptr[i];
                        uint32_t clen = cmp_sizes_ptr[i];
                        RDMALZ4EntryHeader eh = {
                            .dst_offset = offsets_ptr[i],
                            .raw_len = strip_bytes,
                            .cmp_len = clen,
                        };
                        memcpy(out_p, &eh, sizeof(eh));
                        if (clen > 0) {
                            memcpy(out_p + sizeof(eh), scratch_base + i * (size_t)RDMA_LZ4_SCRATCH_STRIDE, clen);
                        } else {
                            memcpy(out_p + sizeof(eh), src_base + offsets_ptr[i], strip_bytes);
                        }
                    });
                    uses_lz4 = true;
                    wire_strips = packed_strips;
                    lz4_packed_total = (uint32_t)total;
                }
            }
        }
    }

    RDMASegmentedMR *surface_smr = NULL;
    if (uses_lz4) {
        // Sending straight from pre-registered s->lz4_mr (0 IOSurface MR registration needed!).
    } else if (uses_staging) {
        memcpy(s->staging_buf, base, params->total_bytes);
    } else {
        surface_smr = sender_get_or_register_smr(s, surface, base, alloc_size);
        if (!surface_smr) {
            IOSurfaceUnlock(surface, kIOSurfaceLockReadOnly, NULL);
            pthread_mutex_unlock(&s->send_mutex);
            set_err(err_buf, err_len, "ibv_reg_mr failed for IOSurface (errno=%d)", errno);
            return -ENOMEM;
        }
    }

    RDMACtrlPacket begin;
    memset(&begin, 0, sizeof(begin));
    begin.magic = RDMA_PKT_MAGIC;
    begin.type = RDMA_PKT_FRAME_BEGIN;
    begin.flags = uses_lz4 ? RDMA_FRAME_FLAG_LZ4_PACKED : 0;
    begin.channel = params->channel;
    begin.slot = params->slot;
    begin.sequence = params->sequence;
    begin.width = params->width;
    begin.height = params->height;
    begin.bytes_per_row = params->bytes_per_row;
    begin.pixel_format = params->pixel_format;
    begin.total_bytes = params->total_bytes;
    begin.strip_bytes = s->strip_bytes;
    begin.strip_count = wire_strips;
    begin.status = lz4_packed_total;
    begin.dirty_strip_mask = params->dirty_strip_mask;
    begin.capture_nanos = params->capture_nanos;

    atomic_store(&s->active_frame_credits, 0);
    atomic_store(&s->active_frame_ack_seq, 0);
    atomic_store(&s->active_frame_rx_micros, 0);
    atomic_store(&s->active_frame_seq, params->sequence);
    uterm_rdma_session_wake(s);

    int rc = send_ctrl_packet(s, &begin);
    if (rc != 0) {
        atomic_store(&s->active_frame_seq, 0);
        IOSurfaceUnlock(surface, kIOSurfaceLockReadOnly, NULL);
        pthread_mutex_unlock(&s->send_mutex);
        set_err(err_buf, err_len, "failed to send FRAME_BEGIN (%d)", rc);
        return rc;
    }

    uint64_t deadline = now_ns() + (uint64_t)RDMA_FRAME_TIMEOUT_MS * 1000000ULL;
    uint32_t credits = 0;
    uint32_t sent = 0;
    uint32_t send_completed = 0;
    bool got_ack = false;
    uint32_t rx_micros = 0;

    while (!got_ack && !atomic_load(&s->closed)) {
        // Always drain ALL completed local pixel TX CQEs first so Apple's 1024-entry TX ring is reclaimed immediately.
        while (send_completed < sent) {
            struct ibv_wc wc;
            int pn = ibv_poll_cq(s->pixel_cq, 1, &wc);
            if (pn < 0) {
                rc = -EIO;
                set_err(err_buf, err_len, "pixel TX CQ poll error");
                goto done;
            }
            if (pn == 0) break;
            if (wc.status != IBV_WC_SUCCESS) {
                rc = -EIO;
                set_err(err_buf, err_len, "pixel TX WC error status=%d", (int)wc.status);
                goto done;
            }
            send_completed++;
        }

        uint32_t new_credits = atomic_exchange(&s->active_frame_credits, 0);
        if (new_credits > 0) {
            credits += new_credits;
        }

        // Transmit strips up to available receiver credits AND strictly < RDMA_PIPE_SLOTS local TX inflight (< 4 MiB ring).
        while (sent < wire_strips && credits > 0 && (sent - send_completed) < RDMA_PIPE_SLOTS) {
            void *src = uses_lz4
                ? (void *)(s->lz4_buf + (size_t)sent * (size_t)s->strip_bytes)
                : (uses_staging ? (void *)s->staging_buf : (void *)((uint8_t *)base + offsets[sent]));
            struct ibv_mr *mr = uses_lz4
                ? s->lz4_mr
                : (uses_staging ? s->staging_mr : segmented_mr_for_range(surface_smr, offsets[sent], s->strip_bytes));
            if (!mr || post_send_buf(s->pixel_qp, mr, src, s->strip_bytes, 0x3000ULL | sent) != 0) {
                rc = -EIO;
                set_err(err_buf, err_len, "pixel strip post_send failed");
                goto done;
            }
            sent++;
            credits--;
        }

        if (atomic_load(&s->active_frame_ack_seq) == params->sequence) {
            rx_micros = atomic_load(&s->active_frame_rx_micros);
            got_ack = true;
            break;
        }

        int ctrl_err = atomic_load(&s->sender_ctrl_error);
        if (ctrl_err != 0) {
            rc = ctrl_err;
            set_err(err_buf, err_len, "control RX poll error (%d)", ctrl_err);
            goto done;
        }

        if (now_ns() >= deadline) {
            rc = -ETIMEDOUT;
            set_err(err_buf, err_len, "RDMA frame send timed out waiting for credit/ACK");
            goto done;
        }
    }

    // Drain any remaining local TX completions before unlocking IOSurface.
    while (send_completed < sent && !atomic_load(&s->closed)) {
        struct ibv_wc wc;
        int pn = ibv_poll_cq(s->pixel_cq, 1, &wc);
        if (pn < 0) {
            rc = -EIO;
            break;
        }
        if (pn > 0) {
            if (wc.status != IBV_WC_SUCCESS) {
                rc = -EIO;
                break;
            }
            send_completed++;
        } else if (now_ns() >= deadline) {
            rc = -ETIMEDOUT;
            break;
        }
    }

    if (rc == 0) {
        out_result->rx_micros = rx_micros;
        out_result->transferred_bytes = uses_lz4 ? lz4_packed_total : (wire_strips * s->strip_bytes);
    }

done:
    atomic_store(&s->active_frame_seq, 0);
    IOSurfaceUnlock(surface, kIOSurfaceLockReadOnly, NULL);
    pthread_mutex_unlock(&s->send_mutex);
    return rc;
}

int uterm_rdma_session_receive_frame(UTermRDMASessionRef s,
                                     uint32_t timeout_ms,
                                     UTermRDMAFrameReceiveResult *out_frame,
                                     char *err_buf,
                                     size_t err_len) {
    if (!s || !out_frame || s->is_sender) {
        set_err(err_buf, err_len, "invalid RDMA receiver session");
        return -EINVAL;
    }
    memset(out_frame, 0, sizeof(*out_frame));

    pthread_mutex_lock(&s->queue_mutex);
    if (s->queue_count == 0 && s->rx_error == 0 && !atomic_load(&s->closed) && timeout_ms > 0) {
        struct timespec ts;
        struct timeval tv;
        gettimeofday(&tv, NULL);
        uint64_t total_us = (uint64_t)tv.tv_usec + (uint64_t)timeout_ms * 1000ULL;
        ts.tv_sec = tv.tv_sec + (time_t)(total_us / 1000000ULL);
        ts.tv_nsec = (long)((total_us % 1000000ULL) * 1000ULL);
        pthread_cond_timedwait(&s->queue_cond, &s->queue_mutex, &ts);
    }

    if (s->queue_count > 0) {
        *out_frame = s->ready_queue[s->queue_head];
        s->queue_head = (s->queue_head + 1) % RDMA_READY_QUEUE_MAX;
        s->queue_count--;
        pthread_mutex_unlock(&s->queue_mutex);
        return 1;
    }

    if (atomic_load(&s->closed)) {
        pthread_mutex_unlock(&s->queue_mutex);
        set_err(err_buf, err_len, "RDMA session closed");
        return -ECANCELED;
    }
    if (s->rx_error != 0) {
        int err = s->rx_error;
        set_err(err_buf, err_len, "%s", s->rx_error_msg);
        pthread_mutex_unlock(&s->queue_mutex);
        return err;
    }
    pthread_mutex_unlock(&s->queue_mutex);
    return 0;
}

void uterm_rdma_session_wake(UTermRDMASessionRef s) {
    if (!s) return;
    pthread_mutex_lock(&s->wake_mutex);
    s->wake_requested = true;
    s->awake_until_ns = now_ns() + RDMA_ACTIVE_SPIN_NS;
    pthread_cond_signal(&s->wake_cond);
    pthread_mutex_unlock(&s->wake_mutex);
}

int uterm_rdma_session_send_input(UTermRDMASessionRef s,
                                  uint32_t channel,
                                  uint32_t sequence,
                                  const uint8_t *payload,
                                  size_t length,
                                  char *err_buf,
                                  size_t err_len) {
    if (!s || !payload || length == 0 || length > UTERM_RDMA_INPUT_MAX_BYTES || s->is_sender || !s->connected) {
        set_err(err_buf, err_len, "invalid RDMA input send arguments");
        return -EINVAL;
    }
    if (atomic_load(&s->closed)) return -ECANCELED;
    RDMACtrlPacket pkt;
    memset(&pkt, 0, sizeof(pkt));
    pkt.magic = RDMA_PKT_MAGIC;
    pkt.type = RDMA_PKT_INPUT;
    pkt.channel = channel;
    pkt.sequence = sequence;
    pkt.total_bytes = (uint32_t)length;
    memcpy(pkt.payload, payload, length);
    int rc = send_ctrl_packet(s, &pkt);
    if (rc != 0) {
        set_err(err_buf, err_len, "RDMA QP0 input send failed (%d)", rc);
    }
    return rc;
}

int uterm_rdma_session_receive_input(UTermRDMASessionRef s,
                                     uint32_t timeout_ms,
                                     UTermRDMAInputEvent *out_event,
                                     char *err_buf,
                                     size_t err_len) {
    if (!s || !out_event || !s->is_sender) {
        set_err(err_buf, err_len, "invalid RDMA host input session");
        return -EINVAL;
    }
    memset(out_event, 0, sizeof(*out_event));

    pthread_mutex_lock(&s->input_mutex);
    if (s->input_count == 0 && atomic_load(&s->sender_ctrl_error) == 0 && !atomic_load(&s->closed) && timeout_ms > 0) {
        struct timespec ts;
        struct timeval tv;
        gettimeofday(&tv, NULL);
        uint64_t total_us = (uint64_t)tv.tv_usec + (uint64_t)timeout_ms * 1000ULL;
        ts.tv_sec = tv.tv_sec + (time_t)(total_us / 1000000ULL);
        ts.tv_nsec = (long)((total_us % 1000000ULL) * 1000ULL);
        pthread_cond_timedwait(&s->input_cond, &s->input_mutex, &ts);
    }

    if (s->input_count > 0) {
        *out_event = s->input_queue[s->input_head];
        s->input_head = (s->input_head + 1) % RDMA_INPUT_QUEUE_MAX;
        s->input_count--;
        pthread_mutex_unlock(&s->input_mutex);
        return 1;
    }
    pthread_mutex_unlock(&s->input_mutex);

    if (atomic_load(&s->closed)) {
        set_err(err_buf, err_len, "RDMA session closed");
        return -ECANCELED;
    }
    int ctrl_err = atomic_load(&s->sender_ctrl_error);
    if (ctrl_err != 0) {
        set_err(err_buf, err_len, "RDMA host ctrl RX error (%d)", ctrl_err);
        return ctrl_err;
    }
    return 0;
}

int uterm_rdma_session_measure_rtt(UTermRDMASessionRef s,
                                   uint32_t timeout_ms,
                                   uint32_t *out_rtt_micros,
                                   char *err_buf,
                                   size_t err_len) {
    if (!s || !out_rtt_micros || s->is_sender || !s->connected) {
        set_err(err_buf, err_len, "invalid RDMA RTT measure arguments");
        return -EINVAL;
    }
    if (atomic_load(&s->closed)) return -ECANCELED;
    uint32_t wait_ms = timeout_ms > 0 ? timeout_ms : 100;

    pthread_mutex_lock(&s->rtt_mutex);
    uint32_t seq = ++s->rtt_seq_counter;
    if (seq == 0) seq = ++s->rtt_seq_counter;
    s->rtt_pending_seq = seq;
    pthread_mutex_unlock(&s->rtt_mutex);

    // Ensure local receiver thread is spinning so PONG is handled with 0 us delay.
    uterm_rdma_session_wake(s);

    uint64_t ping_now = now_ns();
    RDMACtrlPacket ping;
    memset(&ping, 0, sizeof(ping));
    ping.magic = RDMA_PKT_MAGIC;
    ping.type = RDMA_PKT_PING;
    ping.sequence = seq;
    ping.capture_nanos = ping_now;
    uint32_t vb_period = atomic_load(&s->local_vblank_period_ns);
    uint64_t vb_target = atomic_load(&s->local_vblank_target_ns);
    if (vb_period >= 3000000U && vb_period <= 50000000U && vb_target > 0) {
        uint64_t lead = 0;
        if (vb_target >= ping_now) {
            lead = (vb_target - ping_now) % (uint64_t)vb_period;
        } else {
            uint64_t behind = (ping_now - vb_target) % (uint64_t)vb_period;
            lead = behind == 0 ? 0 : ((uint64_t)vb_period - behind);
        }
        ping.width = vb_period;
        ping.dirty_strip_mask = lead;
    }
    int rc = send_ctrl_packet(s, &ping);
    if (rc != 0) {
        set_err(err_buf, err_len, "RDMA RTT PING send failed (%d)", rc);
        return rc;
    }

    pthread_mutex_lock(&s->rtt_mutex);
    if (s->rtt_completed_seq != seq && !atomic_load(&s->closed)) {
        struct timespec ts;
        struct timeval tv;
        gettimeofday(&tv, NULL);
        uint64_t total_us = (uint64_t)tv.tv_usec + (uint64_t)wait_ms * 1000ULL;
        ts.tv_sec = tv.tv_sec + (time_t)(total_us / 1000000ULL);
        ts.tv_nsec = (long)((total_us % 1000000ULL) * 1000ULL);
        pthread_cond_timedwait(&s->rtt_cond, &s->rtt_mutex, &ts);
    }
    if (s->rtt_completed_seq == seq) {
        *out_rtt_micros = s->rtt_last_micros;
        pthread_mutex_unlock(&s->rtt_mutex);
        return 0;
    }
    pthread_mutex_unlock(&s->rtt_mutex);
    set_err(err_buf, err_len, "RDMA RTT probe timed out");
    return atomic_load(&s->closed) ? -ECANCELED : -ETIMEDOUT;
}

void uterm_rdma_session_set_vblank(UTermRDMASessionRef s,
                                   uint64_t target_vblank_ns,
                                   uint32_t refresh_period_ns) {
    if (!s || refresh_period_ns < 3000000U || refresh_period_ns > 50000000U) return;
    atomic_store(&s->local_vblank_target_ns, target_vblank_ns);
    atomic_store(&s->local_vblank_period_ns, refresh_period_ns);
}

bool uterm_rdma_session_get_peer_vblank(UTermRDMASessionRef s,
                                        uint64_t *out_anchor_ns,
                                        uint32_t *out_period_ns) {
    if (!s || !out_anchor_ns || !out_period_ns) return false;
    uint32_t period = atomic_load(&s->peer_vblank_period_ns);
    uint64_t anchor = atomic_load(&s->peer_vblank_anchor_ns);
    if (period < 3000000U || anchor == 0) return false;
    *out_anchor_ns = anchor;
    *out_period_ns = period;
    return true;
}

static void sha256_to_hex(const unsigned char digest[CC_SHA256_DIGEST_LENGTH], char out[65]) {
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) {
        snprintf(out + i * 2, 3, "%02x", digest[i]);
    }
    out[64] = '\0';
}

static ssize_t pread_exact(int fd, uint8_t *buf, size_t len, uint64_t offset) {
    size_t done = 0;
    while (done < len) {
        ssize_t n = pread(fd, buf + done, len - done, (off_t)(offset + done));
        if (n < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        if (n == 0) break;
        done += (size_t)n;
    }
    return (ssize_t)done;
}

static int pwrite_exact(int fd, const uint8_t *buf, size_t len, uint64_t offset) {
    size_t done = 0;
    while (done < len) {
        ssize_t n = pwrite(fd, buf + done, len - done, (off_t)(offset + done));
        if (n < 0) {
            if (errno == EINTR) continue;
            return -errno;
        }
        done += (size_t)n;
    }
    return 0;
}

static inline uint8_t *bulk_slot_ptr(UTermRDMASessionRef s, uint32_t slot) {
    uint32_t mr_idx = slot / RDMA_BULK_SLOTS_PER_MR;
    uint32_t sub = slot % RDMA_BULK_SLOTS_PER_MR;
    return s->bulk_bufs[mr_idx] + (size_t)sub * (size_t)s->bulk_chunk_bytes;
}

static inline struct ibv_mr *bulk_slot_mr(UTermRDMASessionRef s, uint32_t slot) {
    return s->bulk_mrs[slot / RDMA_BULK_SLOTS_PER_MR];
}

int uterm_rdma_bulk_prepare_receive(UTermRDMASessionRef s,
                                    int fd,
                                    uint64_t offset,
                                    uint64_t length,
                                    uint64_t *out_token,
                                    char *err_buf,
                                    size_t err_len) {
    if (!s || fd < 0 || length == 0 || !out_token) {
        set_err(err_buf, err_len, "invalid bulk prepare arguments");
        return -EINVAL;
    }
    pthread_mutex_lock(&s->bulk_state_mutex);
    if (atomic_load(&s->closed) || !s->bulk_connected || !s->bulk_qp) {
        pthread_mutex_unlock(&s->bulk_state_mutex);
        set_err(err_buf, err_len, "RDMA QP2 bulk lane unavailable");
        return -ENOTCONN;
    }
    if (s->bulk_busy) {
        pthread_mutex_unlock(&s->bulk_state_mutex);
        set_err(err_buf, err_len, "RDMA QP2 bulk lane busy");
        return -EBUSY;
    }
    int dup_fd = dup(fd);
    if (dup_fd < 0) {
        int e = errno;
        pthread_mutex_unlock(&s->bulk_state_mutex);
        set_err(err_buf, err_len, "dup(fd) failed (%d)", e);
        return -e;
    }
    uint64_t chunk = s->bulk_chunk_bytes;
    uint64_t num_chunks = (length + chunk - 1) / chunk;
    uint64_t initial = num_chunks < RDMA_BULK_HW_WINDOW ? num_chunks : RDMA_BULK_HW_WINDOW;
    for (uint64_t i = 0; i < initial; i++) {
        uint32_t slot = (uint32_t)(i % RDMA_BULK_SLOTS);
        if (post_recv_buf(s->bulk_qp, bulk_slot_mr(s, slot), bulk_slot_ptr(s, slot),
                          (uint32_t)chunk, 0x5000ULL | slot) != 0) {
            close(dup_fd);
            s->bulk_connected = false;
            pthread_mutex_unlock(&s->bulk_state_mutex);
            set_err(err_buf, err_len, "failed to pre-post QP2 bulk recv");
            return -EIO;
        }
    }
    s->bulk_busy = true;
    s->bulk_rx_prepared = true;
    atomic_store(&s->bulk_rx_cancelled, false);
    s->bulk_token_seq++;
    s->bulk_rx_token = s->bulk_token_seq;
    s->bulk_rx_fd = dup_fd;
    s->bulk_rx_offset = offset;
    s->bulk_rx_length = length;
    s->bulk_rx_num_chunks = num_chunks;
    s->bulk_rx_posted = initial;
    *out_token = s->bulk_rx_token;
    pthread_mutex_unlock(&s->bulk_state_mutex);
    return 0;
}

int uterm_rdma_bulk_finish_receive(UTermRDMASessionRef s,
                                   uint64_t token,
                                   uint32_t timeout_ms,
                                   UTermRDMABulkResult *out_result,
                                   char *err_buf,
                                   size_t err_len) {
    if (!s || !out_result) {
        set_err(err_buf, err_len, "invalid bulk finish arguments");
        return -EINVAL;
    }
    memset(out_result, 0, sizeof(*out_result));

    int fd = -1;
    uint64_t start_offset = 0;
    uint64_t cur_offset = 0;
    uint64_t remaining = 0;
    uint64_t total_len = 0;
    uint64_t num_chunks = 0;
    uint64_t posted = 0;
    uint32_t chunk = 0;

    pthread_mutex_lock(&s->bulk_state_mutex);
    if (!s->bulk_busy || !s->bulk_rx_prepared || s->bulk_rx_token != token) {
        pthread_mutex_unlock(&s->bulk_state_mutex);
        set_err(err_buf, err_len, "no matching prepared bulk receive");
        return -ENOENT;
    }
    fd = s->bulk_rx_fd;
    start_offset = s->bulk_rx_offset;
    cur_offset = start_offset;
    remaining = s->bulk_rx_length;
    total_len = s->bulk_rx_length;
    num_chunks = s->bulk_rx_num_chunks;
    posted = s->bulk_rx_posted;
    chunk = s->bulk_chunk_bytes;
    s->bulk_rx_prepared = false;
    s->bulk_rx_fd = -1;
    pthread_mutex_unlock(&s->bulk_state_mutex);

    bool use_parallel = s->peer_supports_bulk_v2 || num_chunks == 1;
    uint8_t (*chunk_digests)[CC_SHA256_DIGEST_LENGTH] = NULL;
    if (use_parallel) {
        chunk_digests = calloc((size_t)num_chunks, CC_SHA256_DIGEST_LENGTH);
        if (!chunk_digests) use_parallel = false;
    }

    // Direct-to-PageCache mmap(MAP_SHARED) fast path: pre-allocate APFS extents first so disk-full cannot SIGBUS.
    void *dst_map = MAP_FAILED;
    size_t dst_map_len = 0;
    uint8_t *dst_ptr = NULL;
    struct stat st;
    if (fstat(fd, &st) == 0 && S_ISREG(st.st_mode)) {
        uint64_t end_off = start_offset + total_len;
        bool space_ready = ((uint64_t)st.st_size >= end_off);
        if (!space_ready) {
            uint64_t need_extra = end_off - (uint64_t)st.st_size;
            fstore_t fst = { F_ALLOCATECONTIG | F_ALLOCATEALL, F_PEOFPOSMODE, 0, (off_t)need_extra, 0 };
            if (fcntl(fd, F_PREALLOCATE, &fst) != 0) {
                fst.fst_flags = F_ALLOCATEALL;
                (void)fcntl(fd, F_PREALLOCATE, &fst);
            }
            if (fst.fst_bytesalloc >= (off_t)need_extra && ftruncate(fd, (off_t)end_off) == 0) {
                space_ready = true;
            }
        }
        if (space_ready) {
            size_t page_sz = (size_t)getpagesize();
            uint64_t map_off = (start_offset / page_sz) * page_sz;
            size_t lead = (size_t)(start_offset - map_off);
            dst_map_len = lead + (size_t)total_len;
            dst_map = mmap(NULL, dst_map_len, PROT_WRITE, MAP_FILE | MAP_SHARED, fd, (off_t)map_off);
            if (dst_map != MAP_FAILED) {
                (void)madvise(dst_map, dst_map_len, MADV_SEQUENTIAL);
                dst_ptr = (uint8_t *)dst_map + lead;
            }
        }
    }

    uint64_t per_chunk_timeout_ns = (uint64_t)(timeout_ms > 0 ? timeout_ms : 5000) * 1000000ULL;
    CC_SHA256_CTX sha;
    if (!use_parallel) {
        CC_SHA256_Init(&sha);
    }

    _Atomic int *slot_busy = calloc(RDMA_BULK_SLOTS, sizeof(_Atomic int));
    if (slot_busy) {
        for (uint64_t i = 0; i < posted; i++) {
            atomic_store_explicit(&slot_busy[i % RDMA_BULK_SLOTS], 1, memory_order_relaxed);
        }
    }
    __block _Atomic int worker_err = 0;
    dispatch_group_t io_group = dispatch_group_create();
    dispatch_queue_t io_queue = dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0);

    uint64_t received = 0;
    uint64_t acks_sent = 0;
    uint32_t ack_tx_cursor = 0;
    uint32_t ack_tx_inflight = 0;
    int rc = slot_busy ? 0 : -ENOMEM;
    uint64_t deadline = now_ns() + per_chunk_timeout_ns;

    while (rc == 0 && (received < num_chunks || acks_sent < num_chunks) &&
           !atomic_load(&s->closed) && !atomic_load(&s->bulk_rx_cancelled)) {
        int werr = atomic_load_explicit(&worker_err, memory_order_relaxed);
        if (werr != 0) {
            rc = werr;
            set_err(err_buf, err_len, "pwrite failed (%d)", werr);
            break;
        }

        // Reclaim completed 64 B ACK TX CQEs without blocking.
        while (ack_tx_inflight > 0) {
            struct ibv_wc twcs[16];
            int tn = ibv_poll_cq(s->bulk_tx_cq, 16, twcs);
            if (tn < 0) {
                rc = -EIO;
                set_err(err_buf, err_len, "QP2 ACK TX poll error");
                break;
            }
            if (tn == 0) break;
            for (int i = 0; i < tn; i++) {
                if (twcs[i].status != IBV_WC_SUCCESS) {
                    rc = -EIO;
                    set_err(err_buf, err_len, "QP2 ACK TX completion error");
                    break;
                }
                if (ack_tx_inflight > 0) ack_tx_inflight--;
            }
            if (rc != 0) break;
        }
        if (rc != 0) break;

        // Immediately replenish HW RX ring from the next free slot in the 30-slot MR pool (zero wait on background SHA-256!)
        // and emit pipelined 64 B Credit ACKs. Invariant: rx_inflight = posted - received <= RDMA_BULK_HW_WINDOW (3).
        while (acks_sent < received && ack_tx_inflight < RDMA_BULK_ACK_SLOTS) {
            if (posted < num_chunks) {
                uint32_t next_sl = (uint32_t)(posted % RDMA_BULK_SLOTS);
                if (atomic_load_explicit(&slot_busy[next_sl], memory_order_acquire) != 0) {
                    break;
                }
                atomic_store_explicit(&slot_busy[next_sl], 1, memory_order_relaxed);
                if (post_recv_buf(s->bulk_qp, bulk_slot_mr(s, next_sl), bulk_slot_ptr(s, next_sl),
                                  chunk, 0x5000ULL | next_sl) != 0) {
                    rc = -EIO;
                    set_err(err_buf, err_len, "failed to repost QP2 bulk recv");
                    break;
                }
                posted++;
            }
            uint32_t ack_slot = ack_tx_cursor % RDMA_BULK_ACK_SLOTS;
            ack_tx_cursor++;
            acks_sent++;
            uint8_t *ack_dst = s->bulk_ack_buf + (size_t)ack_slot * RDMA_BULK_ACK_BYTES;
            uint64_t *ack_words = (uint64_t *)ack_dst;
            ack_words[0] = RDMA_PKT_MAGIC;
            ack_words[1] = acks_sent;
            if (post_send_buf(s->bulk_qp, s->bulk_ack_mr, ack_dst, RDMA_BULK_ACK_BYTES, 0x7000ULL | ack_slot) != 0) {
                rc = -EIO;
                set_err(err_buf, err_len, "QP2 ACK post_send failed");
                break;
            }
            ack_tx_inflight++;
            deadline = now_ns() + per_chunk_timeout_ns;
        }
        if (rc != 0) break;
        if (received >= num_chunks) {
            if (now_ns() >= deadline) {
                rc = -ETIMEDOUT;
                set_err(err_buf, err_len, "QP2 bulk receive flush timed out");
                break;
            }
            continue;
        }

        struct ibv_wc rwcs[8];
        int n = ibv_poll_cq(s->bulk_rx_cq, 8, rwcs);
        if (n < 0) {
            rc = -EIO;
            set_err(err_buf, err_len, "QP2 bulk_rx_cq poll error");
            break;
        }
        if (n == 0) {
            if (now_ns() >= deadline) {
                rc = -ETIMEDOUT;
                set_err(err_buf, err_len, "QP2 bulk receive timed out");
                break;
            }
            continue;
        }
        for (int i = 0; i < n; i++) {
            if (rwcs[i].status != IBV_WC_SUCCESS) {
                rc = -EIO;
                set_err(err_buf, err_len, "QP2 bulk receive WC error status=%d", (int)rwcs[i].status);
                break;
            }
            uint32_t slot = (uint32_t)(rwcs[i].wr_id & 0xFFU);
            if (slot >= RDMA_BULK_SLOTS || received >= num_chunks) {
                rc = -EPROTO;
                set_err(err_buf, err_len, "QP2 invalid rx slot");
                break;
            }
            uint8_t *slot_buf = bulk_slot_ptr(s, slot);
            size_t valid_bytes = remaining < chunk ? (size_t)remaining : (size_t)chunk;
            uint64_t seq = received++;
            uint64_t file_off = cur_offset;
            size_t rel_off = (size_t)(file_off - start_offset);
            cur_offset += valid_bytes;
            remaining -= valid_bytes;
            deadline = now_ns() + per_chunk_timeout_ns;

            if (use_parallel) {
                uint8_t *digest_dst = chunk_digests[seq];
                _Atomic int *busy_flag = &slot_busy[slot];
                dispatch_group_async(io_group, io_queue, ^{
                    if (dst_ptr) {
                        memcpy(dst_ptr + rel_off, slot_buf, valid_bytes);
                    } else {
                        int wrc = pwrite_exact(fd, slot_buf, valid_bytes, file_off);
                        if (wrc != 0) atomic_store_explicit(&worker_err, wrc, memory_order_relaxed);
                    }
                    CC_SHA256(slot_buf, (CC_LONG)valid_bytes, digest_dst);
                    atomic_store_explicit(busy_flag, 0, memory_order_release);
                });
            } else {
                CC_SHA256_Update(&sha, slot_buf, (CC_LONG)valid_bytes);
                if (dst_ptr) {
                    memcpy(dst_ptr + rel_off, slot_buf, valid_bytes);
                } else {
                    int wrc = pwrite_exact(fd, slot_buf, valid_bytes, file_off);
                    if (wrc != 0) {
                        rc = wrc;
                        set_err(err_buf, err_len, "pwrite failed (%d)", wrc);
                        break;
                    }
                }
                atomic_store_explicit(&slot_busy[slot], 0, memory_order_release);
            }
        }
    }

    // Drain any remaining ACK TX completions before releasing session busy state.
    uint64_t ack_dl = now_ns() + 200000000ULL;
    while (rc == 0 && ack_tx_inflight > 0 && !atomic_load(&s->closed)) {
        struct ibv_wc twc;
        int tn = ibv_poll_cq(s->bulk_tx_cq, 1, &twc);
        if (tn < 0 || (tn > 0 && twc.status != IBV_WC_SUCCESS)) {
            rc = -EIO;
            break;
        }
        if (tn > 0) ack_tx_inflight--;
        else if (now_ns() >= ack_dl) { rc = -ETIMEDOUT; break; }
    }

    // Always wait for all background page-cache writes & chunk hashes before unmapping or freeing buffers.
    dispatch_group_wait(io_group, DISPATCH_TIME_FOREVER);

    if (rc == 0) {
        int werr = atomic_load_explicit(&worker_err, memory_order_relaxed);
        if (werr != 0) {
            rc = werr;
            set_err(err_buf, err_len, "pwrite failed (%d)", werr);
        }
    }
    if ((atomic_load(&s->closed) || atomic_load(&s->bulk_rx_cancelled)) && rc == 0) {
        rc = -ECANCELED;
        set_err(err_buf, err_len, "RDMA bulk receive cancelled");
    }

    if (dst_map != MAP_FAILED) {
        munmap(dst_map, dst_map_len);
    }
    close(fd);
    pthread_mutex_lock(&s->bulk_state_mutex);
    if (rc != 0) {
        // Disable QP2 on partial failure so leftover WQEs never corrupt subsequent transfers.
        s->bulk_connected = false;
    }
    s->bulk_busy = false;
    pthread_mutex_unlock(&s->bulk_state_mutex);

    if (rc == 0) {
        unsigned char digest[CC_SHA256_DIGEST_LENGTH];
        if (use_parallel) {
            if (num_chunks == 1) {
                memcpy(digest, chunk_digests[0], CC_SHA256_DIGEST_LENGTH);
            } else {
                CC_SHA256(chunk_digests, (CC_LONG)(num_chunks * CC_SHA256_DIGEST_LENGTH), digest);
            }
        } else {
            CC_SHA256_Final(digest, &sha);
        }
        out_result->bytes_transferred = total_len;
        sha256_to_hex(digest, out_result->sha256_hex);
    }
    free(slot_busy);
    free(chunk_digests);
    return rc;
}

void uterm_rdma_bulk_cancel_receive(UTermRDMASessionRef s, uint64_t token) {
    if (!s) return;
    int fd = -1;
    pthread_mutex_lock(&s->bulk_state_mutex);
    if (s->bulk_busy && s->bulk_rx_token == token) {
        atomic_store(&s->bulk_rx_cancelled, true);
        if (s->bulk_rx_prepared) {
            fd = s->bulk_rx_fd;
            s->bulk_rx_fd = -1;
            s->bulk_rx_prepared = false;
            s->bulk_busy = false;
            // Pre-posted RX WQEs remain on bulk_qp -> disable QP2 cleanly to avoid length mismatch later.
            s->bulk_connected = false;
        }
    }
    pthread_mutex_unlock(&s->bulk_state_mutex);
    if (fd >= 0) close(fd);
}

int uterm_rdma_bulk_send_fd(UTermRDMASessionRef s,
                            int fd,
                            uint64_t offset,
                            uint64_t length,
                            uint32_t timeout_ms,
                            UTermRDMABulkResult *out_result,
                            char *err_buf,
                            size_t err_len) {
    if (!s || fd < 0 || length == 0 || !out_result) {
        set_err(err_buf, err_len, "invalid bulk send arguments");
        return -EINVAL;
    }
    memset(out_result, 0, sizeof(*out_result));

    uint32_t chunk = 0;
    pthread_mutex_lock(&s->bulk_state_mutex);
    if (atomic_load(&s->closed) || !s->bulk_connected || !s->bulk_qp) {
        pthread_mutex_unlock(&s->bulk_state_mutex);
        set_err(err_buf, err_len, "RDMA QP2 bulk lane unavailable");
        return -ENOTCONN;
    }
    if (s->bulk_busy) {
        pthread_mutex_unlock(&s->bulk_state_mutex);
        set_err(err_buf, err_len, "RDMA QP2 bulk lane busy");
        return -EBUSY;
    }
    s->bulk_busy = true;
    chunk = s->bulk_chunk_bytes;
    pthread_mutex_unlock(&s->bulk_state_mutex);

    uint64_t num_chunks = (length + chunk - 1) / chunk;
    uint64_t initial_credits = num_chunks < RDMA_BULK_HW_WINDOW ? num_chunks : RDMA_BULK_HW_WINDOW;
    uint64_t initial_acks = num_chunks < RDMA_BULK_ACK_SLOTS ? num_chunks : RDMA_BULK_ACK_SLOTS;
    uint64_t ack_posted = 0;
    int rc = 0;

    // Pre-post up to 64 x 64 B ACK RX buffers BEFORE sending chunk 0!
    for (uint64_t i = 0; i < initial_acks; i++) {
        uint32_t ack_slot = (uint32_t)(i % RDMA_BULK_ACK_SLOTS);
        uint8_t *ack_slot_buf = s->bulk_ack_buf + (size_t)ack_slot * RDMA_BULK_ACK_BYTES;
        if (post_recv_buf(s->bulk_qp, s->bulk_ack_mr, ack_slot_buf, RDMA_BULK_ACK_BYTES, 0x6000ULL | ack_slot) != 0) {
            rc = -EIO;
            set_err(err_buf, err_len, "failed to pre-post QP2 ACK recv");
            break;
        }
        ack_posted++;
    }

    bool use_parallel = s->peer_supports_bulk_v2 || num_chunks == 1;
    uint8_t (*chunk_digests)[CC_SHA256_DIGEST_LENGTH] = NULL;
    if (use_parallel) {
        chunk_digests = calloc((size_t)num_chunks, CC_SHA256_DIGEST_LENGTH);
        if (!chunk_digests) use_parallel = false;
    }

    // Read-only mmap of source file page cache so parallel prefetchers avoid pread syscall overhead.
    void *src_map = MAP_FAILED;
    size_t src_map_len = 0;
    const uint8_t *src_ptr = NULL;
    struct stat st;
    if (fstat(fd, &st) == 0 && S_ISREG(st.st_mode) && (uint64_t)st.st_size >= offset + length) {
        size_t page_sz = (size_t)getpagesize();
        uint64_t map_off = (offset / page_sz) * page_sz;
        size_t lead = (size_t)(offset - map_off);
        src_map_len = lead + (size_t)length;
        src_map = mmap(NULL, src_map_len, PROT_READ, MAP_FILE | MAP_PRIVATE, fd, (off_t)map_off);
        if (src_map != MAP_FAILED) {
            (void)madvise(src_map, src_map_len, MADV_SEQUENTIAL | MADV_WILLNEED);
            src_ptr = (const uint8_t *)src_map + lead;
        }
    }

    CC_SHA256_CTX sha;
    if (!use_parallel) {
        CC_SHA256_Init(&sha);
    }

    // Per-slot states: 0 = FREE, 1 = FILLING, 2 = READY, 3 = DMA_INFLIGHT
    _Atomic int *slot_state = calloc(RDMA_BULK_SLOTS, sizeof(_Atomic int));
    __block _Atomic int worker_err = 0;
    dispatch_group_t io_group = dispatch_group_create();
    dispatch_queue_t io_queue = dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0);
    if (!slot_state && rc == 0) {
        rc = -ENOMEM;
        set_err(err_buf, err_len, "out of memory");
    }

    uint64_t prepare_seq = 0;
    uint64_t sent = 0;
    uint64_t acked = 0;
    uint64_t credits = initial_credits;
    uint64_t tx_inflight = 0;
    uint64_t per_chunk_timeout_ns = (uint64_t)(timeout_ms > 0 ? timeout_ms : 5000) * 1000000ULL;
    uint64_t deadline = now_ns() + per_chunk_timeout_ns;

    while (rc == 0 && acked < num_chunks && !atomic_load(&s->closed)) {
        int werr = atomic_load_explicit(&worker_err, memory_order_relaxed);
        if (werr != 0) {
            rc = werr;
            set_err(err_buf, err_len, "pread short read (%d)", werr);
            break;
        }

        // Reclaim completed local TX CQEs: once local NIC DMA finishes reading slot_buf, immediately free it for prefetch!
        while (tx_inflight > 0) {
            struct ibv_wc twcs[16];
            int tn = ibv_poll_cq(s->bulk_tx_cq, 16, twcs);
            if (tn < 0) {
                rc = -EIO;
                set_err(err_buf, err_len, "QP2 bulk TX poll error");
                break;
            }
            if (tn == 0) break;
            for (int i = 0; i < tn; i++) {
                if (twcs[i].status != IBV_WC_SUCCESS) {
                    rc = -EIO;
                    set_err(err_buf, err_len, "QP2 bulk TX completion error");
                    break;
                }
                uint32_t tx_slot = (uint32_t)(twcs[i].wr_id & 0xFFU);
                if (tx_slot < RDMA_BULK_SLOTS) {
                    atomic_store_explicit(&slot_state[tx_slot], 0, memory_order_release);
                }
                if (tx_inflight > 0) tx_inflight--;
            }
            if (rc != 0) break;
        }
        if (rc != 0) break;

        // Launch parallel background prefetch + chunk SHA-256 workers up to the full 30 MiB window ahead of `sent`.
        while (prepare_seq < num_chunks && (prepare_seq - sent) < RDMA_BULK_SLOTS) {
            uint32_t p_slot = (uint32_t)(prepare_seq % RDMA_BULK_SLOTS);
            if (atomic_load_explicit(&slot_state[p_slot], memory_order_acquire) != 0) break;
            atomic_store_explicit(&slot_state[p_slot], 1, memory_order_relaxed);
            uint64_t seq = prepare_seq++;
            uint64_t rel_off = seq * (uint64_t)chunk;
            size_t want = (length - rel_off) < chunk ? (size_t)(length - rel_off) : (size_t)chunk;
            uint8_t *slot_buf = bulk_slot_ptr(s, p_slot);
            uint8_t *digest_dst = use_parallel ? chunk_digests[seq] : NULL;
            _Atomic int *state_ptr = &slot_state[p_slot];
            uint64_t file_off = offset + rel_off;

            dispatch_group_async(io_group, io_queue, ^{
                if (src_ptr) {
                    memcpy(slot_buf, src_ptr + rel_off, want);
                } else {
                    ssize_t got = pread_exact(fd, slot_buf, want, file_off);
                    if (got != (ssize_t)want) {
                        atomic_store_explicit(&worker_err, -EIO, memory_order_relaxed);
                        atomic_store_explicit(state_ptr, 2, memory_order_release);
                        return;
                    }
                }
                if (want < chunk) {
                    memset(slot_buf + want, 0, chunk - want);
                }
                if (digest_dst) {
                    CC_SHA256(slot_buf, (CC_LONG)want, digest_dst);
                }
                atomic_store_explicit(state_ptr, 2, memory_order_release);
            });
        }

        // Pure zero-wait RDMA DMA submission for all READY slots within the 3-WQE hardware TX ring & receiver credits.
        while (sent < num_chunks && credits > 0 && tx_inflight < RDMA_BULK_HW_WINDOW) {
            uint32_t slot = (uint32_t)(sent % RDMA_BULK_SLOTS);
            if (atomic_load_explicit(&slot_state[slot], memory_order_acquire) != 2) break;
            if (atomic_load_explicit(&worker_err, memory_order_relaxed) != 0) break;
            uint8_t *slot_buf = bulk_slot_ptr(s, slot);
            if (!use_parallel) {
                uint64_t rel_off = sent * (uint64_t)chunk;
                size_t want = (length - rel_off) < chunk ? (size_t)(length - rel_off) : (size_t)chunk;
                CC_SHA256_Update(&sha, slot_buf, (CC_LONG)want);
            }
            atomic_store_explicit(&slot_state[slot], 3, memory_order_relaxed);
            if (post_send_buf(s->bulk_qp, bulk_slot_mr(s, slot), slot_buf, chunk, 0x8000ULL | slot) != 0) {
                rc = -EIO;
                set_err(err_buf, err_len, "QP2 bulk chunk post_send failed");
                break;
            }
            sent++;
            credits--;
            tx_inflight++;
        }
        if (rc != 0) break;

        struct ibv_wc rwcs[16];
        int rn = ibv_poll_cq(s->bulk_rx_cq, 16, rwcs);
        if (rn < 0) {
            rc = -EIO;
            set_err(err_buf, err_len, "QP2 ACK RX poll error");
            break;
        }
        if (rn > 0) {
            for (int i = 0; i < rn; i++) {
                if (rwcs[i].status != IBV_WC_SUCCESS) {
                    rc = -EIO;
                    set_err(err_buf, err_len, "QP2 ACK RX WC error status=%d", (int)rwcs[i].status);
                    break;
                }
                uint32_t ack_slot = (uint32_t)(rwcs[i].wr_id & 0x1FU);
                acked++;
                credits++;
                deadline = now_ns() + per_chunk_timeout_ns;
                if (ack_posted < num_chunks) {
                    uint8_t *ack_slot_buf = s->bulk_ack_buf + (size_t)ack_slot * RDMA_BULK_ACK_BYTES;
                    if (post_recv_buf(s->bulk_qp, s->bulk_ack_mr, ack_slot_buf,
                                      RDMA_BULK_ACK_BYTES, 0x6000ULL | ack_slot) != 0) {
                        rc = -EIO;
                        set_err(err_buf, err_len, "failed to repost QP2 ACK recv");
                        break;
                    }
                    ack_posted++;
                }
            }
            continue;
        }

        if (now_ns() >= deadline) {
            rc = -ETIMEDOUT;
            set_err(err_buf, err_len, "QP2 bulk send timed out waiting for ACK");
            break;
        }
    }

    while (rc == 0 && tx_inflight > 0 && !atomic_load(&s->closed)) {
        struct ibv_wc twc;
        int tn = ibv_poll_cq(s->bulk_tx_cq, 1, &twc);
        if (tn < 0 || (tn > 0 && twc.status != IBV_WC_SUCCESS)) {
            rc = -EIO;
            break;
        }
        if (tn > 0) tx_inflight--;
        else if (now_ns() >= deadline) { rc = -ETIMEDOUT; break; }
    }

    dispatch_group_wait(io_group, DISPATCH_TIME_FOREVER);

    if (rc == 0) {
        int werr = atomic_load_explicit(&worker_err, memory_order_relaxed);
        if (werr != 0) {
            rc = werr;
            set_err(err_buf, err_len, "pread short read (%d)", werr);
        }
    }
    if ((atomic_load(&s->closed) || atomic_load(&s->bulk_rx_cancelled)) && rc == 0) {
        rc = -ECANCELED;
        set_err(err_buf, err_len, "RDMA bulk receive cancelled");
    }

    if (src_map != MAP_FAILED) {
        munmap(src_map, src_map_len);
    }

    pthread_mutex_lock(&s->bulk_state_mutex);
    if (rc != 0) s->bulk_connected = false;
    s->bulk_busy = false;
    pthread_mutex_unlock(&s->bulk_state_mutex);

    if (rc == 0) {
        unsigned char digest[CC_SHA256_DIGEST_LENGTH];
        if (use_parallel) {
            if (num_chunks == 1) {
                memcpy(digest, chunk_digests[0], CC_SHA256_DIGEST_LENGTH);
            } else {
                CC_SHA256(chunk_digests, (CC_LONG)(num_chunks * CC_SHA256_DIGEST_LENGTH), digest);
            }
        } else {
            CC_SHA256_Final(digest, &sha);
        }
        out_result->bytes_transferred = length;
        sha256_to_hex(digest, out_result->sha256_hex);
    }
    free(slot_state);
    free(chunk_digests);
    return rc;
}

void uterm_rdma_session_close(UTermRDMASessionRef s) {
    if (!s) return;
    atomic_store(&s->closed, true);

    pthread_mutex_lock(&s->wake_mutex);
    s->wake_requested = true;
    pthread_cond_broadcast(&s->wake_cond);
    pthread_mutex_unlock(&s->wake_mutex);

    pthread_mutex_lock(&s->queue_mutex);
    pthread_cond_broadcast(&s->queue_cond);
    pthread_mutex_unlock(&s->queue_mutex);

    pthread_mutex_lock(&s->input_mutex);
    pthread_cond_broadcast(&s->input_cond);
    pthread_mutex_unlock(&s->input_mutex);

    pthread_mutex_lock(&s->rtt_mutex);
    pthread_cond_broadcast(&s->rtt_cond);
    pthread_mutex_unlock(&s->rtt_mutex);

    if (s->rx_thread_started) {
        pthread_join(s->rx_thread, NULL);
        s->rx_thread_started = false;
    }
    if (s->sender_ctrl_thread_started) {
        pthread_join(s->sender_ctrl_thread, NULL);
        s->sender_ctrl_thread_started = false;
    }

    pthread_mutex_lock(&s->send_mutex);
    release_sender_cache(s);
    pthread_mutex_unlock(&s->send_mutex);

    release_receiver_pool(s);

    pthread_mutex_lock(&s->queue_mutex);
    while (s->queue_count > 0) {
        UTermRDMAFrameReceiveResult f = s->ready_queue[s->queue_head];
        if (f.surface) CFRelease(f.surface);
        s->queue_head = (s->queue_head + 1) % RDMA_READY_QUEUE_MAX;
        s->queue_count--;
    }
    pthread_mutex_unlock(&s->queue_mutex);

    if (s->bulk_rx_fd >= 0) {
        close(s->bulk_rx_fd);
        s->bulk_rx_fd = -1;
    }
    if (s->bulk_qp) ibv_destroy_qp(s->bulk_qp);
    if (s->bulk_rx_cq) ibv_destroy_cq(s->bulk_rx_cq);
    if (s->bulk_tx_cq) ibv_destroy_cq(s->bulk_tx_cq);
    if (s->bulk_ack_mr) ibv_dereg_mr(s->bulk_ack_mr);
    free(s->bulk_ack_buf);
    for (int m = 0; m < RDMA_BULK_MR_COUNT; m++) {
        if (s->bulk_mrs[m]) ibv_dereg_mr(s->bulk_mrs[m]);
        free(s->bulk_bufs[m]);
    }

    if (s->pixel_qp) ibv_destroy_qp(s->pixel_qp);
    if (s->ctrl_qp) ibv_destroy_qp(s->ctrl_qp);
    if (s->pixel_cq) ibv_destroy_cq(s->pixel_cq);
    if (s->ctrl_rx_cq) ibv_destroy_cq(s->ctrl_rx_cq);
    if (s->ctrl_tx_cq) ibv_destroy_cq(s->ctrl_tx_cq);
    if (s->lz4_mr) ibv_dereg_mr(s->lz4_mr);
    if (s->staging_mr) ibv_dereg_mr(s->staging_mr);
    if (s->ctrl_tx_mr) ibv_dereg_mr(s->ctrl_tx_mr);
    if (s->ctrl_rx_mr) ibv_dereg_mr(s->ctrl_rx_mr);
    free(s->lz4_scratch);
    free(s->lz4_buf);
    free(s->staging_buf);
    free(s->ctrl_tx_buf);
    free(s->ctrl_rx_buf);
    if (s->pd) ibv_dealloc_pd(s->pd);
    if (s->ctx) ibv_close_device(s->ctx);

    pthread_mutex_destroy(&s->bulk_state_mutex);
    pthread_cond_destroy(&s->rtt_cond);
    pthread_mutex_destroy(&s->rtt_mutex);
    pthread_cond_destroy(&s->input_cond);
    pthread_mutex_destroy(&s->input_mutex);
    pthread_cond_destroy(&s->queue_cond);
    pthread_mutex_destroy(&s->queue_mutex);
    pthread_cond_destroy(&s->wake_cond);
    pthread_mutex_destroy(&s->wake_mutex);
    pthread_mutex_destroy(&s->send_mutex);
    pthread_mutex_destroy(&s->ctrl_tx_mutex);
    free(s);
}
