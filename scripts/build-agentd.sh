#!/usr/bin/env bash
# 准备 Code 聊天用的执行程序 agentd（可选），放到 build/agentd/uterm-agentd；之后照常构建，App 会带上它并一起签名。
# 源码不在本仓库里，二进制也不进版本库；没跑过这个脚本时 App 照常能构建，只是没有聊天入口。
#
#   scripts/build-agentd.sh --source <agent-core 源码目录>   # 现编，需要 Go
#   scripts/build-agentd.sh --binary <编好的 agentd>
#   scripts/build-agentd.sh --remove                         # 拿掉，之后的构建不再带它
set -euo pipefail

cd "$(dirname "$0")/.."
output="build/agentd/uterm-agentd"
usage() { sed -n '2,8p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }

case "${1:-}" in
    --remove) rm -f "$output"; echo "Removed $output"; exit 0 ;;
    --source|--binary) [ $# -eq 2 ] || usage ;;
    *) usage ;;
esac
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
if [ "$1" = --source ]; then
    [ -f "$2/go.mod" ] && [ -d "$2/cmd/agentd" ] || { echo "build-agentd: $2 里没有 go.mod 或 cmd/agentd" >&2; exit 1; }
    command -v go >/dev/null || { echo "build-agentd: 找不到 go" >&2; exit 1; }
    (cd "$2" && GOWORK=off GOOS=darwin GOARCH=arm64 CGO_ENABLED=0 go build -trimpath -ldflags='-s -w' -o "$work/agentd" ./cmd/agentd)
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
echo "Installed $output"
