import Cocoa
import ImageIO

// MARK: - System theme → CSS + shared HTML helpers for WKWebView hosts

// macOS system colors, light and dark — inherit the Mac, single source for all HTML hosts
// (matches PDFView.windowBackgroundColor). Resolve once on main (see bootstrap).
// A page shows the palette of its web view's appearance (prefers-color-scheme), which follows the system's,
// live: on a switch WebKit restyles what is on screen — the long-lived code shell too.
func cssColor(_ c: NSColor) -> String {
    guard let s = c.usingColorSpace(.sRGB) else { return "#ffffff" }
    let r = Int((s.redComponent * 255).rounded()), g = Int((s.greenComponent * 255).rounded())
    let b = Int((s.blueComponent * 255).rounded()), a = s.alphaComponent
    return a < 0.99 ? String(format: "rgba(%d,%d,%d,%.2f)", r, g, b, a)
                    : String(format: "#%02X%02X%02X", r, g, b)
}

/// CSS custom properties with a light and a dark value; the media query picks the one the web view shows.
private func schemeVars(light: String, dark: String) -> String {
    ":root{\(light)}@media (prefers-color-scheme:dark){:root{\(dark)}}"
}

/// The system palette under one appearance, as custom properties. --elevated (headers, gutter, code blocks) is the
/// tertiary fill laid over the background, opaque so a sticky header hides what scrolls under it — not
/// underPageBackgroundColor: in light that is Preview's mid-grey. --fill…--fill4 are the system fills: zebra rows, hover.
private func systemPalette(_ name: NSAppearance.Name) -> String {
    var css = ""
    NSAppearance(named: name)?.performAsCurrentDrawingAppearance {
        guard let bg = NSColor.windowBackgroundColor.usingColorSpace(.sRGB),
              let lift = NSColor.tertiarySystemFill.usingColorSpace(.sRGB) else { return }
        let a = lift.alphaComponent
        let elevated = NSColor(srgbRed: bg.redComponent + (lift.redComponent - bg.redComponent) * a,
                               green: bg.greenComponent + (lift.greenComponent - bg.greenComponent) * a,
                               blue: bg.blueComponent + (lift.blueComponent - bg.blueComponent) * a, alpha: 1)
        let vars: [(String, NSColor)] = [
            ("bg", bg), ("elevated", elevated), ("fg", .labelColor), ("fg2", .secondaryLabelColor),
            ("border", .separatorColor), ("link", .linkColor), ("sel", .selectedTextBackgroundColor), ("red", .systemRed),
            ("fill", .systemFill), ("fill2", .secondarySystemFill), ("fill3", .tertiarySystemFill), ("fill4", .quaternarySystemFill),
        ]
        css = vars.map { "--\($0.0):\(cssColor($0.1))" }.joined(separator: ";")
    }
    return css
}

/// Both palettes; color-scheme lets WebKit's own parts (scrollbars, form controls) follow the same appearance.
let kPaletteCSS = ":root{color-scheme:light dark}" + schemeVars(light: systemPalette(.aqua), dark: systemPalette(.darkAqua))

// Font stacks: system (ui-monospace = SF Mono), one place instead of repeating per host.
let kSansFont = "-apple-system,sans-serif"
let kMonoFont = "ui-monospace,'SF Mono',Menlo,monospace"

// System palette + selectability + system selection color — base for all HTML hosts.
let kPageCSS = kPaletteCSS + "html,body{margin:0;background:var(--bg);color:var(--fg)}"
    + "body{-webkit-user-select:text;user-select:text}::selection{background:var(--sel)}"

func htmlEscape(_ s: String) -> String {
    guard s.rangeOfCharacter(from: kHTMLSpecials) != nil else { return s }   // fast path: nothing to escape
    var out = ""; out.reserveCapacity(s.count + 16)   // one pass instead of three full-string rewrites
    for ch in s.unicodeScalars {
        switch ch {
        case "&": out += "&amp;"
        case "<": out += "&lt;"
        case ">": out += "&gt;"
        default:  out.unicodeScalars.append(ch)
        }
    }
    return out
}

/// `data:<mime>;base64,…` URI for embedding a font/image inline (no file access needed).
func dataURI(_ mime: String, _ data: Data) -> String { "data:\(mime);base64," + data.base64EncodedString() }

let kHTMLSpecials = CharacterSet(charactersIn: "&<>")
/// Value for an HTML attribute (title=…): escape special chars + the quote.
func escAttr(_ s: String) -> String {
    htmlEscape(s).replacingOccurrences(of: "\"", with: "&quot;")
}

/// One grid row's cells, csv and xlsx/xls alike: `count` columns (at most kMaxGridCols), `value` per column.
/// title= (the full text as a tooltip) only on long cells — short ones never clip, and it halves the HTML.
func gridCells(_ count: Int, _ tag: String = "td", _ value: (Int) -> String) -> String {
    var h = ""
    for c in 0..<min(count, kMaxGridCols) {
        let v = value(c)
        h += v.utf8.count > 40 ? "<\(tag) title=\"\(escAttr(v))\">\(htmlEscape(v))</\(tag)>" : "<\(tag)>\(htmlEscape(v))</\(tag)>"
    }
    return h
}

/// Shared grid styling for tabular hosts (csv/tsv + xlsx): sticky header, borders, ellipsis, zebra.
func gridCSS() -> String { """
html,body{font:13px/1.45 \(kSansFont)}
table{border-collapse:collapse;width:max-content;margin:0 0 18px}
th,td{border:1px solid var(--border);padding:5px 10px;max-width:460px;
  overflow:hidden;text-overflow:ellipsis;white-space:nowrap;vertical-align:top;text-align:left}
thead th{position:sticky;top:0;background:var(--elevated);font-weight:600;z-index:1}
tbody tr:nth-child(even){background:var(--fill4)}
tbody tr:hover{background:var(--fill3)}
td.rownum,th.corner{background:var(--elevated);color:var(--fg2);font-weight:600;text-align:right;
  max-width:none;-webkit-user-select:none;user-select:none}
/* row numbers: the grid's own (hidden) column holds their width and every row's height; ONE sticky
   overlay table of the same cells, stacked in the same grid area, shows them — not a sticky cell per row */
.sheet{display:grid;width:max-content}.sheet>table{grid-area:1/1}
.grid td.rownum,.grid th.corner{visibility:hidden}
table.rn{position:sticky;left:0;z-index:2;align-self:start;margin:0}
table.rn th.corner{z-index:3}
/* xlsx multi-sheet: scroll area + Excel-style bottom tab bar (csv has no .panes → unaffected) */
.panes{position:absolute;inset:0;overflow:auto;padding:12px}
.panes:has(+ .tabs){bottom:33px}
.pane{display:none}.pane.on{display:block}
.tabs{position:fixed;left:0;right:0;bottom:0;height:33px;display:flex;overflow-x:auto;
  background:var(--elevated);border-top:1px solid var(--border);z-index:5}
.tabs .tab{flex:0 0 auto;max-width:200px;overflow:hidden;text-overflow:ellipsis;white-space:nowrap;
  border:none;border-right:1px solid var(--border);background:transparent;color:var(--fg2);
  font:12px/1 \(kSansFont);padding:0 14px;cursor:pointer}
.tabs .tab:hover{background:var(--fill3);color:var(--fg)}
.tabs .tab.on{background:var(--bg);color:var(--fg);box-shadow:inset 0 2px 0 var(--link)}
"""
}

/// DOCTYPE/head/body wrapper around css+body+our scripts. The CSP lets only `scripts` run (fresh
/// nonce per document), so markup or handlers that file content smuggles into `body` stay dead,
/// and nothing loads from anywhere but inline data: — no network, no file reads.
/// TextWebHost.loadHTML may show it inside the code shell; with `ownPage` or scripts it starts with kOwnPage and never
/// does — the shell couldn't take back what scripts leave (pptx's resize listener and observer hold every slide).
func htmlDoc(_ css: String, body: String, scripts: [String] = [], ownPage: Bool = false) -> String {
    let nonce = UUID().uuidString
    let csp = "default-src 'none'; script-src 'nonce-\(nonce)'; style-src 'unsafe-inline'; "
        + "img-src data:; font-src data:; form-action 'none'; base-uri 'none'"
    return (ownPage || !scripts.isEmpty ? kOwnPage : "<!DOCTYPE html><html>") + "<head><meta charset=\"utf-8\">"
        + "<meta http-equiv=\"Content-Security-Policy\" content=\"\(csp)\">"
        + "<meta http-equiv=\"x-dns-prefetch-control\" content=\"off\"><style>\(css)</style></head><body>\(body)"
        + scripts.map { "<script nonce=\"\(nonce)\">\($0)</script>" }.joined() + "</body></html>"
}
let kOwnPage = "<!DOCTYPE html><html data-page>"   // the start of a document loaded as a page of its own

// Bundled JS assets (the app's Resources, kAssetsDir) — read once, inlined into TextWebHost's page shell.
// Self-contained: no external apps (highlight.js — highlighting, marked — md rendering).
let kHLJS   = (try? String(contentsOfFile: "\(kAssetsDir)/highlight.min.js", encoding: .utf8)) ?? ""
let kMarked = (try? String(contentsOfFile: "\(kAssetsDir)/marked.min.js", encoding: .utf8)) ?? ""

// highlight.js "GitHub" (light) and "GitHub Dark" — token colors ONLY, inlined (were bundled 1-line CSS). The
// themes' own page background/layout are dropped: our hosts force `background:transparent` and set their own
// padding, and page chrome comes from the macOS system palette (kPaletteCSS). Only the syntax palette isn't
// derivable. Both themes color the same token groups, so one set of rules reads the scheme's custom properties.
let kHLCSS = schemeVars(
    light: "--hl:#24292e;--hl-kw:#d73a49;--hl-title:#6f42c1;--hl-const:#005cc5;--hl-str:#032f62;--hl-var:#e36209;--hl-cmt:#6a737d;"
        + "--hl-tag:#22863a;--hl-head:#005cc5;--hl-list:#735c0f;--hl-ins:#22863a;--hl-ins-bg:#f0fff4;--hl-del:#b31d28;--hl-del-bg:#ffeef0",
    dark: "--hl:#c9d1d9;--hl-kw:#ff7b72;--hl-title:#d2a8ff;--hl-const:#79c0ff;--hl-str:#a5d6ff;--hl-var:#ffa657;--hl-cmt:#8b949e;"
        + "--hl-tag:#7ee787;--hl-head:#1f6feb;--hl-list:#f2cc60;--hl-ins:#aff5b4;--hl-ins-bg:#033a16;--hl-del:#ffdcd7;--hl-del-bg:#67060c")
    + ".hljs{color:var(--hl)}.hljs-doctag,.hljs-keyword,.hljs-meta .hljs-keyword,.hljs-template-tag,.hljs-template-variable,.hljs-type,.hljs-variable.language_{color:var(--hl-kw)}.hljs-title,.hljs-title.class_,.hljs-title.class_.inherited__,.hljs-title.function_{color:var(--hl-title)}.hljs-attr,.hljs-attribute,.hljs-literal,.hljs-meta,.hljs-number,.hljs-operator,.hljs-selector-attr,.hljs-selector-class,.hljs-selector-id,.hljs-variable{color:var(--hl-const)}.hljs-meta .hljs-string,.hljs-regexp,.hljs-string{color:var(--hl-str)}.hljs-built_in,.hljs-symbol{color:var(--hl-var)}.hljs-code,.hljs-comment,.hljs-formula{color:var(--hl-cmt)}.hljs-name,.hljs-quote,.hljs-selector-pseudo,.hljs-selector-tag{color:var(--hl-tag)}.hljs-subst{color:var(--hl)}.hljs-section{color:var(--hl-head);font-weight:700}.hljs-bullet{color:var(--hl-list)}.hljs-emphasis{color:var(--hl);font-style:italic}.hljs-strong{color:var(--hl);font-weight:700}.hljs-addition{color:var(--hl-ins);background-color:var(--hl-ins-bg)}.hljs-deletion{color:var(--hl-del);background-color:var(--hl-del-bg)}"

/// The distinct pixel sizes stored in an icon file (.ico/.icns/.cur), smallest first: index of the image and its side.
/// A size stored twice (icns: 32×32 is both icon_32x32 and icon_16x16@2x) counts once.
func iconSizes(_ path: String) -> [(index: Int, width: Int, height: Int)] {
    guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil) else { return [] }
    var seen = Set<String>(), out: [(index: Int, width: Int, height: Int)] = []
    for i in 0..<min(CGImageSourceGetCount(src), 64) {
        guard let p = CGImageSourceCopyPropertiesAtIndex(src, i, nil) as? [CFString: Any],
              let w = p[kCGImagePropertyPixelWidth] as? Int, let h = p[kCGImagePropertyPixelHeight] as? Int,
              seen.insert("\(w)x\(h)").inserted else { continue }
        out.append((i, w, h))
    }
    return out.sorted { $0.width * $0.height < $1.width * $1.height }
}

/// Every size of an icon file side by side, each labelled with its pixels: is there a 16×16 for the browser tab, does
/// the small one hold up. Shown one image pixel to one point, pixelated — no smoothing hides a blurry small size.
/// Sizes past 256 are named, not drawn: fitted to 256 pt they'd look the same as 256×256 (a file with nothing smaller
/// draws its smallest). A checkerboard shows the transparency.
func iconSizesHTML(_ path: String) -> (html: String, count: Int)? {
    let sizes = iconSizes(path)
    guard sizes.count > 1, let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil) else { return nil }
    let fits = sizes.filter { max($0.width, $0.height) <= 256 }
    let drawn = fits.isEmpty ? [sizes[0]] : fits
    var cells = ""
    for s in drawn {
        guard let img = CGImageSourceCreateImageAtIndex(src, s.index, nil),
              let png = NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:]) else { continue }
        let k = min(1, 256 / Double(max(s.width, s.height)))
        let w = (Double(s.width) * k).rounded(), h = (Double(s.height) * k).rounded()
        cells += "<figure><img src=\"\(dataURI("image/png", png))\" style=\"width:\(Int(w))px;height:\(Int(h))px\(k == 1 ? ";image-rendering:pixelated" : "")\">"
            + "<figcaption>\(s.width)×\(s.height)</figcaption></figure>"
    }
    let named = sizes.filter { s in !drawn.contains { $0.index == s.index } }
    if !named.isEmpty {
        cells += "<p>Also in the file: " + named.map { "\($0.width)×\($0.height)" }.joined(separator: " · ") + "</p>"
    }
    let css = kPageCSS + """
    body{padding:28px 32px;display:flex;flex-wrap:wrap;align-items:flex-end;gap:28px 36px}
    figure{margin:0;display:flex;flex-direction:column;align-items:center;gap:10px}
    img{background:repeating-conic-gradient(var(--fill) 0 25%,var(--fill3) 0 50%) 0 0/8px 8px}
    figcaption,p{font:12px/1 \(kSansFont);color:var(--fg2);font-variant-numeric:tabular-nums}
    p{flex-basis:100%;margin:0}
    """
    return (htmlDoc(css, body: cells), sizes.count)
}

/// An SVG as an image in WebKit — fitted to the panel, on the panel's background. As an <img> it can't run a script or
/// load anything. nil = too big or unreadable → native Quick Look. A page of its own: the document that showed an SVG
/// keeps its rendering after the image is gone — in the code shell a 20 MB one kept 1.3 GB.
func svgPageHTML(_ path: String) -> String? {
    guard let data = fileData(path, max: kMaxSvgBytes) else { return nil }
    let css = kPageCSS + "html,body{height:100%}body{display:flex;align-items:center;justify-content:center;box-sizing:border-box;padding:16px}"
        + "img{width:100%;height:100%;object-fit:contain}"
    return htmlDoc(css, body: "<img src=\"\(dataURI("image/svg+xml", data))\">", ownPage: true)
}
