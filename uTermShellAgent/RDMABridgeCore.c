#include "RDMABridgeCore.h"

#if defined(DEBUG) || defined(UTERM_ENABLE_FAKE_RDMA)
#include "RDMAShmSimulator.h"
#endif

#include <CommonCrypto/CommonDigest.h>
#include <CoreFoundation/CoreFoundation.h>
#include <compression.h>
#include <dispatch/dispatch.h>
#include <errno.h>
#include <fcntl.h>
#include <infiniband/verbs.h>
#include <mach/mach_time.h>
#include <os/log.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdatomic.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/qos.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <sys/ucontext.h>
#include <unistd.h>

// Weak-import check so macOS 26.0/26.1 without librdma.dylib gracefully returns unavailable.
extern struct ibv_device **ibv_get_device_list(int *num_devices) __attribute__((weak_import));

static inline bool uterm_rdma_use_sim(void) {
#if defined(DEBUG) || defined(UTERM_ENABLE_FAKE_RDMA)
    return uterm_rdma_sim_is_enabled();
#else
    return false;
#endif
}

static inline struct ibv_device **v_get_device_list(int *num_devices) {
#if defined(DEBUG) || defined(UTERM_ENABLE_FAKE_RDMA)
    if (uterm_rdma_use_sim()) return uterm_rdma_sim_get_device_list(num_devices);
#endif
    return ibv_get_device_list(num_devices);
}

static inline void v_free_device_list(struct ibv_device **list) {
#if defined(DEBUG) || defined(UTERM_ENABLE_FAKE_RDMA)
    if (uterm_rdma_use_sim()) { uterm_rdma_sim_free_device_list(list); return; }
#endif
    ibv_free_device_list(list);
}

static inline const char *v_get_device_name(struct ibv_device *device) {
#if defined(DEBUG) || defined(UTERM_ENABLE_FAKE_RDMA)
    if (uterm_rdma_use_sim()) return uterm_rdma_sim_get_device_name(device);
#endif
    return ibv_get_device_name(device);
}

static inline struct ibv_context *v_open_device(struct ibv_device *device) {
#if defined(DEBUG) || defined(UTERM_ENABLE_FAKE_RDMA)
    if (uterm_rdma_use_sim()) return uterm_rdma_sim_open_device(device);
#endif
    return ibv_open_device(device);
}

static inline int v_close_device(struct ibv_context *context) {
#if defined(DEBUG) || defined(UTERM_ENABLE_FAKE_RDMA)
    if (uterm_rdma_use_sim()) return uterm_rdma_sim_close_device(context);
#endif
    return ibv_close_device(context);
}

static inline int v_query_device(struct ibv_context *context, struct ibv_device_attr *attr) {
#if defined(DEBUG) || defined(UTERM_ENABLE_FAKE_RDMA)
    if (uterm_rdma_use_sim()) return uterm_rdma_sim_query_device(context, attr);
#endif
    return ibv_query_device(context, attr);
}

static inline int v_query_port(struct ibv_context *context, uint8_t port_num, struct ibv_port_attr *attr) {
#if defined(DEBUG) || defined(UTERM_ENABLE_FAKE_RDMA)
    if (uterm_rdma_use_sim()) return uterm_rdma_sim_query_port(context, port_num, attr);
#endif
    return ibv_query_port(context, port_num, attr);
}

static inline int v_query_gid(struct ibv_context *context, uint8_t port_num, int index, union ibv_gid *gid) {
#if defined(DEBUG) || defined(UTERM_ENABLE_FAKE_RDMA)
    if (uterm_rdma_use_sim()) return uterm_rdma_sim_query_gid(context, port_num, index, gid);
#endif
    return ibv_query_gid(context, port_num, index, gid);
}

static inline struct ibv_pd *v_alloc_pd(struct ibv_context *context) {
#if defined(DEBUG) || defined(UTERM_ENABLE_FAKE_RDMA)
    if (uterm_rdma_use_sim()) return uterm_rdma_sim_alloc_pd(context);
#endif
    return ibv_alloc_pd(context);
}

static inline int v_dealloc_pd(struct ibv_pd *pd) {
#if defined(DEBUG) || defined(UTERM_ENABLE_FAKE_RDMA)
    if (uterm_rdma_use_sim()) return uterm_rdma_sim_dealloc_pd(pd);
#endif
    return ibv_dealloc_pd(pd);
}

static inline struct ibv_mr *v_reg_mr(struct ibv_pd *pd, void *addr, size_t length, int access) {
#if defined(DEBUG) || defined(UTERM_ENABLE_FAKE_RDMA)
    if (uterm_rdma_use_sim()) return uterm_rdma_sim_reg_mr(pd, addr, length, access);
#endif
    return ibv_reg_mr(pd, addr, length, access);
}

static inline int v_dereg_mr(struct ibv_mr *mr) {
#if defined(DEBUG) || defined(UTERM_ENABLE_FAKE_RDMA)
    if (uterm_rdma_use_sim()) return uterm_rdma_sim_dereg_mr(mr);
#endif
    return ibv_dereg_mr(mr);
}

static inline struct ibv_cq *v_create_cq(struct ibv_context *context, int cqe, void *cq_context,
                                         struct ibv_comp_channel *channel, int comp_vector) {
#if defined(DEBUG) || defined(UTERM_ENABLE_FAKE_RDMA)
    if (uterm_rdma_use_sim()) return uterm_rdma_sim_create_cq(context, cqe, cq_context, channel, comp_vector);
#endif
    return ibv_create_cq(context, cqe, cq_context, channel, comp_vector);
}

static inline int v_destroy_cq(struct ibv_cq *cq) {
#if defined(DEBUG) || defined(UTERM_ENABLE_FAKE_RDMA)
    if (uterm_rdma_use_sim()) return uterm_rdma_sim_destroy_cq(cq);
#endif
    return ibv_destroy_cq(cq);
}

static inline struct ibv_qp *v_create_qp(struct ibv_pd *pd, struct ibv_qp_init_attr *attr) {
#if defined(DEBUG) || defined(UTERM_ENABLE_FAKE_RDMA)
    if (uterm_rdma_use_sim()) return uterm_rdma_sim_create_qp(pd, attr);
#endif
    return ibv_create_qp(pd, attr);
}

static inline int v_modify_qp(struct ibv_qp *qp, struct ibv_qp_attr *attr, int mask) {
#if defined(DEBUG) || defined(UTERM_ENABLE_FAKE_RDMA)
    if (uterm_rdma_use_sim()) return uterm_rdma_sim_modify_qp(qp, attr, mask);
#endif
    return ibv_modify_qp(qp, attr, mask);
}

static inline int v_destroy_qp(struct ibv_qp *qp) {
#if defined(DEBUG) || defined(UTERM_ENABLE_FAKE_RDMA)
    if (uterm_rdma_use_sim()) return uterm_rdma_sim_destroy_qp(qp);
#endif
    return ibv_destroy_qp(qp);
}

enum {
    RDMA_CTRL_BYTES = 256,
    // 64 个 QP0 接收：接收线程收一帧（最长 1.5 s）期间不读 QP0，对端心跳（推流时 100 ms 一个）、输入都在这里排着。
    RDMA_CTRL_RX_COUNT = 64,
    RDMA_CTRL_TX_COUNT = 16,
    RDMA_PIPE_SLOTS = 3,
    RDMA_MAX_STRIPS = 64,
    RDMA_SENDER_MR_CACHE = 84,
    // 按实际路数定：16 路窗口 + 1 路整屏，每路 2 槽 = 34，留余量。真正的上限是下面的 MR 预算，
    // 被淘汰的格子靠「新 surface 先收全帧」兜住（见 UTERM_RDMA_SEND_NEEDS_FULL_FRAME）。
    RDMA_RECEIVER_POOL_MAX = 84,
    RDMA_MR_CACHE_BUDGET = 80, // 硬件 max_mr = 100，减去固定的 10 个（QP0 收发、小画面收发、LZ4 收发、QP2 两个方向各 2）再留余量
    RDMA_READY_QUEUE_MAX = 8,
    RDMA_INPUT_QUEUE_MAX = 64,
    RDMA_FRAME_TIMEOUT_MS = 1500,
    RDMA_DEFAULT_STRIP_BYTES = 1024 * 1024,
    RDMA_MAX_MR_SAFE = 15728640ULL,
    RDMA_MAX_MR_SEGMENTS = 5,
    RDMA_MAX_FRAME_BYTES = 64 * 1024 * 1024,
    RDMA_MAX_DIMENSION = 16384,
    RDMA_MAX_SLOT = 3,
    RDMA_BULK_CHUNK_BYTES = 1024 * 1024,
    RDMA_BULK_HW_WINDOW = 3, // AppleThunderboltRDMA per-QP ringSize=1024 x 4KiB MTU => max 3 x 1MiB (768 <= 1023) WQEs in HW ring
    RDMA_BULK_MR_COUNT = 2,
    RDMA_BULK_SLOTS_PER_MR = 15,
    RDMA_BULK_SLOTS = RDMA_BULK_MR_COUNT * RDMA_BULK_SLOTS_PER_MR, // 每个方向 30 MiB（2 x 15 MiB MR），第一次用时才登记
    RDMA_BULK_FIRST_CHUNK_MS = 3000,
    RDMA_BULK_RESYNC_MS = 500, // 中途停下后和对端对账的上限；对不上就停用 QP2
    // B2: Parallel lossless LZ4_RAW strip packing (single 15 MiB MR < 15.625 MiB hardware limit)
    RDMA_FRAME_FLAG_LZ4_PACKED = (1U << 0),
    RDMA_FRAME_ACK_NEEDS_FULL = (1U << 0),
    // Capability flags exchanged on QP0 PING/PONG.
    RDMA_CAP_LZ4_PACKED = (1U << 0),
    RDMA_CAP_BULK_MERKLE_V2 = (1U << 1),
    // 线格式 v2（心跳包、ACK 状态位、新 surface 先收全帧）。没有这一位的对端是旧版本：探活直接失败，两端干净地退回 HEVC/TCP。
    RDMA_CAP_WIRE_V2 = (1U << 2),
    // 单会话 3-QP 全双工：QP0 控制/输入与 QP1 像素条带同时支持双向收发（突破 AppleThunderboltRDMA 每口 max_qp = 3 限制）。
    RDMA_CAP_FULL_DUPLEX = (1U << 3),
    // QP2 两个方向各自独立：QP2 上只有等长的 1 MiB 数据块，授信与对账走 QP0。对端没有这一位时不用 QP2（文件走 TCP）。
    RDMA_CAP_BULK_LANES = (1U << 4),
    RDMA_LOCAL_CAPS = RDMA_CAP_LZ4_PACKED | RDMA_CAP_BULK_MERKLE_V2 | RDMA_CAP_WIRE_V2 | RDMA_CAP_FULL_DUPLEX |
                      RDMA_CAP_BULK_LANES,
    RDMA_LZ4_MIN_STRIPS = 4,
    RDMA_LZ4_MAX_PACKED_STRIPS = 15,
    RDMA_LZ4_MAX_PACKED_BYTES = 15 * 1024 * 1024,
    RDMA_LZ4_SCRATCH_STRIDE = (1024 * 1024) + 65536,
    // 心跳：推流（2 s 内有数据）时 100 ms 一个，空闲时 1 s 一个；对端按自己宣告的间隔 ×3 + 余量判死。
    RDMA_HB_HOT_MS = 100,
    RDMA_HB_IDLE_MS = 1000,
};

// 控制线程的轮询分级：只有数据（帧、条带 credit、ACK、输入）算活动，心跳 / PING / PONG 不算，空闲时才真的能睡。
static const uint64_t RDMA_ACTIVE_SPIN_NS = 250000000ULL;   // 0..250 ms：纯自旋
static const uint64_t RDMA_WARM_WINDOW_NS = 2000000000ULL;  // 250 ms..2 s：每 500 µs 醒一次
static const uint64_t RDMA_COOL_WINDOW_NS = 30000000000ULL; // 2..30 s：每 4 ms 醒一次
static const uint64_t RDMA_WARM_SLEEP_US = 500ULL;
static const uint64_t RDMA_COOL_SLEEP_US = 4000ULL;
static const uint64_t RDMA_DEEP_SLEEP_US = 10000ULL;        // > 30 s：每 10 ms 醒一次
static const uint64_t RDMA_HOT_WINDOW_NS = 2000000000ULL;
static const uint64_t RDMA_HB_SLACK_NS = 250000000ULL;
static const uint64_t RDMA_RTT_SPIN_NS = 10000000ULL;       // RTT 测量时两端各自旋 10 ms
static const uint64_t RDMA_CONNECT_GRACE_NS = 2000000000ULL;
// QP1 画面对 QP2 大文件的类雷电等时（Isochronous）抢占参数：
// 画面帧起发的前 1.5 ms 内将 QP2 在途窗口压至 0（独占 DMA 零排队抖动）；大帧超 1.5 ms 或连续零间隔灌帧超 4 ms 时保底 1 槽防饿死；
// 帧间 VBlank 空隙立即弹回 3 槽跑满剩余线速。
static const uint64_t RDMA_ISOCH_SHIELD_NS = 1500000ULL;
static const uint64_t RDMA_ISOCH_MAX_HOLD_NS = 4000000ULL;

#define RDMA_LZ4_PACK_MAGIC 0x50345A4CU /* 'LZ4P' */
#define RDMA_PIXEL_FORMAT_BGRA 0x42475241U /* 'BGRA' */
#define RDMA_PIXEL_FORMAT_L10R 0x6C313072U /* 'l10r' */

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
    RDMA_PKT_HEARTBEAT = 7,
    // QP2 授信（接收方 → 发送方）：dirty_strip_mask = 这条会话至今累计允许发几块，capture_nanos = 至今累计收到几块。
    RDMA_PKT_BULK_CREDIT = 8,
    // 接收方不想收了（写盘出错、被取消、等不到数据）：发送方停下并回 END。
    RDMA_PKT_BULK_ABORT = 9,
    // 发送方停在哪：dirty_strip_mask = 至今累计发出几块。
    RDMA_PKT_BULK_END = 10,
    // 以上三种的 sequence 都是传输令牌（低 32 位）。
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
} SenderMREntry;

typedef struct {
    bool in_use;
    /// 刚建出来、还没收到过全帧：这时收到的局部帧不交给 App，ACK 里要求发送端发全帧。
    bool needs_full;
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

/// QP2 一个方向上的缓冲：第一次用时分配并登记，留到 close（会话活着时不注销 MR）。
typedef struct {
    uint8_t *bufs[RDMA_BULK_MR_COUNT];
    struct ibv_mr *mrs[RDMA_BULK_MR_COUNT];
} BulkPool;

/// 对端最近一次 QP2 授信。
typedef struct {
    uint32_t token;
    uint64_t granted;
    uint64_t acked;
} BulkCredit;

typedef struct {
    bool active;
    RDMACtrlPacket begin;
    ReceiverSurfaceEntry *entry;
    bool is_lz4;
    bool is_full;
    bool swapped_from_valid;
    bool uses_staging; // 整张不到一条带
    bool uses_bounce;  // 目标 surface 没有登记：条带先收进 LZ4 的接收缓冲（15 格轮着用）再拷过去
    uint32_t offsets[RDMA_MAX_STRIPS];
    uint32_t num_strips;
    uint32_t lz4_packed_total;
    uint32_t posted;
    uint32_t received;
    uint64_t rx_start_ns;
    uint64_t deadline_ns;
} RxFrameState;

struct UTermRDMASession {
    bool is_sender;
    atomic_bool connected;
    atomic_bool peer_supports_lz4;
    atomic_bool peer_supports_bulk_lanes;
    atomic_bool peer_seen; // 收到过对端新线格式的 PING / PONG：真的连通了
    atomic_bool peer_supports_full_duplex;
    atomic_bool closed;
    uint32_t strip_bytes;
    uint64_t max_mr_bytes;
    int32_t link_gbps;

    // 生命周期：除 shutdown / close 外的每个公开调用都先 enter、返回前 leave；close 等 inflight 归零再释放。
    pthread_mutex_t life_mutex;
    pthread_cond_t life_cond;
    int inflight;

    struct ibv_context *ctx;
    struct ibv_pd *pd;
    struct ibv_cq *ctrl_tx_cq;
    struct ibv_cq *ctrl_rx_cq;
    struct ibv_cq *pixel_tx_cq;
    struct ibv_cq *pixel_rx_cq;
    struct ibv_qp *ctrl_qp;
    struct ibv_qp *pixel_qp;
    uint16_t local_lid;
    uint32_t local_ctrl_psn;
    uint32_t local_pixel_psn;
    uint32_t local_bulk_psn;
    uint8_t port_num;
    uint8_t gid_index;

    // QP2 大文件：两个方向是两条互不相干的「道」，各自一次跑一个传输，可以同时跑。
    // 计数都是整条会话累计的块数，所以授信是幂等的，取消的传输剩下的接收与授信直接留给下一个用。
    struct ibv_cq *bulk_tx_cq;
    struct ibv_cq *bulk_rx_cq;
    struct ibv_qp *bulk_qp;
    pthread_mutex_t bulk_mutex;
    pthread_cond_t bulk_cond;
    bool bulk_connected; // false = QP2 坏了（或没建成）：两条道都停用
    // 发送道。bulk_tx_sent 归占着道的线程；授信、叫停由控制线程在 bulk_mutex 里写，写完把 bulk_tx_news 加一。
    BulkPool bulk_tx_pool;
    bool bulk_tx_busy;
    atomic_bool bulk_tx_active;  // 只在 bulk_mutex 里改；控制线程据此保持自旋
    uint32_t bulk_tx_token;
    uint32_t bulk_tx_aborted;    // 对端最近叫停的令牌
    BulkCredit bulk_tx_credit;
    _Atomic uint32_t bulk_tx_news;
    uint64_t bulk_tx_sent;
    // 接收道。占着道的线程独用 posted / received / granted。
    BulkPool bulk_rx_pool;
    _Atomic int bulk_rx_slot_busy[RDMA_BULK_SLOTS]; // 挂在 QP2 上、或后台线程还在写盘 / 算哈希
    bool bulk_rx_busy;
    bool bulk_rx_prepared;
    atomic_bool bulk_rx_active;
    atomic_bool bulk_rx_cancelled;
    uint64_t bulk_rx_posted;
    uint64_t bulk_rx_received;
    uint64_t bulk_rx_granted;
    uint64_t bulk_rx_reported;
    uint64_t bulk_rx_reported_token;
    _Atomic uint32_t bulk_rx_end_token; // 对端最近一个 END
    _Atomic uint64_t bulk_rx_end_total;
    uint64_t bulk_rx_token;             // 现在（或上一个）传输的令牌，从 1 递增
    int bulk_rx_fd;
    uint64_t bulk_rx_offset;
    uint64_t bulk_rx_length;

    uint8_t *ctrl_rx_buf;
    struct ibv_mr *ctrl_rx_mr;
    uint8_t *ctrl_tx_buf;
    struct ibv_mr *ctrl_tx_mr;
    uint32_t ctrl_tx_cursor;
    uint32_t ctrl_tx_inflight;
    pthread_mutex_t ctrl_tx_mutex;

    uint8_t *staging_buf;
    struct ibv_mr *staging_mr;
    uint8_t *rx_staging_buf;
    struct ibv_mr *rx_staging_mr;

    // B2: Pre-registered 15 MiB LZ4 packed transport buffers (separate TX/RX MRs for lock-free full-duplex) + sender scratch
    uint8_t *lz4_buf;
    struct ibv_mr *lz4_mr;
    uint8_t *rx_lz4_buf;
    struct ibv_mr *rx_lz4_mr;
    uint8_t *lz4_scratch;
    size_t lz4_scratch_cap;

    // B3: Controller VBlank phase (local on controller, translated anchor on host)
    _Atomic uint64_t local_vblank_target_ns;
    _Atomic uint32_t local_vblank_period_ns;
    _Atomic uint64_t peer_vblank_anchor_ns;
    _Atomic uint32_t peer_vblank_period_ns;

    pthread_mutex_t send_mutex;
    SenderMREntry sender_cache[RDMA_SENDER_MR_CACHE];
    _Atomic int sender_mr_total;

    // Sender-side active frame sync (updated lock-free by the control thread)
    _Atomic uint32_t active_frame_seq;
    _Atomic uint32_t active_frame_credits;
    _Atomic uint32_t active_frame_ack_seq;
    _Atomic uint32_t active_frame_ack_status;
    _Atomic uint32_t active_frame_rx_micros;
    _Atomic int sender_ctrl_error;
    // 发送时发现设备已经被内核收回（拔线）：之后不再碰硬件，控制线程马上报错。
    _Atomic bool device_gone;
    // Isochronous QoS: non-zero monotonic start timestamp while a QP1 visual frame is actively sending/receiving.
    // 两个方向分开记：全双工时一边的帧收完，不能把另一边还在传的那帧的优先权也清掉。
    _Atomic uint64_t video_tx_start_ns;
    _Atomic uint64_t video_rx_start_ns;
    _Atomic uint64_t isoch_preempt_yields;

    // QP0 control thread (both roles) + heartbeat state
    bool ctrl_thread_started;
    pthread_t ctrl_thread;
    _Atomic uint64_t last_peer_rx_ns;
    _Atomic uint32_t peer_hb_interval_ms;
    uint64_t last_hb_tx_ns;      // control thread only
    uint32_t advertised_hb_ms;   // control thread only

    pthread_mutex_t wake_mutex;
    pthread_cond_t wake_cond;
    bool wake_requested;
    uint64_t awake_until_ns;

    ReceiverSurfaceEntry rx_pool[RDMA_RECEIVER_POOL_MAX];
    _Atomic int rx_mr_total;
    uint64_t rx_pool_clock;
    RxFrameState rx_frame;

    pthread_mutex_t queue_mutex;
    pthread_cond_t queue_cond;
    UTermRDMAFrameReceiveResult ready_queue[RDMA_READY_QUEUE_MAX];
    int queue_head;
    int queue_tail;
    int queue_count;
    int rx_error;
    char rx_error_msg[128];
    uint32_t rx_wait_epoch;    // queue_mutex；变了 = 现在等着的收帧调用都别再等、也别拿走帧
    uint32_t input_wait_epoch; // input_mutex；同上，收输入的调用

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

static void deadline_after_ms(struct timespec *ts, uint64_t ms) {
    struct timeval tv;
    gettimeofday(&tv, NULL);
    uint64_t total_us = (uint64_t)tv.tv_usec + ms * 1000ULL;
    ts->tv_sec = tv.tv_sec + (time_t)(total_us / 1000000ULL);
    ts->tv_nsec = (long)((total_us % 1000000ULL) * 1000ULL);
}

static void deadline_after_us(struct timespec *ts, uint64_t us) {
    struct timeval tv;
    gettimeofday(&tv, NULL);
    uint64_t total_us = (uint64_t)tv.tv_usec + us;
    ts->tv_sec = tv.tv_sec + (time_t)(total_us / 1000000ULL);
    ts->tv_nsec = (long)((total_us % 1000000ULL) * 1000ULL);
}

// MARK: - Lifetime

static bool session_enter(UTermRDMASessionRef s) {
    pthread_mutex_lock(&s->life_mutex);
    if (atomic_load(&s->closed)) {
        pthread_mutex_unlock(&s->life_mutex);
        return false;
    }
    s->inflight++;
    pthread_mutex_unlock(&s->life_mutex);
    return true;
}

static void session_leave(UTermRDMASessionRef s) {
    pthread_mutex_lock(&s->life_mutex);
    s->inflight--;
    if (s->inflight == 0) pthread_cond_broadcast(&s->life_cond);
    pthread_mutex_unlock(&s->life_mutex);
}

static void broadcast_locked(pthread_mutex_t *m, pthread_cond_t *c) {
    pthread_mutex_lock(m);
    pthread_cond_broadcast(c);
    pthread_mutex_unlock(m);
}

// MARK: - Helpers

static void gid_to_hex(const union ibv_gid *g, char out[33]) {
    for (int i = 0; i < 16; i++) {
        snprintf(out + i * 2, 3, "%02x", g->raw[i]);
    }
    out[32] = '\0';
}

static int hex_nibble(char c) {
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return c - 'a' + 10;
    if (c >= 'A' && c <= 'F') return c - 'A' + 10;
    return -1;
}

static int hex_to_gid(const char *hex, union ibv_gid *g) {
    if (!hex || strnlen(hex, 33) != 32) return -EINVAL;
    for (int i = 0; i < 16; i++) {
        int hi = hex_nibble(hex[i * 2]);
        int lo = hex_nibble(hex[i * 2 + 1]);
        if (hi < 0 || lo < 0) return -EINVAL;
        g->raw[i] = (uint8_t)((hi << 4) | lo);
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

static bool valid_mtu(uint32_t mtu) {
    return mtu == 256 || mtu == 512 || mtu == 1024 || mtu == 2048 || mtu == 4096;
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
    uint32_t raw = (uint32_t)(((uint64_t)total_bytes + strip_bytes - 1) / strip_bytes);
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

/// 这一帧是不是把整帧每条条带都覆盖了（发送端与接收端用同一套规则算）。
static bool frame_mask_is_full(uint32_t total_bytes, uint32_t strip_bytes, uint64_t dirty_mask) {
    uint32_t tmp[RDMA_MAX_STRIPS];
    uint32_t count = compute_strip_count(total_bytes, strip_bytes);
    return count > 0 && build_strip_offsets(total_bytes, strip_bytes, dirty_mask, tmp) == count;
}

// MARK: - 拔线时的门铃页
//
// 驱动的 post_send / post_recv 最后一步是往映射进本进程的一页设备内存写一个字（门铃）。拔线时内核当场收回这一页，
// 正在发的线程踩空，整个辅助程序段错误退出（2026-12-17 真机，两台都有，tbt_post_send+636）：画面、传到一半的文件、
// 远程命令一起没。写门铃是最后一步、之前不拿锁，所以跳过这一条写指令就能让驱动正常返回；随后把会话标成设备没了。
// 只管「本线程正在调驱动发送」时的写踩空，别处的段错误照旧崩溃。
// 兜不住的：收回的地址已经被别的可写映射占用，那一下会写进别人的内存（窗口只有拔线到会话报错之间）。

typedef struct {
    volatile sig_atomic_t faults;
} RDMADoorbellGuard;

static pthread_key_t g_doorbell_key;
static pthread_once_t g_doorbell_once = PTHREAD_ONCE_INIT;
static struct sigaction g_previous_segv;
static struct sigaction g_previous_bus;

static void doorbell_fault_handler(int sig, siginfo_t *info, void *context) {
    (void)info;
#if defined(__arm64__) && !defined(__arm64e__)
    RDMADoorbellGuard *guard = pthread_getspecific(g_doorbell_key);
    ucontext_t *uc = context;
    const uint32_t esr = uc->uc_mcontext->__es.__esr;
    const bool data_abort = (esr >> 26) == 0x24;  // EC：用户态的数据访问异常
    const bool is_write = (esr & (1U << 6)) != 0; // WnR
    if (guard && guard->faults < 8 && data_abort && is_write) {
        guard->faults++;
        uc->uc_mcontext->__ss.__pc += 4;
        return;
    }
#else
    (void)context;
#endif
    // 不是门铃：还原原来的处理方式，重新执行到这里时照常崩溃、照常出崩溃报告。
    sigaction(sig, sig == SIGBUS ? &g_previous_bus : &g_previous_segv, NULL);
}

static void install_doorbell_guard(void) {
    pthread_key_create(&g_doorbell_key, NULL);
    struct sigaction action;
    memset(&action, 0, sizeof(action));
    action.sa_sigaction = doorbell_fault_handler;
    action.sa_flags = SA_SIGINFO | SA_NODEFER;
    sigemptyset(&action.sa_mask);
    sigaction(SIGSEGV, &action, &g_previous_segv);
    sigaction(SIGBUS, &action, &g_previous_bus);
}

static int post_recv_buf(UTermRDMASessionRef s, struct ibv_qp *qp, struct ibv_mr *mr, void *addr, uint32_t len, uint64_t wr_id) {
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
    if (atomic_load_explicit(&s->device_gone, memory_order_acquire)) return ENODEV;
    struct ibv_recv_wr *bad = NULL;
    RDMADoorbellGuard guard = {0};
    pthread_setspecific(g_doorbell_key, &guard);
    int rc = ibv_post_recv(qp, &wr, &bad);
    pthread_setspecific(g_doorbell_key, NULL);
    if (guard.faults != 0) {
        atomic_store_explicit(&s->device_gone, true, memory_order_release);
        return ENODEV;
    }
    return rc;
}

static int post_send_buf(UTermRDMASessionRef s, struct ibv_qp *qp, struct ibv_mr *mr, void *addr, uint32_t len, uint64_t wr_id) {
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
    if (atomic_load_explicit(&s->device_gone, memory_order_acquire)) return ENODEV;
    struct ibv_send_wr *bad = NULL;
    RDMADoorbellGuard guard = {0};
    pthread_setspecific(g_doorbell_key, &guard);
    int rc = ibv_post_send(qp, &wr, &bad);
    pthread_setspecific(g_doorbell_key, NULL);
    if (guard.faults != 0) {
        atomic_store_explicit(&s->device_gone, true, memory_order_release);
        return ENODEV;
    }
    return rc;
}

/// Non-blocking pipelined QP0 control send: reclaims completed TX CQEs first and only waits
/// if all RDMA_CTRL_TX_COUNT slots are in flight.
static int send_ctrl_packet(UTermRDMASessionRef s, const RDMACtrlPacket *pkt) {
    pthread_mutex_lock(&s->ctrl_tx_mutex);
    if (atomic_load(&s->closed)) {
        pthread_mutex_unlock(&s->ctrl_tx_mutex);
        return -ECANCELED;
    }
    while (s->ctrl_tx_inflight > 0) {
        struct ibv_wc wcs[16];
        int n = ibv_poll_cq(s->ctrl_tx_cq, 16, wcs);
        if (n < 0) {
            pthread_mutex_unlock(&s->ctrl_tx_mutex);
            return -EIO;
        }
        if (n == 0) break;
        for (int i = 0; i < n; i++) {
            if (s->ctrl_tx_inflight > 0) s->ctrl_tx_inflight--;
            if (wcs[i].status != IBV_WC_SUCCESS) {
                pthread_mutex_unlock(&s->ctrl_tx_mutex);
                return -EIO;
            }
        }
    }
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
            s->ctrl_tx_inflight--;
            if (wc.status != IBV_WC_SUCCESS) {
                pthread_mutex_unlock(&s->ctrl_tx_mutex);
                return -EIO;
            }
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
    int rc = post_send_buf(s, s->ctrl_qp, s->ctrl_tx_mr, dst, RDMA_CTRL_BYTES, 0x1000ULL | slot);
    if (rc != 0) {
        pthread_mutex_unlock(&s->ctrl_tx_mutex);
        return -EIO;
    }
    s->ctrl_tx_inflight++;
    pthread_mutex_unlock(&s->ctrl_tx_mutex);
    return 0;
}

static void init_ctrl_packet(RDMACtrlPacket *pkt, uint16_t type) {
    memset(pkt, 0, sizeof(*pkt));
    pkt->magic = RDMA_PKT_MAGIC;
    pkt->type = type;
}

/// Polls ctrl_rx_cq once; if a packet arrived, copies it to out_pkt and immediately reposts the RX slot.
/// Returns 1 if packet received, 0 if empty, negative errno on error.
static int poll_ctrl_packet(UTermRDMASessionRef s, RDMACtrlPacket *out_pkt) {
    if (atomic_load_explicit(&s->device_gone, memory_order_acquire)) return -ENODEV;
    struct ibv_wc wc;
    int n = ibv_poll_cq(s->ctrl_rx_cq, 1, &wc);
    if (n < 0) return -EIO;
    if (n == 0) return 0;
    if (wc.status != IBV_WC_SUCCESS) return -EIO;
    if (wc.byte_len != RDMA_CTRL_BYTES) return -EPROTO;
    uint32_t slot = (uint32_t)(wc.wr_id & 0xFFU);
    if (slot >= RDMA_CTRL_RX_COUNT) return -EPROTO;
    uint8_t *src = s->ctrl_rx_buf + (size_t)slot * RDMA_CTRL_BYTES;
    memcpy(out_pkt, src, RDMA_CTRL_BYTES);
    if (post_recv_buf(s, s->ctrl_qp, s->ctrl_rx_mr, src, RDMA_CTRL_BYTES, slot) != 0) {
        return -EIO;
    }
    if (out_pkt->magic != RDMA_PKT_MAGIC) return 0;
    atomic_store(&s->last_peer_rx_ns, now_ns());
    return 1;
}

static int transition_qp_to_init(struct ibv_qp *qp, uint8_t port_num) {
    struct ibv_qp_attr qa;
    memset(&qa, 0, sizeof(qa));
    qa.qp_state = IBV_QPS_INIT;
    qa.pkey_index = 0;
    qa.port_num = port_num;
    qa.qp_access_flags = IBV_ACCESS_LOCAL_WRITE;
    return v_modify_qp(qp, &qa, IBV_QP_STATE | IBV_QP_PKEY_INDEX | IBV_QP_PORT | IBV_QP_ACCESS_FLAGS);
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
    int rc = v_modify_qp(qp, &qa, IBV_QP_STATE | IBV_QP_AV | IBV_QP_PATH_MTU | IBV_QP_DEST_QPN | IBV_QP_RQ_PSN);
    if (rc != 0) return rc;

    memset(&qa, 0, sizeof(qa));
    qa.qp_state = IBV_QPS_RTS;
    qa.sq_psn = sq_psn;
    return v_modify_qp(qp, &qa, IBV_QP_STATE | IBV_QP_SQ_PSN);
}

// MARK: - Segmented MRs, sender cache, receiver pool

static void deregister_segmented_mr(RDMASegmentedMR *smr) {
    if (!smr) return;
    for (int i = 0; i < smr->count; i++) {
        if (smr->segs[i].mr) {
            v_dereg_mr(smr->segs[i].mr);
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
        struct ibv_mr *mr = v_reg_mr(pd, (uint8_t *)base + off, len, IBV_ACCESS_LOCAL_WRITE);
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

// MR 登记的规矩：**会话活着时一个也不注销。**
// 驱动把刚注销的登记号立刻分给下一次登记，而活着的 QP 还按旧映射访问，内核随即把整条通道的 QP 打成错误态
// （2026-12-17 真机：重用旧号的两次都在几毫秒内断，拿到新号的那次没事；表现是刚接上 RDMA 约 1 s 就掉回 HEVC）。
// 所以换下来的 surface 连同登记一起留作备用、轮着用；名额（RDMA_MR_CACHE_BUDGET）用光时这一帧以 ENOBUFS 失败，
// 上层退回 HEVC 并换一条新会话。全部登记只在 close 里、QP 销毁之后注销。

static void release_sender_entry(SenderMREntry *e) {
    deregister_segmented_mr(&e->smr);
    if (e->surface) CFRelease(e->surface);
    memset(e, 0, sizeof(*e));
}

static void release_sender_cache(UTermRDMASessionRef s) {
    for (int i = 0; i < RDMA_SENDER_MR_CACHE; i++) {
        release_sender_entry(&s->sender_cache[i]);
    }
    atomic_store(&s->sender_mr_total, 0);
}

static int estimated_segments(UTermRDMASessionRef s, size_t bytes) {
    int n = (int)((bytes + s->max_mr_bytes - 1) / s->max_mr_bytes) + 1;
    return n > RDMA_MAX_MR_SEGMENTS ? RDMA_MAX_MR_SEGMENTS : n;
}

/// 返回 NULL 时 errno 说明原因（ENOBUFS = 登记名额用光）。
static RDMASegmentedMR *sender_get_or_register_smr(UTermRDMASessionRef s, IOSurfaceRef surface,
                                                   void *base, size_t alloc_size) {
    IOSurfaceID sid = IOSurfaceGetID(surface);
    SenderMREntry *target = NULL;
    for (int i = 0; i < RDMA_SENDER_MR_CACHE; i++) {
        SenderMREntry *e = &s->sender_cache[i];
        if (e->smr.count == 0) {
            if (!target) target = e;
            continue;
        }
        if (e->surface_id == sid && e->base == base && e->alloc_size == alloc_size) return &e->smr;
    }
    int used = atomic_load(&s->sender_mr_total) + atomic_load(&s->rx_mr_total);
    if (!target || used + estimated_segments(s, alloc_size) > RDMA_MR_CACHE_BUDGET) {
        errno = ENOBUFS;
        return NULL;
    }
    RDMASegmentedMR smr;
    if (register_segmented_mr(s->pd, base, alloc_size, s->max_mr_bytes, s->strip_bytes, &smr) != 0) {
        if (errno == 0) errno = ENOMEM;
        return NULL;
    }
    CFRetain(surface);
    target->surface = surface;
    target->surface_id = sid;
    target->base = base;
    target->alloc_size = alloc_size;
    target->smr = smr;
    atomic_fetch_add(&s->sender_mr_total, smr.count);
    return &target->smr;
}

/// 只在 close 里用，或用于没登记过 MR 的小 surface。
static void release_receiver_entry(ReceiverSurfaceEntry *e) {
    deregister_segmented_mr(&e->smr);
    if (e->surface) CFRelease(e->surface);
    memset(e, 0, sizeof(*e));
}

static void release_receiver_pool(UTermRDMASessionRef s) {
    for (int i = 0; i < RDMA_RECEIVER_POOL_MAX; i++) {
        release_receiver_entry(&s->rx_pool[i]);
    }
    atomic_store(&s->rx_mr_total, 0);
}

/// 建一块接收用的 IOSurface 并注册分段 MR。不设 `IOSurfaceIsGlobal`：surface 经 XPC 以 mach port 交给 App，
/// 不需要（也不能让）本机别的进程按 ID 查到远端屏幕的像素。
/// `registers` 为 false：不登记（小画面，或登记名额用光），条带经已登记的缓冲收再拷进来。
static IOSurfaceRef create_rx_surface(UTermRDMASessionRef s, uint32_t width, uint32_t height, uint32_t bytes_per_row,
                                      uint32_t pixel_format, uint32_t total_bytes, bool registers, void **out_base,
                                      size_t *out_alloc, RDMASegmentedMR *out_smr) {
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

    const void *keys[5] = {
        kIOSurfaceWidth,
        kIOSurfaceHeight,
        kIOSurfaceBytesPerElement,
        kIOSurfaceBytesPerRow,
        kIOSurfacePixelFormat,
    };
    const void *vals[5] = { cf_w, cf_h, cf_bpe, cf_bpr, cf_fmt };
    CFDictionaryRef props = CFDictionaryCreate(kCFAllocatorDefault, keys, vals, 5,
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
    memset(out_smr, 0, sizeof(*out_smr));
    if (registers &&
        register_segmented_mr(s->pd, base, alloc_size, s->max_mr_bytes, s->strip_bytes, out_smr) != 0) {
        CFRelease(surf);
        return NULL;
    }
    *out_base = base;
    *out_alloc = alloc_size;
    return surf;
}

static bool rx_geometry_matches(const ReceiverSurfaceEntry *e, uint32_t width, uint32_t height,
                                uint32_t bytes_per_row, uint32_t pixel_format, uint32_t total_bytes) {
    return e->surface && e->width == width && e->height == height && e->bytes_per_row == bytes_per_row &&
           e->pixel_format == pixel_format && e->alloc_size >= total_bytes;
}

/// 找一块现在没人用的同尺寸备用块；没有就在名额内新建一块。都不行返回 NULL。
/// 返回的块还没分给任何 (channel, slot)，内容不保证。
static ReceiverSurfaceEntry *receiver_take_free_surface(UTermRDMASessionRef s, uint32_t width, uint32_t height,
                                                        uint32_t bytes_per_row, uint32_t pixel_format,
                                                        uint32_t total_bytes) {
    ReceiverSurfaceEntry *empty = NULL;
    ReceiverSurfaceEntry *disposable = NULL; // 没登记过 MR、最久没用的：可以直接放掉腾格子
    for (int i = 0; i < RDMA_RECEIVER_POOL_MAX; i++) {
        ReceiverSurfaceEntry *e = &s->rx_pool[i];
        if (!e->surface) {
            if (!empty) empty = e;
            continue;
        }
        if (!e->in_use && rx_geometry_matches(e, width, height, bytes_per_row, pixel_format, total_bytes) &&
            !IOSurfaceIsInUse(e->surface)) {
            return e;
        }
        if (e->smr.count == 0 && !e->in_use) {
            // 没登记过、又对不上尺寸的备用块随时能放，别攒着。
            if (!rx_geometry_matches(e, width, height, bytes_per_row, pixel_format, total_bytes)) {
                release_receiver_entry(e);
                if (!empty) empty = e;
                continue;
            }
        }
        if (e->smr.count == 0 && (!disposable || e->last_used < disposable->last_used)) disposable = e;
    }
    // 不到一条带的小画面不用登记，经 staging 收。名额用光时大画面也不登记，经 LZ4 的接收缓冲收（多一次拷贝，会话不用拆）。
    int used_mr = atomic_load(&s->sender_mr_total) + atomic_load(&s->rx_mr_total);
    bool registers = total_bytes >= s->strip_bytes &&
                     used_mr + estimated_segments(s, total_bytes) <= RDMA_MR_CACHE_BUDGET;
    if (!registers && total_bytes >= s->strip_bytes && !s->rx_lz4_mr) return NULL;
    if (!empty) {
        if (!disposable) return NULL;
        release_receiver_entry(disposable);
        empty = disposable;
    }
    void *base = NULL;
    size_t alloc_size = 0;
    RDMASegmentedMR smr;
    IOSurfaceRef surf = create_rx_surface(s, width, height, bytes_per_row, pixel_format, total_bytes, registers,
                                          &base, &alloc_size, &smr);
    if (!surf) return NULL;
    memset(empty, 0, sizeof(*empty));
    empty->width = width;
    empty->height = height;
    empty->bytes_per_row = bytes_per_row;
    empty->pixel_format = pixel_format;
    empty->alloc_size = alloc_size;
    empty->surface = surf;
    empty->base = base;
    empty->smr = smr;
    atomic_fetch_add(&s->rx_mr_total, smr.count);
    return empty;
}

/// 把 `from` 里这一帧不会重写的条带拷到 `to`（这一槽累积的脏区记账在旧内容上）。
static void copy_retained_strips(UTermRDMASessionRef s, const ReceiverSurfaceEntry *from, ReceiverSurfaceEntry *to,
                                 uint32_t total_bytes, uint64_t incoming_mask) {
    size_t length = from->alloc_size < to->alloc_size ? from->alloc_size : to->alloc_size;
    size_t strips = ((size_t)total_bytes + s->strip_bytes - 1) / s->strip_bytes;
    IOSurfaceLock(from->surface, kIOSurfaceLockReadOnly, NULL);
    IOSurfaceLock(to->surface, 0, NULL);
    if (strips > 64) {
        memcpy(to->base, from->base, length);
    } else {
        for (size_t i = 0; i < strips; i++) {
            if ((incoming_mask >> i) & 1ULL) continue;
            size_t off = i * (size_t)s->strip_bytes;
            if (off >= length) break;
            size_t len = length - off < s->strip_bytes ? length - off : s->strip_bytes;
            memcpy((uint8_t *)to->base + off, (const uint8_t *)from->base + off, len);
        }
    }
    IOSurfaceUnlock(to->surface, 0, NULL);
    IOSurfaceUnlock(from->surface, kIOSurfaceLockReadOnly, NULL);
}

/// `incoming_mask`：这一帧会整条重写的条带（压缩帧只写其中一部分，传 0）。
/// `out_swapped_from_valid`：若因原槽正在扫描输出而切换到备用表面、且原槽基底像素完整（非 `needs_full`），置 true。
static ReceiverSurfaceEntry *receiver_get_or_create_surface(UTermRDMASessionRef s,
                                                            uint32_t channel, uint32_t slot,
                                                            uint32_t width, uint32_t height,
                                                            uint32_t bytes_per_row,
                                                            uint32_t pixel_format,
                                                            uint32_t total_bytes,
                                                            uint64_t incoming_mask,
                                                            bool *out_swapped_from_valid) {
    if (out_swapped_from_valid) *out_swapped_from_valid = false;
    s->rx_pool_clock++;
    ReceiverSurfaceEntry *current = NULL;
    for (int i = 0; i < RDMA_RECEIVER_POOL_MAX; i++) {
        ReceiverSurfaceEntry *e = &s->rx_pool[i];
        if (e->in_use && e->channel == channel && e->slot == slot) {
            current = e;
            break;
        }
    }
    if (current && !rx_geometry_matches(current, width, height, bytes_per_row, pixel_format, total_bytes)) {
        // 换了尺寸：旧块留作备用（登记不注销），万一又换回来还能用。
        current->in_use = false;
        current = NULL;
    }
    if (current && !IOSurfaceIsInUse(current->surface)) {
        current->last_used = s->rx_pool_clock;
        return current;
    }
    ReceiverSurfaceEntry *fresh = receiver_take_free_surface(s, width, height, bytes_per_row, pixel_format, total_bytes);
    if (current) {
        if (!fresh) {
            // MR 名额用尽时优先借用池里其他通道/槽位最久未用且此刻未被 WindowServer 占用的同尺寸表面，
            // 避免直接往正被扫描输出的 `current` 表面上抢写导致局部黑块或撕裂。
            for (int i = 0; i < RDMA_RECEIVER_POOL_MAX; i++) {
                ReceiverSurfaceEntry *e = &s->rx_pool[i];
                if (e != current &&
                    rx_geometry_matches(e, width, height, bytes_per_row, pixel_format, total_bytes) &&
                    !IOSurfaceIsInUse(e->surface) && (!fresh || e->last_used < fresh->last_used)) {
                    fresh = e;
                }
            }
        }
        // 仍然没有可换的就只能写在用着的那块上（不让整条会话失败）。
        if (!fresh) {
            current->last_used = s->rx_pool_clock;
            return current;
        }
        bool donor_valid = !current->needs_full;
        copy_retained_strips(s, current, fresh, total_bytes, incoming_mask);
        // 新换上的表面尚未收到 `incoming_mask` 对应的条带：先标 `needs_full = true`，
        // 仅在 `rx_frame_step` 全量收齐/解完后才清零，杜绝早退或中止把未写入的黑条带留进该槽。
        fresh->needs_full = true;
        if (out_swapped_from_valid) *out_swapped_from_valid = donor_valid;
        current->in_use = false;
    } else {
        if (!fresh) {
            // 名额用光：拿别的通道最久没用的同尺寸块（它下次来时按新块处理、要全帧）。
            for (int i = 0; i < RDMA_RECEIVER_POOL_MAX; i++) {
                ReceiverSurfaceEntry *e = &s->rx_pool[i];
                if (rx_geometry_matches(e, width, height, bytes_per_row, pixel_format, total_bytes) &&
                    !IOSurfaceIsInUse(e->surface) && (!fresh || e->last_used < fresh->last_used)) {
                    fresh = e;
                }
            }
            if (!fresh) return NULL;
        }
        fresh->needs_full = true;
    }
    fresh->in_use = true;
    fresh->channel = channel;
    fresh->slot = slot;
    fresh->last_used = s->rx_pool_clock;
    return fresh;
}

// MARK: - Receiver (controller) frame path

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
        // Drop oldest unconsumed frame to keep latency minimal (slot surfaces persist, so no content is lost).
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

/// 对端发来的帧头一处校验全：尺寸、行宽、字节数、像素格式、槽位、条带大小、标志位。
static bool frame_begin_is_valid(UTermRDMASessionRef s, const RDMACtrlPacket *b) {
    if (b->width == 0 || b->width > RDMA_MAX_DIMENSION || b->height == 0 || b->height > RDMA_MAX_DIMENSION) return false;
    if ((uint64_t)b->bytes_per_row < (uint64_t)b->width * 4ULL || b->bytes_per_row > RDMA_MAX_DIMENSION * 4U * 2U) return false;
    if (b->total_bytes == 0 || b->total_bytes > RDMA_MAX_FRAME_BYTES) return false;
    if ((uint64_t)b->total_bytes > (uint64_t)b->bytes_per_row * (uint64_t)b->height) return false;
    if (b->pixel_format != RDMA_PIXEL_FORMAT_BGRA && b->pixel_format != RDMA_PIXEL_FORMAT_L10R) return false;
    if (b->slot > RDMA_MAX_SLOT) return false;
    if (b->strip_bytes != s->strip_bytes) return false;
    if ((b->flags & ~(uint16_t)RDMA_FRAME_FLAG_LZ4_PACKED) != 0) return false;
    return true;
}

static void rx_frame_abort(UTermRDMASessionRef s) {
    if (!s->rx_frame.active) return;
    if (s->rx_frame.entry && s->rx_frame.entry->surface) {
        IOSurfaceUnlock(s->rx_frame.entry->surface, 0, NULL);
    }
    s->rx_frame.active = false;
    s->rx_frame.entry = NULL;
    atomic_store_explicit(&s->video_rx_start_ns, 0, memory_order_release);
}

/// 第 `index` 条带收到哪（及它所在的 MR）。
static struct ibv_mr *rx_strip_target(UTermRDMASessionRef s, const RxFrameState *rf, uint32_t index, void **out_dst) {
    if (rf->is_lz4) {
        *out_dst = s->rx_lz4_buf + (size_t)index * (size_t)s->strip_bytes;
        return s->rx_lz4_mr;
    }
    if (rf->uses_staging) {
        *out_dst = s->rx_staging_buf;
        return s->rx_staging_mr;
    }
    if (rf->uses_bounce) {
        *out_dst = s->rx_lz4_buf + (size_t)(index % RDMA_LZ4_MAX_PACKED_STRIPS) * (size_t)s->strip_bytes;
        return s->rx_lz4_mr;
    }
    *out_dst = (uint8_t *)rf->entry->base + rf->offsets[index];
    return segmented_mr_for_range(&rf->entry->smr, rf->offsets[index], s->strip_bytes);
}

/// 非阻塞启动入站帧接收：校验帧头、选好目标 surface、预挂首批 QP1 接收并立刻发初始 credit，随后返回控制循环。
/// 全双工下双向同时起帧时，控制线程仍能立刻读到本端出站帧所需的 STRIP_CREDIT / FRAME_ACK，绝不死锁。
static int rx_frame_start(UTermRDMASessionRef s, const RDMACtrlPacket *begin) {
    if (s->rx_frame.active) return -EPROTO;
    if (!frame_begin_is_valid(s, begin)) return -EINVAL;
    bool is_lz4 = (begin->flags & RDMA_FRAME_FLAG_LZ4_PACKED) != 0;
    bool swapped_from_valid = false;
    ReceiverSurfaceEntry *entry = receiver_get_or_create_surface(
        s, begin->channel, begin->slot, begin->width, begin->height,
        begin->bytes_per_row, begin->pixel_format, begin->total_bytes, is_lz4 ? 0 : begin->dirty_strip_mask,
        &swapped_from_valid);
    if (!entry) return -ENOBUFS;

    bool is_full = frame_mask_is_full(begin->total_bytes, s->strip_bytes, begin->dirty_strip_mask);
    uint32_t offsets[RDMA_MAX_STRIPS];
    uint32_t num_strips = 0;
    uint32_t lz4_packed_total = 0;
    if (is_lz4) {
        if (!s->rx_lz4_buf || !s->rx_lz4_mr ||
            begin->strip_count == 0 || begin->strip_count > RDMA_LZ4_MAX_PACKED_STRIPS ||
            begin->status < sizeof(RDMALZ4PackHeader) ||
            (uint64_t)begin->status > (uint64_t)begin->strip_count * (uint64_t)s->strip_bytes ||
            (size_t)begin->strip_count * (size_t)s->strip_bytes > RDMA_LZ4_MAX_PACKED_BYTES) {
            return -EINVAL;
        }
        num_strips = begin->strip_count;
        lz4_packed_total = begin->status;
    } else {
        num_strips = build_strip_offsets(begin->total_bytes, s->strip_bytes, begin->dirty_strip_mask, offsets);
        if (num_strips == 0) return -EINVAL;
    }

    RxFrameState *rf = &s->rx_frame;
    rf->begin = *begin;
    rf->entry = entry;
    rf->is_lz4 = is_lz4;
    rf->is_full = is_full;
    rf->swapped_from_valid = swapped_from_valid;
    rf->uses_staging = !is_lz4 && begin->total_bytes < s->strip_bytes;
    rf->uses_bounce = !is_lz4 && !rf->uses_staging && entry->smr.count == 0;
    if (!is_lz4) memcpy(rf->offsets, offsets, num_strips * sizeof(uint32_t));
    rf->num_strips = num_strips;
    rf->lz4_packed_total = lz4_packed_total;
    rf->posted = 0;
    rf->received = 0;
    uint32_t initial_credits = num_strips < RDMA_PIPE_SLOTS ? num_strips : RDMA_PIPE_SLOTS;

    IOSurfaceLock(entry->surface, 0, NULL);

    // Pre-post first batch of QP1 recvs BEFORE granting strip credits to sender!
    for (uint32_t i = 0; i < initial_credits; i++) {
        void *dst = NULL;
        struct ibv_mr *mr = rx_strip_target(s, rf, i, &dst);
        if (!mr || post_recv_buf(s, s->pixel_qp, mr, dst, s->strip_bytes, 0x2000ULL | i) != 0) {
            IOSurfaceUnlock(entry->surface, 0, NULL);
            return -EIO;
        }
        rf->posted++;
    }

    RDMACtrlPacket credit;
    init_ctrl_packet(&credit, RDMA_PKT_STRIP_CREDIT);
    credit.channel = begin->channel;
    credit.slot = begin->slot;
    credit.sequence = begin->sequence;
    credit.credits = initial_credits;
    int rc = send_ctrl_packet(s, &credit);
    if (rc != 0) {
        IOSurfaceUnlock(entry->surface, 0, NULL);
        return rc;
    }

    uint64_t rx_start_ns = now_ns();
    rf->rx_start_ns = rx_start_ns;
    rf->deadline_ns = rx_start_ns + (uint64_t)RDMA_FRAME_TIMEOUT_MS * 1000000ULL;
    rf->active = true;
    atomic_store_explicit(&s->video_rx_start_ns, rx_start_ns, memory_order_release);
    return 0;
}

/// 非阻塞推进正在接收中的入站帧：返回 0 = 仍在接收、1 = 本帧已收齐并送出、负数 = 致命错误。
static int rx_frame_step(UTermRDMASessionRef s) {
    if (!s->rx_frame.active) return 0;
    RxFrameState *rf = &s->rx_frame;
    ReceiverSurfaceEntry *entry = rf->entry;
    const RDMACtrlPacket *begin = &rf->begin;

    struct ibv_wc wcs[8];
    int n = ibv_poll_cq(s->pixel_rx_cq, 8, wcs);
    if (n < 0) {
        rx_frame_abort(s);
        return -EIO;
    }
    if (n == 0) {
        if (now_ns() >= rf->deadline_ns) {
            rx_frame_abort(s);
            return -ETIMEDOUT;
        }
        return 0;
    }

    uint32_t batch_reposted = 0;
    for (int wi = 0; wi < n; wi++) {
        if (wcs[wi].status != IBV_WC_SUCCESS || wcs[wi].byte_len != s->strip_bytes) {
            rx_frame_abort(s);
            return -EIO;
        }
        if (rf->uses_bounce) {
            // UC 按序到达：这是第 received 条带，它那一格在重新挂出去之前拷走。
            memcpy((uint8_t *)entry->base + rf->offsets[rf->received],
                   s->rx_lz4_buf + (size_t)(rf->received % RDMA_LZ4_MAX_PACKED_STRIPS) * (size_t)s->strip_bytes,
                   s->strip_bytes);
        }
        rf->received++;
        if (rf->posted < rf->num_strips) {
            void *dst = NULL;
            struct ibv_mr *mr = rx_strip_target(s, rf, rf->posted, &dst);
            if (!mr || post_recv_buf(s, s->pixel_qp, mr, dst, s->strip_bytes, 0x2000ULL | rf->posted) != 0) {
                rx_frame_abort(s);
                return -EIO;
            }
            rf->posted++;
            batch_reposted++;
        }
    }
    if (batch_reposted > 0) {
        RDMACtrlPacket credit;
        init_ctrl_packet(&credit, RDMA_PKT_STRIP_CREDIT);
        credit.channel = begin->channel;
        credit.slot = begin->slot;
        credit.sequence = begin->sequence;
        credit.credits = batch_reposted;
        int rc = send_ctrl_packet(s, &credit);
        if (rc != 0) {
            rx_frame_abort(s);
            return rc;
        }
    }

    if (rf->received < rf->num_strips) return 0;

    if (rf->is_lz4) {
        RDMALZ4PackHeader pack_hdr;
        memcpy(&pack_hdr, s->rx_lz4_buf, sizeof(pack_hdr));
        if (pack_hdr.magic != RDMA_LZ4_PACK_MAGIC || pack_hdr.num_entries == 0 || pack_hdr.num_entries > RDMA_MAX_STRIPS) {
            rx_frame_abort(s);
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
            if (cursor + sizeof(RDMALZ4EntryHeader) > rf->lz4_packed_total) {
                rx_frame_abort(s);
                return -EPROTO;
            }
            RDMALZ4EntryHeader eh;
            memcpy(&eh, s->rx_lz4_buf + cursor, sizeof(eh));
            cursor += sizeof(eh);
            size_t payload_len = eh.cmp_len > 0 ? (size_t)eh.cmp_len : (size_t)eh.raw_len;
            if (eh.raw_len == 0 || eh.raw_len > s->strip_bytes ||
                (size_t)eh.dst_offset + (size_t)eh.raw_len > begin->total_bytes ||
                cursor + payload_len > rf->lz4_packed_total) {
                rx_frame_abort(s);
                return -EPROTO;
            }
            jobs[i].src = s->rx_lz4_buf + cursor;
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
            rx_frame_abort(s);
            return -EPROTO;
        }
    } else if (rf->uses_staging) {
        memcpy(entry->base, s->rx_staging_buf, begin->total_bytes);
    }

    IOSurfaceUnlock(entry->surface, 0, NULL);
    rf->active = false;
    rf->entry = NULL;
    atomic_store_explicit(&s->video_rx_start_ns, 0, memory_order_release);

    bool deliver = true;
    uint32_t ack_status = 0;
    if (entry->needs_full) {
        if (rf->is_full || rf->swapped_from_valid) {
            entry->needs_full = false;
        } else {
            deliver = false;
            ack_status |= RDMA_FRAME_ACK_NEEDS_FULL;
        }
    }

    uint32_t rx_micros = (uint32_t)((now_ns() - rf->rx_start_ns) / 1000ULL);
    RDMACtrlPacket ack;
    init_ctrl_packet(&ack, RDMA_PKT_FRAME_ACK);
    ack.channel = begin->channel;
    ack.slot = begin->slot;
    ack.sequence = begin->sequence;
    ack.status = ack_status;
    ack.rx_micros = rx_micros;
    ack.capture_nanos = begin->capture_nanos;
    int rc = send_ctrl_packet(s, &ack);
    if (rc != 0) return rc;
    if (!deliver) return 1;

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
    frame.transferred_bytes = rf->is_lz4 ? rf->lz4_packed_total : (rf->num_strips * s->strip_bytes);
    frame.capture_nanos = begin->capture_nanos;
    frame.rx_micros = rx_micros;
    frame.surface = entry->surface;
    receiver_push_frame(s, &frame);
    return 1;
}

// MARK: - Control thread: idle-aware polling + heartbeat

static void extend_awake(UTermRDMASessionRef s, uint64_t window_ns) {
    pthread_mutex_lock(&s->wake_mutex);
    uint64_t until = now_ns() + window_ns;
    if (until > s->awake_until_ns) s->awake_until_ns = until;
    pthread_mutex_unlock(&s->wake_mutex);
}

/// 控制线程的分级睡眠。只看「数据」活动：0..250 ms 纯自旋，250 ms..2 s 每 500 µs、2..30 s 每 4 ms、之后每 10 ms 醒一次；
/// 被 `uterm_rdma_session_wake`（本机开始发帧 / 对端经 TCP 发来的 rdmaWake）叫醒时立刻回到自旋。
static bool wait_ctrl_idle(UTermRDMASessionRef s, uint64_t now, uint64_t last_activity) {
    uint64_t idle_ns = now > last_activity ? now - last_activity : 0;
    if (idle_ns < RDMA_ACTIVE_SPIN_NS) return false;
    uint64_t sleep_us = idle_ns < RDMA_WARM_WINDOW_NS ? RDMA_WARM_SLEEP_US
        : (idle_ns < RDMA_COOL_WINDOW_NS ? RDMA_COOL_SLEEP_US : RDMA_DEEP_SLEEP_US);

    pthread_mutex_lock(&s->wake_mutex);
    bool woke_by_signal = false;
    if (!s->wake_requested && !atomic_load(&s->closed) && now >= s->awake_until_ns) {
        struct timespec ts;
        deadline_after_us(&ts, sleep_us);
        pthread_cond_timedwait(&s->wake_cond, &s->wake_mutex, &ts);
    }
    if (s->wake_requested) {
        woke_by_signal = true;
        s->wake_requested = false;
    }
    pthread_mutex_unlock(&s->wake_mutex);
    return woke_by_signal;
}

/// 发心跳、查对端心跳。返回负数 = 对端已经 3 个间隔（加余量）没有任何控制包，判定为拔线 / 对端消失。
static int heartbeat_tick(UTermRDMASessionRef s, uint64_t now, uint64_t last_data_activity) {
    uint64_t last_rx = atomic_load(&s->last_peer_rx_ns);
    uint64_t peer_ms = atomic_load(&s->peer_hb_interval_ms);
    if (peer_ms == 0) peer_ms = RDMA_HB_IDLE_MS;
    uint64_t limit = peer_ms * 3ULL * 1000000ULL + RDMA_HB_SLACK_NS;
    if (now > last_rx && now - last_rx > limit) return -ETIMEDOUT;

    bool hot = now > last_data_activity ? (now - last_data_activity) < RDMA_HOT_WINDOW_NS : true;
    uint32_t my_ms = hot ? RDMA_HB_HOT_MS : RDMA_HB_IDLE_MS;
    // 间隔变了立刻发一个，让对端马上用新的间隔判死（由快变慢时不先宣告会被对端误判）。
    if (my_ms != s->advertised_hb_ms || now - s->last_hb_tx_ns >= (uint64_t)my_ms * 1000000ULL) {
        RDMACtrlPacket hb;
        init_ctrl_packet(&hb, RDMA_PKT_HEARTBEAT);
        hb.flags = RDMA_LOCAL_CAPS;
        hb.credits = my_ms;
        int rc = send_ctrl_packet(s, &hb);
        if (rc != 0) return rc;
        s->last_hb_tx_ns = now;
        s->advertised_hb_ms = my_ms;
    }
    return 0;
}

static void note_heartbeat(UTermRDMASessionRef s, const RDMACtrlPacket *pkt) {
    if (pkt->credits >= RDMA_HB_HOT_MS && pkt->credits <= RDMA_HB_IDLE_MS) {
        atomic_store(&s->peer_hb_interval_ms, pkt->credits);
    }
}

static int send_pong(UTermRDMASessionRef s, const RDMACtrlPacket *ping) {
    RDMACtrlPacket pong;
    init_ctrl_packet(&pong, RDMA_PKT_PONG);
    pong.flags = RDMA_LOCAL_CAPS;
    pong.sequence = ping->sequence;
    pong.capture_nanos = ping->capture_nanos;
    return send_ctrl_packet(s, &pong);
}

static void sender_push_input(UTermRDMASessionRef s, const RDMACtrlPacket *pkt) {
    uint32_t len = pkt->total_bytes;
    if (len == 0 || len > UTERM_RDMA_INPUT_MAX_BYTES) return;
    pthread_mutex_lock(&s->input_mutex);
    if (s->input_count == RDMA_INPUT_QUEUE_MAX) {
        // Drop oldest queued input if consumer falls behind (TCP 兜底副本仍会到达)。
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

static void sender_fail(UTermRDMASessionRef s, int err) {
    int expected = 0;
    atomic_compare_exchange_strong(&s->sender_ctrl_error, &expected, err);
    broadcast_locked(&s->input_mutex, &s->input_cond);
}

static void duplex_fail_both(UTermRDMASessionRef s, int err, const char *msg) {
    rx_frame_abort(s);
    sender_fail(s, err);
    receiver_push_error(s, err, msg);
}

static int bulk_handle_ctrl_packet(UTermRDMASessionRef s, const RDMACtrlPacket *pkt);

/// 统一全双工 QP0 + QP1 RX 控制线程：两端均跑同一套非阻塞状态机，同时服务出站帧（credit/ACK）、入站帧（非阻塞收条带）、
/// 双向输入（QP0 INPUT）、探活/RTT（PING/PONG）与心跳。
static void *duplex_ctrl_thread_main(void *arg) {
    UTermRDMASessionRef s = (UTermRDMASessionRef)arg;
    // Receiver side stays awake for the first 1.6 s so the sender's connect PING is answered immediately even when
    // AppleThunderboltRDMA hardware QP bring-up takes 250-500 ms after RTR->RTS.
    uint64_t last_activity = s->is_sender ? now_ns() : (now_ns() + 1600000000ULL);
    uint64_t last_data = 0;

    while (!atomic_load(&s->closed)) {
        bool did_work = false;
        RDMACtrlPacket pkt;
        int rc = poll_ctrl_packet(s, &pkt);
        if (rc < 0) {
            duplex_fail_both(s, rc, rc == -ENODEV ? "RDMA device removed" : "RDMA control CQ poll error");
            break;
        }
        if (rc > 0) {
            did_work = true;
            uint64_t now = now_ns();
            if (pkt.type == RDMA_PKT_STRIP_CREDIT) {
                last_activity = last_data = now;
                if (pkt.sequence != 0 && pkt.sequence == atomic_load(&s->active_frame_seq)) {
                    atomic_fetch_add(&s->active_frame_credits, pkt.credits);
                }
            } else if (pkt.type == RDMA_PKT_FRAME_ACK) {
                last_activity = last_data = now;
                if (pkt.sequence != 0 && pkt.sequence == atomic_load(&s->active_frame_seq)) {
                    atomic_store(&s->active_frame_rx_micros, pkt.rx_micros);
                    atomic_store(&s->active_frame_ack_status, pkt.status);
                    atomic_store(&s->active_frame_ack_seq, pkt.sequence);
                }
            } else if (pkt.type == RDMA_PKT_INPUT) {
                last_activity = last_data = now;
                sender_push_input(s, &pkt);
            } else if (pkt.type == RDMA_PKT_PING) {
                // 没有线格式 v2 位的是旧版本的对端：不回 PONG，让它探活超时、干净地退回 HEVC。
                if ((pkt.flags & RDMA_CAP_WIRE_V2) == 0) {
                    continue;
                }
                atomic_store(&s->peer_supports_lz4, (pkt.flags & RDMA_CAP_LZ4_PACKED) != 0);
                atomic_store(&s->peer_supports_bulk_lanes, (pkt.flags & RDMA_CAP_BULK_LANES) != 0);
                atomic_store(&s->peer_seen, true);
                if (pkt.flags & RDMA_CAP_FULL_DUPLEX) {
                    atomic_store(&s->peer_supports_full_duplex, true);
                }
                // B3: Capture peer VBlank lead & refresh period translated directly into host monotonic clock.
                if (pkt.width >= 3000000U && pkt.width <= 50000000U && pkt.dirty_strip_mask < pkt.width) {
                    atomic_store(&s->peer_vblank_anchor_ns, now + pkt.dirty_strip_mask);
                    atomic_store(&s->peer_vblank_period_ns, pkt.width);
                }
                if (pkt.capture_nanos != 0) {
                    extend_awake(s, RDMA_RTT_SPIN_NS);
                }
                if (send_pong(s, &pkt) != 0) {
                    duplex_fail_both(s, -EIO, "RDMA PONG send failed");
                    break;
                }
            } else if (pkt.type == RDMA_PKT_PONG) {
                if (pkt.flags & RDMA_CAP_FULL_DUPLEX) {
                    atomic_store(&s->peer_supports_full_duplex, true);
                }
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
                last_activity = last_data = now;
                int frc = rx_frame_start(s, &pkt);
                if (frc != 0) {
                    if (!atomic_load(&s->closed)) {
                        duplex_fail_both(s, frc, frc == -EINVAL ? "RDMA frame header rejected"
                                                                : "RDMA frame receive start failed");
                    }
                    break;
                }
            } else if (pkt.type == RDMA_PKT_HEARTBEAT) {
                if (pkt.flags & RDMA_CAP_FULL_DUPLEX) {
                    atomic_store(&s->peer_supports_full_duplex, true);
                }
                note_heartbeat(s, &pkt);
            } else if (pkt.type == RDMA_PKT_BULK_CREDIT || pkt.type == RDMA_PKT_BULK_ABORT ||
                       pkt.type == RDMA_PKT_BULK_END) {
                if (bulk_handle_ctrl_packet(s, &pkt) != 0) {
                    duplex_fail_both(s, -EIO, "RDMA bulk control reply failed");
                    break;
                }
            }
        }

        if (s->rx_frame.active) {
            int step = rx_frame_step(s);
            if (step < 0) {
                if (!atomic_load(&s->closed)) {
                    duplex_fail_both(s, step, step == -EINVAL ? "RDMA frame header rejected"
                                                              : "RDMA frame receive failed");
                }
                break;
            }
            if (step > 0) {
                did_work = true;
                last_activity = last_data = now_ns();
                atomic_store(&s->last_peer_rx_ns, last_data);
            }
        }

        if (did_work) continue;

        uint64_t now = now_ns();
        const bool bulk_tx = atomic_load(&s->bulk_tx_active);
        // 传大文件时心跳也用推流的节奏：拔线后半秒多就知道，不用等 3 秒多。
        if (bulk_tx || atomic_load(&s->bulk_rx_active)) last_data = now;
        rc = heartbeat_tick(s, now, last_data);
        if (rc != 0) {
            duplex_fail_both(s, rc, rc == -ETIMEDOUT ? "RDMA peer heartbeat lost" : "RDMA heartbeat send failed");
            break;
        }

        // Stay in pure spin whenever either an outbound TX frame or an inbound RX frame is actively in flight.
        if (s->rx_frame.active || atomic_load(&s->active_frame_seq) != 0) {
            last_activity = last_data = now_ns();
            continue;
        }

        // 正在发大文件：授信从这个线程过，不能睡。不算进 last_activity，传完就回到原来的睡眠分级。
        if (bulk_tx) continue;

        if (wait_ctrl_idle(s, now_ns(), last_activity) && !atomic_load(&s->bulk_tx_active)) {
            last_activity = now_ns();
        }
    }
    rx_frame_abort(s);
    return NULL;
}

// MARK: - Public API

bool uterm_rdma_is_runtime_available(void) {
    if (uterm_rdma_use_sim()) return true;
    return (&ibv_get_device_list != NULL);
}

bool uterm_rdma_is_simulated(void) {
    return uterm_rdma_use_sim();
}

int uterm_rdma_query_ports(UTermRDMAPortSummary *out_ports, int max_ports) {
    if (!uterm_rdma_is_runtime_available()) return -1;
    if (!out_ports || max_ports <= 0) return 0;

    int num_devices = 0;
    struct ibv_device **dev_list = v_get_device_list(&num_devices);
    if (!dev_list || num_devices <= 0) {
        if (dev_list) v_free_device_list(dev_list);
        return 0;
    }

    int count = 0;
    for (int i = 0; i < num_devices && count < max_ports; i++) {
        const char *name = v_get_device_name(dev_list[i]);
        if (!name) continue;
        struct ibv_context *ctx = v_open_device(dev_list[i]);
        if (!ctx) continue;

        struct ibv_port_attr pattr;
        struct ibv_device_attr dattr;
        union ibv_gid gid;
        memset(&pattr, 0, sizeof(pattr));
        memset(&dattr, 0, sizeof(dattr));
        memset(&gid, 0, sizeof(gid));

        if (v_query_port(ctx, 1, &pattr) == 0) {
            UTermRDMAPortSummary *dst = &out_ports[count++];
            memset(dst, 0, sizeof(*dst));
            snprintf(dst->device_name, sizeof(dst->device_name), "%s", name);
            dst->is_active = (pattr.state == IBV_PORT_ACTIVE);
            int32_t gbps = port_link_gbps(&pattr);
            if (gbps <= 0 && dst->is_active) gbps = 40;
            dst->link_gbps = gbps;
            if (v_query_device(ctx, &dattr) == 0) {
                dst->max_qp = (uint32_t)(dattr.max_qp > 0 ? dattr.max_qp : 0);
                dst->max_mr_bytes = dattr.max_mr_size;
            }
            if (v_query_gid(ctx, 1, 0, &gid) == 0) {
                gid_to_hex(&gid, dst->gid_hex);
            }
        }
        v_close_device(ctx);
    }
    v_free_device_list(dev_list);
    return count;
}

uint64_t uterm_rdma_session_isoch_preempt_count(UTermRDMASessionRef s) {
    if (!s) return 0;
    return atomic_load_explicit(&s->isoch_preempt_yields, memory_order_relaxed);
}

int32_t uterm_rdma_cached_active_port(char *out_dev, size_t dev_len) {
    if (out_dev && dev_len > 0) out_dev[0] = '\0';
    if (!uterm_rdma_is_runtime_available()) return 0;

    static pthread_mutex_t cache_lock = PTHREAD_MUTEX_INITIALIZER;
    static uint64_t cached_at_ns = 0;
    static int32_t cached_gbps = 0;
    static char cached_dev[64] = {0};
    static bool cached_sim = false;

    bool sim_now = uterm_rdma_use_sim();
    uint64_t now = now_ns();
    pthread_mutex_lock(&cache_lock);
    if (cached_at_ns != 0 && cached_sim == sim_now && (now - cached_at_ns) < 5000000000ULL) {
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
    struct ibv_device **dev_list = v_get_device_list(&num_devices);
    if (dev_list && num_devices > 0) {
        for (int i = 0; i < num_devices; i++) {
            const char *name = v_get_device_name(dev_list[i]);
            if (!name) continue;
            struct ibv_context *ctx = v_open_device(dev_list[i]);
            if (!ctx) continue;
            struct ibv_port_attr pattr;
            memset(&pattr, 0, sizeof(pattr));
            if (v_query_port(ctx, 1, &pattr) == 0 && pattr.state == IBV_PORT_ACTIVE) {
                int32_t gbps = port_link_gbps(&pattr);
                if (gbps <= 0) gbps = 40;
                if (gbps > best_gbps) {
                    best_gbps = gbps;
                    snprintf(best_dev, sizeof(best_dev), "%s", name);
                }
            }
            v_close_device(ctx);
        }
    }
    if (dev_list) v_free_device_list(dev_list);

    cached_at_ns = now_ns();
    cached_sim = sim_now;
    cached_gbps = best_gbps;
    snprintf(cached_dev, sizeof(cached_dev), "%s", best_dev);
    if (best_gbps > 0 && out_dev && dev_len > 0) {
        snprintf(out_dev, dev_len, "%s", best_dev);
    }
    pthread_mutex_unlock(&cache_lock);
    return best_gbps;
}

static void destroy_session_resources(UTermRDMASessionRef s);

UTermRDMASessionRef uterm_rdma_session_prepare(const char *preferred_device,
                                               bool is_sender,
                                               uint32_t strip_bytes,
                                               UTermRDMALocalEndpoint *out_local,
                                               int *out_errno,
                                               char *err_buf,
                                               size_t err_len) {
    if (out_errno) *out_errno = 0;
    if (!uterm_rdma_is_runtime_available()) {
        if (out_errno) *out_errno = ENOTSUP;
        set_err(err_buf, err_len, "librdma unavailable on this macOS version");
        return NULL;
    }
    if (!out_local) {
        if (out_errno) *out_errno = EINVAL;
        set_err(err_buf, err_len, "null out_local");
        return NULL;
    }
    pthread_once(&g_doorbell_once, install_doorbell_guard);
    memset(out_local, 0, sizeof(*out_local));
    if (strip_bytes == 0 || strip_bytes > 4 * 1024 * 1024) {
        strip_bytes = RDMA_DEFAULT_STRIP_BYTES;
    }

    int num_devices = 0;
    struct ibv_device **dev_list = v_get_device_list(&num_devices);
    if (!dev_list || num_devices <= 0) {
        if (dev_list) v_free_device_list(dev_list);
        if (out_errno) *out_errno = ENODEV;
        set_err(err_buf, err_len, "no RDMA devices found");
        return NULL;
    }

    struct ibv_context *chosen_ctx = NULL;
    struct ibv_port_attr chosen_pattr;
    struct ibv_device_attr chosen_dattr;
    char chosen_name[64] = {0};
    bool has_preferred = preferred_device && preferred_device[0] != '\0';

    // 指定了端口就只用那个端口：选口由上层按对端决定，悄悄换到别的口只会让探活超时。
    for (int i = 0; i < num_devices && !chosen_ctx; i++) {
        const char *name = v_get_device_name(dev_list[i]);
        if (!name) continue;
        if (has_preferred && strcmp(name, preferred_device) != 0) continue;
        struct ibv_context *ctx = v_open_device(dev_list[i]);
        if (!ctx) continue;
        struct ibv_port_attr pattr;
        struct ibv_device_attr dattr;
        memset(&pattr, 0, sizeof(pattr));
        memset(&dattr, 0, sizeof(dattr));
        if (v_query_port(ctx, 1, &pattr) == 0 && pattr.state == IBV_PORT_ACTIVE &&
            v_query_device(ctx, &dattr) == 0) {
            chosen_ctx = ctx;
            chosen_pattr = pattr;
            chosen_dattr = dattr;
            snprintf(chosen_name, sizeof(chosen_name), "%s", name);
            break;
        }
        v_close_device(ctx);
    }
    v_free_device_list(dev_list);

    if (!chosen_ctx) {
        if (out_errno) *out_errno = ENODEV;
        set_err(err_buf, err_len, "no active Thunderbolt RDMA port found");
        return NULL;
    }

    UTermRDMASessionRef s = (UTermRDMASessionRef)calloc(1, sizeof(struct UTermRDMASession));
    if (!s) {
        v_close_device(chosen_ctx);
        if (out_errno) *out_errno = ENOMEM;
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
    atomic_init(&s->peer_hb_interval_ms, RDMA_HB_IDLE_MS);

    pthread_mutex_init(&s->life_mutex, NULL);
    pthread_cond_init(&s->life_cond, NULL);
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
    pthread_mutex_init(&s->bulk_mutex, NULL);
    pthread_cond_init(&s->bulk_cond, NULL);
    s->bulk_rx_fd = -1;

    s->pd = v_alloc_pd(s->ctx);
    s->ctrl_tx_cq = s->pd ? v_create_cq(s->ctx, 64, NULL, NULL, 0) : NULL;
    s->ctrl_rx_cq = s->pd ? v_create_cq(s->ctx, 256, NULL, NULL, 0) : NULL;
    s->pixel_tx_cq = s->pd ? v_create_cq(s->ctx, 256, NULL, NULL, 0) : NULL;
    s->pixel_rx_cq = s->pd ? v_create_cq(s->ctx, 256, NULL, NULL, 0) : NULL;
    if (!s->pd || !s->ctrl_tx_cq || !s->ctrl_rx_cq || !s->pixel_tx_cq || !s->pixel_rx_cq) {
        if (out_errno) *out_errno = errno ? errno : ENOMEM;
        set_err(err_buf, err_len, "failed to allocate PD/CQs (errno=%d)", errno);
        destroy_session_resources(s);
        return NULL;
    }

    struct ibv_qp_init_attr qia;
    memset(&qia, 0, sizeof(qia));
    qia.send_cq = s->ctrl_tx_cq;
    qia.recv_cq = s->ctrl_rx_cq;
    qia.cap.max_send_wr = 64;
    qia.cap.max_recv_wr = 128;
    qia.cap.max_send_sge = 1;
    qia.cap.max_recv_sge = 1;
    qia.qp_type = IBV_QPT_UC;
    errno = 0;
    s->ctrl_qp = v_create_qp(s->pd, &qia);

    memset(&qia, 0, sizeof(qia));
    qia.send_cq = s->pixel_tx_cq;
    qia.recv_cq = s->pixel_rx_cq;
    qia.cap.max_send_wr = 128;
    qia.cap.max_recv_wr = 128;
    qia.cap.max_send_sge = 1;
    qia.cap.max_recv_sge = 1;
    qia.qp_type = IBV_QPT_UC;
    if (s->ctrl_qp) s->pixel_qp = v_create_qp(s->pd, &qia);
    if (!s->ctrl_qp || !s->pixel_qp) {
        int e = errno ? errno : ENOMEM;
        if (out_errno) *out_errno = e;
        set_err(err_buf, err_len, "failed to create UC QPs (errno=%d)", e);
        destroy_session_resources(s);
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
        posix_memalign((void **)&s->staging_buf, page_size, staging_bytes) != 0 ||
        posix_memalign((void **)&s->rx_staging_buf, page_size, staging_bytes) != 0) {
        if (out_errno) *out_errno = ENOMEM;
        set_err(err_buf, err_len, "failed to allocate RDMA buffers");
        destroy_session_resources(s);
        return NULL;
    }
    memset(s->ctrl_rx_buf, 0, ctrl_rx_bytes);
    memset(s->ctrl_tx_buf, 0, ctrl_tx_bytes);
    memset(s->staging_buf, 0, staging_bytes);
    memset(s->rx_staging_buf, 0, staging_bytes);

    s->ctrl_rx_mr = v_reg_mr(s->pd, s->ctrl_rx_buf, ctrl_rx_bytes, IBV_ACCESS_LOCAL_WRITE);
    s->ctrl_tx_mr = v_reg_mr(s->pd, s->ctrl_tx_buf, ctrl_tx_bytes, IBV_ACCESS_LOCAL_WRITE);
    s->staging_mr = v_reg_mr(s->pd, s->staging_buf, staging_bytes, IBV_ACCESS_LOCAL_WRITE);
    s->rx_staging_mr = v_reg_mr(s->pd, s->rx_staging_buf, staging_bytes, IBV_ACCESS_LOCAL_WRITE);
    if (!s->ctrl_rx_mr || !s->ctrl_tx_mr || !s->staging_mr || !s->rx_staging_mr) {
        if (out_errno) *out_errno = errno ? errno : ENOMEM;
        set_err(err_buf, err_len, "failed to register control/staging MRs (errno=%d)", errno);
        destroy_session_resources(s);
        return NULL;
    }

    // Best-effort separate 15 MiB TX/RX MRs for B2 parallel lossless LZ4 packed frames (full-duplex safe).
    if (posix_memalign((void **)&s->lz4_buf, page_size, RDMA_LZ4_MAX_PACKED_BYTES) == 0) {
        memset(s->lz4_buf, 0, RDMA_LZ4_MAX_PACKED_BYTES);
        s->lz4_mr = v_reg_mr(s->pd, s->lz4_buf, RDMA_LZ4_MAX_PACKED_BYTES, IBV_ACCESS_LOCAL_WRITE);
        if (!s->lz4_mr) {
            free(s->lz4_buf);
            s->lz4_buf = NULL;
        }
    } else {
        s->lz4_buf = NULL;
    }
    if (posix_memalign((void **)&s->rx_lz4_buf, page_size, RDMA_LZ4_MAX_PACKED_BYTES) == 0) {
        memset(s->rx_lz4_buf, 0, RDMA_LZ4_MAX_PACKED_BYTES);
        s->rx_lz4_mr = v_reg_mr(s->pd, s->rx_lz4_buf, RDMA_LZ4_MAX_PACKED_BYTES, IBV_ACCESS_LOCAL_WRITE);
        if (!s->rx_lz4_mr) {
            free(s->rx_lz4_buf);
            s->rx_lz4_buf = NULL;
        }
    } else {
        s->rx_lz4_buf = NULL;
    }

    if (transition_qp_to_init(s->ctrl_qp, s->port_num) != 0 ||
        transition_qp_to_init(s->pixel_qp, s->port_num) != 0) {
        if (out_errno) *out_errno = errno ? errno : EIO;
        set_err(err_buf, err_len, "failed to move QPs to INIT (errno=%d)", errno);
        destroy_session_resources(s);
        return NULL;
    }

    // Pre-post all QP0 RX buffers BEFORE moving to RTR!
    for (uint32_t i = 0; i < RDMA_CTRL_RX_COUNT; i++) {
        uint8_t *slot_buf = s->ctrl_rx_buf + (size_t)i * RDMA_CTRL_BYTES;
        if (post_recv_buf(s, s->ctrl_qp, s->ctrl_rx_mr, slot_buf, RDMA_CTRL_BYTES, i) != 0) {
            if (out_errno) *out_errno = EIO;
            set_err(err_buf, err_len, "failed to pre-post QP0 recv buffers");
            destroy_session_resources(s);
            return NULL;
        }
    }

    union ibv_gid gid;
    memset(&gid, 0, sizeof(gid));
    if (v_query_gid(s->ctx, s->port_num, s->gid_index, &gid) != 0) {
        if (out_errno) *out_errno = errno ? errno : EIO;
        set_err(err_buf, err_len, "ibv_query_gid(0) failed (errno=%d)", errno);
        destroy_session_resources(s);
        return NULL;
    }

    s->local_ctrl_psn = arc4random() & 0x00FFFFFFU;
    s->local_pixel_psn = arc4random() & 0x00FFFFFFU;

    // QP2（大文件）尽力而为：建不成也不影响 QP0 / QP1 的画面与输入。缓冲等第一次传文件时才分配登记。
    s->bulk_tx_cq = v_create_cq(s->ctx, 128, NULL, NULL, 0);
    s->bulk_rx_cq = v_create_cq(s->ctx, 128, NULL, NULL, 0);
    if (s->bulk_tx_cq && s->bulk_rx_cq) {
        memset(&qia, 0, sizeof(qia));
        qia.send_cq = s->bulk_tx_cq;
        qia.recv_cq = s->bulk_rx_cq;
        qia.cap.max_send_wr = 128;
        qia.cap.max_recv_wr = 128;
        qia.cap.max_send_sge = 1;
        qia.cap.max_recv_sge = 1;
        qia.qp_type = IBV_QPT_UC;
        s->bulk_qp = v_create_qp(s->pd, &qia);
    }
    if (s->bulk_qp && transition_qp_to_init(s->bulk_qp, s->port_num) != 0) {
        v_destroy_qp(s->bulk_qp);
        s->bulk_qp = NULL;
    }
    if (s->bulk_qp) {
        s->local_bulk_psn = arc4random() & 0x00FFFFFFU;
        out_local->bulk_qpn = s->bulk_qp->qp_num;
        out_local->bulk_psn = s->local_bulk_psn;
        out_local->bulk_chunk_bytes = RDMA_BULK_CHUNK_BYTES;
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

static bool peer_endpoint_is_valid(const UTermRDMAPeerEndpoint *peer) {
    if (peer->control_qpn == 0 || peer->control_qpn > 0xFFFFFFU || peer->pixel_qpn == 0 || peer->pixel_qpn > 0xFFFFFFU) return false;
    if (peer->control_psn > 0xFFFFFFU || peer->pixel_psn > 0xFFFFFFU) return false;
    if (peer->bulk_qpn > 0xFFFFFFU || peer->bulk_psn > 0xFFFFFFU) return false;
    if (!valid_mtu(peer->mtu)) return false;
    return true;
}

static int session_connect_impl(UTermRDMASessionRef s, const UTermRDMAPeerEndpoint *peer, uint32_t probe_timeout_ms,
                                char *err_buf, size_t err_len) {
    if (s->connected) {
        set_err(err_buf, err_len, "RDMA session already connected");
        return -EISCONN;
    }
    union ibv_gid peer_gid;
    if (!peer_endpoint_is_valid(peer) || hex_to_gid(peer->gid_hex, &peer_gid) != 0) {
        set_err(err_buf, err_len, "invalid peer endpoint");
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
            pthread_mutex_lock(&s->bulk_mutex);
            s->bulk_connected = true;
            pthread_mutex_unlock(&s->bulk_mutex);
        }
    }
    s->connected = true;

    if (!s->is_sender) {
        atomic_store(&s->last_peer_rx_ns, now_ns() + RDMA_CONNECT_GRACE_NS);
        int prc = pthread_create(&s->ctrl_thread, NULL, duplex_ctrl_thread_main, s);
        if (prc != 0) {
            set_err(err_buf, err_len, "failed to start RDMA receiver thread");
            return -prc;
        }
        s->ctrl_thread_started = true;
        return 0;
    }

    // Sender executes a fast QP0 PING/PONG probe to confirm physical Thunderbolt RDMA peer reachability.
    uint32_t timeout_ms = probe_timeout_ms > 0 ? probe_timeout_ms : 1500;
    uint64_t end_ns = now_ns() + (uint64_t)timeout_ms * 1000000ULL;
    uint32_t seq = 1;
    while (now_ns() < end_ns && !atomic_load(&s->closed)) {
        RDMACtrlPacket ping;
        init_ctrl_packet(&ping, RDMA_PKT_PING);
        ping.flags = RDMA_LOCAL_CAPS;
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
                if ((reply.flags & RDMA_CAP_WIRE_V2) == 0) {
                    set_err(err_buf, err_len, "RDMA peer speaks an older wire version");
                    return -EPROTONOSUPPORT;
                }
                atomic_store(&s->peer_supports_lz4, (reply.flags & RDMA_CAP_LZ4_PACKED) != 0);
                atomic_store(&s->peer_supports_bulk_lanes, (reply.flags & RDMA_CAP_BULK_LANES) != 0);
                atomic_store(&s->peer_seen, true);
                atomic_store(&s->peer_supports_full_duplex, (reply.flags & RDMA_CAP_FULL_DUPLEX) != 0);
                atomic_store(&s->last_peer_rx_ns, now_ns());
                int trc = pthread_create(&s->ctrl_thread, NULL, duplex_ctrl_thread_main, s);
                if (trc != 0) {
                    set_err(err_buf, err_len, "failed to start RDMA host ctrl RX thread");
                    return -trc;
                }
                s->ctrl_thread_started = true;
                return 0;
            }
        }
    }
    if (atomic_load(&s->closed)) {
        set_err(err_buf, err_len, "RDMA session closed");
        return -ECANCELED;
    }
    set_err(err_buf, err_len, "RDMA peer probe timed out (peers not linked on Thunderbolt RDMA)");
    return -ETIMEDOUT;
}

bool uterm_rdma_session_supports_full_duplex(UTermRDMASessionRef s) {
    if (!s || !session_enter(s)) return false;
    bool ok = atomic_load(&s->connected) && atomic_load(&s->peer_supports_full_duplex);
    session_leave(s);
    return ok;
}

UTermRDMASessionState uterm_rdma_session_state(UTermRDMASessionRef s) {
    if (!s || !session_enter(s)) return UTERM_RDMA_SESSION_DEAD;
    UTermRDMASessionState state = UTERM_RDMA_SESSION_NEGOTIATING;
    if (atomic_load(&s->sender_ctrl_error) != 0 || atomic_load(&s->device_gone)) {
        state = UTERM_RDMA_SESSION_DEAD;
    } else if (atomic_load(&s->connected) && atomic_load(&s->peer_seen)) {
        state = UTERM_RDMA_SESSION_CONNECTED;
    }
    session_leave(s);
    return state;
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
    if (!session_enter(s)) {
        set_err(err_buf, err_len, "RDMA session closed");
        return -ECANCELED;
    }
    int rc = session_connect_impl(s, peer, probe_timeout_ms, err_buf, err_len);
    session_leave(s);
    return rc;
}

static int send_surface_impl(UTermRDMASessionRef s, IOSurfaceRef surface, const UTermRDMAFrameSendParams *params,
                             UTermRDMAFrameSendResult *out_result, char *err_buf, size_t err_len) {
    pthread_mutex_lock(&s->send_mutex);
    if (atomic_load(&s->closed)) {
        pthread_mutex_unlock(&s->send_mutex);
        set_err(err_buf, err_len, "RDMA session closed");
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
    // 登记名额用光：条带先拷进已经登记好的缓冲再发。慢一次内存拷贝，但会话不用拆（MR 只能在 QP 销毁后注销，腾不出名额）。
    bool uses_bounce = false;
    bool uses_lz4 = false;
    uint32_t wire_strips = num_strips;
    uint32_t lz4_packed_total = 0;

    // B2: Compress strips in parallel via Apple Silicon LZ4_RAW when wire savings beat CPU cost.
    uint32_t lz4_min_strips = (s->link_gbps >= 60) ? 8U : (uint32_t)RDMA_LZ4_MIN_STRIPS;
    if (atomic_load(&s->peer_supports_lz4) && !uses_staging && num_strips >= lz4_min_strips && s->lz4_buf && s->lz4_mr &&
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
        errno = 0;
        surface_smr = sender_get_or_register_smr(s, surface, base, alloc_size);
        if (!surface_smr) {
            int reason = errno;
            uses_bounce = s->lz4_mr != NULL && s->strip_bytes <= RDMA_DEFAULT_STRIP_BYTES;
            if (!uses_bounce) {
                IOSurfaceUnlock(surface, kIOSurfaceLockReadOnly, NULL);
                pthread_mutex_unlock(&s->send_mutex);
                set_err(err_buf, err_len, "RDMA surface registration failed and no bounce buffer (errno=%d)", reason);
                return reason == ENOBUFS ? -ENOBUFS : -ENOMEM;
            }
        }
    }

    RDMACtrlPacket begin;
    init_ctrl_packet(&begin, RDMA_PKT_FRAME_BEGIN);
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
    atomic_store(&s->active_frame_ack_status, 0);
    atomic_store(&s->active_frame_rx_micros, 0);
    atomic_store_explicit(&s->video_tx_start_ns, now_ns(), memory_order_release);
    atomic_store(&s->active_frame_seq, params->sequence);
    pthread_mutex_lock(&s->wake_mutex);
    s->wake_requested = true;
    pthread_cond_signal(&s->wake_cond);
    pthread_mutex_unlock(&s->wake_mutex);

    int rc = send_ctrl_packet(s, &begin);
    if (rc != 0) {
        atomic_store(&s->active_frame_seq, 0);
        atomic_store_explicit(&s->video_tx_start_ns, 0, memory_order_release);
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
    uint32_t ack_status = 0;

    while (!got_ack && !atomic_load(&s->closed)) {
        while (send_completed < sent) {
            struct ibv_wc wc;
            int pn = ibv_poll_cq(s->pixel_tx_cq, 1, &wc);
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

        while (sent < wire_strips && credits > 0 && (sent - send_completed) < RDMA_PIPE_SLOTS) {
            void *src;
            struct ibv_mr *mr;
            if (uses_lz4) {
                src = s->lz4_buf + (size_t)sent * (size_t)s->strip_bytes;
                mr = s->lz4_mr;
            } else if (uses_staging) {
                src = s->staging_buf;
                mr = s->staging_mr;
            } else if (uses_bounce) {
                // 在途最多 3 条，轮 15 格：轮到的这一格早就发完了。
                src = s->lz4_buf + (size_t)(sent % RDMA_LZ4_MAX_PACKED_STRIPS) * (size_t)s->strip_bytes;
                memcpy(src, (uint8_t *)base + offsets[sent], s->strip_bytes);
                mr = s->lz4_mr;
            } else {
                src = (uint8_t *)base + offsets[sent];
                mr = segmented_mr_for_range(surface_smr, offsets[sent], s->strip_bytes);
            }
            if (!mr || post_send_buf(s, s->pixel_qp, mr, src, s->strip_bytes, 0x3000ULL | sent) != 0) {
                rc = -EIO;
                set_err(err_buf, err_len, "pixel strip post_send failed");
                goto done;
            }
            sent++;
            credits--;
        }

        if (atomic_load(&s->active_frame_ack_seq) == params->sequence) {
            rx_micros = atomic_load(&s->active_frame_rx_micros);
            ack_status = atomic_load(&s->active_frame_ack_status);
            got_ack = true;
            break;
        }

        int ctrl_err = atomic_load(&s->sender_ctrl_error);
        if (ctrl_err != 0) {
            rc = ctrl_err;
            set_err(err_buf, err_len, "control RX error (%d)", ctrl_err);
            goto done;
        }

        if (now_ns() >= deadline) {
            rc = -ETIMEDOUT;
            set_err(err_buf, err_len, "RDMA frame send timed out waiting for credit/ACK");
            goto done;
        }
    }

    if (!got_ack) {
        rc = -ECANCELED;
        set_err(err_buf, err_len, "RDMA session closed before the frame was acknowledged");
        goto done;
    }

    // Drain any remaining local TX completions before unlocking IOSurface.
    while (send_completed < sent && !atomic_load(&s->closed)) {
        struct ibv_wc wc;
        int pn = ibv_poll_cq(s->pixel_tx_cq, 1, &wc);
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
        if (ack_status & RDMA_FRAME_ACK_NEEDS_FULL) out_result->flags |= UTERM_RDMA_SEND_NEEDS_FULL_FRAME;
    }

done:
    atomic_store(&s->active_frame_seq, 0);
    atomic_store_explicit(&s->video_tx_start_ns, 0, memory_order_release);
    IOSurfaceUnlock(surface, kIOSurfaceLockReadOnly, NULL);
    pthread_mutex_unlock(&s->send_mutex);
    return rc;
}

int uterm_rdma_session_send_surface(UTermRDMASessionRef s,
                                    IOSurfaceRef surface,
                                    const UTermRDMAFrameSendParams *params,
                                    UTermRDMAFrameSendResult *out_result,
                                    char *err_buf,
                                    size_t err_len) {
    if (out_result) memset(out_result, 0, sizeof(*out_result));
    if (!s || !surface || !params || !out_result) {
        set_err(err_buf, err_len, "invalid RDMA send arguments");
        return -EINVAL;
    }
    if (!session_enter(s)) {
        set_err(err_buf, err_len, "RDMA session closed");
        return -ECANCELED;
    }
    int rc;
    if (!s->connected || (!s->is_sender && !atomic_load(&s->peer_supports_full_duplex))) {
        set_err(err_buf, err_len, "RDMA sender session not ready");
        rc = -EINVAL;
    } else {
        rc = send_surface_impl(s, surface, params, out_result, err_buf, err_len);
    }
    session_leave(s);
    return rc;
}

int uterm_rdma_session_receive_frame(UTermRDMASessionRef s,
                                     uint32_t timeout_ms,
                                     UTermRDMAFrameReceiveResult *out_frame,
                                     char *err_buf,
                                     size_t err_len) {
    if (out_frame) memset(out_frame, 0, sizeof(*out_frame));
    if (!s || !out_frame) {
        set_err(err_buf, err_len, "invalid RDMA receiver session");
        return -EINVAL;
    }
    if (!session_enter(s)) {
        set_err(err_buf, err_len, "RDMA session closed");
        return -ECANCELED;
    }
    if (s->is_sender && !atomic_load(&s->peer_supports_full_duplex)) {
        set_err(err_buf, err_len, "RDMA peer does not support full-duplex receive");
        session_leave(s);
        return -EINVAL;
    }

    int result = 0;
    pthread_mutex_lock(&s->queue_mutex);
    const uint32_t epoch = s->rx_wait_epoch;
    if (s->queue_count == 0 && s->rx_error == 0 && !atomic_load(&s->closed) && timeout_ms > 0) {
        struct timespec ts;
        deadline_after_ms(&ts, timeout_ms);
        pthread_cond_timedwait(&s->queue_cond, &s->queue_mutex, &ts);
    }
    if (atomic_load(&s->closed)) {
        set_err(err_buf, err_len, "RDMA session closed");
        result = -ECANCELED;
    } else if (epoch != s->rx_wait_epoch) {
        // 等的这段时间里换了收的人：后面的帧是新来的那位的，当作超时返回。
    } else if (s->queue_count > 0) {
        *out_frame = s->ready_queue[s->queue_head];
        s->queue_head = (s->queue_head + 1) % RDMA_READY_QUEUE_MAX;
        s->queue_count--;
        result = 1;
    } else if (s->rx_error != 0) {
        set_err(err_buf, err_len, "%s", s->rx_error_msg);
        result = s->rx_error;
    }
    pthread_mutex_unlock(&s->queue_mutex);
    session_leave(s);
    return result;
}

void uterm_rdma_session_reset_frame_reader(UTermRDMASessionRef s) {
    if (!s || !session_enter(s)) return;
    pthread_mutex_lock(&s->queue_mutex);
    s->rx_wait_epoch++;
    while (s->queue_count > 0) {
        if (s->ready_queue[s->queue_head].surface) CFRelease(s->ready_queue[s->queue_head].surface);
        s->queue_head = (s->queue_head + 1) % RDMA_READY_QUEUE_MAX;
        s->queue_count--;
    }
    pthread_cond_broadcast(&s->queue_cond);
    pthread_mutex_unlock(&s->queue_mutex);
    session_leave(s);
}

void uterm_rdma_session_reset_input_reader(UTermRDMASessionRef s) {
    if (!s || !session_enter(s)) return;
    pthread_mutex_lock(&s->input_mutex);
    s->input_wait_epoch++;
    s->input_head = s->input_tail = s->input_count = 0;
    pthread_cond_broadcast(&s->input_cond);
    pthread_mutex_unlock(&s->input_mutex);
    session_leave(s);
}

void uterm_rdma_session_wake(UTermRDMASessionRef s) {
    if (!s || !session_enter(s)) return;
    pthread_mutex_lock(&s->wake_mutex);
    s->wake_requested = true;
    s->awake_until_ns = now_ns() + RDMA_ACTIVE_SPIN_NS;
    pthread_cond_signal(&s->wake_cond);
    pthread_mutex_unlock(&s->wake_mutex);
    session_leave(s);
}

int uterm_rdma_session_send_input(UTermRDMASessionRef s,
                                  uint32_t channel,
                                  uint32_t sequence,
                                  const uint8_t *payload,
                                  size_t length,
                                  char *err_buf,
                                  size_t err_len) {
    if (!s || !payload || length == 0 || length > UTERM_RDMA_INPUT_MAX_BYTES) {
        set_err(err_buf, err_len, "invalid RDMA input send arguments");
        return -EINVAL;
    }
    if (!session_enter(s)) return -ECANCELED;
    int rc;
    if (!s->connected) {
        rc = -ENOTCONN;
    } else if (s->is_sender && !atomic_load(&s->peer_supports_full_duplex)) {
        set_err(err_buf, err_len, "RDMA peer does not support full-duplex input send");
        rc = -EINVAL;
    } else {
        RDMACtrlPacket pkt;
        init_ctrl_packet(&pkt, RDMA_PKT_INPUT);
        pkt.channel = channel;
        pkt.sequence = sequence;
        pkt.total_bytes = (uint32_t)length;
        memcpy(pkt.payload, payload, length);
        rc = send_ctrl_packet(s, &pkt);
        if (rc != 0) set_err(err_buf, err_len, "RDMA QP0 input send failed (%d)", rc);
    }
    session_leave(s);
    return rc;
}

int uterm_rdma_session_receive_input(UTermRDMASessionRef s,
                                     uint32_t timeout_ms,
                                     UTermRDMAInputEvent *out_event,
                                     char *err_buf,
                                     size_t err_len) {
    if (out_event) memset(out_event, 0, sizeof(*out_event));
    if (!s || !out_event) {
        set_err(err_buf, err_len, "invalid RDMA host input session");
        return -EINVAL;
    }
    if (!session_enter(s)) {
        set_err(err_buf, err_len, "RDMA session closed");
        return -ECANCELED;
    }
    if (!s->is_sender && !atomic_load(&s->peer_supports_full_duplex)) {
        set_err(err_buf, err_len, "RDMA peer does not support full-duplex input receive");
        session_leave(s);
        return -EINVAL;
    }

    int result = 0;
    pthread_mutex_lock(&s->input_mutex);
    const uint32_t epoch = s->input_wait_epoch;
    if (s->input_count == 0 && atomic_load(&s->sender_ctrl_error) == 0 && !atomic_load(&s->closed) && timeout_ms > 0) {
        struct timespec ts;
        deadline_after_ms(&ts, timeout_ms);
        pthread_cond_timedwait(&s->input_cond, &s->input_mutex, &ts);
    }
    int ctrl_err = atomic_load(&s->sender_ctrl_error);
    if (atomic_load(&s->closed)) {
        set_err(err_buf, err_len, "RDMA session closed");
        result = -ECANCELED;
    } else if (epoch != s->input_wait_epoch) {
        // 同收帧。
    } else if (s->input_count > 0) {
        *out_event = s->input_queue[s->input_head];
        s->input_head = (s->input_head + 1) % RDMA_INPUT_QUEUE_MAX;
        s->input_count--;
        result = 1;
    } else if (ctrl_err != 0) {
        set_err(err_buf, err_len, ctrl_err == -ETIMEDOUT ? "RDMA peer heartbeat lost" : "RDMA host ctrl RX error (%d)",
                ctrl_err);
        result = ctrl_err;
    }
    pthread_mutex_unlock(&s->input_mutex);
    session_leave(s);
    return result;
}

static int rtt_ping_once(UTermRDMASessionRef s, uint32_t wait_ms, uint32_t *out_micros) {
    pthread_mutex_lock(&s->rtt_mutex);
    uint32_t seq = ++s->rtt_seq_counter;
    if (seq == 0) seq = ++s->rtt_seq_counter;
    s->rtt_pending_seq = seq;
    pthread_mutex_unlock(&s->rtt_mutex);

    uint64_t ping_now = now_ns();
    RDMACtrlPacket ping;
    init_ctrl_packet(&ping, RDMA_PKT_PING);
    ping.flags = RDMA_LOCAL_CAPS;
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
    if (rc != 0) return rc;

    pthread_mutex_lock(&s->rtt_mutex);
    if (s->rtt_completed_seq != seq && !atomic_load(&s->closed)) {
        struct timespec ts;
        deadline_after_ms(&ts, wait_ms);
        pthread_cond_timedwait(&s->rtt_cond, &s->rtt_mutex, &ts);
    }
    if (s->rtt_completed_seq == seq) {
        *out_micros = s->rtt_last_micros;
        pthread_mutex_unlock(&s->rtt_mutex);
        return 0;
    }
    pthread_mutex_unlock(&s->rtt_mutex);
    return atomic_load(&s->closed) ? -ECANCELED : -ETIMEDOUT;
}

int uterm_rdma_session_measure_rtt(UTermRDMASessionRef s,
                                   uint32_t timeout_ms,
                                   uint32_t *out_rtt_micros,
                                   char *err_buf,
                                   size_t err_len) {
    if (!s || !out_rtt_micros) {
        set_err(err_buf, err_len, "invalid RDMA RTT measure arguments");
        return -EINVAL;
    }
    if (!session_enter(s)) return -ECANCELED;
    int rc = -ENOTCONN;
    if (s->is_sender && !atomic_load(&s->peer_supports_full_duplex)) {
        set_err(err_buf, err_len, "RDMA peer does not support full-duplex RTT probe");
        session_leave(s);
        return -EINVAL;
    }
    if (s->connected) {
        uint32_t wait_ms = timeout_ms > 0 ? timeout_ms : 100;
        // 只让两端各自旋 10 ms：第一个 PING 把对端控制线程叫到自旋，第二个才是读数。不再把接收线程拉进 250 ms 纯自旋。
        extend_awake(s, RDMA_RTT_SPIN_NS);
        uint32_t primed = 0;
        rc = rtt_ping_once(s, wait_ms, &primed);
        if (rc == 0) {
            extend_awake(s, RDMA_RTT_SPIN_NS);
            rc = rtt_ping_once(s, wait_ms, out_rtt_micros);
        }
        if (rc != 0) set_err(err_buf, err_len, "RDMA RTT probe failed (%d)", rc);
    }
    session_leave(s);
    return rc;
}

void uterm_rdma_session_set_vblank(UTermRDMASessionRef s,
                                   uint64_t target_vblank_ns,
                                   uint32_t refresh_period_ns) {
    if (!s || refresh_period_ns < 3000000U || refresh_period_ns > 50000000U) return;
    if (!session_enter(s)) return;
    atomic_store(&s->local_vblank_target_ns, target_vblank_ns);
    atomic_store(&s->local_vblank_period_ns, refresh_period_ns);
    session_leave(s);
}

bool uterm_rdma_session_get_peer_vblank(UTermRDMASessionRef s,
                                        uint64_t *out_anchor_ns,
                                        uint32_t *out_period_ns) {
    if (!s || !out_anchor_ns || !out_period_ns) return false;
    if (!session_enter(s)) return false;
    uint32_t period = atomic_load(&s->peer_vblank_period_ns);
    uint64_t anchor = atomic_load(&s->peer_vblank_anchor_ns);
    bool ok = period >= 3000000U && anchor != 0;
    if (ok) {
        *out_anchor_ns = anchor;
        *out_period_ns = period;
    }
    session_leave(s);
    return ok;
}

// MARK: - QP2 bulk transfer

static void sha256_to_hex(const unsigned char digest[CC_SHA256_DIGEST_LENGTH], char out[65]) {
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) {
        snprintf(out + i * 2, 3, "%02x", digest[i]);
    }
    out[64] = '\0';
}

static os_log_t rdma_bulk_log(void) {
    static os_log_t log = NULL;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        log = os_log_create("com.uozi.uTerm", "shell-agent-rdma");
    });
    return log;
}

static inline void atomic_fetch_max_u64(_Atomic uint64_t *dst, uint64_t val) {
    uint64_t cur = atomic_load_explicit(dst, memory_order_relaxed);
    while (val > cur && !atomic_compare_exchange_weak_explicit(dst, &cur, val,
                                                               memory_order_relaxed,
                                                               memory_order_relaxed)) {
    }
}

/// 解除 launchd adaptive XPC 服务的后台磁盘节流（IOPOL_THROTTLE / PRIO_DARWIN_BG）：
/// 经 App 的 uTermShellAgent.xpc 默认以 spawn type = adaptive (6) 启动，不显式切到 IOPOL_IMPORTANT 时
/// 大文件 pwrite 易触发 XNU 后台写节流。
static void rdma_boost_io_policy(int *out_proc_iopol, int *out_thr_iopol, int *out_proc_prio) {
    int p_io = getiopolicy_np(IOPOL_TYPE_DISK, IOPOL_SCOPE_PROCESS);
    int t_io = getiopolicy_np(IOPOL_TYPE_DISK, IOPOL_SCOPE_THREAD);
    int p_pr = getpriority(PRIO_DARWIN_PROCESS, 0);
    if (out_proc_iopol) *out_proc_iopol = p_io;
    if (out_thr_iopol) *out_thr_iopol = t_io;
    if (out_proc_prio) *out_proc_prio = p_pr;
    if (p_io != IOPOL_IMPORTANT) {
        (void)setiopolicy_np(IOPOL_TYPE_DISK, IOPOL_SCOPE_PROCESS, IOPOL_IMPORTANT);
    }
    if (t_io != IOPOL_IMPORTANT) {
        (void)setiopolicy_np(IOPOL_TYPE_DISK, IOPOL_SCOPE_THREAD, IOPOL_IMPORTANT);
    }
    if (p_pr != 0) {
        (void)setpriority(PRIO_DARWIN_PROCESS, 0, 0);
    }
    if (getpriority(PRIO_DARWIN_THREAD, 0) != 0) {
        (void)setpriority(PRIO_DARWIN_THREAD, 0, 0);
    }
}

/// 并发 pwrite 写入新文件前先预分配连续区段并一次性设置目标长度，避免数十个工作线程在 APFS vnode 排他锁上竞态扩文件大小。
static bool rdma_preallocate_rx_file(int fd, uint64_t target_end, off_t *out_orig_size) {
    struct stat st;
    if (fstat(fd, &st) != 0) {
        if (out_orig_size) *out_orig_size = -1;
        return false;
    }
    if (out_orig_size) *out_orig_size = st.st_size;
    if (st.st_size >= (off_t)target_end) return false;
    off_t needed = (off_t)target_end - st.st_size;
    fstore_t store = {
        .fst_flags = F_ALLOCATECONTIG | F_ALLOCATEALL,
        .fst_posmode = F_PEOFPOSMODE,
        .fst_offset = 0,
        .fst_length = needed,
        .fst_bytesalloc = 0,
    };
    if (fcntl(fd, F_PREALLOCATE, &store) != 0) {
        store.fst_flags = F_ALLOCATEALL;
        (void)fcntl(fd, F_PREALLOCATE, &store);
    }
    return ftruncate(fd, (off_t)target_end) == 0;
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

// QP2 的规矩
//
// - QP2 上两个方向都只发等长的 1 MiB 数据块。接收必须和发送逐字节等长，所以别的东西（授信、对账）一律走 QP0：
//   混着发会让接收方向上挂好的缓冲碰到长度不等的包，驱动把整条 QP 打成错误态。
// - 接收方每挂好一块就把「累计允许发到第几块」告诉发送方；最多 RDMA_BULK_HW_WINDOW 块在途。
// - 中途停下（写盘出错、取消、对端读文件出错）时两边对一次账：接收方发 ABORT，发送方停下并回 END（一共发了几块），
//   接收方把已经发出来的收完扔掉。账对上了，剩下的接收和授信留给下一个传输，QP2 照常能用；对不上才停用 QP2。
// - 每个传输有接收方发的令牌（会话内递增），QP0 上的授信 / ABORT / END 都带着它：对端晚到的旧请求不会把旧文件的数据
//   塞进新的传输里。

static void bulk_pool_release(BulkPool *pool) {
    for (int m = 0; m < RDMA_BULK_MR_COUNT; m++) {
        if (pool->mrs[m]) v_dereg_mr(pool->mrs[m]);
        free(pool->bufs[m]);
        pool->mrs[m] = NULL;
        pool->bufs[m] = NULL;
    }
}

/// 占着道的线程调。登记到一半失败时已经登记的留着，下次接着来（会话活着时不注销）。
static int bulk_pool_ensure(UTermRDMASessionRef s, BulkPool *pool) {
    size_t page_size = (size_t)getpagesize();
    if (page_size < 16384) page_size = 16384;
    const size_t bytes = (size_t)RDMA_BULK_SLOTS_PER_MR * RDMA_BULK_CHUNK_BYTES;
    for (int m = 0; m < RDMA_BULK_MR_COUNT; m++) {
        if (pool->mrs[m]) continue;
        if (!pool->bufs[m] && posix_memalign((void **)&pool->bufs[m], page_size, bytes) != 0) {
            pool->bufs[m] = NULL;
            return -ENOMEM;
        }
        pool->mrs[m] = v_reg_mr(s->pd, pool->bufs[m], bytes, IBV_ACCESS_LOCAL_WRITE);
        if (!pool->mrs[m]) return -ENOMEM;
    }
    return 0;
}

static inline uint8_t *bulk_slot_ptr(const BulkPool *pool, uint32_t slot) {
    return pool->bufs[slot / RDMA_BULK_SLOTS_PER_MR] + (size_t)(slot % RDMA_BULK_SLOTS_PER_MR) * RDMA_BULK_CHUNK_BYTES;
}

static inline struct ibv_mr *bulk_slot_mr(const BulkPool *pool, uint32_t slot) {
    return pool->mrs[slot / RDMA_BULK_SLOTS_PER_MR];
}

static bool bulk_range_is_valid(uint64_t offset, uint64_t length) {
    // 偏移与长度都要能装进 off_t，且相加不溢出。
    const uint64_t max = (uint64_t)INT64_MAX;
    return length > 0 && offset <= max && length <= max - offset;
}

/// 类雷电传输层 Isochronous 优先调度：
/// - QP1 无活跃画面帧（VBlank 帧间空隙 / 静止桌面）：返回满 3 槽（3 MiB）跑满全部物理线速；
/// - QP1 画面帧起发的前 1.5 ms（且距上次 QP2 推进 < 4 ms）：返回 0 槽，暂停投递新 1 MiB 文件块，让像素条带零排队独占 DMA；
/// - 单帧超 1.5 ms（巨幅全帧）或连续零间隔压测灌帧达 4 ms：返回 1 槽（1 MiB）保底窗口，维持 3:1 画面优先且绝不饿死 QP2。
static uint64_t bulk_effective_window(UTermRDMASessionRef s, uint64_t now, uint64_t last_bulk_progress_ns) {
    const uint64_t starts[2] = {
        atomic_load_explicit(&s->video_tx_start_ns, memory_order_acquire),
        atomic_load_explicit(&s->video_rx_start_ns, memory_order_acquire),
    };
    uint64_t window = RDMA_BULK_HW_WINDOW;
    for (int i = 0; i < 2; i++) {
        if (starts[i] == 0) continue;
        window = window < 1 ? window : 1;
        if (now >= starts[i] && (now - starts[i]) < RDMA_ISOCH_SHIELD_NS &&
            (last_bulk_progress_ns == 0 || now < last_bulk_progress_ns ||
             (now - last_bulk_progress_ns) < RDMA_ISOCH_MAX_HOLD_NS)) {
            window = 0;
        }
    }
    return window;
}

static int bulk_session_error(UTermRDMASessionRef s) {
    if (atomic_load(&s->closed)) return -ECANCELED;
    return atomic_load(&s->sender_ctrl_error);
}

bool uterm_rdma_bulk_is_usable(UTermRDMASessionRef s) {
    if (!s || !session_enter(s)) return false;
    pthread_mutex_lock(&s->bulk_mutex);
    bool ok = s->bulk_connected && atomic_load(&s->peer_supports_bulk_lanes) && bulk_session_error(s) == 0;
    pthread_mutex_unlock(&s->bulk_mutex);
    session_leave(s);
    return ok;
}

/// 占一条道；同方向上已经有传输在跑就排队，最多等 `wait_ms`。
static int bulk_lane_acquire(UTermRDMASessionRef s, bool *busy, uint64_t wait_ms, char *err_buf, size_t err_len) {
    struct timespec ts;
    deadline_after_ms(&ts, wait_ms);
    int rc = 0;
    pthread_mutex_lock(&s->bulk_mutex);
    for (;;) {
        rc = bulk_session_error(s);
        if (rc != 0) {
            set_err(err_buf, err_len, "RDMA session closed");
            break;
        }
        if (!s->bulk_connected) {
            rc = -ENOTCONN;
            set_err(err_buf, err_len, "RDMA QP2 bulk lane unavailable");
            break;
        }
        if (!atomic_load(&s->peer_supports_bulk_lanes)) {
            rc = -ENOTSUP;
            set_err(err_buf, err_len, "RDMA peer does not support QP2 bulk lanes");
            break;
        }
        if (!*busy) {
            *busy = true;
            break;
        }
        if (pthread_cond_timedwait(&s->bulk_cond, &s->bulk_mutex, &ts) == ETIMEDOUT && *busy) {
            rc = -EBUSY;
            set_err(err_buf, err_len, "RDMA QP2 bulk lane busy");
            break;
        }
    }
    pthread_mutex_unlock(&s->bulk_mutex);
    return rc;
}

/// `intact` 为 false：这条 QP 上的收发已经对不上，两个方向都停用。
static void bulk_lane_release(UTermRDMASessionRef s, bool *busy, bool intact) {
    pthread_mutex_lock(&s->bulk_mutex);
    if (!intact) s->bulk_connected = false;
    *busy = false;
    pthread_cond_broadcast(&s->bulk_cond);
    pthread_mutex_unlock(&s->bulk_mutex);
}

/// 排队最多等多久：等到走 TCP 也该传完了（按 500 MB/s 估）就别再等，让上层改走 TCP。
static uint64_t bulk_lane_wait_ms(uint64_t length) {
    uint64_t ms = (length >> 20) * 2;
    return ms < 50 ? 50 : (ms > 5000 ? 5000 : ms);
}

/// 控制线程收到的 QP2 授信 / ABORT / END。
static int bulk_handle_ctrl_packet(UTermRDMASessionRef s, const RDMACtrlPacket *pkt) {
    const uint32_t token = pkt->sequence;
    if (pkt->type == RDMA_PKT_BULK_END) {
        atomic_store_explicit(&s->bulk_rx_end_total, pkt->dirty_strip_mask, memory_order_relaxed);
        atomic_store_explicit(&s->bulk_rx_end_token, token, memory_order_release);
        return 0;
    }
    if (pkt->type == RDMA_PKT_BULK_CREDIT) {
        const uint64_t granted = pkt->dirty_strip_mask, received = pkt->capture_nanos;
        if (received > granted || granted - received > RDMA_BULK_HW_WINDOW) return 0;
        pthread_mutex_lock(&s->bulk_mutex);
        s->bulk_tx_credit = (BulkCredit){.token = token, .granted = granted, .acked = received};
        atomic_fetch_add_explicit(&s->bulk_tx_news, 1, memory_order_release);
        pthread_mutex_unlock(&s->bulk_mutex);
        return 0;
    }
    // ABORT：正在发就由发送线程停下来自己回；已经发完（或还没开始）就在这里回，并记住别再开始。
    RDMACtrlPacket end;
    init_ctrl_packet(&end, RDMA_PKT_BULK_END);
    end.sequence = token;
    pthread_mutex_lock(&s->bulk_mutex);
    s->bulk_tx_aborted = token;
    const bool sending = atomic_load(&s->bulk_tx_active) && s->bulk_tx_token == token;
    if (sending) atomic_fetch_add_explicit(&s->bulk_tx_news, 1, memory_order_release);
    else end.dirty_strip_mask = s->bulk_tx_sent;
    pthread_mutex_unlock(&s->bulk_mutex);
    return sending ? 0 : send_ctrl_packet(s, &end);
}

/// 让控制线程马上从睡眠里出来，并保持自旋 `window_ns`。
static void bulk_wake_ctrl(UTermRDMASessionRef s, uint64_t window_ns) {
    pthread_mutex_lock(&s->wake_mutex);
    uint64_t until = now_ns() + window_ns;
    if (until > s->awake_until_ns) s->awake_until_ns = until;
    s->wake_requested = true;
    pthread_cond_signal(&s->wake_cond);
    pthread_mutex_unlock(&s->wake_mutex);
}

/// 后台读写盘的块：解掉继承来的后台磁盘节流，按交互优先级跑。
static dispatch_block_t bulk_io_block(void (^body)(void)) {
    return dispatch_block_create(DISPATCH_BLOCK_DETACHED | DISPATCH_BLOCK_ENFORCE_QOS_CLASS, ^{
        if (getiopolicy_np(IOPOL_TYPE_DISK, IOPOL_SCOPE_THREAD) != IOPOL_IMPORTANT) {
            (void)setiopolicy_np(IOPOL_TYPE_DISK, IOPOL_SCOPE_THREAD, IOPOL_IMPORTANT);
        }
        if (getpriority(PRIO_DARWIN_THREAD, 0) != 0) {
            (void)setpriority(PRIO_DARWIN_THREAD, 0, 0);
        }
        body();
    });
}

static void bulk_finish_digest(uint8_t (*chunk_digests)[CC_SHA256_DIGEST_LENGTH], uint64_t num_chunks, uint64_t length,
                               UTermRDMABulkResult *out_result) {
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    if (num_chunks == 1) {
        memcpy(digest, chunk_digests[0], CC_SHA256_DIGEST_LENGTH);
    } else {
        CC_SHA256(chunk_digests, (CC_LONG)(num_chunks * CC_SHA256_DIGEST_LENGTH), digest);
    }
    out_result->bytes_transferred = length;
    sha256_to_hex(digest, out_result->sha256_hex);
}

typedef struct {
    _Atomic int error;
    _Atomic uint64_t io_ns;
    _Atomic uint64_t io_max_ns;
    _Atomic uint64_t sha_ns;
} BulkIOStats;

static void bulk_note_io(BulkIOStats *stats, uint64_t start, uint64_t io_done, uint64_t sha_done) {
    atomic_fetch_add_explicit(&stats->io_ns, io_done - start, memory_order_relaxed);
    atomic_fetch_max_u64(&stats->io_max_ns, io_done - start);
    atomic_fetch_add_explicit(&stats->sha_ns, sha_done - io_done, memory_order_relaxed);
}

// MARK: QP2 receive lane

/// 把接收挂到累计 `target` 块为止，且不超过硬件环放得下的块数。返回 1 = 有一格还在写盘、这次没挂满。
static int bulk_rx_replenish(UTermRDMASessionRef s, uint64_t target) {
    while (s->bulk_rx_posted < target && s->bulk_rx_posted - s->bulk_rx_received < RDMA_BULK_HW_WINDOW) {
        uint32_t slot = (uint32_t)(s->bulk_rx_posted % RDMA_BULK_SLOTS);
        if (atomic_load_explicit(&s->bulk_rx_slot_busy[slot], memory_order_acquire) != 0) return 1;
        atomic_store_explicit(&s->bulk_rx_slot_busy[slot], 1, memory_order_relaxed);
        if (post_recv_buf(s, s->bulk_qp, bulk_slot_mr(&s->bulk_rx_pool, slot), bulk_slot_ptr(&s->bulk_rx_pool, slot),
                          RDMA_BULK_CHUNK_BYTES, 0x5000ULL | slot) != 0) {
            return -EIO;
        }
        s->bulk_rx_posted++;
    }
    return 0;
}

/// 有变化就告诉发送方：收到第几块、允许发到第几块。`window` 是此刻愿意让对端在途的块数（画面优先时会收窄）。
static int bulk_rx_grant(UTermRDMASessionRef s, uint64_t window) {
    uint64_t limit = s->bulk_rx_received + window;
    if (limit > s->bulk_rx_posted) limit = s->bulk_rx_posted;
    if (limit < s->bulk_rx_granted) limit = s->bulk_rx_granted;
    if (limit == s->bulk_rx_granted && s->bulk_rx_reported == s->bulk_rx_received &&
        s->bulk_rx_reported_token == s->bulk_rx_token) {
        return 0;
    }
    RDMACtrlPacket pkt;
    init_ctrl_packet(&pkt, RDMA_PKT_BULK_CREDIT);
    pkt.sequence = (uint32_t)s->bulk_rx_token;
    pkt.dirty_strip_mask = limit;
    pkt.capture_nanos = s->bulk_rx_received;
    int rc = send_ctrl_packet(s, &pkt);
    if (rc != 0) return rc;
    s->bulk_rx_granted = limit;
    s->bulk_rx_reported = s->bulk_rx_received;
    s->bulk_rx_reported_token = s->bulk_rx_token;
    return 0;
}

/// 对端已经报告这个传输停在哪。
static bool bulk_rx_peer_ended(UTermRDMASessionRef s, uint64_t *out_total) {
    if (atomic_load_explicit(&s->bulk_rx_end_token, memory_order_acquire) != (uint32_t)s->bulk_rx_token) return false;
    *out_total = atomic_load_explicit(&s->bulk_rx_end_total, memory_order_relaxed);
    return true;
}

/// 叫对端停下。不管它是不是已经自己停了都发：它据此记住别再开始这个传输（请求可能还在路上）。
static int bulk_rx_send_abort(UTermRDMASessionRef s) {
    RDMACtrlPacket pkt;
    init_ctrl_packet(&pkt, RDMA_PKT_BULK_ABORT);
    pkt.sequence = (uint32_t)s->bulk_rx_token;
    return send_ctrl_packet(s, &pkt);
}

/// 中途停下之后对账（见上面「QP2 的规矩」）。返回 true = QP2 还能接着用。
static bool bulk_rx_resync(UTermRDMASessionRef s) {
    uint64_t total = 0;
    bulk_wake_ctrl(s, 0);
    if (bulk_rx_send_abort(s) != 0) return false;
    const uint64_t deadline = now_ns() + (uint64_t)RDMA_BULK_RESYNC_MS * 1000000ULL;
    while (bulk_session_error(s) == 0 && now_ns() < deadline) {
        struct ibv_wc wc;
        int n = ibv_poll_cq(s->bulk_rx_cq, 1, &wc);
        if (n < 0) return false;
        if (n > 0) {
            const uint32_t slot = (uint32_t)(s->bulk_rx_received % RDMA_BULK_SLOTS);
            if (wc.status != IBV_WC_SUCCESS || wc.byte_len != RDMA_BULK_CHUNK_BYTES || (wc.wr_id & 0xFFU) != slot) return false;
            atomic_store_explicit(&s->bulk_rx_slot_busy[slot], 0, memory_order_relaxed);
            s->bulk_rx_received++;
            continue;
        }
        if (bulk_rx_peer_ended(s, &total)) {
            if (s->bulk_rx_received == total) return true;
            if (s->bulk_rx_received > total) return false;
        }
        usleep(20);
    }
    return false;
}

int uterm_rdma_bulk_prepare_receive(UTermRDMASessionRef s,
                                    int fd,
                                    uint64_t offset,
                                    uint64_t length,
                                    uint64_t *out_token,
                                    char *err_buf,
                                    size_t err_len) {
    if (!s || fd < 0 || !out_token || !bulk_range_is_valid(offset, length)) {
        set_err(err_buf, err_len, "invalid bulk prepare arguments");
        return -EINVAL;
    }
    if (!session_enter(s)) {
        set_err(err_buf, err_len, "RDMA session closed");
        return -ECANCELED;
    }
    int rc = bulk_lane_acquire(s, &s->bulk_rx_busy, bulk_lane_wait_ms(length), err_buf, err_len);
    if (rc != 0) {
        session_leave(s);
        return rc;
    }
    bool intact = true;
    int dup_fd = -1;
    rc = bulk_pool_ensure(s, &s->bulk_rx_pool);
    if (rc != 0) {
        set_err(err_buf, err_len, "failed to allocate QP2 receive buffers (%d)", rc);
    } else if ((dup_fd = dup(fd)) < 0) {
        rc = -errno;
        set_err(err_buf, err_len, "dup(fd) failed (%d)", errno);
    } else {
        pthread_mutex_lock(&s->bulk_mutex);
        s->bulk_rx_token++;
        pthread_mutex_unlock(&s->bulk_mutex);
        atomic_store(&s->bulk_rx_cancelled, false);
        const uint64_t num_chunks = (length + RDMA_BULK_CHUNK_BYTES - 1) / RDMA_BULK_CHUNK_BYTES;
        rc = bulk_rx_replenish(s, s->bulk_rx_received + num_chunks);
        if (rc >= 0) rc = bulk_rx_grant(s, RDMA_BULK_HW_WINDOW);
        if (rc != 0) {
            intact = false;
            set_err(err_buf, err_len, "failed to pre-post QP2 bulk recv");
        }
    }
    if (rc != 0) {
        if (dup_fd >= 0) close(dup_fd);
        bulk_lane_release(s, &s->bulk_rx_busy, intact);
        session_leave(s);
        return rc;
    }
    pthread_mutex_lock(&s->bulk_mutex);
    s->bulk_rx_prepared = true;
    s->bulk_rx_fd = dup_fd;
    s->bulk_rx_offset = offset;
    s->bulk_rx_length = length;
    *out_token = s->bulk_rx_token;
    pthread_mutex_unlock(&s->bulk_mutex);
    session_leave(s);
    return 0;
}

static int bulk_finish_receive_impl(UTermRDMASessionRef s, uint64_t token, uint32_t timeout_ms,
                                    UTermRDMABulkResult *out_result, char *err_buf, size_t err_len) {
    pthread_mutex_lock(&s->bulk_mutex);
    if (!s->bulk_rx_prepared || s->bulk_rx_token != token) {
        pthread_mutex_unlock(&s->bulk_mutex);
        set_err(err_buf, err_len, "no matching prepared bulk receive");
        return -ENOENT;
    }
    const int fd = s->bulk_rx_fd;
    const uint64_t offset = s->bulk_rx_offset;
    const uint64_t length = s->bulk_rx_length;
    s->bulk_rx_prepared = false;
    s->bulk_rx_fd = -1;
    pthread_mutex_unlock(&s->bulk_mutex);

    const uint64_t t_start_ns = now_ns();
    int proc_iopol_before = -1, thr_iopol_before = -1, proc_prio_before = -1;
    rdma_boost_io_policy(&proc_iopol_before, &thr_iopol_before, &proc_prio_before);
    off_t orig_size = -1;
    const bool did_pretrunc = rdma_preallocate_rx_file(fd, offset + length, &orig_size);
    const uint64_t isoch_before = atomic_load_explicit(&s->isoch_preempt_yields, memory_order_relaxed);

    const uint64_t num_chunks = (length + RDMA_BULK_CHUNK_BYTES - 1) / RDMA_BULK_CHUNK_BYTES;
    const uint64_t first = s->bulk_rx_received;
    const uint64_t target = first + num_chunks;
    uint8_t (*chunk_digests)[CC_SHA256_DIGEST_LENGTH] = calloc((size_t)num_chunks, CC_SHA256_DIGEST_LENGTH);
    BulkIOStats *stats = calloc(1, sizeof(*stats));
    dispatch_group_t io_group = dispatch_group_create();
    dispatch_queue_t io_queue = dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0);
    uint64_t slot_stalls = 0;
    int rc = chunk_digests && stats ? 0 : -ENOMEM;
    if (rc != 0) set_err(err_buf, err_len, "out of memory");
    bool qp_ok = true; // false = QP2 本身出错，不用对账了

    atomic_store(&s->bulk_rx_active, true);
    const uint64_t per_chunk_timeout_ns = (uint64_t)(timeout_ms > 0 ? timeout_ms : 5000) * 1000000ULL;
    uint64_t first_chunk_ns = (uint64_t)RDMA_BULK_FIRST_CHUNK_MS * 1000000ULL;
    if (first_chunk_ns > per_chunk_timeout_ns) first_chunk_ns = per_chunk_timeout_ns;
    uint64_t last_progress_ns = now_ns();
    // 第一块数据要在 3 s 内到：对端在发出 finish 请求的同时就开始发，迟迟不到说明对端那边已经失败了。
    uint64_t deadline = last_progress_ns + first_chunk_ns;

    while (rc == 0 && s->bulk_rx_received < target) {
        rc = bulk_session_error(s);
        if (rc != 0) {
            set_err(err_buf, err_len, "RDMA session closed during bulk receive");
            break;
        }
        if (atomic_load(&s->bulk_rx_cancelled)) {
            rc = -ECANCELED;
            set_err(err_buf, err_len, "RDMA bulk receive cancelled");
            break;
        }
        rc = atomic_load_explicit(&stats->error, memory_order_relaxed);
        if (rc != 0) {
            set_err(err_buf, err_len, "pwrite failed (%d)", rc);
            break;
        }

        // 1. 硬件环里总挂着接收（UC 没挂接收就丢包），2. 再按画面优先级放行对端。
        int posted = bulk_rx_replenish(s, target);
        if (posted > 0) slot_stalls++;
        const uint64_t window = bulk_effective_window(s, now_ns(), last_progress_ns);
        if (posted < 0 || bulk_rx_grant(s, window) != 0) {
            rc = -EIO;
            qp_ok = false;
            set_err(err_buf, err_len, "failed to repost QP2 bulk recv or send credit");
            break;
        }
        const bool yielding = window < RDMA_BULK_HW_WINDOW && s->bulk_rx_granted < s->bulk_rx_posted;

        struct ibv_wc wcs[8];
        int n = ibv_poll_cq(s->bulk_rx_cq, 8, wcs);
        if (n < 0) {
            rc = -EIO;
            qp_ok = false;
            set_err(err_buf, err_len, "QP2 bulk_rx_cq poll error");
            break;
        }
        if (n == 0) {
            uint64_t total = 0;
            if (bulk_rx_peer_ended(s, &total) && s->bulk_rx_received >= total) {
                rc = -EPIPE;
                set_err(err_buf, err_len, "QP2 bulk receive: peer stopped sending");
                break;
            }
            if (now_ns() >= deadline) {
                rc = -ETIMEDOUT;
                set_err(err_buf, err_len, s->bulk_rx_received == first ? "QP2 bulk receive: first chunk never arrived"
                                                                       : "QP2 bulk receive timed out");
                break;
            }
            if (yielding) {
                atomic_fetch_add_explicit(&s->isoch_preempt_yields, 1, memory_order_relaxed);
                usleep(40);
            }
            continue;
        }
        last_progress_ns = now_ns();
        deadline = last_progress_ns + per_chunk_timeout_ns;
        for (int i = 0; i < n; i++) {
            const uint32_t slot = (uint32_t)(s->bulk_rx_received % RDMA_BULK_SLOTS);
            if (wcs[i].status != IBV_WC_SUCCESS || wcs[i].byte_len != RDMA_BULK_CHUNK_BYTES ||
                (wcs[i].wr_id & 0xFFU) != slot || s->bulk_rx_received >= target) {
                rc = -EIO;
                qp_ok = false;
                set_err(err_buf, err_len, "QP2 bulk receive WC error status=%d len=%u", (int)wcs[i].status, wcs[i].byte_len);
                break;
            }
            const uint64_t seq = s->bulk_rx_received++ - first;
            const uint64_t rel = seq * RDMA_BULK_CHUNK_BYTES;
            const size_t valid = length - rel < RDMA_BULK_CHUNK_BYTES ? (size_t)(length - rel) : (size_t)RDMA_BULK_CHUNK_BYTES;
            const uint8_t *buf = bulk_slot_ptr(&s->bulk_rx_pool, slot);
            uint8_t *digest = chunk_digests[seq];
            _Atomic int *busy = &s->bulk_rx_slot_busy[slot];
            dispatch_block_t work = bulk_io_block(^{
                const uint64_t t0 = now_ns();
                int wrc = pwrite_exact(fd, buf, valid, offset + rel);
                if (wrc != 0) atomic_store_explicit(&stats->error, wrc, memory_order_relaxed);
                const uint64_t t1 = now_ns();
                CC_SHA256(buf, (CC_LONG)valid, digest);
                bulk_note_io(stats, t0, t1, now_ns());
                atomic_store_explicit(busy, 0, memory_order_release);
            });
            dispatch_group_async(io_group, io_queue, work);
            Block_release(work);
        }
    }
    // 最后几块的「收到了」不受画面优先级限制。
    if (rc == 0 && bulk_rx_grant(s, 0) != 0) {
        rc = -EIO;
        qp_ok = false;
        set_err(err_buf, err_len, "QP2 final credit send failed");
    }

    const uint64_t t_drain0 = now_ns();
    dispatch_group_wait(io_group, DISPATCH_TIME_FOREVER);
    const uint64_t t_drain1 = now_ns();
    dispatch_release(io_group);
    if (rc == 0) {
        rc = atomic_load_explicit(&stats->error, memory_order_relaxed);
        if (rc != 0) set_err(err_buf, err_len, "pwrite failed (%d)", rc);
    }
    bool intact = true;
    if (rc != 0 && s->bulk_rx_received < target) {
        // QP2 坏了也叫一声，对端不用干等到超时。
        if (qp_ok) intact = bulk_rx_resync(s);
        else (void)bulk_rx_send_abort(s);
    }
    intact = intact && qp_ok;
    atomic_store(&s->bulk_rx_active, false);
    if (rc != 0 && did_pretrunc && orig_size >= 0) {
        (void)ftruncate(fd, orig_size);
    }
    close(fd);

    if (length >= 16ULL * 1024 * 1024 && stats) {
        const uint64_t total_ns = t_drain1 > t_start_ns ? t_drain1 - t_start_ns : 1;
        os_log_info(rdma_bulk_log(),
                    "RDMA QP2 RX perf: rc=%d intact=%d bytes=%llu total=%.1fms (%.2f GB/s) pretrunc=%d iopol=p%d/t%d prio=%d "
                    "qos=t0x%x io_sum=%.1fms io_max=%.1fms sha_sum=%.1fms drain=%.1fms stalls=%llu isoch=%llu",
                    rc, (int)intact, (unsigned long long)length, (double)total_ns / 1e6, (double)length / (double)total_ns,
                    (int)did_pretrunc, proc_iopol_before, thr_iopol_before, proc_prio_before, (unsigned int)qos_class_self(),
                    (double)atomic_load(&stats->io_ns) / 1e6, (double)atomic_load(&stats->io_max_ns) / 1e6,
                    (double)atomic_load(&stats->sha_ns) / 1e6, (double)(t_drain1 - t_drain0) / 1e6,
                    (unsigned long long)slot_stalls,
                    (unsigned long long)(atomic_load(&s->isoch_preempt_yields) - isoch_before));
    }
    bulk_lane_release(s, &s->bulk_rx_busy, intact);
    if (rc == 0) bulk_finish_digest(chunk_digests, num_chunks, length, out_result);
    free(stats);
    free(chunk_digests);
    return rc;
}

int uterm_rdma_bulk_finish_receive(UTermRDMASessionRef s,
                                   uint64_t token,
                                   uint32_t timeout_ms,
                                   UTermRDMABulkResult *out_result,
                                   char *err_buf,
                                   size_t err_len) {
    if (out_result) memset(out_result, 0, sizeof(*out_result));
    if (!s || !out_result) {
        set_err(err_buf, err_len, "invalid bulk finish arguments");
        return -EINVAL;
    }
    if (!session_enter(s)) {
        set_err(err_buf, err_len, "RDMA session closed");
        return -ECANCELED;
    }
    int rc = bulk_finish_receive_impl(s, token, timeout_ms, out_result, err_buf, err_len);
    session_leave(s);
    return rc;
}

void uterm_rdma_bulk_cancel_receive(UTermRDMASessionRef s, uint64_t token) {
    if (!s || !session_enter(s)) return;
    int fd = -1;
    bool takes_over = false;
    pthread_mutex_lock(&s->bulk_mutex);
    if (s->bulk_rx_busy && s->bulk_rx_token == token) {
        atomic_store(&s->bulk_rx_cancelled, true); // 正在收的那个线程自己停下、自己对账
        if (s->bulk_rx_prepared) {
            takes_over = true;
            fd = s->bulk_rx_fd;
            s->bulk_rx_fd = -1;
            s->bulk_rx_prepared = false;
        }
    }
    pthread_mutex_unlock(&s->bulk_mutex);
    if (takes_over) {
        close(fd);
        bulk_lane_release(s, &s->bulk_rx_busy, bulk_rx_resync(s));
    }
    session_leave(s);
}

// MARK: QP2 send lane

static int bulk_send_fd_impl(UTermRDMASessionRef s, int fd, uint64_t offset, uint64_t length, uint32_t token,
                             uint32_t timeout_ms,
                             UTermRDMABulkResult *out_result, char *err_buf, size_t err_len) {
    // 真正的排队在接收方（谁占着对端的接收道谁才会来发）；这里只等上一个传输收尾。
    int rc = bulk_lane_acquire(s, &s->bulk_tx_busy, 1000, err_buf, err_len);
    if (rc != 0) return rc;

    const uint64_t t_start_ns = now_ns();
    const uint64_t num_chunks = (length + RDMA_BULK_CHUNK_BYTES - 1) / RDMA_BULK_CHUNK_BYTES;
    uint8_t (*chunk_digests)[CC_SHA256_DIGEST_LENGTH] = calloc((size_t)num_chunks, CC_SHA256_DIGEST_LENGTH);
    BulkIOStats *stats = calloc(1, sizeof(*stats));
    enum { SLOT_FREE = 0, SLOT_FILLING, SLOT_READY, SLOT_SENDING };
    _Atomic int *slot_state = calloc(RDMA_BULK_SLOTS, sizeof(_Atomic int));
    // 读完就能发，哈希和发送同时进行（都只读缓冲）；这一格要两样都做完才能再填。
    _Atomic int *slot_hashing = calloc(RDMA_BULK_SLOTS, sizeof(_Atomic int));
    if (!chunk_digests || !stats || !slot_state || !slot_hashing) rc = -ENOMEM;
    if (rc == 0) rc = bulk_pool_ensure(s, &s->bulk_tx_pool);
    if (rc != 0) set_err(err_buf, err_len, "failed to allocate QP2 send buffers (%d)", rc);

    pthread_mutex_lock(&s->bulk_mutex);
    s->bulk_tx_token = token;
    atomic_store(&s->bulk_tx_active, true);
    pthread_mutex_unlock(&s->bulk_mutex);
    bulk_wake_ctrl(s, 0);

    int proc_iopol_before = -1, thr_iopol_before = -1, proc_prio_before = -1;
    rdma_boost_io_policy(&proc_iopol_before, &thr_iopol_before, &proc_prio_before);
    const uint64_t isoch_before = atomic_load_explicit(&s->isoch_preempt_yields, memory_order_relaxed);
    dispatch_group_t io_group = dispatch_group_create();
    dispatch_queue_t io_queue = dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0);

    const uint64_t first = s->bulk_tx_sent;
    const uint64_t target = first + num_chunks;
    uint64_t prepare_seq = 0;
    uint64_t tx_inflight = 0;
    uint64_t not_ready_stalls = 0;
    uint64_t granted = first; // 累计允许发到第几块；还没收到这个传输的授信时一块都不发
    uint32_t seen_news = 0;
    bool has_news = true;
    bool acknowledged = false;
    bool qp_ok = true;
    const uint64_t per_chunk_timeout_ns = (uint64_t)(timeout_ms > 0 ? timeout_ms : 5000) * 1000000ULL;
    uint64_t first_ack_ns = (uint64_t)RDMA_BULK_FIRST_CHUNK_MS * 1000000ULL;
    if (first_ack_ns > per_chunk_timeout_ns) first_ack_ns = per_chunk_timeout_ns;
    uint64_t last_progress_ns = now_ns();
    uint64_t deadline = last_progress_ns + first_ack_ns;

    while (rc == 0) {
        rc = bulk_session_error(s);
        if (rc != 0) {
            set_err(err_buf, err_len, "RDMA session closed during bulk send");
            break;
        }
        rc = atomic_load_explicit(&stats->error, memory_order_relaxed);
        if (rc != 0) {
            set_err(err_buf, err_len, "source file could not be read in full (%d)", rc);
            break;
        }

        struct ibv_wc wcs[16];
        int n = tx_inflight > 0 ? ibv_poll_cq(s->bulk_tx_cq, 16, wcs) : 0;
        if (n < 0) rc = -EIO;
        for (int i = 0; i < n; i++) {
            tx_inflight--;
            if (wcs[i].status != IBV_WC_SUCCESS) rc = -EIO;
            atomic_store_explicit(&slot_state[wcs[i].wr_id & 0xFFU], SLOT_FREE, memory_order_release);
        }
        if (rc != 0) {
            qp_ok = false;
            set_err(err_buf, err_len, "QP2 bulk TX completion error");
            break;
        }

        const uint32_t news = atomic_load_explicit(&s->bulk_tx_news, memory_order_acquire);
        if (has_news || news != seen_news) {
            has_news = false;
            seen_news = news;
            pthread_mutex_lock(&s->bulk_mutex);
            const BulkCredit credit = s->bulk_tx_credit;
            const bool aborted = (int32_t)(s->bulk_tx_aborted - token) >= 0 && s->bulk_tx_aborted != 0;
            pthread_mutex_unlock(&s->bulk_mutex);
            if (aborted || (int32_t)(credit.token - token) > 0) {
                rc = -EPIPE;
                set_err(err_buf, err_len, "QP2 bulk send: receiver stopped the transfer");
                break;
            }
            if (credit.token == token) {
                if (credit.acked >= target) break;
                granted = credit.granted;
                acknowledged = acknowledged || credit.acked > first;
                deadline = now_ns() + (acknowledged ? per_chunk_timeout_ns : first_ack_ns);
            }
        }

        // 后台预读（pread，不用 mmap：源文件半路被截断不能让本进程 SIGBUS）。
        while (prepare_seq < num_chunks) {
            const uint32_t slot = (uint32_t)(prepare_seq % RDMA_BULK_SLOTS);
            if (atomic_load_explicit(&slot_state[slot], memory_order_acquire) != SLOT_FREE ||
                atomic_load_explicit(&slot_hashing[slot], memory_order_acquire) != 0) {
                break;
            }
            atomic_store_explicit(&slot_state[slot], SLOT_FILLING, memory_order_relaxed);
            atomic_store_explicit(&slot_hashing[slot], 1, memory_order_relaxed);
            const uint64_t seq = prepare_seq++;
            const uint64_t rel = seq * RDMA_BULK_CHUNK_BYTES;
            const size_t want = length - rel < RDMA_BULK_CHUNK_BYTES ? (size_t)(length - rel) : (size_t)RDMA_BULK_CHUNK_BYTES;
            uint8_t *buf = bulk_slot_ptr(&s->bulk_tx_pool, slot);
            uint8_t *digest = chunk_digests[seq];
            _Atomic int *state = &slot_state[slot];
            _Atomic int *hashing = &slot_hashing[slot];
            dispatch_block_t work = bulk_io_block(^{
                const uint64_t t0 = now_ns();
                if (pread_exact(fd, buf, want, offset + rel) != (ssize_t)want) {
                    atomic_store_explicit(&stats->error, -EIO, memory_order_relaxed);
                    return;
                }
                const uint64_t t1 = now_ns();
                memset(buf + want, 0, RDMA_BULK_CHUNK_BYTES - want);
                atomic_store_explicit(state, SLOT_READY, memory_order_release);
                CC_SHA256(buf, (CC_LONG)want, digest);
                bulk_note_io(stats, t0, t1, now_ns());
                atomic_store_explicit(hashing, 0, memory_order_release);
            });
            dispatch_group_async(io_group, io_queue, work);
            Block_release(work);
        }

        uint64_t window = bulk_effective_window(s, now_ns(), last_progress_ns);
        bool yielding = false;
        while (s->bulk_tx_sent < target && s->bulk_tx_sent < granted) {
            if (tx_inflight >= window) {
                yielding = window < RDMA_BULK_HW_WINDOW;
                break;
            }
            const uint32_t slot = (uint32_t)((s->bulk_tx_sent - first) % RDMA_BULK_SLOTS);
            if (atomic_load_explicit(&slot_state[slot], memory_order_acquire) != SLOT_READY) {
                not_ready_stalls++;
                break;
            }
            atomic_store_explicit(&slot_state[slot], SLOT_SENDING, memory_order_relaxed);
            if (post_send_buf(s, s->bulk_qp, bulk_slot_mr(&s->bulk_tx_pool, slot), bulk_slot_ptr(&s->bulk_tx_pool, slot),
                              RDMA_BULK_CHUNK_BYTES, 0x8000ULL | slot) != 0) {
                rc = -EIO;
                qp_ok = false;
                set_err(err_buf, err_len, "QP2 bulk chunk post_send failed");
                break;
            }
            s->bulk_tx_sent++;
            tx_inflight++;
            last_progress_ns = now_ns();
            window = bulk_effective_window(s, last_progress_ns, last_progress_ns);
        }
        if (rc != 0) break;
        if (now_ns() >= deadline) {
            rc = -ETIMEDOUT;
            qp_ok = s->bulk_tx_sent == first; // 发出去过却没人认账也没人叫停：不知道对端收没收到
            set_err(err_buf, err_len, acknowledged ? "QP2 bulk send timed out waiting for ACK"
                                                   : "QP2 bulk send: receiver never acknowledged the first chunk");
            break;
        }
        if (yielding) {
            atomic_fetch_add_explicit(&s->isoch_preempt_yields, 1, memory_order_relaxed);
            usleep(40);
        }
    }

    // 缓冲归还之前，硬件和后台线程都得用完它。
    const uint64_t drain_deadline = now_ns() + (uint64_t)RDMA_BULK_RESYNC_MS * 1000000ULL;
    while (tx_inflight > 0 && qp_ok && !atomic_load(&s->closed)) {
        struct ibv_wc wc;
        int n = ibv_poll_cq(s->bulk_tx_cq, 1, &wc);
        if (n < 0 || (n > 0 && wc.status != IBV_WC_SUCCESS) || (n == 0 && now_ns() >= drain_deadline)) {
            qp_ok = false;
            if (rc == 0) {
                rc = -EIO;
                set_err(err_buf, err_len, "QP2 bulk TX completion error");
            }
        }
        if (n > 0) tx_inflight--;
    }
    dispatch_group_wait(io_group, DISPATCH_TIME_FOREVER);
    dispatch_release(io_group);

    // 从这里起 ABORT 归控制线程答。之前到的 ABORT、以及自己出错停下的，都在这里告诉对端停在哪。
    pthread_mutex_lock(&s->bulk_mutex);
    atomic_store(&s->bulk_tx_active, false);
    const bool abort_pending = s->bulk_tx_aborted == token;
    pthread_mutex_unlock(&s->bulk_mutex);
    if (abort_pending || rc != 0) {
        RDMACtrlPacket end;
        init_ctrl_packet(&end, RDMA_PKT_BULK_END);
        end.sequence = token;
        end.dirty_strip_mask = s->bulk_tx_sent;
        if (send_ctrl_packet(s, &end) != 0) qp_ok = false;
    }

    if (length >= 16ULL * 1024 * 1024 && stats) {
        const uint64_t t_end_ns = now_ns();
        const uint64_t total_ns = t_end_ns > t_start_ns ? t_end_ns - t_start_ns : 1;
        os_log_info(rdma_bulk_log(),
                    "RDMA QP2 TX perf: rc=%d intact=%d bytes=%llu total=%.1fms (%.2f GB/s) iopol=p%d/t%d prio=%d "
                    "io_sum=%.1fms io_max=%.1fms sha_sum=%.1fms stalls=%llu isoch=%llu",
                    rc, (int)qp_ok, (unsigned long long)length, (double)total_ns / 1e6, (double)length / (double)total_ns,
                    proc_iopol_before, thr_iopol_before, proc_prio_before,
                    (double)atomic_load(&stats->io_ns) / 1e6, (double)atomic_load(&stats->io_max_ns) / 1e6,
                    (double)atomic_load(&stats->sha_ns) / 1e6, (unsigned long long)not_ready_stalls,
                    (unsigned long long)(atomic_load(&s->isoch_preempt_yields) - isoch_before));
    }
    bulk_lane_release(s, &s->bulk_tx_busy, qp_ok);
    if (rc == 0) bulk_finish_digest(chunk_digests, num_chunks, length, out_result);
    free(slot_state);
    free(slot_hashing);
    free(stats);
    free(chunk_digests);
    return rc;
}

int uterm_rdma_bulk_send_fd(UTermRDMASessionRef s,
                            int fd,
                            uint64_t offset,
                            uint64_t length,
                            uint64_t token,
                            uint32_t timeout_ms,
                            UTermRDMABulkResult *out_result,
                            char *err_buf,
                            size_t err_len) {
    if (out_result) memset(out_result, 0, sizeof(*out_result));
    if (!s || fd < 0 || !out_result || (uint32_t)token == 0 || !bulk_range_is_valid(offset, length)) {
        set_err(err_buf, err_len, "invalid bulk send arguments");
        return -EINVAL;
    }
    if (!session_enter(s)) {
        set_err(err_buf, err_len, "RDMA session closed");
        return -ECANCELED;
    }
    int rc = bulk_send_fd_impl(s, fd, offset, length, (uint32_t)token, timeout_ms, out_result, err_buf, err_len);
    session_leave(s);
    return rc;
}

// MARK: - Shutdown / close

void uterm_rdma_session_shutdown(UTermRDMASessionRef s) {
    if (!s) return;
    pthread_mutex_lock(&s->life_mutex);
    atomic_store(&s->closed, true);
    pthread_mutex_unlock(&s->life_mutex);

    pthread_mutex_lock(&s->wake_mutex);
    s->wake_requested = true;
    pthread_cond_broadcast(&s->wake_cond);
    pthread_mutex_unlock(&s->wake_mutex);
    broadcast_locked(&s->queue_mutex, &s->queue_cond);
    broadcast_locked(&s->input_mutex, &s->input_cond);
    broadcast_locked(&s->rtt_mutex, &s->rtt_cond);
    broadcast_locked(&s->bulk_mutex, &s->bulk_cond);
}

static void move_qp_to_error(struct ibv_qp *qp) {
    if (!qp) return;
    struct ibv_qp_attr qa;
    memset(&qa, 0, sizeof(qa));
    qa.qp_state = IBV_QPS_ERR;
    (void)v_modify_qp(qp, &qa, IBV_QP_STATE);
}

static void drain_cq(struct ibv_cq *cq) {
    if (!cq) return;
    struct ibv_wc wcs[32];
    // 有界：冲刷出来的完成数不会超过挂着的 WQE 数（每条 QP 的上限都是几百）。
    for (int round = 0; round < 1024; round++) {
        int n = ibv_poll_cq(cq, 32, wcs);
        if (n <= 0) return;
    }
}

/// 拆资源的唯一路径（prepare 失败也走这里）。调用时已经没有任何调用在进行、控制线程已经停了。
/// 顺序：QP 进 ERR（标准 verbs：挂着的 WQE 以 FLUSH_ERR 冲出，硬件不再碰对应内存；Apple 驱动对 ERR 的具体行为未实测）
/// → 排空 CQ → 销毁 QP（驱动收回剩下的 WQE）→ 销毁 CQ → 注销 MR → 释放 IOSurface 与内存 → PD → context。
/// 先注销 MR 再销毁 QP 是旧代码的错：还挂着接收的 MR 被注销，DMA 会写进已经解除映射 / 释放的内存。
static void destroy_session_resources(UTermRDMASessionRef s) {
    move_qp_to_error(s->ctrl_qp);
    move_qp_to_error(s->pixel_qp);
    move_qp_to_error(s->bulk_qp);
    drain_cq(s->ctrl_tx_cq);
    drain_cq(s->ctrl_rx_cq);
    drain_cq(s->pixel_tx_cq);
    drain_cq(s->pixel_rx_cq);
    drain_cq(s->bulk_tx_cq);
    drain_cq(s->bulk_rx_cq);
    if (s->bulk_qp) v_destroy_qp(s->bulk_qp);
    if (s->pixel_qp) v_destroy_qp(s->pixel_qp);
    if (s->ctrl_qp) v_destroy_qp(s->ctrl_qp);
    s->bulk_qp = s->pixel_qp = s->ctrl_qp = NULL;
    if (s->bulk_rx_cq) v_destroy_cq(s->bulk_rx_cq);
    if (s->bulk_tx_cq) v_destroy_cq(s->bulk_tx_cq);
    if (s->pixel_rx_cq) v_destroy_cq(s->pixel_rx_cq);
    if (s->pixel_tx_cq) v_destroy_cq(s->pixel_tx_cq);
    if (s->ctrl_rx_cq) v_destroy_cq(s->ctrl_rx_cq);
    if (s->ctrl_tx_cq) v_destroy_cq(s->ctrl_tx_cq);

    release_sender_cache(s);
    release_receiver_pool(s);
    while (s->queue_count > 0) {
        UTermRDMAFrameReceiveResult f = s->ready_queue[s->queue_head];
        if (f.surface) CFRelease(f.surface);
        s->queue_head = (s->queue_head + 1) % RDMA_READY_QUEUE_MAX;
        s->queue_count--;
    }

    if (s->bulk_rx_fd >= 0) {
        close(s->bulk_rx_fd);
        s->bulk_rx_fd = -1;
    }
    bulk_pool_release(&s->bulk_tx_pool);
    bulk_pool_release(&s->bulk_rx_pool);
    if (s->rx_lz4_mr) v_dereg_mr(s->rx_lz4_mr);
    if (s->lz4_mr) v_dereg_mr(s->lz4_mr);
    if (s->rx_staging_mr) v_dereg_mr(s->rx_staging_mr);
    if (s->staging_mr) v_dereg_mr(s->staging_mr);
    if (s->ctrl_tx_mr) v_dereg_mr(s->ctrl_tx_mr);
    if (s->ctrl_rx_mr) v_dereg_mr(s->ctrl_rx_mr);
    free(s->lz4_scratch);
    free(s->rx_lz4_buf);
    free(s->lz4_buf);
    free(s->rx_staging_buf);
    free(s->staging_buf);
    free(s->ctrl_tx_buf);
    free(s->ctrl_rx_buf);
    if (s->pd) v_dealloc_pd(s->pd);
    if (s->ctx) v_close_device(s->ctx);

    pthread_cond_destroy(&s->bulk_cond);
    pthread_mutex_destroy(&s->bulk_mutex);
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
    pthread_cond_destroy(&s->life_cond);
    pthread_mutex_destroy(&s->life_mutex);
    free(s);
}

void uterm_rdma_session_close(UTermRDMASessionRef s) {
    if (!s) return;
    uterm_rdma_session_shutdown(s);

    // 等已经进来的调用全部返回（它们都在检查 closed，被上面的广播叫醒后很快返回）。等的是计数归零的条件变量，不是定时睡眠。
    pthread_mutex_lock(&s->life_mutex);
    while (s->inflight > 0) {
        pthread_cond_wait(&s->life_cond, &s->life_mutex);
    }
    pthread_mutex_unlock(&s->life_mutex);

    if (s->ctrl_thread_started) {
        pthread_join(s->ctrl_thread, NULL);
        s->ctrl_thread_started = false;
    }
    destroy_session_resources(s);
}
