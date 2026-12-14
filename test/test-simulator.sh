#!/bin/bash
# shellcheck disable=SC2030,SC2031  # Each PATH change is for one command.

# Sourced by run-tests.sh. A run on a simulator whose SpringBoard is down would hang.
echo ""
echo "Testing the SpringBoard guard..."
SIMULATOR_TMP=$(cd "$(mktemp -d)" && pwd -P)
export SIMULATOR_TMP
mkdir "$SIMULATOR_TMP/bin"
cat > "$SIMULATOR_TMP/bin/xcrun" <<'MOCK'
#!/bin/bash
case "$*" in
    'simctl list devices available -j')
        echo '{"devices":{"com.apple.CoreSimulator.SimRuntime.iOS-27-2":[{"name":"iPhone","udid":"A"},{"name":"Twin","udid":"B"},{"name":"Twin","udid":"C"}]}}' ;;
    'simctl spawn A launchctl list') printf '%s\tcom.apple.SpringBoard\n' "$SPRINGBOARD_JOB" ;;
    *) exit 1 ;;
esac
MOCK
cat > "$SIMULATOR_TMP/bin/ps" <<'MOCK'
#!/bin/bash
echo "$SPRINGBOARD_PROCESS"
MOCK
# A hung run: only a signal ends it early.
cat > "$SIMULATOR_TMP/bin/xcodebuild" <<'MOCK'
#!/bin/bash
[[ "$*" == *hang* ]] && exec sleep 60
echo '** TEST SUCCEEDED **'
MOCK
chmod +x "$SIMULATOR_TMP"/bin/*

# shellcheck source=lib/simulator.sh
source "$ROOT_DIR/lib/simulator.sh"

# name | launchd's process ID and last exit status | elapsed time and state | down?
while IFS='|' read -r name job process down; do
    (
        export PATH="$SIMULATOR_TMP/bin:$PATH" SPRINGBOARD_PROCESS="$process"
        SPRINGBOARD_JOB=$(printf '%b' "$job") && export SPRINGBOARD_JOB
        springboard_is_down A
    ) && result=yes || result=no
    run_test "$name" "$result" "$down"
done <<'TABLE'
a running SpringBoard is up|70\t0|05:00 Ss|no
a SpringBoard on its first launch is up|70\t0|00:03 Rs|no
a SpringBoard that has not started yet is up|-\t0||no
a SpringBoard 14 seconds after a crash is down|70\t-5|00:14 Rs|yes
a SpringBoard 15 seconds after a crash is up|70\t-5|00:15 Rs|no
a SpringBoard an hour after a crash is up|70\t-5|01:00:03 Ss|no
a SpringBoard waiting to relaunch after a crash is down|-\t-5||yes
a suspended SpringBoard is down|70\t0|05:00 Ts|yes
TABLE

# destination | simulator
while IFS='|' read -r destination simulator; do
    run_test "simulator of '$destination'" \
        "$(PATH="$SIMULATOR_TMP/bin:$PATH" destination_simulator "$destination")" "$simulator"
done <<'TABLE'
platform=iOS Simulator,name=iPhone|A iPhone
platform=iOS Simulator,id=C|C Twin
id=A|A iPhone
platform=iOS Simulator,name=Twin|
platform=iOS,name=iPhone|
platform=macOS|
TABLE

GUARD_RESULT=$(PATH="$SIMULATOR_TMP/bin:$PATH" SPRINGBOARD_JOB=$'-\t-5' SPRINGBOARD_DOWN_SECONDS=0 SPRINGBOARD_POLL_SECONDS=0 \
    "$ROOT_DIR/xcode-test" Demo --result-path "$SIMULATOR_TMP/r.xcresult" \
    -destination 'platform=iOS Simulator,name=iPhone' -- hang 2>&1)
run_test "a hung run on a down SpringBoard fails" "$?" "1"
run_test_contains "a stopped run names the simulator" "$GUARD_RESULT" "SpringBoard is down on iPhone (A)"
rm -rf "$SIMULATOR_TMP"
