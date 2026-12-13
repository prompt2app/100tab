#!/bin/zsh
# 编译并安装 100tab 百切 到 /Applications
# 用法：./build.sh              编译、安装并启动（会关掉正在运行的 100tab）
#       OUT=<目录> ./build.sh   只编译到指定目录
set -e
cd "$(dirname "$0")"

APP="build/100tab.app"
rm -rf build
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
touch build/.metadata_never_index

swiftc -O -swift-version 5 main.swift P2AFeedback.swift -o "$APP/Contents/MacOS/100tab"
cp Info.plist "$APP/Contents/Info.plist"
[[ -f icon/AppIcon.icns ]] && cp icon/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
# 用固定证书签名：重新编译后系统权限（辅助功能/屏幕录制）不会失效
# 没指定 SIGN_IDENTITY 时，自动用钥匙串里第一张 Developer ID 证书；都没有就临时签名
IDENTITY="${SIGN_IDENTITY:-$(security find-identity -v -p codesigning 2>/dev/null | sed -n 's/.*"\(Developer ID Application:[^"]*\)".*/\1/p' | head -1)}"
IDENTITY="${IDENTITY:--}"
codesign --force --options runtime --sign "$IDENTITY" "$APP" 2>/dev/null || codesign --force --sign - "$APP"

if [[ -n "$OUT" ]]; then
  mkdir -p "$OUT"; rm -rf "$OUT/100tab.app"; cp -R "$APP" "$OUT/"
  echo "已编译到：$OUT/100tab.app"; exit 0
fi

pkill -x 100tab 2>/dev/null || true
rm -rf "/Applications/100tab.app"
cp -R "$APP" /Applications/
open "/Applications/100tab.app"
echo "已安装并启动：/Applications/100tab.app"
