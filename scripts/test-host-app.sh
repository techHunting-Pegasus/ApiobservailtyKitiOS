#!/bin/bash
# Runs a small app with the WHOLE SDK in the iOS Simulator while everything goes
# wrong (see Tests/HostApp/HostApp.swift), once with the SDK's server down and
# once with a server that answers garbage. Needs one booted simulator.
# ONLY_NORMAL_ANSWERS=1 leaves out answers with broken or extreme JSON.
set -euo pipefail

if [ "${1:-}" = "--with-server" ]; then # Second step, called below by the test server.
    APP_SERVER="$2"
    for sdk_server in "http://127.0.0.1:9" "$APP_SERVER/garbage"; do
        : > "$REPORT_FILE"
        env SIMCTL_CHILD_APP_SERVER="$APP_SERVER" SIMCTL_CHILD_SDK_SERVER="$sdk_server" \
            SIMCTL_CHILD_REPORT_FILE="$REPORT_FILE" \
            ${ONLY_NORMAL_ANSWERS:+SIMCTL_CHILD_ONLY_NORMAL_ANSWERS=1} \
            xcrun simctl launch --terminate-running-process booted "$BUNDLE_ID" > /dev/null
        for _ in $(seq 1 240); do
            if grep -q "HOST APP PASS" "$REPORT_FILE"; then break; fi
            if ! pgrep -f "HostApp.app/HostApp" > /dev/null; then sleep 1; break; fi
            sleep 1
        done
        cat "$REPORT_FILE"
        grep -q "HOST APP PASS" "$REPORT_FILE" || { echo "FAIL: the app crashed or hung"; exit 1; }
    done
    exit 0
fi

PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TEMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/api-observability-host-app.XXXXXX")"
trap 'rm -rf "$TEMP_DIR"' EXIT
cd "$PROJECT_ROOT"
export BUNDLE_ID="com.apiobservability.hostapp" REPORT_FILE="$TEMP_DIR/report.txt"

APP="$TEMP_DIR/HostApp.app"
mkdir -p "$APP"
cat > "$APP/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
<key>CFBundleExecutable</key><string>HostApp</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>CFBundleVersion</key><string>1</string>
<key>UILaunchScreen</key><dict/>
<key>NSAppTransportSecurity</key><dict><key>NSAllowsArbitraryLoads</key><true/></dict>
</dict></plist>
PLIST
# shellcheck disable=SC2046
xcrun -sdk iphonesimulator swiftc -swift-version 5 ${OPTIMIZE:-} -parse-as-library \
    -target "$(uname -m)-apple-ios17.6-simulator" -module-cache-path "$TEMP_DIR/module-cache" \
    $(find APIObservabilityKit -name '*.swift') Tests/HostApp/HostApp.swift -o "$APP/HostApp"
codesign --force --sign - "$APP"
xcrun simctl install booted "$APP"
python3 Tests/run_host_safety_server.py bash scripts/test-host-app.sh --with-server "{url}"
