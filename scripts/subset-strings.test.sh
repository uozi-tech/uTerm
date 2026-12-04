#!/usr/bin/env bash
# scripts/subset-strings.py 的离线自测：造一个小目录和一份「Xcode 编出的全量」，核子集的内容与收尾。
set -euo pipefail
cd "$(dirname "$0")/.."
tool="/usr/bin/python3 -I scripts/subset-strings.py"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

cat > "$tmp/Localizable.xcstrings" <<'EOF'
{
  "sourceLanguage" : "zh-Hans",
  "strings" : {
    "打开" : { "localizations" : {
      "en" : { "stringUnit" : { "state" : "translated", "value" : "Open" } },
      "ja" : { "stringUnit" : { "state" : "translated", "value" : "開く" } } } },
    "关闭" : { "localizations" : {
      "en" : { "stringUnit" : { "state" : "translated", "value" : "Close" } },
      "ja" : { "stringUnit" : { "state" : "translated", "value" : "閉じる" } } } },
    "%lld 台主机" : { "localizations" : {
      "en" : { "variations" : { "plural" : {
        "one" : { "stringUnit" : { "state" : "translated", "value" : "%lld host" } },
        "other" : { "stringUnit" : { "state" : "translated", "value" : "%lld hosts" } } } } },
      "ja" : { "stringUnit" : { "state" : "translated", "value" : "%lld 台のホスト" } } } },
    "%lld 个文件" : { "localizations" : {
      "en" : { "variations" : { "plural" : {
        "one" : { "stringUnit" : { "state" : "translated", "value" : "%lld file" } },
        "other" : { "stringUnit" : { "state" : "translated", "value" : "%lld files" } } } } },
      "ja" : { "stringUnit" : { "state" : "translated", "value" : "%lld 個のファイル" } } } }
  },
  "version" : "1.0"
}
EOF

# 包里原有的全量（Xcode 编的），外加一个不归这个脚本管的文件。
res="$tmp/App.app/Contents/Resources"
mkdir -p "$res"
xcrun xcstringstool compile "$tmp/Localizable.xcstrings" --output-directory "$res"
mkdir -p "$res/zh-Hans.lproj"
for lang in en ja zh-Hans; do echo '"CFBundleName" = "x";' > "$res/$lang.lproj/InfoPlist.strings"; done
[ -f "$res/en.lproj/Localizable.stringsdict" ] || fail "夹具：全量里应有 en 的 stringsdict"

stringsdata() { # <目录> <源文件名> <键…>
  local dir=$1 source=$2; shift 2
  mkdir -p "$dir/arm64"
  /usr/bin/python3 -I -c '
import json, sys
print(json.dumps({"source": sys.argv[1], "tables": {"Localizable": [{"key": k} for k in sys.argv[2:]]}, "version": 1}, ensure_ascii=False))
' "/src/$source" "$@" > "$dir/arm64/${source%.swift}.stringsdata"
}
value() { # <语言> <文件> <键>
  /usr/bin/python3 -I -c '
import plistlib, sys
with open(sys.argv[1], "rb") as handle:
    print(plistlib.load(handle).get(sys.argv[2], "<缺>"))
' "$res/$1.lproj/$2" "$3"
}
run() { $tool --catalog "$tmp/Localizable.xcstrings" --resources "$res" --work-dir "$tmp/work" "$@"; }

# 1. 只留用到的键，值与全量一致；没用到复数的语言文件删掉；不归它管的文件不动。
used="$tmp/used"
stringsdata "$used" A.swift "打开" "没进目录的新文案"
out=$(run --stringsdata-dir "$used" --binary 2>&1) || fail "应成功：$out"
[[ "$out" == *"留 1 / 4 条"* ]] || fail "应留 1 条：$out"
[[ "$out" == *"没进目录的新文案"* ]] || fail "目录里没有的键应给 warning：$out"
[ "$(value en Localizable.strings 打开)" = "Open" ] || fail "en 应留着「打开」"
[ "$(value ja Localizable.strings 打开)" = "開く" ] || fail "ja 应留着「打开」"
[ "$(value en Localizable.strings 关闭)" = "<缺>" ] || fail "没用到的「关闭」应去掉"
[ ! -e "$res/en.lproj/Localizable.stringsdict" ] || fail "没用到复数时 stringsdict 应删掉"
[ -f "$res/en.lproj/InfoPlist.strings" ] || fail "InfoPlist.strings 不该动"
head -c 6 "$res/en.lproj/Localizable.strings" | grep -q bplist || fail "--binary 应写二进制 plist"

# 2. 源语言没有条目也留一份空的 Localizable.strings：.lproj 空了系统会当这种语言不支持。
[ -f "$res/zh-Hans.lproj/Localizable.strings" ] || fail "zh-Hans 应有占位的 Localizable.strings"
plutil -lint "$res/zh-Hans.lproj/Localizable.strings" >/dev/null || fail "占位文件应是合法 plist"

# 3. 内容没变再跑一次不写文件（增量构建不重新签名）。
stamp() { stat -f '%m %N' "$res"/*.lproj/Localizable.strings*; }
before=$(stamp); sleep 1
out=$(run --stringsdata-dir "$used" --binary 2>&1)
[[ "$out" == *"无变化"* ]] || fail "第二次应无变化：$out"
[ "$before" = "$(stamp)" ] || fail "内容没变不应重写文件"

# 4. 代码里新用了一条目录里已有的文案：从目录重新算，不依赖上一次的产物。
stringsdata "$used" B.swift "%lld 台主机" "关闭"
out=$(run --stringsdata-dir "$used" --binary 2>&1)
[[ "$out" == *"留 3 / 4 条"* ]] || fail "应留 3 条：$out"
[ "$(value en Localizable.strings 关闭)" = "Close" ] || fail "新用到的「关闭」应补回来"
/usr/bin/python3 -I -c '
import plistlib, sys
with open(sys.argv[1], "rb") as handle:
    table = plistlib.load(handle)
assert list(table) == ["%lld 台主机"], list(table)
' "$res/en.lproj/Localizable.stringsdict" || fail "en 的 stringsdict 应只有用到的那条复数"

# 5. 不带 --binary 写成文本 plist。
run --stringsdata-dir "$used" >/dev/null 2>&1
head -c 5 "$res/en.lproj/Localizable.strings" | grep -q '<?xml' || fail "不带 --binary 应写 XML plist"
[ "$(value ja Localizable.strings 关闭)" = "閉じる" ] || fail "XML 的内容应一致"

# 6. 没有源文件的 .stringsdata（SWIFT_EMIT_LOC_STRINGS 没开）要报错，不能悄悄把翻译清空。
empty="$tmp/empty"
mkdir -p "$empty/arm64"
echo '{"source": "ExtractedAppShortcutsMetadata", "tables": {}, "version": 2}' > "$empty/arm64/ExtractedAppShortcutsMetadata.stringsdata"
out=$(run --stringsdata-dir "$empty" 2>&1) && fail "没有源文件的 .stringsdata 应失败"
[[ "$out" == *"SWIFT_EMIT_LOC_STRINGS"* ]] || fail "报错里应提 SWIFT_EMIT_LOC_STRINGS：$out"
[ "$(value en Localizable.strings 关闭)" = "Close" ] || fail "失败时不应动包里的文案"

echo "subset-strings 自测全部通过"
