#!/bin/bash
# QP2 大文件通道的性能探针（见 rdma_bulk_bench.c 开头）。不带 sanitizer，-O2。
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
OUT="${RDMA_CORE_TEST_OUT:-$ROOT/build/rdma-core-test}"
mkdir -p "$OUT"
clang -std=gnu11 -O2 -g -Wall -I"$ROOT/uTermShellAgent" -I"$ROOT/scripts/rdma-core-test" \
    "$ROOT/scripts/rdma-core-test/rdma_bulk_bench.c" "$ROOT/uTermShellAgent/RDMABridgeCore.c" \
    "$ROOT/scripts/rdma-core-test/fake_verbs.c" \
    -framework IOSurface -framework CoreFoundation -lcompression -o "$OUT/rdma_bulk_bench"
exec "$OUT/rdma_bulk_bench" "$@"
