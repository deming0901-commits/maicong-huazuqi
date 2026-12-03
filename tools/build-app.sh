#!/bin/zsh
set -euo pipefail

ROOT="${0:A:h:h}"
PACKAGE="$ROOT"
BUILD_DIR="${TMPDIR:-/tmp}harness-light-build"
APP="$ROOT/dist/迈从滑祖器.app"
ICONSET="$BUILD_DIR/AppIcon.iconset"
BUNDLE_ID="cn.harnesslight.app"
APP_NAME="HarnessLight"

echo "==> Building Swift release binaries"
swift build --disable-sandbox --package-path "$PACKAGE" -c release --scratch-path "$BUILD_DIR"

echo "==> Assembling app bundle"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BUILD_DIR/release/$APP_NAME" "$APP/Contents/MacOS/$APP_NAME"
cp "$BUILD_DIR/release/SelfTest" "$APP/Contents/MacOS/SelfTest"
cp "$PACKAGE/App/Info.plist" "$APP/Contents/Info.plist"

echo "==> Bundling the DeepSeek Harness bridge plugin"
rm -rf "$APP/Contents/Resources/HarnessLightBridge"
cp -R "$PACKAGE/bridge-plugin" "$APP/Contents/Resources/HarnessLightBridge"

echo "==> Generating icon from tools/assets/app-icon-1024.png"
mkdir -p "$ICONSET"
SOURCE_ICON="$PACKAGE/tools/assets/app-icon-1024.png"
if [[ ! -f "$SOURCE_ICON" ]]; then
  echo "    (asset missing, falling back to the drawn icon)"
  swiftc -O "$PACKAGE/tools/make-icon.swift" -o "$BUILD_DIR/make-icon"
  "$BUILD_DIR/make-icon" "$BUILD_DIR/icon.png"
  SOURCE_ICON="$BUILD_DIR/icon.png"
fi
for s in 16 32 128 256 512; do
  sips -z "$s" "$s" "$SOURCE_ICON" --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
  doubled=$((s * 2))
  sips -z "$doubled" "$doubled" "$SOURCE_ICON" --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"

echo "==> Signing with the stable local identity"
# A fixed certificate AND a fixed Designated Requirement both matter. Ad-hoc
# signing (or signing without -r) produces a DR of the form cdhash H"...", so
# every rebuild gets a new code hash and macOS drops the Accessibility / Input
# Monitoring grants. Pinning the DR to the bundle identifier makes the grant
# survive rebuilds: TCC matches on the DR, not on the code hash.
IDENTITY="WorkBuddy Light Local Signer"
REQUIREMENT="=designated => identifier \"$BUNDLE_ID\""
if security find-identity -v -p codesigning 2>/dev/null | grep -q "$IDENTITY"; then
  codesign --force --deep --sign "$IDENTITY" --identifier "$BUNDLE_ID" \
    --requirements "$REQUIREMENT" "$APP"
else
  echo "    (stable identity missing, falling back to ad-hoc -- permissions may reset)"
  codesign --force --deep --sign - --identifier "$BUNDLE_ID" --requirements "$REQUIREMENT" "$APP"
fi

echo "==> Built: $APP"
echo "==> Self-test: $BUILD_DIR/release/SelfTest"
