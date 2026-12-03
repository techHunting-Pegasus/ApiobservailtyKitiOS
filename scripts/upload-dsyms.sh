#!/bin/bash
#
# Uploads dSYM files to the API Observability backend so crash stacks show
# `function (file:line)` instead of raw addresses.
#
#   scripts/upload-dsyms.sh --url http://localhost:3001 --api-key <key> \
#       [--path <.xcarchive | .dSYM | folder>] [--strict] [--cache <file>]
#
# Key and URL can also come from APIOBS_API_KEY / APIOBS_URL, so nothing secret
# has to be written into the Xcode project. The key is never printed.
#
# Path default, first one set: $ARCHIVE_DSYMS_PATH, $ARCHIVE_PATH/dSYMs (Archive
# post-action), $DWARF_DSYM_FOLDER_PATH (Run Script build phase).
#
# --cache <file>: skip dSYMs whose UUIDs were already uploaded to this URL and
# project (API key), and
# record new successful uploads there (used by `run-dsym-upload` so ordinary
# rebuilds do not upload the same dSYM again).
#
# Exit code is 0 even when an upload fails, because an archive must never fail
# because of this script. Pass --strict to exit 1 on any failure instead.

set -uo pipefail

URL="${APIOBS_URL:-}"
API_KEY="${APIOBS_API_KEY:-}"
DSYM_PATH=""
STRICT=0
CACHE_FILE=""
FAILURES=0
# Cache entries are "<url> <key id> <uuid>". The key id is a hash, so the key itself
# is never written to disk; it makes a new project (new key) upload again.
CACHE_SCOPE=""

print_usage() {
    echo "usage: upload-dsyms.sh --url <backend URL> --api-key <key> [--path <path>] [--strict] [--cache <file>]"
}

# Reads the command line into the variables above.
parse_arguments() {
    while [ $# -gt 0 ]; do
        case "$1" in
            --url) URL="${2:-}"; shift 2 ;;
            --api-key) API_KEY="${2:-}"; shift 2 ;;
            --path) DSYM_PATH="${2:-}"; shift 2 ;;
            --strict) STRICT=1; shift ;;
            --cache) CACHE_FILE="${2:-}"; shift 2 ;;
            -h|--help) print_usage; exit 0 ;;
            *) echo "error: unknown argument $1"; print_usage; finish_with_error ;;
        esac
    done
}

# An error ends the script with 0 unless --strict, so a build is never broken by it.
finish_with_error() {
    if [ "$STRICT" = "1" ]; then exit 1; fi
    exit 0
}

# Picks the dSYM location from the Xcode environment when --path was not given.
default_path() {
    if [ -n "${ARCHIVE_DSYMS_PATH:-}" ]; then echo "$ARCHIVE_DSYMS_PATH"
    elif [ -n "${ARCHIVE_PATH:-}" ]; then echo "$ARCHIVE_PATH/dSYMs"
    elif [ -n "${DWARF_DSYM_FOLDER_PATH:-}" ]; then echo "$DWARF_DSYM_FOLDER_PATH"
    fi
}

# Lists every .dSYM bundle in an archive, a folder, or the path itself.
find_dsyms() {
    local path="$1"
    case "$path" in
        *.dSYM) echo "$path" ;;
        *.xcarchive) find "$path/dSYMs" -name "*.dSYM" -maxdepth 1 2>/dev/null ;;
        *) find "$path" -name "*.dSYM" -maxdepth 2 2>/dev/null ;;
    esac
}

# Prints the UUIDs in one DWARF file (one per architecture), uppercase.
uuids_of() {
    xcrun dwarfdump --uuid "$1" 2>/dev/null | awk '/^UUID:/ { print toupper($2) }'
}

# True when every UUID of the file is already in the cache for this URL.
already_uploaded() {
    local uuids="$1" uuid
    [ -n "$CACHE_FILE" ] && [ -f "$CACHE_FILE" ] && [ -n "$uuids" ] || return 1
    for uuid in $uuids; do
        grep -qxF "$CACHE_SCOPE $uuid" "$CACHE_FILE" || return 1
    done
    return 0
}

remember_uploaded() {
    local uuids="$1" uuid
    [ -n "$CACHE_FILE" ] || return 0
    mkdir -p "$(dirname "$CACHE_FILE")"
    for uuid in $uuids; do echo "$CACHE_SCOPE $uuid" >> "$CACHE_FILE"; done
}

# Uploads one DWARF file (the binary's debug info inside a .dSYM).
upload_dwarf_file() {
    local file="$1"
    local name uuids response
    name="$(basename "$file")"
    uuids="$(uuids_of "$file")"
    xcrun dwarfdump --uuid "$file" 2>/dev/null

    if already_uploaded "$uuids"; then
        echo "skip: $name already uploaded ($(echo $uuids | tr '\n' ' '))"
        return
    fi

    if response="$(curl -sS --fail-with-body --max-time 300 -X POST \
        "$URL/api/v1/symbols/dsyms?binaryName=${name// /%20}" \
        -H "X-API-Key: $API_KEY" \
        -H "Content-Type: application/octet-stream" \
        --data-binary @"$file" 2>&1)"; then
        echo "uploaded: $name -> $response"
        remember_uploaded "$uuids"
    else
        echo "error: upload of $name failed: $response"
        FAILURES=$((FAILURES + 1))
    fi
}

main() {
    parse_arguments "$@"
    URL="${URL%/}"
    if [ -z "$URL" ] || [ -z "$API_KEY" ]; then
        echo "error: backend URL and API key are required (--url/--api-key or APIOBS_URL/APIOBS_API_KEY)"
        finish_with_error
    fi

    # Inside Xcode: a Debug build usually makes no dSYM at all.
    if [ -n "${DEBUG_INFORMATION_FORMAT:-}" ] && [ "$DEBUG_INFORMATION_FORMAT" != "dwarf-with-dsym" ]; then
        echo "warning: DEBUG_INFORMATION_FORMAT is $DEBUG_INFORMATION_FORMAT, not dwarf-with-dsym: no dSYM is produced for this configuration"
    fi

    CACHE_SCOPE="$URL $(printf '%s' "$API_KEY" | shasum -a 256 | cut -c1-16)"

    DSYM_PATH="${DSYM_PATH:-$(default_path)}"
    if [ -z "$DSYM_PATH" ] || [ ! -e "$DSYM_PATH" ]; then
        echo "error: no dSYM path found (pass --path, or run from an Archive post-action / Run Script phase)"
        finish_with_error
    fi

    local dsyms
    dsyms="$(find_dsyms "$DSYM_PATH")"
    if [ -z "$dsyms" ]; then
        echo "error: no .dSYM found in $DSYM_PATH"
        finish_with_error
    fi

    echo "Uploading dSYMs from $DSYM_PATH to $URL"
    local dsym file
    while IFS= read -r dsym; do
        for file in "$dsym"/Contents/Resources/DWARF/*; do
            [ -f "$file" ] && upload_dwarf_file "$file"
        done
    done <<< "$dsyms"

    if [ "$FAILURES" -gt 0 ]; then
        echo "error: $FAILURES dSYM upload(s) failed"
        finish_with_error
    fi
    echo "dSYM upload finished"
}

main "$@"
