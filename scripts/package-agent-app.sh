#!/bin/bash
# Builds "ScreenForge Agent.app" (universal, background-only) and zips it for the Homebrew cask.
#
#     scripts/package-agent-app.sh [version]
#
# Output: dist/ScreenForge-Agent-<version>.zip and its SHA-256.
set -euo pipefail

cd "$(dirname "$0")/.."
VERSION="${1:-0.1.0}"
APP_NAME="ScreenForge Agent"
BUNDLE_ID="dev.screenforge.agent"
WORK="$(mktemp -d)"
APP="$WORK/$APP_NAME.app"

swift build -c release --product screenforge-agent --arch arm64 --arch x86_64
BIN=".build/apple/Products/Release/screenforge-agent"

mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/screenforge-agent"
cp LICENSE "$APP/Contents/Resources/LICENSE"
cp Packaging/agent/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
  <key>CFBundleName</key><string>$APP_NAME</string>
  <key>CFBundleDisplayName</key><string>$APP_NAME</string>
  <key>CFBundleExecutable</key><string>screenforge-agent</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$VERSION</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
  <key>NSLocalNetworkUsageDescription</key><string>ScreenForge Agent lets your devices on this network connect to this Mac.</string>
</dict>
</plist>
PLIST

# A real certificate keeps the same code identity across builds, so macOS keeps the Screen
# Recording / Accessibility permissions after an upgrade (ad-hoc signatures change every build).
SIGN_IDENTITY="${SIGN_IDENTITY:-$(security find-identity -v -p codesigning | grep -v REVOKED | grep -m1 -oE '[0-9A-F]{40} "(Developer ID Application|Apple Development)' | cut -d' ' -f1)}"
SIGN_IDENTITY="${SIGN_IDENTITY:--}"
echo "Signing with: $SIGN_IDENTITY"
codesign --force --sign "$SIGN_IDENTITY" --identifier "$BUNDLE_ID" --timestamp=none "$APP"
codesign --verify --strict "$APP"

mkdir -p dist
OUT="dist/ScreenForge-Agent-$VERSION.zip"
rm -f "$OUT"
ditto -c -k --sequesterRsrc --keepParent "$APP" "$OUT"
rm -rf "$WORK"
shasum -a 256 "$OUT"
