import Cocoa
import os
import PDFKit
import UniformTypeIdentifiers
import Vision
import VisionKit
import WebKit

// MARK: - Zoomable — shared zoom contract for hosts (a new zoom-host just conforms).

/// FloatingPreview zooms the active host through the protocol instead of branching by type.
@MainActor protocol Zoomable: AnyObject {
    func zoomBy(_ delta: CGFloat)   // pinch / Cmd-scroll
    func zoomReset()                // double-click / Esc
    func resetsZoomOnDoubleClick(_ e: NSEvent) -> Bool   // false where a double-click selects a word
}

extension Zoomable {
    func resetsZoomOnDoubleClick(_ e: NSEvent) -> Bool { true }
}

// MARK: - ZoomScroll — NSScrollView with pinch-zoom (magnification gesture) + pan.

final class ZoomScroll: NSScrollView, Zoomable {
    init(document: NSView, maxZoom: CGFloat) {
        super.init(frame: .zero)
        drawsBackground = false
        hasVerticalScroller = false
        hasHorizontalScroller = false
        allowsMagnification = true
        minMagnification = 1
        maxMagnification = maxZoom
        document.autoresizingMask = [.width, .height]
        documentView = document
    }
    required init?(coder: NSCoder) { fatalError() }

    // Reset zoom AND scroll on mount — otherwise pan inherited from the previous file
    // leaves content "somewhere in a corner" (we reuse a single documentView).
    func resetZoom() {
        magnification = 1
        documentView?.frame = NSRect(origin: .zero, size: contentView.bounds.size)   // autoresizing alone keeps the offset of init's zero frame
        contentView.scroll(to: .zero)
        reflectScrolledClipView(contentView)
    }
    func zoomBy(_ delta: CGFloat) { magnification = max(1, min(maxMagnification, magnification * (1 + delta))) }
    func zoomReset() { animator().magnification = 1 }
}

/// Next quarter-turn (0…3), stable for negatives.
func wrapTurns(_ t: Int, clockwise: Bool) -> Int { ((t + (clockwise ? 1 : -1)) % 4 + 4) % 4 }

// MARK: - ImageHost (rotate + zoom, non-destructive)


final class ImageHost: NSView, Zoomable {
    private let iv = NSImageView()
    private let doc = NSView()   // scroll document: iv sits in it turned — Rotate is geometry, pixels are never copied
    let scroll: ZoomScroll
    private var natural = CGSize.zero                     // image pixels before our turns (EXIF by NSImage, or in turns)
    private var axis: NSUserInterfaceLayoutOrientation?   // long image: the side it scrolls along; nil = fit whole
    private var turns = 0
    private var pixels: CGSize { turns % 2 == 0 ? natural : CGSize(width: natural.height, height: natural.width) }
    // Live Text: the overlay sits inside iv, so zoom and the quarter turns carry it along with the pixels.
    private let liveText = ImageAnalysisOverlayView()
    private let analyzer = ImageAnalyzer()
    private var analysisTask: Task<Void, Never>?
    // VisionKit runs an analysis to the end even when its Task is cancelled: one at a time, and of the images the
    // arrows skip past only the newest waits — the rest are never analysed.
    private var analyzing = false
    private var nextAnalysis: (image: NSImage, onText: @MainActor () -> Void)?
    private var settle: DispatchWorkItem?   // a big image's analysis, waiting for the image to stay on screen

    override init(frame: NSRect) {
        iv.imageScaling = .scaleProportionallyDown   // never past its own size: a small image shows as it is, zoom enlarges
        liveText.trackingImageView = iv
        liveText.preferredInteractionTypes = .textSelection
        iv.addSubview(liveText)
        doc.addSubview(iv)
        scroll = ZoomScroll(document: doc, maxZoom: 12)
        super.init(frame: frame)
        scroll.frame = bounds
        scroll.autoresizingMask = [.width, .height]
        addSubview(scroll)
    }
    required init?(coder: NSCoder) { fatalError() }

    func zoomBy(_ delta: CGFloat) { scroll.zoomBy(delta) }
    func zoomReset() {
        guard axis != nil else { scroll.zoomReset(); return }
        scroll.magnification = 1; scrollToStart()   // long image: back to fit-side at its start, not fit-whole
    }

    /// `pixels`: the image's size as shown (imageHeader, which the caller titles with too). `lazy` false: too big to
    /// decode on the main thread as it's drawn — nothing shows until the caller hands show(_:) the copy it decoded
    /// off-main. `onText` fires once the image turns out to hold selectable text.
    func load(_ url: URL, pixels: CGSize, lazy: Bool, onText: @escaping @MainActor () -> Void) {
        turns = 0
        natural = pixels
        let image = lazy ? NSImage(byReferencing: url) : nil   // instant display (lazy decode)
        iv.image = image
        scroll.resetZoom()
        refit()
        dropText()
        if let image, analysable { analyze(image, onText) }
    }

    private var analysable: Bool { ImageAnalyzer.isSupported && max(natural.width, natural.height) < kLiveTextMaxSide }

    private func analyze(_ image: NSImage, _ onText: @escaping @MainActor () -> Void) {
        guard !analyzing else { nextAnalysis = (image, onText); return }
        analyzing = true
        analysisTask = Task { [weak self, analyzer] in
            // .up: NSImage already applies the EXIF orientation.
            let analysis = try? await analyzer.analyze(image, orientation: .up, configuration: .init([.text]))
            guard let self else { return }
            self.analyzing = false
            if let analysis, !Task.isCancelled {   // cancelled: the image has left the screen
                self.liveText.analysis = analysis
                if analysis.hasResults(for: .text) { onText() }
            }
            if let next = self.nextAnalysis { self.nextAnalysis = nil; self.analyze(next.image, next.onText) }
        }
    }

    /// A big image decoded off-main (see load), turned `turns` quarters for its EXIF orientation. `onText` nil: a
    /// subsampled copy, shown without Live Text. Its analysis waits for it to stay kOCRSettle: VisionKit holds the image to
    /// the end and works on a full-size copy of its own — one arrowed past would keep both beside the next one's decode.
    func show(_ image: CGImage, turns: Int, onText: (@MainActor () -> Void)?) {
        iv.image = NSImage(cgImage: image, size: .zero)
        natural = CGSize(width: image.width, height: image.height)
        self.turns = turns
        refit()
        guard let onText, analysable else { return }
        let work = DispatchWorkItem { [weak self] in   // takes the image from the view, so nothing holds it while waiting
            guard let self, let shown = self.iv.image else { return }
            self.analyze(shown, onText)
        }
        settle = work
        DispatchQueue.main.asyncAfter(deadline: .now() + kOCRSettle, execute: work)
    }

    /// Drop the image once the host leaves the screen.
    func clear() { axis = nil; iv.image = nil; dropText() }

    private func dropText() {
        settle?.cancel(); settle = nil
        analysisTask?.cancel(); analysisTask = nil; nextAnalysis = nil
        liveText.analysis = nil
    }

    var selectedText: String { liveText.selectedText }

    func selectAllText() {
        liveText.selectedRanges = [liveText.text.startIndex..<liveText.text.endIndex]
    }

    func resetsZoomOnDoubleClick(_ e: NSEvent) -> Bool {
        !liveText.hasInteractiveItem(at: liveText.convert(e.locationInWindow, from: nil))
    }

    /// Fit mode from the displayed shape: an image past kLongImageTall / kLongImageWide would shrink to a sliver
    /// whole, so it is fitted across and scrolled along instead.
    private func refit() {
        let r = min(pixels.width, pixels.height) > 0 ? pixels.height / pixels.width : 1
        axis = r > kLongImageTall ? .vertical : 1 / r > kLongImageWide ? .horizontal : nil
        fitDocument()
        scrollToStart()
    }

    /// Document frame: whole image = the clip (follows it as before); long image = fitted across,
    /// but never past one image pixel per screen pixel (a narrow strip stays sharp and is centred).
    private func fitDocument() {
        scroll.hasVerticalScroller = axis == .vertical   // overlay scroller: where am I on a long page
        scroll.hasHorizontalScroller = axis == .horizontal
        scroll.tile()                                     // a legacy (always-shown) scroller narrows the clip now
        let clip = scroll.contentView.frame.size, scale = window?.backingScaleFactor ?? 1
        switch axis {
        case .vertical?:
            let w = min(clip.width, pixels.width / scale)
            doc.frame = NSRect(x: 0, y: 0, width: clip.width, height: max(clip.height, w * pixels.height / pixels.width))
        case .horizontal?:
            let h = min(clip.height, pixels.height / scale)
            doc.frame = NSRect(x: 0, y: 0, width: max(clip.width, h * pixels.width / pixels.height), height: clip.height)
        default:
            doc.frame = NSRect(origin: .zero, size: clip)
        }
        doc.autoresizingMask = axis == nil ? [.width, .height] : []
        // iv keeps the image's own proportions and is turned about its centre inside the document.
        let s = doc.frame.size, odd = turns % 2 != 0
        iv.frameCenterRotation = 0
        iv.frame = NSRect(x: (s.width - (odd ? s.height : s.width)) / 2, y: (s.height - (odd ? s.width : s.height)) / 2,
                          width: odd ? s.height : s.width, height: odd ? s.width : s.height)
        iv.frameCenterRotation = CGFloat(-90 * turns)   // AppKit counts counter-clockwise
        liveText.frame = iv.bounds
        liveText.setContentsRectNeedsUpdate()
    }

    /// Long image starts at its top / left edge (the document isn't flipped: top = maxY).
    private func scrollToStart() {
        guard let axis else { return }
        let clip = scroll.contentView
        clip.scroll(to: NSPoint(x: 0, y: axis == .vertical ? doc.frame.height - clip.bounds.height : 0))
        scroll.reflectScrolledClipView(clip)
    }

    // Panel resize: a long image stays fitted across, with the same spot of it in the top-left corner.
    override func resizeSubviews(withOldSize oldSize: NSSize) {
        let clip = scroll.contentView, old = doc.frame.size, top = clip.bounds.maxY, left = clip.bounds.minX
        super.resizeSubviews(withOldSize: oldSize)
        fitDocument()
        guard axis != nil, old.width > 0, old.height > 0 else { return }
        let p = NSPoint(x: left / old.width * doc.frame.width, y: top / old.height * doc.frame.height - clip.bounds.height)
        clip.scroll(to: clip.constrainBoundsRect(NSRect(origin: p, size: clip.bounds.size)).origin)
        scroll.reflectScrolledClipView(clip)
    }

    /// A quarter turn turns the image VIEW: a redrawn copy of a 52 MP screenshot was 200 MB a turn and outlived the panel.
    func rotate(clockwise: Bool) {
        turns = wrapTurns(turns, clockwise: clockwise)
        scroll.magnification = 1   // the old zoom was framed for the other orientation
        refit()                    // a quarter turn can make a long image whole and vice versa
    }
}

// MARK: - PDFHost — PDFView + per-page map (thumbnail rail on the left, like native QL).
// Non-key panel: thumbnails are clicked with the MOUSE (a nonactivating panel delivers mouseDown
// without key focus, the same path as selection in the text/image hosts) → go(to:) on pdfView,
// Finder doesn't lose focus.

final class PDFHost: NSView, Zoomable {
    let pdf = PDFView()
    /// The pages on screen, by index: at once when a document loads, then each time the view has stood still for
    /// kOCRSettle after moving.
    var onSettled: (([Int]) -> Void)?
    private var settle: DispatchWorkItem?
    private var clipObserver: NSObjectProtocol?
    private let rail = PageRail()
    private let sep = NSBox()   // 1px divider so the thumbnail zone reads as its own scroll area
    private var railW: NSLayoutConstraint!

    override init(frame: NSRect) {
        super.init(frame: frame)
        pdf.displayMode = .singlePageContinuous
        pdf.displaysPageBreaks = true
        pdf.pageBreakMargins = NSEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)   // a grey frame round each page
        pdf.autoScales = true                       // fit-WIDTH in continuous + auto-refit on panel resize
        pdf.backgroundColor = .underPageBackgroundColor   // grey behind white pages, as Quick Look and Preview draw it
        // Private: PDFKit's own OCR of page images — +140 MB and ~1 s a page for text no selection reaches (ocrTextLayer does it).
        if pdf.responds(to: Selector(("setDocumentAnalysisEnabled:"))) { pdf.setValue(false, forKey: "documentAnalysisEnabled") }

        rail.onPick = { [weak self] i in   // click on a thumbnail → go(to:), no key
            guard let self, let page = self.pdf.document?.page(at: i) else { return }
            self.pdf.go(to: page)
        }
        NotificationCenter.default.addObserver(forName: .PDFViewPageChanged, object: pdf, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let doc = self.pdf.document, let page = self.pdf.currentPage else { return }
                self.rail.select(doc.index(for: page))
            }
        }

        // The separator color, drawn in the current appearance. A .custom box, not a .separator one: that claims a 1 pt
        // height at hugging 750 and squeezed the whole panel down to it.
        sep.boxType = .custom; sep.titlePosition = .noTitle; sep.borderWidth = 0; sep.fillColor = .separatorColor
        rail.translatesAutoresizingMaskIntoConstraints = false
        pdf.translatesAutoresizingMaskIntoConstraints = false
        sep.translatesAutoresizingMaskIntoConstraints = false
        addSubview(rail); addSubview(pdf); addSubview(sep)   // sep on top, at the rail/content seam
        railW = rail.widthAnchor.constraint(equalToConstant: PageRail.width)
        NSLayoutConstraint.activate([
            rail.leadingAnchor.constraint(equalTo: leadingAnchor),
            rail.topAnchor.constraint(equalTo: topAnchor),
            rail.bottomAnchor.constraint(equalTo: bottomAnchor), railW,
            pdf.leadingAnchor.constraint(equalTo: rail.trailingAnchor),
            pdf.trailingAnchor.constraint(equalTo: trailingAnchor),
            pdf.topAnchor.constraint(equalTo: topAnchor),
            pdf.bottomAnchor.constraint(equalTo: bottomAnchor),
            sep.widthAnchor.constraint(equalToConstant: 1),
            sep.leadingAnchor.constraint(equalTo: rail.trailingAnchor),
            sep.topAnchor.constraint(equalTo: topAnchor),
            sep.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    /// First page at full WIDTH, pinned to the TOP (like native QL);
    /// map only for multi-page.
    func load(_ doc: PDFDocument) {
        turns = 0
        pdf.autoScales = true   // reset zoom — a manual scaleFactor from the previous PDF must not carry over
        let multi = doc.pageCount > 1
        rail.isHidden = !multi
        sep.isHidden = !multi
        railW.constant = multi ? PageRail.width : 0
        pdf.document = doc
        if multi { rail.show(doc) } else { rail.clear() }
        layoutSubtreeIfNeeded()
        if let clip = pdf.documentView?.enclosingScrollView?.contentView {   // scrolling moves its bounds
            clip.postsBoundsChangedNotifications = true
            if let old = clipObserver { NotificationCenter.default.removeObserver(old) }
            clipObserver = NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: clip,
                                                                  queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.scheduleSettle() }
            }
        }
        DispatchQueue.main.async {   // after documentView layout
            self.scrollToTop()
            self.onSettled?(self.visiblePages())
        }
    }

    private func visiblePages() -> [Int] {
        guard let doc = pdf.document else { return [] }
        return pdf.visiblePages.map { doc.index(for: $0) }
    }

    private func scheduleSettle() {
        settle?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.pdf.document != nil else { return }
            self.onSettled?(self.visiblePages())
        }
        settle = work
        DispatchQueue.main.asyncAfter(deadline: .now() + kOCRSettle, execute: work)
    }

    private func scrollToTop() {
        guard let page = pdf.document?.page(at: 0) else { return }
        let top = page.bounds(for: pdf.displayBox).height   // PDF coordinates: top = y=height
        pdf.go(to: PDFDestination(page: page, at: NSPoint(x: 0, y: top)))
    }

    func clear() { pdf.document = nil; rail.clear(); twins = [] }

    // The OCR twins' own one-page documents, kept while their pages are shown: VoiceOver reading a page whose document
    // was gone crashed PDFKit (a recursive lock in CGPDFPageCopyRootTaggedNode).
    private var twins: [PDFDocument] = []

    /// Swap page i for its OCR'd twin, `twin`'s one page (same size, the same look — the rail keeps its thumbnail), keeping the reader's place:
    /// PDFKit scrolls to an inserted page, even one far from view.
    func replacePage(at i: Int, with twin: PDFDocument) {
        guard let page = twin.page(at: 0), let doc = pdf.document, i < doc.pageCount, let old = doc.page(at: i),
              let here = pdf.currentDestination, let herePage = here.page else { return }
        twins.append(twin)
        page.rotation = turns * 90   // the twin is the page as the file shows it: the reader's turns go on top
        // On the swapped page itself the spot moves out of the old page's space into the shown one, then into the twin's.
        let back = herePage === old
            ? PDFDestination(page: page, at: here.point.applying(old.transform(for: .cropBox)).applying(page.transform(for: .cropBox).inverted()))
            : PDFDestination(page: herePage, at: here.point)
        doc.removePage(at: i)
        doc.insert(page, at: i)
        pdf.go(to: back)
    }

    /// Quarter turns clockwise the reader gave the document (Rotate), 0–3.
    private(set) var turns = 0

    /// Every page a quarter turn — or `quarters` — clockwise, the page in view staying in view.
    func rotate(clockwise: Bool) { turn(by: clockwise ? 1 : 3) }
    func turn(by quarters: Int) {
        guard let doc = pdf.document else { return }
        let here = pdf.currentPage
        for i in 0..<doc.pageCount { if let p = doc.page(at: i) { p.rotation = (p.rotation + quarters * 90) % 360 } }
        turns = (turns + quarters) % 4
        pdf.layoutDocumentView()
        if let here { pdf.go(to: here) }
        rail.turn(turns)
    }

    // Manual scaleFactor disables autoScales; zoomReset restores fit-width.
    func zoomBy(_ delta: CGFloat) { pdf.scaleFactor = max(0.25, min(8, pdf.scaleFactor * (1 + delta))) }
    func zoomReset() { pdf.autoScales = true }

    /// On text (OCR'd included) a double-click selects a word; on a margin, between pages or on the rail it resets the zoom.
    func resetsZoomOnDoubleClick(_ e: NSEvent) -> Bool {
        let p = pdf.convert(e.locationInWindow, from: nil)
        guard let page = pdf.page(for: p, nearest: false) else { return true }
        return page.characterIndex(at: pdf.convert(p, to: page)) == NSNotFound
    }
}

/// The page map left of a multi-page PDF. Ours, not PDFThumbnailView: that one drew its thumbnails late, one by one, laid
/// itself out again on every page swapped in (each OCR twin) and missed a rotation — the rail moved under the reader.
/// Here every page has its slot, shape and label from the start; a thumbnail fills in where it already stands, a
/// swapped-in twin (it looks the same) changes nothing, and Rotate turns the sheets — nothing is drawn again.
final class PageRail: NSScrollView {
    var onPick: ((Int) -> Void)?
    private let column = Column()
    private var slots: [Slot] = []
    private var selected = -1
    private let live = OSAllocatedUnfairLock(initialState: 0)   // bumped per show/clear, polled by the render loop
    static let width: CGFloat = 124
    private static let box = NSSize(width: 92, height: 116), cell: CGFloat = 150
    // Its own queue: a long document's thumbnails must not hold up the next file's parse on loadQueue.
    private let renderQueue = DispatchQueue(label: "qldev.rail", qos: .utility)

    override init(frame: NSRect) {
        super.init(frame: frame)
        drawsBackground = false
        hasVerticalScroller = true; autohidesScrollers = true; scrollerStyle = .overlay
        documentView = column
    }
    required init?(coder: NSCoder) { fatalError() }

    /// Slots for every page at once (the page's shape as the file shows it, its label); thumbnails render off-main from
    /// the file, or, for a document made in memory (Word), on main a page per turn. The reader's turns: turn(_:).
    func show(_ doc: PDFDocument) {
        let token = live.withLock { $0 += 1; return $0 }
        slots.forEach { $0.removeFromSuperview() }
        slots = (0..<doc.pageCount).map { i in
            let page = doc.page(at: i)
            let r = page?.bounds(for: .cropBox).applying(CGAffineTransform(rotationAngle: CGFloat(page?.rotation ?? 0) * .pi / 180))
            let s = Slot(frame: NSRect(x: 0, y: CGFloat(i) * Self.cell, width: Self.width, height: Self.cell),
                         aspect: r.map { $0.width / max($0.height, 1) } ?? 0.75, box: Self.box, label: page?.label ?? "\(i + 1)")
            s.pick = { [weak self] in self?.onPick?(i) }
            column.addSubview(s)
            return s
        }
        column.frame = NSRect(x: 0, y: 0, width: Self.width, height: CGFloat(slots.count) * Self.cell + 8)
        selected = -1; select(0)

        let size = NSSize(width: Self.box.width * 2, height: Self.box.height * 2)
        let current: @Sendable () -> Bool = { [live] in live.withLock { $0 } == token }
        if let url = doc.documentURL {
            renderQueue.async {
                guard current(), let own = PDFDocument(url: url), !own.isLocked else { return }
                for i in 0..<own.pageCount {
                    guard current() else { return }
                    autoreleasepool {
                        guard let p = own.page(at: i) else { return }
                        let image = PageRail.render(p, size)
                        DispatchQueue.main.async { if current() { self.fill(i, image) } }
                    }
                }
            }
        } else {
            func next(_ i: Int) {
                guard current(), i < doc.pageCount, let p = doc.page(at: i) else { return }
                fill(i, Self.render(p, size))
                DispatchQueue.main.async { next(i + 1) }
            }
            next(0)
        }
    }

    nonisolated private static func render(_ page: PDFPage, _ size: NSSize) -> CGImage? {
        var r = NSRect(origin: .zero, size: size)
        return page.thumbnail(of: size, for: .cropBox).cgImage(forProposedRect: &r, context: nil, hints: nil)
    }

    private func fill(_ i: Int, _ image: CGImage?) {
        guard i < slots.count, let image else { return }
        slots[i].thumb.image = NSImage(cgImage: image, size: .zero)
    }

    func select(_ i: Int) {
        guard i != selected, i < slots.count else { return }
        if selected >= 0, selected < slots.count { slots[selected].isCurrent = false }
        selected = i
        slots[i].isCurrent = true
        column.scrollToVisible(slots[i].frame)
    }

    /// The reader's quarter turns (PDFHost.turns) on every sheet.
    func turn(_ turns: Int) { slots.forEach { $0.turns = turns } }

    func clear() {
        live.withLock { $0 += 1 }
        slots.forEach { $0.removeFromSuperview() }
        slots = []; selected = -1
    }

    private final class Column: NSView { override var isFlipped: Bool { true } }

    /// One page: a white sheet of the page's shape (its thumbnail once rendered) over its label; lit when in view.
    private final class Slot: NSView {
        let thumb = NSImageView()
        private let label = NSTextField(labelWithString: "")
        private let aspect: CGFloat, box: NSSize   // the page's shape as the file shows it; the room for its sheet
        var pick: () -> Void = {}
        var isCurrent = false { didSet { needsDisplay = true } }
        var turns = 0 { didSet { placeThumb() } }
        // The colors resolve here, in the view's appearance — AppKit calls this again when the system switches.
        // The sheet's hairline edge: in light a white page on the white rail has none of its own.
        override var wantsUpdateLayer: Bool { true }
        override func updateLayer() {
            layer?.backgroundColor = isCurrent ? NSColor.systemFill.cgColor : nil
            thumb.layer?.borderColor = NSColor.separatorColor.cgColor
        }

        init(frame: NSRect, aspect: CGFloat, box: NSSize, label text: String) {
            self.aspect = aspect; self.box = box
            super.init(frame: frame)
            wantsLayer = true; layer?.cornerRadius = 8
            thumb.imageScaling = .scaleProportionallyUpOrDown
            thumb.wantsLayer = true; thumb.layer?.backgroundColor = NSColor.white.cgColor; thumb.layer?.borderWidth = 1
            placeThumb()
            label.stringValue = text
            label.font = .systemFont(ofSize: 11); label.textColor = .secondaryLabelColor; label.alignment = .center
            label.frame = NSRect(x: 0, y: 10 + box.height + 6, width: frame.width, height: 16)
            addSubview(thumb); addSubview(label)
        }
        required init?(coder: NSCoder) { fatalError() }

        /// The sheet fitted in the box as shown; the thumbnail keeps the file's way up and is turned about its centre,
        /// as ImageHost turns its image.
        private func placeThumb() {
            let odd = turns % 2 != 0, shown = odd ? 1 / aspect : aspect
            let w = min(box.width, box.height * shown), h = min(box.height, box.width / shown)
            thumb.frameCenterRotation = 0
            thumb.frame = NSRect(x: (frame.width - (odd ? h : w)) / 2, y: 10 + (box.height - (odd ? w : h)) / 2,
                                 width: odd ? h : w, height: odd ? w : h)
            thumb.frameCenterRotation = CGFloat(90 * turns)   // counter-clockwise in AppKit's terms — clockwise in a flipped view
        }
        override var isFlipped: Bool { true }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }   // the panel is never key
        override func mouseDown(with event: NSEvent) { pick() }
    }
}

/// A page naming fonts in its resources draws text: no need to extract it (a 223-page report took ~0.6 s and +120 MB).
/// A page without /Resources inherits its page-tree parent's (a cyclic /Parent stops at 32 levels).
func pageHasFonts(_ page: PDFPage) -> Bool {
    var node = page.pageRef?.dictionary, depth = 0
    while let dict = node, depth < 32 {
        var resources: CGPDFDictionaryRef?, fonts: CGPDFDictionaryRef?, parent: CGPDFDictionaryRef?
        if CGPDFDictionaryGetDictionary(dict, "Resources", &resources), let resources {
            return CGPDFDictionaryGetDictionary(resources, "Font", &fonts) && fonts.map { CGPDFDictionaryGetCount($0) > 0 } == true
        }
        node = CGPDFDictionaryGetDictionary(dict, "Parent", &parent) ? parent : nil
        depth += 1
    }
    return false
}

/// A scanned page → one-page PDF data: the page as vector + invisible OCR text, so selection and copy just work — and
/// the quarter turns clockwise that set its text upright (most of it, by length). nil = no text.
func ocrTextLayer(_ page: PDFPage) -> (data: Data, upright: Int)? {
    // draw() applies the page's rotation, so the size is the page as shown.
    let size = page.bounds(for: .cropBox).applying(CGAffineTransform(rotationAngle: CGFloat(page.rotation) * .pi / 180)).size
    let scale = min(3, 4000 / max(size.width, size.height, 1))   // ~216 dpi for A4; a poster stays ≤4000 px
    let w = Int(size.width * scale), h = Int(size.height * scale)
    guard w > 0, h > 0, let bitmap = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                               space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
    else { return nil }
    bitmap.setFillColor(.white); bitmap.fill(CGRect(x: 0, y: 0, width: w, height: h))
    bitmap.scaleBy(x: scale, y: scale)
    page.draw(with: .cropBox, to: bitmap)
    guard let image = bitmap.makeImage() else { return nil }
    let request = VNRecognizeTextRequest()
    request.recognitionLevel = .accurate
    request.automaticallyDetectsLanguage = true
    try? VNImageRequestHandler(cgImage: image).perform([request])
    // Each line's corners as read — Vision reads a page scanned upside down or sideways too: the text runs from
    // bottom-left to bottom-right, whichever way that points. Bottom-left origin, as in PDF. Scaled in CGFloat:
    // Int() of a crafted page size (a 2e19-pt MediaBox) traps.
    func onPage(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x * size.width, y: p.y * size.height) }
    let lines = (request.results ?? []).compactMap { line -> (text: String, bl: CGPoint, br: CGPoint, tl: CGPoint)? in
        guard let c = line.topCandidates(1).first, let q = try? c.boundingBox(for: c.string.startIndex..<c.string.endIndex)
        else { return nil }
        return (c.string, onPage(q.bottomLeft), onPage(q.bottomRight), onPage(q.topLeft))
    }
    guard !lines.isEmpty else { return nil }
    var votes = [CGFloat](repeating: 0, count: 4)   // a line pointing up (+90°) reads upright after one clockwise quarter
    for l in lines {
        let quarter = Int((atan2(l.br.y - l.bl.y, l.br.x - l.bl.x) / (.pi / 2)).rounded())
        votes[(quarter % 4 + 4) % 4] += hypot(l.br.x - l.bl.x, l.br.y - l.bl.y)
    }
    let upright = votes.indices.max { votes[$0] < votes[$1] } ?? 0
    let data = pdfData(pageSize: size) { pdf in
        pdf.beginPDFPage(nil)
        page.draw(with: .cropBox, to: pdf)
        pdf.setTextDrawingMode(.invisible)
        for l in lines {
            let length = hypot(l.br.x - l.bl.x, l.br.y - l.bl.y), height = hypot(l.tl.x - l.bl.x, l.tl.y - l.bl.y)
            let font = CTFontCreateWithName("Helvetica" as CFString, height * 0.8, nil)
            let ct = CTLineCreateWithAttributedString(NSAttributedString(string: l.text, attributes: [.font: font]))
            let width = CTLineGetTypographicBounds(ct, nil, nil, nil)
            guard width > 0 else { continue }
            // The run spans exactly the recognised line, along it; its baseline a fifth of the height above the bottom edge.
            // Turned by the CTM: CTLineDraw under a rotated text matrix scatters the glyphs.
            pdf.saveGState()
            pdf.translateBy(x: l.bl.x + (l.tl.x - l.bl.x) * 0.2, y: l.bl.y + (l.tl.y - l.bl.y) * 0.2)
            pdf.rotate(by: atan2(l.br.y - l.bl.y, l.br.x - l.bl.x))
            pdf.textMatrix = CGAffineTransform(scaleX: length / width, y: 1)
            pdf.textPosition = .zero
            CTLineDraw(ct, pdf)
            pdf.restoreGState()
        }
        pdf.endPDFPage()
        return true
    }
    return data.map { ($0, upright) }
}

// MARK: - InfoCardHost — utility card (icon + name + size + type/count + date),
// like native QL. For folders and non-previewable files (excalidraw/sketch/… — QL gives an empty
// square). A standard system object: NO zoom or panning.

final class InfoCardHost: NSView {
    nonisolated static let cardSize = NSSize(width: 560, height: 200)   // compact card
    private let icon = NSImageView()
    private let nameField = NSTextField(labelWithString: "")
    private let infoField = NSTextField(labelWithString: "")
    private let dateField = NSTextField(labelWithString: "")
    private let hintField = NSTextField(labelWithString: "")   // what Finder doesn't say: the folder's hidden items, no access
    private let walkQueue = DispatchQueue(label: "qldev.infocard", qos: .userInitiated)   // one walk at a time
    private let token = OSAllocatedUnfairLock(initialState: 0)   // bumped on main, polled by the walk to stop early

    override init(frame: NSRect) {
        super.init(frame: frame)
        icon.imageScaling = .scaleProportionallyUpOrDown
        nameField.font = .systemFont(ofSize: 19, weight: .bold)
        infoField.font = .systemFont(ofSize: 13); infoField.textColor = .secondaryLabelColor
        dateField.font = .systemFont(ofSize: 13); dateField.textColor = .secondaryLabelColor
        hintField.font = .systemFont(ofSize: 12); hintField.textColor = .tertiaryLabelColor
        // Left-aligned name so it uses the card's full width and truncates at the edge — centering made
        // a long name start mid-card and clip awkwardly; left-aligned, most names fit as-is.
        for field in [nameField, infoField, dateField] {   // a summary's lines can outrun the card too
            field.lineBreakMode = .byTruncatingTail
            field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        let text = NSStackView(views: [nameField, infoField, dateField, hintField])
        text.orientation = .vertical; text.alignment = .leading; text.spacing = 6
        [icon, text].forEach { $0.translatesAutoresizingMaskIntoConstraints = false; addSubview($0) }
        NSLayoutConstraint.activate([
            icon.widthAnchor.constraint(equalToConstant: 128),
            icon.heightAnchor.constraint(equalToConstant: 128),
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 28),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            text.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 20),
            text.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -24),
            text.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    // System locale, not hardcoded. Sendable: the card formats its date off-main.
    nonisolated private static let dates: DateFormatter = {
        let df = DateFormatter()
        df.locale = .autoupdatingCurrent
        df.dateStyle = .medium; df.timeStyle = .short; df.doesRelativeDateFormatting = true
        return df
    }()

    /// The persistent show-hidden setting (pointing at what's on screen is noise); ⇧⌘. flips Finder's view without writing it.
    nonisolated private static var finderShowsHidden: Bool {
        CFPreferencesAppSynchronize(kFinderBundleID as CFString)
        let v = CFPreferencesCopyAppValue("AppleShowAllFiles" as CFString, kFinderBundleID as CFString)
        return (v as? Bool) ?? ["yes", "true", "1"].contains((v as? String)?.lowercased() ?? "")
    }

    /// Name immediately; type/count/date next (cheap), off-main. A folder's size then fills in while
    /// it is summed (showSize). Several urls = several folders: one card, items and size summed, no date.
    func load(_ urls: [URL], hint: String = "") {
        let tk = token.withLock { $0 += 1; return $0 }
        let live: @Sendable () -> Bool = { [token] in token.withLock { $0 } == tk }
        let url = urls[0], paths = urls.map(\.path), single = urls.count == 1
        // icon(forFiles:) draws a stack of documents even for folders.
        icon.image = single ? NSWorkspace.shared.icon(forFile: url.path) : NSWorkspace.shared.icon(for: .folder)
        nameField.stringValue = single ? url.lastPathComponent : "\(urls.count) folders"
        infoField.stringValue = " "; dateField.stringValue = " "; hintField.stringValue = hint
        walkQueue.async {
            guard live() else { return }   // superseded while queued behind the previous walk
            let show = { (info: String, date: String?) in
                DispatchQueue.main.async {
                    guard live() else { return }
                    self.infoField.stringValue = info
                    if let date { self.dateField.stringValue = date }
                }
            }
            let mod = single ? (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate : nil
            let date = mod.map { "Modified \(Self.dates.string(from: $0))" } ?? ""
            let fm = FileManager.default
            var isDir: ObjCBool = false
            fm.fileExists(atPath: url.path, isDirectory: &isDir)
            guard isDir.boolValue else {
                let bytes = Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
                let ext = fileExt(url.path)
                // Type — system localizedDescription (inherits the OS language); dynamic (excalidraw/…) → extension in caps.
                let kind = UTType(filenameExtension: ext).flatMap { $0.isDynamic ? nil : $0.localizedDescription }
                    ?? (ext.isEmpty ? "File" : "\(ext.uppercased()) file")
                show("\(Self.bytes(bytes)) · \(kind)", date)
                return
            }
            guard hint.isEmpty else { return show("Folder", date) }   // no access: it would count as empty
            // One read per folder, hidden entries included: the count is what Finder shows, the rest is the hint.
            let entries = urls.flatMap { (try? fm.contentsOfDirectory(at: $0, includingPropertiesForKeys: [.isHiddenKey])) ?? [] }
            let hidden = entries.filter { (try? $0.resourceValues(forKeys: [.isHiddenKey]).isHidden) ?? false }.count
            let items = entries.count - hidden
            let count = "\(items) item\(items == 1 ? "" : "s")"
            if hidden > 0, !Self.finderShowsHidden {
                let hint = "\(hidden) hidden item\(hidden == 1 ? "" : "s") · ⇧⌘. toggles them in Finder"
                DispatchQueue.main.async { if live() { self.hintField.stringValue = hint } }
            }
            self.showSize(paths, live: live) { size in show(size.map { "\($0) · \(count)" } ?? count, date) }
        }
    }

    /// Files with folders, or more than kBrowseLimit files: how many of each kind and their dates at once, then the size summed like a folder's.
    /// An item's kind is read once per modification: the selection growing or shrinking reads only what joined it.
    func summarize(_ urls: [URL]) {
        let tk = token.withLock { $0 += 1; return $0 }
        let live: @Sendable () -> Bool = { [token] in token.withLock { $0 } == tk }
        let paths = urls.map(\.path)
        icon.image = NSWorkspace.shared.icon(forFiles: paths)   // a stack of the first few
        nameField.stringValue = "\(urls.count) items"
        infoField.stringValue = " "; dateField.stringValue = " "; hintField.stringValue = ""
        walkQueue.async {
            var kinds: [String: Int] = [:], folders = 0
            var oldest = Date.distantFuture, newest = Date.distantPast
            let known = self.kindCache.withLock { $0 }
            var read: [String: (date: Date?, kind: String)] = [:]   // this selection's: the next one's cache
            for url in urls {
                guard live() else { self.kindCache.withLock { [read] in $0.merge(read) { $1 } }; return }
                let d = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                let kind = known[url.path].flatMap { $0.date == d ? $0.kind : nil } ?? Self.kindName(url.path)
                read[url.path] = (d, kind)
                if kind == "folder" { folders += 1 } else { kinds[kind, default: 0] += 1 }
                if let d { oldest = min(oldest, d); newest = max(newest, d) }
            }
            self.kindCache.withLock { [read] in $0 = read }
            let files = urls.count - folders
            let name = [files > 0 ? Self.count(files, "file") : nil, folders > 0 ? Self.count(folders, "folder") : nil]
                .compactMap { $0 }.joined(separator: ", ")
            // The four biggest kinds by name, everything else as "other": a line the card's width holds.
            let ranked = kinds.filter { $0.key != "other" }.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
            let other = (kinds["other"] ?? 0) + ranked.dropFirst(4).reduce(0) { $0 + $1.value }
            let kindLine = ranked.isEmpty ? "" : (ranked.prefix(4).map { Self.count($0.value, $0.key) }
                + (other > 0 ? ["\(other) other"] : [])).joined(separator: " · ")
            let dated = oldest <= newest
            let range = !dated ? "" : oldest == newest ? "Modified \(Self.dates.string(from: newest))"
                : "Modified \(Self.dates.string(from: oldest)) – \(Self.dates.string(from: newest))"
            let show = { (size: String) in
                DispatchQueue.main.async {
                    guard live() else { return }
                    self.nameField.stringValue = name
                    self.infoField.stringValue = kindLine.isEmpty ? " " : kindLine
                    self.dateField.stringValue = [size, range].filter { !$0.isEmpty }.joined(separator: " · ")
                }
            }
            self.showSize(paths, live: live) { show($0 ?? "") }
        }
    }

    nonisolated private static func count(_ n: Int, _ noun: String) -> String { "\(n) \(noun)\(n == 1 ? "" : "s")" }

    /// The summary's word for an item: hostKind's family (what would show it), as a person would say it.
    nonisolated private static func kindName(_ path: String) -> String {
        switch hostKind(for: path) {
        case .folder: return "folder"
        case .image, .svg, .icons: return "image"
        case .av: return UTType(filenameExtension: fileExt(path))?.conforms(to: .audio) == true ? "audio file" : "video"
        case .pdf: return "PDF"
        case .richtext: return "document"
        case .office: return fileExt(path) == "pptx" ? "presentation" : "spreadsheet"
        case .table: return "spreadsheet"
        case .text, .markdown, .plist: return "text file"
        case .webpage: return "web page"
        case .archive: return "archive"
        case .font: return "font"
        case .generic: return UTType(filenameExtension: fileExt(path))?.conforms(to: .application) == true ? "app" : "other"
        }
    }

    // An item's summary kind and the modification it was read at: the last summary's items.
    private let kindCache = OSAllocatedUnfairLock(initialState: [String: (date: Date?, kind: String)]())
    // Each root's last complete size and whether it holds a hard-linked file, stamped with the session it was walked in
    // (a session: the card's stay on screen, ended by clear()).
    private let sizes = OSAllocatedUnfairLock(initialState: (session: 0, roots: [String: (bytes: Int64, linked: Bool, session: Int)]()))

    nonisolated private static func bytes(_ n: Int64) -> String { ByteCountFormatter.string(fromByteCount: n, countStyle: .file) }

    /// The size line's value: the last known one at once, a growing "> size" during the walk, the exact one at the end.
    /// In a selection of several, a root walked since the card came on screen isn't walked again — the selection
    /// changing around it isn't the folder changing — unless it holds a hard-linked file that another root here may
    /// hold too (a link counts once). A folder shown on its own is walked on every visit: it may be filling.
    nonisolated private func showSize(_ paths: [String], live: () -> Bool, _ show: (String?) -> Void) {
        let (session, known) = sizes.withLock { s in (s.session, paths.map { s.roots[$0] }) }
        let last = known.contains { $0 == nil } ? nil : known.reduce(Int64(0)) { $0 + $1!.bytes }
        show(last.map(Self.bytes))
        var kept: Int64 = 0, walk: [String] = [], linked: [(path: String, bytes: Int64)] = []
        for (path, root) in zip(paths, known) {
            guard let root, root.session == session, paths.count > 1 else { walk.append(path); continue }
            if root.linked { linked.append((path, root.bytes)) } else { kept += root.bytes }
        }
        if walk.count + linked.count > 1 { walk += linked.map(\.path) } else { kept += linked.first?.bytes ?? 0 }
        guard !walk.isEmpty else { return show(Self.bytes(kept)) }
        guard let walked = Self.diskUsage(walk, live: live, progress: { partial in
            if last == nil { show("> \(Self.bytes(kept + partial))") }   // a known size never steps back to a partial one
        }) else { return }
        sizes.withLock { s in
            if s.roots.count > 4096 { s.roots = s.roots.filter { $0.value.session == session } }   // older sessions' go first
            for (path, root) in walked.roots { s.roots[path] = (root.bytes, root.linked, session) }
        }
        show(Self.bytes(kept + walked.total))
    }

    /// Bytes on disk like `du -x`: a hard-linked file once (conda envs link into pkgs — summing paths counted
    /// a project twice), mounted volumes not entered. fts reads stat in bulk: 4–8× the URL enumerator.
    /// Several roots share one walk: a hard link across them counts once (none is nested — previewTarget). Each root's
    /// own size comes back too, and whether it holds a hard-linked file — one another root may hold as well.
    /// `progress` gets the running sum every kFolderSizeTick; nil once `live` turns false.
    nonisolated private static func diskUsage(_ paths: [String], live: () -> Bool, progress: (Int64) -> Void)
        -> (total: Int64, roots: [String: (bytes: Int64, linked: Bool)])? {
        var argv: [UnsafeMutablePointer<CChar>?] = paths.map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }
        guard let fts = fts_open(&argv, FTS_PHYSICAL | FTS_NOCHDIR | FTS_XDEV, nil) else { return nil }
        defer { fts_close(fts) }
        // Roots may sit on different volumes, so an identity is (device, inode).
        var total: Int64 = 0, n = 0, seenLinked: [dev_t: Set<ino_t>] = [:]
        var roots: [String: (bytes: Int64, linked: Bool)] = [:], root: String?, rootBytes: Int64 = 0, rootLinked: [dev_t: Set<ino_t>] = [:]
        func endRoot() { if let root { roots[root] = (rootBytes, !rootLinked.isEmpty) } }
        var tick = Date() + kFolderSizeTick
        while let e = fts_read(fts) {
            n += 1
            if n & 1023 == 0 {
                guard live() else { return nil }   // card moved to another file / panel hid
                if Date() > tick { progress(total); tick = Date() + kFolderSizeTick }
            }
            let info = Int32(e.pointee.fts_info)
            if Int32(e.pointee.fts_level) == FTS_ROOTLEVEL, info != FTS_DP {   // the roots come one after another
                endRoot(); root = String(cString: e.pointee.fts_path); rootBytes = 0; rootLinked = [:]
            }
            switch info {
            case FTS_DP, FTS_NS, FTS_NSOK, FTS_ERR: continue   // post-order repeat of a dir / no stat
            default: break
            }
            guard let st = e.pointee.fts_statp?.pointee else { continue }
            let bytes = Int64(st.st_blocks) * 512
            guard st.st_nlink > 1, (st.st_mode & S_IFMT) != S_IFDIR else { rootBytes += bytes; total += bytes; continue }
            if rootLinked[st.st_dev, default: []].insert(st.st_ino).inserted { rootBytes += bytes }
            if seenLinked[st.st_dev, default: []].insert(st.st_ino).inserted { total += bytes }
        }
        endRoot()
        return (total, roots)
    }

    /// Stop a running folder walk once the card leaves the screen; the next showing walks its folders afresh.
    func clear() { token.withLock { $0 += 1 }; sizes.withLock { $0.session += 1 }; kindCache.withLock { $0 = [:] } }
}

// ── Code/text, markdown and notebooks render inside ONE long-lived page shell: hljs + marked are parsed
// once per shell load, then each file is pushed in as data (callAsyncJavaScript arguments, never spliced
// into JS source) instead of navigating to a fresh ~1.2 MB document that re-ships the 160 KB of libraries.
// While it is up, a whole document of ours (csv, a one-sheet grid, archive, icons — not kOwnPage) goes in too (T.doc): its
// style rules the whole page while it is shown and leaves with it, its meta and body tags are inert in a fragment, and #root steps out of the layout
// (display:contents), so it lays out as on a page of its own — and the shell stays for the next code file.
//
// Rows and the gutter are whole px (--lh, --gw), and one background on .cv paints the gutter + divider in both modes: Wrap moves nothing.
// Both modes draw the same gutter — 14 | number | 17 (its last px the divider) = --gut, then 18 to the text.
// Code view: hljs highlights the whole text first (so multi-line tokens stay coloured), then splitLines
// re-slices it into one row per line, reopening spans that cross a newline. Line numbers never cost a
// sticky node per line: no-wrap shows them as ONE gutter element beside the horizontal scroller (pinned
// for free, rows have a fixed height so they stay aligned); wrap mode (body.ww, toggled live) hides the
// gutter and draws each number as the row's inline ::before over one painted strip, so continuation rows
// keep the column blank. No per-row positioning: 30k position:relative rows cost 30k layers (~45 s).
// Neither is part of the selection: the gutter is user-select:none and pseudo-element text isn't copied.
private let kSpinnerCSS = """
.sp{position:fixed;top:50%;left:50%;width:34px;height:34px;margin:-20px 0 0 -20px;border-radius:50%;
  border:3px solid var(--border);border-top-color:var(--link);opacity:0;
  animation:spin .8s linear infinite,fade .25s ease-out .35s forwards}
@keyframes spin{to{transform:rotate(360deg)}}@keyframes fade{to{opacity:1}}
"""

private func shellHTML() -> String {
    let code = """
    .cv{display:flex;min-height:100vh;box-sizing:border-box;--lh:25px;font:15px/var(--lh) \(kMonoFont);--pad:14px 0 calc(var(--lh) + 14px);
      --gw:round(up,calc(var(--nw)*1ch),1px);--gut:calc(var(--gw) + 31px)}
    .cv.num{background:linear-gradient(to right,transparent calc(var(--gut) - 1px),var(--border) 0,
      var(--border) var(--gut),transparent 0),linear-gradient(to right,var(--elevated) var(--gut),transparent 0)}
    .gut{flex:none;text-align:right;min-width:var(--gw);padding:var(--pad);padding-left:14px;padding-right:17px;
      color:var(--fg2);-webkit-user-select:none;user-select:none}
    .gut .g{white-space:pre}
    .note{position:fixed;left:50%;bottom:18px;transform:translateX(-50%);max-width:calc(100% - 48px);box-sizing:border-box;
      padding:8px 14px;border-radius:10px;background:var(--elevated);color:var(--fg);border:1px solid var(--border);
      box-shadow:0 4px 18px rgba(0,0,0,.2);font:13px/1.35 -apple-system,system-ui;text-align:center;opacity:0;
      transition:opacity .25s;pointer-events:none;-webkit-user-select:none;user-select:none;z-index:9}
    .note.on{opacity:1}
    .src{flex:1 1 0;min-width:0;overflow-x:auto;padding:var(--pad)}
    .ln{white-space:pre;height:var(--lh);width:max-content;min-width:100%;box-sizing:border-box;padding:0 18px}
    body.ww .gut{display:none}
    body.ww .src{overflow-x:hidden}
    body.ww .ln{width:auto;height:auto;white-space:pre-wrap;overflow-wrap:anywhere}
    body.ww .num .ln{padding-left:calc(var(--gut) + 18px)}
    body.ww .num .ln::before{content:attr(data-n);display:inline-block;width:var(--gw);padding:0 17px 0 14px;
      margin:0 18px 0 calc(-1*(var(--gut) + 18px));text-align:right;color:var(--fg2)}
    body.doc #root{display:contents}
    """
    // Page refs are taken once: markup inside a file (id=/name= clobbering) can't redirect later renders.
    let shell = """
    var B=document.body,R=document.getElementById('root');
    // The code view on screen: its rows in parts of KP, only the parts near the viewport on the page (two screens either
    // side) — the rest are spacers of their height, so a 300 MB log costs the page what a short file does. WebKit lays a
    // page out to ~33M px: past that the page spans V.n parts from V.base, and moves along the file at its ends.
    var V=null,KP=\(kPartRows);
    function hl1(t,lang){return hljs.getLanguage(lang)?hljs.highlight(t,{language:lang,ignoreIllegals:true}).value:esc(t);}
    function rowsIn(k){return Math.min(KP,V.rows-(V.base+k)*KP);}
    function sums(){var S=V.S=new Float64Array(V.n+1);for(var k=0;k<V.n;k++)S[k+1]=S[k]+V.H[k];}
    function partAt(y){var a=0,b=V.n-1;while(a<b){var m=(a+b)>>1;if(V.S[m+1]<=y)a=m+1;else b=m;}return a;}
    function topY(){return V.tp.getBoundingClientRect().top+scrollY;}
    function selAll(el){var r=document.createRange();r.selectNodeContents(el);var s=getSelection();s.removeAllRanges();s.addRange(r);}
    function pads(){var on=Object.keys(V.on).map(Number),a=Math.min.apply(null,on),b=Math.max.apply(null,on),
      t=V.S[a]+'px',d=(V.S[V.n]-V.S[b+1])+'px';V.tp.style.height=t;V.bp.style.height=d;if(V.gut){V.gtp.style.height=t;V.gbp.style.height=d;}}
    // A part's rows: from the text in hand, or asked of the app (TextParts) and highlighted here, part by part.
    function rows(k,done){var v=V,a=(v.base+k)*KP;
      if(v.L){var N=[];for(var i=0;i<rowsIn(k);i++)N.push(a+i+1);return done(v.L.slice(a,a+N.length),N);}
      webkit.messageHandlers.part.postMessage({g:v.g,k:v.base+k}).then(function(r){if(r)done(splitLines(hl1(r.t,v.lang)),r.n);});}
    function add(k){var v=V,s=document.createElement('div'),g=v.gut&&document.createElement('div'),nx=null;
      for(var j=k+1;j<v.n&&!nx;j++)nx=v.on[j];
      s.style.height=v.H[k]+'px';s.dataset.k=k;v.src.insertBefore(s,nx?nx.s:v.bp);
      if(g){g.className='g';g.style.height=v.H[k]+'px';v.gut.insertBefore(g,nx?nx.g:v.gbp);}
      v.on[k]={s:s,g:g};
      rows(k,function(L,N){if(V!==v||!s.isConnected)return;var o='',n=[];k=+s.dataset.k;   // the page may have moved on since
        for(var i=0;i<L.length;i++){o+='<div class="ln"'+(v.nums&&N[i]?' data-n="'+N[i]+'"':'')+'>'+(L[i]||' ')+'</div>';n.push(N[i]||' ');}
        s.innerHTML=o;s.style.height='';if(g){g.textContent=n.join('\\n');g.style.height='';}
        // Wrap: a part's height is known once laid out — one above the viewport moves the reading position back.
        var h=s.offsetHeight,d=h-v.H[k];if(d){var above=v.S[k+1]<=scrollY-topY();v.H[k]=h;sums();pads();if(above)scrollBy(0,d);}
        if(v.all)selAll(v.src);});}
    // The page moves d parts along the file: the parts still on it keep their place on screen.
    function shift(d){var v=V,old=v.S,on={},H=new Float64Array(v.n);v.base+=d;
      for(var j=0;j<v.n;j++)H[j]=j+d>=0&&j+d<v.n?v.H[j+d]:rowsIn(j)*v.lh;
      for(var k in v.on){var nk=k-d,p=v.on[k];if(nk>=0&&nk<v.n){on[nk]=p;p.s.dataset.k=nk;}else{p.s.remove();if(p.g)p.g.remove();}}
      if(v.keep!=null)v.keep-=d;v.on=on;v.H=H;sums();pads();scrollBy(0,d>0?-old[d]:v.S[-d]);place();}
    function place(){if(!V)return;V.raf=0;var y=scrollY-topY(),m=2*innerHeight,a=partAt(Math.max(0,y-m)),b=partAt(y+innerHeight+m);
      if(b>=V.n-1&&V.base+V.n<V.total)return shift(Math.min(V.total-V.base-V.n,V.n>>1));
      if(a<=0&&V.base>0)return shift(-Math.min(V.base,V.n>>1));
      // A drag selection keeps the part it started in: a row taken off the page would end it.
      if(V.keep!=null&&!getSelection().isCollapsed){a=Math.min(a,V.keep);b=Math.max(b,V.keep);}
      for(var k in V.on)if(k<a||k>b){V.on[k].s.remove();if(V.on[k].g)V.on[k].g.remove();delete V.on[k];}
      for(k=a;k<=b;k++)if(!V.on[k])add(k);
      pads();}
    addEventListener('scroll',function(){if(V&&!V.raf)V.raf=requestAnimationFrame(place);},{passive:true});
    addEventListener('resize',function(){if(V)place();});
    addEventListener('mousedown',function(e){if(!V)return;V.all=false;var p=e.target.closest&&e.target.closest('[data-k]');V.keep=p?+p.dataset.k:null;});
    function esc(s){return s.replace(/[&<>]/g,function(c){return c=='&'?'&amp;':c=='<'?'&lt;':'&gt;';});}
    function splitLines(h){var L=[],cur='',st=[],re=/(<span[^>]*>)|(<\\/span>)|([^<]+)/g,m;
    function nl(){for(var i=st.length-1;i>=0;i--)cur+='</span>';L.push(cur);cur='';for(var j=0;j<st.length;j++)cur+=st[j];}
    while((m=re.exec(h))){if(m[1]){st.push(m[1]);cur+=m[1];}else if(m[2]){st.pop();cur+='</span>';}
    else{var p=m[3].split('\\n');for(var k=0;k<p.length;k++){cur+=p[k];if(k<p.length-1)nl();}}}
    for(var i=st.length-1;i>=0;i--)cur+='</span>';L.push(cur);return L;}
    function show(cls,html){V=null;B.className=cls;R.innerHTML=html;window.scrollTo(0,0);}
    function hl(sel){R.querySelectorAll(sel).forEach(function(b){hljs.highlightElement(b);});}
    var T={
    wait:function(){show('','<div class="sp"></div>');},
    clear:function(){show('','');},
    // parts: a text read in parts (TextParts: g, rows, lines, widest) — else `text` is the whole of it, highlighted at once.
    code:function(text,lang,nums,wrap,parts){var v={lang:lang,nums:nums,on:{}},w=0;
    if(parts){v.g=parts.g;v.rows=parts.rows;v.lines=parts.lines;w=parts.widest;}
    else{if(text.slice(-1)=='\\n')text=text.slice(0,-1);v.text=text;v.L=splitLines(hl1(text,lang));v.rows=v.lines=v.L.length;
      text.split('\\n').forEach(function(l){w=Math.max(w,l.length+7*(l.split('\\t').length-1));});}
    show('code'+(wrap?' ww':''),'<div class="cv'+(nums?' num':'')+'" style="--nw:'+String(v.lines).length+'">'
    +(nums?'<div class="gut"><div></div><div></div></div>':'')+'<div class="src" id="lines"><div style="width:calc('+w+'ch + 36px)"></div><div></div></div></div>');
    v.src=document.getElementById('lines');v.tp=v.src.firstChild;v.bp=v.src.lastChild;v.gut=R.querySelector('.gut');
    if(v.gut){v.gtp=v.gut.firstChild;v.gbp=v.gut.lastChild;}
    v.lh=parseFloat(getComputedStyle(v.src).lineHeight);v.base=0;v.total=Math.ceil(v.rows/KP);
    v.n=Math.min(v.total,Math.floor(3e7/v.lh/KP));v.H=new Float64Array(v.n);V=v;
    for(var k=0;k<v.n;k++)v.H[k]=rowsIn(k)*v.lh;sums();place();},
    // Cmd+A / Cmd+C: the whole text, the parts off the page too — true: the app reads it from the file (TextParts).
    all:function(){if(V){V.all=true;selAll(V.src);}else selAll(document.getElementById('lines')||B);},
    copy:function(){return V&&V.all?(V.L?V.text:true):getSelection().toString();},
    // A word from the app over the page for a few seconds (a copy cut short) — on body, so a new file doesn't take it.
    note:function(t){var n=document.querySelector('.note');if(!n){n=document.createElement('div');n.className='note';B.appendChild(n);}
    n.textContent=t;clearTimeout(n.t);n.offsetWidth;n.classList.add('on');   // laid out first: it fades in from 0
    n.t=setTimeout(function(){n.classList.remove('on');},3200);},
    // Wrap toggled: heights change, the parts on the page measure again, the reading position stays.
    fit:function(){if(!V)return;var y=scrollY-topY(),k=partAt(Math.max(0,y)),f=(y-V.S[k])/V.H[k];
    for(var j=0;j<V.n;j++)V.H[j]=rowsIn(j)*V.lh;
    for(j in V.on)V.H[j]=V.on[j].s.offsetHeight;
    sums();pads();if(y>0)scrollTo(0,topY()+V.S[k]+f*V.H[k]);place();},
    md:function(text){show('','<div class="md">'+marked.parse(text,{breaks:true})+'</div>');hl('pre code');},
    nb:function(html){show('',html);R.querySelectorAll('.mdcell').forEach(function(c){var t=c.querySelector('.mdsrc');
    var d=document.createElement('div');d.className='md';d.innerHTML=marked.parse(t.value,{breaks:true});c.appendChild(d);t.remove();});
    hl('.code code');},
    doc:function(html){show('doc',html);}};
    """
    return htmlDoc(kPageCSS + kHLCSS + kSpinnerCSS + kMarkdownCSS + kNotebookCSS + code,
                   body: "<div id=\"root\"></div>", scripts: [kHLJS, kMarked, shell])
}

/// A code/text FILE → its text (or, past kMaxPreviewBytes, its parts) + hljs language for showCode + its line count for
/// the title. Minified JSON pretty-printed. nil: unreadable.
func codeSource(_ path: String, cancelled: () -> Bool = { false }) -> (text: String, parts: TextParts?, language: String, lines: Int)? {
    // No extension: the name says the language (Dockerfile, Makefile, .env) — for highlighting only, its content routed it.
    let name = (path as NSString).lastPathComponent.lowercased()
    let byName = fileExt(path).isEmpty ? kCodeLangByExt[name.hasPrefix(".") ? String(name.dropFirst()) : name] : nil
    let lang = codeLanguage(for: path) ?? byName ?? "plaintext"
    if fileByteSize(path) > kMaxPreviewBytes, let parts = TextParts(path, cancelled: cancelled) { return ("", parts, lang, parts.lines) }
    guard var raw = readTextPrefix(path, maxBytes: kMaxPreviewBytes) else { return nil }
    if lang == "json", let pretty = prettyJSON(raw) { raw = pretty }   // jsonc/json5/ndjson won't parse → as-is
    return (raw, nil, lang, lineCount(raw))
}

/// A text past kMaxPreviewBytes, indexed once: where each part of kPartRows rows starts. The page asks for a part as it
/// scrolls near it (TextWebHost) and holds only those; here only the index lives, the file itself mapped, not read.
final class TextParts: @unchecked Sendable {
    private let data: Data
    private let encoding: String.Encoding
    private var parts: [(start: Int, line: Int, mid: Bool)] = []   // mid: the part starts inside a line past kMaxRowBytes
    private(set) var rows = 0, lines = 0, widest = 0               // widest: the longest row's bytes, for the scroll width

    /// nil: superseded, or not a text whose line break is the byte 0x0A — UTF-16 is read as its first kMaxPreviewBytes.
    init?(_ path: String, cancelled: () -> Bool) {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path), options: .alwaysMapped),
              let enc = decodeText(data.prefix(kMaxPreviewBytes), cut: true)?.encoding,
              ![.utf16, .utf16LittleEndian, .utf16BigEndian].contains(enc) else { return nil }
        self.data = data; encoding = enc
        var gone = false
        data.withUnsafeBytes { p in
            forEachRow(p, (data.starts(with: [0xEF, 0xBB, 0xBF]) ? 3 : 0)..<p.count, mid: false) { s, e, mid in
                if rows % kPartRows == 0 { parts.append((s, mid ? lines : lines + 1, mid)) }
                rows += 1; widest = max(widest, e - s)
                if !mid { lines += 1 }
                if rows & 0xFFFF == 0, cancelled() { gone = true; return false }
                return true
            }
        }
        if gone { return nil }
    }

    /// Part k: its rows joined by \n, and each row's line number — 0 for a piece going on with the line above.
    func part(_ k: Int) -> (text: String, numbers: [Int])? {
        guard parts.indices.contains(k) else { return nil }
        let p = parts[k], end = k + 1 < parts.count ? parts[k + 1].start : data.count
        var texts: [String] = [], numbers: [Int] = [], line = p.mid ? p.line : p.line - 1
        data.withUnsafeBytes { b in
            forEachRow(b, p.start..<end, mid: p.mid) { s, e, mid in
                if !mid { line += 1 }
                numbers.append(mid ? 0 : line)
                texts.append(text(UnsafeRawBufferPointer(rebasing: b[s..<e])))
                return numbers.count < kPartRows
            }
        }
        return (texts.joined(separator: "\n"), numbers)
    }

    /// The whole text for Cmd+C, at most kMaxCopyBytes, cut at a line break; `cut`: what the copy left out, in words for
    /// the page's note — English, like the rest of the app, whatever the system's language.
    func copyText() -> (text: String, cut: String?) {
        var d = data.prefix(kMaxCopyBytes)
        guard d.count < data.count, let nl = d.lastIndex(of: 0x0A) else { return (d.withUnsafeBytes { text($0) }, nil) }
        d = d[..<nl]
        let copied = d.reduce(1) { $1 == 0x0A ? $0 + 1 : $0 }
        let mb = { (n: Int) in n < 1 << 30 ? "\(Int((Double(n) / Double(1 << 20)).rounded())) MB" : String(format: "%.1f GB", Double(n) / Double(1 << 30)) }
        let count = { (n: Int) in n.formatted(.number.locale(Locale(identifier: "en_US"))) }
        return (d.withUnsafeBytes { text($0) },
                "Copied the first \(mb(d.count)) of \(mb(data.count)) — lines 1–\(count(copied)) of \(count(lines))")
    }

    private func text(_ bytes: UnsafeRawBufferPointer) -> String {
        encoding == .utf8 ? String(decoding: bytes, as: UTF8.self)
            : String(bytes: bytes, encoding: encoding) ?? String(decoding: bytes, as: UTF8.self)
    }

    /// The rows of p[range], which starts at a row: each line without its break (nor a \r before it), a line past
    /// kMaxRowBytes in pieces — cut before a UTF-8 continuation byte. `mid`: the range starts on a piece. `body` false stops.
    private func forEachRow(_ p: UnsafeRawBufferPointer, _ range: Range<Int>, mid: Bool, _ body: (Int, Int, Bool) -> Bool) {
        guard let base = p.baseAddress else { return }
        var s = range.lowerBound, piece = mid
        while s < range.upperBound {
            let hit: UnsafeMutableRawPointer? = memchr(base + s, 0x0A, range.upperBound - s)
            let end = hit.map { base.distance(to: UnsafeRawPointer($0)) } ?? range.upperBound
            var ps = s
            repeat {
                var pe = end
                if pe - ps > kMaxRowBytes {
                    pe = ps + kMaxRowBytes
                    while encoding == .utf8, pe > ps + 1, p[pe] & 0xC0 == 0x80 { pe -= 1 }
                }
                if !body(ps, pe == end && pe > ps && p[pe - 1] == 0x0D ? pe - 1 : pe, piece) { return }
                piece = true; ps = pe
            } while ps < end
            piece = false
            s = end + 1
        }
    }
}

/// Lines as the code view numbers them (T.code drops one trailing newline): empty → 0, a last line without \n counts.
private func lineCount(_ text: String) -> Int {
    var n = 0
    for b in text.utf8 where b == 0x0A { n += 1 }
    return text.utf8.last.map { $0 == 0x0A ? n : n + 1 } ?? 0
}

// MARK: - TextWebHost — WKWebView render: our generated pages (code/text/md/ipynb and most documents via the shell
// above; pptx, fonts, svg and workbooks with sheet tabs as pages of their own) and local web pages. Difference from sbarex: our
// WKWebView allows user-select → text is COPYABLE.
//
// Our pages run only our own scripts, load nothing (htmlDoc's CSP) and can't navigate away. A local .html
// renders as in a browser — its scripts and the network on, read access scoped to its folder (WebKit's
// file-origin rules keep neighbouring files' bytes from its script) — in a non-persistent data store that
// is wiped before every page, so nothing a page stores outlives its preview.

final class TextWebHost: NSView, Zoomable, WKNavigationDelegate, WKScriptMessageHandlerWithReply {
    let web: WKWebView
    private var foreign = false          // a local web page is on screen — it loads anything, sends nothing, file:/about: only
    private var sealed = false           // the no-sending rule list is installed; a foreign page waits for it
    private var pendingPage: URL?
    private var shellNav: WKNavigation?
    private var shellReady = false
    private var shellCall: (js: String, args: [String: Any])?   // latest render waiting for the shell to load
    private var parts: TextParts?   // the big text on the code page, handed to it a part at a time (T.code)
    private var partsGen = 0        // which T.code a part request is for: one for a text since replaced gets nothing

    override init(frame: NSRect) {
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .nonPersistent()
        web = WKWebView(frame: frame, configuration: cfg)
        super.init(frame: frame)
        web.frame = bounds
        web.autoresizingMask = [.width, .height]
        web.setValue(false, forKey: "drawsBackground")   // no white flash
        // No appearance of its own: it inherits the system's, and prefers-color-scheme follows it, live.
        web.navigationDelegate = self
        addSubview(web)
        // A previewed page may load images/css/fonts/scripts — each load is itself a request out (docs/how-it-works.md: the limit) —
        // while the ways a script sends data are shut: fetch/XHR, WebSocket, sendBeacon/ping, popups; forms and links
        // can't leave file: (decidePolicyFor).
        let rules = #"[{"trigger":{"url-filter":".*","resource-type":["fetch","websocket","ping","popup"]},"action":{"type":"block"}}]"#
        WKContentRuleListStore.default().compileContentRuleList(forIdentifier: "no-sending", encodedContentRuleList: rules) { [weak self] list, error in
            guard let self, let list else { return log("no-sending rules failed: \(String(describing: error))") }
            self.web.configuration.userContentController.add(list)
            self.sealed = true
            if self.foreign, let url = self.pendingPage { self.loadWebpage(url) }
        }
        web.configuration.userContentController.addUserScript(unclip)
        web.configuration.userContentController.addUserScript(linkClicks)
        web.configuration.userContentController.addScriptMessageHandler(self, contentWorld: .page, name: "part")
        web.configuration.userContentController.addScriptMessageHandler(self, contentWorld: .defaultClient, name: "open")
    }
    required init?(coder: NSCoder) { fatalError() }

    /// "open": a web link clicked (linkClicks) goes to the default browser. "part": the code page asks for part k of its big
    /// text — nothing for a local web page (it may post that one) or a text since replaced.
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler: @escaping @MainActor @Sendable (Any?, String?) -> Void) {
        if message.name == "open" {
            if let url = webLink(message.body as? String) { NSWorkspace.shared.open(url) }
            return replyHandler(nil, nil)
        }
        guard !foreign, let parts, let body = message.body as? [String: Any], body["g"] as? Int == partsGen,
              let k = body["k"] as? Int else { return replyHandler(nil, nil) }
        DispatchQueue.global(qos: .userInitiated).async {
            let part = parts.part(k)
            DispatchQueue.main.async { replyHandler(part.map { ["t": $0.text, "n": $0.numbers] as [String: Any] }, nil) }
        }
    }

    // A saved web app keeps the width it was saved at under html{overflow:hidden}: wider than the panel, it was cut off
    // with no way to scroll. Unclip only an element that both hides and overflows; our own pages are about:, not file:.
    private let unclip = WKUserScript(source: """
        if (location.protocol === 'file:') {
          const unclip = () => { for (const e of [document.documentElement, document.body])
            if (e && e.scrollWidth > e.clientWidth + 1 && ['hidden', 'clip'].includes(getComputedStyle(e).overflowX))
              e.style.setProperty('overflow-x', 'auto', 'important') }
          addEventListener('load', unclip); setTimeout(unclip, 1500)
        }
        """, injectionTime: .atDocumentEnd, forMainFrameOnly: true)
    // The store is wiped before every page (loadWebpage), but the page before can still write on its way out (pagehide)
    // — after the wipe. The page we load starts with Web Storage cleared, before its scripts; its own links to sibling
    // pages keep theirs, as in a browser: installed for that one navigation (settle).
    // A click on a web link opens it in the default browser, as the page can't navigate (decidePolicyFor). Only a person's
    // click (isTrusted), heard from our isolated world: a page's script can't post here or fake one — that would be a way out.
    private let linkClicks = WKUserScript(source: """
        addEventListener('click', e => {
          const a = e.isTrusted && e.button === 0 && e.target.closest && e.target.closest('a[href]')
          if (a && /^https?:/i.test(a.href)) { e.preventDefault(); webkit.messageHandlers.open.postMessage(a.href) }
        }, true)
        """, injectionTime: .atDocumentEnd, forMainFrameOnly: false, in: .defaultClient)
    private let clearStorage = WKUserScript(source: "try { localStorage.clear(); sessionStorage.clear() } catch (e) {}",
                                            injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .defaultClient)
    private var freshPage: WKNavigation?   // the local page loading with clearStorage installed

    /// Toggle word-wrap live (no reload) — the title-bar checkbox flips the sticky codeWrapOn flag.
    func setCodeWrap(_ on: Bool) {
        web.evaluateJavaScript("document.body.classList.toggle('ww',\(on));if(!\(foreign))T.fit();")
    }

    /// Cmd+A: on our pages T.all — the code page's whole text, its parts off the page too; a local web page's from the
    /// isolated world.
    func selectAll() {
        guard foreign || !shellReady else { return run("T.all()", [:]) }
        web.evaluateJavaScript("""
          (function(){var el=document.getElementById('lines')||document.body;
          var r=document.createRange();r.selectNodeContents(el);
          var s=window.getSelection();s.removeAllRanges();s.addRange(r);})();
        """, in: nil, in: .defaultClient)
    }

    /// Cmd+C: the selection — on the shell from T.copy (after Cmd+A the whole text, a big one read from the file); elsewhere
    /// from the isolated world, so a foreign page's own JS can't patch getSelection to feed us something else.
    func copySelection(_ done: @escaping @MainActor @Sendable (String) -> Void) {
        guard !foreign, shellReady else {
            web.evaluateJavaScript("window.getSelection().toString()", in: nil, in: .defaultClient) { result in
                if case .success(let v) = result, let s = v as? String, !s.isEmpty { done(s) }
            }
            return
        }
        let parts = self.parts
        web.callAsyncJavaScript("return T.copy()", arguments: [:], in: nil, in: .page) { result in
            guard case .success(let v) = result else { return }
            if let s = v as? String { if !s.isEmpty { done(s) }; return }
            guard (v as? Bool) == true, let parts else { return }
            DispatchQueue.global(qos: .userInitiated).async {
                let copy = parts.copyText()
                DispatchQueue.main.async {
                    done(copy.text)
                    if let cut = copy.cut, self.parts === parts { self.run("T.note(t)", ["t": cut]) }
                }
            }
        }
    }

    /// Web page (.html/.htm) — render as-is, scripts and remote resources included, a script's ways to send data shut (init). User-select works.
    // Access to the file's DIRECTORY (not just the file) — otherwise relative css/js/img won't load.
    func loadWebpage(_ url: URL) {
        leaveShell(foreign: true)
        pendingPage = url
        guard sealed else { return }   // never load before sending is blocked
        // The page loads once the wipe is done (the wipe is async), and only if it's still the one wanted.
        web.configuration.websiteDataStore.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(),
                                                      modifiedSince: .distantPast) { [weak self] in
            guard let self, self.foreign, self.pendingPage == url else { return }
            self.pendingPage = nil
            if self.freshPage == nil { self.web.configuration.userContentController.addUserScript(self.clearStorage) }
            self.freshPage = self.web.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
        }
    }

    /// Ready HTML (csv / xlsx grid / pptx slides / archive / font / svg / icons) — selectable, a whole document built
    /// off-main: into the shell while it is up, unless htmlDoc wants a page of its own (kOwnPage). With no shell up it
    /// gets its own page too: loading the shell for it would cost more than the document.
    func loadHTML(_ html: String) {
        if shellUp, !html.hasPrefix(kOwnPage) { shell("T.doc(html)", ["html": html]) } else { page(html) }
    }

    /// Placeholder while a document parses off-main (replaces the old file so it isn't shown while the new
    /// one builds) — a spinner that fades in after a short delay, so fast files don't flash it, and a
    /// heavy file reads as "working" instead of a blank square. CSS-only. Inside the shell when it is up; a page of
    /// its own otherwise, not a shell load the document may not use. Shell kinds use wait().
    func loading() {
        if shellUp { wait() } else { page(htmlDoc(kPageCSS + kSpinnerCSS, body: "<div class=\"sp\"></div>")) }
    }

    /// The same spinner inside the shell — empties the previous file at once, without a navigation.
    func wait() { shell("T.wait()") }
    func showCode(_ text: String, parts: TextParts? = nil, language: String, lineNumbers: Bool) {
        partsGen += 1
        let p: Any = parts.map { ["g": partsGen, "rows": $0.rows, "lines": $0.lines, "widest": $0.widest] } ?? NSNull()
        shell("T.code(text,lang,nums,wrap,parts)", ["text": text, "lang": language, "nums": lineNumbers, "wrap": codeWrapOn, "parts": p])
        self.parts = parts
    }
    func showMarkdown(_ text: String) { shell("T.md(text)", ["text": text]) }
    func showNotebook(_ html: String) { shell("T.nb(html)", ["html": html]) }

    /// Unload the page off-screen: one left in the hidden view kept WebKit's display link spinning (18 GB
    /// after weeks). Leaves an empty shell (no content, no animation) that the next code/md file reuses: loaded here,
    /// off screen, so that file doesn't wait for it.
    func clear() { shell("T.clear()") }

    private var shellUp: Bool { shellReady || shellNav != nil }   // loaded, or loading

    /// Run a shell call now, or (re)load the shell and run the LATEST call once it has loaded.
    private func shell(_ js: String, _ args: [String: Any] = [:]) {
        setForeign(false); parts = nil
        if shellReady { run(js, args); return }
        shellCall = (js, args)
        if shellNav == nil { shellNav = web.loadHTMLString(shellHTML(), baseURL: nil) }
    }

    /// A whole document of our own, in place of the shell.
    private func page(_ html: String) {
        leaveShell(foreign: false)
        web.loadHTMLString(html, baseURL: nil)
    }

    private func run(_ js: String, _ args: [String: Any]) {
        web.callAsyncJavaScript(js, arguments: args, in: nil, in: .page) { result in
            if case .failure(let e) = result { log("shell \(js) failed: \(e)") }
        }
    }

    /// A page of its own replaces the shell: forget it (and any render queued for it) before loading.
    private func leaveShell(foreign: Bool) {
        setForeign(foreign)
        shellReady = false; shellNav = nil; shellCall = nil; pendingPage = nil; parts = nil
    }

    /// Every document switch, shell or not: zoom back to 1, and a browser's canvas under a local web page only (one with
    /// no background of its own would draw its black text on the panel, dark in Dark Mode) — ours keep the panel's, no white flash.
    private func setForeign(_ on: Bool) {
        web.pageZoom = 1
        if on != foreign { foreign = on; web.setValue(on, forKey: "drawsBackground") }
    }

    /// The fresh page's document exists, or its load failed: clearStorage has done its one run.
    private func settle(_ navigation: WKNavigation?) {
        guard let fresh = freshPage, navigation === fresh else { return }
        freshPage = nil
        web.configuration.userContentController.removeAllUserScripts()
        web.configuration.userContentController.addUserScript(unclip)
        web.configuration.userContentController.addUserScript(linkClicks)
    }
    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) { settle(navigation) }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard navigation === shellNav else { return }
        shellNav = nil; shellReady = true
        if let c = shellCall { shellCall = nil; run(c.js, c.args) }
    }

    // The web process can be killed under memory pressure and a load can fail — the shell is gone then, load it again.
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { shellReady = false; shellNav = nil }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        if navigation === shellNav { shellNav = nil }
        settle(navigation)
    }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        if navigation === shellNav { shellNav = nil }
        settle(navigation)
    }

    /// Our pages only ever load about:blank (+ #anchors) — a link in a previewed file navigates nowhere (a web link a
    /// person clicks opens in the browser: linkClicks), not even a relative one, which resolves to about:/name and would
    /// blank the preview. A local web page stays local (file:). The handler's exact SDK type (@MainActor @Sendable): under
    /// strict concurrency a plain closure type is only a "near match", the method stops being the delegate's and links
    /// navigate again.
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
        let url = action.request.url, scheme = url?.scheme
        decisionHandler(url?.absoluteString.hasPrefix("about:blank") == true || (foreign && scheme == "file") ? .allow : .cancel)
    }

    func zoomBy(_ delta: CGFloat) { web.pageZoom = max(0.5, min(5, web.pageZoom * (1 + delta))) }
    func zoomReset() { web.pageZoom = 1 }
    func resetsZoomOnDoubleClick(_ e: NSEvent) -> Bool { false }
}

/// Borderless icon button (like the toolbar of native Quick Look).
@MainActor func borderlessButton(_ image: NSImage, target: AnyObject?, action: Selector, tip: String) -> NSButton {
    let b = NSButton(image: image, target: target, action: action)
    b.isBordered = false; b.imageScaling = .scaleProportionallyDown; b.toolTip = tip
    return b
}

/// Borderless, secondary-tinted SF Symbol button — shared by the toolbar and the provenance strip.
@MainActor func symbolButton(_ symbol: String, pointSize: CGFloat, target: AnyObject?, action: Selector, tip: String) -> NSButton {
    let img = NSImage(systemSymbolName: symbol, accessibilityDescription: tip)?
        .withSymbolConfiguration(.init(pointSize: pointSize, weight: .regular)) ?? NSImage()
    let b = borderlessButton(img, target: target, action: action, tip: tip)
    b.contentTintColor = .secondaryLabelColor
    return b
}

// MARK: - PreviewToolbar (Open with… + Export + Rotate — like native QL)

@MainActor final class PreviewToolbar: NSObject {
    let view: NSStackView
    private var sourcePath = ""
    private var rotateButton: NSButton?
    private var wrapButton: NSButton?

    override init() {
        view = NSStackView(frame: NSRect(x: 0, y: 0, width: 120, height: 28))
        view.orientation = .horizontal
        view.spacing = 10
        view.edgeInsets = NSEdgeInsets(top: 0, left: 6, bottom: 0, right: 11)
        view.setHuggingPriority(.required, for: .horizontal)   // shrinks to fit content
        super.init()
    }

    /// accessory width = content width → the icon block is pushed to the right edge
    /// of the titlebar (otherwise a wide frame left-aligns them to the middle).
    private func fitWidth() { view.frame.size.width = view.fittingSize.width }

    func clear() {
        view.arrangedSubviews.forEach { $0.removeFromSuperview() }
        rotateButton = nil; wrapButton = nil
        fitWidth()
    }

    func configure(sourcePath: String, kind: HostKind) {
        self.sourcePath = sourcePath
        clear()
        let src = URL(fileURLWithPath: sourcePath)

        // Open with <application> — the app's icon, sized to match SF Symbols.
        if let app = NSWorkspace.shared.urlForApplication(toOpen: src) {
            let icon = NSWorkspace.shared.icon(forFile: app.path)
            icon.size = NSSize(width: 17, height: 17)
            var name = FileManager.default.displayName(atPath: app.path)
            if (name as NSString).pathExtension == "app" { name = (name as NSString).deletingPathExtension }
            view.addArrangedSubview(borderlessButton(icon, target: self, action: #selector(openWith), tip: "Open in \(name)"))
        }

        view.addArrangedSubview(symbolButton("square.and.arrow.up", pointSize: 14, target: self, action: #selector(exportMenu(_:)), tip: "Copy / share"))

        // Word-wrap checkbox for anything rendered as code in the shell (code/text/JSON and plist/provisioning —
        // gate on the capability, not just .text). A labelled checkbox so the "Wrap" affordance is obvious.
        if kind == .text || kind == .plist {
            let cb = NSButton(checkboxWithTitle: "Wrap", target: self, action: #selector(wrapTapped))
            cb.font = .systemFont(ofSize: 12)
            cb.state = codeWrapOn ? .on : .off
            wrapButton = cb
            view.addArrangedSubview(cb)
        }

        // Rotate: images and PDFs — immediately; video — once the async probe of the video track completes
        // (FloatingPreview calls setRotateVisible). Pure audio — nothing to rotate.
        if kind == .image || kind == .pdf { setRotateVisible(true) }
        fitWidth()
    }

    /// The Rotate button is up: an image, a PDF, or a video once its track is probed — what the rotate gesture may turn too.
    var rotates: Bool { rotateButton != nil }

    /// Reflect the wrap state on the checkbox.
    func setWrapActive(_ on: Bool) { wrapButton?.state = on ? .on : .off }
    @objc private func wrapTapped() { FloatingPreview.shared.toggleCodeWrap() }

    /// Rotate button (rightmost) — added/removed idempotently.
    func setRotateVisible(_ show: Bool) {
        if show {
            guard rotateButton == nil else { return }
            let b = symbolButton("rotate.left", pointSize: 14, target: self, action: #selector(rotateTapped), tip: "Rotate")
            rotateButton = b
            view.addArrangedSubview(b)
        } else {
            rotateButton?.removeFromSuperview()
            rotateButton = nil
        }
        fitWidth()
    }

    /// Lit: a scan's text was read sideways or upside down — a click sets it upright (FloatingPreview.rotateFromButton).
    func setRotateLit(_ on: Bool) {
        rotateButton?.contentTintColor = on ? .controlAccentColor : .secondaryLabelColor
        rotateButton?.toolTip = on ? "Turn upright" : "Rotate"
    }

    @objc private func rotateTapped() {
        FloatingPreview.shared.rotateFromButton(clockwise: NSEvent.modifierFlags.contains(.option))
    }

    @objc private func openWith() {
        NSWorkspace.shared.open(URL(fileURLWithPath: sourcePath))   // default application, without activating us
    }

    // The native NSSharingServicePicker only picks up registered share extensions
    // (Apple + a few rare ones) — Telegram/terminal can't be added there. Our own menu of useful actions:
    // copy the file (pasted into Telegram as an attachment) / path (into the terminal) / Telegram.
    private lazy var telegramURL: URL? = ["com.tdesktop.Telegram", "ru.keepcoder.Telegram", "org.telegram.desktop"]
        .lazy.compactMap { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }.first

    @objc private func exportMenu(_ sender: NSButton) {
        let menu = NSMenu()
        menu.addItem(withTitle: "Copy file", action: #selector(copyFile), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Copy path", action: #selector(copyPath), keyEquivalent: "").target = self
        if telegramURL != nil {
            menu.addItem(.separator())
            menu.addItem(withTitle: "Open in Telegram", action: #selector(sendTelegram), keyEquivalent: "").target = self
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height + 4), in: sender)
    }

    /// File on the pasteboard — pasting into Telegram/Finder/Mail attaches the file itself.
    @objc private func copyFile() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects([URL(fileURLWithPath: sourcePath) as NSURL])
    }
    /// POSIX path as a string — paste into the terminal/anywhere.
    @objc private func copyPath() { copyToPasteboard(sourcePath) }
    /// Copy the file and bring up Telegram — paste Cmd+V into the chat (there's no native attachment API).
    @objc private func sendTelegram() {
        copyFile()
        if let tg = telegramURL {
            NSWorkspace.shared.openApplication(at: tg, configuration: NSWorkspace.OpenConfiguration())
        }
    }
}

