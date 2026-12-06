#!/bin/bash
#
# Uploads the app's source code (Swift / Objective-C / C only) so the dashboard
# can show the lines around a crash or performance problem. OFF by default:
# the backend refuses it until "Upload source code at archive" is turned on in
# the project's Settings.
#
#   scripts/upload-source.sh [--archive <.xcarchive> | --dsym <.dSYM | folder>] [--src <SRCROOT>]
#                            [--url <backend URL>] [--api-key <key>] [--plist <APIObservability-Info.plist>]
#
# In an Archive post-action (next to upload-dsyms.sh) no argument is needed:
# it uses $ARCHIVE_PATH and $SRCROOT, and reads API_KEY / BASE_URL from
# APIObservability-Info.plist (APIOBS_API_KEY / APIOBS_URL override them).
#
# What is sent: only .swift .m .mm .h .c .cpp files under SRCROOT, never Pods,
# Carthage, .build, DerivedData, build, test folders, .git, node_modules, files
# matching SRCROOT/.obsignore, plists, xcconfigs, .env files or keys. A file
# that looks like it holds a secret is skipped (the reason is printed).
# Files already on the server (same sha256) are not sent again.
#
# It ALWAYS exits 0: an archive must never fail because of this script.

set -uo pipefail

URL="${APIOBS_URL:-}"
API_KEY="${APIOBS_API_KEY:-}"
PLIST=""
ARCHIVE="${ARCHIVE_PATH:-}"
DSYM_PATH=""
SRC="${SRCROOT:-}"
BUILD_UUIDS=""
APP_VERSION="${MARKETING_VERSION:-}"
# The server accepts 12 MB per request; batches stay under 8 MB of base64.
BATCH_BYTES="${APIOBS_SOURCE_BATCH_BYTES:-8000000}"
CHECK_CHUNK=5000
WORK_DIR=""

print_usage() {
    echo "usage: upload-source.sh [--archive <path> | --dsym <path>] [--src <SRCROOT>] [--url <URL>] [--api-key <key>] [--plist <path>]"
}

# Ends the script. Always 0, after a hint on how to run it again by hand.
give_up() {
    echo "warning: APIObservability source upload: $1"
    echo "warning: run it again by hand: scripts/upload-source.sh --archive <MyApp.xcarchive> --src <project folder>"
    exit 0
}

parse_arguments() {
    while [ $# -gt 0 ]; do
        case "$1" in
            --archive) ARCHIVE="${2:-}"; shift 2 ;;
            --dsym) DSYM_PATH="${2:-}"; shift 2 ;;
            --src) SRC="${2:-}"; shift 2 ;;
            --url) URL="${2:-}"; shift 2 ;;
            --api-key) API_KEY="${2:-}"; shift 2 ;;
            --plist) PLIST="${2:-}"; shift 2 ;;
            --version) APP_VERSION="${2:-}"; shift 2 ;;
            # For tests and builds without a dSYM: the build's UUID itself (repeatable).
            --build-uuid) BUILD_UUIDS="$BUILD_UUIDS $(echo "${2:-}" | tr '[:lower:]' '[:upper:]')"; shift 2 ;;
            -h|--help) print_usage; exit 0 ;;
            *) print_usage; give_up "unknown argument $1" ;;
        esac
    done
}

# MARK: - Configuration (same plist as run-dsym-upload)

plist_value() {
    /usr/libexec/PlistBuddy -c "Print :$2" "$1" 2>/dev/null
}

find_plist() {
    if [ -n "$PLIST" ]; then echo "$PLIST"; return; fi
    find "$SRC" -maxdepth 4 -name "APIObservability-Info.plist" \
        -not -path "*/build/*" -not -path "*/DerivedData/*" 2>/dev/null | head -n 1
}

read_configuration() {
    local plist
    plist="$(find_plist)"
    if [ -n "$plist" ] && [ -f "$plist" ]; then
        API_KEY="${API_KEY:-$(plist_value "$plist" API_KEY)}"
        URL="${URL:-$(plist_value "$plist" BASE_URL)}"
    fi
    URL="${URL%/}"
    [ -n "$API_KEY" ] && [ -n "$URL" ] || give_up "API_KEY and BASE_URL not found (APIObservability-Info.plist or --url/--api-key)"
}

# MARK: - Build UUIDs (they link the source to crash and performance reports)

dsym_location() {
    if [ -n "$DSYM_PATH" ]; then echo "$DSYM_PATH"
    elif [ -n "$ARCHIVE" ]; then echo "$ARCHIVE/dSYMs"
    elif [ -n "${DWARF_DSYM_FOLDER_PATH:-}" ]; then echo "$DWARF_DSYM_FOLDER_PATH"
    fi
}

read_build_uuids() {
    local location file
    location="$(dsym_location)"
    if [ -n "$location" ] && [ -e "$location" ]; then
        while IFS= read -r file; do
            BUILD_UUIDS="$BUILD_UUIDS $(xcrun dwarfdump --uuid "$file" 2>/dev/null | awk '/^UUID:/ { print toupper($2) }' | tr '\n' ' ')"
        done < <(find "$location" -path "*.dSYM/Contents/Resources/DWARF/*" -type f 2>/dev/null)
    fi
    BUILD_UUIDS="$(echo $BUILD_UUIDS | tr ' ' '\n' | sort -u | tr '\n' ' ')"
    [ -n "${BUILD_UUIDS// /}" ] || give_up "no dSYM UUID found (pass --archive or --dsym)"
}

read_app_version() {
    [ -n "$APP_VERSION" ] && return
    if [ -n "$ARCHIVE" ] && [ -f "$ARCHIVE/Info.plist" ]; then
        APP_VERSION="$(plist_value "$ARCHIVE/Info.plist" ApplicationProperties:CFBundleShortVersionString)"
    fi
}

# MARK: - Which files are sent

# True when the relative path matches a line of SRCROOT/.obsignore (globs; a folder name skips it all).
is_ignored() {
    local relative="$1" pattern
    [ -f "$SRC/.obsignore" ] || return 1
    while IFS= read -r pattern || [ -n "$pattern" ]; do
        pattern="${pattern%/}"
        case "$pattern" in ''|'#'*) continue ;; esac
        # shellcheck disable=SC2254
        case "$relative" in $pattern|$pattern/*|*/$pattern|*/$pattern/*) return 0 ;; esac
    done < "$SRC/.obsignore"
    return 1
}

# Never sent, even if an allowlist mistake let it through.
is_forbidden_name() {
    case "$(basename "$1")" in
        *.plist|*.xcconfig|.env*|*.p12|*.pem|*.key|*.mobileprovision) return 0 ;;
    esac
    return 1
}

# Prints why a file looks like it holds a secret, or nothing.
secret_reason() {
    local file="$1"
    if grep -qE -- '-----BEGIN [A-Z ]*PRIVATE KEY-----' "$file"; then echo "private key block"; return; fi
    if grep -qiE '(api|secret|token|password)[A-Za-z_]*[[:space:]]*[:=][[:space:]]*"[^"]{12,}"' "$file"; then
        echo "hard-coded key/secret/token/password"; return
    fi
    if grep -qE '"[A-Fa-f0-9]{32,}"|"[A-Za-z0-9+/_-]{32,}={0,2}"' "$file"; then echo "long hex/base64 literal"; return; fi
}

# Writes "<sha256> <relative path>" lines for every file that may be sent.
list_source_files() {
    local out="$1" file relative reason
    SKIPPED_FOR_SECRETS=0
    while IFS= read -r -d '' file; do
        relative="${file#"$SRC"/}"
        is_forbidden_name "$relative" && continue
        is_ignored "$relative" && continue
        reason="$(secret_reason "$file")"
        if [ -n "$reason" ]; then
            echo "skip: $relative ($reason)"
            SKIPPED_FOR_SECRETS=$((SKIPPED_FOR_SECRETS + 1))
            continue
        fi
        echo "$(shasum -a 256 "$file" | cut -d' ' -f1) $relative" >> "$out"
    done < <(find "$SRC" \
        \( -type d \( -name Pods -o -name Carthage -o -name .build -o -name DerivedData -o -name build \
           -o -name .git -o -name node_modules -o -name '*Tests' -o -name '*UITests' -o -name '*.xcarchive' \) -prune \) \
        -o \( -type f \( -name '*.swift' -o -name '*.m' -o -name '*.mm' -o -name '*.h' -o -name '*.c' -o -name '*.cpp' \) -print0 \))
}

# MARK: - HTTP

# JSON string with quotes and backslashes escaped.
json_string() {
    printf '"%s"' "$(printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g')"
}

# POSTs a JSON file; prints the body. 3 retries (2, 4, 8 s) on network errors, 429 and 5xx.
post_json() {
    local path="$1" body_file="$2" attempt status response
    for attempt in 1 2 3 4; do
        response="$(curl -sS --max-time 60 -w '\n%{http_code}' -X POST "$URL/api/v1/source/$path" \
            -H "X-API-Key: $API_KEY" -H "Content-Type: application/json" --data-binary @"$body_file" 2>&1)"
        status="$(echo "$response" | tail -n 1)"
        response="$(echo "$response" | sed '$d')"
        case "$status" in
            2??) echo "$response"; return 0 ;;
            000|429|5??) [ "$attempt" -lt 4 ] && sleep $((2 ** attempt)) ;;
            *) echo "HTTP $status: $response" >&2; return 1 ;;
        esac
    done
    echo "HTTP $status after 3 retries: $response" >&2
    return 1
}

# Builds {"files":[{"path":..,"hash":..}, ...]} from lines "hash path" on stdin.
files_json() {
    local first=1 hash path
    printf '{"files":['
    while read -r hash path; do
        [ "$first" = 1 ] || printf ','
        first=0
        printf '{"path":%s,"hash":"%s"}' "$(json_string "$path")" "$hash"
    done
    printf ']}'
}

# MARK: - Upload steps

# Prints the hashes the server does not have yet (asked 5000 files at a time).
missing_hashes() {
    local list="$1" chunk response
    split -l "$CHECK_CHUNK" "$list" "$WORK_DIR/check-"
    for chunk in "$WORK_DIR"/check-*; do
        files_json < "$chunk" > "$WORK_DIR/check.json"
        response="$(post_json check "$WORK_DIR/check.json")" || return 1
        # No match just means nothing is missing.
        echo "$response" | grep -oE '[0-9a-f]{64}' || true
    done
}

# Sends one batch file {"files":[...]} and starts a new one.
send_batch() {
    [ -s "$WORK_DIR/batch.parts" ] || return 0
    { printf '{"files":['; paste -sd, "$WORK_DIR/batch.parts"; printf ']}'; } > "$WORK_DIR/batch.json"
    echo "uploading $(wc -l < "$WORK_DIR/batch.parts" | tr -d ' ') file(s), $(wc -c < "$WORK_DIR/batch.json" | tr -d ' ') bytes"
    post_json blobs "$WORK_DIR/batch.json" > /dev/null || return 1
    : > "$WORK_DIR/batch.parts"
}

# gzip + base64 each missing file, in batches of at most BATCH_BYTES.
upload_missing() {
    local list="$1" missing="$2" hash path encoded size=0
    : > "$WORK_DIR/batch.parts"
    while read -r hash path; do
        grep -qxF "$hash" "$missing" || continue
        encoded="$(gzip -c "$SRC/$path" | base64 | tr -d '\n')"
        if [ $((size + ${#encoded})) -gt "$BATCH_BYTES" ]; then
            send_batch || return 1
            size=0
        fi
        printf '{"hash":"%s","contentGzipBase64":"%s"}\n' "$hash" "$encoded" >> "$WORK_DIR/batch.parts"
        size=$((size + ${#encoded}))
    done < <(sort -u -k1,1 "$list")
    send_batch
}

# Links every build UUID to the full file list.
save_build() {
    local list="$1" uuids="" uuid
    for uuid in $BUILD_UUIDS; do uuids="$uuids${uuids:+,}\"$uuid\""; done
    {
        printf '{"buildUuids":[%s],"sourceRoot":%s,' "$uuids" "$(json_string "$SRC")"
        [ -n "$APP_VERSION" ] && printf '"appVersion":%s,' "$(json_string "$APP_VERSION")"
        files_json < "$list" | sed 's/^{//'
    } > "$WORK_DIR/build.json"
    post_json builds "$WORK_DIR/build.json"
}

main() {
    parse_arguments "$@"
    [ -n "$SRC" ] && [ -d "$SRC" ] || give_up "source folder not found (pass --src or run from Xcode)"
    SRC="$(cd "$SRC" && pwd)"
    read_configuration
    read_build_uuids
    read_app_version

    WORK_DIR="$(mktemp -d)"
    trap 'rm -rf "$WORK_DIR"' EXIT
    local list="$WORK_DIR/files.txt"
    : > "$list"
    list_source_files "$list"
    local count
    count="$(wc -l < "$list" | tr -d ' ')"
    echo "Source: $count file(s) to consider, $SKIPPED_FOR_SECRETS skipped for secrets, from $SRC"
    [ "$count" -gt 0 ] || give_up "no source files found in $SRC"

    missing_hashes "$list" | sort -u > "$WORK_DIR/missing.txt" || give_up "the server refused the check (is source upload on in project Settings?)"
    echo "$(wc -l < "$WORK_DIR/missing.txt" | tr -d ' ') new file(s) to upload to $URL"
    upload_missing "$list" "$WORK_DIR/missing.txt" || give_up "uploading files failed"
    save_build "$list" > /dev/null || give_up "saving the build failed"
    echo "Source upload finished: $count file(s) for build(s)$(echo " $BUILD_UUIDS" | sed 's/  */ /g')"
    exit 0
}

main "$@"
