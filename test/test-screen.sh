#!/bin/bash

# Sourced by run-tests.sh. A macOS UI test takes over the screen it runs on.
echo ""
echo "Testing screen-taking UI tests..."
SCREEN_TMP=$(cd "$(mktemp -d)" && pwd -P)
export SCREEN_TMP
mkdir -p "$SCREEN_TMP/bin" "$SCREEN_TMP/App/App.xcodeproj/xcshareddata/xcschemes"
cat > "$SCREEN_TMP/bin/xcodebuild" <<'MOCK'
#!/bin/bash
echo "xcodebuild $*" >> "$SCREEN_TMP/calls"
echo "** TEST SUCCEEDED **"
MOCK
cat > "$SCREEN_TMP/bin/xcrun" <<'MOCK'
#!/bin/bash
[[ "$*" == 'simctl list devices available -j' ]] || exit 1
echo '{"devices":{"com.apple.CoreSimulator.SimRuntime.iOS-27-2":[{"name":"iPhone","udid":"A"}]}}'
MOCK
chmod +x "$SCREEN_TMP"/bin/*

screen_target() {
    printf '\t\t%s /* %s */ = {\n\t\t\tisa = PBXNativeTarget;\n\t\t\tname = %s;\n\t\t\tproductType = "com.apple.product-type.bundle.%s";\n\t\t};\n' \
        "$1" "$2" "$2" "$3"
}
{ screen_target A1 AppTests unit-test; screen_target A2 '"App UITests"' ui-testing; } \
    > "$SCREEN_TMP/App/App.xcodeproj/project.pbxproj"

screen_testable() {
    printf '<TestableReference\nskipped = "%s">\n<BuildableReference\nBlueprintName = "%s"\n</BuildableReference>\n</TestableReference>\n' "$1" "$2"
}
SCHEMES="$SCREEN_TMP/App/App.xcodeproj/xcshareddata/xcschemes"
{ screen_testable NO AppTests; screen_testable NO "App UITests"; } > "$SCHEMES/App.xcscheme"
{ screen_testable NO AppTests; screen_testable YES "App UITests"; } > "$SCHEMES/Unit.xcscheme"
{
    printf '<TestPlanReference\nreference = "container:Plan.xctestplan"\ndefault = "YES">\n</TestPlanReference>\n'
    screen_testable NO "App UITests"
} > "$SCHEMES/Planned.xcscheme"
echo '{"testTargets":[{"target":{"name":"AppTests"}},{"enabled":false,"target":{"name":"App UITests"}}]}' \
    > "$SCREEN_TMP/App/Plan.xctestplan"
echo '{"testTargets":[{"target":{"name":"App UITests"}}]}' > "$SCREEN_TMP/App/Screens.xctestplan"

# name | environment | arguments after the scheme | does xcodebuild run?
while IFS='|' read -r name environment scheme arguments runs; do
    rm -f "$SCREEN_TMP/calls"
    # shellcheck disable=SC2086  # The table's arguments are split on purpose.
    SCREEN_RESULT=$(cd "$SCREEN_TMP/App" && eval "env $environment HOME=\"$SCREEN_TMP\" PATH=\"$SCREEN_TMP/bin:$PATH\" \
        \"$ROOT_DIR/xcode-test\" $scheme --result-path \"$SCREEN_TMP/r.xcresult\" $arguments" 2>&1)
    [[ -f "$SCREEN_TMP/calls" ]] && ran=yes || ran=no
    run_test "$name" "$ran" "$runs"
    [[ "$runs" == yes ]] || run_test_contains "$name: names the target and the way out" "$SCREEN_RESULT" \
        "App UITests would take over this Mac's screen."$'\n'"Run them on another Mac with --host HOST"
done <<'TABLE'
a Mac run of a scheme with UI tests stops||App||no
an explicit macOS destination stops||App|-destination 'platform=macOS,variant=Mac Catalyst'|no
a plan chosen on the command line that runs UI tests stops||Unit|-- -testPlan Screens|no
a simulator run goes ahead||App|-destination 'platform=iOS Simulator,name=iPhone'|yes
a run of other targets only goes ahead||App|-- -only-testing:AppTests/SomeTest|yes
a run that skips the UI tests goes ahead||App|-- '-skip-testing:App UITests'|yes
a scheme that skips its UI tests goes ahead||Unit||yes
a default plan that disables the UI tests goes ahead||Planned||yes
a run in another Mac's desktop session goes ahead|XCODE_REMOTE_DESKTOP_SESSION=1|App||yes
a run the user allowed on this screen goes ahead|XCODE_TEST_ON_THIS_SCREEN=1|App||yes
TABLE
rm -rf "$SCREEN_TMP"
