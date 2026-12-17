#ifndef UTERM_RDMA_BRIDGE_CORE_H
#define UTERM_RDMA_BRIDGE_CORE_H

#include <IOSurface/IOSurface.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// 一条雷电 RDMA 会话（3 条 UC QP：QP0 控制 256 B、QP1 像素条带、QP2 大文件）。
///
/// 生命周期：会话只有一个拥有者。拥有者在不再发起新调用之后调 `uterm_rdma_session_close`；
/// 已经在进行中的调用（别的线程上正阻塞着的 receive / bulk 等）由 close 唤醒并等它们全部返回，再释放资源。
/// 想先让阻塞的调用尽快返回、晚一点再释放时，可以先调 `uterm_rdma_session_shutdown`（任何线程、可重复调）。
/// close 之后再调用任何函数都是未定义行为：拥有者必须保证这一点（Swift 侧由 `RDMASessionManager` 的句柄保证）。
typedef struct UTermRDMASession *UTermRDMASessionRef;

typedef struct {
    char device_name[64];
    uint8_t port_num;
    uint8_t gid_index;
    char gid_hex[33];
    uint32_t control_qpn;
    uint32_t control_psn;
    uint32_t pixel_qpn;
    uint32_t pixel_psn;
    uint32_t mtu;
    uint32_t strip_bytes;
    uint64_t max_mr_bytes;
    int32_t link_gbps;
    uint32_t bulk_qpn;
    uint32_t bulk_psn;
    uint32_t bulk_chunk_bytes;
} UTermRDMALocalEndpoint;

typedef struct {
    uint8_t port_num;
    uint8_t gid_index;
    char gid_hex[33];
    uint32_t control_qpn;
    uint32_t control_psn;
    uint32_t pixel_qpn;
    uint32_t pixel_psn;
    uint32_t mtu;
    uint32_t bulk_qpn;
    uint32_t bulk_psn;
} UTermRDMAPeerEndpoint;

typedef struct {
    uint32_t channel;
    uint32_t slot;
    uint32_t sequence;
    uint32_t width;
    uint32_t height;
    uint32_t bytes_per_row;
    uint32_t pixel_format;
    uint32_t total_bytes;
    uint64_t dirty_strip_mask;
    uint64_t capture_nanos;
} UTermRDMAFrameSendParams;

enum {
    /// 接收端给这一 (channel, slot) 新建了 surface（首次、换尺寸、池满淘汰或被占用时换了一块），
    /// 而这一帧不是全帧：接收端没有把它交给 App。发送端必须重置该通道的槽位记账，下一帧发全帧。
    UTERM_RDMA_SEND_NEEDS_FULL_FRAME = 1u << 0,
};

typedef struct {
    uint32_t rx_micros;
    uint32_t transferred_bytes;
    uint32_t flags;
} UTermRDMAFrameSendResult;

typedef struct {
    uint32_t channel;
    uint32_t slot;
    uint32_t sequence;
    uint32_t width;
    uint32_t height;
    uint32_t bytes_per_row;
    uint32_t pixel_format;
    uint32_t total_bytes;
    uint32_t transferred_bytes;
    uint64_t capture_nanos;
    uint32_t rx_micros;
    /// Retained IOSurfaceRef owned by caller; caller MUST CFRelease (or bridge-transfer).
    IOSurfaceRef _Nullable surface;
} UTermRDMAFrameReceiveResult;

typedef struct {
    char device_name[64];
    bool is_active;
    int32_t link_gbps;
    uint32_t max_qp;
    uint64_t max_mr_bytes;
    char gid_hex[33];
} UTermRDMAPortSummary;

/// Returns true iff weak-linked librdma symbols (or the DEBUG fake-RDMA simulator) are present at runtime.
bool uterm_rdma_is_runtime_available(void);

/// Returns true when the cross-process shared-memory fake-RDMA simulator is currently active
/// (always false in Release builds).
bool uterm_rdma_is_simulated(void);

/// Queries all RDMA ports visible to this process via verbs (or the active fake-RDMA simulator).
/// Returns total number of ports written (0..max_ports), or -1 if runtime is unavailable.
int uterm_rdma_query_ports(UTermRDMAPortSummary *_Nonnull out_ports, int max_ports);

/// Returns the number of times QP2 bulk file transfer yielded/throttled its credit window
/// to prioritize an active QP1 visual frame on this session.
uint64_t uterm_rdma_session_isoch_preempt_count(UTermRDMASessionRef _Nonnull session);

/// Lightweight 5-second cached probe of the highest-speed PORT_ACTIVE Thunderbolt RDMA port on this Mac.
/// Returns negotiated link speed in Gbps (> 0) and writes device name (e.g. "rdma_en2") to out_dev, or 0 when unplugged.
int32_t uterm_rdma_cached_active_port(char *_Nullable out_dev, size_t dev_len);

/// Opens an active Thunderbolt RDMA port, creates the UC QPs, moves them to INIT, pre-posts QP0 RX buffers,
/// and outputs local endpoint info. With `preferred_device` set, only that device is used (no fallback to another port).
/// On failure returns NULL and writes a positive errno to `out_errno` (ENOMEM = the port's QP quota is used up).
UTermRDMASessionRef _Nullable uterm_rdma_session_prepare(const char *_Nullable preferred_device,
                                                         bool is_sender,
                                                         uint32_t strip_bytes,
                                                         UTermRDMALocalEndpoint *_Nonnull out_local,
                                                         int *_Nullable out_errno,
                                                         char *_Nullable err_buf,
                                                         size_t err_len);

/// Transitions the QPs through RTR -> RTS using GID[0] and starts the QP0 control thread (heartbeat + idle-aware polling).
/// Sender additionally runs a QP0 PING/PONG probe (up to probe_timeout_ms); a peer speaking an older wire version
/// fails the probe with -EPROTONOSUPPORT so both sides fall back cleanly.
int uterm_rdma_session_connect(UTermRDMASessionRef _Nonnull session,
                               const UTermRDMAPeerEndpoint *_Nonnull peer,
                               uint32_t probe_timeout_ms,
                               char *_Nullable err_buf,
                               size_t err_len);

/// Zero-copy transmits dirty strips of `surface` over QP1 with 3-slot credit pipelining on QP0.
/// Returns 0 on success, negative errno on failure (-ECANCELED when the session was shut down before the receiver ACKed).
int uterm_rdma_session_send_surface(UTermRDMASessionRef _Nonnull session,
                                    IOSurfaceRef _Nonnull surface,
                                    const UTermRDMAFrameSendParams *_Nonnull params,
                                    UTermRDMAFrameSendResult *_Nonnull out_result,
                                    char *_Nullable err_buf,
                                    size_t err_len);

/// Blocks up to timeout_ms waiting for the next completed RDMA frame from the receiver thread.
/// Returns 1 when a frame was delivered, 0 on timeout (session still alive), or negative errno on error/close
/// (including -ETIMEDOUT when the peer's heartbeat stopped).
int uterm_rdma_session_receive_frame(UTermRDMASessionRef _Nonnull session,
                                     uint32_t timeout_ms,
                                     UTermRDMAFrameReceiveResult *_Nonnull out_frame,
                                     char *_Nullable err_buf,
                                     size_t err_len);

/// Wakes a sleeping poll thread immediately (called on rdmaWake control message or local TX start).
void uterm_rdma_session_wake(UTermRDMASessionRef _Nonnull session);

enum {
    UTERM_RDMA_INPUT_MAX_BYTES = 176,
};

typedef struct {
    uint32_t channel;
    uint32_t sequence;
    uint32_t length;
    uint8_t payload[UTERM_RDMA_INPUT_MAX_BYTES];
} UTermRDMAInputEvent;

/// Controller -> Host: sends a RemoteDesktopInput binary payload (1..176 B) over RDMA QP0 (~5 us).
/// Returns 0 on success, negative errno on failure.
int uterm_rdma_session_send_input(UTermRDMASessionRef _Nonnull session,
                                  uint32_t channel,
                                  uint32_t sequence,
                                  const uint8_t *_Nonnull payload,
                                  size_t length,
                                  char *_Nullable err_buf,
                                  size_t err_len);

/// Host: blocks up to timeout_ms waiting for the next QP0 input event from Controller.
/// Returns 1 when an event was delivered, 0 on timeout (session still alive), or negative errno on close/error
/// (including -ETIMEDOUT when the peer's heartbeat stopped) — the host uses this call as its liveness watch.
int uterm_rdma_session_receive_input(UTermRDMASessionRef _Nonnull session,
                                     uint32_t timeout_ms,
                                     UTermRDMAInputEvent *_Nonnull out_event,
                                     char *_Nullable err_buf,
                                     size_t err_len);

/// Controller: measures QP0 round-trip latency via PING/PONG in microseconds. Sends one priming PING so both
/// control threads spin for a short window, then measures the second PING. Also piggybacks the controller's VBlank phase.
/// Returns 0 on success (writes *out_rtt_micros >= 1), negative errno on timeout/error.
int uterm_rdma_session_measure_rtt(UTermRDMASessionRef _Nonnull session,
                                   uint32_t timeout_ms,
                                   uint32_t *_Nonnull out_rtt_micros,
                                   char *_Nullable err_buf,
                                   size_t err_len);

/// Controller: updates the latest local display VBlank timestamp (mach_absolute_time nanoseconds) and refresh period (ns)
/// so QP0 PING packets synchronize the host's frame submission phase without cross-machine clock drift.
void uterm_rdma_session_set_vblank(UTermRDMASessionRef _Nonnull session,
                                   uint64_t target_vblank_ns,
                                   uint32_t refresh_period_ns);

/// Host: reads the latest controller VBlank phase translated into host monotonic nanoseconds.
/// Returns true iff a valid peer VBlank phase has been received.
bool uterm_rdma_session_get_peer_vblank(UTermRDMASessionRef _Nonnull session,
                                        uint64_t *_Nonnull out_anchor_ns,
                                        uint32_t *_Nonnull out_period_ns);

typedef struct {
    uint64_t bytes_transferred;
    char sha256_hex[65];
} UTermRDMABulkResult;

/// Stage 1 of QP2 bulk receive: acquires QP2 bulk lane, dups `fd`, and pre-posts initial 1 MiB RX slots
/// BEFORE the peer starts sending. Returns 0 on success (-EBUSY if QP2 is busy).
int uterm_rdma_bulk_prepare_receive(UTermRDMASessionRef _Nonnull session,
                                    int fd,
                                    uint64_t offset,
                                    uint64_t length,
                                    uint64_t *_Nonnull out_token,
                                    char *_Nullable err_buf,
                                    size_t err_len);

/// Stage 2 of QP2 bulk receive: receives all chunks, pwrites them to the dup'd fd, computes the chunked SHA-256
/// (SHA-256 over the concatenated per-chunk SHA-256 digests), and releases the QP2 bulk lane.
/// The first chunk must arrive within min(timeout_ms, 3 s); later chunks within timeout_ms of the previous one.
/// Success means every received byte was pwritten without error; it does not fsync.
int uterm_rdma_bulk_finish_receive(UTermRDMASessionRef _Nonnull session,
                                   uint64_t token,
                                   uint32_t timeout_ms,
                                   UTermRDMABulkResult *_Nonnull out_result,
                                   char *_Nullable err_buf,
                                   size_t err_len);

/// Cancels a prepared bulk receive if peer coordination fails before `finish_receive`.
void uterm_rdma_bulk_cancel_receive(UTermRDMASessionRef _Nonnull session, uint64_t token);

/// Streams [offset, offset + length) from `fd` (pread, never mmap) over QP2 in 1 MiB pipelined blocks and computes
/// the same chunked SHA-256 as the receiver.
int uterm_rdma_bulk_send_fd(UTermRDMASessionRef _Nonnull session,
                            int fd,
                            uint64_t offset,
                            uint64_t length,
                            uint32_t timeout_ms,
                            UTermRDMABulkResult *_Nonnull out_result,
                            char *_Nullable err_buf,
                            size_t err_len);

/// Marks the session closed and wakes every blocked call and internal thread. Does not free anything.
/// Safe from any thread, any number of times, while the session has not been closed.
void uterm_rdma_session_shutdown(UTermRDMASessionRef _Nonnull session);

/// Shuts the session down, waits until every in-progress call has returned, joins the control thread, moves the
/// QPs to ERR and destroys them, drains and destroys the CQs, and only then deregisters MRs and frees memory.
void uterm_rdma_session_close(UTermRDMASessionRef _Nonnull session);

#ifdef __cplusplus
}
#endif

#endif /* UTERM_RDMA_BRIDGE_CORE_H */
