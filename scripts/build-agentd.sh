#!/usr/bin/env bash
# 准备 Code 会话用的执行程序 agentd，放到 build/agentd/：本机用的 uterm-agentd，和放到 SSH 主机上用的几份（host/）。
# App 构建时一起放进包里、一起签名；没有它构建会失败。源码不在本仓库里，二进制也不进版本库。
#
#   scripts/build-agentd.sh --source <agent-core 源码目录>   # 现编，需要 Go
#   scripts/build-agentd.sh --from <目录>                    # 用别处编好的一整套（别人跑完 --source 之后的 build/agentd）
#   scripts/build-agentd.sh --ensure                         # make 用：设了 UTERM_AGENTD_SOURCE 就按它现编（没变不重编），否则只核对
set -euo pipefail

cd "$(dirname "$0")/.."
output="build/agentd"
minimum=6 # App 用得到的能力从这一版起都有。
usage() { sed -n '2,8p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }
fail() { echo "build-agentd: $*" >&2; exit 1; }

mode="${1:-}"
case "$mode" in
    --source|--from) [ $# -eq 2 ] || usage; origin="$2" ;;
    --ensure)
        [ $# -eq 1 ] || usage
        if [ -n "${UTERM_AGENTD_SOURCE:-}" ]; then
            mode=--source origin="$UTERM_AGENTD_SOURCE"
            stamp="$(git -C "$origin" describe --always --abbrev=40 --dirty --exclude='*' 2>/dev/null || true)"
            case "$stamp" in ""|*-dirty) ;; *) [ "$(cat "$output/stamp" 2>/dev/null)" != "$stamp" ] || exit 0 ;; esac
        elif [ -x "$output/uterm-agentd" ] && [ -f "$output/host/agentd.json" ]; then
            exit 0
        else
            fail "没有 Code 会话用的执行程序，App 构建不了。
  有源码：scripts/build-agentd.sh --source <agent-core 源码目录>（或设 UTERM_AGENTD_SOURCE）
  有编好的一整套：scripts/build-agentd.sh --from <目录>
  说明见 docs/agent-session.md 的「构建」。"
        fi ;;
    *) usage ;;
esac
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
if [ "$mode" = --source ]; then
    [ -f "$origin/go.mod" ] && [ -d "$origin/cmd/agentd" ] || fail "$origin 里没有 go.mod 或 cmd/agentd"
    command -v go >/dev/null || fail "找不到 go"
    build() { (cd "$origin" && GOWORK=off GOOS="$1" GOARCH="$2" CGO_ENABLED=0 go build -trimpath -ldflags='-s -w -buildid=' -o "$3" ./cmd/agentd); }
    build darwin arm64 "$work/uterm-agentd"
    # SSH 主机用的（docs/agent-ssh.md）。版本号由本机那一份报，几份是同一次编的。
    mkdir "$work/host"
    files=""
    for platform in linux-amd64 linux-arm64 darwin-amd64 darwin-arm64; do
        build "${platform%-*}" "${platform#*-}" "$work/$platform"
        compression_tool -encode -a lzma -i "$work/$platform" -o "$work/host/uterm-agentd-$platform.lzma"
        files="$files${files:+,}\"$platform\":{\"sha256\":\"$(shasum -a 256 "$work/$platform" | cut -d' ' -f1)\",\"size\":$(stat -f %z "$work/$platform")}"
    done
    number="$("$work/uterm-agentd" probe | sed -n 's/.*"agentd":\([0-9]*\).*/\1/p')"
    [ -n "$number" ] || fail "读不到版本号"
    echo "{\"build\":$number,\"files\":{$files}}" > "$work/host/agentd.json"
    git -C "$origin" describe --always --abbrev=40 --dirty --exclude='*' > "$work/stamp" 2>/dev/null || rm -f "$work/stamp"
else
    [ -f "$origin/uterm-agentd" ] && [ -f "$origin/host/agentd.json" ] || fail "$origin 里没有 uterm-agentd 和 host/agentd.json"
    cp "$origin/uterm-agentd" "$work/uterm-agentd"
    cp -R "$origin/host" "$work/host"
fi
# 确实是那个程序、协议版本对得上：标准输入一结束它就退出，第一行是 ready。
chmod 755 "$work/uterm-agentd"
ready="$("$work/uterm-agentd" </dev/null | head -n 1)"
case "$ready" in *'"protocolVersion":1,"seq":1,"type":"ready"'*) ;; *) fail "这不是协议版本 1 的 agentd" ;; esac
number="$(printf '%s' "$ready" | sed -n 's/.*"build":\([0-9]*\).*/\1/p')"
[ "${number:-0}" -ge "$minimum" ] || fail "这一份太旧（版本 ${number:-0}），至少要 $minimum"
# 它的协议和仓库里登记的那一份一致：新加的能力要先登记接没接，才打得进包。
contract="build/agentd-contract.json" # 不一致时留着，照提示拿它换清单。
mkdir -p build
if "$work/uterm-agentd" contract > "$contract" 2>/dev/null; then
    python3 -I scripts/check-agentd-coverage.py --compare "$contract" || fail "协议没有登记清楚，没有换掉 $output"
elif [ "$mode" = --source ] && [ -f "$origin/cmd/agentd/contract.go" ]; then
    fail "这一份 agentd 报不出协议清单"
else
    echo "build-agentd: 这一份报不出协议清单，没有核对它的能力" >&2
fi
rm -f "$contract"
# 源码那边还有整个产品的功能登记时一并看一眼，只提示：没进 agentd 的功能不影响这个包。
features="$origin/../scripts/check-host-coverage.mjs"
if [ "$mode" = --source ] && [ -f "$features" ] && command -v node >/dev/null; then node "$features" || true; fi
rm -rf "$output"
mkdir -p "$output"
for item in uterm-agentd host stamp; do [ ! -e "$work/$item" ] || mv "$work/$item" "$output/$item"; done
echo "Installed $output/uterm-agentd"
