import Cocoa
import os

// MARK: - Compiled Finder-selection script (compiled once)

// pollerQueue only (NSAppleScript isn't thread-safe; the queue is serial).
// The timeout: a hung Finder would hold the poller for AppleScript's default 2 minutes.
// `as alias list`: one Apple Event for the whole selection — an `as alias` per item took 4 s for 300 files.
nonisolated(unsafe) let finderSelectionScript: NSAppleScript? = NSAppleScript(source: """
with timeout of 3 seconds
    tell application "Finder" to set sel to selection as alias list
end timeout
if (count of sel) = 0 then return ""
set paths to {}
repeat with f in sel
    set end of paths to POSIX path of f
end repeat
set AppleScript's text item delimiters to linefeed
return paths as text
""")

/// SYNCHRONOUS. Call ONLY from the poller queue, NEVER from the tap callback. Accessibility first,
/// AppleScript when AX has no answer. nil = could NOT read (Finder busy/timeout) → keep what the panel
/// shows, don't collapse the panel. [] = reliably EMPTY selection → close, like native QL.
func fetchFinderSelectionPaths(timerPoll: Bool = false, focused: AXUIElement? = nil) -> [String]? {
    let ax = finderSelectionViaAX(timerPoll: timerPoll, focused: focused)
    if let paths = ax?.paths { return paths }
    guard let script = finderSelectionScript, finderAutomationAllowed() else { return nil }
    var error: NSDictionary?
    let result = script.executeAndReturnError(&error)
    if let error = error {
        // "Finder is busy" — transient, the poller retries after kPollInterval; don't spam the log.
        // The number only: Finder's messages quote file names, and logs get pasted into issues.
        let msg = (error[NSAppleScript.errorMessage] as? String) ?? ""
        let number = (error[NSAppleScript.errorNumber] as? Int) ?? 0
        if !msg.contains("is busy") {
            log("Finder AppleScript error \(number)")
        }
        if number == errAEEventNotPermitted { finderAutomationGranted = false }   // turned off in System Settings
        return nil   // transient failure ≠ empty selection
    }
    let text = result.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    if text.isEmpty { return [] }
    // A folder's POSIX path ends in "/", AX's (URL.path) doesn't: one spelling, or the same selection read both ways
    // compares unequal (lastShown, the folder-size cache) and nested items aren't seen as nested (previewTarget).
    let paths = text.components(separatedBy: "\n").filter { !$0.isEmpty }
        .map { $0 != "/" && $0.hasSuffix("/") ? String($0.dropLast()) : $0 }
    if let items = ax?.items { lastAXRead = (items, paths, false) }   // AX saw it in part: kept for the timer's polls of the same items
    return paths
}

// pollerQueue only. Granted is remembered: the check costs ~30 ms on every fallback read.
nonisolated(unsafe) private var finderAutomationGranted = false
nonisolated(unsafe) private var finderAutomationAsking = false

/// Asked outside the script: its 3 s timeout cuts the consent dialog short, which macOS counts as a refusal.
private func finderAutomationStatus(ask: Bool) -> OSStatus {
    AEDeterminePermissionToAutomateTarget(NSAppleEventDescriptor(bundleIdentifier: kFinderBundleID).aeDesc,
                                          AEEventClass(typeWildCard), AEEventID(typeWildCard), ask)
}

/// Not asked yet → the dialog goes up off the poller and this read gives up: on the poller every open would wait for the answer.
private func finderAutomationAllowed() -> Bool {
    if finderAutomationGranted { return true }
    let status = finderAutomationStatus(ask: false)
    if status == OSStatus(errAEEventWouldRequireUserConsent) {
        if !finderAutomationAsking {
            finderAutomationAsking = true
            DispatchQueue.global().async { _ = finderAutomationStatus(ask: true); pollerQueue.async { finderAutomationAsking = false } }
        }
        return false
    }
    finderAutomationGranted = status == noErr
    if !finderAutomationGranted { log("Finder Automation not allowed (\(status)): System Settings → Privacy & Security → Automation") }
    return finderAutomationGranted
}

/// One AX attribute; nil if the element has none or didn't answer.
func axAttr(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    var value: CFTypeRef?
    return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
}

// Finder's process, looked up again once it has quit (isTerminated turns with main's run loop, read atomically anywhere).
private let finderApp = OSAllocatedUnfairLock<NSRunningApplication?>(initialState: nil)

func finderPID() -> pid_t? {
    if let app = finderApp.withLock({ $0 }), !app.isTerminated { return app.processIdentifier }
    let app = NSRunningApplication.runningApplications(withBundleIdentifier: kFinderBundleID).first
    finderApp.withLock { $0 = app }
    return app?.processIdentifier
}

/// The selection of Finder's FOCUSED file view, via Accessibility: each selected row / item carries its file
/// as AXURL (a file-reference URL). ~5–8 ms, no Apple Event, no `as alias` (which fails on some Desktop
/// items). nil = no answer: focus off a file view (sidebar, search field), nothing selected, Finder busy.
/// paths nil = AX can't name every selected item → the caller asks AppleScript. The focused element, not a search of
/// the window: the sidebar and every column of column view hold a selection of their own. `focused`: Space's tap
/// has just read it — used when it is Finder's.
func finderSelectionViaAX(timerPoll: Bool, focused: AXUIElement?) -> (items: [AXUIElement], paths: [String]?)? {
    // Taken by the read the arrow caused even if it gives up early, never by a timer poll in between: a flag left
    // set would trust AX with a later mouse selection in icon view.
    let afterArrow = arrowMovedSelection
    if !timerPoll { arrowMovedSelection = false }
    guard let pid = finderPID() else { return nil }
    let app = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(app, kAXTimeout)   // a hung Finder must not hold the poller for AX's ~6 s
    var owner: pid_t = 0
    let tapped = focused.flatMap { AXUIElementGetPid($0, &owner) == .success && owner == pid ? $0 : nil }
    guard let view = tapped ?? axAttr(app, kAXFocusedUIElementAttribute).map({ $0 as! AXUIElement }) else { return nil }
    let items = (axAttr(view, kAXSelectedRowsAttribute) ?? axAttr(view, kAXSelectedChildrenAttribute)) as? [AXUIElement] ?? []
    guard !items.isEmpty else { return nil }
    let kept = lastAXRead
    if items == kept.items, kept.whole ? items.count > kBrowseLimit : timerPoll, kept.paths.allSatisfy({ access($0, F_OK) == 0 }) {
        return (items, kept.paths)
    }
    // Icon and gallery views make elements of on-screen items only (AX saw 27 of 300 after Cmd+A): there AX answers only after an arrow.
    let virtual = isVirtualView(view, items[0])
    if virtual, items.count > 1 || !afterArrow { return (items, nil) }
    let paths = items.compactMap { axFileURL($0)?.path }
    // A file an editor saved by replacing it has an unresolvable AXURL: dropping it alone would show its neighbour.
    guard paths.count == items.count else { return (items, nil) }
    lastAXRead = (items, paths, !virtual)
    return (items, paths)
}

// pollerQueue only. AX's whole read of a big selection serves any read of the same rows; one keyed by its on-screen part, timer polls only.
nonisolated(unsafe) private var lastAXRead: (items: [AXUIElement], paths: [String], whole: Bool) = ([], [], true)

// pollerQueue only, set by the tap: a plain arrow leaves exactly one item selected, so the read it causes needs no AppleScript.
nonisolated(unsafe) var arrowMovedSelection = false

/// An icon or gallery view, holding fewer elements than items (an off-screen Cmd-click is invisible to AX); not list or column view, a small folder.
private func isVirtualView(_ view: AXUIElement, _ item: AXUIElement) -> Bool {
    guard axAttr(view, kAXRoleAttribute) as? String == kAXListRole, let section = axAttr(item, kAXParentAttribute) else { return false }
    return [section as! AXUIElement, view].contains { list in
        var total: CFIndex = 0
        return AXUIElementGetAttributeValueCount(list, kAXChildrenAttribute as CFString, &total) == .success
            && ((axAttr(list, kAXChildrenAttribute) as? [AXUIElement])?.count ?? 0) < total
    }
}

/// An item's file: its own AXURL or the first among its descendants (list row → cell → name field).
/// Both attributes in one call and a plain loop: a lazy `.first` read the found branch twice per level — 300 rows took 1.1 s, now 0.35 s.
private func axFileURL(_ element: AXUIElement, depth: Int = 0) -> URL? {
    var values: CFArray?
    guard AXUIElementCopyMultipleAttributeValues(element, [kAXURLAttribute, kAXChildrenAttribute] as CFArray, [], &values) == .success,
          let both = values as? [Any], both.count == 2 else { return nil }
    if let url = both[0] as? URL { return (url as NSURL).filePathURL }
    guard depth < 3, let kids = both[1] as? [AXUIElement] else { return nil }
    for kid in kids { if let url = axFileURL(kid, depth: depth + 1) { return url } }
    return nil
}

// MARK: - Following the selection (only while the panel is on screen)

let pollerQueue = DispatchQueue(label: "qldev.selection-poller")

// The observer exists only while the panel is on screen, so a relaunched Finder is picked up on the next open.
@MainActor private var finderObserver: AXObserver?

/// Main. On: Finder's selection / focus changes (mouse, arrows, type-to-select) schedule a refresh at once,
/// instead of waiting for the next poll. Off: the observer goes.
@MainActor func observeFinderSelection(_ on: Bool) {
    if let old = finderObserver {
        CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(old), .commonModes)
        finderObserver = nil
    }
    guard on, let pid = finderPID() else { return }
    var created: AXObserver?
    // Its source is on the main run loop → the callback runs on main.
    guard AXObserverCreate(pid, { _, _, _, _ in MainActor.assumeIsolated { scheduleRefresh() } }, &created) == .success,
          let observer = created else { return }
    let app = AXUIElementCreateApplication(pid)
    // Icon view sends 2–3 per change; scheduleRefresh's debounce folds them into one read.
    for note in [kAXSelectedRowsChangedNotification, kAXSelectedChildrenChangedNotification,
                 kAXFocusedUIElementChangedNotification] {
        AXObserverAddNotification(observer, app, note as CFString, nil)
    }
    CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
    finderObserver = observer
}

// pollerQueue only: when a read made for a change (a notification, an arrow) last answered.
nonisolated(unsafe) private var lastChangeRead: DispatchTime?

/// Read the selection and make the panel follow it. Runs on pollerQueue — after an AX notification
/// (debounced), an arrow key, or the safety-net poll; followSelection is a no-op if it's the same file.
func pollSelection(timerPoll: Bool = false) {
    // The poll is the net for a change nobody announced: within its interval after a change's own read it reads that again.
    if timerPoll, let last = lastChangeRead, DispatchTime.now() < last + kPollInterval { return }
    // nil = Finder didn't read (busy/timeout): keep the panel as is, do NOT collapse it.
    guard let paths = fetchFinderSelectionPaths(timerPoll: timerPoll) else { return }
    if !timerPoll { lastChangeRead = .now() }
    let target = previewTarget(paths)
    DispatchQueue.main.async { followSelection(target) }
}

/// What the panel shows for a Finder selection, decided off-main: it stats the items.
enum PreviewTarget: Equatable {
    case single(String)       // one file or folder
    case browse([String])     // 2…kBrowseLimit files: the first, ←/→ through the rest
    case folders([String])    // plain folders only: one card, items and size summed
    case summary([String])    // files with folders, or more than kBrowseLimit files: one card counting them
}

/// nil = nothing selected. Nested items drop (list view's Cmd+A selects expanded folders' contents too); a big one is statted up to its first file.
func previewTarget(_ selection: [String]) -> PreviewTarget? {
    let selected = Set(selection)
    let roots = selection.count > 1 ? selection.filter { !insideSelected($0, selected) } : selection
    guard roots.count > 1 else { return roots.first.map(PreviewTarget.single) }
    if roots.allSatisfy(isPlainFolder) { return .folders(roots) }
    if roots.count <= kBrowseLimit, !roots.contains(where: isPlainFolder) { return .browse(roots) }
    return .summary(roots)
}

/// Some folder above `path`, "/" included, is in `selected`.
private func insideSelected(_ path: String, _ selected: Set<String>) -> Bool {
    var dir = path
    while dir != "/", !dir.isEmpty {
        dir = (dir as NSString).deletingLastPathComponent
        if selected.contains(dir) { return true }
    }
    return false
}

/// Track whether Finder is frontmost (the key tap acts only there) and close the panel on leaving it.
func observeFrontmostApp() {
    NSWorkspace.shared.notificationCenter.addObserver(
        forName: NSWorkspace.didActivateApplicationNotification,
        object: nil, queue: nil
    ) { note in
        let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
        guard let bid = app?.bundleIdentifier else { return }
        tapState.withLock { $0.finderFrontmost = bid == kFinderBundleID }
        // Left Finder for another app — close the panel (or cancel an open in flight), like native QL.
        if bid != kFinderBundleID { closePanel() }
    }
}
