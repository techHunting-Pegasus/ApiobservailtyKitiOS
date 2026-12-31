#!/bin/bash
# Transparency tests: the app must get the same answers with the SDK as without it
# (cookies, logins, certificates, redirects, bodies, cache, timeouts). Runs on macOS.
set -euo pipefail

PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TEMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/api-observability-transparency.XXXXXX")"
trap 'rm -rf "$TEMP_DIR"' EXIT
cd "$PROJECT_ROOT"

xcrun swiftc -swift-version 5 -parse-as-library -module-cache-path "$TEMP_DIR/module-cache" \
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
    Tests/Support/DeviceInfo.swift Tests/TransparencyTests.swift \
    -o "$TEMP_DIR/transparency-tests"
openssl req -x509 -newkey rsa:2048 -nodes -keyout "$TEMP_DIR/key.pem" -out "$TEMP_DIR/certificate.pem" \
    -days 30 -subj /CN=127.0.0.1 -addext "subjectAltName=IP:127.0.0.1" 2> /dev/null

for mode in plain sdk; do
    # Own home and temp folders: cookies, cache and logs of earlier runs cannot interfere.
    mkdir -p "$TEMP_DIR/$mode/tmp"
    python3 Tests/run_transparency_server.py "$TEMP_DIR/certificate.pem" "$TEMP_DIR/key.pem" \
        env CFFIXED_USER_HOME="$TEMP_DIR/$mode" TMPDIR="$TEMP_DIR/$mode/tmp/" \
        "$TEMP_DIR/transparency-tests" "$mode" "{http}" "{https}" > "$TEMP_DIR/$mode.txt" \
        || { cat "$TEMP_DIR/$mode.txt"; echo "FAIL: the $mode run failed"; exit 1; }
    grep '^APP ' "$TEMP_DIR/$mode.txt" > "$TEMP_DIR/$mode-app.txt"
done
cat "$TEMP_DIR/sdk.txt"
echo "--- Differences ('<' without SDK, '>' with SDK) ---"
diff "$TEMP_DIR/plain-app.txt" "$TEMP_DIR/sdk-app.txt" || { echo "FAIL: the app notices the SDK"; exit 1; }
echo "PASS: the app gets the same answers with and without the SDK"
