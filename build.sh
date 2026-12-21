#!/bin/bash
# Builds PhotoCleaner.app from the Swift sources. Needs Xcode or the Command Line Tools (xcode-select --install).
set -euo pipefail
cd "$(dirname "$0")"
APP="build/PhotoCleaner.app"
ARCH="$(uname -m)"
MIN_MACOS="15.0"

if ! xcrun --find swiftc >/dev/null 2>&1; then
  echo "Swift compiler not found. Run: xcode-select --install, then run bash build.sh again."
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
  echo "Build failed; the app was not created. Full output: $(pwd)/$LOG"
  if grep -q "plugin for module" "$LOG"; then
    echo "Hint: the Command Line Tools lack the SwiftUI macro plugin. Installing full Xcode and running"
    echo "      sudo xcode-select -s /Applications/Xcode.app also avoids this."
  fi
  exit 1
fi
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
cp -R Resources/*.lproj "$APP/Contents/Resources/"   # English and Chinese (Simplified) text
cp Resources/PrivacyInfo.xcprivacy "$APP/Contents/Resources/PrivacyInfo.xcprivacy"
touch "$APP"    # so Finder and the Dock pick up the new icon
# ad-hoc signature so macOS can remember the Photos permission for this app
# SANDBOX=1 bash build.sh signs with the App Sandbox entitlements, as a Mac App Store build would run.
# Sandboxed, the app keeps its data in ~/Library/Containers/local.photocleaner.app, so it analyses everything once more.
if [ "${SANDBOX:-0}" = "1" ]; then
  codesign --force --deep --sign - --entitlements Resources/PhotoCleaner.entitlements "$APP"
  echo "Signed with App Sandbox entitlements."
else
  codesign --force --deep --sign - "$APP"
fi
echo
echo "Done: $(pwd)/$APP"
echo "Open: open \"$APP\""
