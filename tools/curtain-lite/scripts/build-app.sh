#!/bin/bash
# Build "Curtain Lite.app" with the Command Line Tools only (no Xcode), for the Mac it runs on.
#
#   ./scripts/build-app.sh                 # build + sign into ./build/
#   INSTALL=1 ./scripts/build-app.sh       # also install in place to ~/Applications/Curtain Lite.app
#
# Signing: the stable "Curtain Lite Dev" identity when present (make one with ./scripts/make-dev-cert.sh),
# so the Accessibility / Input Monitoring grants survive rebuilds. Without it: ad-hoc, and every rebuild
# needs the grants again.
set -euo pipefail
cd "$(dirname "$0")/.."

APP_NAME="Curtain Lite"
BUNDLE_ID="ai.shift.curtain-lite"
EXE="CurtainLite"
VERSION="${VERSION:-0.1.0}"
CERT="Curtain Lite Dev"
OUT="$PWD/build/$APP_NAME.app"

echo "▸ swift build -c release ($(uname -m))"
swift build -c release
BIN="$(swift build -c release --show-bin-path)/$EXE"

rm -rf "$OUT"
mkdir -p "$OUT/Contents/MacOS"
cp "$BIN" "$OUT/Contents/MacOS/$EXE"
cat > "$OUT/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>$APP_NAME</string>
  <key>CFBundleDisplayName</key><string>$APP_NAME</string>
  <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
  <key>CFBundleExecutable</key><string>$EXE</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$VERSION</string>
  <key>LSMinimumSystemVersion</key><string>15.0</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
  <key>CFBundleURLTypes</key><array><dict>
    <key>CFBundleURLName</key><string>$BUNDLE_ID</string>
    <key>CFBundleURLSchemes</key><array><string>curtainlite</string></array>
  </dict></array>
</dict></plist>
EOF

if security find-identity -p codesigning 2>/dev/null | grep -q "$CERT"; then
  SIGN_ID="$CERT"; echo "▸ signing with '$CERT' (grants survive rebuilds)"
else
  SIGN_ID="-"; echo "▸ WARNING: no '$CERT' identity, signing ad-hoc (grants reset on every rebuild)"
fi
codesign --force --sign "$SIGN_ID" --identifier "$BUNDLE_ID" "$OUT"
codesign --verify --verbose=1 "$OUT"
echo "✓ built $OUT ($(lipo -archs "$OUT/Contents/MacOS/$EXE"))"

if [ "${INSTALL:-0}" = "1" ]; then
  DEST="$HOME/Applications/$APP_NAME.app"
  mkdir -p "$HOME/Applications"
  if pgrep -x "$EXE" >/dev/null; then
    if [ -f "$HOME/Library/Application Support/ThreeFingerSwitcher/curtain.active" ]; then
      echo "✗ the curtain is up: lower it before installing (quitting now would lock the Mac)"; exit 1
    fi
    pkill -x "$EXE" || true; sleep 1
  fi
  # Replace the bundle CONTENTS in place: same path + same signature keep the grants.
  mkdir -p "$DEST"
  rsync -a --delete "$OUT/" "$DEST/"
  echo "✓ installed $DEST"
fi
