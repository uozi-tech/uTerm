#!/bin/bash
# 主程序直接链接了 CloudKit 才算过。macOS 的沙盒只给链接了它的 App 放行 iCloud 服务（com.apple.cloudd，
# 见 /System/Library/Sandbox/Profiles/frameworks.sb）。我们只经 SwiftData 用它，不写明就不会链接：
# 签名、权限都对，iCloud 同步却一直连不上（2026-12-29 查到，2.7.0 到 3.2.0 都这样）。
#   scripts/check-cloudkit-link.sh <uTerm.app>
set -euo pipefail
app="${1:?用法：check-cloudkit-link.sh <uTerm.app>}"
framework=/System/Library/Frameworks/CloudKit.framework/
# 调试版的代码在 uTerm.debug.dylib 里，主程序只是个壳。
for file in "$app/Contents/MacOS/uTerm" "$app/Contents/MacOS/uTerm.debug.dylib"; do
  # 先存下来再找：管道里 grep 提前退出会让 otool 报错。
  if [ -f "$file" ]; then libraries="$(/usr/bin/otool -L "$file")"; [[ "$libraries" != *"$framework"* ]] || exit 0; fi
done
echo "error: 主程序没有链接 CloudKit，iCloud 同步会被沙盒拦下。uTerm target 的 OTHER_LDFLAGS 要有 -Wl,-needed_framework,CloudKit" >&2
exit 1
