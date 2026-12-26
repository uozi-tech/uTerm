#!/usr/bin/env bash
# 「这个会话是不是正在别处用着」那条命令（AgentSessionUseProbe）在真的系统上跑一遍：这台 Mac，和几个 Linux 容器（Docker 开着才跑）。
# codex、agy 都是假的（只打开文件、睡着），主目录是临时的，不碰真的 Codex、Antigravity 和它们的记录。
#
#   scripts/agent-session-use-check.sh [只跑哪个：mac | debian | alpine]
set -euo pipefail

cd "$(dirname "$0")/.."
only="${1:-}"
work="$(mktemp -d /tmp/uterm-use.XXXXXX)"
trap '[ -f "$work/pids" ] && xargs kill < "$work/pids" 2>/dev/null; rm -rf "$work"' EXIT
cat > "$work/stub.swift" <<'SWIFT'
import Foundation
enum AgentHistoryTool: String { case claude, codex, antigravity }
SWIFT
cat > "$work/main.swift" <<'SWIFT'
import Foundation
let arguments = CommandLine.arguments
if arguments[1] == "command" { print(AgentSessionUseProbe.command(sessionID: arguments[2])!, terminator: "") } else {
    let output = String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)
    switch AgentSessionUseProbe.use(of: .init(tool: .init(rawValue: arguments[2])!, sessionID: arguments[3], directory: arguments[4]), in: output) {
    case .free: print("free")
    case .open(let place): print("open", place.app ?? "-", place.tty == nil ? "notty" : "tty")
    case .suspected(let place): print("suspected", place.app ?? "-", place.tty == nil ? "notty" : "tty")
    }
}
SWIFT
sed -n '/^nonisolated enum AgentSessionPlace/,/^}/p' uTerm/Features/ClaudeHistory/ClaudeHistorySource.swift >> "$work/stub.swift"
cp uTerm/Features/ClaudeHistory/ClaudeProjectPath.swift uTerm/Features/AgentSession/AgentSessionUse.swift "$work/"
swiftc -enable-bare-slash-regex -o "$work/probe" "$work"/*.swift

# 假的编码工具：打开给它的文件（追加写），睡着。argv 照原样留着。
cat > "$work/fake.c" <<'C'
#include <fcntl.h>
#include <stdlib.h>
#include <unistd.h>
int main(void) {
    char *w = getenv("FAKE_WRITE"), *r = getenv("FAKE_READ");
    if (w && *w) open(w, O_RDWR | O_APPEND | O_CREAT, 0600);
    if (r && *r) open(r, O_RDONLY);
    sleep(120);
    return 0;
}
C
# 每个场景起一个假进程。`script` 给它一个终端（两个系统的参数不一样）。
cat > "$work/scene.sh" <<'SH2'
set -eu
root=$1
ids="$root/ids.sh"; . "$ids"
HOME="$root/home"; export HOME
s="$HOME/.codex/sessions/2026/12/26"; g="$HOME/.gemini/antigravity-cli/conversations"
mkdir -p "$s" "$g" "$root/bin" "$root/shop" "$root/别的 项目" "$root/quiet"
for n in codex agy uterm-agentd; do cp "$root/fake" "$root/bin/$n"; done
for i in $OPEN $NEWER $OLD $READ $OWNED $DESKTOP $CN $NPM $NPM2; do : > "$s/rollout-2026-12-26T10-00-00-$i.jsonl"; touch -t 202612010101 "$s/rollout-2026-12-26T10-00-00-$i.jsonl"; done
: > "$g/$AGY.db"
cat > "$root/start.sh" <<'S3'
cd "$1"; shift
export FAKE_WRITE="$1" FAKE_READ="$2"; shift 2
exec "$@"
S3
tty() { # 目录 写 读 命令…
    if [ "$(uname)" = Darwin ]; then sleep 120 | /usr/bin/script -q /dev/null sh "$root/start.sh" "$@" > /dev/null 2>&1 &
    else c="sh $root/start.sh"; for a in "$@"; do c="$c '$a'"; done; sleep 120 | script -q -c "$c" /dev/null > /dev/null 2>&1 & fi
    echo $! >> "$root/pids"
}
file() { echo "$s/rollout-2026-12-26T10-00-00-$1.jsonl"; }
tty "$root/shop" "$(file $OPEN)" "$(file $READ)" "$root/bin/codex"
tty "$root/别的 项目" "" "" "$root/bin/codex"
tty "$root/quiet" "" "" "$root/bin/codex" resume "$BYID"
tty "$root/shop" "$g/$AGY.db" "" "$root/bin/agy"
# 换了会话的：命令行里是 WAS，开着的是另一份。
tty "$root/quiet" "$(file $NOW)" "" "$root/bin/codex" resume "$WAS"
# 没有终端的（桌面版的后台服务）。
(cd / && FAKE_WRITE="$(file $DESKTOP)" exec "$root/bin/codex" app-server < /dev/null > /dev/null 2>&1) & echo $! >> "$root/pids"
# npm 装的：node 起一个同名的子进程，写文件的是子进程。
mkdir -p "$root/npm/bin"
cat > "$root/npm/bin/codex" <<'S5'
FAKE_WRITE="$2" "$1/bin/codex" & echo $! >> "$1/pids"; wait
S5
cat > "$root/npm.sh" <<'S6'
exec -a node /bin/bash "$1/npm/bin/codex" "$1" "$2"
S6
tty "$root/npm" "" "" /bin/bash "$root/npm.sh" "$root" "$(file $NPM)"
# agentd 自己起的。
cat > "$root/agentd.sh" <<'S4'
FAKE_WRITE="$2" "$1/bin/codex" app-server &
echo $! >> "$1/pids"; wait
S4
(exec -a uterm-agentd /bin/bash "$root/agentd.sh" "$root" "$(file $OWNED)" < /dev/null > /dev/null 2>&1) & echo $! >> "$root/pids"
sleep 2
touch "$(file $CN)" "$(file $NPM2)"
SH2
uuid() { uuidgen | tr 'A-Z' 'a-z'; }
for n in OPEN NEWER OLD READ OWNED DESKTOP CN NPM NPM2 AGY BYID WAS NOW; do echo "$n=$(uuid)"; done > "$work/ids.sh"
. "$work/ids.sh"
failed=0

# 名字 根目录 怎么跑一条命令…
check() {
    local name=$1 root=$2; shift 2
    one() {
        local want=$1 tool=$2 id=$3 dir=$4 got
        got="$("${run[@]}" "$("$work/probe" command "$id")" | "$work/probe" use "$tool" "$id" "$dir")"
        case "$got" in "$want"*) echo "  $name ✓ $5：$got" ;; *) echo "  $name ✗ $5：要 $want，得到 $got"; failed=1 ;; esac
    }
    one "open - tty" codex "$OPEN" "$root/shop" "正打开着写"
    one free codex "$READ" "$root/quiet" "只是读着"
    one free codex "$OLD" "$root/shop" "同目录，但那个进程用的是别的会话"
    one "suspected - tty" codex "$CN" "$root/别的 项目" "同目录、看不出用哪份、它起来之后写过（中文目录）"
    one free codex "$NEWER" "$root/别的 项目" "同目录，它起来之后没写过"
    one free codex "$CN" "$root/shop" "写过，但目录不同"
    one "open - tty" codex "$BYID" "$root/shop" "命令行里带着 ID"
    one free codex "$WAS" "$root/quiet" "已经换到别的会话"
    one "open - notty" codex "$DESKTOP" "$root/shop" "没有终端的后台服务打开着"
    one free codex "$OWNED" "$root/shop" "agentd 自己起的"
    one "open - tty" antigravity "$AGY" "$root/shop" "agy 打开着数据库"
    one "open - tty" codex "$NPM" "$root/npm" "npm 装的，子进程打开着写"
    one free codex "$NPM2" "$root/npm" "npm 装的，不拿外面那层 node 来猜"
    one free claude "$OPEN" "$root/shop" "别的工具"
}

if [ -z "$only" ] || [ "$only" = mac ]; then
    cc -o "$work/fake" "$work/fake.c"
    bash "$work/scene.sh" "$work"
    real="$(cd "$work" && pwd -P)"
    run=(env HOME="$work/home" /bin/zsh -c); check "macOS zsh" "$real"
    run=(env HOME="$work/home" /bin/tcsh -c); check "macOS tcsh" "$work"
    start=$(python3 -c 'import time; print(time.time())')
    for _ in 1 2 3 4 5; do env HOME="$work/home" /bin/sh -c "$("$work/probe" command "$OLD")" > /dev/null; done
    python3 -c "import time; print('  macOS 一次 %d 毫秒' % ((time.time() - $start) * 200))"
fi
for image in debian alpine; do
    [ -z "$only" ] || [ "$only" = "$image" ] || continue
    docker info > /dev/null 2>&1 || { echo "  Docker 没开，跳过 $image"; continue; }
    setup="apt-get update -qq && apt-get install -yqq gcc libc6-dev procps bsdutils mawk"
    [ "$image" = alpine ] && setup="apk add -q gcc musl-dev bash procps util-linux-misc"
    printf 'FROM %s\nRUN %s\n' "$image" "$setup > /dev/null 2>&1" | docker build -q -t "uterm-use-$image" - > /dev/null
    box="$(docker run -d --rm --init --network none -v "$work:/in:ro" "uterm-use-$image" sleep 600)"
    docker exec "$box" bash -c "mkdir /w && cp /in/ids.sh /in/scene.sh /w/ && cc -o /w/fake /in/fake.c && bash /w/scene.sh /w"
    run=(docker exec -e HOME=/w/home "$box" bash -c); check "$image" /w
    docker rm -f "$box" > /dev/null
done
exit $failed
