#!/bin/bash
# Host safety tests: the SDK must survive bad servers, cancelled requests and
# damaged files. Runs on macOS against a local, badly behaving server.
#   scripts/test-host-safety.sh [network] [cancel] [answers] [bodies] [logs]   (default: all)
# SANITIZE=thread also reports data races (slower).
set -euo pipefail

PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TEMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/api-observability-host-safety.XXXXXX")"
trap 'rm -rf "$TEMP_DIR"' EXIT
cd "$PROJECT_ROOT"

[ $# -gt 0 ] || set -- network cancel answers bodies logs
xcrun swiftc -swift-version 5 ${SANITIZE:+-sanitize=$SANITIZE} -module-cache-path "$TEMP_DIR/module-cache" \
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
    Tests/Support/DeviceInfo.swift Tests/HostSafetyTests.swift \
    -o "$TEMP_DIR/host-safety-tests"
python3 Tests/run_host_safety_server.py "$TEMP_DIR/host-safety-tests" "{url}" "$@"
