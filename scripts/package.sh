#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
swift test
swift build -c release
BIN="$(swift build -c release --show-bin-path)/ResumeMac"
mkdir -p dist
APP="dist/Codex 续航 · 自动版.app"
test ! -e "$APP"
mkdir -p "$APP/Contents/MacOS"
install -m 755 "$BIN" "$APP/Contents/MacOS/ResumeMac"
cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>ResumeMac</string>
<key>CFBundleIdentifier</key><string>local.kac.resumemac.autonomous</string>
<key>CFBundleName</key><string>Codex 续航 · 自动版</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>0.4.2</string>
<key>CFBundleVersion</key><string>3</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST
plutil -lint "$APP/Contents/Info.plist"
codesign --force --sign - "$APP"
codesign --verify --strict --verbose=1 "$APP"
ditto -c -k --sequesterRsrc --keepParent "$APP" 'dist/Codex-续航-自动版-macOS.zip'
