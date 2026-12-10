#!/bin/sh
# Build -> build/ClaudeUsage.app, build/ClaudeUsage.dmg
set -e
cd "$(dirname "$0")"
rm -rf build && mkdir -p build/ClaudeUsage.app/Contents/MacOS
APP=build/ClaudeUsage.app
clang -isysroot "${SDKROOT_OVERRIDE:-/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk}" -fobjc-arc -O2 -Wall -mmacosx-version-min=12.0 -arch arm64 -arch x86_64 \
  -framework Cocoa main.m -o "$APP/Contents/MacOS/ClaudeUsage"
cp Info.plist "$APP/Contents/Info.plist"
codesign --force --sign - "$APP"
mkdir build/dmg && cp -R "$APP" build/dmg/ && ln -s /Applications build/dmg/Applications
hdiutil create -quiet -volname ClaudeUsage -srcfolder build/dmg -format UDZO -ov build/ClaudeUsage.dmg
rm -rf build/dmg
echo "OK: $APP, build/ClaudeUsage.dmg"
