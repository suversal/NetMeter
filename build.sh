#!/bin/bash
# 构建 NetMeter 3.0（仅依赖 macOS Command Line Tools，使用 swiftc 直接编译，不使用 SwiftPM）
set -euo pipefail
cd "$(dirname "$0")"

APP="build/NetMeter.app"
MODCACHE="build/module-cache"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$MODCACHE"

# 生成 1024x1024 图标并用 iconutil 转为 AppIcon.icns（若在受限沙箱内运行导致 iconutil XPC 不可用，则无缝使用已生成的标准 ICNS）
if [ -f "scripts/gen_icon.swift" ]; then
    ICONSET="build/AppIcon.iconset"
    ICNS_OUT="$APP/Contents/Resources/AppIcon.icns"
    rm -rf "$ICONSET"
    mkdir -p "$ICONSET"
    swiftc -O -disable-sandbox -module-cache-path "$MODCACHE" \
        -target arm64-apple-macos14.0 -swift-version 5 \
        scripts/gen_icon.swift -o build/gen_icon
    ./build/gen_icon "$ICONSET" "$ICNS_OUT"
    iconutil -c icns "$ICONSET" -o "$ICNS_OUT" 2>/dev/null || true
    rm -rf "$ICONSET" build/gen_icon
fi

SOURCES=()
while IFS= read -r -d '' f; do
    SOURCES+=("$f")
done < <(find Sources/NetMeter -name "*.swift" -print0 | sort -z)

swiftc -O -whole-module-optimization \
    -disable-sandbox \
    -module-cache-path "$MODCACHE" \
    -target arm64-apple-macos14.0 \
    -swift-version 5 \
    -Xlinker -dead_strip \
    -framework WebKit \
    -framework CoreLocation \
    -lsqlite3 \
    "${SOURCES[@]}" \
    -o "$APP/Contents/MacOS/NetMeter"

strip -x "$APP/Contents/MacOS/NetMeter"

cat > "$APP/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>NetMeter</string>
    <key>CFBundleDisplayName</key><string>NetMeter</string>
    <key>CFBundleIdentifier</key><string>com.local.netmeter</string>
    <key>CFBundleExecutable</key><string>NetMeter</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>3.0.0</string>
    <key>CFBundleVersion</key><string>300</string>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>CADisableMinimumFrameDuration</key><true/>
    <key>CADisableMinimumFrameDurationOnPhone</key><true/>
    <key>NSLocationUsageDescription</key><string>NetMeter 需要定位权限以读取当前连接与周边的 Wi‑Fi 无线网络名称 (SSID)，用于信道拥堵分析与网络位置识别。</string>
    <key>NSLocationWhenInUseUsageDescription</key><string>NetMeter 需要定位权限以读取当前连接与周边的 Wi‑Fi 无线网络名称 (SSID)，用于信道拥堵分析与网络位置识别。</string>
</dict>
</plist>
EOF

codesign --force --deep --sign - "$APP"
echo "✅ 构建完成: $(pwd)/$APP"
