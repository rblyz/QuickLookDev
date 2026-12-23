import Cocoa
import Compression
import os

// MARK: - Office → selectable HTML (docx/xlsx/pptx rendered in TextWebHost, NOT QLPreviewView)
//
// QLPreviewView renders office out-of-process and gives no selection (verified: AX tree
// empty, AXSelectedText unavailable). The only path for "drag-select→Cmd+C / Cmd+A" is
// our own office→HTML render in our WKWebView (user-select:text) + copyActive/selectAllActive bridge.

func decodeXMLEntities(_ s: String) -> String {
    guard s.contains("&") else { return s }   // fast path: most cells/strings have no entity
    var r = s
    for (e, c) in [("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&apos;", "'")] {
        r = r.replacingOccurrences(of: e, with: c)
    }
    // Numeric references (&#10; / &#x2019;) — common in OOXML.
    if r.contains("&#"), let re = rx(#"&#(x?)([0-9a-fA-F]{1,6});"#) {
        let ns = r as NSString
        var out = "", last = 0
        for m in re.matches(in: r, range: NSRange(location: 0, length: ns.length)) {
            out += ns.substring(with: NSRange(location: last, length: m.range.location - last))
            let digits = ns.substring(with: m.range(at: 2))
            if let v = UInt32(digits, radix: m.range(at: 1).length > 0 ? 16 : 10),
               let u = Unicode.Scalar(v) {
                out.unicodeScalars.append(u)
            } else {
                out += ns.substring(with: m.range)
            }
            last = m.range.location + m.range.length
        }
        r = out + ns.substring(from: last)
    }
    // &amp; strictly last — otherwise double-decode "&amp;lt;" → "<".
    return r.replacingOccurrences(of: "&amp;", with: "&")
}
// Compiled regexes cached by pattern (dotall). Patterns are constant, calls
// in loops (shared strings / cells) don't recompile. Lock — office renders on a concurrent queue.
private let rxCache = OSAllocatedUnfairLock(initialState: [String: NSRegularExpression]())
func rx(_ pattern: String) -> NSRegularExpression? {
    rxCache.withLock { cache in
        if let re = cache[pattern] { return re }
        guard let re = try? NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators]) else { return nil }
        cache[pattern] = re
        return re
    }
}
/// First groups of all pattern matches (dotall).
func rxGroups(_ text: String, _ pattern: String) -> [String] {
    guard let re = rx(pattern) else { return [] }
    let ns = text as NSString
    return re.matches(in: text, range: NSRange(location: 0, length: ns.length)).map { ns.substring(with: $0.range(at: 1)) }
}
/// First group of the first match, or nil.
func rxFirst(_ text: String, _ pattern: String) -> String? {
    guard let re = rx(pattern) else { return nil }
    let ns = text as NSString
    guard let m = re.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) else { return nil }
    return ns.substring(with: m.range(at: 1))
}

// ── OOXML zip, read in-process: the central directory gives each member's method, sizes and offset;
// a member's compressed bytes are pread in chunks and inflated (Compression, raw DEFLATE). No unzip spawn
// (~70 ms each), no temp dir, only the bytes asked for are read, and a worksheet is inflated only as far
// as the rows we show. pread rather than a mapping: a file vanishing mid-read is an error, not a SIGBUS. ──
/// Little-endian fields of a byte array — zip records here, CFB/BIFF records in XLS.swift. The caller bounds-checks.
func u16(_ b: [UInt8], _ o: Int) -> Int { Int(b[o]) | Int(b[o + 1]) << 8 }
func u32(_ b: [UInt8], _ o: Int) -> Int { u16(b, o) | u16(b, o + 2) << 16 }
func u64(_ b: [UInt8], _ o: Int) -> Int { u32(b, o) | u32(b, o + 4) << 32 }
/// Exactly `n` bytes of the file at `off`, or nil (short read / I/O error).
private func preadAll(_ fd: Int32, _ off: Int, _ n: Int) -> [UInt8]? {
    guard off >= 0, n >= 0 else { return nil }
    var buf = [UInt8](repeating: 0, count: n), got = 0
    while got < n {
        let r = buf.withUnsafeMutableBytes { pread(fd, $0.baseAddress! + got, n - got, off_t(off + got)) }
        guard r > 0 else { return nil }
        got += r
    }
    return buf
}
final class Zip {
    private let fd: Int32, size: Int
    let entries: [String: (method: Int, csize: Int, usize: Int, offset: Int)]

    init?(_ path: String) {
        let fd = open(path, O_RDONLY)
        guard fd >= 0 else { return nil }
        let size = Int(lseek(fd, 0, SEEK_END))
        guard let e = Zip.directory(fd, size) else { close(fd); return nil }
        self.fd = fd; self.size = size; entries = e
    }
    deinit { close(fd) }

    private static func directory(_ fd: Int32, _ size: Int) -> [String: (method: Int, csize: Int, usize: Int, offset: Int)]? {
        guard size >= 22 else { return nil }
        let tailOff = max(0, size - 22 - 0xFFFF - 20)   // EOCD sits before a comment of up to 64 KB; +20 = zip64 locator
        guard let b = preadAll(fd, tailOff, size - tailOff) else { return nil }
        var e = b.count - 22
        while e >= 0, u32(b, e) != 0x06054B50 { e -= 1 }
        guard e >= 0 else { return nil }
        var cdOff = u32(b, e + 16), cdLen = u32(b, e + 12)
        if cdOff == 0xFFFFFFFF, e >= 20, u32(b, e - 20) == 0x07064B50 {
            // zip64: the real offset/size live in the zip64 EOCD record the locator points at
            guard let z = preadAll(fd, u64(b, e - 12), 56), u32(z, 0) == 0x06064B50 else { return nil }
            cdOff = u64(z, 48); cdLen = u64(z, 40)
        }
        guard cdOff >= 0, cdLen >= 0, cdOff <= size, cdLen <= size - cdOff, let cd = preadAll(fd, cdOff, cdLen) else { return nil }
        var out: [String: (method: Int, csize: Int, usize: Int, offset: Int)] = [:], p = 0
        while p + 46 <= cd.count, u32(cd, p) == 0x02014B50 {
            let nl = u16(cd, p + 28), xl = u16(cd, p + 30), next = p + 46 + nl + xl + u16(cd, p + 32)
            guard next <= cd.count else { break }
            var cs = u32(cd, p + 20), us = u32(cd, p + 24), off = u32(cd, p + 42)
            var x = p + 46 + nl
            while x + 4 <= p + 46 + nl + xl {   // zip64 extra: 8-byte values for the fields saturated above
                let id = u16(cd, x), sz = u16(cd, x + 2)
                if id == 1 {
                    var f = x + 4
                    let end = min(x + 4 + sz, p + 46 + nl + xl)   // a lying sz must not read past the extra field
                    if us == 0xFFFFFFFF, f + 8 <= end { us = u64(cd, f); f += 8 }
                    if cs == 0xFFFFFFFF, f + 8 <= end { cs = u64(cd, f); f += 8 }
                    if off == 0xFFFFFFFF, f + 8 <= end { off = u64(cd, f) }
                }
                x += 4 + sz
            }
            if u16(cd, p + 8) & 1 == 0 {   // encrypted members stay unreadable
                out[String(decoding: cd[(p + 46)..<(p + 46 + nl)], as: UTF8.self)] = (u16(cd, p + 10), cs, us, off)
            }
            p = next
        }
        return out
    }
    /// Member bytes; nil if absent, damaged or not stored/deflated. `until` sees the output so far after
    /// each inflated chunk and may stop early — the prefix inflated up to then is returned.
    func read(_ name: String, until stop: (Data) -> Bool = { _ in false }) -> Data? {
        guard let e = entries[name], e.offset >= 0, e.offset <= size - 30, let h = preadAll(fd, e.offset, 30),
              u32(h, 0) == 0x04034B50 else { return nil }
        let start = e.offset + 30 + u16(h, 26) + u16(h, 28)
        guard e.csize >= 0, e.csize <= size - start else { return nil }   // declared size is allocated before any read
        switch e.method {
        case 0:  return preadAll(fd, start, e.csize).map { Data($0) }
        case 8:  return inflate(start, e.csize, bound(name), stop)
        default: return nil
        }
    }
    /// The most read() returns for a member: its declared size or, declared 0 (unknown), what deflate can expand its
    /// bytes to (1032:1) — never past kMaxInflate. Size gates count this, so no member can declare its way past them.
    func bound(_ name: String) -> Int {
        guard let e = entries[name], e.csize >= 0 else { return 0 }
        switch e.method {
        case 0:  return e.csize
        case 8:  return min(e.usize > 0 ? e.usize : min(e.csize, kMaxInflate / 1032) * 1032, kMaxInflate)
        default: return 0
        }
    }
    private func inflate(_ start: Int, _ csize: Int, _ limit: Int, _ stop: (Data) -> Bool) -> Data? {
        guard csize > 0 else { return Data() }
        let chunk = 1 << 20
        let dst = UnsafeMutablePointer<UInt8>.allocate(capacity: chunk); defer { dst.deallocate() }
        var src: [UInt8] = [], fed = 0
        var z = compression_stream(dst_ptr: dst, dst_size: chunk, src_ptr: dst, src_size: 0, state: nil)
        guard compression_stream_init(&z, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else { return nil }
        defer { compression_stream_destroy(&z) }
        var out = Data(); out.reserveCapacity(limit)   // untouched capacity of an early-stopped read is never paged in
        while true {
            if z.src_size == 0, fed < csize {   // next compressed chunk
                guard let c = preadAll(fd, start + fed, min(chunk, csize - fed)) else { return nil }
                src = c; fed += c.count; z.src_size = c.count
            }
            let last = fed == csize, left = z.src_size
            let st: compression_status = src.withUnsafeBufferPointer { s in
                // src_ptr must point into `src` for this call: re-derive it from the bytes still unconsumed
                z.src_ptr = s.baseAddress! + (s.count - z.src_size)
                z.dst_ptr = dst; z.dst_size = chunk
                return compression_stream_process(&z, last ? Int32(bitPattern: COMPRESSION_STREAM_FINALIZE.rawValue) : 0)
            }
            let got = chunk - z.dst_size
            guard st != COMPRESSION_STATUS_ERROR, got > 0 || z.src_size < left || st == COMPRESSION_STATUS_END
            else { return nil }   // damaged / truncated: no progress
            out.append(dst, count: min(got, limit - out.count))
            if st == COMPRESSION_STATUS_END || out.count >= limit || stop(out) { return out }
        }
    }
    func text(_ name: String) -> String? {
        guard let d = read(name), var s = String(data: d, encoding: .utf8) else { return nil }
        s.makeContiguousUTF8()   // the byte scanners take its UTF-8 in place
        return s
    }
}

// ── XLSX → <table> grid (numbers AND strings in cell order; sharedStrings + inline <v>) ──

/// sharedStrings.xml kept as bytes + each <si>'s byte range; an item is decoded on first use — a big
/// book holds ~500k strings while the shown rows reference a few thousand.
final class SharedStrings {
    private let xml: Data
    private var items: [Range<Int>] = []
    private var cache: [Int: String] = [:]
    var count: Int { items.count }

    init(_ xml: Data) {
        self.xml = xml
        xml.withUnsafeBytes { raw in
            let b = raw.bindMemory(to: UInt8.self), n = b.count
            var i = 0
            while i + 4 < n {
                guard b[i] == 0x3C, b[i + 1] == 0x73, b[i + 2] == 0x69 else { i += 1; continue }   // "<si"
                if b[i + 3] == 0x2F, b[i + 4] == 0x3E { items.append(i..<i); i += 5; continue }   // <si/> = ""
                guard b[i + 3] == 0x3E else { i += 1; continue }
                var e = i + 4
                while e + 4 < n, !(b[e] == 0x3C && b[e + 1] == 0x2F && b[e + 2] == 0x73 && b[e + 3] == 0x69 && b[e + 4] == 0x3E) { e += 1 }
                guard e + 4 < n else { break }   // unterminated item
                items.append((i + 4)..<e); i = e + 5
            }
        }
    }
    /// Item text: its <t> runs concatenated (rich text); phonetic <rPh> runs are not displayed text.
    subscript(i: Int) -> String {
        if let s = cache[i] { return s }
        let r = items[i]
        var text: [UInt8] = []
        xml.withUnsafeBytes { raw in
            let b = raw.bindMemory(to: UInt8.self), e = r.upperBound
            var p = r.lowerBound
            while p + 2 < e {
                guard b[p] == 0x3C else { p += 1; continue }
                if b[p + 1] == 0x72, b[p + 2] == 0x50, p + 3 < e, b[p + 3] == 0x68 {   // <rPh …>…</rPh>
                    while p + 5 < e, !(b[p] == 0x3C && b[p + 1] == 0x2F && b[p + 2] == 0x72 && b[p + 3] == 0x50 && b[p + 4] == 0x68) { p += 1 }
                    p += 6; continue
                }
                let c = b[p + 2]   // <t>, <t attr…>, <t/> — not <tag…>
                guard b[p + 1] == 0x74, c == 0x3E || c == 0x2F || c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0D else { p += 1; continue }
                var q = p + 2
                while q < e, b[q] != 0x3E { q += 1 }
                guard q < e, b[q - 1] != 0x2F else { p = q + 1; continue }   // <t/> = empty run
                var t = q + 1
                while t < e, b[t] != 0x3C { t += 1 }   // text runs to </t>
                text.append(contentsOf: b[(q + 1)..<t]); p = t
            }
        }
        let s = decodeXMLEntities(String(decoding: text, as: UTF8.self))
        cache[i] = s
        return s
    }
}

// ── Number formatting (styles.xml): dates from serials, percent, float-noise cleanup ──

/// styles.xml → per-style-index numFmtId (cellXfs order) + custom format codes.
func xlsxNumFmts(_ zip: Zip) -> (xf: [Int], codes: [Int: String]) {
    guard let s = zip.text("xl/styles.xml") else { return ([], [:]) }
    var codes: [Int: String] = [:]
    for m in rxGroups(s, #"<numFmt\b([^>]*?)/?>"#) {
        if let id = rxFirst(m, #"numFmtId="([0-9]+)""#).flatMap({ Int($0) }),
           let code = rxFirst(m, #"formatCode="([^"]*)""#) { codes[id] = decodeXMLEntities(code) }
    }
    var xf: [Int] = []
    if let block = rxFirst(s, #"<cellXfs\b[^>]*>(.*?)</cellXfs>"#) {
        for x in rxGroups(block, #"<xf\b([^>]*?)/?>"#) {
            xf.append(rxFirst(x, #"numFmtId="([0-9]+)""#).flatMap { Int($0) } ?? 0)
        }
    }
    return (xf, codes)
}
/// Built-in numFmtId → synthetic format code (the standard Excel ids). nil = general/unknown.
private func builtinNumFmtCode(_ id: Int) -> String? {
    switch id {
    case 14, 15, 16, 17, 22: return "yyyy-mm-dd"
    case 18, 19, 20, 21, 45, 46, 47: return "h:mm"
    case 9, 10: return "0%"
    default: return nil
    }
}
/// Style index → NumFmt, classified ONCE per style (not per cell): the style's numFmt id → its custom code, else the
/// built-in one. Shared by the xlsx and legacy .xls readers, so a style formats the same in both.
func numFmtKinds(_ ids: [Int], _ codes: [Int: String]) -> [NumFmt] {
    ids.map { classifyNumFmt(codes[$0] ?? builtinNumFmtCode($0)) }
}
/// A cell's NumFmt by its style index; one outside the table (a damaged file) is general.
func numFmt(_ kinds: [NumFmt], _ style: Int) -> NumFmt { kinds.indices.contains(style) ? kinds[style] : .general }
/// Column index → letters (0→A, 25→Z, 26→AA).
func colLetters(_ n: Int) -> String {
    var n = n + 1, s = ""
    while n > 0 { s = String(UnicodeScalar(65 + (n - 1) % 26)!) + s; n = (n - 1) / 26 }
    return s
}
/// Trailing float noise removed; integers stay integers. Rounds to ~12 significant figures
/// (like Excel's General format) — decimals scale with magnitude so large numbers don't show IEEE noise.
private func cleanFloat(_ d: Double) -> String {
    if d.rounded() == d && abs(d) < 1e15 { return String(Int64(d)) }
    let mag = abs(d)
    let intDigits = mag >= 1 && mag.isFinite ? Int(floor(log10(mag))) + 1 : 1   // inf ("1e400") would trap Int()
    return fixedDigits(d, max(0, min(10, 12 - intDigits)), trim: true)
}
/// printf "%.<dec>f" — what String(format:) prints, without its CFString round-trip (runs once per numeric
/// cell). `trim` drops trailing fraction zeros and a bare trailing ".".
private func fixedDigits(_ d: Double, _ dec: Int, trim: Bool = false) -> String {
    withUnsafeTemporaryAllocation(of: CChar.self, capacity: 400) { buf in   // %.10f of 1e308 is ~320 chars
        let p = buf.baseAddress!
        var n = max(0, min(Int(withVaList([Int32(dec), d]) { vsnprintf(p, 400, "%.*f", $0) }), 399))
        if trim, memchr(p, 0x2E, n) != nil {
            while n > 0, p[n - 1] == 0x30 { n -= 1 }
            if n > 0, p[n - 1] == 0x2E { n -= 1 }
        }
        p[n] = 0
        return String(cString: p)
    }
}
private func fmtCodeDecimals(_ c: String) -> Int {
    guard let dot = c.firstIndex(of: ".") else { return 0 }
    var n = 0, i = c.index(after: dot)
    while i < c.endIndex, c[i] == "0" || c[i] == "#" { n += 1; i = c.index(after: i) }
    return n
}
private func codeHasAny(_ c: String, _ set: Set<Character>) -> Bool {
    for ch in c where set.contains(ch) { return true }
    return false
}
// Date epoch + reusable formatters (UTC): building a DateFormatter per cell is slow — three cached,
// keyed by style presence. Base date computed once (1899-12-30 Excel serial origin).
private let kExcelEpoch: Date = {
    var comps = DateComponents(); comps.year = 1899; comps.month = 12; comps.day = 30
    var cal = Calendar(identifier: .gregorian); cal.timeZone = TimeZone(identifier: "UTC")!
    return cal.date(from: comps) ?? Date(timeIntervalSince1970: -2209161600)
}()
private func makeDateFmt(date: DateFormatter.Style, time: DateFormatter.Style) -> DateFormatter {
    let f = DateFormatter(); f.locale = .autoupdatingCurrent; f.timeZone = TimeZone(identifier: "UTC")!
    f.dateStyle = date; f.timeStyle = time; return f
}
private let kFmtDateTime = makeDateFmt(date: .short, time: .short)
private let kFmtTime = makeDateFmt(date: .none, time: .short)
private let kFmtDate = makeDateFmt(date: .medium, time: .none)

/// Number format kind, classified ONCE per style index (not per cell) — kills per-cell regex/scan.
enum NumFmt { case general, date(hasDate: Bool, hasTime: Bool), percent(Int), fixed(Int) }
func classifyNumFmt(_ code: String?) -> NumFmt {
    guard let c = code, !c.isEmpty else { return .general }
    if c.contains("%") { return .percent(fmtCodeDecimals(c)) }
    if codeHasAny(c, ["y", "m", "d", "h", "s"]) {
        return .date(hasDate: codeHasAny(c, ["y", "m", "d"]), hasTime: codeHasAny(c, ["h", "s"]))
    }
    if c.contains(".") { return .fixed(fmtCodeDecimals(c)) }
    return .general
}
/// Raw numeric string + precomputed NumFmt → display string. No regex, no per-cell allocation of formatters.
func formatNum(_ d: Double, _ f: NumFmt) -> String {
    switch f {
    case .general:               return cleanFloat(d)
    case .date(let hd, let ht):  let df = (hd && ht) ? kFmtDateTime : ht ? kFmtTime : kFmtDate
                                 return df.string(from: kExcelEpoch.addingTimeInterval(d * 86400))
    case .percent(let n):        return fixedDigits(d * 100, n) + "%"
    case .fixed(let n):          return fixedDigits(d, n)
    }
}
func formatNum(_ raw: String, _ f: NumFmt) -> String {
    guard let d = Double(raw) else { return raw }   // text/bool → passthrough
    return formatNum(d, f)
}

/// Inflated size of the members the render reads — worksheets, shared strings, styles, the workbook (from the zip
/// directory, no extraction): the real driver of parse cost. A file can be small compressed yet expand to gigabytes.
func xlsxParseCost(_ zip: Zip) -> Int {
    let read: Set = ["xl/sharedStrings.xml", "xl/styles.xml", "xl/workbook.xml", "xl/_rels/workbook.xml.rels"]
    return zip.entries.keys.reduce(0) { $0 + ($1.hasPrefix("xl/worksheets/") || read.contains($1) ? zip.bound($1) : 0) }
}

// ── Worksheet byte scanner: one linear pass over the sheet's UTF-8 bytes (no regex — the
// regex approach was ~100µs/cell, minutes on a big book). Cell ref (r="A5") gives col+row
// directly; <v>/<t> extracted inline. Numbers formatted via the style's precomputed NumFmt. ──

/// 0-based column from an "A1"/"AB12" ref, scanning bytes (rows are taken in document order, not from the ref).
private func refCol(_ b: UnsafeBufferPointer<UInt8>, _ s: Int, _ e: Int) -> Int {
    var col = 0, i = s
    while i < e {
        let c = b[i], l = c | 0x20   // a-z for either case
        // saturate past Excel's 16384 columns: a 30-letter ref would trap on overflow
        if l >= 97, l <= 122 { if col <= 16384 { col = col * 26 + Int(l - 96) } }
        else if c >= 48, c <= 57 { break }
        i += 1
    }
    return col - 1
}
private func bInt(_ b: UnsafeBufferPointer<UInt8>, _ s: Int, _ e: Int) -> Int {
    var n = 0, i = s
    while i < e { let c = b[i]; if c >= 48, c <= 57, n <= 1 << 31 { n = n * 10 + Int(c - 48) }; i += 1 }
    return n
}
/// Content of the first `<tag>…</tag>` in [p,end) → byte range (start,end). Skips the open tag's attrs.
private func innerRange(_ b: UnsafeBufferPointer<UInt8>, _ p: Int, _ end: Int, _ tag: UInt8) -> (Int, Int)? {
    var q = p
    while q + 2 < end {
        if b[q] == 0x3C, b[q + 1] == tag, b[q + 2] == 0x3E || b[q + 2] == 0x20 {
            var r = q + 2
            while r < end, b[r] != 0x3E { r += 1 }
            r += 1
            var s = r
            while s < end, b[s] != 0x3C { s += 1 }
            return (r, s)
        }
        q += 1
    }
    return nil
}
private func bStr(_ b: UnsafeBufferPointer<UInt8>, _ s: Int, _ e: Int) -> String { String(decoding: b[s..<e], as: UTF8.self) }

/// One worksheet's bytes → SheetGrid. `kinds` = NumFmt per style index (precomputed once).
/// Bytes are borrowed via an UnsafeBufferPointer (the Data isn't copied into an Array).
func xlsxScanSheet(_ name: String, _ b: UnsafeBufferPointer<UInt8>, _ shared: SharedStrings, _ kinds: [NumFmt],
                   rowLimit: Int, cancelled: () -> Bool) -> SheetGrid? {
    var rows: [[Int: String]] = [], map = [Int: String](), maxCol = 0
    var inRow = false
    let n = b.count
    var i = 0
    while i < n {
        guard b[i] == 0x3C else { i += 1; continue }   // '<'
        let c1 = i + 1 < n ? b[i + 1] : 0
        // </row>
        if c1 == 0x2F, i + 4 < n, b[i + 2] == 0x72, b[i + 3] == 0x6F, b[i + 4] == 0x77 {
            if inRow { rows.append(map); inRow = false
                if rows.count >= rowLimit { break }
                if rows.count & 0x1FF == 0, cancelled() { return nil }
            }
            while i < n, b[i] != 0x3E { i += 1 }; i += 1; continue
        }
        // <row …>: empty rows aren't written — r="N" puts the row at its own number, the skipped ones blank
        if c1 == 0x72, i + 3 < n, b[i + 2] == 0x6F, b[i + 3] == 0x77 {
            inRow = true; map = [:]
            while i < n, b[i] != 0x3E {
                if b[i] == 0x20, i + 3 < n, b[i + 1] == 0x72, b[i + 2] == 0x3D, b[i + 3] == 0x22 {   // ` r="`
                    var k = i + 4; while k < n, b[k] != 0x22 { k += 1 }
                    let top = min(bInt(b, i + 4, k) - 1, rowLimit - 1)   // the row's own index, at most the last shown
                    while rows.count < top { rows.append([:]) }
                    i = k
                }
                i += 1
            }
            i += 1; continue
        }
        // <c …>  (cell)
        if c1 == 0x63, i + 2 < n, b[i + 2] == 0x20 || b[i + 2] == 0x3E {
            var j = i + 2, col = -1, sIdx = -1, tKind = 0, selfClose = false
            // 0=number 1=shared 2=inlineStr 3=str(formula) 4=bool 5=error
            while j < n, b[j] != 0x3E {
                if b[j] == 0x2F, j + 1 < n, b[j + 1] == 0x3E { selfClose = true; break }
                if b[j] == 0x20, j + 3 < n, b[j + 2] == 0x3D, b[j + 3] == 0x22 {   // ` X="`
                    let aName = b[j + 1]; var k = j + 4; let vs = k
                    while k < n, b[k] != 0x22 { k += 1 }
                    switch aName {
                    case 0x72: col = refCol(b, vs, k)                   // r
                    case 0x73: sIdx = bInt(b, vs, k)                    // s
                    case 0x74:                                          // t
                        let len = k - vs, f = b[vs]
                        tKind = f == 0x73 ? (len == 1 ? 1 : 3) : f == 0x69 ? 2 : f == 0x62 ? 4 : f == 0x65 ? 5 : 0
                    default: break
                    }
                    j = k + 1; continue
                }
                j += 1
            }
            let openEnd = j + 1   // past '>'
            if selfClose || col < 0 { i = openEnd; continue }
            // cell content until </c>
            var e = openEnd
            while e + 3 < n, !(b[e] == 0x3C && b[e + 1] == 0x2F && b[e + 2] == 0x63 && b[e + 3] == 0x3E) { e += 1 }
            var val = ""
            switch tKind {
            case 1:   // shared string index
                if let (vs, ve) = innerRange(b, openEnd, e, 0x76) {
                    let idx = bInt(b, vs, ve); if idx >= 0, idx < shared.count { val = shared[idx] }
                }
            case 2:   // inlineStr: concatenate <t> runs
                var q = openEnd
                while let (ts, te) = innerRange(b, q, e, 0x74) {
                    val += decodeXMLEntities(bStr(b, ts, te)); q = te + 4
                    if q >= e { break }
                }
            case 3:   // formula string result
                if let (vs, ve) = innerRange(b, openEnd, e, 0x76) { val = decodeXMLEntities(bStr(b, vs, ve)) }
            case 4:   // bool
                if let (vs, ve) = innerRange(b, openEnd, e, 0x76) { val = bInt(b, vs, ve) != 0 ? "TRUE" : "FALSE" }
            case 5:   // error text
                if let (vs, ve) = innerRange(b, openEnd, e, 0x76) { val = bStr(b, vs, ve) }
            default:  // number / formula-numeric → format via style
                if let (vs, ve) = innerRange(b, openEnd, e, 0x76) {
                    val = formatNum(bStr(b, vs, ve), numFmt(kinds, sIdx))
                }
            }
            if !val.isEmpty { map[col] = val; if col > maxCol { maxCol = col } }
            i = e + 4; continue
        }
        i += 1
    }
    return rows.isEmpty ? nil : SheetGrid(name: name, rows: rows, maxCol: maxCol)
}

/// Sheet tab names in display order paired with their worksheet file. workbook.xml <sheet name=… r:id=…>
/// → rels Target. Falls back to a sorted directory walk (name = "Sheet N").
func xlsxSheetTabs(_ zip: Zip) -> [(name: String, file: String)] {
    guard let wb = zip.text("xl/workbook.xml"), let rels = zip.text("xl/_rels/workbook.xml.rels"),
          let lst = rxGroups(wb, #"<sheets>(.*?)</sheets>"#).first else {
        let files = zip.entries.keys.filter { $0.hasPrefix("xl/worksheets/") && $0.hasSuffix(".xml") }
            .map { String($0.dropFirst(14)) }.filter { !$0.contains("/") }
            .sorted { $0.compare($1, options: .numeric) == .orderedAscending }   // sheet2 before sheet10
        return files.enumerated().map { (name: "Sheet \($0.offset + 1)", file: $0.element) }
    }
    let target = relsMap(fromXML: rels)
    var out: [(name: String, file: String)] = []
    for sh in rxGroups(lst, #"(<sheet\b[^>]*/?>)"#) {
        guard let rid = rxFirst(sh, #"r:id="([^"]+)""#), let tg = target[rid], tg.contains("worksheets/") else { continue }
        let nm = rxFirst(sh, #"\bname="([^"]*)""#).map(decodeXMLEntities) ?? "Sheet \(out.count + 1)"
        out.append((name: nm, file: (tg as NSString).lastPathComponent))
    }
    return out
}

func xlsxToHTML(_ path: String, rowLimit: Int = 5000, cancelled: () -> Bool = { false }) -> String? {
    guard let zip = Zip(path), xlsxParseCost(zip) <= kMaxXlsxUncompressed else { return nil }   // not a zip / too big uncompressed → QL fallback
    let shared = SharedStrings(zip.read("xl/sharedStrings.xml") ?? Data())
    let styles = xlsxNumFmts(zip)   // style index → numFmt code (dates/percent/decimals)
    let kinds = numFmtKinds(styles.xf, styles.codes)

    var sheets: [SheetGrid] = []
    for tab in xlsxSheetTabs(zip) {
        if cancelled() { return nil }
        // Inflate only as far as the scan reads: it stops at the rowLimit-th </row>.
        var closed = 0, seen = 0
        guard let data = zip.read("xl/worksheets/\(tab.file)", until: { out in
            out.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
                let b = raw.bindMemory(to: UInt8.self)
                // 'w' is sparse in sheet XML: memchr jumps to it, the bytes around confirm a "</row>".
                while seen < b.count, let hit = memchr(b.baseAddress! + seen, 0x77, b.count - seen) {
                    let o = UnsafeRawPointer(b.baseAddress!).distance(to: hit)
                    guard o + 1 < b.count else { seen = o; return }   // its ">" comes with the next chunk
                    if o >= 4, b[o + 1] == 0x3E, b[o - 1] == 0x6F, b[o - 2] == 0x72, b[o - 3] == 0x2F, b[o - 4] == 0x3C { closed += 1 }
                    seen = o + 1
                }
                seen = b.count
            }
            return closed >= rowLimit || cancelled()
        }) else { continue }
        let g = data.withUnsafeBytes {
            xlsxScanSheet(tab.name, $0.bindMemory(to: UInt8.self), shared, kinds, rowLimit: rowLimit, cancelled: cancelled)
        }
        if let g = g { sheets.append(g) }
    }
    return gridSheetsHTML(sheets)
}

// ── Shared spreadsheet grid render (xlsx + legacy xls): Excel-style chrome (column letters
// sticky on top, row numbers sticky on the left), zebra, ellipsis+tooltip, per-sheet separation. ──
struct SheetGrid { var name: String; var rows: [[Int: String]]; var maxCol: Int }

/// One sheet → its <table> + the row-number overlay (see gridCSS). `header`: a CSV's first line, the sticky top row in
/// place of the column letters — numbered 1 like the file's own line, the rows under it from 2.
func sheetTable(_ sh: SheetGrid, header: [String]? = nil) -> String {
    let cols = max(sh.maxCol, 0) + 1   // gridCells caps it at kMaxGridCols
    let first = header == nil ? 1 : 2
    var h = ""
    h.reserveCapacity(sh.rows.count * min(cols, kMaxGridCols) * 16)   // ~1 realloc instead of ~20 on a multi-MB sheet
    h += "<div class=\"sheet\"><table class=\"rn\"><thead><tr><th class=\"corner\">\(header == nil ? "&nbsp;" : "1")</th></tr></thead><tbody>"
    for ri in sh.rows.indices { h += "<tr><td class=\"rownum\">\(ri + first)</td></tr>" }
    h += "</tbody></table><table class=\"grid\"><thead><tr><th class=\"corner\">\(header == nil ? "" : "1")</th>"
    h += header.map { top in gridCells(cols, "th") { $0 < top.count ? top[$0] : "" } } ?? gridCells(cols, "th", colLetters)
    h += "</tr></thead><tbody>"
    for (ri, map) in sh.rows.enumerated() {
        h += "<tr><td class=\"rownum\">\(ri + first)</td>"
        h += gridCells(cols) { map[$0] ?? "" }
        h += "</tr>"
    }
    return h + "</tbody></table></div>"
}

/// Grid HTML. Multi-sheet books get an Excel-style bottom tab bar; only the active sheet's pane is
/// shown (display:none for the rest → the browser doesn't lay them out until clicked = fast open).
func gridSheetsHTML(_ sheets: [SheetGrid]) -> String {
    let live = sheets.filter { !$0.rows.isEmpty }
    guard !live.isEmpty else { return htmlDoc(kPageCSS + gridCSS(), body: "") }
    let multi = live.count > 1
    var panes = "<div class=\"panes\">"
    for (si, sh) in live.enumerated() {
        panes += "<div class=\"pane\(si == 0 ? " on" : "")\">\(sheetTable(sh))</div>"
    }
    panes += "</div>"
    var body = panes
    guard multi else { return htmlDoc(kPageCSS + gridCSS(), body: body) }
    body += "<div class=\"tabs\">"
    for (si, sh) in live.enumerated() {
        let nm = sh.name.isEmpty ? "Sheet \(si + 1)" : sh.name
        body += "<button class=\"tab\(si == 0 ? " on" : "")\" data-i=\"\(si)\">\(htmlEscape(nm))</button>"
    }
    body += "</div>"
    let tabs = """
    (function(){var panes=document.querySelectorAll('.panes .pane');
    document.querySelectorAll('.tabs .tab').forEach(function(t){t.onclick=function(){
    var i=+t.dataset.i;
    document.querySelectorAll('.tabs .tab').forEach(function(x){x.classList.remove('on');});
    panes.forEach(function(p,j){p.classList.toggle('on',j===i);});
    t.classList.add('on');document.querySelector('.panes').scrollTop=0;};});})();
    """
    return htmlDoc(kPageCSS + gridCSS(), body: body, scripts: [tabs])
}

// ── Word/RTF → PDF: NSAttributedString reads doc/docx/rtf, the Cocoa text system paginates into
// PDF pages → shown in PDFHost (real pages, thumbnails, layout/tables/images,
// copyable text). Gives what the HTML path couldn't: pagination and preserved typography. ──

/// An in-memory PDF whose pages are `pageSize` (each drawn by `draw` between begin/endPDFPage), closed in every
/// case. nil if the context can't be made or `draw` gives up (returns false).
func pdfData(pageSize: CGSize, _ draw: (CGContext) -> Bool) -> Data? {
    let data = NSMutableData()
    var box = CGRect(origin: .zero, size: pageSize)
    guard let consumer = CGDataConsumer(data: data as CFMutableData),
          let ctx = CGContext(consumer: consumer, mediaBox: &box, nil) else { return nil }
    let done = draw(ctx)
    ctx.closePDF()
    return done ? data as Data : nil
}

/// NSAttributedString → multi-page PDF via NSLayoutManager (per-page text containers).
/// Draw into a PDF context with correct coordinate flip (flipped:true, no mirroring).
func attributedToPDF(_ attr: NSAttributedString, pageSize: CGSize, inset: CGFloat = 48,
                     cancelled: () -> Bool = { false }) -> Data? {
    let storage = NSTextStorage(attributedString: attr)
    let layout = NSLayoutManager(); storage.addLayoutManager(layout)
    let textSize = CGSize(width: pageSize.width - inset * 2, height: pageSize.height - inset * 2)
    return pdfData(pageSize: pageSize) { ctx in
        var glyph = 0, pages = 0
        while glyph < layout.numberOfGlyphs || pages == 0 {
            let container = NSTextContainer(size: textSize); container.lineFragmentPadding = 0
            layout.addTextContainer(container)
            let range = layout.glyphRange(for: container)   // how many glyphs fit on the page
            if range.length == 0 && pages > 0 { break }
            ctx.beginPDFPage(nil)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)
            ctx.saveGState()
            ctx.translateBy(x: inset, y: pageSize.height - inset); ctx.scaleBy(x: 1, y: -1)
            layout.drawBackground(forGlyphRange: range, at: .zero)
            layout.drawGlyphs(forGlyphRange: range, at: .zero)
            ctx.restoreGState()
            NSGraphicsContext.restoreGraphicsState()
            ctx.endPDFPage()
            glyph = NSMaxRange(range); pages += 1
            if pages >= 1000 { break }   // safety guard
            if pages & 0x7 == 0, cancelled() { return false }   // scrolled away → abort
        }
        return true
    }
}

/// doc/docx/rtf → PDF data. Document type by extension; page size from the document (paperSize),
/// else A4. NSAttributedString is main-thread-bound (WebKit importer) — call on main.
func docToPDF(_ url: URL, cancelled: () -> Bool = { false }) -> Data? {
    guard fileByteSize(url.path) <= kMaxOfficeBytes else { return nil }   // too big → native QL, no main-thread freeze
    let ext = fileExt(url.path)
    // A tiny .docx can declare a GB-sized document.xml — the main-thread parse would freeze; native QL takes it.
    if ext == "docx", (Zip(url.path)?.bound("word/document.xml") ?? 0) > kMaxOfficeBytes { return nil }
    let type: NSAttributedString.DocumentType = ext == "docx" ? .officeOpenXML
        : ext == "doc" ? .docFormat : .rtf
    var docAttrs: NSDictionary?
    guard let attr = try? NSAttributedString(url: url, options: [.documentType: type],
                                             documentAttributes: &docAttrs), attr.length > 0 else { return nil }
    if cancelled() { return nil }   // scrolled away during the (uncancellable) NSAttributedString parse
    let paper = (docAttrs?[NSAttributedString.DocumentAttributeKey.paperSize] as? NSValue)?.sizeValue
    let size = (paper.map { $0.width > 100 && $0.height > 100 } ?? false)
        ? CGSize(width: paper!.width, height: paper!.height) : CGSize(width: 595, height: 842)   // A4
    return attributedToPDF(attr, pageSize: size, cancelled: cancelled)
}

// ── PPTX → positional canvas: each slide rendered as a fixed-size <div> (EMU→px), shapes
// absolutely positioned by inline geometry (a:off/a:ext). Layout is preserved, text
// stays real HTML → selectable and copyable. Groups recomputed via coordinate
// transform (chOff/chExt), schemeClr colors resolved from theme, images inlined as base64.
// Members are read piecemeal straight from the zip (no extraction).

final class SlideCtx {
    let zip: Zip, theme: [String: String]   // theme: dk1/accent1.. → RRGGBB
    var media: [String: String] = [:]       // member → its picture class: an image reused on many slides is encoded once
    var mediaCSS = ""                       // one rule per picture, its data URI as the <img> content: the deck's only copy
    // layout / master member → what its slides inherit, parsed once: a deck's slides share a few layouts and one master
    var layouts: [String: (bg: String?, ph: [String: PptxPh])] = [:]
    var masters: [String: (bg: String?, ph: [String: PptxPh])] = [:]
    init(zip: Zip, theme: [String: String]) { self.zip = zip; self.theme = theme }
}
struct Rect { var x = 0.0, y = 0.0, w = 0.0, h = 0.0 }
// Group transform: absolute_EMU = off + local·scale. Composed for nested groups.
struct Tf {
    var ox = 0.0, oy = 0.0, sx = 1.0, sy = 1.0
    func apply(_ x: Double, _ y: Double, _ w: Double, _ h: Double) -> Rect {
        Rect(x: ox + x * sx, y: oy + y * sy, w: w * sx, h: h * sy)
    }
}
// Per-shape lookups scan the contiguous UTF-8 with memmem: an NSRegularExpression pass bridges to UTF-16 and
// walks every `.*?` char by char, ~10x slower on big slides. Each helper matches what its regex did on valid XML.

/// b[i] is not a word byte (regex \b against an ASCII name), or out of range.
private func notWord(_ b: UnsafeBufferPointer<UInt8>, _ i: Int) -> Bool {
    guard i >= 0, i < b.count else { return true }
    let c = b[i]
    return !(c >= 0x30 && c <= 0x39 || c >= 0x41 && c <= 0x5A || c >= 0x61 && c <= 0x7A || c == 0x5F || c >= 0x80)
}
/// Offset of the first `lit` in [from, to); with `name`, only where no word byte follows (`<a:p`, not `<a:pPr`).
private func xmlFind(_ b: UnsafeBufferPointer<UInt8>, _ lit: String, _ from: Int, to: Int? = nil, name: Bool = false) -> Int? {
    guard let base = b.baseAddress else { return nil }
    var lit = lit
    return lit.withUTF8 { l in
        let n = l.count, end = to ?? b.count, first = Int32(l[0])
        var i = from
        // memchr to the first byte + compare: Darwin's memmem costs more per call than a short needle saves
        while i + n <= end, let hit = memchr(base + i, first, end - i - n + 1) {
            let o = UnsafeRawPointer(base).distance(to: hit)
            if memcmp(base + o, l.baseAddress!, n) == 0, !name || notWord(b, o + n) { return o }
            i = o + 1
        }
        return nil
    }
}
/// Inner text of the `open`…`close` blocks, in order, at most `max`. An `open` without its ">" is a tag
/// name and also matches with attributes: "<a:p" behaves as `<a:p\b[^>]*>`.
func xmlBlocks(_ s: String, _ open: String, _ close: String, max: Int = .max) -> [String] {
    var s = s, out: [String] = []
    let named = !open.hasSuffix(">")
    s.withUTF8 { b in
        var i = 0
        while out.count < max, var o = xmlFind(b, open, i, name: named) {
            o += open.utf8.count
            if named { guard let gt = xmlFind(b, ">", o) else { break }; o = gt + 1 }
            guard let c = xmlFind(b, close, o) else { break }
            out.append(String(decoding: b[o..<c], as: UTF8.self)); i = c + close.utf8.count
        }
    }
    return out
}
/// The first `<tag …>` open tag, attributes included (`<p:ph type="title"/>`).
func xmlTag(_ s: String, _ tag: String) -> String? {
    var s = s
    return s.withUTF8 { b in
        guard let o = xmlFind(b, tag, 0, name: true), let gt = xmlFind(b, ">", o) else { return nil }
        return String(decoding: b[o...gt], as: UTF8.self)
    }
}
/// Non-empty value of `attr` on the first `<tag …>` that carries it — `<tag\b[^>]*\battr="([^"]+)"`.
func xmlAttr(_ s: String, _ tag: String, _ attr: String) -> String? {
    var s = s
    let key = attr + "=\""
    return s.withUTF8 { b in
        var i = 0
        while let o = xmlFind(b, tag, i, name: true) {
            guard let gt = xmlFind(b, ">", o) else { return nil }
            var a = o + tag.utf8.count
            while let k = xmlFind(b, key, a, to: gt) {
                let v = k + key.utf8.count
                if notWord(b, k - 1), let q = xmlFind(b, "\"", v), q > v { return String(decoding: b[v..<q], as: UTF8.self) }
                a = k + 1
            }
            i = gt
        }
        return nil
    }
}
private func emuAttr(_ s: String, _ tag: String, _ attr: String) -> Double? { xmlAttr(s, tag, attr).flatMap { Double($0) } }
private func fmt(_ d: Double) -> String { String(format: "%.1f", d) }

/// theme1.xml clrScheme → [slot: RRGGBB] (dk1/lt1/dk2/lt2/accent1-6/hlink). Placeholder names
/// (bg1/tx1/bg2/tx2) NOT hardcoded — supplied by the master's clrMap (see pptxResolvedTheme), since decks
/// often override (e.g. bg2=dk2 = tile background is purple, not white).
func pptxTheme(_ zip: Zip) -> [String: String] {
    var m: [String: String] = [:]
    guard let xml = zip.text("ppt/theme/theme1.xml"),
          let re = rx(#"<a:(dk1|lt1|dk2|lt2|accent[1-6]|hlink|folHlink)>(.*?)</a:\1>"#) else { return m }
    let ns = xml as NSString
    for mt in re.matches(in: xml, range: NSRange(location: 0, length: ns.length)) {
        let name = ns.substring(with: mt.range(at: 1)), inner = ns.substring(with: mt.range(at: 2))
        if let v = rxFirst(inner, #"<a:srgbClr val="([0-9A-Fa-f]{6})""#)
            ?? rxFirst(inner, #"lastClr="([0-9A-Fa-f]{6})""#) { m[name] = v.uppercased() }
    }
    return m
}
/// Master's clrMap (bg1/tx1/bg2/tx2/accent.. → theme slot), folded into theme: schemeClr val="bg2"
/// resolves directly via theme[val]. Without a master — the default OOXML map.
func pptxResolvedTheme(_ zip: Zip) -> [String: String] {
    var theme = pptxTheme(zip)
    var cmap: [String: String] = [:]
    if let m = zip.text("ppt/slideMasters/slideMaster1.xml"),
       let map = rxFirst(m, #"(<p:clrMap\b[^>]*/?>)"#) {
        for n in ["bg1", "tx1", "bg2", "tx2", "accent1", "accent2", "accent3", "accent4",
                  "accent5", "accent6", "hlink", "folHlink"] {
            if let slot = rxFirst(map, "\\b\(n)=\"([a-zA-Z0-9]+)\"") { cmap[n] = slot }
        }
    }
    if cmap.isEmpty { cmap = ["bg1": "lt1", "tx1": "dk1", "bg2": "lt2", "tx2": "dk2"] }
    for (n, slot) in cmap { if let hex = theme[slot] { theme[n] = hex } }
    return theme
}
/// Color node (srgbClr/schemeClr) → #RRGGBB. Shading (lumMod/tint) ignored in v1.
func pptxColor(_ node: String, _ theme: [String: String]) -> String? {
    if let v = xmlAttr(node, "<a:srgbClr", "val"), v.utf8.count == 6, v.allSatisfy(\.isHexDigit) { return "#" + v }
    if let s = xmlAttr(node, "<a:schemeClr", "val"), let hex = theme[s] { return "#" + hex }
    return nil
}
/// First <a:solidFill> within the string → #RRGGBB (shape fill / run color).
func pptxSolidColor(_ s: String, _ theme: [String: String]) -> String? {
    guard let fill = xmlBlocks(s, "<a:solidFill>", "</a:solidFill>", max: 1).first else { return nil }
    return pptxColor(fill, theme)
}
private func isDarkHex(_ hex: String) -> Bool {
    let h = hex.hasPrefix("#") ? String(hex.dropFirst()) : hex
    guard h.count == 6, let v = Int(h, radix: 16) else { return false }
    let r = Double((v >> 16) & 255), g = Double((v >> 8) & 255), b = Double(v & 255)
    return (0.299 * r + 0.587 * g + 0.114 * b) / 255 < 0.5
}

/// OOXML .rels XML → [rId: Target]. Single grammar; callers that already read a rels string use this,
/// pptxRelsMap wraps it with a file read.
func relsMap(fromXML xml: String) -> [String: String] {
    var m: [String: String] = [:]
    for rel in rxGroups(xml, #"<Relationship\b([^>]*)>"#) {
        if let id = rxFirst(rel, #"Id="([^"]+)""#), let tg = rxFirst(rel, #"Target="([^"]+)""#) { m[id] = tg }
    }
    return m
}
/// rId → Target from a .rels member (images, layout, master).
func pptxRelsMap(_ zip: Zip, _ name: String) -> [String: String] {
    zip.text(name).map(relsMap) ?? [:]
}
/// Zip member name of a Target relative to a folder inside the package ("../media/x" resolved).
func resolveRel(_ base: String, _ rel: String) -> String {
    String((("/" + base as NSString).appendingPathComponent(rel) as NSString).standardizingPath.dropFirst())
}
/// media file (Target relative to ppt/slides/) → the class of its <img>, whose base64 data-URI ctx.mediaCSS holds once for
/// every placement and rail clone. emf/wmf the browser can't draw → nil, and so is one past the deck's image budget —
/// judged on its inflated size before it is read, so a zip bomb stops here.
func pptxMediaClass(_ ctx: SlideCtx, _ target: String) -> String? {
    let path = resolveRel("ppt/slides", target)
    if let cls = ctx.media[path] { return cls }
    let mime = ["png": "image/png", "jpg": "image/jpeg", "jpeg": "image/jpeg", "gif": "image/gif",
                "svg": "image/svg+xml", "bmp": "image/bmp", "tif": "image/tiff", "tiff": "image/tiff",
                "webp": "image/webp"][fileExt(path)]
    guard let m = mime, ctx.mediaCSS.utf8.count + ctx.zip.bound(path) / 3 * 4 <= kMaxDeckImages,
          let data = ctx.zip.read(path) else { return nil }
    let cls = "m\(ctx.media.count)"
    // content, not a background: the <img> stays a replaced element and draws pixel for pixel as with src=
    ctx.mediaCSS += ".\(cls){content:url("
    ctx.mediaCSS += dataURI(m, data)   // appended, not interpolated: a multi-MB data URI is copied once
    ctx.mediaCSS += ")}"
    ctx.media[path] = cls
    return cls
}

/// Direct children of a container (spTree/grpSp) in document order: (tag, block). Balances nesting.
func pptxChildren(_ xml: String) -> [(String, String)] {
    var xml = xml, out: [(String, String)] = []
    xml.withUTF8 { b in
        var i = 0
        while let o = xmlFind(b, "<p:", i) {
            func named(_ t: String) -> Bool {
                let e = o + 3 + t.utf8.count
                return e <= b.count && memcmp(b.baseAddress! + o + 3, t, t.utf8.count) == 0 && notWord(b, e)
            }
            guard let tag = ["sp", "pic", "grpSp", "graphicFrame", "cxnSp"].first(where: named) else { i = o + 3; continue }
            let end = pptxMatchClose(b, tag, o)
            out.append((tag, String(decoding: b[o..<end], as: UTF8.self))); i = end
        }
    }
    return out
}
/// Index past the closing `</p:tag>`, balancing nested `<p:tag>` (groups nest).
private func pptxMatchClose(_ b: UnsafeBufferPointer<UInt8>, _ tag: String, _ start: Int) -> Int {
    var depth = 0, i = start
    while let o = xmlFind(b, "p:" + tag, i, name: true) {
        i = o + 2 + tag.utf8.count
        if o >= 2, b[o - 2] == 0x3C, b[o - 1] == 0x2F {   // </p:tag
            depth -= 1
            if depth == 0 { return xmlFind(b, ">", i).map { $0 + 1 } ?? b.count }
        } else if o >= 1, b[o - 1] == 0x3C { depth += 1 }   // <p:tag
    }
    return b.count
}

/// Shape xfrm (sp/pic/graphicFrame) → position+size (EMU) + rotation (deg).
func pptxXfrm(_ s: String) -> (x: Double, y: Double, w: Double, h: Double, rot: Double)? {
    guard let x = emuAttr(s, "<a:off", "x"), let y = emuAttr(s, "<a:off", "y"),
          let w = emuAttr(s, "<a:ext", "cx"), let h = emuAttr(s, "<a:ext", "cy") else { return nil }
    return (x, y, w, h, (emuAttr(s, "<a:xfrm", "rot") ?? 0) / 60000)
}
/// Group transform: composed with the outer tf (chOff/chExt → child coordinate system).
func pptxGroupTf(_ block: String, _ tf: Tf) -> Tf? {
    guard let g = xmlBlocks(block, "<a:xfrm", "</a:xfrm>", max: 1).first,
          let ox = emuAttr(g, "<a:off", "x"), let oy = emuAttr(g, "<a:off", "y"),
          let cx = emuAttr(g, "<a:ext", "cx"), let cy = emuAttr(g, "<a:ext", "cy"),
          let chx = emuAttr(g, "<a:chOff", "x"), let chy = emuAttr(g, "<a:chOff", "y"),
          let chcx = emuAttr(g, "<a:chExt", "cx"), let chcy = emuAttr(g, "<a:chExt", "cy"),
          chcx > 0, chcy > 0 else { return nil }
    let sgx = cx / chcx, sgy = cy / chcy
    return Tf(ox: tf.ox + ox * tf.sx - chx * sgx * tf.sx, oy: tf.oy + oy * tf.sy - chy * sgy * tf.sy,
              sx: sgx * tf.sx, sy: sgy * tf.sy)
}

private func pptxPosStyle(_ r: Rect, _ px: (Double) -> Double, bg: String? = nil, rot: Double = 0) -> String {
    var st = "position:absolute;left:\(fmt(px(r.x)))px;top:\(fmt(px(r.y)))px;"
        + "width:\(fmt(px(r.w)))px;height:\(fmt(px(r.h)))px;overflow:hidden"
    if let bg = bg { st += ";background:\(bg)" }
    if rot != 0 { st += ";transform:rotate(\(fmt(rot))deg)" }
    return st
}
/// Paragraph: alignment (algn) + runs (<a:r> with sz/b/i/u/color). Empty → zero width (line height).
/// `inherit`: a placeholder's defaults from its layout/master — alignment and size where the paragraph has none.
func pptxPara(_ p: String, _ ctx: SlideCtx, _ ptPx: Double, inherit: PptxPh? = nil) -> String {
    let algn = xmlAttr(p, "<a:pPr", "algn") ?? inherit?.algn
    let ta = ["ctr": "center", "r": "right", "just": "justify"][algn ?? ""] ?? "left"
    var runs = ""
    for r in xmlBlocks(p, "<a:r>", "</a:r>") {
        guard let t = xmlBlocks(r, "<a:t", "</a:t>", max: 1).first else { continue }
        let rPr = xmlTag(r, "<a:rPr") ?? "", full = xmlBlocks(r, "<a:rPr", "</a:rPr>", max: 1).first ?? ""
        let sz = emuAttr(rPr, "<a:rPr", "sz") ?? inherit?.sz ?? 1800
        var st = "font-size:\(fmt(sz / 100 * ptPx))px"
        if xmlAttr(rPr, "<a:rPr", "b") == "1" { st += ";font-weight:700" }
        if xmlAttr(rPr, "<a:rPr", "i") == "1" { st += ";font-style:italic" }
        if let u = xmlAttr(rPr, "<a:rPr", "u"), u == "sng" || u == "dbl" || u == "heavy" { st += ";text-decoration:underline" }
        if let col = pptxSolidColor(full, ctx.theme) { st += ";color:\(col)" }
        runs += "<span style=\"\(st)\">\(htmlEscape(decodeXMLEntities(t)))</span>"
    }
    return "<div style=\"text-align:\(ta);margin:0;line-height:1.15\">\(runs.isEmpty ? "&#8203;" : runs)</div>"
}
/// Shape txBody → vertically-aligned (anchor) stack of paragraphs.
func pptxTextBox(_ block: String, _ ctx: SlideCtx, _ ptPx: Double, inherit: PptxPh? = nil) -> String {
    guard let tb = xmlBlocks(block, "<p:txBody>", "</p:txBody>", max: 1).first else { return "" }
    let anchor = xmlAttr(block, "<a:bodyPr", "anchor") ?? inherit?.anchor ?? "t"
    let just = ["ctr": "center", "b": "flex-end"][anchor] ?? "flex-start"
    var inner = ""
    for p in xmlBlocks(tb, "<a:p", "</a:p>") { inner += pptxPara(p, ctx, ptPx, inherit: inherit) }
    return "<div style=\"display:flex;flex-direction:column;justify-content:\(just);"
        + "height:100%;box-sizing:border-box;padding:2px 6px\">\(inner)</div>"
}
/// graphicFrame with <a:tbl> → HTML table. Cells run through the same paragraph styler
/// (real font size/color/weight from rPr), cell fill taken from tcPr.
func pptxTableHTML(_ block: String, _ ctx: SlideCtx, _ ptPx: Double) -> String? {
    guard let tbl = xmlBlocks(block, "<a:tbl>", "</a:tbl>", max: 1).first else { return nil }
    var h = "<table class=\"pt\">"
    for tr in xmlBlocks(tbl, "<a:tr", "</a:tr>") {
        h += "<tr>"
        for tc in xmlBlocks(tr, "<a:tc", "</a:tc>") {
            let tcPr = xmlBlocks(tc, "<a:tcPr", "</a:tcPr>", max: 1).first ?? ""   // a self-closed tcPr has no fill
            let bg = pptxSolidColor(tcPr, ctx.theme).map { "background:\($0)" } ?? ""
            var cell = ""
            if let tb = xmlBlocks(tc, "<a:txBody>", "</a:txBody>", max: 1).first {
                for p in xmlBlocks(tb, "<a:p", "</a:p>") { cell += pptxPara(p, ctx, ptPx) }
            }
            h += "<td style=\"\(bg)\">\(cell)</td>"
        }
        h += "</tr>"
    }
    return h + "</table>"
}

/// Placeholder type → canonical key (title/ctrTitle → title).
private func pptxNormPh(_ t: String) -> String { t == "ctrTitle" ? "title" : t }
/// What a placeholder takes from its layout and master: geometry when it has no xfrm of its own, and the text
/// defaults it leaves out — vertical anchor, paragraph alignment, run size (hundredths of a point).
struct PptxPh {
    var xf: (x: Double, y: Double, w: Double, h: Double, rot: Double)?
    var anchor: String?, algn: String?, sz: Double?
    /// Each field from self, else from `under`.
    func over(_ under: PptxPh?) -> PptxPh {
        PptxPh(xf: xf ?? under?.xf, anchor: anchor ?? under?.anchor, algn: algn ?? under?.algn, sz: sz ?? under?.sz)
    }
}
/// A placeholder shape's inheritance: by idx, then by type, then the master's title/body text style.
func pptxPh(_ block: String, _ ph: [String: PptxPh]) -> PptxPh? {
    guard let tag = xmlTag(block, "<p:ph") else { return nil }
    let type = xmlAttr(tag, "<p:ph", "type").map(pptxNormPh) ?? "body"
    let byIdx = xmlAttr(tag, "<p:ph", "idx").flatMap { ph["idx:" + $0] }
    return (byIdx ?? PptxPh()).over(ph["type:" + type]).over(ph[type == "title" ? "style:title" : "style:body"])
}

/// graphicFrame chart → compact data table (series × categories). The chart itself (canvas) is
/// not drawn — data/labels matter more so numbers don't vanish from the preview; and they stay copyable.
func pptxChartHTML(_ block: String, _ ctx: SlideCtx, _ rels: [String: String]) -> String? {
    guard let rid = rxFirst(block, #"<c:chart\b[^>]*\br:id="([^"]+)""#), let tgt = rels[rid] else { return nil }
    guard let chart = ctx.zip.text(resolveRel("ppt/slides", tgt)) else { return nil }
    func pts(_ xml: String, _ tag: String) -> [String] {
        guard let cont = rxFirst(xml, "<c:\(tag)>(.*?)</c:\(tag)>") else { return [] }
        return rxGroups(cont, #"<c:pt\b[^>]*>.*?<c:v>(.*?)</c:v>"#).map(decodeXMLEntities)
    }
    let sers = rxGroups(chart, #"<c:ser>(.*?)</c:ser>"#)
    guard !sers.isEmpty else { return nil }
    let title = rxGroups(rxFirst(chart, #"<c:title>(.*?)</c:title>"#) ?? "", #"<a:t\b[^>]*>(.*?)</a:t>"#)
        .map(decodeXMLEntities).joined(separator: " ")
    let cats = pts(sers[0], "cat")
    let names = sers.map { rxGroups(rxFirst($0, #"<c:tx>(.*?)</c:tx>"#) ?? "", #"<c:v>(.*?)</c:v>"#).map(decodeXMLEntities).last ?? "" }
    let vals = sers.map { pts($0, "val") }
    let rows = max(cats.count, vals.map { $0.count }.max() ?? 0)
    guard rows > 0 else { return nil }
    var h = title.isEmpty ? "" : "<div class=\"ct\">\(htmlEscape(title))</div>"
    h += "<table class=\"pt pc\"><tr><td></td>"
    for n in names { h += "<td class=\"h\">\(htmlEscape(n))</td>" }
    h += "</tr>"
    for i in 0..<rows {
        h += "<tr><td class=\"h\">\(htmlEscape(i < cats.count ? cats[i] : ""))</td>"
        for v in vals { h += "<td>\(htmlEscape(i < v.count ? v[i] : ""))</td>" }
        h += "</tr>"
    }
    return h + "</table>"
}

/// Recursive walk of a container's shapes with transform tf; emit positional HTML.
func pptxEmit(_ xml: String, _ tf: Tf, _ ctx: SlideCtx, _ rels: [String: String],
              _ ph: [String: PptxPh],
              _ px: (Double) -> Double, _ ptPx: Double, depth: Int = 0, into body: inout String) {
    for (tag, block) in pptxChildren(xml) {
        // Own cNvPr only (a hidden child doesn't hide its group): OLE fallbacks etc.
        if xmlTag(block, "<p:cNvPr").flatMap({ xmlAttr($0, "<p:cNvPr", "hidden") }) == "1" { continue }
        if tag == "grpSp" {
            guard depth < 32, let g = pptxGroupTf(block, tf) else { continue }   // crafted deep nesting would blow the stack
            let inner = block.range(of: "</p:grpSpPr>").map { String(block[$0.upperBound...]) } ?? block
            pptxEmit(inner, g, ctx, rels, ph, px, ptPx, depth: depth + 1, into: &body)
            continue
        }
        let inherit = pptxPh(block, ph)
        guard let xf = pptxXfrm(block) ?? inherit?.xf else { continue }
        let r = tf.apply(xf.x, xf.y, xf.w, xf.h)
        switch tag {
        case "pic":
            guard let embed = xmlAttr(block, "<a:blip", "r:embed"),
                  let tgt = rels[embed], let cls = pptxMediaClass(ctx, tgt) else { continue }
            body += "<div style=\"\(pptxPosStyle(r, px, rot: xf.rot))\">"
                + "<img class=\"\(cls)\" style=\"width:100%;height:100%;object-fit:contain\"></div>"
        case "graphicFrame":
            guard let g = pptxTableHTML(block, ctx, ptPx) ?? pptxChartHTML(block, ctx, rels) else { continue }
            body += "<div style=\"\(pptxPosStyle(r, px))\">\(g)</div>"
        default:   // sp / cxnSp
            let fill = pptxSolidColor(xmlBlocks(block, "<p:spPr>", "</p:spPr>", max: 1).first ?? "", ctx.theme)
            body += "<div style=\"\(pptxPosStyle(r, px, bg: fill, rot: xf.rot))\">"
                + "\(pptxTextBox(block, ctx, ptPx, inherit: inherit))</div>"
        }
    }
}

/// Slide inheritance chain: background and placeholder map from its layout over its master, each part parsed once per deck.
func pptxChain(_ ctx: SlideCtx, _ rels: [String: String]) -> (bg: String?, ph: [String: PptxPh]) {
    guard let lt = rels.values.first(where: { $0.contains("slideLayout") }) else { return (nil, [:]) }
    let lp = resolveRel("ppt/slides", lt)
    if let chain = ctx.layouts[lp] { return chain }
    var chain: (bg: String?, ph: [String: PptxPh]) = (nil, [:])
    if let l = ctx.zip.text(lp) {
        let lrels = pptxRelsMap(ctx.zip, "ppt/slideLayouts/_rels/\((lp as NSString).lastPathComponent).rels")
        let master = lrels.values.first(where: { $0.contains("slideMaster") }).map { mt in
            let mp = resolveRel("ppt/slideLayouts", mt)
            let m = ctx.masters[mp] ?? ctx.zip.text(mp).map { (pptxBg(ctx, $0), pptxPhMap($0, over: [:])) } ?? (nil, [:])
            ctx.masters[mp] = m
            return m
        }
        chain = (pptxBg(ctx, l) ?? master?.bg, pptxPhMap(l, over: master?.ph ?? [:]))
    }
    ctx.layouts[lp] = chain
    return chain
}
/// Placeholder geometry map of a layout or master over the map it inherits, field by field. Keys idx:/type:, and
/// style: for the master's title/body text styles.
func pptxPhMap(_ xml: String, over inherited: [String: PptxPh]) -> [String: PptxPh] {
    var m = inherited
    /// First-level paragraph defaults of a list style (a placeholder's lstStyle, the master's title/body style).
    func level1(_ xml: String) -> PptxPh {
        let l1 = xmlBlocks(xml, "<a:lvl1pPr", "</a:lvl1pPr>", max: 1).first ?? ""   // the inside: its defRPr
        return PptxPh(algn: xmlAttr(xml, "<a:lvl1pPr", "algn"), sz: emuAttr(l1, "<a:defRPr", "sz"))
    }
    for (key, style) in [("style:title", "titleStyle"), ("style:body", "bodyStyle")] {   // a layout has no txStyles
        if let x = xmlBlocks(xml, "<p:\(style)>", "</p:\(style)>", max: 1).first { m[key] = level1(x) }
    }
    let tree = xmlBlocks(xml, "<p:spTree>", "</p:spTree>", max: 1).first ?? xml
    for (tag, block) in pptxChildren(tree) where tag == "sp" {
        guard let phTag = xmlTag(block, "<p:ph") else { continue }
        var own = xmlBlocks(block, "<a:lstStyle>", "</a:lstStyle>", max: 1).first.map(level1) ?? PptxPh()
        own.xf = pptxXfrm(block); own.anchor = xmlAttr(block, "<a:bodyPr", "anchor")
        let idx = xmlAttr(phTag, "<p:ph", "idx")
        var keys: [String] = idx.map { ["idx:" + $0] } ?? []
        if let t = xmlAttr(phTag, "<p:ph", "type") { keys.append("type:" + pptxNormPh(t)) } else if idx == nil { keys.append("type:body") }
        for k in keys { m[k] = own.over(m[k]) }
    }
    return m
}
/// A slide's, layout's or master's own <p:bg> (solidFill / bgRef schemeClr); nil leaves it to the next part of the chain.
func pptxBg(_ ctx: SlideCtx, _ xml: String) -> String? {
    guard let bg = xmlBlocks(xml, "<p:bg>", "</p:bg>", max: 1).first else { return nil }
    return pptxSolidColor(bg, ctx.theme) ?? pptxColor(bg, ctx.theme)
}

func pptxSlideOrder(_ zip: Zip) -> [String] {
    guard let pres = zip.text("ppt/presentation.xml"), let rels = zip.text("ppt/_rels/presentation.xml.rels"),
          let lst  = rxGroups(pres, #"<p:sldIdLst>(.*?)</p:sldIdLst>"#).first else { return [] }
    let ids = rxGroups(lst, #"r:id="([^"]+)""#)
    let target = relsMap(fromXML: rels)
    return ids.compactMap { target[$0] }.filter { $0.contains("slide") }.map { ($0 as NSString).lastPathComponent }
}

func pptxToHTML(_ path: String, cancelled: () -> Bool = { false }) -> String? {
    guard fileByteSize(path) <= kMaxOfficeBytes else { return nil }   // media inlined as base64 → gate on file size
    guard let zip = Zip(path), let pres = zip.text("ppt/presentation.xml"),
          let cx = emuAttr(pres, "<p:sldSz", "cx"), let cy = emuAttr(pres, "<p:sldSz", "cy"), cx > 0 else { return nil }
    let W = 960.0, scale = W / cx, H = cy * scale
    let px: (Double) -> Double = { $0 * scale }, ptPx = 12700.0 * scale   // 12700 EMU = 1pt
    let ctx = SlideCtx(zip: zip, theme: pptxResolvedTheme(zip))

    var body = "<div class=\"rail\" id=\"rail\"></div><div class=\"deck\">"
    for (i, name) in pptxSlideOrder(zip).prefix(kMaxSlides).enumerated() {
        if cancelled() { return nil }   // scrolled away → abort in-flight parse
        guard let xml = zip.text("ppt/slides/\(name)") else { continue }
        let rels = pptxRelsMap(zip, "ppt/slides/_rels/\(name).rels")
        let chain = pptxChain(ctx, rels)
        let bg = pptxBg(ctx, xml) ?? chain.bg ?? "#ffffff"
        let deflt = isDarkHex(bg) ? "#ffffff" : (ctx.theme["tx1"].map { "#" + $0 } ?? "#111111")
        body += "<div class=\"sw\"><div class=\"slide\" id=\"s\(i + 1)\" style=\"width:\(fmt(W))px;"
            + "height:\(fmt(H))px;background:\(bg);color:\(deflt)\">"
        pptxEmit(xmlBlocks(xml, "<p:spTree>", "</p:spTree>", max: 1).first ?? xml, Tf(), ctx, rels, chain.ph, px, ptPx, into: &body)
        body += "</div></div>"
    }
    body += "</div>"

    // Thumbnail rail as in PDF: clone slides and shrink via CSS scale (the clones' pictures are the same
    // mediaCSS classes — no image data copied). Click scrolls to the slide, the active one highlights on scroll.
    let rail = """
    (function(){var rail=document.getElementById('rail');
    var W=\(fmt(W)),H=\(fmt(H)),RAIL=180,PAD=44,K=152/W;
    var S=[].slice.call(document.querySelectorAll('.deck .slide'));
    var SW=[].slice.call(document.querySelectorAll('.deck .sw'));
    // Responsive: scale slides to the available width (window − rail) so they don't overlap it
    // and don't cause horizontal scroll. transform doesn't change the layout box → the .sw wrapper holds the size.
    function fit(){var k=Math.min(1,(window.innerWidth-RAIL-PAD)/W);
    SW.forEach(function(w,i){w.style.width=(W*k)+'px';w.style.height=(H*k)+'px';
    S[i].style.transform='scale('+k+')';});}
    window.addEventListener('resize',fit);fit();
    S.forEach(function(s,i){var t=document.createElement('div');t.className='thumb';
    var clip=document.createElement('div');clip.className='clip';
    clip.style.width=(W*K)+'px';clip.style.height=(H*K)+'px';
    var c=s.cloneNode(true);c.removeAttribute('id');c.style.transform='scale('+K+')';
    c.style.transformOrigin='top left';c.style.boxShadow='none';clip.appendChild(c);
    t.appendChild(clip);var n=document.createElement('span');n.className='tnum';n.textContent=i+1;
    t.appendChild(n);t.onclick=function(){SW[i].scrollIntoView({behavior:'smooth',block:'center'});};
    rail.appendChild(t);});
    var io=new IntersectionObserver(function(es){es.forEach(function(e){if(e.isIntersecting){
    var k=SW.indexOf(e.target);[].forEach.call(rail.children,function(c,j){c.classList.toggle('active',j===k);});
    }});},{rootMargin:'-45% 0px -45% 0px'});SW.forEach(function(w){io.observe(w);});})();
    """

    // The palette without kPageCSS's selectable body: the rail's cloned slides would copy their text twice.
    // The slides sit on the raised fill, the rail on the window background; shadows stay black in both
    // appearances, as the system draws them. The slides' own colors (background, text, table borders) are the deck's.
    let css = kPaletteCSS + """
    html,body{margin:0;background:var(--elevated);font-family:\(kSansFont)}
    .rail{position:fixed;left:0;top:0;bottom:0;width:180px;overflow-y:auto;box-sizing:border-box;
      background:var(--bg);border-right:1px solid var(--border);padding:14px 0;
      display:flex;flex-direction:column;align-items:center;gap:6px}
    .thumb{position:relative;cursor:pointer;padding:4px 22px 4px 6px;border-radius:4px}
    .thumb.active{background:var(--fill2)}
    .thumb .clip{overflow:hidden;border-radius:2px;box-shadow:0 1px 5px rgba(0,0,0,.6);
      outline:1px solid var(--border)}
    .thumb.active .clip{outline:2px solid var(--link)}
    .tnum{position:absolute;right:6px;top:50%;transform:translateY(-50%);
      color:var(--fg2);font:600 11px/1 \(kSansFont)}
    .deck{margin-left:180px;display:flex;flex-direction:column;align-items:center;gap:20px;padding:24px 22px}
    .sw{position:relative;flex:none}
    .slide{position:relative;overflow:hidden;border-radius:4px;box-shadow:0 3px 18px rgba(0,0,0,.55);
      transform-origin:top left;-webkit-user-select:text;user-select:text}
    .slide *{-webkit-user-select:text;user-select:text}
    .pt{border-collapse:collapse;width:100%;height:100%}
    .pt td{border:1px solid rgba(128,128,128,.35);padding:1px 6px;vertical-align:middle}
    .pt.pc td.h{font-weight:600}
    .ct{font-weight:600;margin-bottom:3px}
    ::selection{background:var(--sel)}
    """ + ctx.mediaCSS
    return htmlDoc(css, body: body, scripts: [rail])
}

/// docProps/app.xml → integer from <tag> (Slides for pptx, Pages for docx) without full extraction.
/// Office writes these counts on save — for "name | N" in the title.
func ooxmlCount(_ path: String, _ tag: String) -> Int? {
    guard let xml = Zip(path)?.text("docProps/app.xml"),
          let v = rxFirst(xml, "<\(tag)>(\\d+)</\(tag)>") else { return nil }
    return Int(v)
}

/// Office data → selectable HTML for TextWebHost. Pure dispatch: every renderer owns its own RAM gate
/// (xlsx = uncompressed worksheet size, pptx/xls = file size) and returns nil when too big / unparseable,
/// so nil → native QL and a monster file can't hang us.
func officeToHTML(_ path: String, cancelled: () -> Bool = { false }) -> String? {
    switch fileExt(path) {
    case "xlsx": return xlsxToHTML(path, cancelled: cancelled)
    case "xls":  return xlsToSheets(path, cancelled: cancelled).map(gridSheetsHTML)
    case "pptx": return pptxToHTML(path, cancelled: cancelled)
    default:     return nil
    }
}

// Markdown in the system palette — consistent style with the other hosts. Page colors and
// ::selection come from kPageCSS, which the page shell puts first.
var kMarkdownCSS: String { """
.md{max-width:820px;margin:0 auto;padding:28px 36px;font:15px/1.7 \(kSansFont);
  -webkit-user-select:text;user-select:text}
.md h1,.md h2,.md h3,.md h4{font-weight:600;line-height:1.3;margin:1.4em 0 .5em}
.md h1{font-size:1.9em;border-bottom:1px solid var(--border);padding-bottom:.3em}
.md h2{font-size:1.45em;border-bottom:1px solid var(--border);padding-bottom:.25em}
.md h3{font-size:1.2em}
.md a{color:var(--link);text-decoration:none}
.md code{background:var(--elevated);padding:.15em .4em;border-radius:5px;font:.88em \(kMonoFont)}
.md pre{background:var(--elevated);padding:14px 16px;border-radius:9px;overflow-x:auto;border:1px solid var(--border)}
.md pre code{background:none;padding:0;font-size:.86em;line-height:1.55}
.md table{border-collapse:collapse;margin:1em 0;display:block;overflow-x:auto}
.md th,.md td{border:1px solid var(--border);padding:7px 13px;text-align:left}
.md th{background:var(--elevated);font-weight:600}
.md tr:nth-child(even){background:var(--fill4)}
.md blockquote{border-left:3px solid var(--link);margin:1em 0;padding:.2em 0 .2em 16px;color:var(--fg2)}
.md hr{border:none;border-top:1px solid var(--border);margin:1.6em 0}
.md ul,.md ol{padding-left:1.5em}.md li{margin:.25em 0}
.md img{max-width:100%}
""" }

// ── .ipynb (Jupyter) → HTML: markdown cells via marked, code via hljs, outputs (stream/
// image/text/error with ANSI). Our own render like nbviewer, all bundled; the page shell's CSP keeps
// text/html outputs inert (their own <script>s don't run). ──
private func nbSource(_ v: Any?) -> String {
    if let a = v as? [String] { return a.joined() }
    if let s = v as? String { return s }
    return ""
}
private func stripANSI(_ s: String) -> String {   // traceback arrives with ANSI color
    guard let re = rx("\u{1b}\\[[0-9;]*m") else { return s }
    let ns = s as NSString
    return re.stringByReplacingMatches(in: s, range: NSRange(location: 0, length: ns.length), withTemplate: "")
}
private func nbOutput(_ o: [String: Any]) -> String {
    switch o["output_type"] as? String ?? "" {
    case "stream":
        let cls = (o["name"] as? String) == "stderr" ? "out err" : "out"
        return "<pre class=\"\(cls)\">\(htmlEscape(nbSource(o["text"])))</pre>"
    case "error":
        let tb = (o["traceback"] as? [String])?.joined(separator: "\n") ?? ""
        return "<pre class=\"out err\">\(htmlEscape(stripANSI(tb)))</pre>"
    case "execute_result", "display_data":
        let data = o["data"] as? [String: Any] ?? [:]
        for mime in ["image/png", "image/jpeg"] {   // base64 already: one string, or a list of lines
            if let v = data[mime], case let b64 = nbSource(v), !b64.isEmpty {
                return "<img class=\"out img\" src=\"data:\(mime);base64,\(b64.replacingOccurrences(of: "\n", with: ""))\">"
            }
        }
        if let svg = data["image/svg+xml"] {   // as an <img>: an image-mode SVG can't script or load anything
            return "<img class=\"out img\" src=\"\(dataURI("image/svg+xml", Data(nbSource(svg).utf8)))\">"
        }
        if let html = data["text/html"] { return "<div class=\"out htmlout\">\(nbSource(html))</div>" }
        if let plain = data["text/plain"] { return "<pre class=\"out\">\(htmlEscape(nbSource(plain)))</pre>" }
        return ""
    default: return ""
    }
}
/// Notebook body (cells + outputs) for the page shell (TextWebHost.showNotebook), which renders the
/// markdown cells with marked and highlights the code with hljs.
func ipynbBodyHTML(_ path: String) -> String? {
    guard let data = fileData(path, max: kMaxOfficeBytes),   // read and parsed whole → a huge notebook goes to native QL
          let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let cells = root["cells"] as? [[String: Any]] else { return nil }
    let meta = root["metadata"] as? [String: Any]
    let lang = (meta?["kernelspec"] as? [String: Any])?["language"] as? String
        ?? (meta?["language_info"] as? [String: Any])?["name"] as? String ?? "python"
    var body = "<div class=\"nb\">"
    for cell in cells {
        let src = nbSource(cell["source"])
        switch cell["cell_type"] as? String ?? "" {
        case "markdown":
            body += "<div class=\"mdcell\"><textarea class=\"mdsrc\" style=\"display:none\">\(htmlEscape(src))</textarea></div>"
        case "code":
            let n = (cell["execution_count"] as? Int).map(String.init) ?? " "
            body += "<div class=\"cell\"><div class=\"cin\">In [\(n)]</div>"
                + "<pre class=\"code\"><code class=\"language-\(lang)\">\(htmlEscape(src))</code></pre>"
            for o in cell["outputs"] as? [[String: Any]] ?? [] { body += nbOutput(o) }
            body += "</div>"
        default: break
        }
    }
    body += "</div>"
    return body
}
// Notebook chrome, scoped under .nb so it can share the page shell with the markdown/code views.
// stderr / a traceback: a red wash, its text half red, half label — pink on dark, deep red on light.
var kNotebookCSS: String { """
.nb{max-width:900px;margin:0 auto;padding:22px 26px;font:14px/1.5 \(kSansFont)}
.nb .md{max-width:none;margin:0;padding:0}
.mdcell{margin:6px 0 16px}.cell{margin:0 0 18px}
.cin{color:var(--fg2);font:600 11px/1 \(kMonoFont);margin-bottom:4px}
.nb .code{background:var(--elevated);border:1px solid var(--border);border-radius:8px;padding:12px 14px;overflow-x:auto;margin:0}
.nb .code code{background:none;padding:0;font:13px/1.5 \(kMonoFont)}
.out{margin:6px 0 0;padding:8px 12px;background:var(--fill4);border-radius:6px;font:12.5px/1.45 \(kMonoFont);white-space:pre-wrap;overflow-x:auto}
.out.err{background:color-mix(in srgb,var(--red) 10%,transparent);color:color-mix(in srgb,var(--red),var(--fg))}
.out.img{background:none;padding:0;max-width:100%;display:block}
.htmlout{white-space:normal}.htmlout table{border-collapse:collapse}
.htmlout td,.htmlout th{border:1px solid var(--border);padding:3px 8px}
""" }

