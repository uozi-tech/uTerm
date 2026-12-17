#include "RDMAShmSimulator.h"

#if defined(DEBUG) || defined(UTERM_ENABLE_FAKE_RDMA)

#include <ctype.h>
#include <errno.h>
#include <fcntl.h>
#include <mach/mach_time.h>
#include <pthread.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <unistd.h>

enum {
    SIM_FABRIC_MAGIC = 0x5552534DU, // 'URSM'
    SIM_FABRIC_VERSION = 1U,
    SIM_MAX_DEVS = 4,
    SIM_MAX_QPS = 64,
    SIM_MAX_QP_PER_DEV = 3,
    SIM_MAX_MR_BYTES = 0xfa0000U,   // 16,384,000 B (AppleThunderboltRDMA hardware limit)
    SIM_SQ_MAX_MTU_UNITS = 1023U,   // ringSize = 1024 x 4 KiB MTU => max 3 x 1 MiB (768 <= 1023), 4th -> ENOMEM
    SIM_RQ_CAP = 256,
    SIM_TX_CAP = 256,
    SIM_SMALL_BYTES = 4096,
    SIM_SMALL_SLOTS = 512,
    SIM_BIG_BYTES = 1024 * 1024,
    SIM_BIG_SLOTS = 32,
    SIM_LOCAL_RX_TICKETS = 512,
};

typedef struct {
    uint64_t wr_id;
    uint32_t len;
    uint32_t rx_ticket;
} ShmPostedRecv;

typedef struct {
    uint64_t wr_id;
    uint32_t rx_ticket;
    uint32_t sent_len;
    uint32_t posted_len;
    int32_t wc_status;
    uint8_t is_big;
    int32_t pool_idx;
    uint64_t deliver_at_ns;
} ShmArrivedDMA;

typedef struct {
    char name[32];
    int32_t index;
    int32_t qp_count;
    union ibv_gid gid;
    uint64_t tx_free_at_ns; // Physical wire serialization clock for this Thunderbolt port
} ShmDevice;

typedef struct {
    uint8_t in_use;
    pid_t owner_pid;
    int32_t dev_index;
    uint32_t qpn;
    int32_t state;
    uint32_t dest_qpn;
    union ibv_gid dgid;

    ShmPostedRecv rq[SIM_RQ_CAP];
    int32_t rq_head;
    int32_t rq_count;

    ShmArrivedDMA dma_q[SIM_RQ_CAP];
    int32_t dma_head;
    int32_t dma_count;
} ShmQP;

typedef struct {
    uint8_t in_use;
    pid_t dest_pid;
    uint8_t data[SIM_SMALL_BYTES];
} ShmSmallSlot;

typedef struct {
    uint8_t in_use;
    pid_t dest_pid;
    uint8_t data[SIM_BIG_BYTES];
} ShmBigSlot;

typedef struct {
    uint32_t magic;
    uint32_t version;
    pthread_mutex_t lock;

    _Atomic int active_devices;
    _Atomic int32_t link_gbps;
    _Atomic uint32_t base_latency_ns;
    _Atomic uint32_t jitter_ns;
    _Atomic int cut_link;
    _Atomic int corrupt_next_big_send;
    _Atomic int shorten_next_send_min_len;
    _Atomic int error_next_recv_min_len;
    _Atomic int violations;

    uint32_t next_qpn;
    ShmDevice devs[SIM_MAX_DEVS];
    ShmQP qps[SIM_MAX_QPS];
    ShmSmallSlot small_pool[SIM_SMALL_SLOTS];
    ShmBigSlot big_pool[SIM_BIG_SLOTS];
} ShmFabric;

// MARK: - Per-process local structures (never dereferenced across processes)

typedef struct SimMR {
    struct ibv_mr mr;
    int rx_outstanding;
    int tx_outstanding;
    bool deregistered;
    struct SimMR *next;
} SimMR;

typedef struct SimCQ {
    struct ibv_cq cq;
    struct ibv_wc *ring;
    int cap;
    int head;
    int count;
    struct SimCQ *next;
} SimCQ;

typedef struct {
    bool in_use;
    uint64_t wr_id;
    uint8_t *addr;
    uint32_t len;
    SimMR *mr;
} LocalRxTicket;

typedef struct {
    uint64_t wr_id;
    SimMR *mr;
    const uint8_t *src_addr;
    uint32_t orig_len;
    uint32_t wire_len;
    uint64_t canary_hash;
    uint32_t mtu_units;
    uint64_t complete_at_ns;
    bool signaled;
} LocalTxInflight;

typedef struct SimContext {
    struct ibv_context ctx;
    int dev_index;
} SimContext;

typedef struct SimQP {
    struct ibv_qp qp;
    int shm_slot;
    int dev_index;
    uint32_t sq_mtu_inflight;

    LocalRxTicket rx_tickets[SIM_LOCAL_RX_TICKETS];
    uint32_t rx_ticket_cursor;

    LocalTxInflight tx_q[SIM_TX_CAP];
    int tx_head;
    int tx_count;

    struct SimQP *next;
} SimQP;

static pthread_mutex_t g_local_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_dma_cond = PTHREAD_COND_INITIALIZER;
static pid_t g_local_pid = 0;
static ShmFabric *g_fab = NULL;
static int g_fab_fd = -1;
static char g_fab_path[256] = {0};

static struct ibv_device g_local_devs[SIM_MAX_DEVS];
static struct ibv_device *g_visible_dev_list[SIM_MAX_DEVS + 1];
static int g_visible_dev_count = 0;
static SimMR *g_local_mrs = NULL;
static SimCQ *g_local_cqs = NULL;
static SimQP *g_local_qps = NULL;
static uint32_t g_next_lkey = 1;

static bool g_dma_thread_started = false;
static bool g_dma_thread_stop = false;
static pthread_t g_dma_thread;

static mach_timebase_info_data_t g_sim_tb;
static pthread_once_t g_sim_tb_once = PTHREAD_ONCE_INIT;

static void init_sim_tb(void) {
    mach_timebase_info(&g_sim_tb);
    if (g_sim_tb.denom == 0) {
        g_sim_tb.numer = 1;
        g_sim_tb.denom = 1;
    }
}

static inline uint64_t sim_now_ns(void) {
    pthread_once(&g_sim_tb_once, init_sim_tb);
    return (uint64_t)((__uint128_t)mach_absolute_time() * g_sim_tb.numer / g_sim_tb.denom);
}

/// Fast 64-bit FNV-1a / Murmur-mixed checksum over every byte of [ptr, ptr + len) to catch in-flight TX mutations.
static uint64_t sim_hash64(const void *ptr, size_t len) {
    const uint8_t *p = (const uint8_t *)ptr;
    uint64_t h = 0xcbf29ce484222325ULL ^ (uint64_t)len;
    size_t words = len / 8;
    for (size_t i = 0; i < words; i++) {
        uint64_t w;
        memcpy(&w, p + i * 8, sizeof(w));
        w ^= w >> 33;
        w *= 0xff51afd7ed558ccdULL;
        h ^= w;
        h = (h << 27) | (h >> 37);
        h = h * 5ULL + 0x52dce729ULL;
    }
    for (size_t i = words * 8; i < len; i++) {
        h ^= (uint64_t)p[i];
        h *= 0x100000001b3ULL;
    }
    return h;
}

static bool devices_linked(int idx_a, int idx_b) {
    return (idx_a >= 0 && idx_a < SIM_MAX_DEVS && idx_b >= 0 && idx_b < SIM_MAX_DEVS) && ((idx_a ^ 1) == idx_b);
}

#if defined(DEBUG)
static const char *const kDebugEnableFile = "/tmp/uterm-fake-rdma.enable";

static bool debug_enable_file_valid(struct stat *out_st) {
    struct stat st;
    if (lstat(kDebugEnableFile, &st) != 0) return false;
    if (!S_ISREG(st.st_mode) || st.st_uid != getuid()) return false;
    if (out_st) *out_st = st;
    return true;
}
#endif

bool uterm_rdma_sim_is_enabled(void) {
    const char *env = getenv("UTERM_FAKE_RDMA");
    if (env && env[0] != '\0') {
        return strcmp(env, "0") != 0 && strcasecmp(env, "false") != 0 && strcasecmp(env, "off") != 0;
    }
#if defined(DEBUG)
    if (debug_enable_file_valid(NULL)) return true;
#endif
    return false;
}

static void resolve_shm_path(char out_path[256]) {
    const char *custom = getenv("UTERM_FAKE_RDMA_SHM");
    if (custom && custom[0] != '\0') {
        if (strncmp(custom, "/tmp/", 5) == 0) {
            snprintf(out_path, 256, "%s", custom);
            return;
        }
        char clean[96] = {0};
        size_t j = 0;
        for (size_t i = 0; custom[i] != '\0' && j + 1 < sizeof(clean); i++) {
            unsigned char c = (unsigned char)custom[i];
            clean[j++] = (isalnum(c) || c == '_' || c == '-') ? (char)c : '_';
        }
        snprintf(out_path, 256, "/tmp/uterm_rdma_sim_%u_%s.shm", (unsigned)getuid(), clean);
        return;
    }
    snprintf(out_path, 256, "/tmp/uterm_rdma_sim_%u.shm", (unsigned)getuid());
}

static void parse_initial_defaults(int *out_active, int32_t *out_gbps, uint32_t *out_base_ns, uint32_t *out_jitter_ns) {
    int active = 2;
    int32_t gbps = 80;
    uint32_t base_ns = 2500;
    uint32_t jitter_ns = 15000;

#if defined(DEBUG)
    if (debug_enable_file_valid(NULL)) {
        int fd = open(kDebugEnableFile, O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
        if (fd >= 0) {
            char buf[256] = {0};
            ssize_t n = read(fd, buf, sizeof(buf) - 1);
            close(fd);
            if (n > 0) {
                char *save = NULL;
                for (char *tok = strtok_r(buf, " \t\r\n,", &save); tok; tok = strtok_r(NULL, " \t\r\n,", &save)) {
                    if (strncmp(tok, "gbps=", 5) == 0) gbps = (int32_t)atoi(tok + 5);
                    else if (strncmp(tok, "ports=", 6) == 0) active = atoi(tok + 6);
                    else if (strncmp(tok, "jitter_us=", 10) == 0) jitter_ns = (uint32_t)atoi(tok + 10) * 1000U;
                    else if (strncmp(tok, "base_us=", 8) == 0) base_ns = (uint32_t)atoi(tok + 8) * 1000U;
                }
            }
        }
    }
#endif

    const char *e_ports = getenv("UTERM_FAKE_RDMA_PORTS");
    if (e_ports && e_ports[0]) active = atoi(e_ports);
    const char *e_gbps = getenv("UTERM_FAKE_RDMA_GBPS");
    if (e_gbps && e_gbps[0]) gbps = (int32_t)atoi(e_gbps);
    const char *e_jit = getenv("UTERM_FAKE_RDMA_JITTER_US");
    if (e_jit && e_jit[0]) jitter_ns = (uint32_t)atoi(e_jit) * 1000U;
    const char *e_base = getenv("UTERM_FAKE_RDMA_BASE_US");
    if (e_base && e_base[0]) base_ns = (uint32_t)atoi(e_base) * 1000U;

    if (active < 0) active = 0;
    if (active > SIM_MAX_DEVS) active = SIM_MAX_DEVS;
    if (gbps <= 0) gbps = 80;
    if (gbps > 1000) gbps = 1000;
    *out_active = active;
    *out_gbps = gbps;
    *out_base_ns = base_ns;
    *out_jitter_ns = jitter_ns;
}

static void init_fabric_contents(ShmFabric *fab, bool init_mutex, int active_devices, int32_t link_gbps,
                                 uint32_t base_latency_ns, uint32_t jitter_ns) {
    if (init_mutex) {
        memset(fab, 0, sizeof(*fab));
        pthread_mutexattr_t ma;
        pthread_mutexattr_init(&ma);
        pthread_mutexattr_setpshared(&ma, PTHREAD_PROCESS_SHARED);
        pthread_mutex_init(&fab->lock, &ma);
        pthread_mutexattr_destroy(&ma);
    } else {
        pthread_mutex_lock(&fab->lock);
        fab->next_qpn = 0;
        memset(fab->devs, 0, sizeof(fab->devs));
        memset(fab->qps, 0, sizeof(fab->qps));
        memset(fab->small_pool, 0, sizeof(fab->small_pool));
        memset(fab->big_pool, 0, sizeof(fab->big_pool));
    }

    fab->next_qpn = 0x200U;
    for (int i = 0; i < SIM_MAX_DEVS; i++) {
        ShmDevice *d = &fab->devs[i];
        d->index = i;
        d->qp_count = 0;
        d->tx_free_at_ns = 0;
        snprintf(d->name, sizeof(d->name), "rdma_sim%d", i);
        for (int b = 0; b < 16; b++) {
            d->gid.raw[b] = (uint8_t)(0xB0 + i * 16 + b);
        }
    }
    atomic_store(&fab->active_devices, active_devices);
    atomic_store(&fab->link_gbps, link_gbps > 0 ? link_gbps : 80);
    atomic_store(&fab->base_latency_ns, base_latency_ns);
    atomic_store(&fab->jitter_ns, jitter_ns);
    atomic_store(&fab->cut_link, 0);
    atomic_store(&fab->corrupt_next_big_send, 0);
    atomic_store(&fab->shorten_next_send_min_len, 0);
    atomic_store(&fab->error_next_recv_min_len, 0);
    atomic_store(&fab->violations, 0);

    if (init_mutex) {
        fab->version = SIM_FABRIC_VERSION;
        atomic_thread_fence(memory_order_seq_cst);
        fab->magic = SIM_FABRIC_MAGIC;
    } else {
        pthread_mutex_unlock(&fab->lock);
    }
}

static void *sim_dma_worker_main(void *arg);

/// Ensures g_fab is mapped and per-process state matches getpid() (fork-safe).
/// Caller MUST hold g_local_lock.
static ShmFabric *ensure_fabric_locked(void) {
    pid_t me = getpid();
    char want_path[256];
    resolve_shm_path(want_path);

    if (g_local_pid != me) {
        // First call in this process or child after fork(): reset inherited pointers/threads cleanly.
        g_local_pid = me;
        g_local_mrs = NULL;
        g_local_cqs = NULL;
        g_local_qps = NULL;
        g_dma_thread_started = false;
        g_dma_thread_stop = false;
        pthread_cond_init(&g_dma_cond, NULL);
    }

    if (g_fab && strcmp(g_fab_path, want_path) != 0) {
        munmap(g_fab, sizeof(ShmFabric));
        g_fab = NULL;
        if (g_fab_fd >= 0) {
            close(g_fab_fd);
            g_fab_fd = -1;
        }
    }

    if (!g_fab) {
        int fd = open(want_path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0600);
        if (fd < 0) return NULL;
        struct stat st;
        if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) || st.st_uid != getuid()) {
            close(fd);
            return NULL;
        }
        if (flock(fd, LOCK_EX) != 0) {
            close(fd);
            return NULL;
        }
        if (fstat(fd, &st) != 0) {
            flock(fd, LOCK_UN);
            close(fd);
            return NULL;
        }
        bool need_init = (st.st_size != (off_t)sizeof(ShmFabric));
        if (need_init) {
            if (ftruncate(fd, (off_t)sizeof(ShmFabric)) != 0) {
                flock(fd, LOCK_UN);
                close(fd);
                return NULL;
            }
        }
        void *mapped = mmap(NULL, sizeof(ShmFabric), PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
        if (mapped == MAP_FAILED) {
            flock(fd, LOCK_UN);
            close(fd);
            return NULL;
        }
        ShmFabric *fab = (ShmFabric *)mapped;
        if (need_init || fab->magic != SIM_FABRIC_MAGIC || fab->version != SIM_FABRIC_VERSION) {
            int active = 2;
            int32_t gbps = 80;
            uint32_t base_ns = 2500, jitter_ns = 15000;
            parse_initial_defaults(&active, &gbps, &base_ns, &jitter_ns);
            init_fabric_contents(fab, true, active, gbps, base_ns, jitter_ns);
        }
        flock(fd, LOCK_UN);
        g_fab = fab;
        g_fab_fd = fd;
        snprintf(g_fab_path, sizeof(g_fab_path), "%s", want_path);

        for (int i = 0; i < SIM_MAX_DEVS; i++) {
            memset(&g_local_devs[i], 0, sizeof(g_local_devs[i]));
            snprintf(g_local_devs[i].name, sizeof(g_local_devs[i].name), "rdma_sim%d", i);
        }
    }
    return g_fab;
}

static void free_bounce_slot_locked(ShmFabric *fab, uint8_t is_big, int32_t idx) {
    if (idx < 0) return;
    if (is_big) {
        if (idx < SIM_BIG_SLOTS) fab->big_pool[idx].in_use = 0;
    } else {
        if (idx < SIM_SMALL_SLOTS) fab->small_pool[idx].in_use = 0;
    }
}

static int alloc_bounce_slot_locked(ShmFabric *fab, bool is_big, pid_t dest_pid, uint8_t **out_ptr) {
    if (is_big) {
        for (int i = 0; i < SIM_BIG_SLOTS; i++) {
            if (!fab->big_pool[i].in_use) {
                fab->big_pool[i].in_use = 1;
                fab->big_pool[i].dest_pid = dest_pid;
                *out_ptr = fab->big_pool[i].data;
                return i;
            }
        }
    } else {
        for (int i = 0; i < SIM_SMALL_SLOTS; i++) {
            if (!fab->small_pool[i].in_use) {
                fab->small_pool[i].in_use = 1;
                fab->small_pool[i].dest_pid = dest_pid;
                *out_ptr = fab->small_pool[i].data;
                return i;
            }
        }
    }
    return -1;
}

/// Reclaims QPs & bounce buffers left behind by SIGKILLed peer processes.
/// Caller MUST hold fab->lock.
static void reap_dead_owners_locked(ShmFabric *fab) {
    pid_t me = getpid();
    for (int i = 0; i < SIM_MAX_QPS; i++) {
        ShmQP *sq = &fab->qps[i];
        if (!sq->in_use || sq->owner_pid == me || sq->owner_pid <= 0) continue;
        if (kill(sq->owner_pid, 0) == -1 && errno == ESRCH) {
            while (sq->dma_count > 0) {
                ShmArrivedDMA *d = &sq->dma_q[sq->dma_head];
                free_bounce_slot_locked(fab, d->is_big, d->pool_idx);
                sq->dma_head = (sq->dma_head + 1) % SIM_RQ_CAP;
                sq->dma_count--;
            }
            if (sq->dev_index >= 0 && sq->dev_index < SIM_MAX_DEVS && fab->devs[sq->dev_index].qp_count > 0) {
                fab->devs[sq->dev_index].qp_count--;
            }
            memset(sq, 0, sizeof(*sq));
        }
    }
    for (int i = 0; i < SIM_SMALL_SLOTS; i++) {
        pid_t p = fab->small_pool[i].dest_pid;
        if (fab->small_pool[i].in_use && p > 0 && p != me && kill(p, 0) == -1 && errno == ESRCH) {
            fab->small_pool[i].in_use = 0;
        }
    }
    for (int i = 0; i < SIM_BIG_SLOTS; i++) {
        pid_t p = fab->big_pool[i].dest_pid;
        if (fab->big_pool[i].in_use && p > 0 && p != me && kill(p, 0) == -1 && errno == ESRCH) {
            fab->big_pool[i].in_use = 0;
        }
    }
}

static void cq_push_local(SimCQ *cq, ShmFabric *fab, uint64_t wr_id, enum ibv_wc_status status,
                          uint32_t byte_len, enum ibv_wc_opcode op, uint32_t qpn) {
    if (!cq) return;
    if (cq->count == cq->cap) {
        if (fab) atomic_fetch_add(&fab->violations, 1);
        fprintf(stderr, "[rdma-sim] VIOLATION: CQ overflow (cap %d)\n", cq->cap);
        return;
    }
    struct ibv_wc *wc = &cq->ring[(cq->head + cq->count) % cq->cap];
    memset(wc, 0, sizeof(*wc));
    wc->wr_id = wr_id;
    wc->status = status;
    wc->byte_len = byte_len;
    wc->opcode = op;
    wc->qp_num = qpn;
    cq->count++;
}

static SimMR *find_local_mr(uint32_t lkey, const void *addr, uint32_t len) {
    for (SimMR *m = g_local_mrs; m; m = m->next) {
        if (m->deregistered || m->mr.lkey != lkey) continue;
        const uint8_t *base = (const uint8_t *)m->mr.addr;
        if ((const uint8_t *)addr >= base && (const uint8_t *)addr + len <= base + m->mr.length) {
            return m;
        }
        return NULL;
    }
    return NULL;
}

static ShmQP *find_shm_qp_by_num(ShmFabric *fab, uint32_t qpn) {
    for (int i = 0; i < SIM_MAX_QPS; i++) {
        if (fab->qps[i].in_use && fab->qps[i].qpn == qpn) return &fab->qps[i];
    }
    return NULL;
}

/// Flushes a local QP's pending RX tickets & arrived DMAs and posted RQ entries on transition to ERR.
/// Caller MUST hold BOTH g_local_lock AND fab->lock.
static void flush_qp_to_err_locked(ShmFabric *fab, SimQP *lqp, ShmQP *sqp, bool emit_flush_cqe) {
    // 1. Drain arrived / in-flight RX DMAs first (in posting order)
    while (sqp->dma_count > 0) {
        ShmArrivedDMA d = sqp->dma_q[sqp->dma_head];
        sqp->dma_head = (sqp->dma_head + 1) % SIM_RQ_CAP;
        sqp->dma_count--;
        free_bounce_slot_locked(fab, d.is_big, d.pool_idx);
        if (d.rx_ticket < SIM_LOCAL_RX_TICKETS && lqp->rx_tickets[d.rx_ticket].in_use) {
            LocalRxTicket *tk = &lqp->rx_tickets[d.rx_ticket];
            if (tk->mr && tk->mr->rx_outstanding > 0) tk->mr->rx_outstanding--;
            tk->in_use = false;
        }
        if (emit_flush_cqe) {
            cq_push_local((SimCQ *)lqp->qp.recv_cq, fab, d.wr_id, IBV_WC_WR_FLUSH_ERR, 0, IBV_WC_RECV, lqp->qp.qp_num);
        }
    }
    // 2. Drain unconsumed RQ entries
    while (sqp->rq_count > 0) {
        ShmPostedRecv r = sqp->rq[sqp->rq_head];
        sqp->rq_head = (sqp->rq_head + 1) % SIM_RQ_CAP;
        sqp->rq_count--;
        if (r.rx_ticket < SIM_LOCAL_RX_TICKETS && lqp->rx_tickets[r.rx_ticket].in_use) {
            LocalRxTicket *tk = &lqp->rx_tickets[r.rx_ticket];
            if (tk->mr && tk->mr->rx_outstanding > 0) tk->mr->rx_outstanding--;
            tk->in_use = false;
        }
        if (emit_flush_cqe) {
            cq_push_local((SimCQ *)lqp->qp.recv_cq, fab, r.wr_id, IBV_WC_WR_FLUSH_ERR, 0, IBV_WC_RECV, lqp->qp.qp_num);
        }
    }
    // 3. Drain in-flight TX entries
    while (lqp->tx_count > 0) {
        LocalTxInflight tx = lqp->tx_q[lqp->tx_head];
        lqp->tx_head = (lqp->tx_head + 1) % SIM_TX_CAP;
        lqp->tx_count--;
        if (lqp->sq_mtu_inflight >= tx.mtu_units) lqp->sq_mtu_inflight -= tx.mtu_units;
        else lqp->sq_mtu_inflight = 0;
        if (tx.mr && tx.mr->tx_outstanding > 0) tx.mr->tx_outstanding--;
        if (emit_flush_cqe && tx.signaled) {
            cq_push_local((SimCQ *)lqp->qp.send_cq, fab, tx.wr_id, IBV_WC_WR_FLUSH_ERR, 0, IBV_WC_SEND, lqp->qp.qp_num);
        }
    }
}

/// Retires all local TX & RX DMA operations whose simulated wire completion timestamp <= now.
/// Returns the earliest future completion timestamp (> now), or 0 if no DMA is pending in this process.
/// Caller MUST hold g_local_lock (acquires fab->lock internally in strict order).
static uint64_t advance_local_dma_locked(ShmFabric *fab, uint64_t now) {
    if (!fab || !g_local_qps) return 0;
    uint64_t next_due = 0;

    pthread_mutex_lock(&fab->lock);
    for (SimQP *lqp = g_local_qps; lqp; lqp = lqp->next) {
        // 1. Complete matured TX DMAs & verify In-Flight Source Canary Hash
        while (lqp->tx_count > 0) {
            LocalTxInflight *tx = &lqp->tx_q[lqp->tx_head];
            if (tx->complete_at_ns > now) {
                if (next_due == 0 || tx->complete_at_ns < next_due) next_due = tx->complete_at_ns;
                break;
            }
            if (tx->mr && !tx->mr->deregistered) {
                uint64_t after_hash = sim_hash64(tx->src_addr, tx->orig_len);
                if (after_hash != tx->canary_hash) {
                    atomic_fetch_add(&fab->violations, 1);
                    fprintf(stderr,
                            "[rdma-sim] VIOLATION: TX MR buffer (%p, %u B) mutated while async DMA was still in flight!\n",
                            (const void *)tx->src_addr, tx->orig_len);
                }
            }
            if (tx->mr && tx->mr->tx_outstanding > 0) tx->mr->tx_outstanding--;
            if (lqp->sq_mtu_inflight >= tx->mtu_units) lqp->sq_mtu_inflight -= tx->mtu_units;
            else lqp->sq_mtu_inflight = 0;
            if (tx->signaled) {
                cq_push_local((SimCQ *)lqp->qp.send_cq, fab, tx->wr_id, IBV_WC_SUCCESS,
                              tx->wire_len, IBV_WC_SEND, lqp->qp.qp_num);
            }
            lqp->tx_head = (lqp->tx_head + 1) % SIM_TX_CAP;
            lqp->tx_count--;
        }

        // 2. Complete matured RX DMAs into local MR memory
        if (lqp->shm_slot < 0 || lqp->shm_slot >= SIM_MAX_QPS) continue;
        ShmQP *sqp = &fab->qps[lqp->shm_slot];
        if (!sqp->in_use || sqp->owner_pid != g_local_pid) continue;

        while (sqp->dma_count > 0) {
            ShmArrivedDMA *d = &sqp->dma_q[sqp->dma_head];
            if (d->deliver_at_ns > now) {
                if (next_due == 0 || d->deliver_at_ns < next_due) next_due = d->deliver_at_ns;
                break;
            }
            ShmArrivedDMA item = *d;
            sqp->dma_head = (sqp->dma_head + 1) % SIM_RQ_CAP;
            sqp->dma_count--;

            LocalRxTicket *tk = (item.rx_ticket < SIM_LOCAL_RX_TICKETS) ? &lqp->rx_tickets[item.rx_ticket] : NULL;
            if (!tk || !tk->in_use) {
                free_bounce_slot_locked(fab, item.is_big, item.pool_idx);
                continue;
            }
            SimMR *mr = tk->mr;
            uint8_t *dst = tk->addr;
            tk->in_use = false;
            if (mr && mr->rx_outstanding > 0) mr->rx_outstanding--;

            if (!mr || mr->deregistered) {
                atomic_fetch_add(&fab->violations, 1);
                fprintf(stderr, "[rdma-sim] VIOLATION: RX DMA landed on already-deregistered MR!\n");
                free_bounce_slot_locked(fab, item.is_big, item.pool_idx);
                continue;
            }

            if (item.wc_status == (int32_t)IBV_WC_LOC_LEN_ERR) {
                free_bounce_slot_locked(fab, item.is_big, item.pool_idx);
                cq_push_local((SimCQ *)lqp->qp.recv_cq, fab, item.wr_id, IBV_WC_LOC_LEN_ERR,
                              item.sent_len, IBV_WC_RECV, lqp->qp.qp_num);
                sqp->state = IBV_QPS_ERR;
                lqp->qp.state = IBV_QPS_ERR;
                flush_qp_to_err_locked(fab, lqp, sqp, true);
                break;
            } else if (item.wc_status != (int32_t)IBV_WC_SUCCESS) {
                free_bounce_slot_locked(fab, item.is_big, item.pool_idx);
                cq_push_local((SimCQ *)lqp->qp.recv_cq, fab, item.wr_id, (enum ibv_wc_status)item.wc_status,
                              item.sent_len, IBV_WC_RECV, lqp->qp.qp_num);
            } else {
                const uint8_t *src = item.is_big ? fab->big_pool[item.pool_idx].data
                                                 : fab->small_pool[item.pool_idx].data;
                memcpy(dst, src, item.sent_len);
                free_bounce_slot_locked(fab, item.is_big, item.pool_idx);
                cq_push_local((SimCQ *)lqp->qp.recv_cq, fab, item.wr_id, IBV_WC_SUCCESS,
                              item.sent_len, IBV_WC_RECV, lqp->qp.qp_num);
            }
        }
    }
    pthread_mutex_unlock(&fab->lock);
    return next_due;
}

static void *sim_dma_worker_main(void *arg) {
    (void)arg;
    pthread_mutex_lock(&g_local_lock);
    while (!g_dma_thread_stop) {
        ShmFabric *fab = g_fab;
        uint64_t now = sim_now_ns();
        uint64_t next_due = fab ? advance_local_dma_locked(fab, now) : 0;

        bool has_open_qps = (g_local_qps != NULL);
        uint64_t sleep_us = 0;
        if (next_due > now) {
            uint64_t diff_us = (next_due - now + 999ULL) / 1000ULL;
            sleep_us = diff_us < 250ULL ? diff_us : 250ULL;
            if (sleep_us == 0) sleep_us = 15ULL;
        } else if (has_open_qps) {
            // Check shared rx_dma_q periodically for cross-process arrivals while QPs are open.
            sleep_us = 200ULL;
        }

        if (sleep_us > 0) {
            struct timeval tv;
            gettimeofday(&tv, NULL);
            uint64_t total_us = (uint64_t)tv.tv_usec + sleep_us;
            struct timespec ts = {
                .tv_sec = tv.tv_sec + (time_t)(total_us / 1000000ULL),
                .tv_nsec = (long)((total_us % 1000000ULL) * 1000ULL),
            };
            pthread_cond_timedwait(&g_dma_cond, &g_local_lock, &ts);
        } else {
            // Zero open QPs in this process -> 0% idle CPU!
            pthread_cond_wait(&g_dma_cond, &g_local_lock);
        }
    }
    pthread_mutex_unlock(&g_local_lock);
    return NULL;
}

static void ensure_dma_worker_locked(void) {
    if (!g_dma_thread_started) {
        g_dma_thread_stop = false;
        if (pthread_create(&g_dma_thread, NULL, sim_dma_worker_main, NULL) == 0) {
            pthread_detach(g_dma_thread);
            g_dma_thread_started = true;
        }
    }
}

// MARK: - Data-plane ops (invoked via context->ops inline wrappers in <infiniband/verbs.h>)

static int sim_poll_cq(struct ibv_cq *ibcq, int num_entries, struct ibv_wc *wc) {
    if (!ibcq || num_entries <= 0 || !wc) return -EINVAL;
    SimCQ *cq = (SimCQ *)ibcq;
    pthread_mutex_lock(&g_local_lock);
    ShmFabric *fab = ensure_fabric_locked();
    if (fab) {
        (void)advance_local_dma_locked(fab, sim_now_ns());
    }
    int got = 0;
    while (got < num_entries && cq->count > 0) {
        wc[got++] = cq->ring[cq->head];
        cq->head = (cq->head + 1) % cq->cap;
        cq->count--;
    }
    pthread_mutex_unlock(&g_local_lock);
    return got;
}

static int sim_post_recv(struct ibv_qp *ibqp, struct ibv_recv_wr *wr, struct ibv_recv_wr **bad) {
    SimQP *lqp = (SimQP *)ibqp;
    pthread_mutex_lock(&g_local_lock);
    ShmFabric *fab = ensure_fabric_locked();
    if (!fab || lqp->shm_slot < 0 || lqp->shm_slot >= SIM_MAX_QPS) {
        if (bad) *bad = wr;
        pthread_mutex_unlock(&g_local_lock);
        return EINVAL;
    }

    pthread_mutex_lock(&fab->lock);
    ShmQP *sqp = &fab->qps[lqp->shm_slot];
    for (; wr; wr = wr->next) {
        if (wr->num_sge != 1 || wr->sg_list[0].length > SIM_BIG_BYTES || sqp->rq_count >= SIM_RQ_CAP) {
            if (bad) *bad = wr;
            pthread_mutex_unlock(&fab->lock);
            pthread_mutex_unlock(&g_local_lock);
            return ENOMEM;
        }
        uint8_t *dst = (uint8_t *)(uintptr_t)wr->sg_list[0].addr;
        uint32_t len = wr->sg_list[0].length;
        SimMR *mr = find_local_mr(wr->sg_list[0].lkey, dst, len);
        if (!mr) {
            if (bad) *bad = wr;
            pthread_mutex_unlock(&fab->lock);
            pthread_mutex_unlock(&g_local_lock);
            return EINVAL;
        }
        if (sqp->state == IBV_QPS_ERR || lqp->qp.state == IBV_QPS_ERR) {
            cq_push_local((SimCQ *)lqp->qp.recv_cq, fab, wr->wr_id, IBV_WC_WR_FLUSH_ERR, 0,
                          IBV_WC_RECV, lqp->qp.qp_num);
            continue;
        }
        int ticket = -1;
        for (uint32_t step = 0; step < SIM_LOCAL_RX_TICKETS; step++) {
            uint32_t cand = (lqp->rx_ticket_cursor + step) % SIM_LOCAL_RX_TICKETS;
            if (!lqp->rx_tickets[cand].in_use) {
                ticket = (int)cand;
                lqp->rx_ticket_cursor = (cand + 1) % SIM_LOCAL_RX_TICKETS;
                break;
            }
        }
        if (ticket < 0) {
            if (bad) *bad = wr;
            pthread_mutex_unlock(&fab->lock);
            pthread_mutex_unlock(&g_local_lock);
            return ENOMEM;
        }
        lqp->rx_tickets[ticket] = (LocalRxTicket){
            .in_use = true,
            .wr_id = wr->wr_id,
            .addr = dst,
            .len = len,
            .mr = mr,
        };
        mr->rx_outstanding++;

        ShmPostedRecv *slot = &sqp->rq[(sqp->rq_head + sqp->rq_count) % SIM_RQ_CAP];
        slot->wr_id = wr->wr_id;
        slot->len = len;
        slot->rx_ticket = (uint32_t)ticket;
        sqp->rq_count++;
    }
    pthread_mutex_unlock(&fab->lock);
    pthread_cond_signal(&g_dma_cond);
    pthread_mutex_unlock(&g_local_lock);
    return 0;
}

static int sim_post_send(struct ibv_qp *ibqp, struct ibv_send_wr *wr, struct ibv_send_wr **bad) {
    SimQP *lqp = (SimQP *)ibqp;
    pthread_mutex_lock(&g_local_lock);
    ShmFabric *fab = ensure_fabric_locked();
    if (!fab || lqp->shm_slot < 0 || lqp->shm_slot >= SIM_MAX_QPS) {
        if (bad) *bad = wr;
        pthread_mutex_unlock(&g_local_lock);
        return EINVAL;
    }

    // Opportunistically retire already-completed TX WQEs so ring accounting reflects current time.
    uint64_t now = sim_now_ns();
    (void)advance_local_dma_locked(fab, now);

    pthread_mutex_lock(&fab->lock);
    ShmQP *sqp = &fab->qps[lqp->shm_slot];
    for (; wr; wr = wr->next) {
        if (wr->num_sge != 1) {
            if (bad) *bad = wr;
            pthread_mutex_unlock(&fab->lock);
            pthread_mutex_unlock(&g_local_lock);
            return EINVAL;
        }
        const uint8_t *src = (const uint8_t *)(uintptr_t)wr->sg_list[0].addr;
        uint32_t orig_len = wr->sg_list[0].length;
        if (orig_len > SIM_BIG_BYTES) {
            if (bad) *bad = wr;
            pthread_mutex_unlock(&fab->lock);
            pthread_mutex_unlock(&g_local_lock);
            return EINVAL;
        }
        SimMR *mr = find_local_mr(wr->sg_list[0].lkey, src, orig_len);
        if (!mr) {
            if (bad) *bad = wr;
            pthread_mutex_unlock(&fab->lock);
            pthread_mutex_unlock(&g_local_lock);
            return EINVAL;
        }
        if (sqp->state != IBV_QPS_RTS || lqp->qp.state != IBV_QPS_RTS) {
            cq_push_local((SimCQ *)lqp->qp.send_cq, fab, wr->wr_id, IBV_WC_WR_FLUSH_ERR, 0,
                          IBV_WC_SEND, lqp->qp.qp_num);
            continue;
        }
        uint32_t mtu_units = (orig_len + 4095U) / 4096U;
        if (mtu_units == 0) mtu_units = 1;
        if (lqp->tx_count >= SIM_TX_CAP || lqp->sq_mtu_inflight + mtu_units > SIM_SQ_MAX_MTU_UNITS) {
            if (bad) *bad = wr;
            pthread_mutex_unlock(&fab->lock);
            pthread_mutex_unlock(&g_local_lock);
            return ENOMEM;
        }

        uint64_t canary = sim_hash64(src, orig_len);
        uint32_t wire_len = orig_len;
        int shorten = atomic_load(&fab->shorten_next_send_min_len);
        if (shorten > 0 && wire_len >= (uint32_t)shorten && wire_len > 16) {
            atomic_store(&fab->shorten_next_send_min_len, 0);
            wire_len -= 16;
        }

        // Physical link serialization on this Thunderbolt port
        now = sim_now_ns();
        int32_t gbps = atomic_load(&fab->link_gbps);
        if (gbps <= 0) gbps = 80;
        uint64_t wire_ns = ((uint64_t)wire_len * 8ULL) / (uint64_t)gbps;
        if (wire_ns < 500ULL) wire_ns = 500ULL;

        ShmDevice *sdev = &fab->devs[lqp->dev_index];
        uint64_t tx_start_ns = now > sdev->tx_free_at_ns ? now : sdev->tx_free_at_ns;
        uint64_t tx_done_ns = tx_start_ns + wire_ns;
        sdev->tx_free_at_ns = tx_done_ns;

        uint32_t base_lat = atomic_load(&fab->base_latency_ns);
        uint32_t jmax = atomic_load(&fab->jitter_ns);
        uint64_t jitter = jmax > 0 ? (uint64_t)arc4random_uniform(jmax + 1U) : 0ULL;
        uint64_t rx_deliver_ns = tx_done_ns + (uint64_t)base_lat + jitter;

        ShmQP *peer = find_shm_qp_by_num(fab, sqp->dest_qpn);
        bool deliver = !atomic_load(&fab->cut_link) && peer &&
                       devices_linked(sqp->dev_index, peer->dev_index) &&
                       memcmp(&fab->devs[peer->dev_index].gid, &sqp->dgid, sizeof(sqp->dgid)) == 0 &&
                       (peer->state == IBV_QPS_RTR || peer->state == IBV_QPS_RTS) &&
                       peer->rq_count > 0 && peer->dma_count < SIM_RQ_CAP;

        if (deliver) {
            ShmPostedRecv r = peer->rq[peer->rq_head];
            peer->rq_head = (peer->rq_head + 1) % SIM_RQ_CAP;
            peer->rq_count--;

            int err_min = atomic_load(&fab->error_next_recv_min_len);
            ShmArrivedDMA *arr = &peer->dma_q[(peer->dma_head + peer->dma_count) % SIM_RQ_CAP];
            memset(arr, 0, sizeof(*arr));
            arr->wr_id = r.wr_id;
            arr->rx_ticket = r.rx_ticket;
            arr->sent_len = wire_len;
            arr->posted_len = r.len;
            arr->pool_idx = -1;
            arr->deliver_at_ns = rx_deliver_ns;

            if (r.len != wire_len) {
                arr->wc_status = (int32_t)IBV_WC_LOC_LEN_ERR;
                peer->dma_count++;
            } else if (err_min > 0 && wire_len >= (uint32_t)err_min) {
                atomic_store(&fab->error_next_recv_min_len, 0);
                arr->wc_status = (int32_t)IBV_WC_REM_ACCESS_ERR;
                peer->dma_count++;
            } else {
                bool is_big = (wire_len > SIM_SMALL_BYTES);
                uint8_t *bounce = NULL;
                int pidx = alloc_bounce_slot_locked(fab, is_big, peer->owner_pid, &bounce);
                if (pidx >= 0) {
                    memcpy(bounce, src, wire_len);
                    if (wire_len >= 1024 * 1024 && atomic_exchange(&fab->corrupt_next_big_send, 0)) {
                        bounce[wire_len / 3] ^= 0x5A;
                    }
                    arr->wc_status = (int32_t)IBV_WC_SUCCESS;
                    arr->is_big = is_big ? 1 : 0;
                    arr->pool_idx = pidx;
                    peer->dma_count++;
                }
                // If bounce pool exhausted under extreme flood, UC semantics allow silent packet drop
                // while local TX still completes cleanly.
            }
        }

        LocalTxInflight *tx = &lqp->tx_q[(lqp->tx_head + lqp->tx_count) % SIM_TX_CAP];
        tx->wr_id = wr->wr_id;
        tx->mr = mr;
        tx->src_addr = src;
        tx->orig_len = orig_len;
        tx->wire_len = wire_len;
        tx->canary_hash = canary;
        tx->mtu_units = mtu_units;
        tx->complete_at_ns = tx_done_ns;
        tx->signaled = (wr->send_flags & IBV_SEND_SIGNALED) != 0;
        lqp->tx_count++;
        lqp->sq_mtu_inflight += mtu_units;
        mr->tx_outstanding++;
    }
    pthread_mutex_unlock(&fab->lock);
    pthread_cond_signal(&g_dma_cond);
    pthread_mutex_unlock(&g_local_lock);
    return 0;
}

// MARK: - Control-plane verbs

struct ibv_device **uterm_rdma_sim_get_device_list(int *num_devices) {
    pthread_mutex_lock(&g_local_lock);
    ShmFabric *fab = ensure_fabric_locked();
    if (!fab) {
        pthread_mutex_unlock(&g_local_lock);
        if (num_devices) *num_devices = 0;
        return NULL;
    }

    int node_filter = -1;
    const char *e_node = getenv("UTERM_FAKE_RDMA_NODE");
    if (e_node && (strcmp(e_node, "0") == 0 || strcmp(e_node, "1") == 0)) {
        node_filter = atoi(e_node);
    }

    g_visible_dev_count = 0;
    for (int i = 0; i < SIM_MAX_DEVS; i++) {
        if (node_filter >= 0 && (i & 1) != node_filter) continue;
        g_visible_dev_list[g_visible_dev_count++] = &g_local_devs[i];
    }
    g_visible_dev_list[g_visible_dev_count] = NULL;
    if (num_devices) *num_devices = g_visible_dev_count;
    pthread_mutex_unlock(&g_local_lock);
    return g_visible_dev_list;
}

void uterm_rdma_sim_free_device_list(struct ibv_device **list) {
    (void)list;
}

const char *uterm_rdma_sim_get_device_name(struct ibv_device *device) {
    return device ? device->name : NULL;
}

struct ibv_context *uterm_rdma_sim_open_device(struct ibv_device *device) {
    if (!device) return NULL;
    pthread_mutex_lock(&g_local_lock);
    ShmFabric *fab = ensure_fabric_locked();
    int dev_idx = -1;
    for (int i = 0; i < SIM_MAX_DEVS; i++) {
        if (&g_local_devs[i] == device || strcmp(g_local_devs[i].name, device->name) == 0) {
            dev_idx = i;
            break;
        }
    }
    if (!fab || dev_idx < 0) {
        pthread_mutex_unlock(&g_local_lock);
        errno = ENODEV;
        return NULL;
    }
    ensure_dma_worker_locked();
    pthread_mutex_unlock(&g_local_lock);

    SimContext *c = calloc(1, sizeof(*c));
    if (!c) {
        errno = ENOMEM;
        return NULL;
    }
    c->dev_index = dev_idx;
    c->ctx.device = &g_local_devs[dev_idx];
    c->ctx.ops.poll_cq = sim_poll_cq;
    c->ctx.ops.post_send = sim_post_send;
    c->ctx.ops.post_recv = sim_post_recv;
    return &c->ctx;
}

int uterm_rdma_sim_close_device(struct ibv_context *context) {
    free(context);
    return 0;
}

int uterm_rdma_sim_query_device(struct ibv_context *context, struct ibv_device_attr *attr) {
    if (!context || !attr) return EINVAL;
    memset(attr, 0, sizeof(*attr));
    attr->max_mr_size = SIM_MAX_MR_BYTES;
    attr->max_qp = SIM_MAX_QP_PER_DEV;
    return 0;
}

int uterm_rdma_sim_query_port(struct ibv_context *context, uint8_t port_num, struct ibv_port_attr *attr) {
    (void)port_num;
    if (!context || !attr) return EINVAL;
    memset(attr, 0, sizeof(*attr));
    SimContext *sc = (SimContext *)context;
    pthread_mutex_lock(&g_local_lock);
    ShmFabric *fab = ensure_fabric_locked();
    int active = fab ? atomic_load(&fab->active_devices) : 0;
    int32_t gbps = fab ? atomic_load(&fab->link_gbps) : 80;
    pthread_mutex_unlock(&g_local_lock);

    attr->state = (sc->dev_index < active) ? IBV_PORT_ACTIVE : IBV_PORT_DOWN;
    attr->lid = 0;
    if (gbps >= 80) {
        attr->active_width = 4; // 8x
        attr->active_speed = 8; // 10 Gbps -> 80 Gbps
    } else if (gbps >= 40) {
        attr->active_width = 2; // 4x
        attr->active_speed = 8; // 10 Gbps -> 40 Gbps
    } else {
        attr->active_width = 1; // 1x
        attr->active_speed = 4; // 10 Gbps -> 10 Gbps
    }
    return 0;
}

int uterm_rdma_sim_query_gid(struct ibv_context *context, uint8_t port_num, int index, union ibv_gid *gid) {
    (void)port_num;
    if (!context || !gid || index != 0) return EINVAL;
    SimContext *sc = (SimContext *)context;
    pthread_mutex_lock(&g_local_lock);
    ShmFabric *fab = ensure_fabric_locked();
    if (!fab) {
        pthread_mutex_unlock(&g_local_lock);
        return ENODEV;
    }
    *gid = fab->devs[sc->dev_index].gid;
    pthread_mutex_unlock(&g_local_lock);
    return 0;
}

struct ibv_pd *uterm_rdma_sim_alloc_pd(struct ibv_context *context) {
    if (!context) return NULL;
    struct ibv_pd *pd = calloc(1, sizeof(*pd));
    if (!pd) {
        errno = ENOMEM;
        return NULL;
    }
    pd->context = context;
    return pd;
}

int uterm_rdma_sim_dealloc_pd(struct ibv_pd *pd) {
    free(pd);
    return 0;
}

struct ibv_mr *uterm_rdma_sim_reg_mr(struct ibv_pd *pd, void *addr, size_t length, int access) {
    (void)access;
    if (!pd || !addr || length == 0 || length > SIM_MAX_MR_BYTES) {
        errno = EINVAL;
        return NULL;
    }
    SimMR *m = calloc(1, sizeof(*m));
    if (!m) {
        errno = ENOMEM;
        return NULL;
    }
    pthread_mutex_lock(&g_local_lock);
    m->mr.context = pd->context;
    m->mr.pd = pd;
    m->mr.addr = addr;
    m->mr.length = length;
    m->mr.lkey = m->mr.rkey = g_next_lkey++;
    if (g_next_lkey == 0) g_next_lkey = 1;
    m->next = g_local_mrs;
    g_local_mrs = m;
    pthread_mutex_unlock(&g_local_lock);
    return &m->mr;
}

int uterm_rdma_sim_dereg_mr(struct ibv_mr *ibmr) {
    if (!ibmr) return EINVAL;
    SimMR *m = (SimMR *)ibmr;
    pthread_mutex_lock(&g_local_lock);
    ShmFabric *fab = ensure_fabric_locked();
    if (m->rx_outstanding > 0 || m->tx_outstanding > 0) {
        if (fab) atomic_fetch_add(&fab->violations, 1);
        fprintf(stderr,
                "[rdma-sim] VIOLATION: dereg_mr while %d RX and %d TX WQE(s) still reference it!\n",
                m->rx_outstanding, m->tx_outstanding);
    }
    m->deregistered = true;
    for (SimMR **pp = &g_local_mrs; *pp; pp = &(*pp)->next) {
        if (*pp == m) {
            *pp = m->next;
            break;
        }
    }
    pthread_mutex_unlock(&g_local_lock);
    free(m);
    return 0;
}

struct ibv_cq *uterm_rdma_sim_create_cq(struct ibv_context *context, int cqe, void *cq_context,
                                        struct ibv_comp_channel *channel, int comp_vector) {
    (void)cq_context;
    (void)channel;
    (void)comp_vector;
    if (!context || cqe <= 0) {
        errno = EINVAL;
        return NULL;
    }
    SimCQ *cq = calloc(1, sizeof(*cq));
    if (!cq) {
        errno = ENOMEM;
        return NULL;
    }
    cq->cq.context = context;
    cq->cq.cqe = cqe;
    cq->cap = cqe * 4 + 64;
    cq->ring = calloc((size_t)cq->cap, sizeof(struct ibv_wc));
    if (!cq->ring) {
        free(cq);
        errno = ENOMEM;
        return NULL;
    }
    pthread_mutex_lock(&g_local_lock);
    cq->next = g_local_cqs;
    g_local_cqs = cq;
    pthread_mutex_unlock(&g_local_lock);
    return &cq->cq;
}

int uterm_rdma_sim_destroy_cq(struct ibv_cq *ibcq) {
    if (!ibcq) return EINVAL;
    SimCQ *cq = (SimCQ *)ibcq;
    pthread_mutex_lock(&g_local_lock);
    for (SimCQ **pp = &g_local_cqs; *pp; pp = &(*pp)->next) {
        if (*pp == cq) {
            *pp = cq->next;
            break;
        }
    }
    pthread_mutex_unlock(&g_local_lock);
    free(cq->ring);
    free(cq);
    return 0;
}

struct ibv_qp *uterm_rdma_sim_create_qp(struct ibv_pd *pd, struct ibv_qp_init_attr *attr) {
    if (!pd || !attr) {
        errno = EINVAL;
        return NULL;
    }
    if (attr->qp_type != IBV_QPT_UC) {
        // AppleThunderboltRDMA returns EOPNOTSUPP for RC/UD QPs.
        errno = EOPNOTSUPP;
        return NULL;
    }
    SimContext *sc = (SimContext *)pd->context;
    pthread_mutex_lock(&g_local_lock);
    ShmFabric *fab = ensure_fabric_locked();
    if (!fab) {
        pthread_mutex_unlock(&g_local_lock);
        errno = ENODEV;
        return NULL;
    }

    pthread_mutex_lock(&fab->lock);
    reap_dead_owners_locked(fab);

    int slot = -1;
    for (int i = 0; i < SIM_MAX_QPS; i++) {
        if (!fab->qps[i].in_use) {
            slot = i;
            break;
        }
    }
    if (fab->devs[sc->dev_index].qp_count >= SIM_MAX_QP_PER_DEV || slot < 0) {
        pthread_mutex_unlock(&fab->lock);
        pthread_mutex_unlock(&g_local_lock);
        errno = ENOMEM;
        return NULL;
    }

    SimQP *lqp = calloc(1, sizeof(*lqp));
    if (!lqp) {
        pthread_mutex_unlock(&fab->lock);
        pthread_mutex_unlock(&g_local_lock);
        errno = ENOMEM;
        return NULL;
    }

    ShmQP *sqp = &fab->qps[slot];
    memset(sqp, 0, sizeof(*sqp));
    sqp->in_use = 1;
    sqp->owner_pid = g_local_pid;
    sqp->dev_index = sc->dev_index;
    sqp->qpn = fab->next_qpn++;
    if (fab->next_qpn > 0xFFFF00U) fab->next_qpn = 0x200U;
    sqp->state = IBV_QPS_RESET;
    fab->devs[sc->dev_index].qp_count++;

    lqp->shm_slot = slot;
    lqp->dev_index = sc->dev_index;
    lqp->qp.context = pd->context;
    lqp->qp.pd = pd;
    lqp->qp.send_cq = attr->send_cq;
    lqp->qp.recv_cq = attr->recv_cq;
    lqp->qp.qp_type = attr->qp_type;
    lqp->qp.qp_num = sqp->qpn;
    lqp->qp.state = IBV_QPS_RESET;
    lqp->next = g_local_qps;
    g_local_qps = lqp;

    pthread_mutex_unlock(&fab->lock);
    ensure_dma_worker_locked();
    pthread_cond_signal(&g_dma_cond);
    pthread_mutex_unlock(&g_local_lock);
    return &lqp->qp;
}

int uterm_rdma_sim_modify_qp(struct ibv_qp *ibqp, struct ibv_qp_attr *attr, int mask) {
    if (!ibqp || !attr) return EINVAL;
    SimQP *lqp = (SimQP *)ibqp;
    pthread_mutex_lock(&g_local_lock);
    ShmFabric *fab = ensure_fabric_locked();
    if (!fab || lqp->shm_slot < 0 || lqp->shm_slot >= SIM_MAX_QPS) {
        pthread_mutex_unlock(&g_local_lock);
        return EINVAL;
    }
    pthread_mutex_lock(&fab->lock);
    ShmQP *sqp = &fab->qps[lqp->shm_slot];
    if (mask & IBV_QP_DEST_QPN) sqp->dest_qpn = attr->dest_qp_num;
    if (mask & IBV_QP_AV) sqp->dgid = attr->ah_attr.grh.dgid;
    if (mask & IBV_QP_STATE) {
        sqp->state = attr->qp_state;
        lqp->qp.state = attr->qp_state;
        if (attr->qp_state == IBV_QPS_ERR) {
            flush_qp_to_err_locked(fab, lqp, sqp, true);
        }
    }
    pthread_mutex_unlock(&fab->lock);
    pthread_mutex_unlock(&g_local_lock);
    return 0;
}

int uterm_rdma_sim_destroy_qp(struct ibv_qp *ibqp) {
    if (!ibqp) return EINVAL;
    SimQP *lqp = (SimQP *)ibqp;
    pthread_mutex_lock(&g_local_lock);
    ShmFabric *fab = ensure_fabric_locked();
    if (fab && lqp->shm_slot >= 0 && lqp->shm_slot < SIM_MAX_QPS) {
        pthread_mutex_lock(&fab->lock);
        ShmQP *sqp = &fab->qps[lqp->shm_slot];
        if (sqp->in_use && sqp->owner_pid == g_local_pid) {
            flush_qp_to_err_locked(fab, lqp, sqp, false);
            if (fab->devs[sqp->dev_index].qp_count > 0) {
                fab->devs[sqp->dev_index].qp_count--;
            }
            memset(sqp, 0, sizeof(*sqp));
        }
        pthread_mutex_unlock(&fab->lock);
    }
    for (SimQP **pp = &g_local_qps; *pp; pp = &(*pp)->next) {
        if (*pp == lqp) {
            *pp = lqp->next;
            break;
        }
    }
    pthread_mutex_unlock(&g_local_lock);
    free(lqp);
    return 0;
}

// MARK: - Test & Fault-Injection Control API

int uterm_rdma_sim_reset(int active_devices, int32_t link_gbps, uint32_t base_latency_ns, uint32_t jitter_ns) {
    pthread_mutex_lock(&g_local_lock);
    ShmFabric *fab = ensure_fabric_locked();
    if (!fab) {
        pthread_mutex_unlock(&g_local_lock);
        return -EIO;
    }
    if (active_devices < 0) active_devices = 0;
    if (active_devices > SIM_MAX_DEVS) active_devices = SIM_MAX_DEVS;
    init_fabric_contents(fab, false, active_devices, link_gbps, base_latency_ns, jitter_ns);
    pthread_mutex_unlock(&g_local_lock);
    return 0;
}

void uterm_rdma_sim_set_cut_link(bool cut) {
    pthread_mutex_lock(&g_local_lock);
    ShmFabric *fab = ensure_fabric_locked();
    if (fab) atomic_store(&fab->cut_link, cut ? 1 : 0);
    pthread_mutex_unlock(&g_local_lock);
}

bool uterm_rdma_sim_is_link_cut(void) {
    pthread_mutex_lock(&g_local_lock);
    ShmFabric *fab = ensure_fabric_locked();
    bool cut = fab ? (atomic_load(&fab->cut_link) != 0) : false;
    pthread_mutex_unlock(&g_local_lock);
    return cut;
}

void uterm_rdma_sim_set_link_speed(int32_t link_gbps, uint32_t base_latency_ns, uint32_t jitter_ns) {
    pthread_mutex_lock(&g_local_lock);
    ShmFabric *fab = ensure_fabric_locked();
    if (fab) {
        atomic_store(&fab->link_gbps, link_gbps > 0 ? link_gbps : 80);
        atomic_store(&fab->base_latency_ns, base_latency_ns);
        atomic_store(&fab->jitter_ns, jitter_ns);
    }
    pthread_mutex_unlock(&g_local_lock);
}

void uterm_rdma_sim_inject_corrupt_next_big(void) {
    pthread_mutex_lock(&g_local_lock);
    ShmFabric *fab = ensure_fabric_locked();
    if (fab) atomic_store(&fab->corrupt_next_big_send, 1);
    pthread_mutex_unlock(&g_local_lock);
}

void uterm_rdma_sim_inject_shorten_next_send(uint32_t min_len) {
    pthread_mutex_lock(&g_local_lock);
    ShmFabric *fab = ensure_fabric_locked();
    if (fab) atomic_store(&fab->shorten_next_send_min_len, (int)min_len);
    pthread_mutex_unlock(&g_local_lock);
}

void uterm_rdma_sim_inject_error_next_recv(uint32_t min_len) {
    pthread_mutex_lock(&g_local_lock);
    ShmFabric *fab = ensure_fabric_locked();
    if (fab) atomic_store(&fab->error_next_recv_min_len, (int)min_len);
    pthread_mutex_unlock(&g_local_lock);
}

int uterm_rdma_sim_violations(void) {
    pthread_mutex_lock(&g_local_lock);
    ShmFabric *fab = ensure_fabric_locked();
    int v = fab ? atomic_load(&fab->violations) : 0;
    pthread_mutex_unlock(&g_local_lock);
    return v;
}

int uterm_rdma_sim_qp_count(int device_index) {
    if (device_index < 0 || device_index >= SIM_MAX_DEVS) return 0;
    pthread_mutex_lock(&g_local_lock);
    ShmFabric *fab = ensure_fabric_locked();
    int n = 0;
    if (fab) {
        pthread_mutex_lock(&fab->lock);
        reap_dead_owners_locked(fab);
        n = fab->devs[device_index].qp_count;
        pthread_mutex_unlock(&fab->lock);
    }
    pthread_mutex_unlock(&g_local_lock);
    return n;
}

int uterm_rdma_sim_live_mr_count(void) {
    pthread_mutex_lock(&g_local_lock);
    int n = 0;
    for (SimMR *m = g_local_mrs; m; m = m->next) {
        if (!m->deregistered) n++;
    }
    pthread_mutex_unlock(&g_local_lock);
    return n;
}

#endif // defined(DEBUG) || defined(UTERM_ENABLE_FAKE_RDMA)
