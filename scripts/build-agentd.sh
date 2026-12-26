#!/usr/bin/env bash
# 准备 Code 会话用的执行程序 agentd（可选），放到 build/agentd/uterm-agentd；之后照常构建，App 会带上它并一起签名。
# 源码不在本仓库里，二进制也不进版本库；没跑过这个脚本时 App 照常能构建，会话在终端里跑。
#
#   scripts/build-agentd.sh --source <agent-core 源码目录>   # 现编，需要 Go；连同 SSH 主机用的 Linux、macOS 版
#   scripts/build-agentd.sh --binary <编好的 agentd>          # 只有本机用的
#   scripts/build-agentd.sh --remove                         # 拿掉，之后的构建不再带它
set -euo pipefail

cd "$(dirname "$0")/.."
output="build/agentd/uterm-agentd"
usage() { sed -n '2,8p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }

case "${1:-}" in
    --remove) rm -rf "$output" "$(dirname "$output")/host"; echo "Removed $output"; exit 0 ;;
    --source|--binary) [ $# -eq 2 ] || usage ;;
    *) usage ;;
esac
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
if [ "$1" = --source ]; then
    [ -f "$2/go.mod" ] && [ -d "$2/cmd/agentd" ] || { echo "build-agentd: $2 里没有 go.mod 或 cmd/agentd" >&2; exit 1; }
    command -v go >/dev/null || { echo "build-agentd: 找不到 go" >&2; exit 1; }
    build() { (cd "$source" && GOWORK=off GOOS="$1" GOARCH="$2" CGO_ENABLED=0 go build -trimpath -ldflags='-s -w -buildid=' -o "$3" ./cmd/agentd); }
    source="$2"
    build darwin arm64 "$work/agentd"
    # SSH 主机用的（docs/agent-ssh.md）。版本号由本机那一份报，几份是同一次编的。
    mkdir "$work/host"
    files=""
    for platform in linux-amd64 linux-arm64 darwin-amd64 darwin-arm64; do
        build "${platform%-*}" "${platform#*-}" "$work/$platform"
        compression_tool -encode -a lzma -i "$work/$platform" -o "$work/host/uterm-agentd-$platform.lzma"
        files="$files${files:+,}\"$platform\":{\"sha256\":\"$(shasum -a 256 "$work/$platform" | cut -d' ' -f1)\",\"size\":$(stat -f %z "$work/$platform")}"
    done
    number="$("$work/agentd" probe | sed -n 's/.*"agentd":\([0-9]*\).*/\1/p')"
    [ -n "$number" ] || { echo "build-agentd: 读不到版本号" >&2; exit 1; }
    echo "{\"build\":$number,\"files\":{$files}}" > "$work/host/agentd.json"
else
    cp "$2" "$work/agentd"
fi
# 确实是那个程序、协议版本对得上：标准输入一结束它就退出，第一行是 ready。
chmod 755 "$work/agentd"
"$work/agentd" </dev/null | head -n 1 | grep -q '"protocolVersion":1,"seq":1,"type":"ready"' \
    || { echo "build-agentd: 这不是协议版本 1 的 agentd" >&2; exit 1; }
mkdir -p "$(dirname "$output")"
rm -f "$output"
mv "$work/agentd" "$output"
rm -rf "$(dirname "$output")/host"
if [ -d "$work/host" ]; then mv "$work/host" "$(dirname "$output")/host"; fi
echo "Installed $output"
