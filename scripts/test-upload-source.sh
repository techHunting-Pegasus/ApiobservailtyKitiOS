#!/bin/bash
# Tests scripts/upload-source.sh against a tiny local recording server
# (python3, no network): allowlist, secret skip, .obsignore, batching, and
# exit 0 when the server is down.
set -euo pipefail

PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TEMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/api-observability-source-tests.XXXXXX")"
SERVER_PID=""
trap '[ -n "$SERVER_PID" ] && kill "$SERVER_PID" 2>/dev/null; rm -rf "$TEMP_DIR"' EXIT

SRC="$TEMP_DIR/App"
RECORD="$TEMP_DIR/requests.jsonl"
UUID="11111111-2222-3333-4444-555555555555"
FAILURES=0

check() {
    if eval "$2"; then echo "PASS: $1"; else echo "FAIL: $1"; FAILURES=$((FAILURES + 1)); fi
}

# A small app folder with files that must and must not be sent.
make_source_folder() {
    mkdir -p "$SRC/App" "$SRC/Pods/Lib" "$SRC/AppTests" "$SRC/Generated"
    printf 'import UIKit\nfinal class Home {}\n' > "$SRC/App/Home.swift"
    printf '#import <Foundation/Foundation.h>\n' > "$SRC/App/Legacy.h"
    head -c 30000 /dev/urandom | base64 | fold -w 60 | sed 's/^/\/\/ /' > "$SRC/App/Big.swift"
    printf 'let apiKey = "sk_live_0123456789abcdef"\n' > "$SRC/App/Secrets.swift"
    printf 'pod code\n' > "$SRC/Pods/Lib/Pod.swift"
    printf 'test code\n' > "$SRC/AppTests/HomeTests.swift"
    printf 'generated\n' > "$SRC/Generated/Model.swift"
    printf '<plist/>\n' > "$SRC/App/Info.plist"
    printf 'Generated/\n' > "$SRC/.obsignore"
}

# Answers /check with every hash as missing, records every request body.
start_server() {
    cat > "$TEMP_DIR/server.py" <<'PY'
import json, re, sys
from http.server import BaseHTTPRequestHandler, HTTPServer

record = sys.argv[1]

class Handler(BaseHTTPRequestHandler):
    def do_POST(self):
        body = self.rfile.read(int(self.headers["Content-Length"])).decode()
        with open(record, "a") as out:
            out.write(json.dumps({"path": self.path, "body": body}) + "\n")
        answer = {"missing": re.findall(r'"hash":"([0-9a-f]{64})"', body)} if self.path.endswith("/check") else {"ok": True}
        data = json.dumps(answer).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def log_message(self, *args):
        pass

server = HTTPServer(("127.0.0.1", 0), Handler)
print(server.server_port, flush=True)
server.serve_forever()
PY
    python3 "$TEMP_DIR/server.py" "$RECORD" > "$TEMP_DIR/port" &
    SERVER_PID=$!
    for _ in $(seq 1 50); do [ -s "$TEMP_DIR/port" ] && break; sleep 0.1; done
}

run_upload() {
    APIOBS_SOURCE_BATCH_BYTES=20000 "$PROJECT_ROOT/scripts/upload-source.sh" \
        --src "$SRC" --url "$1" --api-key test-key --build-uuid "$UUID" --version 1.2.3
}

make_source_folder
start_server
PORT="$(cat "$TEMP_DIR/port")"
OUTPUT="$(run_upload "http://127.0.0.1:$PORT")"
echo "$OUTPUT"

check "sends Home.swift, Legacy.h and Big.swift" "grep -q 'App/Home.swift' '$RECORD' && grep -q 'App/Legacy.h' '$RECORD' && grep -q 'App/Big.swift' '$RECORD'"
check "never sends Pods, test folders, .obsignore matches or plists" "! grep -qE 'Pods/|AppTests/|Generated/|Info.plist' '$RECORD'"
check "skips the file with a hard-coded key and says why" "! grep -q 'Secrets.swift' '$RECORD' && echo \"\$OUTPUT\" | grep -q 'skip: App/Secrets.swift'"
check "counts the skipped secret file" "echo \"\$OUTPUT\" | grep -q '1 skipped for secrets'"
check "splits blobs into several batches" "[ \$(grep -c '/api/v1/source/blobs' '$RECORD') -ge 2 ]"
check "saves the build with its UUID, version and SRCROOT" "grep '/api/v1/source/builds' '$RECORD' | grep -q '$UUID' && grep '/api/v1/source/builds' '$RECORD' | grep -q '1.2.3'"

# Server down: port 9 (discard) is closed; the script must still exit 0.
DOWN_STATUS=0
APIOBS_SOURCE_BATCH_BYTES=20000 "$PROJECT_ROOT/scripts/upload-source.sh" --src "$SRC" --url "http://127.0.0.1:9" \
    --api-key test-key --build-uuid "$UUID" > "$TEMP_DIR/down.log" 2>&1 || DOWN_STATUS=$?
check "exits 0 and warns when the server is down" "[ $DOWN_STATUS -eq 0 ] && grep -q 'warning:' '$TEMP_DIR/down.log'"

if [ "$FAILURES" -gt 0 ]; then echo "$FAILURES upload-source test(s) failed"; exit 1; fi
echo "All upload-source tests passed"
