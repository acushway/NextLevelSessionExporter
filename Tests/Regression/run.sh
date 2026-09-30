#!/bin/bash
set -euo pipefail

repo_root="$(cd "$(dirname "$0")/../.." && pwd)"
test_build_dir="$(mktemp -d "${TMPDIR:-/tmp}/NextLevelExporterTests.XXXXXX")"
trap 'rm -rf "$test_build_dir"' EXIT

if [ -n "${SIMULATOR_UDID:-}" ]; then
    # iOS encoders differ from macOS (multichannel audio only fails on iOS), so the
    # same suite can run as a plain executable inside a booted iOS simulator.
    xcrun --sdk iphonesimulator swiftc -swift-version 5 -suppress-warnings \
        -target "$(uname -m)-apple-ios16.0-simulator" \
        -module-cache-path "$test_build_dir/ModuleCache" \
        "$repo_root/Sources/NextLevelSessionExporter.swift" \
        "$repo_root/Tests/Regression/main.swift" \
        -o "$test_build_dir/ExporterTests"
    xcrun simctl spawn "$SIMULATOR_UDID" "$test_build_dir/ExporterTests"
    exit 0
fi

xcrun swiftc -swift-version 5 -suppress-warnings \
    -module-cache-path "$test_build_dir/ModuleCache" \
    "$repo_root/Sources/NextLevelSessionExporter.swift" \
    "$repo_root/Tests/Regression/main.swift" \
    -o "$test_build_dir/ExporterTests"
"$test_build_dir/ExporterTests"
