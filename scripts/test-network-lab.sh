#!/bin/bash
# 蜂窝 + Wi-Fi（正常 / 弱网）单机网络仿真实验台（RemoteNetworkLabTests）一键运行脚本。
#
# 用法：
#   scripts/test-network-lab.sh
#   LAB_PROFILES="wifi_weak,cell_weak" LAB_WORKLOADS="typing,scroll" scripts/test-network-lab.sh
#   LAB_TRANSPORT="relay" LAB_ROUNDS=2 LAB_REPORT="build/remote-network-lab-baseline.md" scripts/test-network-lab.sh
set -eo pipefail

report=${LAB_REPORT:-build/remote-network-lab-report.md}
rounds=${LAB_ROUNDS:-1}
work=$(mktemp -d)
cleanup() { rm -rf "$work"; }
trap cleanup EXIT

log="$work/xcodebuild.log"
load_before=$(sysctl -n vm.loadavg)

only=(-only-testing:uTermTests/RemoteNetworkLabTests)
if [ -n "${LAB_ONLY:-}" ]; then
    only=()
    for name in $LAB_ONLY; do
        only+=(-only-testing:"uTermTests/RemoteNetworkLabTests/$name")
    done
fi

export TEST_RUNNER_UTERM_REPO_ROOT="${TEST_RUNNER_UTERM_REPO_ROOT:-$(cd "$(dirname "$0")/.." && pwd)}"

has_scheme=0
for arg in "$@"; do
    if [ "$arg" = "-scheme" ]; then
        has_scheme=1
        break
    fi
done

xc_args=()
if [ "$has_scheme" -eq 0 ]; then
    xc_args+=(
        -project uTerm.xcodeproj
        -scheme uTerm
        -configuration Debug
        -destination platform=macOS
        -derivedDataPath build/DerivedData
        -disableAutomaticPackageResolution
        -skipPackageUpdates
        -enableCodeCoverage NO
    )
fi
xc_args+=("$@")

set +e
TEST_RUNNER_UTERM_NETWORK_LAB=1 \
TEST_RUNNER_UTERM_LAB_ROUNDS="$rounds" \
TEST_RUNNER_UTERM_LAB_TRANSPORT="${LAB_TRANSPORT:-}" \
TEST_RUNNER_UTERM_LAB_PROFILES="${LAB_PROFILES:-}" \
TEST_RUNNER_UTERM_LAB_WORKLOADS="${LAB_WORKLOADS:-}" \
    xcodebuild test \
        -parallel-testing-enabled NO \
        "${only[@]}" "${xc_args[@]}" 2>&1 | tee "$log" | grep -E '^\[网络实验台\]|Test Case .*(passed|failed|skipped)|error:|\*\* TEST'
status=${PIPESTATUS[0]}
set -e

load_after=$(sysctl -n vm.loadavg)
mkdir -p build "$(dirname "$report")"
cp "$log" "build/network-lab.log" 2>/dev/null || true

table=$(awk '/<!-- network-lab:begin -->/{on=1; next} /<!-- network-lab:end -->/{on=0} on' "$log")
if [ -z "$table" ]; then
    echo "没有读到实验台结果（用例被跳过或中途失败），不写报告" >&2
    exit "$status"
fi

{
    echo "# 蜂窝 + Wi-Fi 弱网仿真实验台报告"
    echo
    echo "- 生成：$(date '+%Y-%m-%d %H:%M')，提交 $(git rev-parse --short HEAD)$(git diff --quiet || echo '（工作区有改动）')"
    echo "- 机器：$(sysctl -n hw.model)，$(sysctl -n machdep.cpu.brand_string)，macOS $(sw_vers -productVersion)"
    echo "- 配置：每格 ${rounds} 轮；画像 ${LAB_PROFILES:-全部}；负载 ${LAB_WORKLOADS:-全部}；路径 ${LAB_TRANSPORT:-直连 UDP + 中继 TCP}"
    echo "- 负载均值（1/5/15m）：开跑前 ${load_before}，跑完 ${load_after}"
    echo "- 一键复现：\`scripts/test-network-lab.sh\`"
    echo
    echo "$table"
} > "$report"
echo "报告已写入：$report"
exit "$status"
