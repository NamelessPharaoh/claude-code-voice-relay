#!/usr/bin/env bash
# Builds build/VoiceRelay.app (ad-hoc signed) from the SwiftPM release binary.
set -euo pipefail

cd "$(dirname "$0")/.."

swift build -c release
BIN_DIR="$(swift build -c release --show-bin-path)"

APP="build/VoiceRelay.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

cp "$BIN_DIR/VoiceRelayApp" "$APP/Contents/MacOS/VoiceRelayApp"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp Resources/system.md "$APP/Contents/Resources/system.md"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

codesign --force --sign - --entitlements Resources/VoiceRelay.entitlements "$APP"
echo "Built $APP"
