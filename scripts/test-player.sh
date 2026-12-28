#!/bin/bash
# Player Observer tests: compiles the Player code with the analytics and
# networking sources it depends on (and Performance, whose PerformanceStore.swift
# holds the PendingCrashStore(directory:) init PlayerStore uses), then runs the
# test executable on macOS.
# APIAnalytics+Player.swift (the public wrapper) needs all of APIAnalytics and
# is left out; the test calls PlayerContent directly instead.
set -euo pipefail

PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TEMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/api-observability-player-tests.XXXXXX")"
trap 'rm -rf "$TEMP_DIR"' EXIT
cd "$PROJECT_ROOT"

PLAYER_SOURCES=$(ls APIObservabilityKit/Player/*.swift | grep -v 'APIAnalytics+Player.swift')

# shellcheck disable=SC2086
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
    APIObservabilityKit/Analytics/AnalyticsScreenFilter.swift \
    APIObservabilityKit/Performance/*.swift \
    $PLAYER_SOURCES \
    Tests/Support/DeviceInfo.swift Tests/PlayerTests.swift \
    -o "$TEMP_DIR/player-tests"
"$TEMP_DIR/player-tests"
