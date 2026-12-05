// Hides the apps on this Mac's screen before a desktop command and shows them
// again after it, through AppKit, which needs no automation or accessibility
// permission. Run with osascript -l JavaScript in the desktop session.
//
//   hide         Hide every visible app and print their process IDs. Finder
//                stays: macOS brings it to the front, and the front app can't
//                be hidden.
//   show <pid>…  Show those apps again.
ObjC.import('AppKit');

function visibleApps() {
  return $.NSWorkspace.sharedWorkspace.runningApplications.js
    .filter(app => Number(app.activationPolicy) === 0 && !app.hidden);
}

function run(argv) {
  if (argv[0] === 'show') {
    for (const pid of argv.slice(1)) {
      const app = $.NSRunningApplication.runningApplicationWithProcessIdentifier(Number(pid));
      if (!app.isNil()) app.unhide;
    }
    return '';
  }
  const pids = visibleApps().map(app => app.processIdentifier);
  // An app can't hide the front app, so this script takes the front first.
  const me = $.NSApplication.sharedApplication;
  me.setActivationPolicy($.NSApplicationActivationPolicyRegular);
  me.activateIgnoringOtherApps(true);
  $.NSRunLoop.currentRunLoop.runUntilDate($.NSDate.dateWithTimeIntervalSinceNow(0.5));
  $.NSWorkspace.sharedWorkspace.hideOtherApplications;
  $.NSRunLoop.currentRunLoop.runUntilDate($.NSDate.dateWithTimeIntervalSinceNow(0.5));
  return pids.join(' ');
}
