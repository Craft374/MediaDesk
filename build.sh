#!/bin/bash
# ./build.sh          build MediaDesk.app
# ./build.sh --test   compile Core + assertions into a CLI and run it
# ./build.sh --run    build, then launch
set -euo pipefail
cd "$(dirname "$0")"

DEV="$(xcode-select -p 2>/dev/null || true)"
[ -x "$DEV/Toolchains/XcodeDefault.xctoolchain/usr/bin/swiftc" ] || DEV=/Applications/Xcode.app/Contents/Developer
SWIFTC="$DEV/Toolchains/XcodeDefault.xctoolchain/usr/bin/swiftc"
SDK="$DEV/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk"
[ -x "$SWIFTC" ] || { echo "Xcode toolchain not found. Install Xcode from the App Store."; exit 1; }

TARGET="$(uname -m)-apple-macos14.0"
# AVKit: swiftc autolinks only the _AVKit_SwiftUI overlay, not AVKit itself —
# without this the SwiftUI VideoPlayer aborts on missing superclass metadata.
FLAGS=(-sdk "$SDK" -target "$TARGET" -O -framework AVKit)

if [ "${1:-}" = "--test" ]; then
  # The 절대 삭제 금지 check: no destructive FileManager call may exist in app code.
  if grep -nE '\b(removeItem|trashItem|replaceItem|moveItem|unlink|createFile.*overwrite)\b' Sources/*.swift; then
    echo "FAIL: destructive file call found in Sources/"; exit 1
  fi
  echo "  ok  no destructive file calls in Sources/"
  mkdir -p .build
  "$SWIFTC" "${FLAGS[@]}" Sources/Core.swift Tests/main.swift -o .build/tests
  exec .build/tests
fi

APP="MediaDesk.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
# Emoticon packs (Emoticons/<pack>/*) ship inside the app.
[ -d Emoticons ] && cp -R Emoticons "$APP/Contents/Resources/"

"$SWIFTC" "${FLAGS[@]}" -parse-as-library Sources/*.swift -o "$APP/Contents/MacOS/MediaDesk"

ICON_SOURCE="Assets/AppIcon.svg"
ICONSET=".build/AppIcon.iconset"
ICON_MASTER=".build/AppIcon-1024.png"
rm -rf "$ICONSET"
mkdir -p "$ICONSET"
sips -s format png "$ICON_SOURCE" --out "$ICON_MASTER" >/dev/null
for spec in \
  "16 icon_16x16.png" "32 icon_16x16@2x.png" \
  "32 icon_32x32.png" "64 icon_32x32@2x.png" \
  "128 icon_128x128.png" "256 icon_128x128@2x.png" \
  "256 icon_256x256.png" "512 icon_256x256@2x.png" \
  "512 icon_512x512.png" "1024 icon_512x512@2x.png"
do
  set -- $spec
  sips -z "$1" "$1" "$ICON_MASTER" --out "$ICONSET/$2" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>MediaDesk</string>
  <key>CFBundleDisplayName</key><string>MediaDesk</string>
  <key>CFBundleExecutable</key><string>MediaDesk</string>
  <key>CFBundleIdentifier</key><string>local.mediadesk</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSSupportsAutomaticGraphicsSwitching</key><true/>
</dict></plist>
PLIST

codesign --force --sign - "$APP" >/dev/null 2>&1 || echo "note: ad-hoc signing skipped"
echo "built $(pwd)/$APP"

[ "${1:-}" = "--run" ] && open "$APP"
exit 0
