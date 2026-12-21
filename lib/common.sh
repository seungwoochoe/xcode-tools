#!/bin/bash

# Shared functions for xcode-build and xcode-test

# Print a usage error and exit.
# Usage: usage_error "message"
usage_error() {
    echo "$1" >&2
    echo "Use --help for usage information" >&2
    exit 1
}

# Parse the command line shared by both commands. Sets POSITIONAL, DEST_ARGS,
# EXTRA_ARGS, RESULT_PATH and HOST; -h/--help calls the caller's show_help.
# --result-path and --host are accepted only when ACCEPTS_RESULT_PATH is 1.
# Usage: parse_arguments "$@"
# shellcheck disable=SC2034  # The sourcing command reads these globals.
parse_arguments() {
    POSITIONAL=()
    DEST_ARGS=()
    EXTRA_ARGS=()
    RESULT_PATH=""
    HOST=""

    while [[ $# -gt 0 ]]; do
        case "$1" in
            -h|--help)
                show_help
                exit 0
                ;;
            -destination)
                DEST_ARGS=(-destination "$2")
                shift 2
                ;;
            --result-path)
                [[ "${ACCEPTS_RESULT_PATH:-0}" == 1 ]] || usage_error "Unknown option: $1"
                RESULT_PATH="$2"
                shift 2
                ;;
            --host)
                [[ "${ACCEPTS_RESULT_PATH:-0}" == 1 ]] || usage_error "Unknown option: $1"
                HOST="$2"
                shift 2
                ;;
            --)
                shift
                EXTRA_ARGS=("$@")
                break
                ;;
            -*)
                usage_error "Unknown option: $1"
                ;;
            *)
                POSITIONAL+=("$1")
                shift
                ;;
        esac
    done

    [[ ${#POSITIONAL[@]} -ge 1 ]] || usage_error "Error: scheme is required"
}

# Run xcodebuild, retrying while a concurrent build holds the build database.
# Sets XCODEBUILD_OUTPUT. Removes RESULT_PATH (when set) before each attempt.
# Writes xcodebuild's process ID to XCODEBUILD_PID_FILE, when set.
# Usage: run_xcodebuild <xcodebuild args...>
run_xcodebuild() {
    local retries=0 max_retries=5 status
    while true; do
        [[ -n "${RESULT_PATH:-}" ]] && rm -rf "$RESULT_PATH"
        if [[ -n "${XCODEBUILD_PID_FILE:-}" ]]; then
            # A trapped signal interrupts wait, unlike a command substitution.
            # Keep the device locked until the test process has actually exited.
            xcodebuild "$@" 9>&- >"$XCODEBUILD_PID_FILE.log" 2>&1 &
            XCODEBUILD_PID=$!
            echo "$XCODEBUILD_PID" > "$XCODEBUILD_PID_FILE"
            wait "$XCODEBUILD_PID"
            status=$?
            XCODEBUILD_PID=""
            XCODEBUILD_OUTPUT=$(cat "$XCODEBUILD_PID_FILE.log")
        else
            XCODEBUILD_OUTPUT=$(xcodebuild "$@" 2>&1)
            status=$?
        fi
        if [[ $status -eq 0 || $retries -ge $max_retries ||
              "$XCODEBUILD_OUTPUT" != *"database is locked"* ]]; then
            return $status
        fi
        retries=$((retries + 1))
        echo "Build database locked. Retrying ($retries/$max_retries)..."
        sleep 1
    done
}

# Extract compilation errors from xcodebuild output
# Usage: extract_errors "$BUILD_OUTPUT"
extract_errors() {
    local output="$1"
    echo "$output" | grep -oE "[^[:space:]]+:[0-9]+:[0-9]+: error:.*" | sort -fu || true
}

# Extract compilation warnings from xcodebuild output
# Usage: extract_warnings "$BUILD_OUTPUT"
extract_warnings() {
    local output="$1"
    echo "$output" | grep -E ":[0-9]+:[0-9]+: warning:" | sort -u || true
}

# Print warnings if present
# Usage: print_warnings "$BUILD_OUTPUT"
print_warnings() {
    local warnings
    warnings=$(extract_warnings "$1")
    if [[ -n "$warnings" ]]; then
        echo ""
        echo "⚠ Warnings:"
        echo "$warnings"
    fi
}

# Show broader error patterns when no source-located errors can be extracted
# (linker, signing, package resolution, unknown scheme or destination).
# Usage: show_fallback_errors "$BUILD_OUTPUT"
show_fallback_errors() {
    local output="$1"
    local broader_errors
    broader_errors=$(echo "$output" | grep -E "error:" | head -20 || true)

    if [[ -n "$broader_errors" ]]; then
        echo "$broader_errors"
    else
        echo "Could not extract specific errors. Last 20 lines:"
        echo "$output" | tail -20
    fi
}

# Print enabled UI-test targets, one per line. If the project contains UI
# tests but the selection is unknown, return failure so simulators stay exclusive.
# Usage: ui_test_targets <scheme> [extra xcodebuild args...]
ui_test_targets() {
    local scheme="$1"
    shift

    local ui_targets
    ui_targets=$(find . -maxdepth 3 \( -name project.pbxproj -o -name project.xcproj \) -path '*.xcodeproj/*' -exec awk '
        /isa = PBXNativeTarget;/ { name = "" }
        /^[[:space:]]*name = / { name = $0; sub(/^[[:space:]]*name = /, "", name); sub(/;$/, "", name); gsub(/"/, "", name) }
        /productType = "com.apple.product-type.bundle.ui-testing";/ { print name }
        /"name": "/ { split($0, parts, "\""); name = parts[4] }
        /"product-type": "bundle.ui-testing"/ { print name }' {} + | sort -u) || return 1
    [[ -n "$ui_targets" ]] || return 0

    local argument selected="" skipped="" plan_name="" expect_plan=""
    for argument in "$@"; do
        if [[ -n "$expect_plan" ]]; then
            plan_name="$argument"
            expect_plan=""
            continue
        fi
        case "$argument" in
            -only-testing:*) argument="${argument#-only-testing:}"; selected+="${argument%%/*}"$'\n' ;;
            -skip-testing:*/*) ;;
            -skip-testing:*) skipped+="${argument#-skip-testing:}"$'\n' ;;
            -testPlan) expect_plan=1 ;;
        esac
    done

    if [[ -z "$selected" ]]; then
        local scheme_file plan_file=""
        if [[ -z "$plan_name" ]]; then
            scheme_file=$(find . -maxdepth 5 -name "$scheme.xcscheme" -path '*xcschemes/*' | head -1)
            [[ -n "$scheme_file" ]] || return 1
            plan_name=$(awk '
                /<TestPlanReference/ { reference = "" }
                /reference *= *"container:/ { reference = $0; sub(/.*container:/, "", reference); sub(/".*/, "", reference) }
                /default *= *"YES"/ && reference != "" { print reference; exit }' "$scheme_file")
            plan_name="${plan_name%.xctestplan}"
        fi
        if [[ -n "$plan_name" ]]; then
            plan_file=$(find . -maxdepth 4 -path "*/${plan_name}.xctestplan" | head -1)
            [[ -n "$plan_file" ]] || return 1
            selected=$(jq -r '.testTargets[] | select(.enabled != false) | .target.name' "$plan_file" 2>/dev/null) || return 1
        else
            selected=$(awk '
                /<TestableReference/ { inside = 1; skip = 0 }
                inside && /skipped *= *"YES"/ { skip = 1 }
                inside && /BlueprintName *= *"/ { name = $0; sub(/.*BlueprintName *= *"/, "", name); sub(/".*/, "", name); if (!skip) print name }
                /<\/TestableReference>/ { inside = 0 }' "$scheme_file")
            [[ -n "$selected" ]] || return 1
        fi
    fi

    local target
    while IFS= read -r target; do
        [[ -n "$target" ]] || continue
        grep -qxF "$target" <<< "$ui_targets" || continue
        grep -qxF "$target" <<< "$skipped" && continue
        echo "$target"
    done <<< "$selected" | sort -u
}
