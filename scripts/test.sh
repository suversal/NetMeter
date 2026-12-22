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

for test_file in scripts/Tests/*.swift; do
    if [ -f "$test_file" ]; then
        SOURCES+=("$test_file")
    fi
done

TEST_HOME="$(mktemp -d "$PWD/build/test-home.XXXXXXXX")"
trap 'rm -rf "$TEST_HOME"' EXIT

swiftc -disable-sandbox \
    -D NETMETER_TESTS -j 4 \
    -module-cache-path "$MODCACHE" \
    -target "$SWIFT_TARGET" \
    -swift-version 5 \
    -framework WebKit \
    -framework CoreLocation \
    -framework Security \
    -lsqlite3 \
    "${SOURCES[@]}" \
    scripts/test_runner.swift \
    -o "$TEST_HOME/netmeter_tests"

HOME="$TEST_HOME" CFFIXED_USER_HOME="$TEST_HOME" TMPDIR="$TEST_HOME/" "$TEST_HOME/netmeter_tests"
