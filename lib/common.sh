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
        # shellcheck disable=SC2016  # The inner shell expands these.
        XCODEBUILD_OUTPUT=$(sh -c 'echo $$ > "$0"; exec xcodebuild "$@"' "${XCODEBUILD_PID_FILE:-/dev/null}" "$@" 2>&1)
        status=$?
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

# Print the UI-test targets that a run of this scheme would put on this Mac's
# screen, one per line: nothing for a simulator destination, inside a
# --host run, or when XCODE_TEST_ON_THIS_SCREEN=1 allows it. A scheme or test
# plan that cannot be read counts as running none.
# Usage: screen_ui_test_targets <scheme> [extra xcodebuild args...]
screen_ui_test_targets() {
    local scheme="$1"
    shift
    [[ -z "${XCODE_REMOTE_DESKTOP_SESSION:-}" && "${XCODE_TEST_ON_THIS_SCREEN:-}" != 1 ]] || return 0
    [[ -z "${DEST_ARGS[1]:-}" || "${DEST_ARGS[1]}" == *platform=macOS* ]] || return 0

    local ui_targets
    ui_targets=$(find . -maxdepth 3 -name project.pbxproj -path '*.xcodeproj/*' -exec awk '
        /isa = PBXNativeTarget;/ { name = "" }
        /^\t\t\tname = / { name = $0; sub(/^\t\t\tname = /, "", name); sub(/;$/, "", name); gsub(/"/, "", name) }
        /productType = "com.apple.product-type.bundle.ui-testing";/ { print name }' {} + | sort -u)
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
        scheme_file=$(find . -maxdepth 5 -name "$scheme.xcscheme" -path '*xcschemes/*' | head -1)
        [[ -n "$scheme_file" ]] || return 0
        if [[ -z "$plan_name" ]]; then
            plan_name=$(awk '
                /<TestPlanReference/ { reference = "" }
                /reference = "container:/ { reference = $0; sub(/.*container:/, "", reference); sub(/".*/, "", reference) }
                /default = "YES"/ && reference != "" { print reference; exit }' "$scheme_file")
            plan_name="${plan_name%.xctestplan}"
        fi
        if [[ -n "$plan_name" ]]; then
            plan_file=$(find . -maxdepth 4 -path "*/${plan_name}.xctestplan" | head -1)
            [[ -n "$plan_file" ]] || return 0
            selected=$(jq -r '.testTargets[]? | select(.enabled != false) | .target.name' "$plan_file" 2>/dev/null)
        else
            selected=$(awk '
                /<TestableReference/ { inside = 1; skip = 0 }
                inside && /skipped = "YES"/ { skip = 1 }
                inside && /BlueprintName = "/ { name = $0; sub(/.*BlueprintName = "/, "", name); sub(/".*/, "", name); if (!skip) print name }
                /<\/TestableReference>/ { inside = 0 }' "$scheme_file")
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
