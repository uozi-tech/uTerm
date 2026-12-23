#!/usr/bin/env bash
# 从 vendor/markdown-core 的源码现编 Markdown 核心，装成 Packages/MarkdownCore/BinaryTarget/MDCore.xcframework。
#
#   build-mdcore.sh                   编、装进 BinaryTarget/，stamp 记 `local-build <mdcore_version> <源码摘要> <最低 macOS>`
#   build-mdcore.sh --pack DIR        另外把 xcframework 打成清单里的 zip 名放进 DIR，打印 sha256 与源码摘要（换清单用）
#   build-mdcore.sh --no-install      只编（配 --pack 出 zip 用），不动 BinaryTarget/
#
# macOS 的编译是上游的 build.sh（Odin + Xcode 的 clang / metal），这里只定架构和最低系统（清单的 archs、macos_deployment_target）、
# 编前核对公式库的 sha256。iOS（真机、模拟器，清单的 ios_deployment_target）上游没有，照 build.sh 的步骤在这里编：
# 着色器、Odin（-subtarget）、md4c 各按那个平台编；公式库没有 iOS 版，换成 scripts/mdcore/math_stub.c（公式画成源码）。
# 最后把几个平台的 libmdcore.a 和头文件包成一个 xcframework。头文件放在 Headers/MDCore/ 下一层：几个 xcframework 的
# Headers 会拷进同一个 include 目录，module.modulemap 放在顶层会和别人的撞（ghostty-vt 的就在顶层）。
# 需要 Odin（brew install odin）。工作目录 build/mdcore-build（make clean 清掉）。
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
SOURCE="$REPO_ROOT/vendor/markdown-core"
DEST="$REPO_ROOT/Packages/MarkdownCore/BinaryTarget"
WORK="$REPO_ROOT/build/mdcore-build"
FETCH="$SCRIPT_DIR/fetch-mdcore.sh"
PACK=
INSTALL=1

while [ "$#" -gt 0 ]; do
	case "$1" in
		--pack)       [ "$#" -ge 2 ] || { echo "--pack 要一个目录" >&2; exit 2; }; PACK="$2"; shift 2 ;;
		--no-install) INSTALL=0; shift ;;
		*) echo "Usage: build-mdcore.sh [--pack DIR] [--no-install]" >&2; exit 2 ;;
	esac
done

die() { echo "build-mdcore: $*" >&2; exit 1; }
lock() { "$FETCH" --print "$1"; }

version="$(lock mdcore_version)"
dir="$(lock mdcore_dir)"
archs="$(lock archs)"
min_os="$(lock macos_deployment_target)"
ios_min="$(lock ios_deployment_target)"
ratex_sha="$(lock ratex_lib_sha256)"

# Xcode 的构建阶段、make 的子进程里不一定有 Homebrew 的 PATH。
PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"
command -v odin >/dev/null || die "要 Odin 编译器：brew install odin"
odin_now="$(odin version | awk '{print $NF}')"
[ "$odin_now" = "$(lock odin_version)" ] \
	|| echo "build-mdcore: 注意，本机的 Odin 是 ${odin_now}，清单记的是 $(lock odin_version)（只提示，照编）" >&2

actual="$(/usr/bin/shasum -a 256 "$SOURCE/pkg/ratex/lib/libmdcore_math.a" | awk '{print $1}')"
[ "$actual" = "$ratex_sha" ] || die "pkg/ratex/lib/libmdcore_math.a 的 sha256 对不上
  清单：$ratex_sha
  实际：$actual"

source_sha="$("$FETCH" --source-hash)"

rm -rf "$WORK"
mkdir -p "$WORK/lib" "$WORK/headers/MDCore"
echo "编 ${version}（${archs}，macOS ${min_os}）…"
ARCHS="$archs" MACOSX_DEPLOYMENT_TARGET="$min_os" /bin/sh "$SOURCE/build.sh" "$WORK/lib"
lib="$WORK/lib/libmdcore.a"
[ -f "$lib" ] || die "上游 build.sh 没编出 libmdcore.a"
for arch in $archs; do
	lipo "$lib" -verify_arch "$arch" || die "libmdcore.a 里没有 ${arch}"
done
# 只有一个架构时上游的 lipo -create 也包成了胖文件：拆回普通的静态库（ar、nm 直接能看）。
if [ "$(echo $archs | wc -w | tr -d ' ')" = 1 ]; then
	lipo -thin "$archs" "$lib" -output "$lib.thin" && mv "$lib.thin" "$lib"
fi
# 导出的 C 接口都在：头文件里声明的每个 mdcore_* 都要有定义。
missing="$(comm -23 \
	<(grep -oE '\bmdcore_[a-z_0-9]+\(' "$SOURCE/include/mdcore.h" | tr -d '(' | sort -u) \
	<(nm -gU "$lib" 2>/dev/null | awk 'NF==3 {print $3}' | sed 's/^_//' | grep '^mdcore_' | sort -u))"
[ -z "$missing" ] || die "libmdcore.a 里缺这些函数：$missing"

# iOS：真机、模拟器各一份（都只有 arm64）。步骤同上游 build.sh，SDK、最低系统、Odin 的 subtarget 换成 iOS 的。
build_ios() {
	local sdk="$1" subtarget="$2" clang_target="$3"
	local work="$WORK/$sdk"
	mkdir -p "$work/pkg/ratex"
	cp -R "$SOURCE/src" "$work/src"
	cp -R "$SOURCE/extensions" "$work/extensions"
	cp -R "$SOURCE/pkg/diagram" "$work/pkg/diagram"
	cp -R "$SOURCE/pkg/ratex/fonts" "$work/pkg/ratex/fonts"
	xcrun -sdk "$sdk" metal -O2 -target "air64-apple-$clang_target" \
		"$SOURCE/src/renderer/shaders/quad.metal" -o "$work/src/renderer/quad.metallib"
	odin build "$work/src" -build-mode:static -no-entry-point -o:speed -source-code-locations:filename \
		-target:darwin_arm64 -subtarget:"$subtarget" -minimum-os-version:"$ios_min" -out:"$work/odin.a"
	for file in md4c entity; do
		xcrun -sdk "$sdk" clang -c -O2 -target "arm64-apple-$clang_target" \
			-Dmd_parse=mdcore_md_parse -Dentity_lookup=mdcore_entity_lookup \
			-Dmd_footnote_label_hash=mdcore_md_footnote_label_hash \
			-Dmd_footnote_label_same=mdcore_md_footnote_label_same \
			"$SOURCE/pkg/md4c/$file.c" -o "$work/$file.o"
	done
	xcrun -sdk "$sdk" clang -c -O2 -target "arm64-apple-$clang_target" "$SCRIPT_DIR/mdcore/math_stub.c" -o "$work/math.o"
	mkdir -p "$work/lib"
	libtool -static -no_warning_for_no_symbols -o "$work/lib/libmdcore.a" \
		"$work/odin.a" "$work/md4c.o" "$work/entity.o" "$work/math.o"
}
echo "编 iOS（真机、模拟器，iOS ${ios_min}）…"
build_ios iphoneos iphone "ios$ios_min"
build_ios iphonesimulator iphonesimulator "ios$ios_min-simulator"

cp "$SOURCE/include/mdcore.h" "$SOURCE/include/module.modulemap" "$WORK/headers/MDCore/"
slices=()
for one in "$lib" "$WORK/iphoneos/lib/libmdcore.a" "$WORK/iphonesimulator/lib/libmdcore.a"; do
	missing="$(comm -23 \
		<(grep -oE '\bmdcore_[a-z_0-9]+\(' "$SOURCE/include/mdcore.h" | tr -d '(' | sort -u) \
		<(nm -gU "$one" 2>/dev/null | awk 'NF==3 {print $3}' | sed 's/^_//' | grep '^mdcore_' | sort -u))"
	[ -z "$missing" ] || die "$one 里缺这些函数：$missing"
	slices+=(-library "$one" -headers "$WORK/headers")
done
xcodebuild -create-xcframework "${slices[@]}" -output "$WORK/$dir" >/dev/null
[ -f "$WORK/$dir/Info.plist" ] || die "xcodebuild -create-xcframework 没出 $dir"

if [ -n "$PACK" ]; then
	mkdir -p "$PACK"
	zip="$(lock mdcore_zip)"
	rm -f "$PACK/$zip"
	(cd "$WORK" && /usr/bin/ditto -c -k --keepParent "$dir" "$PACK/$zip")
	echo "zip：$PACK/$zip"
	echo "mdcore_sha256=$(/usr/bin/shasum -a 256 "$PACK/$zip" | awk '{print $1}')"
	echo "source_sha256=$source_sha"
fi

if [ "$INSTALL" = 1 ]; then
	mkdir -p "$DEST"
	rm -f "$DEST/$dir.stamp"
	rm -rf "${DEST:?}/$dir"
	mv "$WORK/$dir" "$DEST/$dir"
	printf 'local-build %s %s %s\n' "$version" "$source_sha" "$min_os" > "$DEST/$dir.stamp"
	echo "$dir ← 本机现编（${version}）"
fi
