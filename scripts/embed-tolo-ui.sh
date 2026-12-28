#!/bin/sh
# 把 build/tolo-ui/ToloUI.appex 放进 App，标识换成这个 App 的，声明扩展点，签名。App 构建和试验包都用它。
#   scripts/embed-tolo-ui.sh <扩展> <App> <App 的标识> [签名证书] [codesign 的其他参数…]
set -eu
here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
source=$1 app=$2 id=$3 identity=${4:-}
[ $# -lt 4 ] && shift $# || shift 4
extensions="$app/Contents/Extensions"
/bin/rm -rf "$extensions/ToloUI.appex" "$extensions"/*.tolo-ui.appextensionpoint
[ -d "$source" ] || exit 0
/bin/mkdir -p "$extensions"
/usr/bin/ditto "$source" "$extensions/ToloUI.appex"
/usr/bin/sed -i '' "s/@APP@/$id/" "$extensions/ToloUI.appex/Contents/Info.plist"
# 标识相同的 App 有两份时，系统用版本号高的那份扩展：每次放进去都比以前的高。
/usr/bin/plutil -replace CFBundleVersion -string "$(/bin/date +%Y%m%d.%H%M%S)" "$extensions/ToloUI.appex/Contents/Info.plist"
/bin/cat > "$extensions/$id.tolo-ui.appextensionpoint" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>$id.tolo-ui</key><dict><key>EXPresentsUserInterface</key><true/></dict></dict></plist>
PLIST
[ -n "$identity" ] || exit 0
/usr/bin/codesign --force --options runtime "$@" --sign "$identity" "$extensions/ToloUI.appex/Contents/Frameworks/libtoloui.dylib"
/usr/bin/codesign --force --options runtime "$@" --entitlements "$here/../ToloUI/ToloUI.entitlements" --sign "$identity" "$extensions/ToloUI.appex"
