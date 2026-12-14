#!/bin/bash

# UIKit starts by asking the simulator's SpringBoard for its settings and waits
# without a timeout, so tests hang for good while SpringBoard crashes on launch.

SPRINGBOARD_POLL_SECONDS="${SPRINGBOARD_POLL_SECONDS:-5}"
SPRINGBOARD_DOWN_SECONDS="${SPRINGBOARD_DOWN_SECONDS:-60}"

# Print "<udid> <name>" of the simulator a destination names; nothing for a Mac
# or a device, or when the name fits several simulators.
# Usage: destination_simulator "$DESTINATION"
destination_simulator() {
    [[ "$1" =~ (^|,)(id|name)=([^,]+) ]] || return 0
    [[ "$1" != *platform=* || "$1" == *"platform=iOS Simulator"* ]] || return 0
    xcrun simctl list devices available -j 2>/dev/null |
        jq -r --arg key "${BASH_REMATCH[2]}" --arg value "${BASH_REMATCH[3]}" '
            [.devices | to_entries[] | select(.key | contains("SimRuntime.iOS-")) | .value[] |
             select((if $key == "id" then .udid else .name end) == $value)] |
            if length == 1 then "\(.[0].udid) \(.[0].name)" else empty end'
}

# Succeed while SpringBoard is suspended, or keeps crashing: its last run failed
# and it is not running or started under 15 seconds ago. A simulator that is
# off, or that has not started SpringBoard yet, is not down.
# Usage: springboard_is_down <udid>
springboard_is_down() {
    local pid status elapsed="" state=""
    read -r pid status < <(xcrun simctl spawn "$1" launchctl list 2>/dev/null |
        awk '$3 == "com.apple.SpringBoard" { print $1, $2 }')
    [[ -n "$pid" ]] || return 1
    [[ "$pid" == - ]] || read -r elapsed state < <(ps -o etime=,stat= -p "$pid")
    [[ "$state" != T* ]] || return 0
    [[ "$status" != 0 ]] && [[ -z "$elapsed" || "$elapsed" =~ ^00:(0[0-9]|1[0-4])$ ]]
}

# Stop the xcodebuild whose process ID is in <pid file> once SpringBoard has
# been down for SPRINGBOARD_DOWN_SECONDS, and create <marker>. Ends with the
# calling script.
# Usage: watch_springboard <udid> <pid file> <marker> &
watch_springboard() {
    local udid="$1" pid_file="$2" marker="$3" down_since="" pid
    while kill -0 $$ 2>/dev/null; do
        if ! springboard_is_down "$udid"; then
            down_since=""
        elif (( SECONDS - ${down_since:=$SECONDS} >= SPRINGBOARD_DOWN_SECONDS )) && pid=$(cat "$pid_file" 2>/dev/null); then
            touch "$marker"
            kill "$pid" 2>/dev/null
            sleep 10
            kill -9 "$pid" 2>/dev/null
            return
        fi
        sleep "$SPRINGBOARD_POLL_SECONDS"
    done
}
