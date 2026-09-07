#!/bin/bash
set -euo pipefail

repo_root="$(cd "$(dirname "$0")/../.." && pwd)"
test_build_dir="$(mktemp -d "${TMPDIR:-/tmp}/NextLevelExporterTests.XXXXXX")"
trap 'rm -rf "$test_build_dir"' EXIT

xcrun swiftc -swift-version 5 -suppress-warnings \
    -module-cache-path "$test_build_dir/ModuleCache" \
    "$repo_root/Sources/NextLevelSessionExporter.swift" \
    "$repo_root/Tests/Regression/main.swift" \
    -o "$test_build_dir/ExporterTests"
"$test_build_dir/ExporterTests"
