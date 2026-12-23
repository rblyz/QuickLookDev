//
//  qldev (QuickLookDev) — v5: a full Quick Look replacement, multi-host dispatcher
//
//  SINGLE app: event-tap + multi-host panel in one process.
//
//  Full REPLACEMENT of native Quick Look: space on ANY file shows a preview
//  in a NON-activating panel (orderFrontRegardless, no NSApp.activate). Native
//  QL never opens at all → switching is seamless by construction. The host is
//  chosen by type (see hostKind): code → WKWebView+highlight.js (highlighting,
//  line numbers, copy), .md → marked + highlight.js → WKWebView,
//  docx/xlsx/pptx → custom render in WKWebView, video/audio → AVPlayerView,
//  PDF → PDFView, images → NSImageView (+rotation), folders/non-previewable → InfoCardHost,
//  everything else → QLPreviewView.
//
//  The process never comes to the foreground and the panel is NEVER key (lesson
//  from sbarex QLMarkdown) → Finder keeps focus, space/arrows are ours, selection
//  by mouse, Cmd+C via a bridge. Shows one Finder-selection fetch after the space; warm-up at
//  startup. Space in a text field (rename/search) is not stolen.
//
//  The event taps run on their own thread and never wait for main: the whole session's keyDown
//  passes through them. The selection is fetched on the poller queue — NO AppleScript in a callback.
//

import Cocoa

// MARK: - Main

// launchd points stdout at out.log, a file: block-buffered, a print would show only at exit — line-buffer it.
setvbuf(stdout, nil, _IOLBF, 0)

// Single-instance guard: hold an exclusive flock for the whole process. A second instance
// (manual launch while the launchd daemon is alive, etc.) won't get the lock and exits —
// two event-taps don't fight over space.
private let lockFD = open(kLockPath, O_CREAT | O_RDWR, 0o644)
if lockFD < 0 || flock(lockFD, LOCK_EX | LOCK_NB) != 0 {
    print("qldev already running — exiting.")
    exit(0)
}

private func makeTap(_ mask: CGEventMask, _ callback: CGEventTapCallBack) -> CFMachPort? {
    CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                      eventsOfInterest: mask, callback: callback, userInfo: nil)
}
// Two taps: keyDown always; scroll + gesture (pinch-zoom, see kGestureEventType) only while the
// panel is on screen — with it closed, the rest of the session's input never passes through us.
private func makeTaps() -> (CFMachPort, CFMachPort)? {
    guard let k = makeTap(1 << CGEventType.keyDown.rawValue, keyCallback),
          let z = makeTap((1 << CGEventType.scrollWheel.rawValue) | (CGEventMask(1) << kGestureEventType), zoomCallback)
    else { return nil }
    return (k, z)
}
// No Accessibility grant yet (a fresh install, an unsigned rebuild, turned off): wait for it — exiting made launchd respawn us every 10 s.
private var taps = makeTaps()
private let built = ((try? FileManager.default.attributesOfItem(atPath: Bundle.main.executablePath ?? ""))?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
private let newBuild = UserDefaults.standard.double(forKey: "lastBuild") != built
UserDefaults.standard.set(built, forKey: "lastBuild")
if taps == nil {
    print("Waiting for Accessibility: turn on QuickLookDev in System Settings → Privacy & Security → Accessibility")
    // Only a build's first start asks: the dialog puts us back in the list, and whoever later turned us off or deleted us meant it.
    if newBuild { AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary) }   // the kAX… constant is a mutable global to Swift 6
    while taps == nil { sleep(2); taps = makeTaps() }
    // Granted, but AXIsProcessTrusted here keeps its pre-grant false (tccd sees no new query) and leaveIfUntrusted would quit: start afresh.
    for tap in [taps!.0, taps!.1] { CFMachPortInvalidate(tap) }
    close(lockFD)   // flock is per open file: the new image's lock would collide with this one
    execv(Bundle.main.executablePath ?? CommandLine.arguments[0], CommandLine.unsafeArgv)
    exit(1)         // exec failed: launchd starts us again
}
private let (kTap, zTap) = taps!
CGEvent.tapEnable(tap: zTap, enable: false)
keyTap = kTap
zoomTap = zTap

// NSApplication.shared initializes NSApp (otherwise the global NSApp == nil → crash).
// Accessory: no Dock icon. We NEVER activate the process — the panel is
// shown via orderFrontRegardless, Finder keeps focus.
NSApplication.shared.setActivationPolicy(.accessory)

// CRITICAL: create the panel/QLPreviewView on the main thread BEFORE the poller — otherwise
// the first access to FloatingPreview.shared arrives from the poller queue and
// AppKit crashes (NSPanel/NSView are main-only). Also warms up the QL stack and WKWebView.
_ = kPageCSS   // resolve system colors on main BEFORE off-main renders (NSAppearance is main-only)
_ = FloatingPreview.shared
FloatingPreview.shared.warmUp()

private let frontmost = NSWorkspace.shared.frontmostApplication?.bundleIdentifier == kFinderBundleID
tapState.withLock { $0.finderFrontmost = frontmost }
observeFrontmostApp()

// The taps' own thread: a stalled main (Word parse, layout) must not hold up the session's input.
private let tapThread = Thread {
    for tap in [keyTap, zoomTap].compactMap({ $0 }) {
        CFRunLoopAddSource(CFRunLoopGetCurrent(), CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0), .commonModes)
    }
    CFRunLoopRun()
}
tapThread.name = "qldev.event-tap"
tapThread.qualityOfService = .userInteractive
tapThread.start()

// Accessibility changed (an app added to or removed from the list): if it was ours, leave before input stalls.
// TCC answers a moment after the notification, so ask again shortly after; the watchdog below is the safety net.
DistributedNotificationCenter.default().addObserver(forName: NSNotification.Name("com.apple.accessibility.api"),
                                                    object: nil, queue: .main) { _ in
    for delay in [0.2, 1.0, 3.0] { DispatchQueue.main.asyncAfter(deadline: .now() + delay) { leaveIfUntrusted() } }
}

// The callback's own re-enable is not enough — the tap was found disabled on a live process; log once per outage.
private var tapWasDown = false
private let tapWatchdog = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { _ in
    MainActor.assumeIsolated {   // a timer scheduled here fires on the main run loop
        leaveIfUntrusted()
        guard let kTap = keyTap, let zTap = zoomTap else { return }
        let up = CGEvent.tapIsEnabled(tap: kTap)
        if !up {
            CGEvent.tapEnable(tap: kTap, enable: true)
            if !tapWasDown { log("Event tap found disabled — re-enabled by watchdog") }
        }
        tapWasDown = !up
        // The zoom tap follows the panel (show/hide toggle it on this thread): back on if it timed out, never while hidden.
        let live = FloatingPreview.shared.isVisible
        if CGEvent.tapIsEnabled(tap: zTap) != live { CGEvent.tapEnable(tap: zTap, enable: live) }
    }
}

// Debug log: every 30 s, what each tap was called for (4294967295 = disabled by us on a hide, not input).
private let tapMeter = kDebugLog ? Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { _ in
    let c = tapCalls.withLock { c -> [String: Int] in defer { c = [:] }; return c }
    log("tap calls/30s: " + (c.isEmpty ? "none" : c.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " "))
        + " · zoom tap \(zoomTap.map { CGEvent.tapIsEnabled(tap: $0) } == true ? "on" : "off")")
} : nil

log("qldev v5 (nonactivating) started. PID \(getpid())")
print("qldev v5 (nonactivating) running. PID \(getpid())")

NSApplication.shared.run()
