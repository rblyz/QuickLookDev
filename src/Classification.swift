import Cocoa
import ImageIO
import UniformTypeIdentifiers

// MARK: - Host classification

enum HostKind { case av, pdf, image, text, table, richtext, webpage, office, markdown, archive, folder, plist, font, icons, svg, generic }

// Extension → hljs language (bundle v11.9.0, ONLY these languages + plaintext). Presence in map =
// "this is code" → syntax highlighting + line numbers + routing to .text. Single source of truth.
// Deliberately absent: html/htm/svg (own hosts — render), md (marked), txt/csv/tsv/log/rtf (prose/data).
let kCodeLangByExt: [String: String] = [
    "ts":"typescript","mts":"typescript","cts":"typescript","tsx":"typescript",
    "js":"javascript","mjs":"javascript","cjs":"javascript","jsx":"javascript",
    "json":"json","jsonc":"json","json5":"json","jsonl":"json","ndjson":"json","geojson":"json",
    "avsc":"json","sarif":"json","tfstate":"json","webmanifest":"json","map":"json",
    "yaml":"yaml","yml":"yaml","sls":"yaml","meta":"yaml",   // .meta = Unity YAML sidecar
    "toml":"ini","ini":"ini","cfg":"ini","conf":"ini","cnf":"ini","properties":"ini","xcconfig":"ini",
    "env":"ini","strings":"objectivec","desktop":"ini","reg":"ini","repo":"ini","service":"ini","socket":"ini",
    "target":"ini","timer":"ini","mount":"ini","automount":"ini","netdev":"ini","network":"ini","unit":"ini",
    "css":"css","pcss":"css","scss":"scss","sass":"scss","less":"less",
    "xml":"xml","xsl":"xml","xslt":"xml","xsd":"xml","vue":"xml","svelte":"xml","astro":"xml",
    "config":"xml","entitlements":"xml",
    "csproj":"xml","vbproj":"xml","vcxproj":"xml","fsproj":"xml","props":"xml","targets":"xml","resx":"xml",
    "xaml":"xml","nuspec":"xml","ejs":"xml","erb":"xml","hbs":"xml","handlebars":"xml","mustache":"xml",
    "liquid":"xml","twig":"xml","njk":"xml","j2":"xml","jinja":"xml","jinja2":"xml",
    "py":"python","pyw":"python","pyi":"python","rb":"ruby","rake":"ruby","gemspec":"ruby","podspec":"ruby",
    "ru":"ruby","go":"go","rs":"rust","swift":"swift","c":"c","h":"c",
    "cpp":"cpp","cc":"cpp","cxx":"cpp","hpp":"cpp","hxx":"cpp","hh":"cpp","m":"objectivec","mm":"objectivec",
    "cs":"csharp","java":"java","kt":"kotlin","kts":"kotlin","php":"php","lua":"lua",
    "pl":"perl","pm":"perl","r":"r","vb":"vbnet",
    "sh":"bash","bash":"bash","zsh":"bash","ksh":"bash","fish":"bash","dockerfile":"dockerfile","containerfile":"dockerfile","makefile":"makefile","gnumakefile":"makefile",
    "sql":"sql","graphql":"graphql","gql":"graphql","graphqls":"graphql",
    "make":"makefile","mk":"makefile","diff":"diff","patch":"diff","rej":"diff","mdx":"markdown",
    "snap":"javascript","prisma":"plaintext","sol":"plaintext","lock":"plaintext",
    // not in the hljs bundle → plaintext: open as text with line numbers, no syntax highlighting
    "awk":"plaintext","bat":"plaintext","cmd":"plaintext","ps1":"plaintext","psd1":"plaintext","psm1":"plaintext",
    "bicep":"plaintext","bzl":"plaintext","clj":"plaintext","cljc":"plaintext","cljs":"plaintext","cmake":"plaintext",
    "dart":"plaintext","erl":"plaintext","ex":"plaintext","exs":"plaintext","fs":"plaintext","gotmpl":"plaintext",
    "gradle":"plaintext","groovy":"plaintext","hcl":"plaintext","tf":"plaintext","tfvars":"plaintext","hs":"plaintext",
    "jl":"plaintext","ml":"plaintext","nim":"plaintext","nix":"plaintext","pp":"plaintext","proto":"plaintext",
    "pug":"plaintext","scala":"plaintext","styl":"plaintext","tpl":"plaintext","zig":"plaintext",
]

/// File extension in lowercase — single point (instead of repeats across the classifier).
/// The extension that says what the file is. A backup or rotated copy reads as what it copies — settings.json.backup,
/// nginx.conf.bak, app.log.1, notes.txt~ → json, conf, log, txt; config.bak → "" (its content decides).
func fileExt(_ path: String) -> String {
    var name = (path as NSString).lastPathComponent
    if name.hasSuffix("~") { name.removeLast() }
    for _ in 0..<2 {
        let ext = (name as NSString).pathExtension.lowercased(), stem = (name as NSString).deletingPathExtension
        guard !ext.isEmpty, kCopySuffixes.contains(ext) || (ext.count <= 2 && ext.allSatisfy(\.isNumber)),
              !stem.isEmpty, !stem.hasPrefix(".") || stem.dropFirst().contains(".") else { return ext }
        name = stem
    }
    return (name as NSString).pathExtension.lowercased()
}
private let kCopySuffixes: Set<String> = ["bak", "backup", "orig", "old", "save", "sav", "prev", "tmp"]

/// hljs language if the file is code by EXTENSION. nil = not code-by-extension (may be a dotfile/SRC).
func codeLanguage(for path: String) -> String? {
    kCodeLangByExt[fileExt(path)]   // ts/mts already in the map
}

/// plist family → XML. mobileprovision/provisionprofile are a CMS wrapper around a plist: `security cms -D`
/// extracts the embedded XML plist; a plain plist (binary/xml) is normalized by plutil. nil = corrupt / not that.
func plistFamilyToXML(_ path: String, cancelled: () -> Bool) -> String? {
    let s: String?
    switch fileExt(path) {
    case "mobileprovision", "provisionprofile": s = runCapture("/usr/bin/security", ["cms", "-D", "-i", path], cancelled: cancelled)
    default:                                     s = runCapture("/usr/bin/plutil", ["-convert", "xml1", "-o", "-", path], cancelled: cancelled)
    }
    return s?.isEmpty == false ? s : nil
}

/// Minified (≤1 newline, but long) valid JSON → indented. Formatted JSON we
/// DON'T touch — respect the author's key order (JSONSerialization drops it). nil = not this case.
func prettyJSON(_ s: String) -> String? {
    guard s.prefix(8000).lazy.filter({ $0 == "\n" }).count <= 1, s.utf8.count > 120,
          let data = s.data(using: .utf8),
          let obj = try? JSONSerialization.jsonObject(with: data),
          let out = try? JSONSerialization.data(withJSONObject: obj,
                          options: [.prettyPrinted, .withoutEscapingSlashes]),
          let str = String(data: out, encoding: .utf8) else { return nil }
    return str
}

/// Image header, no decode: the pixel size as displayed (EXIF orientation 5–8 swaps the sides), the bytes a whole
/// decode takes (4 a pixel, 8 at 16 bits a channel, 16 for float — EXR), the orientation, and whether it has frames
/// (an animated GIF). nil for SVG, a corrupt file or one ImageIO won't read (a PNG of several hundred MP).
func imageHeader(_ url: URL) -> (pixels: CGSize, bytes: CGFloat, orientation: Int, animated: Bool)? {
    guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
          let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
          let w = props[kCGImagePropertyPixelWidth] as? Int,
          let h = props[kCGImagePropertyPixelHeight] as? Int else { return nil }
    let orientation = props[kCGImagePropertyOrientation] as? Int ?? 1
    let perPixel: CGFloat = props[kCGImagePropertyIsFloat] as? Bool == true ? 16 : (props[kCGImagePropertyDepth] as? Int ?? 8) > 8 ? 8 : 4
    return (orientation >= 5 ? CGSize(width: h, height: w) : CGSize(width: w, height: h), CGFloat(w * h) * perPixel, orientation,
            CGImageSourceGetCount(src) > 1)
}

/// An image past kLazyImageBytes, decoded here — off-main, into ImageIO's own buffer, which the layer draws from: one
/// copy, and the main thread isn't held. Whole up to kMaxImageBytes; past it at 1/2, 1/4 or 1/8 of its sides, the
/// first that fits (decompression-bomb guard — for PNG, JPEG, HEIC and TIFF the decode itself is that small: 231 MP
/// at 1/2, 233 MB). `turns`: the quarter turns its EXIF orientation asks for, left to the view. nil → the card.
func decodedImage(_ url: URL, _ header: (pixels: CGSize, bytes: CGFloat, orientation: Int, animated: Bool))
    -> (image: CGImage, turns: Int, whole: Bool)? {
    guard let factor = [1, 2, 4, 8].first(where: { header.bytes / CGFloat($0 * $0) <= kMaxImageBytes }),
          let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
    let rawWidth = Int(header.orientation >= 5 ? header.pixels.height : header.pixels.width)
    // Whether the format honours the factor is read off an undecoded image first — a format that ignores it would
    // decode whole right here — from a source of its own: ImageIO hands the same source's lazy copy back again.
    if let turns = [1: 0, 3: 2, 6: 1, 8: 3][header.orientation],
       factor == 1 || CGImageSourceCreateWithURL(url as CFURL, nil)
           .flatMap({ CGImageSourceCreateImageAtIndex($0, 0, [kCGImageSourceSubsampleFactor: factor] as CFDictionary) })
           .map({ $0.width < rawWidth }) == true,
       let image = CGImageSourceCreateImageAtIndex(src, 0, [kCGImageSourceSubsampleFactor: factor,
                                                            kCGImageSourceShouldCacheImmediately: true] as CFDictionary) {
        return (image, turns, factor == 1)
    }
    // Formats that ignore the factor (BMP, GIF, TGA, WebP, EXR…) and mirrored orientations: the thumbnail, which
    // decodes the whole image first and lands in memory of ours that the layer copies — two copies, half the budget each.
    guard header.bytes <= kMaxWholeDecodeBytes,
          let f = [1, 2, 4, 8].first(where: { header.bytes / CGFloat($0 * $0) <= kMaxImageBytes / 2 }),
          let thumb = CGImageSourceCreateThumbnailAtIndex(src, 0, [
              kCGImageSourceCreateThumbnailFromImageAlways: true,
              kCGImageSourceCreateThumbnailWithTransform: true,
              kCGImageSourceThumbnailMaxPixelSize: Int(max(header.pixels.width, header.pixels.height)) / f,
          ] as CFDictionary) else { return nil }
    return (thumb, 0, f == 1)
}

/// The file's first `n` bytes (fewer if it's shorter); nil if it can't be read. read(upToCount:) throws where
/// readData(ofLength:) raises an exception Swift can't catch — an I/O error (a dropped share) would kill the daemon.
private func filePrefix(_ path: String, _ n: Int) -> Data? {
    guard let fh = FileHandle(forReadingAtPath: path) else { return nil }
    defer { try? fh.close() }
    do { return try fh.read(upToCount: n) ?? Data() } catch { return nil }
}

/// mp4/mov by content (bytes 4..<8 = "ftyp"): messengers save looping videos under a .gif name.
func isISOMedia(_ path: String) -> Bool {
    filePrefix(path, 8)?.dropFirst(4).elementsEqual("ftyp".utf8) ?? false
}

/// Hidden dev dotfile: name starting with a dot (.env/.gitignore/.prettierrc/.rsync-exclude/…). Folders
/// filtered out earlier in hostKind. A "dumb" rule instead of a name catalog — simpler and more complete.
func isDotfile(_ path: String) -> Bool { (path as NSString).lastPathComponent.hasPrefix(".") }

/// Looks like text in an encoding decodeText knows? Read the prefix.
/// For extensionless dev files without a UTType (Dockerfile/Makefile/LICENSE) — filters out binaries.
func looksLikeText(_ path: String) -> Bool {
    filePrefix(path, 8192).flatMap { decodeText($0, cut: $0.count == 8192) } != nil
}

/// First maxBytes of the file as text in its own encoding (decodeText); a binary one as UTF-8 with U+FFFD.
/// If the file is TRUNCATED at the cap — pull back to the last \n: don't break a line/quote mid-way
/// (csv parser won't desync). Cap against RAMdeath: preview loads a window, not the whole 100 MB file.
/// `sniffOnly`: only the ASCII structure matters, as in every code page — skip decodeText's scoring (~80 ms, on main).
func readTextPrefix(_ path: String, maxBytes: Int, sniffOnly: Bool = false) -> String? {
    guard let data = filePrefix(path, maxBytes) else { return nil }
    let cut = data.count >= maxBytes
    let decoded = sniffOnly && !hasNUL(data) ? nil : decodeText(data, cut: cut)?.text   // NULs: UTF-16, which decodeText reads unscored
    var s = decoded ?? String(decoding: data, as: UTF8.self)
    if cut, let nl = s.lastIndex(where: { $0.isNewline }) { s = String(s[...nl]) }
    return s
}

private func codePage(_ e: CFStringEncodings) -> String.Encoding {
    .init(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(e.rawValue)))
}
// Beside Foundation's guess: code pages its detector misses (KOI8-R, DOS 866) or reads as another (Hebrew as Cyrillic).
private let kCodePages: [String.Encoding] = [codePage(.windowsCyrillic), .windowsCP1252, codePage(.KOI8_R), codePage(.dosRussian), codePage(.windowsHebrew)]
// Foundation reads Thai as Vietnamese: that guess brings the Thai code page along. Not a candidate of its own — any
// run of Thai letters looks like text, so CJK bytes ("你好世界") would read as Thai.
private let kVietnameseOrThai = (codePage(.windowsVietnamese), codePage(.dosThai))
private let kBOMs: [([UInt8], String.Encoding)] = [([0xEF, 0xBB, 0xBF], .utf8), ([0xFF, 0xFE], .utf16LittleEndian), ([0xFE, 0xFF], .utf16BigEndian)]
// The legacy code page is judged on this much of the file: ~75 ms for a 1 MB one, 64 KB took ~270 ms.
private let kEncodingSniffBytes = 16_384

/// Text bytes → a string in the file's own encoding: BOM, UTF-16, UTF-8, else the code page reading most like text. nil = binary.
/// `cut`: the bytes are a capped read, which may end mid-character. The encoding reads the rest of a big file (TextParts).
func decodeText(_ data: Data, cut: Bool) -> (text: String, encoding: String.Encoding)? {
    if data.isEmpty { return ("", .utf8) }
    for (bom, enc) in kBOMs where data.starts(with: bom) {
        let body = data.dropFirst(bom.count)
        // A UTF-8 BOM declares UTF-8: a broken byte in it is U+FFFD, not a reason to doubt it.
        return enc == .utf8 ? (utf8Text(body, cut: cut) ?? String(decoding: body, as: UTF8.self), enc) : wholeChars(body, enc).map { ($0, enc) }
    }
    if let enc = utf16Order(data), let s = wholeChars(data, enc) { return (s, enc) }
    if hasNUL(data) { return nil }
    if let s = utf8Text(data, cut: cut) { return (s, .utf8) }
    var head = data.prefix(kEncodingSniffBytes)
    // A long ASCII preamble (a CSV's ids, a log's first hours) says nothing about the code page: judge from the line it ends on.
    if !head.contains(where: { $0 >= 0x80 }), let first = data.firstIndex(where: { $0 >= 0x80 }) {
        head = data[(data[..<first].lastIndex(of: 0x0A).map { $0 + 1 } ?? first)...].prefix(kEncodingSniffBytes)
    }
    // Judged on whole lines — 0x0A is a line break in every candidate, never inside a character: a head cut
    // mid-character counts its lead byte in `high` but can't score it.
    if cut || data.endIndex > head.endIndex, let nl = head.lastIndex(of: 0x0A) { head = head[...nl] }
    // Control bytes other than tab / line breaks / form feed / ESC: binary that happens to have no NUL.
    if head.filter({ $0 < 0x20 && ![9, 10, 12, 13, 27].contains($0) }).count * 100 > head.count { return nil }
    // Foundation first: a tie goes to it (Greek, CJK, Thai… are only there) — and it isn't scored twice.
    let guess = foundationGuess(head)
    let candidates = (guess.map { [$0] } ?? []) + (guess == kVietnameseOrThai.0 ? [kVietnameseOrThai.1] : [])
        + kCodePages.filter { $0 != guess }
    // Scored per high byte: a double-byte code page (CJK) reads two of them as one character. A tie goes to the reading
    // with more characters (a single-byte one over a CJK guess), then to the earlier candidate.
    let high = head.filter { $0 >= 0x80 }.count
    let best = candidates.compactMap { enc in wholeChars(head, enc).map { s -> (String.Encoding, Int, Int) in
        let chars = s.unicodeScalars.filter { $0.value >= 0x80 }.count
        return (enc, textScore(s) * high / max(1, chars), chars)
    } }.max { ($0.1, $0.2) < ($1.1, $1.2) }
    // Few high bytes must all read as text: a PDF's first 8 KB can be NUL-free ASCII plus its 4-byte `%âãÏÓ` marker.
    guard let best, high < 16 ? best.1 >= high : best.1 * 2 >= high else { return nil }
    return wholeChars(data, best.0).map { ($0, best.0) }
}

/// A full sniff window may end mid-character: one byte off.
private func foundationGuess(_ head: Data) -> String.Encoding? {
    let raw = NSString.stringEncoding(for: head.dropLast(head.count == kEncodingSniffBytes ? 1 : 0), encodingOptions: [.allowLossyKey: false],
                                      convertedString: nil, usedLossyConversion: nil)
    return raw == 0 ? nil : .init(rawValue: raw)
}

/// Decodes, trimming up to 3 tail bytes of a character the prefix cut in half.
private func wholeChars(_ data: Data, _ enc: String.Encoding) -> String? {
    (0...min(3, data.count)).lazy.compactMap { String(data: data.dropLast($0), encoding: enc) }.first
}

/// UTF-8, a few broken bytes in it as U+FFFD (a log line cut mid-character). Only a cut read may lose a split tail: in a whole
/// file it is a legacy code page's last letter ("café" in 1252). nil = not UTF-8 — legacy text read as UTF-8 breaks far more
/// often than it forms a valid multi-byte character (at most 1 in 3: EUC-JP, Thai), real UTF-8 the other way round.
private func utf8Text(_ data: Data, cut: Bool) -> String? {
    if let s = cut ? wholeChars(data, .utf8) : String(data: data, encoding: .utf8) { return s }
    var parser = Unicode.UTF8.ForwardParser(), bytes = data.makeIterator(), broken = 0, valid = 0, brokenTail = false
    loop: while true {
        switch parser.parseScalar(from: &bytes) {
        case .valid(let c): brokenTail = false; if c.count > 1 { valid += 1 }
        case .error: brokenTail = true; broken += 1
        case .emptyInput: break loop
        }
    }
    // A broken tail is a split last character (the cap's, or a writer's mid-flush): dropped, not counted against UTF-8.
    guard broken - (brokenTail ? 1 : 0) < valid else { return nil }
    var s = String(decoding: data, as: UTF8.self)
    if brokenTail { s.unicodeScalars.removeLast() }
    return s
}

/// A NUL byte anywhere — memchr: Data's byte iterator costs ~3 ms a MB.
private func hasNUL(_ data: Data) -> Bool {
    data.withUnsafeBytes { $0.count > 0 && memchr($0.baseAddress, 0, $0.count) != nil }
}

/// UTF-16 without a BOM: ASCII in it (spaces, digits, punctuation) puts a zero in every other byte, all on one side.
private func utf16Order(_ data: Data) -> String.Encoding? {
    let bytes = data.prefix(4096)
    guard bytes.count >= 4 else { return nil }
    var even = 0, odd = 0
    for (i, b) in bytes.enumerated() where b == 0 { if i % 2 == 0 { even += 1 } else { odd += 1 } }
    let pairs = bytes.count / 2
    if odd * 10 >= pairs, even * 20 <= odd { return .utf16LittleEndian }
    if even * 10 >= pairs, odd * 20 <= even { return .utf16BigEndian }
    return nil
}

private enum Script { case latin, greek, cyrillic, hebrew, arabic, thai, hangul, cjk, other }

private func script(_ v: UInt32) -> Script {
    switch v {
    case ..<0x250, 0x1E00...0x1EFF: return .latin
    case 0x370...0x3FF: return .greek
    case 0x400...0x52F: return .cyrillic
    case 0x590...0x5FF, 0xFB1D...0xFB4F: return .hebrew
    case 0x600...0x6FF, 0xFB50...0xFDFF, 0xFE70...0xFEFF: return .arabic
    case 0xE00...0xE7F: return .thai
    case 0x1100...0x11FF, 0x3130...0x318F, 0xAC00...0xD7AF: return .hangul
    case 0x3040...0x30FF, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0xFF66...0xFF9F: return .cjk   // kana + kanji: one Japanese word
    default: return .other
    }
}

private let kTextPunctuation = Set("«»—–„“”‘’…№€£¥¢½¼¾¿¡•°§©®™±×·\u{A0}。，、；：？！「」『』（）《》【】・ー".unicodeScalars)
private let kCyrillicVowels = Set("аеёиоуыэюяіїєАЕЁИОУЫЭЮЯІЇЄ".unicodeScalars)

/// Letter runs, also cut where ASCII meets CJK or Hangul: those scripts glue Latin words on ("用Python", "Python으로").
private func words(_ s: String) -> [Substring] {
    var out: [Substring] = [], start: String.Index?, prev = 0   // 0 not a letter, 1 ASCII, 2 CJK/Hangul, 3 any other
    for i in s.indices {
        let c = s[i]
        let kind = !c.isLetter ? 0 : c.isASCII ? 1 : [.cjk, .hangul].contains(script(c.unicodeScalars.first!.value)) ? 2 : 3
        if let st = start, kind == 0 || (prev, kind) == (1, 2) || (prev, kind) == (2, 1) { out.append(s[st..<i]); start = nil }
        if start == nil, kind != 0 { start = i }
        prev = kind
    }
    if let st = start { out.append(s[st...]) }
    return out
}

/// Non-ASCII chars in one-script, sanely cased words (+ punctuation), minus letters of the rest: a wrong code page breaks both.
private func textScore(_ s: String) -> Int {
    var score = s.unicodeScalars.filter { kTextPunctuation.contains($0) }.count
    var latin = 0, latinOther = 0, cyrillic = 0, cyrillicGood = 0, vowels = 0, capitals = 0
    for word in words(s) where word.contains(where: { !$0.isASCII }) {
        // Combining marks (Vietnamese tones, Hebrew points) belong to the letter they sit on.
        let codes = word.unicodeScalars.filter { ![.nonspacingMark, .spacingMark, .enclosingMark].contains($0.properties.generalCategory) }.map(\.value)
        guard let lead = codes.first else { continue }   // a lone mark, where the sniffed prefix cut a letter off
        let first = script(lead)
        let oneScript = first != .other && codes.allSatisfy { script($0) == first }
        let cased = !word.dropFirst().contains(where: \.isUppercase) || !word.contains(where: \.isLowercase)
        guard oneScript, cased else { score -= word.count; continue }
        let foreign = word.unicodeScalars.filter { $0.value >= 0x80 }.count
        score += foreign
        if first == .latin { latin += codes.count; latinOther += codes.filter { $0 >= 0x80 }.count }
        if first == .cyrillic {
            cyrillic += codes.count; cyrillicGood += foreign
            vowels += word.unicodeScalars.filter { kCyrillicVowels.contains($0) }.count
            capitals += word.filter(\.isUppercase).count
        }
    }
    if latinOther * 2 > latin { score -= 2 * latinOther }   // Latin made mostly of accented letters: another alphabet read as Latin
    // Another alphabet read as Cyrillic is short of vowels (Hebrew as 1251) or all capitals (as KOI8-R, a tie only).
    if cyrillic >= 8, vowels * 10 < cyrillic * (cyrillic >= 20 ? 3 : 2) { score -= 2 * cyrillicGood }
    if cyrillic >= 20, capitals * 2 > cyrillic { score -= (cyrillicGood + 9) / 10 }
    return score
}

/// Show line numbers? Code (extension/UTType-source), a dev dotfile or an extensionless
/// dev file. Prose/data with an extension (txt/csv/tsv/log) and rich (md/html/svg) — no numbers.
func isCodeFile(_ path: String) -> Bool {
    if codeLanguage(for: path) != nil || isDotfile(path) { return true }
    let ext = fileExt(path)
    if ext.isEmpty { return true }   // Dockerfile/Makefile/LICENSE — opened as text → numbers
    // Any SRC; an extension macOS doesn't know (go.sum, .out) reads as a source file too.
    return UTType(filenameExtension: ext).map { $0.isDynamic || $0.conforms(to: .sourceCode) } ?? true
}

let kMarkdownExts: Set<String> = ["md", "markdown", "mdown", "mkd", "mdwn"]
// Extensions whose system UTType lies (ts/mts → MPEG stream) — force text before UTType branches.
let kForceTextExts: Set<String> = ["ts", "mts"]

/// Folder, not a package/.app — LaunchServices knows those.
func isPlainFolder(_ path: String) -> Bool {
    var isDir: ObjCBool = false
    return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
        && !NSWorkspace.shared.isFilePackage(atPath: path)
}

/// What shows the file. A text file that is really RTF (TextEdit's rich text saved as `.txt`) gets the RTF engine:
/// its pages, not its markup — `{\rtf1…ၶ ၲ` is Cyrillic only once rendered.
func hostKind(for path: String) -> HostKind {
    let kind = kindByName(path)
    return kind == .text && filePrefix(path, 5).map({ $0.elementsEqual("{\\rtf".utf8) }) == true ? .richtext : kind
}

private func kindByName(_ path: String) -> HostKind {
    let ext = fileExt(path)
    if isPlainFolder(path) { return .folder }   // utility card, no zoom/move
    // Only regular files are opened: open() on a FIFO waits for a writer — on main, forever.
    var st = stat()
    guard stat(path, &st) == 0, st.st_mode & S_IFMT == S_IFREG else { return .generic }
    if kForceTextExts.contains(ext) { return .text }   // .ts/.mts → self-render
    // doc/docx → Word engine (NSAttributedString → pagination to PDF → PDFHost). xlsx/pptx → .office.
    // .doc (OLE binary) UTType doesn't conform to .rtf → recognize it explicitly, else it'd fall into generic.
    if ext == "docx" || ext == "doc" { return .richtext }
    if ["xlsx", "pptx", "xls"].contains(ext) { return .office }   // xls → own BIFF reader, else QL fallback
    // csv/tsv/tab → grid (csv/tsv by UTType — text, would fall into plain text; tab — dynamic).
    if ["csv", "tsv", "tab"].contains(ext) { return .table }
    // .md → marked (structure) + highlight.js (code) in our TextWebHost, system dark theme.
    // .ipynb — Jupyter notebook, also marked+hljs (producer branches in present).
    if kMarkdownExts.contains(ext) || ext == "ipynb" { return .markdown }
    // .plist (binary/xml) + provisioning profiles (CMS wrapper) → readable XML (else garbage/card).
    if ["plist", "mobileprovision", "provisionprofile"].contains(ext) { return .plist }
    // Fonts → glyph specimen (native QL shows fonts, but our host is copyable/consistent).
    if ["ttf", "otf", "ttc", "woff", "woff2"].contains(ext) { return .font }
    // An icon file holding several sizes (favicon.ico: 16/32/48) → every size side by side; one size is just an image.
    if ["ico", "icns", "cur"].contains(ext), iconSizes(path).count > 1 { return .icons }
    if ext == "svg" { return .svg }   // drawn by WebKit: AppKit's SVG renderer misdraws some (a favicon lost its curves)
    // Code (extension), a dev dotfile or extensionless text (Dockerfile/Makefile/LICENSE) → text,
    // over a "garbage"/empty UTType (toml/kt/vue/.env). Media/rich are intercepted earlier below.
    // Sniff only for extensionless (ext.isEmpty) — files with an extension don't pay for it.
    let textLike = codeLanguage(for: path) != nil || isDotfile(path)
        || (ext.isEmpty && looksLikeText(path))
    // An extension the system doesn't know (.properties, .service, .env.example): its content decides.
    guard let t = UTType(filenameExtension: ext), !t.isDynamic else { return textLike || looksLikeText(path) ? .text : .generic }
    if t.conforms(to: .audiovisualContent) || t.conforms(to: .audio) { return .av }
    if t.conforms(to: .pdf)   { return .pdf }
    if t.conforms(to: .image) { return ext == "gif" && isISOMedia(path) ? .av : .image }
    // Archive (zip/tar/gz/7z/jar…) → file tree. dmg also conforms to .archive, but it's
    // an install image, not an archive — exclude by .diskImage. rar — dynamic, won't reach here.
    if t.conforms(to: .archive) && !t.conforms(to: .diskImage) { return .archive }
    // Web page — as-is in OUR WKWebView (copyable); rtf → the Word/RTF engine (pages).
    if t.conforms(to: .html) { return .webpage }
    if t.conforms(to: .rtf)  { return .richtext }
    // Any text (code/json/xml/yaml/csv/log/strings/plain) → selectable host.
    if t.conforms(to: .text) {
        // .txt that is essentially csv/tsv (GTFS *.txt etc.) → grid.
        if ext == "txt", let raw = readTextPrefix(path, maxBytes: kSniffBytes, sniffOnly: true), looksTabular(raw) { return .table }
        return .text
    }
    // UTType exists, but not media/text: code/dotfile → text, else generic (info card +
    // upgrade to QL, if QL has a content preview — decided in present, not here).
    return textLike ? .text : .generic
}

// MARK: - Panel sizing (general principle: panel sized to content, a share of the screen it opens on)

/// The panel for a content type, as a share of the screen's work area: a 13" laptop and a 27" display both get room,
/// capped where more width only stretches lines. Folder and generic (the info card) — the compact card; an archive's
/// listing — narrower.
func panelSize(_ kind: HostKind, _ visible: NSSize) -> NSSize {
    let share: (w: CGFloat, h: CGFloat, maxW: CGFloat)
    switch kind {
    case .folder, .generic: return InfoCardHost.cardSize
    case .archive:          share = (0.4, 0.7, 760)     // a list: name, size
    default:                share = (0.7, 0.85, 1400)   // one size for all content: arrowing through a folder doesn't jump
    }
    return NSSize(width: min(visible.width * share.w, share.maxW).rounded(), height: (visible.height * share.h).rounded())
}

