#!/usr/bin/env bash
# 准备内嵌的 Tolo（docs/tolo-embed.md），放到 build/tolo/。App 构建时有它就放进包里、一起签名；没有就没有 Tolo 的入口。
# 源码不在本仓库里，二进制也不进版本库。
#
#   scripts/build-tolo.sh --source <tolo 源码目录> --postgres <PostgreSQL 目录>
#   HOSTS_DIRECTORY=<目录>：再带上 SSH 主机用的 Linux 连接器（tolo 的 tools/embedded-host/build-hosts.sh 编的）
#
# 源码目录里要先编好网页包（TOLO_WEB_EMBEDDED=1，只取其中预览用的部分）和 darwin/arm64 的连接器；PostgreSQL 目录由 tolo 的
# tools/embedded-host/build-postgres.sh 生成。
set -euo pipefail

cd "$(dirname "$0")/.."
[ $# -eq 4 ] && [ "$1" = --source ] && [ "$3" = --postgres ] || { sed -n '2,9p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }
[ -f "$2/tools/embedded-host/build.sh" ] || { echo "build-tolo: $2 里没有 tools/embedded-host/build.sh" >&2; exit 1; }
# 连接器是先编好放在那里的：源码更新了、忘了重编，会把旧的打进包里（2026-12-28 出过一次）。
wanted="$(cat "$2/backend/modules/connector/version.txt")"
for built in "$2/dist-connectors/tolo-connect-darwin-arm64.version.json" ${HOSTS_DIRECTORY:+"$HOSTS_DIRECTORY/hosts.json"}; do
  grep -q "\"version\":\"$wanted\"" "$built" || { echo "build-tolo: $built 不是 $wanted，先重编连接器" >&2; exit 1; }
done
sh "$2/tools/embedded-host/build.sh" "$PWD/build/tolo" "$4"
# 界面是原生的（scripts/build-tolo-ui.sh），网页版的主程序不带。留下的是预览文档、图表、模拟器画面用的几个小网页和
# 它们的脚本，原生界面里嵌着用。后端要求有 index.html。
web="$PWD/build/tolo/web"
rm -rf "$web"/app.*.js "$web"/browser.* "$web"/nsh*.js "$web"/nsh*.wasm "$web"/nsh*.bin "$web"/nsh*.css "$web/icons" "$web/facades" "$web/assets/artwork" "$web/assets/desktop" "$web/manifest.webmanifest"
for page in document mermaid simulator; do [ -f "$web/native-$page.html" ] || { echo "build-tolo: 少了 native-$page.html" >&2; exit 1; }; done
echo '<!doctype html><meta charset="utf-8"><title>Tolo</title><p>请在 uTerm 里使用 Tolo。 Open Tolo in uTerm.' > "$web/index.html"
# 随包带上第三方组件的许可原文。界面的依赖在 CARGO_HOME 里，和 build-tolo-ui.sh 用同一个。
python3 scripts/tolo-licenses.py "$2" build/tolo $([ -x build/agentd/uterm-agentd ] && echo build/agentd/uterm-agentd)
python3 scripts/check-case-names.py build/tolo
echo "build/tolo 准备好了（$(du -sh build/tolo | cut -f1)）"
