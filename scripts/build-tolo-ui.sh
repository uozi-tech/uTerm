#!/usr/bin/env bash
# 准备内嵌 Tolo 的原生界面（docs/tolo-native-plan.md），放到 build/tolo-ui/ToloUI.appex。App 构建时有它就放进包里；
# 没有就没有 Tolo 的入口。没有签名，标识是占位的，都由 scripts/embed-tolo-ui.sh 换掉。
#
#   scripts/build-tolo-ui.sh --source <tolo 源码目录>
#   TOLO_UI_CHECK=1：带上自检要的入口（ToloSelfCheck.swift）。正式包不带。
#
# tolo 的 tools/embedded-ui/build.sh 要的环境变量照传：CARGO_HOME、NSH_BIN、PATH 里的 cargo。
set -euo pipefail

cd "$(dirname "$0")/.."
[ $# -eq 2 ] && [ "$1" = --source ] || { sed -n '2,8p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }
out="$PWD/build/tolo-ui"
rm -rf "$out"
sh "$2/tools/embedded-ui/build.sh" "$out/library"
python3 scripts/check-tolo-calls.py "$2" "$out/library/resources/capabilities.json"
c="$out/ToloUI.appex/Contents"
mkdir -p "$c/MacOS" "$c/Frameworks" "$c/Resources"
xcrun swiftc -O ${TOLO_UI_CHECK:+-D DEBUG} -swift-version 5 -default-isolation MainActor -target arm64-apple-macos15.0 -parse-as-library -module-name ToloUI \
  ToloUI/ToloUI.swift uTerm/Features/Tolo/ToloUIConnection.swift uTerm/Features/Tolo/ToloShortcut.swift -import-objc-header "$out/library/toloui.h" -L "$out/library" -ltoloui \
  -Xlinker -rpath -Xlinker @loader_path/../Frameworks -Xlinker -e -Xlinker _EXExtensionMain -o "$c/MacOS/ToloUI"
cp ToloUI/Info.plist "$c/Info.plist"
mv "$out/library/libtoloui.dylib" "$c/Frameworks/"
mv "$out/library/resources" "$c/Resources/tolo"
rm -r "$out/library"
python3 scripts/check-case-names.py "$out"
echo "build/tolo-ui 准备好了（$(du -sh "$out" | cut -f1)）"
