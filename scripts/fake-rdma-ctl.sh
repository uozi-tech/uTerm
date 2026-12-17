#!/bin/bash
# 单机免接线雷电 RDMA 共享内存异步 DMA 仿真开关（仅对 DEBUG 构建生效，Release 构建忽略）。
# 用法：
#   scripts/fake-rdma-ctl.sh on [gbps=80] [jitter_us=15] [ports=2]
#   scripts/fake-rdma-ctl.sh off
#   scripts/fake-rdma-ctl.sh status
set -euo pipefail

CTL_FILE="/tmp/uterm-fake-rdma.enable"
SHM_FILE="/tmp/uterm_rdma_sim_$(id -u).shm"
CMD="${1:-status}"

case "$CMD" in
    on)
        GBPS="${2:-80}"
        JITTER="${3:-15}"
        PORTS="${4:-2}"
        rm -f "$CTL_FILE" "$SHM_FILE"
        umask 077
        printf 'gbps=%s jitter_us=%s ports=%s\n' "$GBPS" "$JITTER" "$PORTS" > "$CTL_FILE"
        echo "fake-rdma enabled (DEBUG builds): $(cat "$CTL_FILE")"
        ;;
    off)
        rm -f "$CTL_FILE" "$SHM_FILE"
        echo "fake-rdma disabled and shared fabric cleaned."
        ;;
    status)
        if [ -f "$CTL_FILE" ]; then
            echo "fake-rdma: ENABLED ($(tr '\n' ' ' < "$CTL_FILE"))"
            ls -lh "$SHM_FILE" 2>/dev/null || echo "shared fabric: not yet mapped"
        else
            echo "fake-rdma: DISABLED"
        fi
        ;;
    *)
        echo "Usage: $0 {on [gbps] [jitter_us] [ports]|off|status}" >&2
        exit 1
        ;;
esac
