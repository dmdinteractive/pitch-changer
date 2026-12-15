#!/bin/bash
# Builds "Voice Swap.app" into mac/build/. Needs only the Xcode Command Line Tools
# (run `xcode-select --install` once if `swiftc` is missing).
set -euo pipefail
cd "$(dirname "$0")"
ARCH="$(uname -m)"
TARGET="$ARCH-apple-macos14.0"
OBJ="build/obj"
APP="build/Voice Swap.app"
rm -rf "$OBJ" "$APP"
mkdir -p "$OBJ" "$APP/Contents/MacOS"

echo "Compiling audio engine…"
for f in Sources/VoiceSwapDSP/*.c; do
  clang -O3 -ffast-math -Wall -target "$TARGET" -I Sources/VoiceSwapDSP/include -c "$f" -o "$OBJ/$(basename "$f" .c).o"
done

echo "Compiling app…"
swiftc -O -target "$TARGET" -I Sources/VoiceSwapDSP/include \
  Sources/VoiceSwap/*.swift "$OBJ"/*.o \
  -framework AudioToolbox -framework CoreAudio -framework CoreMIDI -framework AVFoundation \
  -framework AppKit -framework SwiftUI \
  -o "$APP/Contents/MacOS/VoiceSwap"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>Voice Swap</string>
  <key>CFBundleDisplayName</key><string>Voice Swap</string>
  <key>CFBundleIdentifier</key><string>com.dmdinteractive.voiceswap</string>
  <key>CFBundleExecutable</key><string>VoiceSwap</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSMicrophoneUsageDescription</key><string>Voice Swap uses the headset microphones to pitch-shift each person's voice live.</string>
</dict>
</plist>
PLIST

# Ad-hoc signature so macOS can remember the microphone permission.
codesign --force --sign - "$APP"
rm -rf "$OBJ"
echo "Built $(pwd)/$APP"
