#!/usr/bin/env bash
# 签好名的 App 自己登记、拉起内嵌的 Tolo，再停下、注销。补 tolo-native-check.sh 没有的那一段。
#   scripts/tolo-launch-check.sh <App> <它的标识>
#
# 会做的事（要用户先同意，所以标识要自己写一遍，对不上就不开始）：
#   · 登记后台项目 <标识>.tolo（~/Library/LaunchAgents），「登录项与扩展」里会出现它；做完注销。系统可能弹一次「已添加后台项目」。
#   · 登记界面扩展 <标识>.ToloUI，和打开 App 时系统做的一样；它跟着 App 走，App 删了就没了。
#   · 数据放在 ~/Library/Application Support/<标识>/tolo；做完挪进废纸篓。
# 只给没用过的标识：已经登记过、或者有任何数据的，一律不开始。不打字、不发消息，不用 Claude 的额度。窗口在屏幕外面。
set -euo pipefail

[ $# -eq 2 ] || { sed -n '2,9p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }
app="$(cd "$1" && pwd)" id="$2"
[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Contents/Info.plist")" = "$id" ] || { echo "App 的标识不是 $id，没有开始" >&2; exit 1; }
case "$id" in com.uozi.uTerm) echo "正式版不能用来自检" >&2; exit 1 ;; esac
plist="$HOME/Library/LaunchAgents/$id.tolo.plist" data="$HOME/Library/Application Support/$id/tolo"
[ ! -e "$plist" ] && [ ! -e "$(dirname "$data")" ] || { echo "$id 已经登记过或者有数据，没有开始" >&2; exit 1; }
if pgrep -f "/Contents/MacOS/uTerm" | while read -r pid; do lsof -a -p "$pid" -d txt -Fn 2>/dev/null; done | grep -qF "n$app/"; then echo "这个 App 正开着，没有开始" >&2; exit 1; fi
codesign --verify --deep --strict "$app"
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$app"
out="$(mktemp)" status=0
perl -e 'alarm 150; exec @ARGV' "$app/Contents/MacOS/uTerm" --check-tolo-launch >"$out" 2>/dev/null || status=$?
cat "$out"
[ $status -eq 0 ] || echo "FAIL 没有走完（退出码 $status）"
# 没走到注销那一步的，在这里收尾；只动这次登记的。
if [ -e "$plist" ]; then
  launchctl bootout "gui/$(id -u)/$id.tolo" 2>/dev/null || true
  rm -f "$plist"
  echo "FAIL App 没有注销，由脚本注销了"
  status=1
fi
[ ! -e "$data" ] || mv "$data" "$HOME/.Trash/$id.tolo-$(date +%Y%m%d-%H%M%S)"
[ $status -eq 0 ] && ! grep -q '^FAIL' "$out"
