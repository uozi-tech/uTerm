#!/usr/bin/env bash
# 按 vendor/markdown-core/MDCORE.lock 把 Markdown 核心的 MDCore.xcframework 放进 Packages/MarkdownCore/BinaryTarget/。
#
# 二进制不进版本库。清单里记着 zip 的文件名和 sha256；这个脚本从本地目录取 zip、校验、解开。已经是清单要的那一份就
# 什么都不做（看 BinaryTarget/MDCore.xcframework.stamp），所以挂在每次构建前面。做法照终端引擎（fetch-ghostty-engine.sh）。
#
#   fetch-mdcore.sh                 取 / 校验 / 解开；已是最新时不动
#   fetch-mdcore.sh --check         只核对，不改任何东西；不是最新就非零退出
#   fetch-mdcore.sh --print KEY     打印清单里某一项的值
#   fetch-mdcore.sh --source-hash   打印 vendor/markdown-core 源码的摘要（清单的 source_sha256 就是它）
#
# zip 从哪来：环境变量 UTERM_MDCORE_ARTIFACTS 或 --from。都没有、找不到 zip、或者源码和出 zip 时的不一样（清单的
# source_sha256）时退出 3，make mdcore 据此退到从源码现编（scripts/build-mdcore.sh）。其余错误退出 1。
# 本机现编的（stamp 是 `local-build <mdcore_version> <源码摘要> <最低 macOS>`）也算就位：版本、源码和最低系统都没变就不动、
# 不去找 zip。
# 测试用：--lock PATH 换清单，--dest DIR 换输出目录，--source DIR 换源码目录。
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
LOCK="$REPO_ROOT/vendor/markdown-core/MDCORE.lock"
SOURCE="$REPO_ROOT/vendor/markdown-core"
DEST="$REPO_ROOT/Packages/MarkdownCore/BinaryTarget"
FROM="${UTERM_MDCORE_ARTIFACTS:-}"
MODE=fetch
PRINT_KEY=

usage() {
	cat >&2 <<'EOF'
Usage: fetch-mdcore.sh [--check | --print KEY | --source-hash] [--from DIR] [--lock PATH] [--dest DIR] [--source DIR]
EOF
	exit 2
}

while [ "$#" -gt 0 ]; do
	case "$1" in
		--check)       MODE=check; shift ;;
		--print)       [ "$#" -ge 2 ] || usage; MODE=print; PRINT_KEY="$2"; shift 2 ;;
		--source-hash) MODE=hash; shift ;;
		--from)        [ "$#" -ge 2 ] || usage; FROM="$2"; shift 2 ;;
		--lock)        [ "$#" -ge 2 ] || usage; LOCK="$2"; shift 2 ;;
		--dest)        [ "$#" -ge 2 ] || usage; DEST="$2"; shift 2 ;;
		--source)      [ "$#" -ge 2 ] || usage; SOURCE="$2"; shift 2 ;;
		*) usage ;;
	esac
done

die() { echo "fetch-mdcore: $*" >&2; exit 1; }

# 源码摘要：每个文件的相对路径和 sha256，按路径排好再整体求一次 sha256。文档（*.md）、LICENSE 和清单不算：
# 改说明不用重编。
source_hash() {
	[ -d "$SOURCE" ] || die "找不到源码目录 $SOURCE"
	(cd "$SOURCE" && find . -type f ! -name '*.md' ! -name 'LICENSE' ! -name 'MDCORE.lock' ! -name '.DS_Store' -print0 \
		| LC_ALL=C sort -z | xargs -0 /usr/bin/shasum -a 256) | /usr/bin/shasum -a 256 | awk '{print $1}'
}

if [ "$MODE" = hash ]; then
	source_hash
	exit 0
fi

[ -f "$LOCK" ] || die "找不到清单 $LOCK"

# 读清单里的一项；没有这一项时输出空串。
lock_value() {
	sed -n -E "s/^$1=(.*)$/\1/p" "$LOCK" | head -n1 | sed -E 's/[[:space:]]+$//'
}

if [ "$MODE" = print ]; then
	value="$(lock_value "$PRINT_KEY")"
	[ -n "$value" ] || die "清单 $LOCK 里没有 $PRINT_KEY"
	printf '%s\n' "$value"
	exit 0
fi

sha256_of() { /usr/bin/shasum -a 256 "$1" | awk '{print $1}'; }

zip="$(lock_value mdcore_zip)"
sha="$(lock_value mdcore_sha256)"
dir="$(lock_value mdcore_dir)"
version="$(lock_value mdcore_version)"
expected_source="$(lock_value source_sha256)"
min_os="$(lock_value macos_deployment_target)"
[ -n "$zip" ] && [ -n "$sha" ] && [ -n "$dir" ] && [ -n "$version" ] || die "清单 $LOCK 里 mdcore_zip / mdcore_sha256 / mdcore_dir / mdcore_version 不全"
case "$dir" in */*|.*) die "清单里 mdcore_dir 不能带路径：$dir" ;; esac
case "$dir" in *.xcframework) ;; *) die "清单里 mdcore_dir 要以 .xcframework 结尾：$dir" ;; esac

current_source="$(source_hash)"
# 清单里的 zip 能用：sha256 是一个真的值，而且出 zip 时的源码就是现在这一份。
zip_applies() {
	case "$sha" in *[!0-9a-f]*|'') return 1 ;; esac
	[ "${#sha}" -eq 64 ] && [ "$expected_source" = "$current_source" ]
}

# 已经就位：目录是真目录、里面有 Info.plist，stamp 是清单的 zip（且 zip 还适用），或是本机按同一版本、同一份源码、
# 同一个最低系统现编的（只改清单的 macos_deployment_target 也要重编）。
is_current() {
	[ -d "$DEST/$dir" ] && [ ! -L "$DEST/$dir" ] && [ -f "$DEST/$dir/Info.plist" ] && [ -f "$DEST/$dir.stamp" ] || return 1
	local stamp
	stamp="$(cat "$DEST/$dir.stamp")"
	{ [ "$stamp" = "$sha" ] && zip_applies; } || [ "$stamp" = "local-build $version $current_source $min_os" ]
}

if is_current; then
	case "$(cat "$DEST/$dir.stamp")" in
		local-build*) echo "$dir 是本机现编的 $version" ;;
		*) echo "$dir 已是清单要的那一份（${sha:0:12}…）" ;;
	esac
	exit 0
fi
if [ "$MODE" = check ]; then
	echo "fetch-mdcore: $DEST/$dir 不是清单要的那一份，跑 make mdcore" >&2
	exit 1
fi

if ! zip_applies; then
	echo "fetch-mdcore: 清单里的 zip 不是用现在这份源码编的（source_sha256 对不上，或还没出过 zip），改为现编。" >&2
	exit 3
fi
if [ -z "$FROM" ]; then
	echo "fetch-mdcore: 没有指定放 zip 的目录（UTERM_MDCORE_ARTIFACTS / --from）。
  清单要 ${zip}（sha256 ${sha}）；没有 zip 就从源码现编：make mdcore-build（scripts/build-mdcore.sh）。" >&2
	exit 3
fi
src="$FROM/$zip"
if [ ! -f "$src" ]; then
	echo "fetch-mdcore: 找不到 ${src}（sha256 ${sha}）；没有 zip 就从源码现编：make mdcore-build。" >&2
	exit 3
fi
actual="$(sha256_of "$src")"
[ "$actual" = "$sha" ] || die "$src 的 sha256 对不上
  清单：$sha
  实际：$actual
  不解包。zip 换过的话，连同 MDCORE.lock 的 mdcore_version 一起改。"

mkdir -p "$DEST"
work="$(mktemp -d "$DEST/.fetch.XXXXXX")"
# shellcheck disable=SC2064
trap "rm -rf '$work'" EXIT
/usr/bin/ditto -x -k "$src" "$work"
found="$(find "$work" -mindepth 1 -maxdepth 1 -type d -name '*.xcframework' | head -n2)"
[ -n "$found" ] && [ "$(printf '%s\n' "$found" | wc -l | tr -d ' ')" = 1 ] \
	|| die "$src 里不是正好一个顶层的 .xcframework 目录"
[ -f "$found/Info.plist" ] || die "$src 解出来的 $(basename "$found") 里没有 Info.plist"

rm -f "$DEST/$dir.stamp"
rm -rf "${DEST:?}/$dir"
mv "$found" "$DEST/$dir"
printf '%s\n' "$sha" > "$DEST/$dir.stamp"
rm -rf "$work"
trap - EXIT
echo "$dir ← ${src}（${sha:0:12}…）"
