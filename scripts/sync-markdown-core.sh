#!/usr/bin/env bash
# 把上游 pluk-inc/markdown-preview 的 markdown-core/ 同步进 vendor/markdown-core/（只取编译要的部分）。
#
#   scripts/sync-markdown-core.sh <上游仓库的检出目录>
#
# 检出要停在 MDCORE.lock 的 upstream_commit 上（脚本核对）；升级时先改清单的 upstream_commit，再跑这个。
# 不取的（编译用不到、体积大）：上游的测试（*_test.odin、testdata/、test.sh）、两个对照工具（pkg/diagram/oracle、
# extensions/syntax/oracle）、跑分（bench/、BENCHMARKS.md、pkg/diagram/bench）。我们自己的文件（MDCORE.lock、
# UTERM-PATCHES.md、BUILD.md、patches/）不动；LICENSE 取上游仓库根目录的那份。同步之后按编号重放 patches/ 下的补丁
# （放不上就停下），再更新清单的 source_sha256（scripts/fetch-mdcore.sh --source-hash）、出 zip。
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
DEST="$REPO_ROOT/vendor/markdown-core"
UPSTREAM="${1:?usage: sync-markdown-core.sh <markdown-preview 的检出目录>}"

want="$("$SCRIPT_DIR/fetch-mdcore.sh" --print upstream_commit)"
have="$(git -C "$UPSTREAM" rev-parse HEAD)"
[ "$have" = "$want" ] || { echo "sync-markdown-core: 检出在 $have，清单要 $want" >&2; exit 1; }
[ -f "$UPSTREAM/markdown-core/include/mdcore.h" ] || { echo "sync-markdown-core: $UPSTREAM 里没有 markdown-core/" >&2; exit 1; }

rsync -a --delete \
	--exclude='/MDCORE.lock' --exclude='/UTERM-PATCHES.md' --exclude='/BUILD.md' --exclude='/LICENSE' --exclude='/patches/' \
	--exclude='bench/' --exclude='/BENCHMARKS.md' --exclude='/test.sh' \
	--exclude='*_test.odin' --exclude='testdata/' --exclude='oracle/' --exclude='/pkg/ratex/target/' \
	--exclude='.DS_Store' \
	"$UPSTREAM/markdown-core/" "$DEST/"
cp "$UPSTREAM/LICENSE" "$DEST/LICENSE"
for patch in "$DEST"/patches/*.patch; do
	[ -e "$patch" ] || continue
	patch -d "$DEST" -p1 --forward --batch < "$patch" >/dev/null \
		|| { echo "sync-markdown-core: 补丁放不上：$(basename "$patch")，照上游改动手改后重新生成" >&2; exit 1; }
	echo "补丁：$(basename "$patch")"
done
echo "vendor/markdown-core ← $UPSTREAM/markdown-core（${want:0:8}）"
echo "源码摘要：$("$SCRIPT_DIR/fetch-mdcore.sh" --source-hash)"
