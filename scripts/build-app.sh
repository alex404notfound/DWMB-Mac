#!/bin/bash
# Builds a universal release binary and assembles "DWMB Client.app" + a DMG in dist/.
set -euo pipefail
cd "$(dirname "$0")/.."
VERSION=1.2.2
APP_NAME="DWMB Client"
DIST=dist
APP="$DIST/$APP_NAME.app"

# Apple Silicon only, by request. A universal build needs `swift build --arch arm64 --arch x86_64`,
# which shells out to xcbuild and therefore requires a full Xcode install; this project builds with
# the Command Line Tools alone. Cross-building x86_64 with `--triple` and lipo-ing the two together
# does work here if an Intel build is ever wanted.
echo "==> Building arm64 release binary"
swift build -c release --triple arm64-apple-macosx14.0
BUILD=.build/arm64-apple-macosx/release
BIN=$BUILD/DWMBApp
RES_BUNDLE=$BUILD/DWMB_DWMBApp.bundle
[ -x "$BIN" ] || { echo "missing $BIN" >&2; exit 1; }
[ -d "$RES_BUNDLE" ] || { echo "missing $RES_BUNDLE" >&2; exit 1; }

echo "==> Assembling $APP"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/DWMBApp"
cp -R "$RES_BUNDLE" "$APP/Contents/Resources/"
cp Packaging/Info.plist "$APP/Contents/Info.plist"
printf 'APPL????' > "$APP/Contents/PkgInfo"

echo "==> Generating AppIcon.icns"
ICONSET=$(mktemp -d)/AppIcon.iconset
mkdir -p "$ICONSET"
SRC=Sources/DWMBApp/Resources/AppIcon-256.png
for size in 16 32 64 128 256 512; do
  sips -z $size $size "$SRC" --out "$ICONSET/icon_${size}x${size}.png" >/dev/null
done
cp "$ICONSET/icon_32x32.png"   "$ICONSET/icon_16x16@2x.png"
cp "$ICONSET/icon_64x64.png"   "$ICONSET/icon_32x32@2x.png"
cp "$ICONSET/icon_256x256.png" "$ICONSET/icon_128x128@2x.png"
cp "$ICONSET/icon_512x512.png" "$ICONSET/icon_256x256@2x.png"
rm "$ICONSET/icon_64x64.png"
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"

echo "==> Ad-hoc code signing"
codesign --force --deep --sign - "$APP"

echo "==> Creating DMG"
mkdir -p "$DIST"
STAGE=$(mktemp -d)
cp -R "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
rm -f "$DIST/DWMB-Client-$VERSION-mac.dmg"
hdiutil create -volname "$APP_NAME" -srcfolder "$STAGE" -ov -format UDZO \
  "$DIST/DWMB-Client-$VERSION-mac.dmg" >/dev/null
rm -rf "$STAGE"

echo "==> Done:"
ls -la "$DIST"
