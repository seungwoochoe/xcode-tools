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
        cat <<'JSON'
{"devices":{
    "com.apple.CoreSimulator.SimRuntime.iOS-26-0":[
        {"name":"iPhone","udid":"EARLIER","deviceTypeIdentifier":"phone"},
        {"name":"Spare iPhone 1","deviceTypeIdentifier":"phone","state":"Shutdown","udid":"OLD"}],
    "com.apple.CoreSimulator.SimRuntime.iOS-27-2":[
        {"name":"iPhone","udid":"A","deviceTypeIdentifier":"phone"},
        {"name":"Twin","udid":"B"},{"name":"Twin","udid":"C"},
        {"name":"Spare iPad 1","deviceTypeIdentifier":"pad","state":"Shutdown","udid":"PAD"},
        {"name":"Spare iPhone 1","deviceTypeIdentifier":"phone","state":"Booted","udid":"BUSY"},
        {"name":"Spare iPhone 2","deviceTypeIdentifier":"phone","state":"Shutdown","udid":"D"}]}}
JSON
        ;;
    'simctl erase '*|'simctl boot '*|'simctl shutdown '*)
        echo "$2 $3" >> "$SIMULATOR_TMP/events"
        [[ "$2" != "${FAIL_AT:-}" ]] ;;
    'simctl spawn A launchctl list')
        printf '%s\tcom.apple.SpringBoard\n' "$SPRINGBOARD_JOB"
        printf '%s\t0\tUIKitApplication:org.test.Paywall.xctrunner[dead][rb-legacy]\n' "${RUNNER_PID:--}" ;;
    *) exit 1 ;;
esac
MOCK
cat > "$SIMULATOR_TMP/bin/lsof" <<'MOCK'
#!/bin/bash
[[ "$*" == *Xcode* ]] || exit 1
if [[ "${LAUNCHER:-}" == xcodebuild && "$*" != *xcodebuild* ]]; then exit 1; fi
# An old device log can stay open while another result bundle is active.
echo "n/Results/Old.xcresult/Staging/1_Test/Diagnostics/iPhone_A/testmanagerd.log"
echo "n/Results/Live.xcresult/Staging/1_Test/Diagnostics/App Tests/scheduling.log"
echo "n/Results/Live.xcresult/Staging/1_Test/Diagnostics/iPhone_${LIVE_DEVICE:-B}/testmanagerd.log"
MOCK
cat > "$SIMULATOR_TMP/bin/ps" <<'MOCK'
#!/bin/bash
echo "$SPRINGBOARD_PROCESS"
MOCK
# A hung run: only a signal ends it early.
cat > "$SIMULATOR_TMP/bin/xcodebuild" <<'MOCK'
#!/bin/bash
[[ "$*" == *hang* ]] && exec sleep 60
if [[ "$3" == First ]]; then
    # Start another checkout while this wrapper still owns the destination.
    cd "$SIMULATOR_TMP/other" || exit 1
    "$TEST_COMMAND" Second -destination 'platform=iOS Simulator,id=A' -- "$SECOND_FILTER" >"$SIMULATOR_TMP/second" 2>&1
    echo "exit $?" >> "$SIMULATOR_TMP/events"
elif [[ "$3" == Second ]]; then
    echo "$5" >> "$SIMULATOR_TMP/events"
    if [[ "${FAIL_AT:-}" == cancel ]]; then
        kill -TERM "$PPID"
        exit 1
    fi
    [[ "${FAIL_AT:-}" != build ]] || exit 65
fi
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
platform=iOS Simulator, OS=26.0, name=iPhone|EARLIER iPhone
platform=iOS Simulator,id=C|C Twin
id=A|A iPhone
platform=iOS Simulator,name=Twin|
platform=iOS,name=iPhone|
platform=macOS|
TABLE

GUARD_RESULT=$(HOME="$SIMULATOR_TMP" PATH="$SIMULATOR_TMP/bin:$PATH" SPRINGBOARD_JOB=$'-\t-5' SPRINGBOARD_DOWN_SECONDS=0 SPRINGBOARD_POLL_SECONDS=0 \
    "$ROOT_DIR/xcode-test" Demo --result-path "$SIMULATOR_TMP/r.xcresult" \
    -destination 'platform=iOS Simulator,name=iPhone' -- hang 2>&1)
run_test "a hung run on a down SpringBoard fails" "$?" "1"
run_test_contains "a stopped run names the simulator" "$GUARD_RESULT" "SpringBoard is down on iPhone (A)"

for checkout in first other; do
    mkdir -p "$SIMULATOR_TMP/$checkout/App.xcodeproj"
    cat > "$SIMULATOR_TMP/$checkout/App.xcodeproj/project.pbxproj" <<'PBX'
    isa = PBXNativeTarget;
    name = Checkout;
    productType = "com.apple.product-type.bundle.ui-testing";
PBX
done

# First run | overlapping run | simulated failure | device operations and inner status
while IFS='|' read -r first second fail expected; do
    : > "$SIMULATOR_TMP/events"
    (
        cd "$SIMULATOR_TMP/first" || exit 1
        export HOME="$SIMULATOR_TMP" TMPDIR="$SIMULATOR_TMP" PATH="$SIMULATOR_TMP/bin:$PATH"
        export TEST_COMMAND="$ROOT_DIR/xcode-test" SECOND_FILTER="$second" FAIL_AT="$fail"
        "$TEST_COMMAND" First -destination 'platform=iOS Simulator,name=iPhone' -- "$first"
    ) >"$SIMULATOR_TMP/first.log" 2>&1
    run_test "overlap $first then $second (failure: ${fail:-none})" \
        "$(paste -sd ';' "$SIMULATOR_TMP/events")" "$expected"
done <<'TABLE'
-only-testing:Unit|-only-testing:Unit||platform=iOS Simulator,id=A;exit 0
-only-testing:Unit|-only-testing:Checkout/Paywall||erase D;boot D;platform=iOS Simulator,id=D;shutdown D;exit 0
-only-testing:Checkout|-only-testing:Unit||erase D;boot D;platform=iOS Simulator,id=D;shutdown D;exit 0
-only-testing:Checkout|-only-testing:Checkout|build|erase D;boot D;platform=iOS Simulator,id=D;shutdown D;exit 1
-only-testing:Checkout|-only-testing:Unit|cancel|erase D;boot D;platform=iOS Simulator,id=D;shutdown D;exit 143
-only-testing:Checkout|-only-testing:Unit|boot|erase D;boot D;exit 1
TABLE

# Launcher | live device | UI runner PID on A | incoming target | actions
while IFS='|' read -r launcher device pid target expected; do
    : > "$SIMULATOR_TMP/events"
    (
        cd "$SIMULATOR_TMP/other" || exit 1
        export HOME="$SIMULATOR_TMP" TMPDIR="$SIMULATOR_TMP" PATH="$SIMULATOR_TMP/bin:$PATH"
        export LAUNCHER="$launcher" LIVE_DEVICE="$device" RUNNER_PID="$pid"
        "$ROOT_DIR/xcode-test" Second -destination 'platform=iOS Simulator,id=A' -- "-only-testing:$target"
        echo "exit $?" >> "$SIMULATOR_TMP/events"
    ) >"$SIMULATOR_TMP/incoming.log" 2>&1
    run_test "$target with $launcher on $device and runner PID $pid" \
        "$(paste -sd ';' "$SIMULATOR_TMP/events")" "$expected"
done <<'TABLE'
Xcode|A|-|Unit|erase D;boot D;platform=iOS Simulator,id=D;shutdown D;exit 0
Xcode|A|-|Checkout|erase D;boot D;platform=iOS Simulator,id=D;shutdown D;exit 0
Xcode|B|-|Checkout|platform=iOS Simulator,id=A;exit 0
Xcode|B|123|Unit|erase D;boot D;platform=iOS Simulator,id=D;shutdown D;exit 0
xcodebuild|A|-|Unit|platform=iOS Simulator,id=A;exit 0
xcodebuild|A|-|Checkout|erase D;boot D;platform=iOS Simulator,id=D;shutdown D;exit 0
Xcode|D|123|Unit|exit 1
TABLE
rm -rf "$SIMULATOR_TMP"
