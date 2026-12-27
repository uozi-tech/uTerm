#!/usr/bin/env bash
# 准备内嵌的 Tolo（docs/tolo-embed.md），放到 build/tolo/。App 构建时有它就放进包里、一起签名；没有就没有 Tolo 的入口。
# 源码不在本仓库里，二进制也不进版本库。
#
#   scripts/build-tolo.sh --source <tolo 源码目录> --postgres <PostgreSQL 目录>
#   HOSTS_DIRECTORY=<目录>：再带上 SSH 主机用的 Linux 连接器（tolo 的 tools/embedded-host/build-hosts.sh 编的）
#
# 源码目录里要先编好网页（TOLO_WEB_EMBEDDED=1）和 darwin/arm64 的连接器；PostgreSQL 目录由 tolo 的
# tools/embedded-host/build-postgres.sh 生成。
set -euo pipefail

cd "$(dirname "$0")/.."
[ $# -eq 4 ] && [ "$1" = --source ] && [ "$3" = --postgres ] || { sed -n '2,9p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }
[ -f "$2/tools/embedded-host/build.sh" ] || { echo "build-tolo: $2 里没有 tools/embedded-host/build.sh" >&2; exit 1; }
sh "$2/tools/embedded-host/build.sh" "$PWD/build/tolo" "$4"
echo "build/tolo 准备好了（$(du -sh build/tolo | cut -f1)）"
