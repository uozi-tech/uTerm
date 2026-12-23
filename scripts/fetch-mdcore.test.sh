#!/usr/bin/env bash
# fetch-mdcore.sh 的自测。全离线：在临时目录里造假的源码、假的 xcframework zip 和一份清单，不碰仓库里的 BinaryTarget/，
# 也不需要 Odin。最后只读地核一遍仓库里那份 MDCORE.lock 的形状和它记的源码摘要。
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
FETCH="$SCRIPT_DIR/fetch-mdcore.sh"
fail=0

ok()  { echo "ok: $1"; }
bad() { echo "FAIL: $1"; fail=1; }
assert_eq() { if [ "$1" = "$2" ]; then ok "$3"; else bad "$3（要 '$2'，实际 '$1'）"; fi; }

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
src="$tmp/artifacts"; dest="$tmp/BinaryTarget"; lock="$tmp/MDCORE.lock"; source="$tmp/source"
mkdir -p "$src" "$source/src"
printf 'package core\n' > "$source/src/core.odin"
printf '# 说明\n' > "$source/README.md"

make_zip() { # <zip 文件名> <内容标记>
	local stage="$tmp/stage.$RANDOM"
	mkdir -p "$stage/MDCore.xcframework/macos-arm64"
	printf '<plist/>\n' > "$stage/MDCore.xcframework/Info.plist"
	printf '%s\n' "$2" > "$stage/MDCore.xcframework/macos-arm64/marker"
	(cd "$stage" && /usr/bin/ditto -c -k --keepParent MDCore.xcframework "$src/$1")
	rm -rf "$stage"
}
sha() { /usr/bin/shasum -a 256 "$1" | awk '{print $1}'; }
run() { "$FETCH" --lock "$lock" --dest "$dest" --source "$source" --from "$src" "$@"; }
source_sha() { "$FETCH" --source "$source" --source-hash; }
write_lock() { # <zip> <sha> <source sha>
	cat > "$lock" <<EOF
mdcore_version=test-core+p0
macos_deployment_target=15.0
source_sha256=$3
mdcore_zip=$1
mdcore_sha256=$2
mdcore_dir=MDCore.xcframework
EOF
}
status() { local rc=0; run "$@" >/dev/null 2>&1 || rc=$?; echo "$rc"; }

make_zip a.zip core-a
write_lock a.zip "$(sha "$src/a.zip")" "$(source_sha)"

# 1. 还没取过：--check 失败，且不创建任何东西。
assert_eq "$(status --check)" 1 "--check 在空目录上失败"
[ ! -e "$dest" ] && ok "--check 不创建输出目录" || bad "--check 创建了输出目录"

# 2. 取：解到位，stamp 记 zip 的 sha256；再跑一次不动，zip 不在也行。
assert_eq "$(status)" 0 "取 zip"
assert_eq "$(cat "$dest/MDCore.xcframework/macos-arm64/marker")" core-a "xcframework 解到位"
assert_eq "$(cat "$dest/MDCore.xcframework.stamp")" "$(sha "$src/a.zip")" "stamp 记的是 zip 的 sha256"
touch "$dest/MDCore.xcframework/untouched"
mv "$src" "$src.away"
assert_eq "$(status)" 0 "已是最新时不需要 zip 在场"
[ -f "$dest/MDCore.xcframework/untouched" ] && ok "已是最新时不重解" || bad "已是最新时重解了"
mv "$src.away" "$src"

# 3. 文档变了不算源码变了。
printf '# 改了说明\n' > "$source/README.md"
assert_eq "$(status --check)" 0 "只改 *.md 不用重编"

# 4. 源码变了（打了补丁）、清单的 zip 没换：zip 不再适用，退出 3（make mdcore 退到现编），原来那份留着。
printf 'package core // patched\n' > "$source/src/core.odin"
assert_eq "$(status --check)" 1 "源码变了 --check 失败"
assert_eq "$(status)" 3 "源码变了退出 3"
[ -f "$dest/MDCore.xcframework/untouched" ] && ok "退出 3 时原来那份留着" || bad "退出 3 时动了原来那份"

# 5. 本机按同一版本、同一份源码、同一个最低系统现编的：算就位；最低系统不同、源码再变都不算。
printf 'local-build test-core+p0 %s 26.0\n' "$(source_sha)" > "$dest/MDCore.xcframework.stamp"
assert_eq "$(status --check)" 1 "最低系统和清单不同的现编不算就位"
printf 'local-build test-core+p0 %s 15.0\n' "$(source_sha)" > "$dest/MDCore.xcframework.stamp"
assert_eq "$(status --check)" 0 "本机现编的算就位"
printf 'package core // patched again\n' > "$source/src/core.odin"
assert_eq "$(status --check)" 1 "现编之后源码又变了就不算"

# 6. 清单换成新源码出的 zip：换掉。
make_zip b.zip core-b
write_lock b.zip "$(sha "$src/b.zip")" "$(source_sha)"
assert_eq "$(status)" 0 "清单换了 zip 就取新的"
assert_eq "$(cat "$dest/MDCore.xcframework/macos-arm64/marker")" core-b "换成新的那份"
[ ! -e "$dest/MDCore.xcframework/untouched" ] && ok "旧的那份整个换掉" || bad "旧的那份里的文件还在"

# 7. sha256 对不上：退出 1，不解包、原来的留着。
write_lock a.zip "$(printf 'x' | /usr/bin/shasum -a 256 | awk '{print $1}')" "$(source_sha)"
assert_eq "$(status)" 1 "sha256 对不上退出 1"
assert_eq "$(cat "$dest/MDCore.xcframework/macos-arm64/marker")" core-b "对不上时原来的留着"

# 8. 没有放 zip 的目录、zip 不在：退出 3。
write_lock c.zip "$(sha "$src/a.zip")" "$(source_sha)"
assert_eq "$(status)" 3 "zip 不在退出 3"
rc=0; "$FETCH" --lock "$lock" --dest "$dest" --source "$source" >/dev/null 2>&1 || rc=$?
assert_eq "$rc" 3 "没指定目录退出 3"

# 9. 仓库里的清单：键都在、sha256 形状对、记的源码摘要就是现在 vendor/markdown-core 的。
repo_lock="$REPO_ROOT/vendor/markdown-core/MDCORE.lock"
for key in mdcore_version upstream_repo upstream_commit odin_version archs macos_deployment_target ratex_lib_sha256 \
	source_sha256 mdcore_zip mdcore_sha256 mdcore_dir; do
	"$FETCH" --lock "$repo_lock" --print "$key" >/dev/null 2>&1 && ok "清单有 $key" || bad "清单缺 $key"
done
for key in ratex_lib_sha256 source_sha256 mdcore_sha256; do
	value="$("$FETCH" --lock "$repo_lock" --print "$key")"
	[[ "$value" =~ ^[0-9a-f]{64}$ ]] && ok "$key 是 64 位小写十六进制" || bad "$key 形状不对：$value"
done
assert_eq "$("$FETCH" --source-hash)" "$("$FETCH" --lock "$repo_lock" --print source_sha256)" \
	"清单的 source_sha256 就是 vendor/markdown-core 现在的摘要（改了源码要重出 zip）"
assert_eq "$(/usr/bin/shasum -a 256 "$REPO_ROOT/vendor/markdown-core/pkg/ratex/lib/libmdcore_math.a" | awk '{print $1}')" \
	"$("$FETCH" --lock "$repo_lock" --print ratex_lib_sha256)" "公式库的 sha256 和清单一致"

exit "$fail"
