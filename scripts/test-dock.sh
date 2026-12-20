#!/bin/bash
# 全量测试放到配对的算力 Mac（如 Mac Studio）上跑，本机空出来做别的（比如同时打包）。
#
# 本机编好、签好测试包 → 连同源码送过去 → 那边并行跑 → 失败的用例回本机串行复核，以本机结果为准。
# 在本机编是因为测试要用开发签名（钥匙串、iCloud 的权限），证书在本机；那台 Mac 的 UDID 要登记在开发者账号里、
# 描述文件里有它，测试宿主才起得来。那边会红的多半是环境差异（源码路径不同、屏幕尺寸不同），所以要复核。
#
# 有人打开那台 Mac 的远程桌面时立即停掉测试（测试会弹窗口、占编码器），退出码 75。
#
# 用法：scripts/test-dock.sh <scheme> <destination> <workers> [传给 xcodebuild 的其余参数...]
#       DOCK_MAC=<名字或 id> 指定用哪台；缺省挑雷电 RDMA 连着的，其次已连接的、局域网里看得到的。
set -uo pipefail

if [ "$#" -lt 3 ]; then
    printf '%s\n' "usage: $0 <scheme> <destination> <workers> [xcodebuild args...]" >&2
    exit 2
fi
scheme=$1 destination=$2 workers=$3
shift 3

root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root" || exit 1
ctl=(python3 "$root/scripts/utermctl")
out=build/test-results
log="$out/$scheme-dock.log"
mkdir -p "$out"
: > "$log"

mac=${DOCK_MAC:-$("${ctl[@]}" macs 2>/dev/null | python3 -I -c '
import json, sys
try: macs = json.load(sys.stdin)["mac"]["macs"]
except Exception: sys.exit()
# 没连着不等于不在：uTerm 用到时才连。局域网里看得到的也算，下面第一条命令会把它连上。
macs = [m for m in macs if m.get("role") == "host" and (m.get("connected") or m.get("onLocalNetwork"))]
macs.sort(key=lambda m: (not m.get("rdmaActive"), -(m.get("rdmaLinkGbps") or 0), not m.get("connected")))
if macs: print(macs[0]["id"])')}
if [ -z "$mac" ]; then
    printf '%s\n' "no compute Mac in reach; run make test-fast instead" >&2
    exit 69
fi

# 在那台 Mac 上跑一段 sh，打印它的输出，退出码跟它走（连不上 = 70）。
remote() {
    "${ctl[@]}" mac run -M "$mac" --timeout 300 -- /bin/sh -c "$1" 2>>"$log" | python3 -I -c '
import json, sys
try: r = json.load(sys.stdin).get("result") or {}
except Exception: sys.exit(70)
sys.stdout.write(r.get("output") or "")
code = r.get("exitCode")
sys.exit(70 if code is None else code)'
}

dir="/Users/Shared/Workspace/.uterm/test-products/$(basename "$root")"
developer=/Applications/Xcode.app/Contents/Developer
remote "mkdir -p '$dir' && test -x '$developer/usr/bin/xcodebuild'" >/dev/null || {
    printf '%s\n' "the compute Mac is unreachable or has no Xcode in /Applications" >&2
    exit 69
}

# 一个 scheme 有好几个测试计划，每个各出一份 .xctestrun。没指定就跑全量的那个，编译、挑文件、复核都认同一个名字：
# 只挑最新的一份，会挑中只有探针的 Probes，几乎全跳过还报成功。
plan=
args=("$@")
for ((i = 0; i < ${#args[@]}; i++)); do
    [ "${args[i]}" = -testPlan ] && plan=${args[i + 1]:-}
done
if [ -z "$plan" ]; then
    plan="${scheme}All"
    set -- -testPlan "$plan" "$@"
fi

if ! xcodebuild build-for-testing -scheme "$scheme" -destination "$destination" "$@" >>"$log" 2>&1; then
    printf '%s\n' "build-for-testing failed; see $log" >&2
    exit 1
fi
derived=build/DerivedData
args=("$@")
for ((i = 0; i < ${#args[@]}; i++)); do
    [ "${args[i]}" = -derivedDataPath ] && derived=${args[i + 1]}
done
products="$derived/Build/Products"
testrun=$(cd "$products" && ls -t "${scheme}_${plan}"_*.xctestrun 2>/dev/null | head -n 1)
[ -n "$testrun" ] || { printf '%s\n' "no .xctestrun for test plan $plan in $products" >&2; exit 1; }

# 有一批用例读仓库里的源码：同步过去并把远端路径经 TEST_RUNNER_UTERM_REPO_ROOT 交给远端用例（testRepoRoot）。
sync_json=$("${ctl[@]}" workspace sync -M "$mac" --direction up --format json 2>>"$log") || {
    printf '%s\n' "$sync_json" >>"$log"
    printf '%s\n' "workspace sync failed; see $log" >&2
    exit 1
}
remote_repo_export=$(printf '%s' "$sync_json" | python3 -I -c '
import json, shlex, sys
try: d = json.load(sys.stdin)
except Exception: sys.exit(1)
if not d.get("ok"): sys.exit(1)
w = d.get("workspace") or {}
path = (w.get("remotePath") or w.get("canonicalPath") or "").strip()
if not path: sys.exit(1)
print("export TEST_RUNNER_UTERM_REPO_ROOT=" + shlex.quote(path))') || {
    printf '%s\n' "$sync_json" >>"$log"
    printf '%s\n' "workspace sync did not return a remote repo path; see $log" >&2
    exit 1
}

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cat > "$work/run.sh" <<RUN
#!/bin/sh
export DEVELOPER_DIR='$developer'
$remote_repo_export
cd '$dir' || exit 1
rm -rf ./products ./result.xcresult ./summary.json ./status
mkdir products && tar -xf products.tar -C products && rm -f products.tar || { echo 1 > status; exit 1; }
nice -n 10 xcodebuild test-without-building -xctestrun 'products/$testrun' -destination '$destination' \\
    -parallel-testing-enabled YES -parallel-testing-worker-count $workers -resultBundlePath result.xcresult > test.log 2>&1 &
tests=\$!
/usr/bin/log stream --info --style compact --predicate 'process == "uTermRemoteHost" AND eventMessage CONTAINS "开始查看"' > viewer.log 2>/dev/null &
watcher=\$!
aborted=
while kill -0 \$tests 2>/dev/null; do
    # 第一行是 log 回显的筛选条件，只认真正的日志行。
    if grep -q 'uTermRemoteHost\\[.*开始查看' viewer.log; then aborted=1; kill -TERM \$tests; break; fi
    sleep 1
done
wait \$tests
kill \$watcher 2>/dev/null
xcrun xcresulttool get test-results summary --path result.xcresult > summary.json 2>/dev/null
if [ -n "\$aborted" ]; then echo 75 > status; else echo 0 > status; fi
RUN
tar -cf "$work/products.tar" -C "$products" "$(/usr/libexec/PlistBuddy -c Print "$products/$testrun" 2>/dev/null \
    | sed -n 's#.*__TESTROOT__/\([^/]*\)/.*#\1#p' | head -n 1)" "$testrun" || exit 1
for file in products.tar run.sh; do
    "${ctl[@]}" mac put -M "$mac" --force --quiet "$work/$file" "$dir/$file" >>"$log" 2>&1 || {
        printf '%s\n' "upload failed; see $log" >&2
        exit 1
    }
done
rm -f "$work/products.tar"

# 脱离这条连接跑：那边的 uTerm 重启、拔线都不影响它。
start=$SECONDS
remote "rm -f '$dir/status'; perl -MPOSIX -e 'exit if fork; POSIX::setsid(); exit if fork; open STDIN, q(</dev/null); open STDOUT, q(>/dev/null); open STDERR, q(>/dev/null); exec @ARGV' /bin/sh '$dir/run.sh'" >/dev/null || {
    printf '%s\n' "could not start the remote run; see $log" >&2
    exit 1
}
status=
while [ $((SECONDS - start)) -lt "${DOCK_TIMEOUT:-3600}" ]; do
    sleep 5
    status=$(remote "cat '$dir/status' 2>/dev/null" 2>/dev/null | tr -d '[:space:]')
    [ -n "$status" ] && break
done
case "$status" in
    0) ;;
    75) printf '%s\n' "stopped: someone opened the compute Mac's desktop" >&2; exit 75 ;;
    "") printf '%s\n' "timed out waiting for the compute Mac ($dir/test.log there)" >&2; exit 1 ;;
    *) printf '%s\n' "the remote run failed to start ($dir there)" >&2; exit 1 ;;
esac
"${ctl[@]}" mac get -M "$mac" --force --quiet "$dir/summary.json" "$work/summary.json" >>"$log" 2>&1

summarize='
import json, sys
s = json.load(open(sys.argv[1]))
print("{passedTests} passed, {failedTests} failed, {skippedTests} skipped, {totalTestCount} total".format(**s))
print("\n".join(sorted({f["targetName"] + "/" + f["testIdentifierString"].removesuffix("()") for f in s.get("testFailures", [])})))'
summary=$(python3 -I -c "$summarize" "$work/summary.json" 2>>"$log") || {
    printf '%s\n' "no test results came back ($dir/test.log there)" >&2
    exit 1
}
printf 'compute Mac (%s, %s workers, %ss): %s\n' "$plan" "$workers" "$((SECONDS - start))" "$(head -n 1 <<<"$summary")"
case "$summary" in *" 0 total"*) printf '%s\n' "no tests ran" >&2; exit 1 ;; esac
failed=$(tail -n +2 <<<"$summary")
[ -n "$failed" ] || exit 0

only=()
while IFS= read -r id; do only+=("-only-testing:$id"); done <<<"$failed"
serial="$out/$scheme-dock-recheck.xcresult"
rm -rf "$serial"
start=$SECONDS
TEST_RUNNER_UTERM_REPO_ROOT="$root" xcodebuild test-without-building -scheme "$scheme" -destination "$destination" "$@" \
    -parallel-testing-enabled NO -resultBundlePath "$serial" "${only[@]}" >>"$log" 2>&1
xcrun xcresulttool get test-results summary --path "$serial" > "$work/serial.json" 2>>"$log"
recheck=$(python3 -I -c "$summarize" "$work/serial.json" 2>>"$log") || {
    printf '%s\n' "no recheck results; see $log" >&2
    exit 1
}
printf 'local serial recheck (%ss): %s\n' "$((SECONDS - start))" "$(head -n 1 <<<"$recheck")"
still=$(tail -n +2 <<<"$recheck")
if [ -n "$still" ]; then
    printf 'FAILED:\n%s\n' "$still"
    exit 1
fi
printf 'failed only on the compute Mac:\n%s\n' "$failed"
