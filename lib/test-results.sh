#!/bin/bash

# Print each failed test with its failure messages; empty when none are recorded.
# Usage: extract_test_failures "$RESULT_PATH"
extract_test_failures() {
    xcrun xcresulttool get test-results tests --path "$1" 2>/dev/null | jq -r '
      .. |
      objects |
      select(.result == "Failed" and .nodeIdentifier != null and (.children | length > 0)) |
      .nodeIdentifier as $test |
      "\($test):\n" + ([.children[]? | select(.nodeType == "Failure Message") | .name] | join("\n")) + "\n"
    ' || true
}

# Print the number of tests in a result bundle; empty when it is unreadable.
# Usage: total_test_count "$RESULT_PATH"
total_test_count() {
    xcrun xcresulttool get test-results summary --path "$1" 2>/dev/null | jq -r '.totalTestCount // empty' 2>/dev/null || true
}

# Print a bounded success report; keep complete diagnostics in the result bundle.
# Usage: print_test_success "$RESULT_PATH" "$TEST_OUTPUT"
print_test_success() {
    local result_path="$1" output="$2"
    local summary counts build_warnings warnings

    summary=$(xcrun xcresulttool get test-results summary --path "$result_path" 2>/dev/null |
        jq -ce 'select(type == "object")') || summary='{}'
    counts=$(printf '%s\n' "$summary" | jq -er '
        select((.totalTestCount | type) == "number" and
               (.passedTests | type) == "number" and
               (.failedTests | type) == "number" and
               (.skippedTests | type) == "number") |
        "\(.totalTestCount) total, \(.passedTests) passed, \(.failedTests) failed, \(.skippedTests) skipped, \(.expectedFailures // 0) expected failures"
    ') || counts="counts unavailable"
    printf '✓ Tests passed (%s)\n' "$counts"

    build_warnings=$(xcrun xcresulttool get build-results --path "$result_path" 2>/dev/null |
        jq -ce 'select((.warnings | type) == "array") | .warnings + (.analyzerWarnings // [])') || build_warnings=''
    if [[ -z "$build_warnings" ]]; then
        echo "⚠ Build warning details unavailable; checking console output."
        build_warnings=$(printf '%s\n' "$output" | jq -Rsc '
            [split("\n")[] | select(test("(^|[[:space:]])warning:")) |
             sub("^[[:space:]]+"; "") | sub(" \\(in target .*\\)$"; "")]
        ')
    fi

    warnings=$(printf '%s\n' "$build_warnings" | jq -c --argjson summary "$summary" '
        . + ($summary.runtimeWarnings // []) |
        map(if type == "string" then . else (.message // .text // tostring) end |
            gsub("[[:space:]]+"; " ") | sub("^ +"; "") | sub(" +$"; "")) |
        map(select(length > 0)) | unique
    ')
    printf '%s\n' "$warnings" | jq -r '
        if length == 0 then empty else
            "⚠ Warnings (\(length)):",
            (.[:5][] | "- " + (if length > 400 then .[:220] + " … " + .[-160:] + " [truncated]" else . end)),
            (if length > 5 then "… \(length - 5) more; see result bundle." else empty end)
        end
    '
    printf 'Result bundle: %s\n' "$result_path"
}
