import Cocoa
import ImageIO

// MARK: - System theme → CSS + shared HTML helpers for WKWebView hosts

// macOS system colors (dark theme) — inherit the Mac, single source for all HTML hosts
// (matches PDFView.windowBackgroundColor). Resolve once on main (see bootstrap).
// Dark only for now — the panel forces .darkAqua regardless of the system theme.
func cssColor(_ c: NSColor) -> String {
    guard let s = c.usingColorSpace(.sRGB) else { return "#ffffff" }
    let r = Int((s.redComponent * 255).rounded()), g = Int((s.greenComponent * 255).rounded())
    let b = Int((s.blueComponent * 255).rounded()), a = s.alphaComponent
    return a < 0.99 ? String(format: "rgba(%d,%d,%d,%.2f)", r, g, b, a)
                    : String(format: "#%02X%02X%02X", r, g, b)
}

let kTheme: (bg: String, elevated: String, fg: String, fg2: String, border: String, link: String, sel: String) = {
    var t = (bg: "#1e1e1e", elevated: "#282828", fg: "#ffffff", fg2: "rgba(255,255,255,0.55)",
             border: "rgba(255,255,255,0.10)", link: "#419cff", sel: "#3f638b")
    if let dark = NSAppearance(named: .darkAqua) {
        dark.performAsCurrentDrawingAppearance {
            t.bg = cssColor(.windowBackgroundColor); t.elevated = cssColor(.underPageBackgroundColor)
            t.fg = cssColor(.labelColor); t.fg2 = cssColor(.secondaryLabelColor)
            t.border = cssColor(.separatorColor); t.link = cssColor(.linkColor)
            t.sel = cssColor(.selectedTextBackgroundColor)
        }
    }
    return t
}()

// Font stacks: system (ui-monospace = SF Mono), one place instead of repeating per host.
let kSansFont = "-apple-system,sans-serif"
let kMonoFont = "ui-monospace,'SF Mono',Menlo,monospace"

// System dark palette + selectability + system selection color — base for all HTML hosts.
let kDarkCSS = "html,body{margin:0;background:\(kTheme.bg);color:\(kTheme.fg)}"
    + "body{-webkit-user-select:text;user-select:text}::selection{background:\(kTheme.sel)}"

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
th,td{border:1px solid \(kTheme.border);padding:5px 10px;max-width:460px;
  overflow:hidden;text-overflow:ellipsis;white-space:nowrap;vertical-align:top;text-align:left}
thead th{position:sticky;top:0;background:\(kTheme.elevated);font-weight:600;z-index:1}
tbody tr:nth-child(even){background:rgba(255,255,255,0.03)}
tbody tr:hover{background:rgba(255,255,255,0.06)}
td.rownum,th.corner{background:\(kTheme.elevated);color:\(kTheme.fg2);font-weight:600;text-align:right;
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
  background:\(kTheme.elevated);border-top:1px solid \(kTheme.border);z-index:5}
.tabs .tab{flex:0 0 auto;max-width:200px;overflow:hidden;text-overflow:ellipsis;white-space:nowrap;
  border:none;border-right:1px solid \(kTheme.border);background:transparent;color:\(kTheme.fg2);
  font:12px/1 \(kSansFont);padding:0 14px;cursor:pointer}
.tabs .tab:hover{background:rgba(255,255,255,0.05);color:\(kTheme.fg)}
.tabs .tab.on{background:\(kTheme.bg);color:\(kTheme.fg);box-shadow:inset 0 2px 0 \(kTheme.link)}
"""
}

/// DOCTYPE/head/body wrapper around css+body+our scripts. The CSP lets only `scripts` run (fresh
/// nonce per document), so markup or handlers that file content smuggles into `body` stay dead,
/// and nothing loads from anywhere but inline data: — no network, no file reads.
func htmlDoc(_ css: String, body: String, scripts: [String] = []) -> String {
    let nonce = UUID().uuidString
    let csp = "default-src 'none'; script-src 'nonce-\(nonce)'; style-src 'unsafe-inline'; "
        + "img-src data:; font-src data:; form-action 'none'; base-uri 'none'"
    return "<!DOCTYPE html><html><head><meta charset=\"utf-8\">"
        + "<meta http-equiv=\"Content-Security-Policy\" content=\"\(csp)\">"
        + "<meta http-equiv=\"x-dns-prefetch-control\" content=\"off\"><style>\(css)</style></head><body>\(body)"
        + scripts.map { "<script nonce=\"\(nonce)\">\($0)</script>" }.joined() + "</body></html>"
}

// Bundled JS assets (the app's Resources, kAssetsDir) — read once, inlined into TextWebHost's page shell.
// Self-contained: no external apps (highlight.js — highlighting, marked — md rendering).
let kHLJS   = (try? String(contentsOfFile: "\(kAssetsDir)/highlight.min.js", encoding: .utf8)) ?? ""
let kMarked = (try? String(contentsOfFile: "\(kAssetsDir)/marked.min.js", encoding: .utf8)) ?? ""

// highlight.js "GitHub Dark" — token colors ONLY, inlined (was a bundled 1-line CSS). The theme's own
// page background/layout are dropped: our hosts force `background:transparent` and set their own padding,
// and page chrome comes from the macOS system theme (kTheme). Only the syntax palette isn't derivable.
let kHLCSS = ".hljs{color:#c9d1d9}.hljs-doctag,.hljs-keyword,.hljs-meta .hljs-keyword,.hljs-template-tag,.hljs-template-variable,.hljs-type,.hljs-variable.language_{color:#ff7b72}.hljs-title,.hljs-title.class_,.hljs-title.class_.inherited__,.hljs-title.function_{color:#d2a8ff}.hljs-attr,.hljs-attribute,.hljs-literal,.hljs-meta,.hljs-number,.hljs-operator,.hljs-selector-attr,.hljs-selector-class,.hljs-selector-id,.hljs-variable{color:#79c0ff}.hljs-meta .hljs-string,.hljs-regexp,.hljs-string{color:#a5d6ff}.hljs-built_in,.hljs-symbol{color:#ffa657}.hljs-code,.hljs-comment,.hljs-formula{color:#8b949e}.hljs-name,.hljs-quote,.hljs-selector-pseudo,.hljs-selector-tag{color:#7ee787}.hljs-subst{color:#c9d1d9}.hljs-section{color:#1f6feb;font-weight:700}.hljs-bullet{color:#f2cc60}.hljs-emphasis{color:#c9d1d9;font-style:italic}.hljs-strong{color:#c9d1d9;font-weight:700}.hljs-addition{color:#aff5b4;background-color:#033a16}.hljs-deletion{color:#ffdcd7;background-color:#67060c}"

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
    let css = kDarkCSS + """
    body{padding:28px 32px;display:flex;flex-wrap:wrap;align-items:flex-end;gap:28px 36px}
    figure{margin:0;display:flex;flex-direction:column;align-items:center;gap:10px}
    img{background:repeating-conic-gradient(#3a3a3c 0 25%,#2c2c2e 0 50%) 0 0/8px 8px}
    figcaption,p{font:12px/1 \(kSansFont);color:\(kTheme.fg2);font-variant-numeric:tabular-nums}
    p{flex-basis:100%;margin:0}
    """
    return (htmlDoc(css, body: cells), sizes.count)
}

/// An SVG as an image in WebKit — fitted to the panel, on the dark canvas. As an <img> it can't run a script or load
/// anything. nil = too big or unreadable → native Quick Look.
func svgPageHTML(_ path: String) -> String? {
    guard let data = fileData(path, max: kMaxSvgBytes) else { return nil }
    let css = kDarkCSS + "html,body{height:100%}body{display:flex;align-items:center;justify-content:center;box-sizing:border-box;padding:16px}"
        + "img{width:100%;height:100%;object-fit:contain}"
    return htmlDoc(css, body: "<img src=\"\(dataURI("image/svg+xml", data))\">")
}
