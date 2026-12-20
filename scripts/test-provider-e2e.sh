#!/bin/bash
# 编起参考 Provider（provider-testserver/）与一台 uterm-relay，按六种配置逐一跑 Swift 客户端的互通用例
# uTermTests/ProviderLinkInteropTests 与 ProviderChannelInteropTests：网关、tcp、relay-ws、relay-uterm、ice，以及 renew（tcp，端点只靠 ticket 知道期限：
# 凭据 20 秒有效，客户端不发 RENEW 时链路在期限后 5 秒以 4401 断开）。每种配置只开一种走法（链路的几种都关掉网关），
# 客户端只能走它。配置经 TEST_RUNNER_UTERM_PROVIDER_E2E 交给用例（xcodebuild 去掉 TEST_RUNNER_ 前缀），值是一个 JSON：
#   {"mode": "gateway|tcp|relay-ws|relay-uterm|ice|renew", "base": "http://127.0.0.1:…"}
# Provider 开着 -auto-approve，用例自己走设备授权就行。
#
# 用法：scripts/test-provider-e2e.sh [传给 xcodebuild 的其余参数...]
# 只跑其中几种：UTERM_PROVIDER_E2E_MODES="tcp ice" scripts/test-provider-e2e.sh …
set -euo pipefail

work=$(mktemp -d)
pids=()
cleanup() {
    for pid in "${pids[@]+"${pids[@]}"}"; do kill "$pid" 2>/dev/null || true; done
    rm -rf "$work"
}
trap cleanup EXIT

GOWORK=off go -C provider-testserver build -o "$work/uterm-provider-testserver" ./cmd/uterm-provider-testserver
GOWORK=off go -C relay build -o "$work/uterm-relay" ./cmd/uterm-relay

# 链路的地址：13.1 / 第 9 节规定客户端不连本机回环，所以端点、中继都摆在本机的局域网地址上。
lan=${UTERM_PROVIDER_E2E_HOST:-}
if [ -z "$lan" ]; then
    for iface in en0 en1 en2; do
        lan=$(ipconfig getifaddr "$iface" 2>/dev/null || true)
        if [ -n "$lan" ]; then break; fi
    done
fi
if [ -z "$lan" ]; then
    echo "no LAN address found (set UTERM_PROVIDER_E2E_HOST); links would have to use loopback, which the client refuses" >&2
    exit 1
fi

# 一台真的 uterm-relay，给 relay-uterm 用。摆在回环上：测试宿主里的客户端只连本机回环上的中继
#（`RemoteLocalState.allowsRelay`，免得测试进程拿着本机身份去顶掉正式版），客户端在测试宿主里也放行回环地址。
relay_port=${UTERM_PROVIDER_E2E_RELAY_PORT:-47398}
export RELAY_DATA="$work/relay-data"
export RELAY_LISTEN="127.0.0.1:$relay_port"
export RELAY_PUBLIC_HOST="127.0.0.1"
export RELAY_PUBLIC_PORT="$relay_port"
export RELAY_NAME="Provider E2E"
export RELAY_RATE_PER_IP=0
"$work/uterm-relay" serve > "$work/relay.log" 2>&1 &
pids+=($!)
for _ in $(seq 1 100); do
    if "$work/uterm-relay" status > /dev/null 2>&1; then break; fi
    sleep 0.1
done
"$work/uterm-relay" status > /dev/null
"$work/uterm-relay" config > "$work/relay.json"

# Mac 的四组互通用例：链路本身（ProviderLinkInteropTests）、三种通道（ProviderChannelInteropTests）、
# 入口（ProviderEntryInteropTests）、命令行把目标当主机用（ControlProviderInteropTests）。还没写的时候只核对每种配置都起得来。
tests=()
for name in ProviderLinkInteropTests ProviderChannelInteropTests ProviderEntryInteropTests ControlProviderInteropTests; do
    if [ -n "$(find uTermTests -name "$name.swift" -print -quit)" ]; then
        tests+=("-only-testing:uTermTests/$name")
    fi
done

# iOS 的入口用例（uTermMobileTests/ProviderEntryInteropTests）默认不跑：要起模拟器、慢。
# 打开：UTERM_PROVIDER_E2E_MOBILE=1；换模拟器：UTERM_PROVIDER_E2E_MOBILE_DESTINATION='platform=iOS Simulator,name=…'。
mobile=${UTERM_PROVIDER_E2E_MOBILE:-0}
export TEST_RUNNER_UTERM_REPO_ROOT="${TEST_RUNNER_UTERM_REPO_ROOT:-$(cd "$(dirname "$0")/.." && pwd)}"
xcode_args=("$@")
mobile_args=(
    -project "${UTERM_PROVIDER_E2E_PROJECT:-uTerm.xcodeproj}"
    -scheme "${UTERM_PROVIDER_E2E_MOBILE_SCHEME:-uTermMobile}"
    -destination "${UTERM_PROVIDER_E2E_MOBILE_DESTINATION:-platform=iOS Simulator,name=iPhone 18 Pro}"
    -derivedDataPath "${UTERM_PROVIDER_E2E_DERIVED_DATA:-build/DerivedData}"
    -onlyUsePackageVersionsFromResolvedFile
    -enableCodeCoverage NO
    -only-testing:uTermMobileTests/ProviderEntryInteropTests
)
prev=""
for arg in "${xcode_args[@]+"${xcode_args[@]}"}"; do
    if [ "$prev" != "-destination" ]; then
        case "$arg" in
            [A-Za-z_]*=*) mobile_args+=("$arg") ;;
        esac
    fi
    prev="$arg"
done

run_mode() {
    local mode=$1
    shift
    local ready="$work/$mode.ready"
    # 终端、命令、文件都落在临时的主目录里，不碰运行者真实的主目录；脚本退出时随 $work 一起清掉。
    local home="$work/home-$mode"
    mkdir -p "$home"
    "$work/uterm-provider-testserver" -auto-approve -name "E2E $mode" -ready-file "$ready" -home "$home" "$@" \
        > "$work/$mode.log" 2>&1 &
    local pid=$!
    pids+=($pid)
    for _ in $(seq 1 100); do
        if [ -s "$ready" ]; then break; fi
        sleep 0.1
    done
    if [ ! -s "$ready" ]; then
        echo "provider ($mode) did not come up" >&2
        tail -20 "$work/$mode.log" >&2
        return 1
    fi
    local base
    base=$(sed -n 's/.*"base":"\([^"]*\)".*/\1/p' "$ready")
    curl -fsS "$base/v1/meta" > /dev/null
    local status=0
    if [ "${#tests[@]}" -gt 0 ]; then
        set +e
        TEST_RUNNER_UTERM_PROVIDER_E2E="{\"mode\":\"$mode\",\"base\":\"$base\"}" xcodebuild test \
            "${tests[@]}" "${xcode_args[@]+"${xcode_args[@]}"}"
        status=$?
        if [ "$mobile" = 1 ] && [ -n "$(find uTermMobileTests -name ProviderEntryInteropTests.swift -print -quit)" ]; then
            TEST_RUNNER_UTERM_PROVIDER_E2E="{\"mode\":\"$mode\",\"base\":\"$base\"}" xcodebuild test "${mobile_args[@]}"
            local mobile_status=$?
            if [ "$status" -eq 0 ]; then status=$mobile_status; fi
        fi
        set -e
    else
        echo "provider ($mode) is up at $base; the interop tests are not written yet, skipping xcodebuild"
    fi
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    if [ "$status" -ne 0 ]; then
        printf '%s\n' "--- provider ($mode) log ---" >&2
        tail -40 "$work/$mode.log" >&2
    fi
    return "$status"
}

modes=${UTERM_PROVIDER_E2E_MODES:-"gateway tcp relay-ws relay-uterm ice renew"}
failed=()
for mode in $modes; do
    case "$mode" in
        gateway) args=() ;;
        tcp) args=(-no-gateway -link-tcp "$lan:0" -link-tcp-host "$lan") ;;
        relay-ws) args=(-no-gateway -link-relay-ws "$lan:0") ;;
        relay-uterm) args=(-no-gateway -link-relay-uterm "$work/relay.json") ;;
        ice) args=(-no-gateway -link-ice) ;;
        renew) args=(-no-gateway -link-tcp "$lan:0" -link-tcp-host "$lan" -link-ticket-only -ticket-ttl 20s -link-ticket-grace 5s) ;;
        *) echo "unknown mode $mode" >&2; exit 2 ;;
    esac
    if ! run_mode "$mode" "${args[@]+"${args[@]}"}"; then
        failed+=("$mode")
    fi
done
if [ "${#failed[@]}" -ne 0 ]; then
    echo "failed: ${failed[*]}" >&2
    tail -20 "$work/relay.log" >&2
    exit 1
fi
