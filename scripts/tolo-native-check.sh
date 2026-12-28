#!/usr/bin/env bash
# 用打包签好名的同一份 App 走一遍原生界面：看得到扩展 → 扩展的进程起来 → 登录 → 画出来 → 能输入 → 换界面 → 强杀后回来。交试验包之前必跑。
# 之后用造的 bot 走一遍 bot 窗口（BotSelfCheck.swift），再开两个本机终端（TerminalSelfCheck.swift）。
#   scripts/tolo-native-check.sh <App> [画面存到哪.png]（bot 窗口的存成 ….bots.png）
# 窗口在屏幕外面，看不到，不抢焦点；不登记后台，不碰用户的数据，不影响正开着的 uTerm（ToloSelfCheck.swift，只有调试版带着）。
# 系统要先认得这份 App 才找得到它的扩展，所以会登记这个扩展，和打开 App 时系统做的一样。
# 后端：设了 UTERM_TOLO_CHECK（两行：地址、密钥）就用它，否则用包里的起一个临时的。
set -euo pipefail

app="$(cd "$1" && pwd)" picture="${2:-}"
codesign --verify --deep --strict "$app"
if [ -z "${UTERM_TOLO_CHECK:-}" ]; then
  work="$(mktemp -d /tmp/uterm-tolo.XXXXXX)" # 数据库 socket 的路径有长度限制，要短。
  mkdir "$work/home"
  env -i PATH=/usr/bin:/bin USER="$USER" HOME="$work/home" CFFIXED_USER_HOME="$work/home" \
    "$app/Contents/Resources/tolo/uterm-tolo" --data "$work/data" --ports 28380-28389 --computer check --idle-exit 600 >"$work/log" 2>&1 & server=$!
  trap 'kill $server 2>/dev/null; wait $server 2>/dev/null; rm -rf "$work"' EXIT
  for _ in $(seq 300); do [ -s "$work/data/address" ] && break; sleep 0.2; done
  UTERM_TOLO_CHECK="$(cat "$work/data/address")"$'\n'"$(cat "$work/data/data/standalone.key")"
fi
export UTERM_TOLO_CHECK
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$app"
out="$(mktemp)" status=0
perl -e 'alarm 120; exec @ARGV' "$app/Contents/MacOS/uTerm" --check-tolo >"$out" 2>/dev/null & check=$!
while kill -0 $check 2>/dev/null; do
  if grep -q '^KILL$' "$out"; then pkill -9 -f "$app/Contents/Extensions/ToloUI.appex/Contents/MacOS/ToloUI"; break; fi
  sleep 0.3
done
wait $check || status=$?
grep -vE '^(PNG |KILL)' "$out" || true
[ -z "$picture" ] || sed -n 's/^PNG //p' "$out" | base64 -d > "$picture"
[ $status -eq 0 ] || echo "FAIL 没有走完（退出码 $status）"
bots="$(mktemp)" bot_status=0
perl -e 'alarm 90; exec @ARGV' "$app/Contents/MacOS/uTerm" --check-bots >"$bots" 2>/dev/null || bot_status=$?
echo "bot 窗口："; grep -v '^PNG ' "$bots" || true
[ -z "$picture" ] || sed -n 's/^PNG //p' "$bots" | base64 -d > "${picture%.png}.bots.png"
[ $bot_status -eq 0 ] || echo "FAIL bot 窗口没有走完（退出码 $bot_status）"
shells="$(mktemp)" shell_status=0
perl -e 'alarm 90; exec @ARGV' "$app/Contents/MacOS/uTerm" --check-terminal >"$shells" 2>/dev/null || shell_status=$?
# 管家的临时任务会一直列在 launchd 里，收走。
launchctl bootout "gui/$(id -u)/$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Contents/Info.plist").terminals.keeper-check" 2>/dev/null || true
echo "本机终端："; cat "$shells"
[ $shell_status -eq 0 ] || echo "FAIL 终端没有走完（退出码 $shell_status）"
[ $status -eq 0 ] && [ $bot_status -eq 0 ] && [ $shell_status -eq 0 ] && ! grep -q '^FAIL' "$out" "$bots" "$shells"
