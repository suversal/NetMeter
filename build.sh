#!/bin/bash
# 构建 NetMeter 3.0（仅依赖 macOS Command Line Tools，使用 swiftc 直接编译，不使用 SwiftPM）
set -euo pipefail
cd "$(dirname "$0")"

APP="build/NetMeter.app"
MODCACHE="build/module-cache"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$MODCACHE"

ARCH_NAME="${ARCH_NAME:-$(uname -m)}"
SWIFT_TARGET="${ARCH_NAME}-apple-macos14.0"
UNIVERSAL="${UNIVERSAL:-0}"
CODESIGN_IDENTITY="${CODESIGN_IDENTITY:--}"
BUNDLE_ID="${BUNDLE_ID:-com.local.netmeter}"

# 生成 1024x1024 图标并用 iconutil 转为 AppIcon.icns（若在受限沙箱内运行导致 iconutil XPC 不可用，则无缝使用已生成的标准 ICNS）
if [ -f "scripts/gen_icon.swift" ]; then
    ICONSET="build/AppIcon.iconset"
    ICNS_OUT="$APP/Contents/Resources/AppIcon.icns"
    rm -rf "$ICONSET"
    mkdir -p "$ICONSET"
    swiftc -O -disable-sandbox -module-cache-path "$MODCACHE" \
        -target "$SWIFT_TARGET" -swift-version 5 \
        scripts/gen_icon.swift -o build/gen_icon
    ./build/gen_icon "$ICONSET" "$ICNS_OUT"
    iconutil -c icns "$ICONSET" -o "$ICNS_OUT" 2>/dev/null || true
    rm -rf "$ICONSET" build/gen_icon
fi

SOURCES=()
while IFS= read -r -d '' f; do
    SOURCES+=("$f")
done < <(find Sources/NetMeter -name "*.swift" -print0 | sort -z)

compile_slice() {
    local target_triple="$1"
    local out_bin="$2"
    swiftc -O -whole-module-optimization \
        -disable-sandbox \
        -module-cache-path "$MODCACHE" \
        -target "$target_triple" \
        -swift-version 5 \
        -Xlinker -dead_strip \
        -framework WebKit \
        -framework CoreLocation \
        -framework Security \
        -lsqlite3 \
        "${SOURCES[@]}" \
        -o "$out_bin"
    strip -x "$out_bin"
}

if [ "$UNIVERSAL" = "1" ]; then
    compile_slice "arm64-apple-macos14.0" "build/NetMeter-arm64"
    compile_slice "x86_64-apple-macos14.0" "build/NetMeter-x86_64"
    lipo -create "build/NetMeter-arm64" "build/NetMeter-x86_64" -output "$APP/Contents/MacOS/NetMeter"
    rm -f "build/NetMeter-arm64" "build/NetMeter-x86_64"
else
    compile_slice "$SWIFT_TARGET" "$APP/Contents/MacOS/NetMeter"
fi

cat > "$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>NetMeter</string>
    <key>CFBundleDisplayName</key><string>NetMeter</string>
    <key>CFBundleIdentifier</key><string>${BUNDLE_ID}</string>
    <key>CFBundleExecutable</key><string>NetMeter</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>3.5.0</string>
    <key>CFBundleVersion</key><string>350</string>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>LSApplicationCategoryType</key><string>public.app-category.utilities</string>
    <key>NSSupportsSuddenTermination</key><false/>
    <key>NSHighResolutionCapable</key><true/>
    <key>CADisableMinimumFrameDurationOnPhone</key><true/>
    <key>NSAppTransportSecurity</key>
    <dict>
        <key>NSAllowsLocalNetworking</key><true/>
    </dict>
    <key>NSLocationUsageDescription</key><string>NetMeter 需要定位权限以读取当前连接与周边的 Wi‑Fi 无线网络名称 (SSID)，用于信道拥堵分析与网络位置识别。</string>
    <key>NSLocationWhenInUseUsageDescription</key><string>NetMeter 需要定位权限以读取当前连接与周边的 Wi‑Fi 无线网络名称 (SSID)，用于信道拥堵分析与网络位置识别。</string>
    <key>NSLocalNetworkUsageDescription</key><string>NetMeter 需要本地网络权限以执行家庭路由器 UPnP 流量对账及局域网在线设备扫描。</string>
    <key>NSBonjourServices</key>
    <array>
        <string>_smb._tcp</string>
        <string>_afpovertcp._tcp</string>
        <string>_ssh._tcp</string>
        <string>_http._tcp</string>
        <string>_airplay._tcp</string>
        <string>_raop._tcp</string>
        <string>_companion-link._tcp</string>
        <string>_ipp._tcp</string>
        <string>_hap._tcp</string>
    </array>
</dict>
</plist>
EOF

if [ "$CODESIGN_IDENTITY" = "-" ]; then
    codesign --force --sign - "$APP"
else
    codesign --force --options runtime --timestamp --sign "$CODESIGN_IDENTITY" "$APP"
fi
echo "✅ 构建完成: $(pwd)/$APP"
