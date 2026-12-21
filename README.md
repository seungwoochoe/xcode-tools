# xcode-tools

[![CI](https://github.com/seungwoochoe/xcode-tools/actions/workflows/ci.yml/badge.svg)](https://github.com/seungwoochoe/xcode-tools/actions/workflows/ci.yml)

Wrappers around `xcodebuild` that deduplicate build errors and report test failure reasons.
A run is retried only while a concurrent build holds the build database.

## Setup

Install Xcode with the required platform SDKs and simulators, select it with
`xcode-select`, and install `jq` (`brew install jq`) for test-result parsing.
Clone this repository and add its directory to your shell's `PATH`.

## Usage

Run from the project directory with an existing Xcode scheme:

```sh
xcode-build MyApp                 # Debug
xcode-build MyApp Release
xcode-test MyMacApp
xcode-test MyApp -destination "platform=iOS Simulator,name=iPhone 18 Pro"
xcode-test MyApp --result-path ./results.xcresult
xcode-test MyApp -- -only-testing:MyAppTests/SomeTest
xcode-test MyMacApp --host air -- -only-testing:MyMacAppUITests
xcode-remote air --pull Screenshots -- ./capture.sh
```

Each command's `--help` lists its options. `xcode-test` replaces the result
bundle at its path (default `$TMPDIR/<scheme>Test.xcresult`) on each run.

Successful test runs print aggregate test counts, deduplicated build/runtime
warnings, and the result-bundle path. Counts follow `xcresulttool`'s test summary;
parameterized executions can outnumber the reported tests. Warning output is
limited to five messages, with long messages shortened; inspect the bundle for
complete diagnostics. If result metadata cannot be read, the output says so and
falls back to console warnings. A passing test suite can still report a coverage
collection failure.

## iOS simulators

Pass `-destination` with a simulator name or UDID. Concurrent `xcode-test`
runs under the same macOS account can share that simulator for unit tests.
If either run includes UI tests, the second run takes a spare. The check
uses the scheme, test plan, `-only-testing`, and `-skip-testing`. If the
project has UI tests and the selection is unclear, the run gets exclusive use.

Before starting, `xcode-test` checks for live UI runners and active Xcode
test sessions on the requested device. It treats a direct Xcode session
as exclusive because its full test selection is unknown. For an incoming
UI run it also checks for active `xcodebuild` test sessions.

This check uses `simctl` and `lsof`. A test started outside `xcode-test`
can still overlap if Xcode is building and has yet to open a session for
the device, or if the test starts after the check.

**Numbered spares are disposable.** `xcode-test` erases and boots a shut-down
device named `Spare <model> <number>` with the same hardware type and runtime,
prints its name and UDID, and shuts it down on exit. If none is free, the
second run stops.

Tests that use UIKit hang while the simulator's SpringBoard is down, so
`xcode-test` stops a run once SpringBoard on the chosen simulator has been
crashing or suspended for a minute. Xcode's parallel test clones are outside
the scope of this check.

## Running on another Mac

macOS UI tests take over the screen, so `xcode-test` stops a run that would
put them on this Mac's; `XCODE_TEST_ON_THIS_SCREEN=1` allows it.
`xcode-test --host HOST` runs the same
command on another Mac over SSH and copies the result bundle back;
`xcode-remote HOST -- COMMAND` does the same for any command, such as a
screenshot capture script.

Each run mirrors the current directory (and each `--with` directory) to
`~/.xcode-remote/<path below your home>` on the host, without `.git` and
git-ignored files, so local edits need no commit and the host's own checkouts
stay untouched. The command runs in the host's logged-in desktop session, where
the screen and the login keychain are available; a plain SSH session cannot
sign code (`errSecInternalComponent`). Closing the connection stops the command.
What it copies back, the result bundle or each `--pull` directory, is deleted
from the host.

One command runs in a host's desktop session at a time; another prints that it
is waiting and starts when the first ends. The command starts with every app
but Finder hidden, so no other window shows over or behind the ones it tests
or captures, and those apps are shown again when it ends. AppKit hides them,
so no permission prompt appears.

The host needs Remote Login with your SSH key, the same Xcode with the
project's platform components, automatic login without a screen lock, and
sleep disabled. Authorize UI automation once with
`sudo automationmodetool enable-automationmode-without-authentication`.

On the host, a sandboxed app (or its UI-test runner) launched with a different
signer than the one that created its `~/Library/Containers/<bundle id>` hangs on a
container-ownership dialog until someone answers it on that screen, and XCTest
reports that the app "does not have a process ID". Find these with
`/usr/bin/log show --predicate 'process == "secinitd" AND eventMessage CONTAINS "ACL"'`.
Mac Catalyst UI-test taps did not arrive on an M1 MacBook Air host (the virtual
touchscreen is refused), so switch scenes with launch arguments or notifications instead.

[MIT license](LICENSE).
