#!/bin/bash
# Performance monitoring tests: compiles the Performance code with the analytics
# and networking sources it depends on and runs the test executable on macOS.
# UIKit-only parts (LeakDetector, battery reading, MetricKit subscriber) are
# behind `#if canImport(UIKit)` / `#if os(iOS)` and are left out automatically.
set -euo pipefail

PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TEMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/api-observability-performance-tests.XXXXXX")"
trap 'rm -rf "$TEMP_DIR"' EXIT
cd "$PROJECT_ROOT"

xcrun swiftc -swift-version 5 -module-cache-path "$TEMP_DIR/module-cache" \
    APIObservabilityKit/APIObservability.swift \
    APIObservabilityKit/APINetworkInfo.swift \
    APIObservabilityKit/Configuration/*.swift \
    APIObservabilityKit/Networking/*.swift \
    APIObservabilityKit/Models/*.swift \
    APIObservabilityKit/Security/*.swift \
    APIObservabilityKit/Storage/*.swift \
    APIObservabilityKit/Logging/*.swift \
    APIObservabilityKit/Upload/*.swift \
    APIObservabilityKit/Analytics/AnalyticsModels.swift \
    APIObservabilityKit/Analytics/AnalyticsUploader.swift \
    APIObservabilityKit/Analytics/AnalyticsCrashReporter.swift \
    APIObservabilityKit/Analytics/CrashContext.swift \
    APIObservabilityKit/Analytics/CrashReportUploader.swift \
    APIObservabilityKit/Analytics/AnalyticsUserId.swift \
    APIObservabilityKit/Analytics/AnalyticsInstallId.swift \
    APIObservabilityKit/UserLogs/*.swift \
    APIObservabilityKit/Performance/*.swift \
    Tests/Support/DeviceInfo.swift Tests/PerformanceTests.swift \
    -o "$TEMP_DIR/performance-tests"
"$TEMP_DIR/performance-tests"
