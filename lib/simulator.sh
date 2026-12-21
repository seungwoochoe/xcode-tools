#!/bin/bash

# UIKit starts by asking the simulator's SpringBoard for its settings and waits
# without a timeout, so tests hang for good while SpringBoard crashes on launch.

SPRINGBOARD_POLL_SECONDS="${SPRINGBOARD_POLL_SECONDS:-5}"
SPRINGBOARD_DOWN_SECONDS="${SPRINGBOARD_DOWN_SECONDS:-60}"

# Print "<udid> <name>" of the simulator a destination names; nothing for a Mac
# or a device, or when the name fits several simulators.
# Usage: destination_simulator "$DESTINATION"
destination_simulator() {
    local destination="${1//, /,}"
    [[ "$destination" != *platform=* || "$destination" == *"platform=iOS Simulator"* ]] || return 0
    [[ "$destination" =~ (^|,)(id|name)=([^,]+) ]] || return 0
    xcrun simctl list devices available -j 2>/dev/null |
        jq -r --arg key "${BASH_REMATCH[2]}" --arg value "${BASH_REMATCH[3]}" --arg dest "$destination" '
            ($dest | split(",") | map(select(startswith("OS=")) | .[3:]) | first) as $os |
            [.devices | to_entries[] |
             (.key | capture("SimRuntime.iOS-(?<os>[0-9]+(-[0-9]+)*)").os) as $runtime |
             select($os == null or $os == "latest" or $runtime == ($os | gsub("\\."; "-"))) |
             .value[] | select(if $key == "id" then (.udid | ascii_upcase) == ($value | ascii_upcase)
                               else .name == $value end) |
             .version = ($runtime | split("-") | map(tonumber))] |
            group_by(.version) | last |
            if length == 1 then "\(.[0].udid) \(.[0].name)" else empty end'
}

# Lock the open file description inherited from this shell. macOS has no
# flock command. FD 9 stays open here, not in the watcher or build services.
# Never unlink a lock file: another caller may already have opened it.
lock_simulator() {
    exec 9>>"$HOME/Library/Caches/xcode-test/$1.lock" || return 1
    # shellcheck disable=SC2016
    perl -MFcntl=:flock -e '
        flock(STDIN, ($ARGV[0] eq "shared" ? LOCK_SH : LOCK_EX) | LOCK_NB)
            or exit($!{EWOULDBLOCK} ? 75 : 1)
    ' "$2" <&9
}

# Xcode can keep testmanagerd.log open after the run. Match the device and
# a live scheduler in the same result bundle. Xcode's selection is unknown.
# Include xcodebuild for UI runs only, so two unit runs can share.
simulator_testing() {
    local udid="$1" mode="$2" clients=Xcode
    [[ "$mode" == shared ]] || clients='/^(Xcode|xcodebuild$)/'
    if lsof -nP -c "$clients" -Fn 2>/dev/null | awk -v id="$udid" '
        match($0, /^n.*\.xcresult\/Staging\/[^\/]+\/Diagnostics\//) {
            session = substr($0, 1, RLENGTH)
            if ($0 ~ /\/scheduling\.log$/) active[session] = 1
            if (index($0, "_" id "/testmanagerd.log")) device[session] = 1
        }
        END { for (s in device) if (s in active) exit 0; exit 1 }'; then
        return 0
    fi

    # UI runners from any launcher appear in the device's launchd jobs.
    xcrun simctl spawn "$udid" launchctl list 2>/dev/null | awk '
        $1 ~ /^[0-9]+$/ && $3 ~ /\.xctrunner(\[|$)/ { busy = 1 }
        END { exit !busy }'
}

# Match the runtime and hardware, including when the spare lacks the chip
# suffix in the regular simulator name. Only numbered spares are disposable.
simulator_spares() {
    xcrun simctl list devices available -j | jq -r --arg id "$1" '
        .devices[] as $devices |
        ($devices[] | select(.udid == $id and .deviceTypeIdentifier != null)) as $requested |
        $devices[] | select(.state == "Shutdown" and .udid != $id and
            .deviceTypeIdentifier == $requested.deviceTypeIdentifier and
            (.name | test("^Spare .+ [1-9][0-9]*$"))) |
        "\(.udid) \(.name)"'
}

# Reserve the requested device, or exclusively own a spare until cleanup.
# Run in the main shell so the lock and the chosen destination survive.
reserve_simulator() {
    local mode="$1" requested="${SIMULATOR%% *}" candidates udid name
    mkdir -p "$HOME/Library/Caches/xcode-test" || return 1
    if lock_simulator "$requested" "$mode"; then
        simulator_testing "$requested" "$mode" || return 0
        exec 9>&-
    elif [[ $? != 75 ]]; then
        return 1
    fi

    candidates=$(simulator_spares "$requested") || return 1
    while read -r udid name; do
        [[ -n "$udid" ]] || continue
        lock_simulator "$udid" exclusive || { [[ $? == 75 ]] && continue; return 1; }
        simulator_testing "$udid" exclusive && continue
        xcrun simctl erase "$udid" 9>&- || continue
        xcrun simctl boot "$udid" 9>&- || continue
        SPARE_UDID="$udid"
        echo "Simulator ${SIMULATOR#* } is in use. Running on $name ($udid)." >&2
        SIMULATOR="$udid $name"
        # shellcheck disable=SC2034  # xcode-test passes the updated destination to xcodebuild.
        DEST_ARGS=(-destination "platform=iOS Simulator,id=$udid")
        return 0
    done <<< "$candidates"
    echo "✗ Not run: ${SIMULATOR#* } is in use and no matching spare simulator is free." >&2
    return 1
}

stop_watcher() {
    if [[ -n "${WATCHER:-}" ]]; then
        kill "$WATCHER" 2>/dev/null
        wait "$WATCHER" 2>/dev/null
        WATCHER=""
    fi
}

# shellcheck disable=SC2329  # Invoked by xcode-test's EXIT trap.
release_simulator() {
    trap '' INT TERM HUP
    stop_watcher
    if [[ -n "${XCODEBUILD_PID:-}" ]]; then
        kill "$XCODEBUILD_PID" 2>/dev/null
        wait "$XCODEBUILD_PID" 2>/dev/null
    fi
    if [[ -n "${SPARE_UDID:-}" ]]; then
        xcrun simctl shutdown "$SPARE_UDID" 9>&- || echo "Could not shut down spare $SPARE_UDID" >&2
    fi
    rm -rf "$WATCH_DIR"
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
