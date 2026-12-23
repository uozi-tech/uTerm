// 假的 verbs：在同一个进程里模拟两台 Mac 之间的雷电 RDMA（UC Send/Recv），给 RDMABridgeCore.c 的测试用。
//
// 模拟的是方案文档 §2.2 记下的 Apple 驱动约束，没实测过的行为按标准 verbs 语义来，下面逐条标明：
// - 只有 UC Send/Recv；对端没挂接收时消息直接丢（UC 语义）。
// - 收发长度必须相等；不等时接收端 QP 进错误态、给一个 IBV_WC_LOC_LEN_ERR（文档：underflow 会把 ring 置错误态）。
// - 每个设备最多 3 条 QP，第 4 条返回 ENOMEM（文档实测）。
// - 单个 MR 不超过 0xfa0000 字节（文档实测）。
// - QP 进 ERR 时把挂着的接收逐个以 IBV_WC_WR_FLUSH_ERR 冲出来（标准 verbs 语义；Apple 驱动未实测）。
// - 发送默认是同步拷贝：调 post_send 的那一刻就把字节写进对端挂好的缓冲（真硬件是异步 DMA）。
//   `fake_wire_gbps` 非 0 时改成异步：每个设备一条「线」，按给定线速把各 QP 的发送先来先走地排着送，性能探针用。
//
// 额外记账（测试断言用）：注销 MR 时还有接收挂在它上面 = 违规（真硬件上是 DMA 写进已经解除映射 / 释放的内存）。
#include "fake_verbs.h"

#include <errno.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

enum {
    FAKE_MAX_DEVS = 4,
    FAKE_MAX_QPS = 64,
    FAKE_RQ_CAP = 256,
    FAKE_MAX_QP_PER_DEV = 3,
    FAKE_MAX_MR_BYTES = 0xfa0000,
    FAKE_MR_SLOTS = 256,
    FAKE_WIRE_CAP = 1024,
};

_Atomic(void *) fake_doorbell_page;

static void ring_doorbell(void) {
    uint8_t *page = atomic_load(&fake_doorbell_page);
    if (page) atomic_store_explicit((_Atomic uint32_t *)(void *)(page + 8), 1, memory_order_relaxed);
}

struct FakeQP;

typedef struct {
    struct FakeQP *qp;
    uint64_t wr_id;
    uint8_t *src;
    uint32_t len;
    bool signaled;
} FakeTx;

typedef struct FakeDevice {
    struct ibv_device dev;
    int index;
    // 异步模式的线：排着的发送、正在送的那条（它的两头 QP 都不能拆）。
    FakeTx wire[FAKE_WIRE_CAP];
    int wire_head, wire_count;
    struct FakeQP *wire_from, *wire_to;
    bool wire_started;
    int qp_count;
    union ibv_gid gid;
    // MR 登记号：空闲的（栈）、在 QP 活着时注销过的。
    int free_slots[FAKE_MR_SLOTS];
    int free_slot_count;
    int next_slot;
    bool stale_slot[FAKE_MR_SLOTS];
} FakeDevice;

typedef struct FakeMR {
    struct ibv_mr mr;
    int slot;
    int outstanding;
    struct FakeMR *next;
} FakeMR;

typedef struct FakeCQ {
    struct ibv_cq cq;
    struct ibv_wc *ring;
    int cap;
    int head;
    _Atomic int count; // 空转轮询先不拿锁看一眼
} FakeCQ;

typedef struct {
    uint64_t wr_id;
    uint8_t *addr;
    uint32_t len;
    FakeMR *mr;
} FakeWQE;

typedef struct FakeQP {
    struct ibv_qp qp;
    FakeDevice *dev;
    FakeWQE rq[FAKE_RQ_CAP];
    int rq_head;
    int rq_count;
    uint32_t dest_qpn;
    union ibv_gid dgid;
} FakeQP;

static FakeDevice g_devs[FAKE_MAX_DEVS];
static struct ibv_device *g_dev_list[FAKE_MAX_DEVS + 1];
static int g_num_devs;
static FakeQP *g_qps[FAKE_MAX_QPS];
static FakeMR *g_mrs;
static uint32_t g_next_qpn = 0x100;
static uint32_t g_next_key = 1;
static pthread_mutex_t g_fab = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_wire_cond = PTHREAD_COND_INITIALIZER;
static pthread_once_t g_once = PTHREAD_ONCE_INIT;

_Atomic int fake_cut_link;
_Atomic int fake_corrupt_next_big_send;
_Atomic int fake_shorten_next_send_min_len;
_Atomic int fake_error_next_recv_min_len;
_Atomic int fake_violations;
_Atomic int fake_active_devices = 2;
_Atomic int fake_wire_gbps;
_Atomic unsigned long long fake_wire_cpu_ns;

static void init_fabric(void) {
    g_num_devs = FAKE_MAX_DEVS;
    for (int i = 0; i < FAKE_MAX_DEVS; i++) {
        FakeDevice *d = &g_devs[i];
        memset(d, 0, sizeof(*d));
        d->index = i;
        snprintf(d->dev.name, sizeof(d->dev.name), "rdma_fake%d", i);
        for (int b = 0; b < 16; b++) d->gid.raw[b] = (uint8_t)(0xA0 + i * 16 + b);
        g_dev_list[i] = &d->dev;
    }
    g_dev_list[FAKE_MAX_DEVS] = NULL;
}

/// 设备 0↔1 一根线，2↔3 一根线。
static bool devices_linked(const FakeDevice *a, const FakeDevice *b) {
    return (a->index ^ 1) == b->index;
}

static void cq_push(FakeCQ *cq, uint64_t wr_id, enum ibv_wc_status status, uint32_t byte_len, enum ibv_wc_opcode op,
                    uint32_t qpn) {
    if (!cq) return;
    if (cq->count == cq->cap) {
        atomic_fetch_add(&fake_violations, 1);
        fprintf(stderr, "[fake-verbs] CQ overflow (cap %d)\n", cq->cap);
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

static FakeMR *find_mr(uint32_t lkey, const void *addr, uint32_t len) {
    for (FakeMR *m = g_mrs; m; m = m->next) {
        if (m->mr.lkey != lkey) continue;
        const uint8_t *base = (const uint8_t *)m->mr.addr;
        if ((const uint8_t *)addr >= base && (const uint8_t *)addr + len <= base + m->mr.length) return m;
        return NULL;
    }
    return NULL;
}

static bool device_has_live_qp(const FakeDevice *dev) {
    for (int i = 0; i < FAKE_MAX_QPS; i++) {
        if (g_qps[i] && g_qps[i]->dev == dev && (g_qps[i]->qp.state == IBV_QPS_RTS || g_qps[i]->qp.state == IBV_QPS_RTR)) {
            return true;
        }
    }
    return false;
}

static FakeQP *find_qp(uint32_t qpn) {
    for (int i = 0; i < FAKE_MAX_QPS; i++) {
        if (g_qps[i] && g_qps[i]->qp.qp_num == qpn) return g_qps[i];
    }
    return NULL;
}

static void flush_rq(FakeQP *q) {
    while (q->rq_count > 0) {
        FakeWQE *w = &q->rq[q->rq_head];
        if (w->mr) w->mr->outstanding--;
        cq_push((FakeCQ *)q->qp.recv_cq, w->wr_id, IBV_WC_WR_FLUSH_ERR, 0, IBV_WC_RECV, q->qp.qp_num);
        q->rq_head = (q->rq_head + 1) % FAKE_RQ_CAP;
        q->rq_count--;
    }
}

static int fake_poll_cq(struct ibv_cq *ibcq, int n, struct ibv_wc *wc) {
    FakeCQ *cq = (FakeCQ *)ibcq;
    if (atomic_load_explicit(&cq->count, memory_order_acquire) == 0) return 0;
    pthread_mutex_lock(&g_fab);
    int got = 0;
    while (got < n && cq->count > 0) {
        wc[got++] = cq->ring[cq->head];
        cq->head = (cq->head + 1) % cq->cap;
        cq->count--;
    }
    pthread_mutex_unlock(&g_fab);
    return got;
}

static int fake_post_recv(struct ibv_qp *ibqp, struct ibv_recv_wr *wr, struct ibv_recv_wr **bad) {
    FakeQP *q = (FakeQP *)ibqp;
    pthread_mutex_lock(&g_fab);
    for (; wr; wr = wr->next) {
        if (wr->num_sge != 1 || q->rq_count == FAKE_RQ_CAP) {
            if (bad) *bad = wr;
            pthread_mutex_unlock(&g_fab);
            return ENOMEM;
        }
        FakeMR *mr = find_mr(wr->sg_list[0].lkey, (void *)(uintptr_t)wr->sg_list[0].addr, wr->sg_list[0].length);
        if (!mr) {
            if (bad) *bad = wr;
            pthread_mutex_unlock(&g_fab);
            return EINVAL;
        }
        if (q->qp.state == IBV_QPS_ERR) {
            cq_push((FakeCQ *)q->qp.recv_cq, wr->wr_id, IBV_WC_WR_FLUSH_ERR, 0, IBV_WC_RECV, q->qp.qp_num);
            continue;
        }
        FakeWQE *w = &q->rq[(q->rq_head + q->rq_count) % FAKE_RQ_CAP];
        w->wr_id = wr->wr_id;
        w->addr = (uint8_t *)(uintptr_t)wr->sg_list[0].addr;
        w->len = wr->sg_list[0].length;
        w->mr = mr;
        mr->outstanding++;
        q->rq_count++;
    }
    pthread_mutex_unlock(&g_fab);
    ring_doorbell();
    return 0;
}

static uint64_t wire_now(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }

/// 一个设备的发送方向：先来先走，一条送完（拷贝 + 等到线速该到的时刻）才送下一条。
static void *wire_main(void *arg) {
    FakeDevice *dev = arg;
    uint64_t free_at = 0;
    pthread_mutex_lock(&g_fab);
    for (;;) {
        while (dev->wire_count == 0) pthread_cond_wait(&g_wire_cond, &g_fab);
        uint64_t cpu0 = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID);
        FakeTx tx = dev->wire[dev->wire_head];
        dev->wire_head = (dev->wire_head + 1) % FAKE_WIRE_CAP;
        dev->wire_count--;
        FakeQP *peer = find_qp(tx.qp->dest_qpn);
        bool deliver = !atomic_load(&fake_cut_link) && peer && devices_linked(dev, peer->dev) &&
                       (peer->qp.state == IBV_QPS_RTR || peer->qp.state == IBV_QPS_RTS) && peer->rq_count > 0;
        FakeWQE w = {0};
        if (deliver) {
            w = peer->rq[peer->rq_head];
            peer->rq_head = (peer->rq_head + 1) % FAKE_RQ_CAP;
            peer->rq_count--;
        } else {
            peer = NULL;
        }
        dev->wire_from = tx.qp;
        dev->wire_to = peer;
        pthread_mutex_unlock(&g_fab);

        uint64_t now = wire_now();
        if (free_at < now) free_at = now;
        free_at += (uint64_t)tx.len * 8ULL / (uint64_t)(atomic_load(&fake_wire_gbps) > 0 ? atomic_load(&fake_wire_gbps) : 80);
        if (peer && w.len == tx.len) memcpy(w.addr, tx.src, tx.len);
        while (wire_now() < free_at) {}

        pthread_mutex_lock(&g_fab);
        if (peer) {
            if (w.mr) w.mr->outstanding--;
            if (w.len != tx.len) {
                cq_push((FakeCQ *)peer->qp.recv_cq, w.wr_id, IBV_WC_LOC_LEN_ERR, tx.len, IBV_WC_RECV, peer->qp.qp_num);
                peer->qp.state = IBV_QPS_ERR;
                flush_rq(peer);
            } else {
                cq_push((FakeCQ *)peer->qp.recv_cq, w.wr_id, IBV_WC_SUCCESS, tx.len, IBV_WC_RECV, peer->qp.qp_num);
            }
        }
        if (tx.signaled) {
            cq_push((FakeCQ *)tx.qp->qp.send_cq, tx.wr_id, IBV_WC_SUCCESS, tx.len, IBV_WC_SEND, tx.qp->qp.qp_num);
        }
        dev->wire_from = dev->wire_to = NULL;
        atomic_fetch_add(&fake_wire_cpu_ns, clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - cpu0);
        pthread_cond_broadcast(&g_wire_cond);
    }
    return NULL;
}

/// 拆 QP 之前：把它排着的发送扔掉，等正在送的那条送完。拿着 g_fab 调。
static void wire_quiesce(FakeQP *q) {
    FakeDevice *d = q->dev;
    int kept = 0;
    for (int i = 0; i < d->wire_count; i++) {
        FakeTx t = d->wire[(d->wire_head + i) % FAKE_WIRE_CAP];
        if (t.qp != q) d->wire[(d->wire_head + kept++) % FAKE_WIRE_CAP] = t;
    }
    d->wire_count = kept;
    for (int i = 0; i < FAKE_MAX_DEVS; i++) {
        while (g_devs[i].wire_from == q || g_devs[i].wire_to == q) pthread_cond_wait(&g_wire_cond, &g_fab);
    }
}

static int fake_post_send(struct ibv_qp *ibqp, struct ibv_send_wr *wr, struct ibv_send_wr **bad) {
    FakeQP *q = (FakeQP *)ibqp;
    pthread_mutex_lock(&g_fab);
    for (; wr; wr = wr->next) {
        uint8_t *src = (uint8_t *)(uintptr_t)wr->sg_list[0].addr;
        uint32_t len = wr->sg_list[0].length;
        if (wr->num_sge != 1 || !find_mr(wr->sg_list[0].lkey, src, len)) {
            if (bad) *bad = wr;
            pthread_mutex_unlock(&g_fab);
            return EINVAL;
        }
        if (q->qp.state != IBV_QPS_RTS) {
            cq_push((FakeCQ *)q->qp.send_cq, wr->wr_id, IBV_WC_WR_FLUSH_ERR, 0, IBV_WC_SEND, q->qp.qp_num);
            continue;
        }
        if (atomic_load(&fake_wire_gbps) > 0) {
            FakeDevice *d = q->dev;
            if (d->wire_count == FAKE_WIRE_CAP) {
                if (bad) *bad = wr;
                pthread_mutex_unlock(&g_fab);
                return ENOMEM;
            }
            if (!d->wire_started) {
                d->wire_started = true;
                pthread_t t;
                pthread_attr_t a;
                pthread_attr_init(&a);
                pthread_attr_setdetachstate(&a, PTHREAD_CREATE_DETACHED);
                pthread_attr_set_qos_class_np(&a, QOS_CLASS_USER_INTERACTIVE, 0);
                pthread_create(&t, &a, wire_main, d);
                pthread_attr_destroy(&a);
            }
            d->wire[(d->wire_head + d->wire_count++) % FAKE_WIRE_CAP] =
                (FakeTx){q, wr->wr_id, src, len, (wr->send_flags & IBV_SEND_SIGNALED) != 0};
            pthread_cond_broadcast(&g_wire_cond);
            continue;
        }
        int shorten = atomic_load(&fake_shorten_next_send_min_len);
        if (shorten > 0 && len >= (uint32_t)shorten) {
            atomic_store(&fake_shorten_next_send_min_len, 0);
            len -= 16;
        }
        FakeQP *peer = find_qp(q->dest_qpn);
        bool deliver = !atomic_load(&fake_cut_link) && peer && devices_linked(q->dev, peer->dev) &&
                       memcmp(&peer->dev->gid, &q->dgid, sizeof(q->dgid)) == 0 &&
                       (peer->qp.state == IBV_QPS_RTR || peer->qp.state == IBV_QPS_RTS) && peer->rq_count > 0;
        if (deliver) {
            FakeWQE w = peer->rq[peer->rq_head];
            peer->rq_head = (peer->rq_head + 1) % FAKE_RQ_CAP;
            peer->rq_count--;
            if (w.mr) w.mr->outstanding--;
            int err_min = atomic_load(&fake_error_next_recv_min_len);
            if (w.len != len) {
                // 文档：接收缓冲比发送长时驱动报 underflow 并把 ring 置错误态。
                cq_push((FakeCQ *)peer->qp.recv_cq, w.wr_id, IBV_WC_LOC_LEN_ERR, len, IBV_WC_RECV, peer->qp.qp_num);
                peer->qp.state = IBV_QPS_ERR;
                flush_rq(peer);
            } else if (err_min > 0 && len >= (uint32_t)err_min) {
                atomic_store(&fake_error_next_recv_min_len, 0);
                cq_push((FakeCQ *)peer->qp.recv_cq, w.wr_id, IBV_WC_REM_ACCESS_ERR, len, IBV_WC_RECV, peer->qp.qp_num);
            } else {
                memcpy(w.addr, src, len);
                if (len >= 1024 * 1024 && atomic_exchange(&fake_corrupt_next_big_send, 0)) {
                    w.addr[len / 3] ^= 0x5A;
                }
                cq_push((FakeCQ *)peer->qp.recv_cq, w.wr_id, IBV_WC_SUCCESS, len, IBV_WC_RECV, peer->qp.qp_num);
            }
        }
        if (wr->send_flags & IBV_SEND_SIGNALED) {
            cq_push((FakeCQ *)q->qp.send_cq, wr->wr_id, IBV_WC_SUCCESS, len, IBV_WC_SEND, q->qp.qp_num);
        }
    }
    pthread_mutex_unlock(&g_fab);
    ring_doorbell();
    return 0;
}

struct ibv_device **ibv_get_device_list(int *num_devices) {
    pthread_once(&g_once, init_fabric);
    if (num_devices) *num_devices = g_num_devs;
    return g_dev_list;
}

void ibv_free_device_list(struct ibv_device **list) { (void)list; }

const char *ibv_get_device_name(struct ibv_device *device) { return device ? device->name : NULL; }

typedef struct {
    struct ibv_context ctx;
    FakeDevice *dev;
} FakeContext;

struct ibv_context *ibv_open_device(struct ibv_device *device) {
    FakeContext *c = calloc(1, sizeof(*c));
    c->dev = (FakeDevice *)device;
    c->ctx.device = device;
    c->ctx.ops.poll_cq = fake_poll_cq;
    c->ctx.ops.post_send = fake_post_send;
    c->ctx.ops.post_recv = fake_post_recv;
    return &c->ctx;
}

int ibv_close_device(struct ibv_context *context) {
    free(context);
    return 0;
}

int ibv_query_device(struct ibv_context *context, struct ibv_device_attr *attr) {
    (void)context;
    memset(attr, 0, sizeof(*attr));
    attr->max_mr_size = FAKE_MAX_MR_BYTES;
    attr->max_qp = FAKE_MAX_QP_PER_DEV;
    return 0;
}

#undef ibv_query_port
int ibv_query_port(struct ibv_context *context, uint8_t port_num, struct _compat_ibv_port_attr *compat) {
    (void)port_num;
    // 调用方给的是完整的 ibv_port_attr（见 verbs.h 的 ___ibv_query_port）。
    struct ibv_port_attr *attr = (struct ibv_port_attr *)compat;
    FakeDevice *dev = ((FakeContext *)context)->dev;
    attr->state = dev->index < atomic_load(&fake_active_devices) ? IBV_PORT_ACTIVE : IBV_PORT_DOWN;
    attr->active_width = 4;  // 8x
    attr->active_speed = 8;  // 10 Gbps/lane → 80 Gbps
    attr->lid = 0;
    return 0;
}

int ibv_query_gid(struct ibv_context *context, uint8_t port_num, int index, union ibv_gid *gid) {
    (void)port_num;
    if (index != 0) return EINVAL;
    *gid = ((FakeContext *)context)->dev->gid;
    return 0;
}

struct ibv_pd *ibv_alloc_pd(struct ibv_context *context) {
    struct ibv_pd *pd = calloc(1, sizeof(*pd));
    pd->context = context;
    return pd;
}

int ibv_dealloc_pd(struct ibv_pd *pd) {
    free(pd);
    return 0;
}

#undef ibv_reg_mr
struct ibv_mr *ibv_reg_mr(struct ibv_pd *pd, void *addr, size_t length, int access) {
    (void)access;
    if (length == 0 || length > FAKE_MAX_MR_BYTES) {
        errno = EINVAL;
        return NULL;
    }
    FakeMR *m = calloc(1, sizeof(*m));
    pthread_mutex_lock(&g_fab);
    m->mr.context = pd->context;
    m->mr.pd = pd;
    m->mr.addr = addr;
    m->mr.length = length;
    m->mr.lkey = m->mr.rkey = g_next_key++;
    // 登记号：后释放的先重用（真驱动的 rkey 就是这样分的）。
    FakeDevice *dev = (FakeDevice *)pd->context->device;
    m->slot = dev->free_slot_count > 0 ? dev->free_slots[--dev->free_slot_count] : dev->next_slot++;
    if (m->slot < FAKE_MR_SLOTS && dev->stale_slot[m->slot] && device_has_live_qp(dev)) {
        // 2026-12-17 真机：通道活着时重用刚注销的登记号，硬件还按旧映射访问，内核随即把 QP 打成错误态。
        atomic_fetch_add(&fake_violations, 1);
        fprintf(stderr, "[fake-verbs] MR slot %d reused while a QP is live: kernel would kill the QP\n", m->slot);
    }
    m->next = g_mrs;
    g_mrs = m;
    pthread_mutex_unlock(&g_fab);
    return &m->mr;
}

int ibv_dereg_mr(struct ibv_mr *mr) {
    FakeMR *m = (FakeMR *)mr;
    pthread_mutex_lock(&g_fab);
    if (m->outstanding > 0) {
        atomic_fetch_add(&fake_violations, 1);
        fprintf(stderr, "[fake-verbs] dereg_mr with %d posted receive(s) still pointing into it\n", m->outstanding);
    }
    FakeDevice *dev = (FakeDevice *)mr->context->device;
    if (m->slot < FAKE_MR_SLOTS) {
        dev->stale_slot[m->slot] = device_has_live_qp(dev);
        if (dev->free_slot_count < FAKE_MR_SLOTS) dev->free_slots[dev->free_slot_count++] = m->slot;
    }
    for (FakeMR **pp = &g_mrs; *pp; pp = &(*pp)->next) {
        if (*pp == m) {
            *pp = m->next;
            break;
        }
    }
    pthread_mutex_unlock(&g_fab);
    free(m);
    return 0;
}

struct ibv_cq *ibv_create_cq(struct ibv_context *context, int cqe, void *cq_context, struct ibv_comp_channel *channel,
                             int comp_vector) {
    (void)cq_context;
    (void)channel;
    (void)comp_vector;
    FakeCQ *cq = calloc(1, sizeof(*cq));
    cq->cq.context = context;
    cq->cq.cqe = cqe;
    // 给足余量：真硬件的 CQ 溢出是致命错误，这里只想测上层的计数，不想被 CQ 大小卡住。
    cq->cap = cqe * 4 + 64;
    cq->ring = calloc((size_t)cq->cap, sizeof(struct ibv_wc));
    return &cq->cq;
}

int ibv_destroy_cq(struct ibv_cq *ibcq) {
    FakeCQ *cq = (FakeCQ *)ibcq;
    free(cq->ring);
    free(cq);
    return 0;
}

struct ibv_qp *ibv_create_qp(struct ibv_pd *pd, struct ibv_qp_init_attr *attr) {
    FakeDevice *dev = ((FakeContext *)pd->context)->dev;
    pthread_mutex_lock(&g_fab);
    int slot = -1;
    for (int i = 0; i < FAKE_MAX_QPS; i++) {
        if (!g_qps[i]) {
            slot = i;
            break;
        }
    }
    if (dev->qp_count >= FAKE_MAX_QP_PER_DEV || slot < 0) {
        pthread_mutex_unlock(&g_fab);
        errno = ENOMEM;
        return NULL;
    }
    FakeQP *q = calloc(1, sizeof(*q));
    q->dev = dev;
    q->qp.context = pd->context;
    q->qp.pd = pd;
    q->qp.send_cq = attr->send_cq;
    q->qp.recv_cq = attr->recv_cq;
    q->qp.qp_type = attr->qp_type;
    q->qp.qp_num = g_next_qpn++;
    q->qp.state = IBV_QPS_RESET;
    dev->qp_count++;
    g_qps[slot] = q;
    pthread_mutex_unlock(&g_fab);
    return &q->qp;
}

int ibv_modify_qp(struct ibv_qp *ibqp, struct ibv_qp_attr *attr, int mask) {
    FakeQP *q = (FakeQP *)ibqp;
    pthread_mutex_lock(&g_fab);
    if (mask & IBV_QP_DEST_QPN) q->dest_qpn = attr->dest_qp_num;
    if (mask & IBV_QP_AV) q->dgid = attr->ah_attr.grh.dgid;
    if (mask & IBV_QP_STATE) {
        q->qp.state = attr->qp_state;
        if (attr->qp_state == IBV_QPS_ERR) {
            wire_quiesce(q);
            flush_rq(q);
        }
    }
    pthread_mutex_unlock(&g_fab);
    return 0;
}

int ibv_destroy_qp(struct ibv_qp *ibqp) {
    FakeQP *q = (FakeQP *)ibqp;
    pthread_mutex_lock(&g_fab);
    wire_quiesce(q);
    // 销毁 QP 时驱动收回挂着的接收，不再往 MR 里写。
    while (q->rq_count > 0) {
        FakeWQE *w = &q->rq[q->rq_head];
        if (w->mr) w->mr->outstanding--;
        q->rq_head = (q->rq_head + 1) % FAKE_RQ_CAP;
        q->rq_count--;
    }
    for (int i = 0; i < FAKE_MAX_QPS; i++) {
        if (g_qps[i] == q) g_qps[i] = NULL;
    }
    q->dev->qp_count--;
    if (q->dev->qp_count == 0) memset(q->dev->stale_slot, 0, sizeof(q->dev->stale_slot)); // 旧映射随 QP 一起没了
    pthread_mutex_unlock(&g_fab);
    free(q);
    return 0;
}

int fake_qp_count(int device_index) {
    pthread_once(&g_once, init_fabric);
    pthread_mutex_lock(&g_fab);
    int n = g_devs[device_index].qp_count;
    pthread_mutex_unlock(&g_fab);
    return n;
}

int fake_live_mr_count(void) {
    pthread_mutex_lock(&g_fab);
    int n = 0;
    for (FakeMR *m = g_mrs; m; m = m->next) n++;
    pthread_mutex_unlock(&g_fab);
    return n;
}

struct ibv_mr *ibv_reg_mr_iova2(struct ibv_pd *pd, void *addr, size_t length, uint64_t iova, unsigned int access) {
    (void)iova;
    return ibv_reg_mr(pd, addr, length, (int)access);
}
