#!/bin/bash
# NetMeter 核心记账、网络分类、代理归因与 SQLite 原子事务回归测试套件
set -euo pipefail
cd "$(dirname "$0")/.."

MODCACHE="build/module-cache"
mkdir -p build "$MODCACHE"

ARCH_NAME="${ARCH_NAME:-$(uname -m)}"
SWIFT_TARGET="${ARCH_NAME}-apple-macos14.0"

SOURCES=()
while IFS= read -r -d '' f; do
    if [ "$(basename "$f")" != "main.swift" ]; then
        SOURCES+=("$f")
    fi
done < <(find Sources/NetMeter -name "*.swift" -print0 | sort -z)

swiftc -disable-sandbox \
    -module-cache-path "$MODCACHE" \
    -target "$SWIFT_TARGET" \
    -swift-version 5 \
    -framework WebKit \
    -framework CoreLocation \
    -framework Security \
    -lsqlite3 \
    "${SOURCES[@]}" \
    scripts/test_runner.swift \
    -o build/netmeter_tests

./build/netmeter_tests
rm -f build/netmeter_tests
