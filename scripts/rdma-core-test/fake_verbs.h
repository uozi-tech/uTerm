// 假 verbs 的测试开关（见 fake_verbs.c 的说明）。
#ifndef UTERM_FAKE_VERBS_H
#define UTERM_FAKE_VERBS_H

#include <infiniband/verbs.h>
#include <stdatomic.h>
#include <stdbool.h>

/// 非 0：所有发送都丢（模拟拔线 / 对端消失）。
extern _Atomic int fake_cut_link;
/// 非 0：下一个 ≥ 1 MiB 的消息送达后翻转一个字节（模拟链路上被篡改，验 SHA-256 能不能发现）。
extern _Atomic int fake_corrupt_next_big_send;
/// > 0：下一个长度 ≥ 该值的发送少发 16 字节（短包，触发长度不等的错误态）。
extern _Atomic int fake_shorten_next_send_min_len;
/// > 0：下一个长度 ≥ 该值的接收给一个错误 CQE。
extern _Atomic int fake_error_next_recv_min_len;
/// 违规计数：注销 MR 时还有接收挂在上面、CQ 溢出。
extern _Atomic int fake_violations;
/// 前几个设备的端口是 ACTIVE（默认 2：rdma_fake0 ↔ rdma_fake1 一根线）。
extern _Atomic int fake_active_devices;
/// 非 0：发送改成异步，按这个线速（Gbps）排队送（性能探针用；故障注入开关只在同步模式有效）。
extern _Atomic int fake_wire_gbps;
/// 异步模式下「线」自己花掉的 CPU（纳秒），探针从进程总 CPU 里扣掉。
extern _Atomic unsigned long long fake_wire_cpu_ns;

/// 非 NULL：每次 post_send / post_recv 最后往这一页 +8 处写一下（真驱动的「门铃」，不拿锁）。
/// 测试把这一页 munmap 掉就是拔线那一瞬间：2026-12-17 真机上 tbt_post_send 正是在这里段错误。
extern _Atomic(void *) fake_doorbell_page;

int fake_qp_count(int device_index);
int fake_live_mr_count(void);

#endif
