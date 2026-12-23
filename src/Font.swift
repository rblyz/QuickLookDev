import Cocoa
import CoreText

// MARK: - Font specimen → HTML for TextWebHost.
// The font file is embedded as a base64 @font-face so WKWebView renders the actual glyphs without file
// access. We surface: family name; which SCRIPTS the font covers (derived from its character set); the
// STYLES it offers (a variable font's weights, else the family's faces); and a live PANGRAM. Scripts and
// weights are interactive chips — clicking one re-renders the pangram in that script / weight, the active
// chip outlined. Sample text is the font's OWN letters (Unicode letter categories) — no hand-authored strings.

// The one irreducible table: script name ↔ its Unicode block range (Foundation has no
// codepoint→script-name API). Coverage and the sample letters are DERIVED from the font itself.
private let kBlocks: [(name: String, range: ClosedRange<UInt32>)] = [
    ("Latin", 0x0041...0x024F), ("Cyrillic", 0x0400...0x04FF), ("Greek", 0x0370...0x03FF),
    ("Armenian", 0x0530...0x058F), ("Hebrew", 0x0590...0x05FF), ("Arabic", 0x0600...0x06FF),
    ("Devanagari", 0x0900...0x097F), ("Thai", 0x0E00...0x0E7F), ("Georgian", 0x10A0...0x10FF),
    ("Vietnamese", 0x1EA0...0x1EFF), ("Hiragana", 0x3040...0x309F), ("Katakana", 0x30A0...0x30FF),
    ("Hangul", 0xAC00...0xD7A3), ("CJK", 0x4E00...0x9FFF),
]
// A block counts as covered only above this many code points, so a stray glyph can't fake a script.
private let kScriptFloor = 12

/// First `cap` LETTER code points of a block that the font covers (skips combining marks / punctuation
/// that lead many blocks) → a live per-script sample rendered in the font. Empty if none.
private func scriptSample(_ cs: CharacterSet, _ range: ClosedRange<UInt32>, cap: Int) -> String {
    var out = String.UnicodeScalarView()
    for cp in range {
        guard let sc = Unicode.Scalar(cp), cs.contains(sc) else { continue }
        switch sc.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .otherLetter, .modifierLetter:
            out.append(sc)
            if out.count >= cap { return String(out) }
        default: continue
        }
    }
    return String(out)
}

/// Style names of every installed face of a family (via CoreText, thread-safe) — so a family whose
/// styles live in separate files (Arial Bold.ttf, Arial Narrow.ttf, …) still lists them all.
/// Distinct style names of a set of descriptors, in order.
private func uniqueStyleNames(_ descs: [CTFontDescriptor]) -> [String] {
    var out: [String] = []
    for d in descs {
        if let s = CTFontDescriptorCopyAttribute(d, kCTFontStyleNameAttribute) as? String, !out.contains(s) { out.append(s) }
    }
    return out
}
private func familyStyleNames(_ family: String) -> [String] {
    let q = CTFontDescriptorCreateWithAttributes([kCTFontFamilyNameAttribute: family] as CFDictionary)
    return (CTFontDescriptorCreateMatchingFontDescriptors(q, nil) as? [CTFontDescriptor]).map(uniqueStyleNames) ?? []
}

func fontSpecimenHTML(_ path: String) -> String? {
    let url = URL(fileURLWithPath: path)
    guard let data = fileData(path, max: kMaxFontBytes) else { return nil }   // nil → native QL
    let ext = fileExt(path)
    // (@font-face src format, data-URI mime) — the two values that must stay in sync, in one lookup.
    let (fmt, mime) = ["woff2": ("woff2", "font/woff2"), "woff": ("woff", "font/woff"),
                       "otf": ("opentype", "font/otf"), "ttf": ("truetype", "font/ttf"),
                       "ttc": ("truetype", "font/collection")][ext] ?? ("truetype", "font/ttf")

    let descs = (CTFontManagerCreateFontDescriptorsFromData(data as CFData) as? [CTFontDescriptor]) ?? []   // the bytes already read
    let font = descs.first.map { CTFontCreateWithFontDescriptor($0, 0, nil) }

    // Family/display name from CoreText; fall back to the filename.
    var name = url.deletingPathExtension().lastPathComponent
    if let d = descs.first,
       let n = CTFontDescriptorCopyAttribute(d, kCTFontDisplayNameAttribute) as? String, !n.isEmpty {
        name = n
    }

    // This file's own style + the whole family's styles (the latter covers separate-file families).
    let ownStyle = descs.first.flatMap { CTFontDescriptorCopyAttribute($0, kCTFontStyleNameAttribute) as? String } ?? "Regular"
    let fileStyles = uniqueStyleNames(descs)
    let family = descs.first.flatMap { CTFontDescriptorCopyAttribute($0, kCTFontFamilyNameAttribute) as? String }
    let famStyles = family.map(familyStyleNames) ?? []
    let styles = famStyles.count > fileStyles.count ? famStyles : fileStyles   // fuller of the two

    // Script coverage + a live sample of the font's own letters per covered script.
    let charSet = font.map { CTFontCopyCharacterSet($0) as CharacterSet }
    let pangram = "The quick brown fox jumps over the lazy dog"
    var covered: [String] = []
    var samples: [String: String] = [:]
    for b in kBlocks {
        guard let cs = charSet else { break }
        var count = 0
        for cp in b.range where Unicode.Scalar(cp).map(cs.contains) ?? false {
            count += 1
            if count >= kScriptFloor { break }
        }
        if count >= kScriptFloor {
            covered.append(b.name)
            samples[b.name] = b.name == "Latin" ? pangram : scriptSample(cs, b.range, cap: 42)
        }
    }
    let defaultScript = covered.contains("Latin") ? "Latin" : (covered.first ?? "")
    let defaultSample = samples[defaultScript] ?? pangram

    // Variable-font axes; the wght axis makes the pangram weight interactive.
    var axes: [(name: String, min: Double, max: Double, def: Double, id: Int)] = []
    if let font = font, let raw = CTFontCopyVariationAxes(font) as? [[String: Any]] {
        for a in raw {
            if let nm = a[kCTFontVariationAxisNameKey as String] as? String,
               let lo = a[kCTFontVariationAxisMinimumValueKey as String] as? Double,
               let hi = a[kCTFontVariationAxisMaximumValueKey as String] as? Double, hi > lo {
                let df = a[kCTFontVariationAxisDefaultValueKey as String] as? Double ?? lo
                axes.append((nm, lo, hi, df, a[kCTFontVariationAxisIdentifierKey as String] as? Int ?? 0))
            }
        }
    }
    let wght = axes.first { $0.id == 0x77676874 }   // 'wght'
    let isVariable = !axes.isEmpty
    let defWeight = wght.map { Int($0.def.rounded()) } ?? 400
    var weights: [Int] = []
    if let w = wght {
        let r = w.max - w.min
        for v in [w.min, w.min + r * 0.25, w.min + r * 0.5, w.min + r * 0.75, w.max, w.def].map({ Int($0.rounded()) })
            where !weights.contains(v) { weights.append(v) }
        weights.sort()
    }

    // ── Sections ──
    // Scripts: clickable chips, the active one (in the pangram) outlined.
    var scriptsHTML = ""
    if !covered.isEmpty {
        scriptsHTML = "<div class=\"sec\">Scripts</div><div class=\"scr\">"
            + covered.map { "<button class=\"sc\($0 == defaultScript ? " on" : "")\" data-k=\"\(htmlEscape($0))\">\(htmlEscape($0))</button>" }.joined()
            + "</div>"
    }

    // Styles: variable → clickable weight chips (change the pangram weight) + an axis caption;
    // static → the family's faces (a lone "Regular" = default-only), the file's own style outlined.
    var stylesHTML = "<div class=\"sec\">Styles</div>"
    if isVariable {
        stylesHTML += "<div class=\"axcap\">"
            + axes.map { "\(htmlEscape($0.name)) \(Int($0.min))–\(Int($0.max))" }.joined(separator: "  ·  ") + "</div>"
        stylesHTML += "<div class=\"styles\">"
            + weights.map { "<button class=\"st wt\($0 == defWeight ? " on" : "")\" data-w=\"\($0)\">\($0)</button>" }.joined()
            + "</div>"
    } else {
        stylesHTML += "<div class=\"styles\">"
            + styles.map { "<span class=\"st\($0 == ownStyle ? " on" : "")\">\(htmlEscape($0))</span>" }.joined()
            + "</div>"
    }

    // Pangram rows — text/weight driven by the chips (JS). Start at the default script + default weight.
    let vinit = isVariable ? ";font-variation-settings:'wght' \(defWeight)" : ""
    var pangramRows = ""
    for size in [52, 40, 30, 23, 18, 14] {
        pangramRows += "<div class=\"row\" style=\"font-size:\(size)px\(vinit)\">\(htmlEscape(defaultSample))</div>"
    }

    let scriptsJSON = (try? JSONSerialization.data(withJSONObject: samples))
        .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
    let js = """
    (function(){var S=\(scriptsJSON);var rows=document.querySelectorAll('#pangram .row');
    document.querySelectorAll('.scr .sc').forEach(function(b){b.onclick=function(){
    document.querySelectorAll('.scr .sc').forEach(function(x){x.classList.remove('on');});
    b.classList.add('on');var t=S[b.dataset.k]||'';rows.forEach(function(r){r.textContent=t;});};});
    document.querySelectorAll('.styles .wt').forEach(function(b){b.onclick=function(){
    document.querySelectorAll('.styles .wt').forEach(function(x){x.classList.remove('on');});
    b.classList.add('on');var v="'wght' "+b.dataset.w;rows.forEach(function(r){r.style.fontVariationSettings=v;});};});})();
    """

    let meta = [ext.uppercased(),
                isVariable ? "variable" : (styles.count > 1 ? "\(styles.count) styles" : nil),
                covered.isEmpty ? nil : "\(covered.count) scripts"]
        .compactMap { $0 }.joined(separator: " · ")

    let faceWeight = wght.map { ";font-weight:\(Int($0.min)) \(Int($0.max))" } ?? ""
    let css = kPageCSS + """
    @font-face{font-family:'sp';src:url('\(dataURI(mime, data))') format('\(fmt)')\(faceWeight)}
    .wrap{max-width:920px;margin:0 auto;padding:28px 34px}
    .fam{font:600 20px/1.2 \(kSansFont);margin:0 0 4px}
    .meta{font:12px/1 \(kSansFont);color:var(--fg2);margin-bottom:24px}
    .sec{font:600 11px/1 \(kSansFont);color:var(--fg2);text-transform:uppercase;letter-spacing:.09em;
      margin:26px 0 12px;border-top:1px solid var(--border);padding-top:14px}
    .row{font-family:'sp';margin:0 0 14px;line-height:1.25;word-break:break-word}
    .scr,.styles{display:flex;flex-wrap:wrap;gap:8px}
    .axcap{font:12px/1.3 \(kSansFont);color:var(--fg2);margin-bottom:12px}
    .sc,.st{border:1px solid var(--border);border-radius:6px;padding:5px 12px;
      font:13px/1 \(kSansFont);color:var(--fg);background:none;-webkit-appearance:none}
    .sc{font-weight:600;cursor:pointer}
    .wt{cursor:pointer}
    .sc.on,.st.on{border-color:var(--link);background:color-mix(in srgb,var(--link) 14%,transparent)}
    """
    let body = "<div class=\"wrap\"><div class=\"fam\">\(htmlEscape(name))</div>"
        + "<div class=\"meta\">\(htmlEscape(meta))</div>"
        + scriptsHTML + stylesHTML
        + "<div class=\"sec\">Pangram</div><div id=\"pangram\">" + pangramRows + "</div></div>"
    return htmlDoc(css, body: body, scripts: [js])
}
