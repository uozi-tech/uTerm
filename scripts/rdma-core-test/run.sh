#!/bin/bash
# RDMABridgeCore.c 的硬件无关测试（假 verbs，同一进程里两个会话互连）。不连真机、不跑 xcodebuild。
# 先 ASan + UBSan 跑一遍，再 TSan 跑一遍；传参数只跑名字含该子串的用例。
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
DIR="$ROOT/scripts/rdma-core-test"
OUT="${RDMA_CORE_TEST_OUT:-$ROOT/build/rdma-core-test}"
mkdir -p "$OUT"

SRC=("$DIR/rdma_core_test.c" "$DIR/fake_verbs.c")
SIM_SRC=("$DIR/rdma_shm_sim_test.c" "$ROOT/uTermShellAgent/RDMABridgeCore.c" "$ROOT/uTermShellAgent/RDMAShmSimulator.c")
FLAGS=(-std=gnu11 -g -O1 -fno-omit-frame-pointer -Wall -Wextra -Wno-unused-parameter -Wno-unused-function
       -I"$ROOT/uTermShellAgent" -I"$DIR" -framework IOSurface -framework CoreFoundation -lcompression)
SIM_LIBS=(-Wl,-weak-lrdma)

echo "== ASan + UBSan (fake_verbs unit suite)"
clang "${FLAGS[@]}" -fsanitize=address,undefined -fno-sanitize-recover=undefined "${SRC[@]}" -o "$OUT/rdma_core_test_asan"
ASAN_OPTIONS=detect_leaks=0:abort_on_error=1 "$OUT/rdma_core_test_asan" "$@"

echo "== TSan (fake_verbs unit suite)"
clang "${FLAGS[@]}" -fsanitize=thread "${SRC[@]}" -o "$OUT/rdma_core_test_tsan"
TSAN_OPTIONS=halt_on_error=1 "$OUT/rdma_core_test_tsan" "$@"

echo "== ASan + UBSan (cross-process shm async-DMA simulator & QoS preemption)"
clang "${FLAGS[@]}" -DUTERM_ENABLE_FAKE_RDMA=1 -fsanitize=address,undefined -fno-sanitize-recover=undefined \
    "${SIM_SRC[@]}" "${SIM_LIBS[@]}" -o "$OUT/rdma_shm_sim_test_asan"
ASAN_OPTIONS=detect_leaks=0:abort_on_error=1 "$OUT/rdma_shm_sim_test_asan" "$@"

echo "== TSan (cross-process shm async-DMA simulator & QoS preemption)"
clang "${FLAGS[@]}" -DUTERM_ENABLE_FAKE_RDMA=1 -fsanitize=thread \
    "${SIM_SRC[@]}" "${SIM_LIBS[@]}" -o "$OUT/rdma_shm_sim_test_tsan"
TSAN_OPTIONS=halt_on_error=1 "$OUT/rdma_shm_sim_test_tsan" "$@"
