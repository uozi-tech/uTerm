#!/bin/zsh
# 真的把 App 切到后台再切回来，量系统那一串操作期间主线程忙了多久（ScenePassProbeTests/testBackgroundingCost）。
#
# 用例自己切不了后台：它打印 `[bg-pass] ready N` 之后，这里在模拟器上打开「设置」把 App 顶到后台，
# 等它打印 `[bg-pass] background-done N` 再把 App 开回来。只在模拟器上跑。
#
# 用法：scripts/mobile-background-probe.sh <模拟器 UDID> [外壳挂哪几块，默认 tabs,workspace,code,run,terminals,agent]
# 环境变量：ROUNDS（来回几轮，默认 2）、TERMS（终端标签页开几个，默认 6）、HOLD=0（关掉「后台期间不跟着系统翻外观」当对照）、
#           DERIVED_DATA（默认 build/DerivedData）、XCODE_ACTION（默认 test；刚编过可以用 test-without-building）。
set -u
SIM=${1:?用法：mobile-background-probe.sh <模拟器 UDID> [parts]}
PARTS=${2:-tabs,workspace,code,run,terminals,agent}
ROUNDS=${ROUNDS:-2}
ROOT=${0:A:h:h}
cd "$ROOT" || exit 2
LOG=$(mktemp -t uterm-bg-pass)
BUNDLE_ID=$(xcodebuild -showBuildSettings -project uTerm.xcodeproj -scheme uTermMobile -destination 'generic/platform=iOS Simulator' 2>/dev/null \
    | awk '$1 == "PRODUCT_BUNDLE_IDENTIFIER" { print $3; exit }')
BUNDLE_ID=${BUNDLE_ID:-com.uozi.uTerm}
ARGS=(-only-testing:uTermMobileTests/ScenePassProbeTests/testBackgroundingCost)
TEST_RUNNER_UTERM_MEASURE=1 TEST_RUNNER_UTERM_PASS_BACKGROUND=1 TEST_RUNNER_UTERM_PASS_ROUNDS=$ROUNDS \
TEST_RUNNER_UTERM_PASS_HOLD="${HOLD:-1}" TEST_RUNNER_UTERM_PASS_PARTS="$PARTS" TEST_RUNNER_UTERM_PASS_SEED=realistic \
TEST_RUNNER_UTERM_PASS_TERMINALS="${TERMS:-6}" \
xcodebuild ${XCODE_ACTION:-test} -project uTerm.xcodeproj -scheme uTermMobile -configuration Debug \
    -destination "platform=iOS Simulator,id=$SIM" -derivedDataPath "${DERIVED_DATA:-build/DerivedData}" \
    -onlyUsePackageVersionsFromResolvedFile -enableCodeCoverage NO "${ARGS[@]}" > "$LOG" 2>&1 &
XC=$!
for round in $(seq 1 $ROUNDS); do
    until grep -q "\[bg-pass\] ready $round" "$LOG" || ! kill -0 $XC 2>/dev/null; do sleep 0.5; done
    kill -0 $XC 2>/dev/null || break
    sleep 1
    xcrun simctl launch "$SIM" com.apple.Preferences > /dev/null 2>&1
    until grep -q "\[bg-pass\] background-done $round" "$LOG" || ! kill -0 $XC 2>/dev/null; do sleep 0.5; done
    kill -0 $XC 2>/dev/null || break
    xcrun simctl launch "$SIM" "$BUNDLE_ID" > /dev/null 2>&1
done
wait $XC
STATUS=$?
PASSED=$(grep -cE "Test [Cc]ase .* passed" "$LOG")
grep -E " error: " "$LOG" | grep -v CloudKit | head -5
grep "\[bg-pass\]" "$LOG" | grep -v "\] ready \|background-done"
echo "日志：$LOG"
# xcodebuild 没匹配到用例也报成功：要真的跑过一条才算。
[ "$STATUS" -eq 0 ] && [ "$PASSED" -ge 1 ]
