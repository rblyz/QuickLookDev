import Cocoa

// MARK: - Show / Refresh / Close panel (all on main)

@MainActor private var lastShown: PreviewTarget?   // previewTarget on the panel
@MainActor private var emptySince: DispatchTime?   // first read of an empty selection; nil while something is selected
// Exists while the panel is on screen — with the panel closed Finder is never polled.
@MainActor private var pollerTimer: DispatchSourceTimer?

/// Cold-path completion (main): show the fetched target unless the open was cancelled meanwhile
/// (second space / Esc / left Finder) — the tap moved the phase off `opening` then.
@MainActor private func showPanel(for target: PreviewTarget?) {
    let show = tapState.withLock { s -> Bool in
        guard s.phase == .opening else { return false }
        s.phase = target != nil && s.finderFrontmost ? .open : .closed
        return s.phase == .open
    }
    // Show ANY selected file; the dispatcher picks the host by type.
    // Navigation goes through the Finder selection (panel follows, swap).
    guard show, let target else { return }
    lastShown = target
    FloatingPreview.shared.show(target)
}

/// Panel follows the Finder selection (arrow keys or mouse).
@MainActor func followSelection(_ target: PreviewTarget?) {
    guard FloatingPreview.shared.isVisible else { return }
    guard let target else {
        guard let since = emptySince else {
            emptySince = .now()
            DispatchQueue.main.asyncAfter(deadline: .now() + kEmptyGrace) { pollerQueue.async { pollSelection() } }
            return
        }
        // Still empty after the grace — the selection was cleared: hide, like native QL.
        if DispatchTime.now() >= since + kEmptyGrace { closePanel() }
        return
    }
    emptySince = nil
    if target == lastShown { return }   // same file / same folders — don't disturb the panel
    lastShown = target
    FloatingPreview.shared.present(target)
}

@MainActor private var pendingRefresh: DispatchWorkItem?

@MainActor func scheduleRefresh() {
    pendingRefresh?.cancel()
    // Debounce, then a fresh selection (don't wait for the poller) → panel never lags a step behind.
    let work = DispatchWorkItem { pollerQueue.async { pollSelection() } }
    pendingRefresh = work
    DispatchQueue.main.asyncAfter(deadline: .now() + kRefreshDebounce, execute: work)
}

/// Any thread. The phase flips at once so the tap's next decision already sees the panel closed.
func closePanel() {
    tapState.withLock { $0.phase = .closed }
    DispatchQueue.main.async {
        FloatingPreview.shared.hide()
    }
}

/// Single cleanup point after the window actually closes (orderOut OR willClose).
@MainActor func onPanelClosed() {
    // Only `open`: a space after closePanel may already have started the next open.
    tapState.withLock { if $0.phase == .open { $0.phase = .closed } }
    setPanelLive(false)
    lastShown = nil
    emptySince = nil
    log("Quick Look closed")
}

/// Main: the zoom tap, the Finder observer and the selection poller run only while the panel is on screen.
@MainActor func setPanelLive(_ live: Bool) {
    if let tap = zoomTap { CGEvent.tapEnable(tap: tap, enable: live) }
    guard live != (pollerTimer != nil) else { return }
    observeFinderSelection(live)
    if live {
        let timer = DispatchSource.makeTimerSource(queue: pollerQueue)
        timer.schedule(deadline: .now() + kPollInterval, repeating: kPollInterval)
        timer.setEventHandler { @Sendable in pollSelection(timerPoll: true) }   // not main's: it runs on pollerQueue (a main-isolated closure traps there)
        timer.resume()
        pollerTimer = timer
    } else {
        pollerTimer?.cancel()
        pollerTimer = nil
    }
}

// MARK: - Event tap callbacks
//
// CRITICAL: the callbacks must be instant — every keyDown of the session waits for keyCallback.
// They run on the tap thread (see main.swift): decisions come from tapState only, no AppKit,
// no AppleScript; every action is dispatched to main, the selection fetch to the poller.
// The event passed in is returned unretained: the system doesn't balance an extra retain (leak per event).

/// Scroll + pinch over the panel → zoom; two-finger rotate → quarter turn. This tap is enabled only while the panel is on screen.
func zoomCallback(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent,
                  refcon: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
    if kDebugLog { tapCalls.withLock { $0["zoom:" + (type == .scrollWheel ? "scroll" : type.rawValue == kGestureEventType ? "gesture" : "\(type.rawValue)"), default: 0] += 1 } }
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        leaveIfUntrusted()   // never bring back a tap macOS no longer lets us serve
        // Re-enable on main, where show/hide toggle it — never brings the tap back after a hide.
        DispatchQueue.main.async {
            guard FloatingPreview.shared.isVisible, let tap = zoomTap else { return }
            CGEvent.tapEnable(tap: tap, enable: true)
            log("Zoom tap disabled (\(type)) — re-enabled")
        }
        return Unmanaged.passUnretained(event)
    }
    leaveIfUntrusted()   // ~8 µs; an event passed back by an untrusted tap is dropped by WindowServer
    let state = tapState.withLock { $0 }
    guard state.phase == .open, state.zoomable else { return Unmanaged.passUnretained(event) }

    // Real pinch (see kGestureEventType): the session-tap sees the gesture regardless of
    // focus. Zoom only when the cursor is over the panel — otherwise the gesture goes to the active app.
    if type.rawValue == kGestureEventType {
        guard let ns = NSEvent(cgEvent: event), ns.type == .magnify || ns.type == .rotate,
              cursorOver(state.panelFrame)
        else { return Unmanaged.passUnretained(event) }
        if ns.type == .magnify {
            let m = ns.magnification
            DispatchQueue.main.async { FloatingPreview.shared.zoomActive(by: m) }
            return nil
        }
        // Two-finger rotate: one quarter turn per gesture, once the fingers have turned far enough.
        let phase = ns.phase, rotation = Double(ns.rotation)
        let turn = tapState.withLock { s -> Bool? in   // nil = no turn yet; else clockwise
            if phase.contains(.began) { s.gestureTurn = 0; s.gestureTurned = false }
            s.gestureTurn += rotation
            var turn: Bool?
            if !s.gestureTurned, abs(s.gestureTurn) >= kRotateGestureDegrees {
                s.gestureTurned = true
                turn = s.gestureTurn < 0   // NSEvent.rotation counts counter-clockwise
            }
            if !phase.isDisjoint(with: [.ended, .cancelled]) { s.gestureTurn = 0; s.gestureTurned = false }
            return turn
        }
        if let clockwise = turn { DispatchQueue.main.async { FloatingPreview.shared.rotateActive(clockwise: clockwise) } }
        return nil
    }

    // Cmd + scroll over an image/video = zoom (CGEventTap catches scroll reliably,
    // unlike the pinch gesture, which never reaches a non-key panel). Elsewhere it stays the app's scroll.
    if type == .scrollWheel && event.flags.contains(.maskCommand) && cursorOver(state.panelFrame) {
        let dy = event.getDoubleValueField(.scrollWheelEventDeltaAxis1)
        DispatchQueue.main.async { FloatingPreview.shared.zoomActive(by: CGFloat(dy) * kScrollZoomFactor) }
        return nil
    }
    return Unmanaged.passUnretained(event)
}

/// CGEvent(source: nil) = current cursor in CG coordinates (top-left origin) → flip to Cocoa.
private func cursorOver(_ frame: CGRect) -> Bool {
    guard let cursor = CGEvent(source: nil)?.location else { return false }
    return frame.contains(CGPoint(x: cursor.x, y: CGDisplayBounds(CGMainDisplayID()).height - cursor.y))
}

func keyCallback(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent,
                 refcon: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
    if kDebugLog { tapCalls.withLock { $0["key:" + (type == .keyDown ? "keyDown" : "\(type.rawValue)"), default: 0] += 1 } }
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        leaveIfUntrusted()   // never bring back a tap macOS no longer lets us serve
        if let tap = keyTap {
            CGEvent.tapEnable(tap: tap, enable: true)
            log("Event tap disabled (\(type)) — re-enabled")
        }
        return Unmanaged.passUnretained(event)
    }

    guard type == .keyDown else { return Unmanaged.passUnretained(event) }
    leaveIfUntrusted()   // ~8 µs; an event passed back by an untrusted tap is dropped by WindowServer

    let keycode = event.getIntegerValueField(.keyboardEventKeycode)
    // Held-key autorepeat is a system flag, not a time-debounce: this way a real
    // double-tap on spacebar (open→close) isn't confused with a held spacebar.
    let autorepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
    let modifiers: CGEventFlags = [.maskCommand, .maskAlternate, .maskShift, .maskControl]
    let noModifiers = event.flags.intersection(modifiers).isEmpty

    let state = tapState.withLock { $0 }
    // `opening` counts as open: its space is already swallowed, the next one cancels it.
    let panelVisible = state.phase != .closed

    guard panelVisible || state.finderFrontmost else {
        return Unmanaged.passUnretained(event)
    }

    // ── Our panel is open ──────────────────────────────────────────────────
    if panelVisible {
        // Cmd (and only Cmd) + A/C → programmatic select-all/copy (panel isn't key), but only with the
        // cursor over a text/PDF panel — otherwise they stay Finder's (select all / copy files).
        let cmdOnly = event.flags.intersection(modifiers) == .maskCommand
        let copyKey = (keycode == kKeyA && state.selectsAll || keycode == kKeyC && state.copies) && cmdOnly
            && cursorOver(state.panelFrame)
        // A rename/search started with the panel up: its keys belong to the field, as with the panel closed.
        if copyKey || (keycode == kSpace || keycode == kEscape) && noModifiers, focusedInput().typing {
            return Unmanaged.passUnretained(event)
        }
        if copyKey {
            DispatchQueue.main.async {
                if keycode == kKeyA { FloatingPreview.shared.selectAllActive() } else { FloatingPreview.shared.copyActive() }
            }
            return nil
        }
        if keycode == kEscape && noModifiers {
            closePanel()
            return nil
        }
        // Spacebar closes the panel (toggle). Swallow held-key autorepeat without toggling.
        if keycode == kSpace && noModifiers {
            if autorepeat { return nil }
            closePanel()
            return nil
        }
        // ←/→ over a few selected files page through them, like native QL: Finder would collapse the selection to one.
        if state.browsing, keycode == kLeftArrow || keycode == kRightArrow, noModifiers, !focusedInput().typing {
            DispatchQueue.main.async { FloatingPreview.shared.browse(by: keycode == kLeftArrow ? -1 : 1) }
            return nil
        }
        // Arrow keys page through Finder, panel follows.
        if kArrowKeys.contains(keycode) && noModifiers {
            pollerQueue.async { arrowMovedSelection = true }   // queued before the refresh's read, on the same serial queue
            DispatchQueue.main.async { scheduleRefresh() }
            return Unmanaged.passUnretained(event)
        }
        return Unmanaged.passUnretained(event)
    }

    // ── Panel closed, Finder active: spacebar opens OUR preview of ANY file ──
    guard keycode == kSpace && noModifiers else {
        return Unmanaged.passUnretained(event)
    }
    // Spacebar in a text field (rename/search/go-to) — type it, don't steal it. The ONLY path
    // where spacebar goes to Finder while it's frontmost.
    let focus = focusedInput()
    if focus.typing {
        return Unmanaged.passUnretained(event)
    }
    // From here spacebar is ALWAYS swallowed (return nil): any space that reaches Finder opens
    // native QL ON TOP of ours. The full replacement rests entirely on this invariant.
    if autorepeat { return nil }   // swallow held-spacebar autorepeat, but do NOT re-open
    // No cache to trust with the panel closed (Finder isn't polled then): fetch once, then show.
    // `opening` makes a second space before the fetch returns cancel this open, not start another.
    tapState.withLock { $0.phase = .opening }
    nonisolated(unsafe) let focused = focus.element   // an immutable CF reference, handed to the poller and not touched here again
    pollerQueue.async {
        let target = fetchFinderSelectionPaths(focused: focused).flatMap(previewTarget)
        DispatchQueue.main.async { showPanel(for: target) }   // nil / empty → just swallowed
    }
    return nil
}
