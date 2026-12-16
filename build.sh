#!/bin/bash
# Builds 照片清理.app from the Swift sources. Needs Xcode or the Command Line Tools (xcode-select --install).
set -euo pipefail
cd "$(dirname "$0")"
APP="build/照片清理.app"
ARCH="$(uname -m)"
MIN_MACOS="15.0"

if ! xcrun --find swiftc >/dev/null 2>&1; then
  echo "没找到 Swift 编译器。请先运行：xcode-select --install，装好后再运行 bash build.sh"
  exit 1
fi
SDK="$(xcrun --sdk macosx --show-sdk-path)"
echo "Swift: $(xcrun swiftc --version 2>&1 | head -1)"
echo "SDK:   $SDK"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
LOG="build/build-log.txt"
if ! xcrun swiftc -O -swift-version 5 -parse-as-library \
  -sdk "$SDK" -target "${ARCH}-apple-macos${MIN_MACOS}" \
  -o "$APP/Contents/MacOS/PhotoCleaner" Sources/*.swift 2>&1 | tee "$LOG"; then
  :
fi
if [ ! -x "$APP/Contents/MacOS/PhotoCleaner" ]; then
  echo
  echo "编译失败，App 没有生成。完整输出已保存在：$(pwd)/$LOG"
  if grep -q "plugin for module" "$LOG"; then
    echo "提示：命令行工具缺少 SwiftUI 的宏插件。装完整的 Xcode（App Store）后运行"
    echo "      sudo xcode-select -s /Applications/Xcode.app 再重试，也能绕开这个问题。"
  fi
  exit 1
fi
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
touch "$APP"    # so Finder and the Dock pick up the new icon
# ad-hoc signature so macOS can remember the Photos permission for this app
codesign --force --deep --sign - "$APP"
echo
echo "完成：$(pwd)/$APP"
echo "打开：open \"$APP\""
