#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build
sdk="$(xcrun --sdk iphoneos --show-sdk-path)"
xcrun --sdk iphoneos clang -isysroot "$sdk" -target arm64-apple-ios15.0 \
  -dynamiclib -fobjc-arc -fblocks -O2 -Wall -Wextra \
  -framework Foundation -framework UIKit -framework CoreGraphics -framework Photos \
  -install_name @rpath/TikTokCompatibility.dylib \
  src/MediaSave.m src/RegionMenu.m -o build/TikTokCompatibility.dylib
xcrun lipo -verify_arch arm64 build/TikTokCompatibility.dylib
