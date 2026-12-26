#!/bin/bash
# يبني Qatra.app: لكل المعالجات مع --universal
set -euo pipefail
cd "$(dirname "$0")"
OUT="${OUT:-$PWD/out}"; APP="$OUT/Qatra.app"
rm -rf "${APP:?}"; mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp Resources/Info.plist "$APP/Contents/"; cp Resources/Qatra.icns "$APP/Contents/Resources/"
ARCHS_LIST=$(uname -m); [ "${1:-}" = "--universal" ] && ARCHS_LIST="arm64 x86_64"
BINS=()
for a in $ARCHS_LIST; do
  xcrun --sdk macosx swiftc -O -swift-version 5 -parse-as-library -module-name Qatra \
    -target "$a-apple-macos14.0" ../shared/*.swift Sources/*.swift -o "$OUT/Qatra-$a"
  BINS+=("$OUT/Qatra-$a")
done
lipo -create "${BINS[@]}" -output "$APP/Contents/MacOS/Qatra"
rm -f "${BINS[@]}"
codesign --force --sign - "$APP"
echo "$APP"
