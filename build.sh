#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"

APP="build/NT01Keyboard.app"
rm -rf build
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp Resources/Info.plist "$APP/Contents/Info.plist"

SDK=$(xcrun --sdk macosx --show-sdk-path)
echo "Using SDK: $SDK"
clang -arch arm64 -mmacosx-version-min=13.0 -fobjc-arc -fblocks \
  -isysroot "$SDK" \
  -Wall -Wextra -Wno-unused-parameter -Wno-deprecated-declarations \
  -O2 \
  src/main.m \
  -framework Cocoa -framework ApplicationServices -framework Carbon -framework QuartzCore \
  -o "$APP/Contents/MacOS/NT01Keyboard"

/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$APP/Contents/Info.plist"
ls -la "$APP/Contents/MacOS/NT01Keyboard"
