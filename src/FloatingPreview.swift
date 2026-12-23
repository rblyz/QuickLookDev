import Cocoa
import QuickLookUI
import QuickLookThumbnailing
import ApplicationServices
import AVKit
import PDFKit
import WebKit

// MARK: - FloatingPreview
//
// Non-activating floating panel, shown via orderFrontRegardless() — the process
// never comes to the foreground, Finder keeps focus, show takes ~10ms. Inside —
// a host dispatcher by type (hostKind): AVPlayerView, PDFHost, ImageHost,
// TextWebHost (code/text/HTML/office/md), InfoCardHost (folders/non-previewable files), QLPreviewView (generic).

@MainActor final class FloatingPreview {
    static let shared = FloatingPreview()

    let panel: NSPanel
    private let container: NSView
    private let qlView: QLPreviewView
    private let player = AVPlayer()
    private lazy var playerView: AVPlayerView = {
        let pv = AVPlayerView(frame: container.bounds)
        pv.player = player
        pv.controlsStyle = .floating   // .inline draws a darkening scrim behind the panel; floating doesn't
        pv.videoGravity = .resizeAspect
        return pv
    }()
    // Video in zoom-scroll — pinch gesture magnifies the frame.
    private lazy var videoScroll = ZoomScroll(document: playerView, maxZoom: 6)
    // Artwork for pure audio (AVPlayerView doesn't draw it itself).
    private lazy var audioArtView: NSImageView = {
        let iv = NSImageView()
        iv.imageScaling = .scaleProportionallyDown   // frame-based: intrinsic doesn't push the overlay
        return iv
    }()
    // QLPreviewView (office/generic) in zoom-scroll — QL scales correctly
    // (verified): office gets zoom, like images/video/pdf.
    private lazy var qlScroll = ZoomScroll(document: qlView, maxZoom: 8)
    private lazy var pdfHost = PDFHost(frame: container.bounds)
    private lazy var imageHost = ImageHost(frame: container.bounds)
    private lazy var textWebHost = TextWebHost(frame: container.bounds)
    private lazy var infoCardHost = InfoCardHost(frame: container.bounds)
    private let toolbar = PreviewToolbar()
    private let provenanceLabel = NSTextField(labelWithString: "")   // "↓ app · date · site" for downloads
    private let provenanceVC = NSTitlebarAccessoryViewController()    // hidden unless the file has provenance
    private var provenanceOpenBtn: NSButton?, provenanceCopyBtn: NSButton?
    private var provenanceURL: String?   // source link, for the open/copy buttons
    private(set) var currentSourcePath = ""
    private var videoTurns = 0
    private var activeHost: NSView?   // the single mounted host (see mount)
    private var qlText: String?       // a native QL preview's whole text, when it is a text file — what Cmd+C copies

    private init() {
        guard let v = QLPreviewView(frame: NSRect(origin: .zero, size: InfoCardHost.cardSize), style: .normal) else {
            fatalError("QLPreviewView returned nil")
        }
        qlView = v
        qlView.shouldCloseWithWindow = false

        container = NSView(frame: qlView.frame)
        container.autoresizesSubviews = true

        panel = NSPanel(contentRect: container.frame,
                        styleMask: [.nonactivatingPanel, .titled, .closable, .resizable],
                        backing: .buffered, defer: false)
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.worksWhenModal = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        // No appearance of its own: the panel and every host follow the system's light/dark, switching live.
        panel.contentView = container
        panel.center()

        let acc = NSTitlebarAccessoryViewController()
        acc.layoutAttribute = .trailing
        acc.view = toolbar.view
        panel.addTitlebarAccessoryViewController(acc)

        // Provenance strip under the title — which app fetched a downloaded file, when, and from where,
        // with buttons to open the source link or copy it. A .bottom accessory (host-agnostic: shows for
        // any file type), hidden unless the file has provenance.
        provenanceLabel.font = .systemFont(ofSize: 11)
        provenanceLabel.textColor = .secondaryLabelColor
        provenanceLabel.lineBreakMode = .byTruncatingMiddle
        let openBtn = symbolButton("arrow.up.right", pointSize: 11, target: self, action: #selector(openProvenanceLink), tip: "Open source page")
        let copyBtn = symbolButton("doc.on.doc", pointSize: 11, target: self, action: #selector(copyProvenanceLink), tip: "Copy source link")
        provenanceOpenBtn = openBtn; provenanceCopyBtn = copyBtn
        let bar = NSStackView(views: [provenanceLabel, openBtn, copyBtn])
        bar.orientation = .horizontal
        bar.spacing = 7
        bar.alignment = .centerY
        bar.edgeInsets = NSEdgeInsets(top: 0, left: 14, bottom: 0, right: 11)
        bar.heightAnchor.constraint(equalToConstant: 22).isActive = true
        provenanceVC.layoutAttribute = .bottom
        provenanceVC.view = bar
        provenanceVC.isHidden = true
        panel.addTitlebarAccessoryViewController(provenanceVC)

        pdfHost.onSettled = { [weak self] pages in self?.ocrVisible(pages) }   // OCR follows the reader

        NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: panel, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.dropContent() } }   // red close button; queue: .main → on main
        // The zoom tap hit-tests the cursor off-main → it reads this copy of the frame, kept current here.
        for name in [NSWindow.didMoveNotification, NSWindow.didResizeNotification] {
            NotificationCenter.default.addObserver(forName: name, object: panel, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let frame = self?.panel.frame else { return }
                    tapState.withLock { $0.panelFrame = frame }
                }
            }
        }

        // Pinch-zoom is caught in the session-tap as a gesture event (zoomCallback) —
        // global/local .magnify monitors don't fire in an inactive accessory process,
        // so they're removed. Double-click on image/video/PDF — reset zoom. A LOCAL monitor: a click on
        // our own panel is delivered to us, and a global monitor only sees other apps' events.
        NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] e in
            if let self, e.window === self.panel, e.clickCount == 2, self.activeZoomable?.resetsZoomOnDoubleClick(e) == true {
                DispatchQueue.main.async { self.resetZoomActive() }
            }
            return e
        }
    }

    private var activeZoomable: Zoomable? { activeHost as? Zoomable }
    func zoomActive(by delta: CGFloat) { activeZoomable?.zoomBy(delta) }
    func resetZoomActive() { activeZoomable?.zoomReset() }

    var isVisible: Bool { panel.isVisible }

    /// Insert the needed host into container without recreating anything extra.
    private func mount(_ host: NSView) {
        if activeHost !== host {
            unload(activeHost)
            container.subviews.forEach { $0.removeFromSuperview() }
            host.frame = container.bounds
            host.autoresizingMask = [.width, .height]
            container.addSubview(host)
            activeHost = host
        }
        // On every mount, same host or not: Cmd+A/Cmd+C go to a text/PDF host; an image claims them once its text is
        // found (present), a native QL preview only Cmd+C, of a text file (upgradeToQuickLookIfPreviewable).
        let text = host === textWebHost || host === pdfHost
        tapState.withLock { $0.zoomable = host is Zoomable; $0.selectsAll = text; $0.copies = text }
    }

    /// Release what a host holds when it leaves the screen — hosts live as long as the daemon does.
    private func unload(_ host: NSView?) {
        guard let host else { return }
        if host === textWebHost { textWebHost.clear() }
        else if host === imageHost { imageHost.clear() }
        else if host === infoCardHost { infoCardHost.clear() }
        else if host === qlScroll { qlView.previewItem = nil; qlText = nil }
        else if host === videoScroll { audioArtView.image = nil }   // the cover, up to tens of MB decoded
    }

    /// The single stale-guard point for async content. `produce` runs off-main on the serial
    /// loadQueue (or on main when `onMain` — for main-thread-bound work like NSAttributedString),
    /// then `apply` runs on main. Superseded work is dropped: skipped before it starts (loadGen) and
    /// ignored if the file scrolled away. A nil result (unreadable / too big / not what its extension says)
    /// always ends on the info card with the native Quick Look upgrade — never on a spinner left spinning.
    private func loadAsync<T>(_ path: String, onMain: Bool = false, _ produce: @escaping @Sendable () -> T?,
                              _ apply: @escaping @MainActor @Sendable (T) -> Void) {
        let gen = loadGen.withLock { $0 }
        let finish: @MainActor @Sendable (T?) -> Void = { v in
            guard self.stillCurrent(path), !superseded(gen) else { return }
            if let v = v { apply(v) } else { self.showGenericCard(path, URL(fileURLWithPath: path)) }
        }
        if onMain {
            DispatchQueue.main.async { guard !superseded(gen) else { return }; finish(produce()) }
        } else {
            loadQueue.async {
                guard !superseded(gen) else { return }   // superseded before we started → don't parse
                nonisolated(unsafe) let v = produce()   // handed to main, never touched here again
                DispatchQueue.main.async { finish(v) }
            }
        }
    }

    /// Scanned pages become selectable where the reader is: the pages on screen once the view stands still (PDFHost.
    /// onSettled), one at a time off-main, each swapped in as soon as it's read. Pages a fast scroll passes by aren't
    /// read; nor is the rest of a 120-page scan, unless Cmd+A asks for it.
    private var ocrSource: OCRSource?           // the file's own copy for OCR; nil = nothing to read (not a PDF)
    private var ocrQueued: [Int] = [], ocrSeen = Set<Int>(), ocrBusy = false
    private var ocrAll = false                  // Cmd+A: the whole document, after what's on screen

    /// OCR's own copy of the PDF, opened on ocrQueue at the first page without text and touched only there: PDFDocument
    /// isn't thread-safe, the shown one belongs to main.
    private final class OCRSource: @unchecked Sendable {
        let url: URL, path: String, gen: Int
        var doc: PDFDocument?
        init(_ path: String, _ gen: Int) { self.path = path; url = URL(fileURLWithPath: path); self.gen = gen }
    }

    /// The pages on screen replace what's waiting — pages scrolled away from aren't read any more (but Cmd+A's are).
    private func ocrVisible(_ pages: [Int]) {
        guard ocrSource != nil else { return }
        let now = pages.filter { !ocrSeen.contains($0) }
        ocrQueued = now + (ocrAll ? ocrQueued.filter { !now.contains($0) } : [])
        pumpOCR()
    }

    /// Cmd+A: the rest of the document too, after what's on screen — select all then copies every page once it's read.
    private func ocrRest() {
        guard ocrSource != nil, let count = pdfHost.pdf.document?.pageCount else { return }
        ocrAll = true
        ocrQueued += (0..<count).filter { !ocrSeen.contains($0) && !ocrQueued.contains($0) }
        pumpOCR()
    }

    private func pumpOCR() {
        guard !ocrBusy, let src = ocrSource, let shown = pdfHost.pdf.document, !shown.isLocked else { return }
        while !ocrQueued.isEmpty {
            let i = ocrQueued.removeFirst()
            ocrSeen.insert(i)
            // A page naming fonts is told here off the shown copy's dictionary: OCR's own opens only for the rest.
            guard let page = shown.page(at: i), !pageHasFonts(page) else { continue }
            ocrBusy = true
            ocrQueue.async {
                let read = autoreleasepool { () -> (data: Data, upright: Int)? in
                    guard !superseded(src.gen) else { return nil }
                    if src.doc == nil { src.doc = PDFDocument(url: src.url) }
                    // Text drawn by a form of its own names no page fonts: extracting it is heavy, so here, not on main.
                    guard let own = src.doc, !own.isLocked, let page = own.page(at: i),
                          (page.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
                    return ocrTextLayer(page)
                }
                DispatchQueue.main.async {
                    self.ocrBusy = false
                    if let read { self.applyOCRPage(i, read.data, read.upright, src.path, src.gen) }
                    self.pumpOCR()   // the next page of whatever file is on screen now
                }
            }
            return
        }
    }

    /// Never under a held mouse button: a page swapped mid-drag left PDFKit's selection loop spinning at 100% CPU.
    private func applyOCRPage(_ i: Int, _ data: Data, _ upright: Int, _ path: String, _ gen: Int) {
        guard stillCurrent(path), !superseded(gen) else { return }
        guard NSEvent.pressedMouseButtons == 0 else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self.applyOCRPage(i, data, upright, path, gen) }
            return
        }
        guard let ocr = PDFDocument(data: data) else { return }
        pdfHost.replacePage(at: i, with: ocr)
        if pdfUpright == nil { pdfUpright = upright; litRotate() }   // the first page read sets the document's way up
    }

    /// Quarter turns clockwise that set the scan's text upright, as the file shows it; nil until OCR has read a page.
    private var pdfUpright: Int?
    /// What is still missing on screen, after the reader's own turns; nil when it already reads upright.
    private var uprightMissing: Int? {
        guard let up = pdfUpright, activeHost === pdfHost, toolbar.rotates else { return nil }
        let q = ((up - pdfHost.turns) % 4 + 4) % 4
        return q == 0 ? nil : q
    }
    private func litRotate() { toolbar.setRotateLit(uprightMissing != nil) }

    /// The Rotate button: lit (a scan read sideways or upside down), one click sets it upright; otherwise a quarter turn.
    func rotateFromButton(clockwise: Bool) {
        if let q = uprightMissing { pdfHost.turn(by: q); litRotate() } else { rotateActive(clockwise: clockwise) }
    }

    /// The async side-paths (title detail / provenance / artwork / QL upgrade) all check this before
    /// touching the UI — the file may have changed while they ran off-main.
    private func stillCurrent(_ path: String) -> Bool { currentSourcePath == path }

    /// A side-path of the file on screen: `produce` off-main, `apply` on main — dropped if scrolled to another file.
    private func sidePath<T: Sendable>(_ path: String, _ produce: @escaping @Sendable () -> T,
                                       _ apply: @escaping @MainActor @Sendable (T) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let v = produce()
            DispatchQueue.main.async { if self.stillCurrent(path) { apply(v) } }
        }
    }

    /// The source link, if it may be opened: web links only — a WhereFroms xattr is attacker-written and could name
    /// any URL scheme handler. The Open button shows only for such a link.
    private func webLink(_ s: String?) -> URL? {
        guard let s, let url = URL(string: s), ["http", "https"].contains(url.scheme?.lowercased()) else { return nil }
        return url
    }

    @objc private func openProvenanceLink() {
        guard let url = webLink(provenanceURL) else { return }
        NSWorkspace.shared.open(url)   // user-initiated: open the file's own source in the default browser
    }
    @objc private func copyProvenanceLink() {
        if let s = provenanceURL { copyToPasteboard(s) }
    }

    /// Download provenance under the title: which app fetched the file, when, from where — plus open/copy
    /// buttons for the source link. Read off-main (xattrs), shown only when present. No hide-first: the bar
    /// updates in place (download → download doesn't flicker) and hides on a file without it. Dropped if scrolled away.
    private func setProvenance(_ path: String) {
        sidePath(path, { () -> (text: String, tip: String, url: String?)? in
            fileProvenance(path).map { p in
                // kMDItemWhereFroms = [direct file URL, referrer page]. The referrer (last) is the page
                // the download came FROM — that's what we show and what the buttons act on; fall back to
                // the only URL when there's no separate referrer.
                let page = p.from.last
                let host = page.flatMap { URL(string: $0)?.host } ?? page
                let df = DateFormatter()
                df.locale = .autoupdatingCurrent; df.dateStyle = .medium; df.timeStyle = .none
                let text = "↓  " + [p.app, p.date.map { df.string(from: $0) }, host]
                    .compactMap { $0 }.joined(separator: "   ·   ")
                return (text, p.from.joined(separator: "\n"), page)
            }
        }) { payload in
            if let payload = payload {
                self.provenanceLabel.stringValue = payload.text
                self.provenanceLabel.toolTip = payload.tip
                self.provenanceURL = payload.url
                // Buttons only when there's a link to act on; Open only for one it may open.
                self.provenanceOpenBtn?.isHidden = self.webLink(payload.url) == nil
                self.provenanceCopyBtn?.isHidden = payload.url == nil
                self.provenanceVC.isHidden = false
            } else {
                self.provenanceVC.isHidden = true
            }
        }
    }

    /// Seconds → "M:SS" or "H:MM:SS".
    private func hms(_ seconds: Double) -> String? {
        guard seconds.isFinite, seconds >= 1 else { return nil }
        let s = Int(seconds.rounded()), h = s / 3600, m = (s % 3600) / 60, sec = s % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, sec) : String(format: "%d:%02d", m, sec)
    }

    /// `key` (a path, the folders of a summed card, or "" when hidden) becomes what the panel shows: in-flight
    /// parses and side-paths of the previous content drop, and nothing of it keeps playing, holds its PDF or claims
    /// Cmd+A/Cmd+C (mount claims them anew) — the one reset for present() and hide(). The new load generation.
    @discardableResult private func supersede(_ key: String, keepPlayer: Bool = false) -> Int {
        currentSourcePath = key
        pdfUpright = nil
        ocrSource = nil; ocrQueued = []; ocrSeen = []; ocrAll = false
        if !keepPlayer { player.replaceCurrentItem(with: nil) }
        if let req = qlProbe { QLThumbnailGenerator.shared.cancel(req); qlProbe = nil }
        pdfHost.clear()   // only .pdf/.richtext use it and both reload — clear once, unconditionally
        tapState.withLock { $0.selectsAll = false; $0.copies = false }
        return loadGen.withLock { $0 &+= 1; return $0 }
    }

    /// The files ←/→ page through and the one on screen; empty unless a few files are selected.
    private var browseList: [String] = []
    private var browseIndex = 0

    func present(_ target: PreviewTarget) {
        browseList = []
        if case .browse(let files) = target {
            browseIndex = files.firstIndex(of: currentSourcePath) ?? 0   // the selection grew or shrank around the file on screen
            browseList = files
        }
        let browsing = !browseList.isEmpty
        tapState.withLock { $0.browsing = browsing }
        let paths: [String]
        switch target {
        case .single(let path): return present(sourcePath: path)
        case .browse: return present(sourcePath: browseList[browseIndex])
        case .folders(let p), .summary(let p): paths = p
        }
        supersede(paths.joined(separator: "\n"))
        if case .folders = target { panel.title = "\(paths.count) folders" } else { panel.title = "\(paths.count) items" }
        toolbar.clear()   // Open / Copy act on one file
        fitPanel(.folder)
        provenanceVC.isHidden = true
        mount(infoCardHost)
        let urls = paths.map { URL(fileURLWithPath: $0) }
        if case .folders = target { infoCardHost.load(urls) } else { infoCardHost.summarize(urls) }
    }

    /// ←/→ over a browse selection: the next / previous file, round the ends like native QL.
    func browse(by step: Int) {
        guard browseList.count > 1 else { return }
        browseIndex = (browseIndex + step + browseList.count) % browseList.count
        present(sourcePath: browseList[browseIndex])
    }

    /// Dispatcher by file type. Each host reads sourcePath directly —
    /// no .cts hardlinks.
    private func present(sourcePath: String) {
        // The selection grew or shrank round the file on screen: only its place in the title changes, a video plays on.
        guard sourcePath != currentSourcePath else { return setTitle(titleDetail) }
        let kind = hostKind(for: sourcePath)
        let gen = supersede(sourcePath, keepPlayer: kind == .av)   // a video replaces the item itself
        let cancelled: @Sendable () -> Bool = { superseded(gen) }
        let url = URL(fileURLWithPath: sourcePath)
        let ext = fileExt(sourcePath)
        setTitle(nil)
        toolbar.configure(sourcePath: sourcePath, kind: kind)
        fitPanel(kind == .archive ? .generic : kind)   // sized to content; an archive opens as its card, its listing grows it
        if kind == .office, ext == "pptx" {          // "name | slides" — docProps, off-main
            sidePath(sourcePath, { ooxmlCount(sourcePath, "Slides") }) { if let n = $0 { self.setTitle("\(n)") } }
        }
        setProvenance(sourcePath)                    // "↓ site · app · date" strip for downloaded files

        switch kind {
        case .av:
            mount(videoScroll)
            videoScroll.resetZoom()
            playerView.frame = videoScroll.contentView.bounds
            videoTurns = 0
            let asset = mediaAsset(url)   // one parse of the file: the player, the artwork probe and Rotate share it
            player.replaceCurrentItem(with: AVPlayerItem(asset: asset))   // AVPlayerLayer honors preferredTransform
            player.play()                                            // autoplay, like native QL
            showAudioArtwork(asset)                                  // artwork for pure audio
        case .pdf:
            mount(pdfHost)
            loadAsync(sourcePath, { PDFDocument(url: url) }, { doc in
                self.pdfHost.load(doc); self.setTitle("\(doc.pageCount)")   // pages off the loaded doc
                self.ocrSource = OCRSource(sourcePath, gen)   // read from onSettled, once the first page is laid out
            })
        case .image:
            // The header, read once: the title's W×H, the host's fit, whether it decodes whole. Unreadable → the card.
            guard let header = imageHeader(url) else { showGenericCard(sourcePath, url); break }
            mount(imageHost)
            setTitle("\(Int(header.pixels.width))×\(Int(header.pixels.height))")
            // Text found → Cmd+A/Cmd+C over the panel go to the image, not to Finder.
            let onText: @MainActor () -> Void = { tapState.withLock { $0.selectsAll = true; $0.copies = true } }
            let lazy = header.bytes <= kLazyImageBytes || header.animated && header.bytes <= kMaxImageBytes
            imageHost.load(url, pixels: header.pixels, lazy: lazy, onText: onText)
            if !lazy {   // decoded off-main (nil → the card, as for any loader)
                loadAsync(sourcePath, { decodedImage(url, header) }, {
                    self.imageHost.show($0.image, turns: $0.turns, onText: $0.whole ? onText : nil)
                })
            }
        case .text:   // code/text/json — read OFF-main, highlighted inside the page shell
            mount(textWebHost); textWebHost.wait()
            let lineNums = isCodeFile(sourcePath)
            loadAsync(sourcePath, { codeSource(sourcePath) }, { src in
                self.textWebHost.showCode(src.text, language: src.language, lineNumbers: lineNums)
                self.setTitle("\(src.lines)")   // the rows on screen, counted off the text shown
            })
        case .richtext:   // doc/docx/rtf → NSAttributedString → paginated to PDF → PDFHost (pages+thumbnails)
            mount(pdfHost)
            // NSAttributedString + PDF generation are main-only — onMain runs the parse on the next
            // main cycle (empty PDFHost draws first), still gen-guarded; nil → native QL fallback.
            loadAsync(sourcePath, onMain: true, { docToPDF(url, cancelled: cancelled).flatMap { PDFDocument(data: $0) } },
                      { doc in self.pdfHost.load(doc); self.setTitle("\(doc.pageCount)") })
        case .webpage:
            mount(textWebHost)
            textWebHost.loadWebpage(url)   // webpage as-is (its own layout)
        case .table:   // csv/tsv/tab → grid (sticky header, ellipsis, copyable)
            mount(textWebHost); textWebHost.loading()
            loadAsync(sourcePath, { delimitedToHTML(sourcePath) }, { self.textWebHost.loadHTML($0) })
        case .archive:   // zip/tar/gz/7z → file tree; couldn't read → stays the card
            mount(infoCardHost)
            infoCardHost.load([url])
            loadAsync(sourcePath, { archiveToHTML(sourcePath, cancelled: cancelled) }, { result in
                guard self.activeHost === self.infoCardHost else { return }
                self.setTitle("\(result.count)")   // entry count from the listing we just parsed (no 2nd tar)
                self.fitPanel(.archive)
                self.mount(self.textWebHost)
                self.textWebHost.loadHTML(result.html)
            })
        case .office:   // xlsx/pptx render; xls too (own BIFF reader) — nil → native QL fallback
            mount(textWebHost); textWebHost.loading()   // heavy parse off-main → spinner, not a blank square
            loadAsync(sourcePath, { officeToHTML(sourcePath, cancelled: cancelled) },
                      { self.textWebHost.loadHTML($0) })   // nil: e.g. HTML saved as .xls
        case .markdown:   // md / ipynb — rendered by marked + hljs inside the page shell
            mount(textWebHost); textWebHost.wait()
            if ext == "ipynb" {
                loadAsync(sourcePath, { ipynbBodyHTML(sourcePath) }, { self.textWebHost.showNotebook($0) })
            } else {
                loadAsync(sourcePath, { readTextPrefix(sourcePath, maxBytes: kMaxPreviewBytes) }, { self.textWebHost.showMarkdown($0) })
            }
        case .plist:   // plist (plutil) / provisioning (CMS decode) → readable XML — decoded off-main
            mount(textWebHost); textWebHost.wait()
            loadAsync(sourcePath, { plistFamilyToXML(sourcePath, cancelled: cancelled) },
                      { self.textWebHost.showCode($0, language: "xml", lineNumbers: true) })
        case .font:   // ttf/otf/woff/woff2 → glyph specimen (@font-face) in WKWebView
            mount(textWebHost); textWebHost.loading()
            loadAsync(sourcePath, { fontSpecimenHTML(sourcePath) }, { self.textWebHost.loadHTML($0) })
        case .svg:
            mount(textWebHost); textWebHost.loading()
            loadAsync(sourcePath, { svgPageHTML(sourcePath) }, { self.textWebHost.loadHTML($0) })
        case .icons:   // favicon.ico / .icns → every size it holds, side by side
            mount(textWebHost); textWebHost.loading()
            loadAsync(sourcePath, { iconSizesHTML(sourcePath) }, { r in
                self.textWebHost.loadHTML(r.html); self.setTitle("\(r.count) sizes")
            })
        case .folder:
            mount(infoCardHost)
            infoCardHost.load([url])
        case .generic:   // unsupported file: info card immediately, upgrade to QL if previewable
            showGenericCard(sourcePath, url)
        }
    }

    /// The title's part after " | " (pages, slides, size, duration…); nil until a loader knows it.
    private var titleDetail: String?
    /// "i of n · name | detail" (the format lives here), the place read as it is now: a loader's detail never brings back an old one.
    private func setTitle(_ detail: String?) {
        titleDetail = detail
        let position = browseList.count > 1 ? "\(browseIndex + 1) of \(browseList.count) · " : ""
        panel.title = position + (currentSourcePath as NSString).lastPathComponent + (detail.map { " | " + $0 } ?? "")
    }

    /// No dedicated host: info card is the instant default (zip/dmg/binary/excalidraw stay
    /// that way). If QuickLook can produce a CONTENT thumbnail (fonts/iWork/…) — upgrade to
    /// a real QLPreviewView. The probe is async; dropped if scrolled away.
    /// Info card immediately + upgrade to native QLPreviewView if it has a content thumbnail.
    /// Shared by .generic and every loader that came back empty (HTML-masquerading .xls, unparseable files).
    private func showGenericCard(_ path: String, _ url: URL) {
        mount(infoCardHost)
        infoCardHost.load([url])
        upgradeToQuickLookIfPreviewable(path, url: url)
    }

    /// The probe in flight: supersede cancels it once the file leaves the screen.
    private var qlProbe: QLThumbnailGenerator.Request?

    /// The card's size only once Quick Look can't preview the file either: a failed loader's panel doesn't shrink and grow back.
    private func upgradeToQuickLookIfPreviewable(_ path: String, url: URL) {
        let gen = loadGen.withLock { $0 }
        let req = QLThumbnailGenerator.Request(fileAt: url, size: CGSize(width: 64, height: 64),
                                               scale: 2, representationTypes: .thumbnail)
        qlProbe = req
        QLThumbnailGenerator.shared.generateBestRepresentation(for: req) { [weak self] rep, err in
            guard let self, !superseded(gen) else { return }
            let previewable = rep != nil && err == nil
            // Same cap as the text preview: a multi-GB file must not be read whole into RAM.
            let text = previewable ? fileData(path, max: kMaxPreviewBytes).flatMap { decodeText($0, cut: false) }.flatMap { $0.isEmpty ? nil : $0 } : nil
            DispatchQueue.main.async {
                guard !superseded(gen), self.activeHost === self.infoCardHost else { return }
                guard previewable else { return self.fitPanel(.generic) }
                self.fitPanel(.richtext)   // the document needs room
                self.mount(self.qlScroll)
                self.qlText = text   // Cmd+C is ours over a QL preview only when there's text to copy
                tapState.withLock { $0.copies = text != nil }
                self.qlScroll.resetZoom()
                self.qlView.previewItem = url as NSURL
                self.qlView.refreshPreviewItem()
            }
        }
    }

    /// Window sized to content type (folder/file card — compact), center is preserved,
    /// clamped to the visible area. The single owner of size/centering.
    private func fitPanel(_ kind: HostKind) {
        guard let vis = (panel.screen ?? NSScreen.main)?.visibleFrame else { return }
        let content = NSRect(origin: .zero, size: panelSize(kind, vis.size))
        // The style mask's frame, not the panel's: the provenance strip takes its room from the content, so the panel
        // doesn't grow 36 pt for the file after a download (the strip was still up when this ran).
        var frame = NSWindow.frameRect(forContentRect: content, styleMask: panel.styleMask)
        let c = NSPoint(x: panel.frame.midX, y: panel.frame.midY)
        frame.origin = NSPoint(x: c.x - frame.width / 2, y: c.y - frame.height / 2)
        // Clamp to screen — on resize the panel doesn't run off the edge,
        // even if it was previously dragged into a corner.
        frame.origin.x = min(max(frame.origin.x, vis.minX), vis.maxX - frame.width)
        frame.origin.y = min(max(frame.origin.y, vis.minY), vis.maxY - frame.height)
        panel.setFrame(frame, display: panel.isVisible, animate: false)
    }

    func show(_ target: PreviewTarget) {
        present(target)
        if !panel.isVisible { panel.center() }
        panel.orderFrontRegardless()   // WITHOUT activation — Finder keeps focus
        let frame = panel.frame
        tapState.withLock { $0.panelFrame = frame }   // center() may not have moved it → no didMove
        setPanelLive(true)
    }

    /// A video under an image extension (see hostKind) needs its type spelled out — AVFoundation trusts the extension.
    private func mediaAsset(_ url: URL) -> AVURLAsset {
        if fileExt(url.path) == "gif" {
            return AVURLAsset(url: url, options: [AVURLAssetOverrideMIMETypeKey: "video/mp4"])
        }
        return AVURLAsset(url: url)
    }

    /// Album art for pure audio: AVPlayerView doesn't draw it, so we place it in
    /// contentOverlayView, centered. For video and audio without artwork — hidden.
    private func showAudioArtwork(_ asset: AVURLAsset) {
        // Frame-based (no Auto Layout): the artwork fills the overlay and scales
        // DOWN inside it. Auto-Layout constraints + intrinsic 1400² inflated the
        // overlay to 2000² inside the scroll-view (window "bigger than screen", wouldn't shrink).
        if let overlay = playerView.contentOverlayView, audioArtView.superview !== overlay {
            audioArtView.frame = overlay.bounds
            audioArtView.autoresizingMask = [.width, .height]
            overlay.addSubview(audioArtView)
        }
        audioArtView.image = nil
        audioArtView.isHidden = true
        // async load(...) — off-main without blocking; here we also decide the fate of the
        // rotate button (video rotates, pure audio doesn't) and draw the album artwork.
        let path = asset.url.path
        Task { @MainActor in
            let hasVideo = !((try? await asset.loadTracks(withMediaType: .video)) ?? []).isEmpty
            guard stillCurrent(path) else { return }
            toolbar.setRotateVisible(hasVideo)
            // Duration in the title "name | 3:45" (video and audio) — same async-asset.
            if let dur = try? await asset.load(.duration), stillCurrent(path),
               let t = hms(CMTimeGetSeconds(dur)) {
                setTitle(t)
            }
            guard !hasVideo else { return }
            let meta = (try? await asset.load(.commonMetadata)) ?? []
            guard let art = meta.first(where: { $0.commonKey == .commonKeyArtwork }),
                  let data = (try? await art.load(.dataValue)) ?? nil,
                  stillCurrent(path),
                  let img = NSImage(data: data) else { return }
            audioArtView.image = img
            audioArtView.isHidden = false
        }
    }

    func rotateActive(clockwise: Bool) {
        if activeHost === imageHost {
            imageHost.rotate(clockwise: clockwise)
        } else if activeHost === videoScroll, toolbar.rotates {   // the gesture turns what the button does: no pure audio
            rotateVideo(clockwise: clockwise)
        } else if activeHost === pdfHost, toolbar.rotates {      // a PDF, not a Word file shown as one
            pdfHost.rotate(clockwise: clockwise)
            litRotate()
        }
    }

    /// Title-bar word-wrap toggle (code/text/JSON): flip the sticky flag, re-flow the live view, retint.
    func toggleCodeWrap() {
        codeWrapOn.toggle()
        textWebHost.setCodeWrap(codeWrapOn)
        toolbar.setWrapActive(codeWrapOn)
    }

    private func rotateVideo(clockwise: Bool) {
        guard let asset = player.currentItem?.asset else { return }   // the player's own: the file isn't parsed again
        videoTurns = wrapTurns(videoTurns, clockwise: clockwise)
        let turns = videoTurns
        let resume = player.currentTime(), playing = player.rate != 0   // a paused video stays paused, turned
        let gen = loadGen.withLock { $0 }
        Task { @MainActor in
            let item = AVPlayerItem(asset: asset)
            if turns != 0, let comp = try? await Self.rotationComposition(asset: asset, turns: turns) {
                item.videoComposition = comp   // rotates the FRAME, controls stay straight
            }
            // Moved on / hidden / rotated again while the composition loaded → don't bring this one back.
            guard !superseded(gen), turns == videoTurns else { return }
            player.replaceCurrentItem(with: item)
            _ = await player.seek(to: resume)
            if playing { player.play() }
        }
    }

    /// Rotation composition of turns×90° on top of the track's original orientation (async load).
    private static func rotationComposition(asset: AVAsset, turns: Int) async throws -> AVMutableVideoComposition? {
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { return nil }
        let ns = try await track.load(.naturalSize)
        let base = try await track.load(.preferredTransform)
        let duration = try await asset.load(.duration)
        let rot = CGAffineTransform(rotationAngle: CGFloat(turns) * .pi / 2)
        var final = base.concatenating(rot)
        // Shift content into positive coordinates + compute renderSize.
        let box = CGRect(origin: .zero, size: ns).applying(final)
        final = final.concatenating(CGAffineTransform(translationX: -box.minX, y: -box.minY))
        let render = CGSize(width: abs(box.width), height: abs(box.height))

        let li = AVMutableVideoCompositionLayerInstruction(assetTrack: track)
        li.setTransform(final, at: .zero)
        let instr = AVMutableVideoCompositionInstruction()
        instr.timeRange = CMTimeRange(start: .zero, duration: duration)
        instr.layerInstructions = [li]
        let comp = AVMutableVideoComposition()
        comp.instructions = [instr]
        comp.frameDuration = CMTime(value: 1, timescale: 30)
        comp.renderSize = render
        return comp
    }

    /// Cmd+C: copy the selection from the active host WITHOUT taking key away from Finder
    /// (the panel is never key — space/arrows stay ours; QLMarkdown lesson).
    /// Selection is done with the mouse; here we only put it on the pasteboard.
    func copyActive() {
        if activeHost === textWebHost {
            // Isolated world: a foreign page's own JS can't patch getSelection to feed us something else.
            textWebHost.web.evaluateJavaScript("window.getSelection().toString()", in: nil, in: .defaultClient) { result in
                if case .success(let v) = result, let s = v as? String, !s.isEmpty { copyToPasteboard(s) }
            }
        } else if activeHost === pdfHost, let sel = pdfHost.pdf.currentSelection?.string, !sel.isEmpty {
            copyToPasteboard(sel)
        } else if activeHost === imageHost, case let sel = imageHost.selectedText, !sel.isEmpty {
            copyToPasteboard(sel)
        } else if activeHost === qlScroll, let text = qlText {
            copyToPasteboard(text)   // native QL: no access to the selection — the whole document text
        }
    }

    /// Cmd+A: programmatic select-all in the active text/PDF host (panel isn't key,
    /// native select-all via first-responder is impossible).
    func selectAllActive() {
        if activeHost === textWebHost {
            textWebHost.web.evaluateJavaScript("""
              (function(){var el=document.getElementById('lines')||document.body;
              var r=document.createRange();r.selectNodeContents(el);
              var s=window.getSelection();s.removeAllRanges();s.addRange(r);})();
            """, in: nil, in: .defaultClient)
        } else if activeHost === pdfHost {
            pdfHost.pdf.selectAll(nil)
            ocrRest()
        } else if activeHost === imageHost {
            imageHost.selectAllText()
        }
    }

    func hide() {
        guard panel.isVisible else { return }
        panel.orderOut(nil)   // orderOut doesn't send willClose → clean up manually
        dropContent()
    }

    /// Off screen by either path — hide() or the close button's willClose — so nothing keeps playing, parsing or holding memory.
    private func dropContent() {
        supersede("")   // an in-flight parse aborts instead of running to completion off-screen
        browseList = []
        tapState.withLock { $0.browsing = false }
        provenanceVC.isHidden = true
        unload(activeHost)
        onPanelClosed()       // tap state, zoom tap, poller
    }

    /// Warm-up at start: the QLPreviewView stack (for generic) and WKWebView (TextWebHost).
    func warmUp() {
        let dummy = FileManager.default.temporaryDirectory.appendingPathComponent("qldev_warm.txt")
        try? "warm\n".data(using: .utf8)?.write(to: dummy)
        mount(qlScroll)
        qlView.previewItem = dummy as NSURL
        qlView.refreshPreviewItem()
        _ = textWebHost   // instantiate WKWebView ahead of time (first load is faster)
    }
}

/// Space must be TYPED in rename/search/go-to, not open a preview (`typing`); `element` is what has the focus, which
/// Space's selection read starts from. One synchronous AX query — only on space (a rare event), not on arrows. AX only,
/// no AppKit: it runs in the key tap callback, off-main.
func focusedInput() -> (element: AXUIElement?, typing: Bool) {
    let sys = AXUIElementCreateSystemWide()
    // On the system-wide element this sets the global AX timeout: a hung Finder must not stall the key tap.
    AXUIElementSetMessagingTimeout(sys, kAXTimeout)
    guard let focused = axAttr(sys, kAXFocusedUIElementAttribute) else { return (nil, false) }
    let element = focused as! AXUIElement
    guard let role = axAttr(element, kAXRoleAttribute) as? String else { return (element, false) }
    // System kAX*Role; search fields report the AXTextField role — covered.
    return (element, [kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole].contains(role))
}

