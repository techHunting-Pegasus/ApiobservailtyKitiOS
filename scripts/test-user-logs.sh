#!/bin/bash
# Realtime / Saved logs tests: compiles the UserLogs code with the sources it
# depends on and runs the test executable on macOS. Uploads go to a fake server
# inside the test, so no network is used.
set -euo pipefail

PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TEMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/api-observability-user-logs-tests.XXXXXX")"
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
    Tests/Support/DeviceInfo.swift Tests/UserLogsTests.swift \
    -o "$TEMP_DIR/user-logs-tests"
"$TEMP_DIR/user-logs-tests"
