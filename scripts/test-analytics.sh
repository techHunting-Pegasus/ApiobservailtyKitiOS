#!/bin/bash
# Analytics tests: compiles the whole SDK (UIKit parts are left out on macOS).
set -euo pipefail

PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TEMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/api-observability-analytics-tests.XXXXXX")"
trap 'rm -rf "$TEMP_DIR"' EXIT
cd "$PROJECT_ROOT"

# shellcheck disable=SC2046
xcrun swiftc -swift-version 5 -parse-as-library -module-cache-path "$TEMP_DIR/module-cache" \
    $(find APIObservabilityKit -name '*.swift' -not -path '*/Device/*') \
    Tests/Support/DeviceInfo.swift Tests/AnalyticsTests.swift \
    -o "$TEMP_DIR/analytics-tests"
"$TEMP_DIR/analytics-tests"
