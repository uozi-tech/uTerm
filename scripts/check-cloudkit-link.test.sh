#!/bin/bash
# check-cloudkit-link.sh 的自测：现编三个小程序，离线，不运行它们。
set -euo pipefail
check="$(cd "$(dirname "$0")" && pwd)/check-cloudkit-link.sh"
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
echo 'int main(void) { return 0; }' > "$work/main.c"
app() { mkdir -p "$work/$1.app/Contents/MacOS"; echo "$work/$1.app"; }
fail() { echo "FAIL $1" >&2; exit 1; }
xcrun clang "$work/main.c" -o "$(app without)/Contents/MacOS/uTerm" -Wl,-needed_framework,CoreData
xcrun clang "$work/main.c" -o "$(app with)/Contents/MacOS/uTerm" -Wl,-needed_framework,CloudKit
xcrun clang "$work/main.c" -o "$(app debug)/Contents/MacOS/uTerm"
xcrun clang -dynamiclib "$work/main.c" -o "$work/debug.app/Contents/MacOS/uTerm.debug.dylib" -Wl,-needed_framework,CloudKit
! "$check" "$work/without.app" 2>/dev/null || fail "没链接的应该拦下"
"$check" "$work/with.app" || fail "链接了的应该过"
"$check" "$work/debug.app" || fail "调试版看 uTerm.debug.dylib"
echo "check-cloudkit-link: ok"
