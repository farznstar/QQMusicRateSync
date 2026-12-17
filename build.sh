#!/bin/bash
# 构建 QQMusicRateSync.app（无需 Xcode 工程，仅需命令行工具）
set -euo pipefail
cd "$(dirname "$0")"

APP="dist/QQMusicRateSync.app"
MIN_OS="14.2"
SRCS=(Sources/main.swift Sources/AppDelegate.swift Sources/AudioController.swift Sources/AudioUtil.swift Sources/LogParser.swift Sources/LogWatcher.swift Sources/AppLog.swift)

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh_CN</string>
    <key>CFBundleExecutable</key>
    <string>QQMusicRateSync</string>
    <key>CFBundleIdentifier</key>
    <string>com.yashin.QQMusicRateSync</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>QQMusicRateSync</string>
    <key>CFBundleDisplayName</key>
    <string>QQMusicRateSync</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.0.1</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.2</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>LSApplicationCategoryType</key>
    <string>public.app-category.music</string>
</dict>
</plist>
PLIST

build_arch() {
    local arch="$1"
    local out="$2"
    swiftc -O -swift-version 5 \
        -target "${arch}-apple-macos${MIN_OS}" \
        -framework AppKit -framework CoreAudio -framework OSLog \
        "${SRCS[@]}" -o "$out"
}

echo "==> compiling arm64"
build_arch arm64 "build/arm64"
echo "==> compiling x86_64"
build_arch x86_64 "build/x86_64"
mkdir -p build
lipo -create build/arm64 build/x86_64 -output "$APP/Contents/MacOS/QQMusicRateSync"
echo "==> codesign (ad-hoc)"
codesign --force --sign - "$APP"
codesign -dv "$APP" 2>&1 | grep -E "Identifier|Format|Signature" || true
echo "==> done: $APP"
