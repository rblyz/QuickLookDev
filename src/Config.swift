import Cocoa
import Carbon.HIToolbox
import os

// MARK: - Configuration

// Not /tmp: macOS purges files idle there for days, taking the lock and the log from under a live daemon.
let kLockPath = NSHomeDirectory() + "/Library/Caches/qldev.lock"   // single-instance flock
let kLogPath = NSHomeDirectory() + "/Library/Logs/qldev.log"
// The log is written only when installed with `./qldev.sh install --debug` (it sets this in the LaunchAgent).
let kDebugLog = ProcessInfo.processInfo.environment["QLDEV_DEBUG"] == "1"
let kLogMaxBytes = 1_000_000
let kAssetsDir = Bundle.main.resourcePath ?? ""   // QuickLookDev.app/Contents/Resources: highlight.js + marked

let kFinderBundleID = "com.apple.finder"

// Safety-net poll of the selection while the panel is open. Finder's AX notifications drive the panel;
// this catches what they can't (focus in the sidebar or a search field → the AppleScript answer).
let kPollInterval: Double = 1.0
// Accessibility messaging timeout for Finder (key tap, selection read): a hung Finder must not stall us.
let kAXTimeout: Float = 0.25
// Debounce for panel refresh during arrow-key navigation.
let kRefreshDebounce: Double = 0.08
// A scanned PDF's pages are OCR'd once the view has stood still this long, a big image's Live Text once it has stayed
// on screen this long — a fast scroll or arrowing past them asks for nothing.
let kOCRSettle: Double = 1
// An empty selection closes the panel only if it is still empty this much later: Finder empties it while switching folders.
let kEmptyGrace: Double = 0.2
// A two-finger rotate turns the image / video a quarter once the fingers have turned this many degrees.
let kRotateGestureDegrees = 25.0
// Sensitivity of Cmd+scroll zoom.
let kScrollZoomFactor: CGFloat = 0.06
// Text preview cap: load the file's first window, not the whole 100 MB (else quickRAMdeath). The code page reads a
// bigger text in parts instead (TextParts); markdown and CSV stop here.
let kMaxPreviewBytes = 1_048_576   // 1 MB
// The code page's rows go to the page in parts of this many — one highlight pass each; the page holds only the parts
// near the viewport. A line past kMaxRowBytes goes on in rows of its own, so a part stays under ~2 MB.
let kPartRows = 512
let kMaxRowBytes = 4096
// Cmd+A, Cmd+C on a text read in parts copies at most this much of it, cut at a line break.
let kMaxCopyBytes = 64 << 20
// How much to read for the "is .txt essentially a table?" sniff (the first lines are enough).
let kSniffBytes = 65_536
// pptx: render the first N slides.
let kMaxSlides = 50
// pptx: data-URI bytes of a deck's pictures, each counted once however many slides show it; past it a picture is left out.
let kMaxDeckImages = 64 << 20
// Office files above this fall back to native Quick Look instead of our in-memory parser: a 197MB
// xlsx unzips to gigabytes of XML and would exhaust RAM / thrash swap. Normal office files are tiny.
let kMaxOfficeBytes = 80_000_000   // 80 MB (file size — catches media/monster files)
// A font goes into its specimen page whole, as base64 copied several times: Apple Color Emoji (192 MB) cost ~1 GB.
let kMaxFontBytes = 24_000_000
// An SVG is inlined into its page whole (a data URI): past this it goes to native Quick Look.
let kMaxSvgBytes = 32_000_000
// A zip member never inflates past this, whatever its header declares: a zip bomb stops here, not at RAM's end.
let kMaxInflate = 512 << 20
// Grid width cap (xlsx/xls/csv): every row is padded to the widest one, so one far cell would multiply the HTML.
let kMaxGridCols = 512
// Up to this an image is decoded whole: 200 MP at 8 bits a channel (a 2880-px-wide page 69000 px long), 100 MP at 16.
// Past it, at a half, a quarter or an eighth of its sides (a 30000² PNG would be 3.6 GB whole).
let kMaxImageBytes: CGFloat = 800_000_000
// Up to this an image decodes on the main thread as it's first drawn (NSImage keeps GIF animation, the EXIF turn and
// the file's DPI); past it, off-main first: a 115 MP page held the main thread 0.24 s, a 231 MP one at 1/2 0.5 s.
let kLazyImageBytes: CGFloat = 120_000_000
// A format that ignores the subsample factor (BMP, GIF, TGA, WebP, EXR…) decodes whole before it's scaled: past
// this its preview is the card, not a multi-GB decode.
let kMaxWholeDecodeBytes: CGFloat = 2_000_000_000
// VisionKit refuses Live Text on an image with a side this long ("Max supported dimension is 8192"): it isn't asked.
let kLiveTextMaxSide: CGFloat = 8192
// xlsx that compresses small but expands huge (dense repetitive data): gate on the UNCOMPRESSED
// worksheet+sharedStrings size (from the zip directory, no extraction) so the parse can't blow up.
let kMaxXlsxUncompressed = 120_000_000   // 120 MB
// An image taller than 2.4:1 (wider than 3.75:1) is fitted across the panel and scrolled, not shrunk whole to a strip;
// a 9:19.5 phone shot stays whole. The image's own shape, not against the panel's: that one changes with the screen.
let kLongImageTall: CGFloat = 2.4
let kLongImageWide: CGFloat = 3.75
// Up to this many files selected (no folders) → the first one, ←/→ through the rest; more → one card counting them.
let kBrowseLimit = 10
// Folder card shows the running sum ("> 12 GB") this often while it walks; the walk has no time cap,
// it runs until done or the card leaves (fts: ~100k entries in 0.2–0.3 s warm).
let kFolderSizeTick: Double = 0.15

// A spawned tool (tar/plutil/security) is killed after this long. Generous: leaving the file kills it sooner,
// and a big .tgz must decompress whole to be listed (148 MB lists in 0.11 s).
let kToolTimeout: Double = 30
// A tool's captured stdout above this is dropped (plutil/security output; tar is streamed, not captured).
let kToolMaxOutput = 32_000_000

/// File size in bytes (0 if unavailable). stat, not attributesOfItem: a symlink counts as the file it points to —
/// what its readers will read — not as its own ~100 bytes, so no size gate can be walked around through a link.
func fileByteSize(_ path: String) -> Int {
    var st = stat()
    return stat(path, &st) == 0 ? Int(st.st_size) : 0
}

/// Why the file can't be read, as the card's hint; nil: it can, or the reason isn't access. EPERM is macOS privacy (Downloads,
/// Documents… have a switch in Files & Folders; the Trash, Mail, Safari open only to Full Disk Access; errno doesn't tell
/// which), EACCES the file's own permissions. May wait for the consent dialog: off-main only.
func readDenied(_ path: String) -> String? {
    let fd = open(path, O_RDONLY | O_NONBLOCK)   // a FIFO would hold a blocking open
    guard fd < 0 else { close(fd); return nil }
    switch errno {
    case EPERM: return "No access. Allow QuickLookDev in System Settings →\nPrivacy & Security → Files & Folders or Full Disk Access"
    case EACCES: return "You don't have permission to read it"
    default: return nil
    }
}

/// The whole file, if it is at most `max` bytes — the RAM gate of every reader that takes a file whole. nil: bigger or unreadable.
func fileData(_ path: String, max: Int, options: Data.ReadingOptions = []) -> Data? {
    fileByteSize(path) <= max ? try? Data(contentsOf: URL(fileURLWithPath: path), options: options) : nil
}

// Environment for our tool spawns: the daemon's env with a UTF-8 ctype forced — under launchd's C
// locale bsdtar octal-escapes non-ASCII names (Cyrillic → "\320\222…"); with UTF-8 it prints raw bytes
// we decode. LC_ALL dropped (it would override LC_CTYPE). Computed once (the env is fixed for our life).
let toolEnv: [String] = {
    var env = ProcessInfo.processInfo.environment
    env["LC_ALL"] = nil
    env["LC_CTYPE"] = "UTF-8"
    return env.map { "\($0.key)=\($0.value)" }
}()

/// Spawn a tool and stream its stdout to `onData` (return false = enough). Single home for the
/// plutil/security/tar "run and read" pattern. The tool runs in its own process group, killed whole on
/// stop / `cancelled()` / kToolTimeout; the caller is never held past those, even by a tool stuck in the
/// kernel on a dead mount (it is reaped off-thread). true = exit 0, or `onData` stopped it. stderr is dropped.
func runTool(_ tool: String, _ args: [String], cancelled: () -> Bool = { false },
             onData: (UnsafeRawBufferPointer) -> Bool) -> Bool {
    var fds: [Int32] = [0, 0]
    guard pipe(&fds) == 0 else { return false }
    let (readEnd, writeEnd) = (fds[0], fds[1])
    defer { close(readEnd) }
    var actions: posix_spawn_file_actions_t?, attr: posix_spawnattr_t?
    posix_spawn_file_actions_init(&actions); posix_spawnattr_init(&attr)
    defer { posix_spawn_file_actions_destroy(&actions); posix_spawnattr_destroy(&attr) }
    posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
    posix_spawn_file_actions_adddup2(&actions, writeEnd, 1)
    posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0)
    // Own group → kill(-pid) takes the tool's children too; CLOEXEC_DEFAULT → none of our other fds leak in.
    posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT))
    posix_spawnattr_setpgroup(&attr, 0)
    let argv = ([tool] + args).map { strdup($0) } + [nil], envp = toolEnv.map { strdup($0) } + [nil]
    defer { (argv + envp).forEach { free($0) } }
    var pid: pid_t = 0
    let spawned = posix_spawn(&pid, tool, &actions, &attr, argv, envp) == 0
    close(writeEnd)   // ours closed → EOF arrives once the tool's copy closes
    guard spawned else { return false }

    let deadline = DispatchTime.now() + kToolTimeout
    var buf = [UInt8](repeating: 0, count: 65_536)
    var status: Int32 = 0, exited = false, stopped = false
    func overdue() -> Bool { cancelled() || DispatchTime.now() > deadline }
    while !overdue() {
        var p = pollfd(fd: readEnd, events: Int16(POLLIN), revents: 0)
        let ready = poll(&p, 1, 100)   // 100 ms slices: cancellation is noticed within one
        if ready > 0 {
            let n = buf.withUnsafeMutableBytes { read(readEnd, $0.baseAddress, $0.count) }
            if n > 0 {
                if !buf.withUnsafeBytes({ onData(UnsafeRawBufferPointer(rebasing: $0[..<n])) }) { stopped = true; break }
                continue
            }
            if n < 0, errno == EINTR { continue }
            break   // EOF (or a read error)
        }
        if ready < 0, errno != EINTR { break }
        // Quiet pipe: a tool that already exited is done even if something it spawned still holds the pipe.
        if ready == 0, waitpid(pid, &status, WNOHANG) == pid { exited = true; break }
    }
    while !exited, !stopped, !overdue() {   // EOF seen: the exit status follows within moments
        if waitpid(pid, &status, WNOHANG) == pid { exited = true } else { usleep(2_000) }
    }
    if !exited {
        kill(-pid, SIGKILL)
        let child = pid
        DispatchQueue.global(qos: .utility).async { var s: Int32 = 0; waitpid(child, &s, 0) }   // no zombie, no wait here
    }
    return stopped || (exited && status == 0)
}

/// `runTool`'s stdout as a UTF-8 string. nil if it can't launch, fails, is cancelled / times out,
/// or outgrows kToolMaxOutput.
func runCapture(_ tool: String, _ args: [String], cancelled: () -> Bool = { false }) -> String? {
    var out = Data(), tooBig = false
    let ok = runTool(tool, args, cancelled: cancelled) { chunk in
        out.append(contentsOf: chunk)
        tooBig = out.count > kToolMaxOutput
        return !tooBig
    }
    return ok && !tooBig ? String(data: out, encoding: .utf8) : nil
}

// MARK: - Download provenance (extended attributes)

/// A downloaded file's origin, recovered from the xattrs macOS writes on download.
struct Provenance { let from: [String]; let app: String?; let date: Date? }

/// Raw extended attribute value (getxattr), or nil if the file has none of that name.
func xattrData(_ path: String, _ name: String) -> Data? {
    let len = getxattr(path, name, nil, 0, 0, 0)
    guard len > 0 else { return nil }
    var data = Data(count: len)
    let read = data.withUnsafeMutableBytes { getxattr(path, name, $0.baseAddress, len, 0, 0) }
    return read >= 0 ? data : nil
}

/// Where a file came from: kMDItemWhereFroms (source + referrer URLs, a binary-plist array) and
/// com.apple.quarantine ("flags;hex-unix-time;agent;uuid" → downloading app + time). nil if neither.
func fileProvenance(_ path: String) -> Provenance? {
    let from = (xattrData(path, "com.apple.metadata:kMDItemWhereFroms")
        .flatMap { try? PropertyListSerialization.propertyList(from: $0, options: [], format: nil) }
        as? [String])?.filter { !$0.isEmpty } ?? []
    var app: String?, date: Date?
    if let q = xattrData(path, "com.apple.quarantine").flatMap({ String(data: $0, encoding: .utf8) }) {
        let parts = q.components(separatedBy: ";")
        if parts.count > 2, !parts[2].isEmpty { app = parts[2] }
        if parts.count > 1, let t = UInt32(parts[1], radix: 16) { date = Date(timeIntervalSince1970: Double(t)) }
    }
    return from.isEmpty && app == nil ? nil : Provenance(from: from, app: app, date: date)
}

// Keycodes — system Carbon kVK_* instead of magic numbers.
let kSpace = Int64(kVK_Space)
let kEscape = Int64(kVK_Escape)
let kKeyC = Int64(kVK_ANSI_C)
let kKeyA = Int64(kVK_ANSI_A)
let kLeftArrow = Int64(kVK_LeftArrow)
let kRightArrow = Int64(kVK_RightArrow)
let kArrowKeys: Set<Int64> = [Int64(kVK_UpArrow), Int64(kVK_DownArrow), kLeftArrow, kRightArrow]
// A two-finger pinch arrives in the session-tap as NSEventTypeGesture (not magnify) —
// take rawValue from the system, get the concrete subtype via NSEvent(cgEvent:).
let kGestureEventType = UInt32(NSEvent.EventType.gesture.rawValue)

/// A link that may be opened in the default browser: web links only — a WhereFroms xattr or a previewed file is
/// attacker-written and could name any URL scheme handler (the download strip's Open, a click on a link in a preview).
func webLink(_ s: String?) -> URL? {
    guard let s, let url = URL(string: s), ["http", "https"].contains(url.scheme?.lowercased()) else { return nil }
    return url
}

/// String to the system pasteboard — single entry point (copyActive / copyPath).
func copyToPasteboard(_ s: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(s, forType: .string)
}

// MARK: - State

// Load generation — bumped on main by every present() / hide() and by the no-access card. Superseded async parses check it from
// loadQueue and bail, so rapid navigation over heavy files doesn't pile up work.
let loadGen = OSAllocatedUnfairLock(initialState: 0)
/// Any thread: a newer present() / hide() has replaced load `gen`.
func superseded(_ gen: Int) -> Bool { loadGen.withLock { $0 } != gen }
// Serial queue for content parsing: one parse at a time (no RAM/CPU thrash from concurrent heavy loads).
let loadQueue = DispatchQueue(label: "qldev.load", qos: .userInitiated)
// OCR of scanned PDF pages: its own queue, so a long scan never holds up the next file's parse.
let ocrQueue = DispatchQueue(label: "qldev.ocr", qos: .utility)
// Code/text word-wrap toggle (title-bar button). Sticky across files and restarts: kept in the daemon's defaults,
// which uninstall wipes.
@MainActor var codeWrapOn: Bool {
    get { UserDefaults.standard.bool(forKey: "codeWrap") }
    set { UserDefaults.standard.set(newValue, forKey: "codeWrap") }
}

// Set once on main before the tap thread starts, never reassigned.
// Read from the tap thread and main: unsafe only in name — written before either reads, then fixed.
nonisolated(unsafe) var keyTap: CFMachPort?    // keyDown — always on
// Debug log only: calls per tap and event type, written every 30 s from main.
let tapCalls = OSAllocatedUnfairLock(initialState: [String: Int]())
nonisolated(unsafe) var zoomTap: CFMachPort?   // scroll + gesture — enabled only while the panel is on screen

/// Accessibility revoked while the taps run: every event a tap passes back is then dropped by WindowServer ("Sender is
/// prohibited from synthesizing events") — removing qldev from the list killed the keyboard system-wide until a forced
/// restart. Drop the taps at once and exit non-zero: launchd restarts us into main's wait for the grant, which holds
/// no tap. Checked on every tapped event, on the accessibility-change notification and by the watchdog. Any thread.
func leaveIfUntrusted() {
    guard !AXIsProcessTrusted() else { return }
    for tap in [keyTap, zoomTap].compactMap({ $0 }) { CGEvent.tapEnable(tap: tap, enable: false); CFMachPortInvalidate(tap) }
    log("Accessibility revoked — event taps dropped, exiting to wait for the grant")
    logQueue.sync {}   // the line is written before the process goes
    exit(1)
}

/// The panel as the tap sees it. `opening` = space already swallowed, selection fetch in flight.
enum PanelPhase { case closed, opening, open }

/// Everything the tap callbacks decide on, copied out of AppKit on main: the callbacks run on the
/// tap thread and must neither touch AppKit nor wait for main. One lock = one consistent snapshot.
struct TapState {
    var phase = PanelPhase.closed
    var finderFrontmost = false
    var zoomable = false           // active host is Zoomable
    var selectsAll = false         // active host serves Cmd+A (selectAllActive) /
    var copies = false             // Cmd+C (copyActive) — a key it doesn't serve stays Finder's
    var browsing = false           // the panel pages through a few selected files: ←/→ are ours, not Finder's
    var panelFrame = CGRect.zero   // Cocoa screen coordinates (bottom-left origin)
    var gestureTurn = 0.0          // tap thread's own: degrees turned so far in the current rotate gesture,
    var gestureTurned = false      // and whether it already fired its quarter turn
}
let tapState = OSAllocatedUnfairLock(initialState: TapState())
