#!/bin/zsh
set -euo pipefail

# 用法（两个参数都可省略）：
#   ./build_app.sh [模板App路径] [输出App路径]
#
# 这份源码包是「自包含」的：内核二进制资源（Info.plist / AppIcon / core.tar.xz /
# AListCore.app）已随包放在 TemplateResources/Contents/ 下。没有本机安装
# AListHelper 也能直接 ./build_app.sh 构建出完整可运行的 App。
# 可执行文件由本目录 Swift 源码现场编译，注入库用本目录 Resources 里已修复的版本。
#
# 资源查找顺序：命令行指定的模板 > 包内 TemplateResources > 本机 /Applications/AListHelper.app

OUTPUT="${2:-$(cd "$(dirname "$0")/.." && pwd)/AListHelper-fixed.app}"
ROOT="$(cd "$(dirname "$0")" && pwd)"
BUNDLED="$ROOT/TemplateResources"

if [[ -n "${1:-}" ]]; then
  TEMPLATE="$1"
elif [[ -f "$BUNDLED/Contents/Info.plist" ]]; then
  TEMPLATE="$BUNDLED"
else
  TEMPLATE="/Applications/AListHelper.app"
fi

if [[ ! -d "$TEMPLATE/Contents" ]]; then
  echo "模板 App 不存在或不是 .app：$TEMPLATE" >&2
  exit 1
fi

rm -rf "$OUTPUT"
mkdir -p "$OUTPUT/Contents/MacOS" "$OUTPUT/Contents/Resources"

cd "$ROOT"
swift build -c release --disable-sandbox
cp "$ROOT/.build/release/AListHelper" "$OUTPUT/Contents/MacOS/AListHelper"

cp "$TEMPLATE/Contents/Info.plist" "$OUTPUT/Contents/Info.plist"
for name in AppIcon.icns AppIcon.png core.tar.xz; do
  [[ -f "$TEMPLATE/Contents/Resources/$name" ]] && cp "$TEMPLATE/Contents/Resources/$name" "$OUTPUT/Contents/Resources/$name"
done
[[ -d "$TEMPLATE/Contents/Resources/AListCore.app" ]] && cp -R "$TEMPLATE/Contents/Resources/AListCore.app" "$OUTPUT/Contents/Resources/AListCore.app"

# 使用随源码提供的修复版注入库（已禁用每 0.2 秒重复安装工具栏）。
cp "$ROOT/Resources/InfuseToolbar.dylib" "$OUTPUT/Contents/Resources/InfuseToolbar.dylib"
chmod 755 "$OUTPUT/Contents/MacOS/AListHelper"
chmod 755 "$OUTPUT/Contents/Resources/InfuseToolbar.dylib"

# 版本号：可用第 3 个参数指定（如 ./build_app.sh "" "" 1.1.4），默认 1.1.4。
# 之前写死 1.1.3 导致每次构建都要手改，这里参数化避免版本混淆。
VER="${3:-1.1.4}"
BUILD_NUM="${VER//./}"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VER" "$OUTPUT/Contents/Info.plist" 2>/dev/null || true
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $BUILD_NUM" "$OUTPUT/Contents/Info.plist" 2>/dev/null || true

codesign -f -s - --deep "$OUTPUT"
echo "已生成：$OUTPUT"
