#ifndef UTERM_RDMA_SHM_SIMULATOR_H
#define UTERM_RDMA_SHM_SIMULATOR_H

#include "RDMABridgeCore.h"

#include <infiniband/verbs.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#if defined(DEBUG) || defined(UTERM_ENABLE_FAKE_RDMA)

/// Returns true when the local cross-process shared-memory RDMA simulator is enabled
/// (via UTERM_FAKE_RDMA=1 or, in DEBUG builds, /tmp/uterm-fake-rdma.enable owned by current UID).
bool uterm_rdma_sim_is_enabled(void);

/// Resets / re-initializes the shared-memory virtual Thunderbolt fabric for clean test runs.
int uterm_rdma_sim_reset(int active_devices, int32_t link_gbps, uint32_t base_latency_ns, uint32_t jitter_ns);

/// Runtime fault injection & fabric telemetry (shared across all processes attached to the same shm fabric).
void uterm_rdma_sim_set_cut_link(bool cut);
bool uterm_rdma_sim_is_link_cut(void);
void uterm_rdma_sim_set_link_speed(int32_t link_gbps, uint32_t base_latency_ns, uint32_t jitter_ns);
void uterm_rdma_sim_inject_corrupt_next_big(void);
void uterm_rdma_sim_inject_shorten_next_send(uint32_t min_len);
void uterm_rdma_sim_inject_error_next_recv(uint32_t min_len);
int uterm_rdma_sim_violations(void);
int uterm_rdma_sim_qp_count(int device_index);
int uterm_rdma_sim_live_mr_count(void);

/// Simulated verbs entrypoints (post_send / post_recv / poll_cq route automatically via context->ops).
struct ibv_device **uterm_rdma_sim_get_device_list(int *num_devices);
void uterm_rdma_sim_free_device_list(struct ibv_device **list);
const char *uterm_rdma_sim_get_device_name(struct ibv_device *device);
struct ibv_context *uterm_rdma_sim_open_device(struct ibv_device *device);
int uterm_rdma_sim_close_device(struct ibv_context *context);
int uterm_rdma_sim_query_device(struct ibv_context *context, struct ibv_device_attr *attr);
int uterm_rdma_sim_query_port(struct ibv_context *context, uint8_t port_num, struct ibv_port_attr *attr);
int uterm_rdma_sim_query_gid(struct ibv_context *context, uint8_t port_num, int index, union ibv_gid *gid);
struct ibv_pd *uterm_rdma_sim_alloc_pd(struct ibv_context *context);
int uterm_rdma_sim_dealloc_pd(struct ibv_pd *pd);
struct ibv_mr *uterm_rdma_sim_reg_mr(struct ibv_pd *pd, void *addr, size_t length, int access);
int uterm_rdma_sim_dereg_mr(struct ibv_mr *mr);
struct ibv_cq *uterm_rdma_sim_create_cq(struct ibv_context *context, int cqe, void *cq_context,
                                         struct ibv_comp_channel *channel, int comp_vector);
int uterm_rdma_sim_destroy_cq(struct ibv_cq *cq);
struct ibv_qp *uterm_rdma_sim_create_qp(struct ibv_pd *pd, struct ibv_qp_init_attr *attr);
int uterm_rdma_sim_modify_qp(struct ibv_qp *qp, struct ibv_qp_attr *attr, int mask);
int uterm_rdma_sim_destroy_qp(struct ibv_qp *qp);

#endif // defined(DEBUG) || defined(UTERM_ENABLE_FAKE_RDMA)

#ifdef __cplusplus
}
#endif

#endif // UTERM_RDMA_SHM_SIMULATOR_H
