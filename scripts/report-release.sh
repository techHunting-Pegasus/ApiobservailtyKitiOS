#!/bin/bash
#
# Release Monitor: tells the dashboard that an Xcode Archive was made, with the
# app version, build number, build UUIDs and the last git commit (hash, message,
# date, author name and email, branch, uncommitted changes).
#
#   scripts/report-release.sh [--archive <.xcarchive> | --dsym <.dSYM | folder>] [--src <SRCROOT>]
#                             [--url <backend URL>] [--api-key <key>] [--plist <APIObservability-Info.plist>]
#                             [--version <1.2.0>] [--build <45>]
#
# `run-dsym-upload` calls it by itself on every Archive (ACTION=install), so no
# extra setup is needed. It can also run as an Archive post-action or by hand.
#
# Values come from, first one set: the arguments, Xcode's MARKETING_VERSION /
# CURRENT_PROJECT_VERSION, the archive's Info.plist. API_KEY / BASE_URL come
# from APIObservability-Info.plist (APIOBS_API_KEY / APIOBS_URL override them).
#
# A project without git is still reported (version and build only). The author
# email can be turned off per project in the dashboard Settings.
#
# It ALWAYS exits 0: an archive must never fail because of this script.

set -uo pipefail

URL="${APIOBS_URL:-}"
API_KEY="${APIOBS_API_KEY:-}"
PLIST=""
ARCHIVE="${ARCHIVE_PATH:-}"
DSYM_PATH=""
SRC="${SRCROOT:-}"
APP_VERSION="${MARKETING_VERSION:-}"
BUILD_NUMBER="${CURRENT_PROJECT_VERSION:-}"
BUILD_UUIDS=""
# One message field separator for `git log` (ASCII unit separator).
SEP=$'\x1f'

print_usage() {
    echo "usage: report-release.sh [--archive <path> | --dsym <path>] [--src <SRCROOT>] [--url <URL>] [--api-key <key>] [--plist <path>] [--version <v>] [--build <n>]"
}

# Ends the script. Always 0, after a hint on how to run it again by hand.
give_up() {
    echo "warning: APIObservability release report: $1"
    echo "warning: run it again by hand: scripts/report-release.sh --archive <MyApp.xcarchive> --src <project folder>"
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
            --build) BUILD_NUMBER="${2:-}"; shift 2 ;;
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
    [ -n "$SRC" ] || return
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

# MARK: - Build facts

# Version and build from the archive's Info.plist when Xcode did not give them.
read_version() {
    if [ -n "$ARCHIVE" ] && [ -f "$ARCHIVE/Info.plist" ]; then
        APP_VERSION="${APP_VERSION:-$(plist_value "$ARCHIVE/Info.plist" ApplicationProperties:CFBundleShortVersionString)}"
        BUILD_NUMBER="${BUILD_NUMBER:-$(plist_value "$ARCHIVE/Info.plist" ApplicationProperties:CFBundleVersion)}"
    fi
    [ -n "$APP_VERSION" ] && [ -n "$BUILD_NUMBER" ] || give_up "app version or build number not found (pass --archive, or --version and --build)"
}

# dSYM UUIDs link the release to crash reports. Optional: none is not an error.
read_build_uuids() {
    local location="$DSYM_PATH" file
    if [ -z "$location" ] && [ -n "$ARCHIVE" ]; then location="$ARCHIVE/dSYMs"; fi
    [ -n "$location" ] && [ -e "$location" ] || return 0
    while IFS= read -r file; do
        BUILD_UUIDS="$BUILD_UUIDS $(xcrun dwarfdump --uuid "$file" 2>/dev/null | awk '/^UUID:/ { print toupper($2) }' | tr '\n' ' ')"
    done < <(find "$location" -path "*.dSYM/Contents/Resources/DWARF/*" -type f 2>/dev/null)
    BUILD_UUIDS="$(echo $BUILD_UUIDS | tr ' ' '\n' | sort -u | head -n 20 | tr '\n' ' ')"
}

# CI checkouts are often a detached HEAD: take the branch from the CI instead.
current_branch() {
    local branch
    branch="$(git -C "$SRC" rev-parse --abbrev-ref HEAD 2>/dev/null)"
    if [ -z "$branch" ] || [ "$branch" = "HEAD" ]; then
        branch="${GITHUB_HEAD_REF:-${GITHUB_REF_NAME:-${CI_COMMIT_REF_NAME:-${BITRISE_GIT_BRANCH:-${CI_BRANCH:-}}}}}"
    fi
    echo "$branch"
}

# Prints the "git" JSON object, or nothing when SRC is not inside a git work tree.
git_json() {
    [ -n "$SRC" ] && command -v git > /dev/null 2>&1 || return 0
    [ "$(git -C "$SRC" rev-parse --is-inside-work-tree 2>/dev/null)" = "true" ] || return 0

    local line hash date name email subject dirty=false
    line="$(git -C "$SRC" log -1 --format="%H$SEP%cI$SEP%an$SEP%ae$SEP%s" 2>/dev/null)" || return 0
    [ -n "$line" ] || return 0   # a repo with no commit yet
    IFS="$SEP" read -r hash date name email subject <<< "$line"
    # Only tracked files: build products and new untracked files are not "changes".
    if [ -n "$(git -C "$SRC" status --porcelain --untracked-files=no 2>/dev/null)" ]; then dirty=true; fi

    printf '{"commitHash":%s,"committedAt":%s,"authorName":%s,"authorEmail":%s,"commitMessage":%s,"branch":%s,"isDirty":%s}' \
        "$(json_string "$hash")" "$(json_string "$date")" "$(json_string "$name")" "$(json_string "$email")" \
        "$(json_string "$subject")" "$(json_string "$(current_branch)")" "$dirty"
}

# MARK: - HTTP

# JSON string: backslashes and quotes escaped, control characters dropped.
json_string() {
    printf '"%s"' "$(printf '%s' "$1" | tr -d '\000-\037' | sed 's/\\/\\\\/g; s/"/\\"/g')"
}

release_json() {
    local uuids="" uuid git
    for uuid in $BUILD_UUIDS; do uuids="$uuids${uuids:+,}\"$uuid\""; done
    git="$(git_json)"
    printf '{"appVersion":%s,"buildNumber":%s,"buildUuids":[%s],"archivedAt":"%s","git":%s}' \
        "$(json_string "$APP_VERSION")" "$(json_string "$BUILD_NUMBER")" "$uuids" \
        "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "${git:-null}"
}

# POSTs the release; 3 retries (2, 4, 8 s) on network errors, 429 and 5xx.
# The 60 s timeout covers a free Render instance waking up.
post_release() {
    local body="$1" attempt status response
    for attempt in 1 2 3 4; do
        response="$(printf '%s' "$body" | curl -sS --max-time 60 -w '\n%{http_code}' -X POST "$URL/api/v1/releases" \
            -H "X-API-Key: $API_KEY" -H "Content-Type: application/json" --data-binary @- 2>&1)"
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

main() {
    parse_arguments "$@"
    read_configuration
    read_version
    read_build_uuids

    local body response
    body="$(release_json)"
    echo "=== $(date "+%Y-%m-%d %H:%M:%S") release $APP_VERSION ($BUILD_NUMBER)"
    response="$(post_release "$body")" || give_up "the backend did not accept the release (see above)"
    echo "release reported: $response"
    exit 0
}

main "$@"
