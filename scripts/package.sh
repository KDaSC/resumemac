#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
TEST_FILTER='ComposerTests|IntegratedControllerTestsShell|testAcceptanceUsesManualCheckAndRedacts|testFreshnessBoundsAndWakeInvalidateObservation|testCompletedOnlyInManualModeAndMarkerMustBeExact|testExhaustionScansThenSameInterruptionReachesProbe'
swift test --filter "${RESUMEMAC_TEST_FILTER:-$TEST_FILTER}"
swift build -c release --product ResumeMac
BIN="$(swift build -c release --show-bin-path)/ResumeMac"
mkdir -p dist
STAGE=$(mktemp -d dist/.package.XXXXXX)
trap 'rm -rf "$STAGE"' EXIT
APP="$STAGE/Codex 续航 · 集成候选.app"
mkdir -p "$APP/Contents/MacOS"
install -m 755 "$BIN" "$APP/Contents/MacOS/ResumeMac"
cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>ResumeMac</string>
<key>CFBundleIdentifier</key><string>local.kac.resumemac.integrated0411</string>
<key>CFBundleName</key><string>Codex 续航 · 集成候选</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>0.4.11</string>
<key>CFBundleVersion</key><string>1</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST
plutil -lint "$APP/Contents/Info.plist"
codesign --force --sign - "$APP"
codesign --verify --strict --verbose=1 "$APP"
ditto -c -k --sequesterRsrc --keepParent "$APP" "$STAGE/Codex-续航-集成候选-macOS.zip"
ditto -x -k "$STAGE/Codex-续航-集成候选-macOS.zip" "$STAGE/readback"
codesign --verify --strict --verbose=1 "$STAGE/readback/Codex 续航 · 集成候选.app"
cmp "$APP/Contents/MacOS/ResumeMac" "$STAGE/readback/Codex 续航 · 集成候选.app/Contents/MacOS/ResumeMac"
# Publish only after validating every staged artifact; keep the previous good release.
if test -e 'dist/release'; then
    mv dist/release "dist/previous-$(date +%s)-$$"
fi
mkdir "$STAGE/release"
mv "$APP" "$STAGE/Codex-续航-集成候选-macOS.zip" "$STAGE/release/"
mv "$STAGE/release" dist/release
