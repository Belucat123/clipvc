#!/bin/bash
# Builds clipvc.app next to this script. Needs: brew install lame mpg123
set -euo pipefail
cd "$(dirname "$0")"
L="$(brew --prefix lame)"; M="$(brew --prefix mpg123)"
A=build/clipvc.app
rm -rf build; mkdir -p "$A/Contents/MacOS"
swiftc -O -swift-version 5 -target arm64-apple-macosx15.0 -I CLame -Xcc -I"$L/include" \
  Sources/*.swift "$L/lib/libmp3lame.a" "$M/lib/libmpg123.a" -o "$A/Contents/MacOS/clipvc"
cp Info.plist "$A/Contents/"
mkdir -p "$A/Contents/Resources"; cp AppIcon.icns "$A/Contents/Resources/"
codesign --force --sign - "$A"
echo "Built $A"
