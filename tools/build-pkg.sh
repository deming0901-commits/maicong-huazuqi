#!/bin/zsh
set -euo pipefail

# Builds the one-click macOS installer:
#   1. installs 迈从滑祖器.app into /Applications
#   2. installs the harness-light-bridge plugin into the current user's DSH
#      desktop profile (and registers it in the profile manifest)
#   3. clears the download quarantine flag, because the app is signed with a
#      local identity rather than notarised by Apple
#   4. offers to launch the app

ROOT="${0:A:h:h}"
APP="$ROOT/dist/迈从滑祖器.app"
PKG="$ROOT/dist/迈从滑祖器 安装包.pkg"
STAGE="$ROOT/dist/pkg-stage"
SCRIPTS="$ROOT/dist/pkg-scripts"
IDENTIFIER="cn.harnesslight.app.installer"

[ -d "$APP" ] || { echo "build the app first: tools/build-app.sh"; exit 1; }

VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$APP/Contents/Info.plist")
echo "==> Packaging version $VERSION"

echo "==> Preparing payload"
rm -rf "$STAGE" "$SCRIPTS"
mkdir -p "$STAGE/Applications" "$SCRIPTS"
cp -R "$APP" "$STAGE/Applications/"
xattr -cr "$STAGE/Applications/迈从滑祖器.app" || true

echo "==> Writing installer scripts"
cat > "$SCRIPTS/postinstall" <<'POSTINSTALL'
#!/bin/bash
# Runs as root. Installs the DSH plugin for the logged-in user and makes the
# freshly installed app launchable despite the local (non-notarised) signature.
set -u

APP="/Applications/迈从滑祖器.app"
BINARY="$APP/Contents/MacOS/HarnessLight"

# The payload arrives with a quarantine flag when the pkg was downloaded; the
# app is signed with a local identity, so Gatekeeper would refuse to launch it.
xattr -dr com.apple.quarantine "$APP" 2>/dev/null || true

CONSOLE_USER=$(stat -f%Su /dev/console)
if [ -z "$CONSOLE_USER" ] || [ "$CONSOLE_USER" = "root" ]; then
  echo "No logged-in user; skipping the DeepSeek Harness plugin step."
  exit 0
fi

USER_HOME=$(dscl . -read "/Users/$CONSOLE_USER" NFSHomeDirectory 2>/dev/null | awk '{print $2}')
if [ -z "$USER_HOME" ]; then
  echo "Could not resolve the home directory for $CONSOLE_USER."
  exit 0
fi

PROFILE="$USER_HOME/.dsh/profiles/desktop"
if [ ! -f "$PROFILE/package.json" ]; then
  echo "DeepSeek Harness has not been opened yet; the plugin will need to be"
  echo "installed from the app: 设置 → DeepSeek Harness → 安装桥接插件."
  exit 0
fi

if [ -x "$BINARY" ]; then
  if sudo -u "$CONSOLE_USER" "$BINARY" --install-plugin-for-user "$USER_HOME"; then
    echo "DeepSeek Harness plugin installed for $CONSOLE_USER."
  else
    echo "Plugin install failed; use the app's 安装桥接插件 button instead."
  fi
fi

exit 0
POSTINSTALL
chmod +x "$SCRIPTS/postinstall"

echo "==> Building component package"
rm -f "$PKG"
pkgbuild \
  --root "$STAGE" \
  --scripts "$SCRIPTS" \
  --identifier "$IDENTIFIER" \
  --version "$VERSION" \
  --install-location / \
  --ownership recommended \
  "$PKG" >/dev/null

# A local signature keeps the payload's integrity check happy; it does not
# replace Apple notarisation.
if security find-identity -v -p codesigning 2>/dev/null | grep -q "WorkBuddy Light Local Signer"; then
  echo "==> Signing package with the local identity"
  productsign --sign "WorkBuddy Light Local Signer" "$PKG" "$PKG.signed" 2>/dev/null \
    && mv "$PKG.signed" "$PKG" \
    || echo "    (package signing skipped)"
fi

rm -rf "$STAGE" "$SCRIPTS"
echo "==> Built: $PKG"
ls -lh "$PKG"
echo "==> Size on disk after install: $(du -sh "$APP" | cut -f1)"
