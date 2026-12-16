#ifndef UTERM_RDMA_BRIDGE_CORE_H
#define UTERM_RDMA_BRIDGE_CORE_H

#include <IOSurface/IOSurface.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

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

typedef struct {
    uint32_t rx_micros;
    uint32_t transferred_bytes;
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

/// Returns true iff weak-linked librdma symbols are present at runtime.
bool uterm_rdma_is_runtime_available(void);

/// Lightweight 5-second cached probe of the highest-speed PORT_ACTIVE Thunderbolt RDMA port on this Mac.
/// Returns negotiated link speed in Gbps (> 0) and writes device name (e.g. "rdma_en2") to out_dev, or 0 when unplugged.
int32_t uterm_rdma_cached_active_port(char *_Nullable out_dev, size_t dev_len);

/// Opens an active Thunderbolt RDMA port, creates 2 UC QPs (QP0 control 256B, QP1 pixel strips),
/// moves both to INIT, pre-posts QP0 RX buffers, and outputs local endpoint info.
UTermRDMASessionRef _Nullable uterm_rdma_session_prepare(const char *_Nullable preferred_device,
                                                         bool is_sender,
                                                         uint32_t strip_bytes,
                                                         UTermRDMALocalEndpoint *_Nonnull out_local,
                                                         char *_Nullable err_buf,
                                                         size_t err_len);

/// Transitions QP0 and QP1 through RTR -> RTS using GID[0].
/// For receiver: starts the hybrid wake-poll receive thread.
/// For sender: executes a QP0 PING/PONG probe (up to probe_timeout_ms) to verify physical Thunderbolt RDMA reachability.
int uterm_rdma_session_connect(UTermRDMASessionRef _Nonnull session,
                               const UTermRDMAPeerEndpoint *_Nonnull peer,
                               uint32_t probe_timeout_ms,
                               char *_Nullable err_buf,
                               size_t err_len);

/// Zero-copy transmits dirty strips of `surface` over QP1 with 3-slot credit pipelining on QP0.
/// Returns 0 on success, negative errno on failure.
int uterm_rdma_session_send_surface(UTermRDMASessionRef _Nonnull session,
                                    IOSurfaceRef _Nonnull surface,
                                    const UTermRDMAFrameSendParams *_Nonnull params,
                                    UTermRDMAFrameSendResult *_Nonnull out_result,
                                    char *_Nullable err_buf,
                                    size_t err_len);

/// Blocks up to timeout_ms waiting for the next completed RDMA frame from the receiver thread.
/// Returns 1 when a frame was delivered, 0 on timeout (session still alive), or negative errno on error/close.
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
/// Returns 1 when an event was delivered, 0 on timeout (session still alive), or negative errno on close/error.
int uterm_rdma_session_receive_input(UTermRDMASessionRef _Nonnull session,
                                     uint32_t timeout_ms,
                                     UTermRDMAInputEvent *_Nonnull out_event,
                                     char *_Nullable err_buf,
                                     size_t err_len);

/// Controller: measures real Thunderbolt RDMA QP0 round-trip latency via PING/PONG in microseconds.
/// Also piggybacks the controller's latest VBlank phase (if set via `uterm_rdma_session_set_vblank`) to the host.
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

/// Stage 2 of QP2 bulk receive: receives all chunks, pwrites directly to the dup'd fd, computes SHA-256,
/// and releases QP2 bulk lane.
int uterm_rdma_bulk_finish_receive(UTermRDMASessionRef _Nonnull session,
                                   uint64_t token,
                                   uint32_t timeout_ms,
                                   UTermRDMABulkResult *_Nonnull out_result,
                                   char *_Nullable err_buf,
                                   size_t err_len);

/// Cancels a prepared bulk receive if peer coordination fails before `finish_receive`.
void uterm_rdma_bulk_cancel_receive(UTermRDMASessionRef _Nonnull session, uint64_t token);

/// Streams [offset, offset + length) from `fd` over QP2 in 1 MiB pipelined blocks and computes SHA-256.
int uterm_rdma_bulk_send_fd(UTermRDMASessionRef _Nonnull session,
                            int fd,
                            uint64_t offset,
                            uint64_t length,
                            uint32_t timeout_ms,
                            UTermRDMABulkResult *_Nonnull out_result,
                            char *_Nullable err_buf,
                            size_t err_len);

/// Stops any receiver thread, deregisters all MRs, releases all IOSurfaces, and frees RDMA resources.
void uterm_rdma_session_close(UTermRDMASessionRef _Nonnull session);

#ifdef __cplusplus
}
#endif

#endif /* UTERM_RDMA_BRIDGE_CORE_H */
