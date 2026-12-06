#!/bin/bash
# Tests scripts/report-release.sh against a tiny local recording server
# (python3, no network): a normal git repo, quotes and emoji in the commit,
# uncommitted changes, detached HEAD on CI, no git at all, and exit 0 when
# the server is down. The server checks every body is valid JSON.
set -euo pipefail

PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TEMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/api-observability-release-tests.XXXXXX")"
SERVER_PID=""
trap '[ -n "$SERVER_PID" ] && kill "$SERVER_PID" 2>/dev/null; rm -rf "$TEMP_DIR"' EXIT

REPO="$TEMP_DIR/App"
PLAIN="$TEMP_DIR/NoGit"
RECORD="$TEMP_DIR/requests.jsonl"
FAILURES=0

check() {
    if eval "$2"; then echo "PASS: $1"; else echo "FAIL: $1"; FAILURES=$((FAILURES + 1)); fi
}

# Value of one field in the last recorded body ("git.authorName" style paths).
last_field() {
    python3 -c '
import json, sys
body = json.loads(open(sys.argv[1]).read().splitlines()[-1])["body"]
value = body
for key in sys.argv[2].split("."):
    value = None if value is None else value.get(key)
print("null" if value is None else value)
' "$RECORD" "$1"
}

make_repos() {
    mkdir -p "$REPO" "$PLAIN"
    git -C "$REPO" init -q
    printf 'let a = 1\n' > "$REPO/App.swift"
    git -C "$REPO" add App.swift
    GIT_COMMITTER_DATE="2026-12-07T09:30:00+05:30" git -C "$REPO" \
        -c user.name='Dev "Quote" One 🚀' -c user.email=dev@example.com \
        commit -q -m 'Fix "login" crash \ path' -m 'Body line that is not sent'
    git -C "$REPO" branch -M release/1.2
}

# Records every request body (parsed as JSON, so bad escaping fails the test).
start_server() {
    cat > "$TEMP_DIR/server.py" <<'PY'
import json, sys
from http.server import BaseHTTPRequestHandler, HTTPServer

record = sys.argv[1]

class Handler(BaseHTTPRequestHandler):
    def do_POST(self):
        raw = self.rfile.read(int(self.headers["Content-Length"])).decode()
        try:
            body = json.loads(raw)
        except ValueError:
            self.send_response(422); self.end_headers(); return
        with open(record, "a") as out:
            out.write(json.dumps({"path": self.path, "key": self.headers.get("X-API-Key"), "body": body}) + "\n")
        data = b'{"id":"r1","created":true}'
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

report() {
    local src="$1"; shift
    "$PROJECT_ROOT/scripts/report-release.sh" --src "$src" --url "http://127.0.0.1:$PORT" \
        --api-key test-key --version 1.2.0 --build 45 "$@"
}

make_repos
start_server
PORT="$(cat "$TEMP_DIR/port")"

report "$REPO" > /dev/null
check "posts to /api/v1/releases with the API key" "[ \"\$(tail -n1 '$RECORD' | python3 -c 'import json,sys; r=json.load(sys.stdin); print(r[\"path\"], r[\"key\"])')\" = '/api/v1/releases test-key' ]"
check "sends version and build" "[ \"\$(last_field appVersion) \$(last_field buildNumber)\" = '1.2.0 45' ]"
check "sends the full commit hash" "[ \"\$(last_field git.commitHash)\" = \"\$(git -C '$REPO' rev-parse HEAD)\" ]"
check "escapes quotes, backslash and emoji in author and message" "[ \"\$(last_field git.authorName)\" = 'Dev \"Quote\" One 🚀' ] && [ \"\$(last_field git.commitMessage)\" = 'Fix \"login\" crash \\ path' ]"
check "sends email, commit date and branch" "[ \"\$(last_field git.authorEmail)\" = dev@example.com ] && [ \"\$(last_field git.committedAt)\" = 2026-12-07T09:30:00+05:30 ] && [ \"\$(last_field git.branch)\" = release/1.2 ]"
check "a clean tree is not dirty" "[ \"\$(last_field git.isDirty)\" = False ]"

printf 'let a = 2\n' > "$REPO/App.swift"
report "$REPO" > /dev/null
check "a changed tracked file marks the release dirty" "[ \"\$(last_field git.isDirty)\" = True ]"

git -C "$REPO" checkout -q --detach
GITHUB_REF_NAME=ci-branch report "$REPO" > /dev/null
check "detached HEAD takes the branch from the CI" "[ \"\$(last_field git.branch)\" = ci-branch ]"

report "$PLAIN" > /dev/null
check "a folder without git still reports, with git null" "[ \"\$(last_field git)\" = null ] && [ \"\$(last_field appVersion)\" = 1.2.0 ]"

NO_VERSION_STATUS=0
"$PROJECT_ROOT/scripts/report-release.sh" --src "$REPO" --url "http://127.0.0.1:$PORT" --api-key k > "$TEMP_DIR/nover.log" 2>&1 || NO_VERSION_STATUS=$?
check "no version: warns and exits 0" "[ $NO_VERSION_STATUS -eq 0 ] && grep -q 'version or build number not found' '$TEMP_DIR/nover.log'"

# Server down: port 9 (discard) is closed; the script must still exit 0.
DOWN_STATUS=0
"$PROJECT_ROOT/scripts/report-release.sh" --src "$REPO" --url "http://127.0.0.1:9" --api-key k \
    --version 1 --build 1 > "$TEMP_DIR/down.log" 2>&1 || DOWN_STATUS=$?
check "exits 0 and warns when the server is down" "[ $DOWN_STATUS -eq 0 ] && grep -q 'warning:' '$TEMP_DIR/down.log'"

if [ "$FAILURES" -gt 0 ]; then echo "$FAILURES report-release test(s) failed"; exit 1; fi
echo "All report-release tests passed"
