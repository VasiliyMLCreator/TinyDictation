#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
APP="$HOME/Applications/TinyDictation.app"
RES="$APP/Contents/Resources"
mkdir -p "$RES" "$APP/Contents/MacOS"
cargo build --release --features c-api --manifest-path tinyasr/Cargo.toml
swiftc -O Sources/main.swift Sources/GlassInputOverlay.swift Sources/TextCleanerClient.swift tinyasr/target/release/libtinyasr.a -framework Cocoa -framework AVFoundation -framework Carbon -framework ApplicationServices -framework QuartzCore -framework CoreText -o "$APP/Contents/MacOS/TinyDictation"
MODEL_DIR="$HOME/Library/Containers/ru.keepcoder.Telegram/Data/Library/Application Support/Telegram/OnDeviceSpeech"
cp "$MODEL_DIR/en,ru,uk-5456570613139286129.model" "$RES/speech.model"
cp "$MODEL_DIR/silero-vad-5456570613139286128.model" "$RES/vad.model"
cp "assets/AppIcon.icns" "$RES/AppIcon.icns"
cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleName</key><string>TinyDictation</string>
<key>CFBundleDisplayName</key><string>TinyDictation</string>
<key>CFBundleExecutable</key><string>TinyDictation</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundleIdentifier</key><string>local.vasiliy.dictation</string>
<key>CFBundleVersion</key><string>1</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>LSMinimumSystemVersion</key><string>13.0</string>
<key>LSUIElement</key><true/>
<key>TinyDictationCleanerDir</key><string>__CLEANER_DIR__</string>
<key>NSMicrophoneUsageDescription</key><string>Microphone access is required for local on-device speech recognition.</string>
</dict></plist>
PLIST
CLEANER_DIR="$(pwd)/cleaner"
/usr/libexec/PlistBuddy -c "Set :TinyDictationCleanerDir $CLEANER_DIR" "$APP/Contents/Info.plist"
rm -f "$APP/Icon"$'\r' "$APP/Contents/MacOS/Icon"$'\r'
xattr -cr "$APP"
codesign --force --deep --sign - "$APP"
touch "$APP"
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$APP" >/dev/null 2>&1 || true
printf 'Ready: %s\n' "$APP"
