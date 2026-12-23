import Foundation

// MARK: - Legacy .xls (BIFF8) reader — OLE2/CFB container + BIFF records → SheetGrid.
// No external deps. Produces the same copyable grid as xlsx (Excel chrome, number formats).
// Covers the common cell records (LABELSST/RK/MULRK/NUMBER/LABEL/FORMULA/BOOLERR) and the
// shared-string table with CONTINUE handling. Rich-string formatting runs are skipped.

private let kEndOfChain = 0xFFFFFFFE, kFreeSect = 0xFFFFFFFF

// ── OLE2 Compound File Binary ──────────────────────────────────────────────
private struct CFB {
    let bytes: Data   // the file, mapped: only the sectors of the tables and of the stream asked for are read
    var sectorSize = 512, miniSize = 64, miniCutoff = 4096
    var fat: [Int] = [], miniFat: [Int] = [], miniStream: [UInt8] = []
    var dir: [(name: String, type: Int, start: Int, size: Int)] = []
}

private func cfbParse(_ bytes: Data) -> CFB? {
    let head = [UInt8](bytes.prefix(512))   // u16/u32 read [UInt8]: the header and each table sector are copied, never the file
    guard bytes.count > 512, head[0] == 0xD0, head[1] == 0xCF,
          head[2] == 0x11, head[3] == 0xE0 else { return nil }
    // The spec allows 512/4096-byte sectors and 64-byte mini sectors; anything else is damage, and a wild shift overflows.
    guard [9, 12].contains(u16(head, 30)), u16(head, 32) == 6 else { return nil }
    var c = CFB(bytes: bytes)
    c.sectorSize = 1 << u16(head, 30); c.miniSize = 64; c.miniCutoff = u32(head, 56)
    let ss = c.sectorSize
    // Counts and chains come from the file: none may claim more sectors than the file holds (cycles, 4 GB counts).
    let sectors = bytes.count / ss
    let numFat = min(u32(head, 44), sectors), firstDir = u32(head, 48)
    let firstMiniFat = u32(head, 60), numMiniFat = min(u32(head, 64), sectors)
    let firstDifat = u32(head, 68), numDifat = min(u32(head, 72), sectors)
    func off(_ n: Int) -> Int { (n + 1) * ss }   // the header fills sector -1: 512 bytes, or a whole 4096-byte one (v4)
    func sector(_ n: Int) -> [UInt8] { [UInt8](bytes[off(n)..<off(n) + ss]) }

    // DIFAT: 109 header entries + chained DIFAT sectors → FAT sector list.
    var difat: [Int] = (0..<109).map { u32(head, 76 + $0 * 4) }
    var ds = firstDifat, g = 0
    while ds != kEndOfChain, ds != kFreeSect, g <= numDifat, off(ds) + ss <= bytes.count {
        let sec = sector(ds), entries = ss / 4 - 1
        for i in 0..<entries { difat.append(u32(sec, i * 4)) }
        ds = u32(sec, entries * 4); g += 1
    }
    // FAT
    var fat: [Int] = []; fat.reserveCapacity(numFat * ss / 4)
    for fs in difat.prefix(numFat) where fs != kFreeSect && off(fs) + ss <= bytes.count {
        let sec = sector(fs)
        for i in 0..<(ss / 4) { fat.append(u32(sec, i * 4)) }
    }
    c.fat = fat
    // Directory entries (128 bytes each).
    let db = chain(bytes, fat, from: firstDir, size: ss, base: ss); var i = 0
    while i + 128 <= db.count {
        let nameLen = min(u16(db, i + 64), 64), type = Int(db[i + 66])   // the name field is 64 bytes, with its NUL
        let units = stride(from: 0, to: max(0, nameLen - 2) - 1, by: 2).map { UInt16(u16(db, i + $0)) }
        c.dir.append((String(decoding: units, as: UTF16.self), type, u32(db, i + 116), u32(db, i + 120)))
        i += 128
    }
    // Mini-stream (root, type 5) + mini-FAT (its sectors are FAT-chained too, read as u32 links).
    if let root = c.dir.first(where: { $0.type == 5 }) {
        c.miniStream = chain(bytes, fat, from: root.start, size: ss, base: ss, limit: root.size)
    }
    let mf = chain(bytes, fat, from: firstMiniFat, size: ss, base: ss, hops: numMiniFat)
    c.miniFat = stride(from: 0, to: mf.count, by: 4).map { u32(mf, $0) }
    return c
}

/// The bytes of a sector chain, at most `limit`: `next` links each sector to the following one, sector n is the `size` bytes
/// at `base + n*size` of `data`. A cycle or a link out of the data ends it (by default after as many hops as it holds sectors).
private func chain<D: RandomAccessCollection<UInt8>>(_ data: D, _ next: [Int], from start: Int, size: Int, base: Int,
                                                     hops: Int? = nil, limit: Int? = nil) -> [UInt8] where D.Index == Int {
    var out: [UInt8] = [], s = start, g = 0, left = limit ?? .max
    if let limit { out.reserveCapacity(min(limit, data.count)) }   // a stream can be most of the file: one buffer, not one per doubling
    while left > 0, s >= 0, s < next.count, g <= (hops ?? data.count / size), base + s * size + size <= data.count {
        let o = base + s * size, n = min(size, left)
        out.append(contentsOf: data[o..<o + n]); left -= n; s = next[s]; g += 1
    }
    return out
}

private func cfbStream(_ c: CFB, _ name: String) -> [UInt8]? {
    guard let e = c.dir.first(where: { $0.type == 2 && $0.name == name }) else { return nil }
    return e.size >= c.miniCutoff ? chain(c.bytes, c.fat, from: e.start, size: c.sectorSize, base: c.sectorSize, limit: e.size)
                                  : chain(c.miniStream, c.miniFat, from: e.start, size: c.miniSize, base: 0, limit: e.size)
}

// ── BIFF helpers ───────────────────────────────────────────────────────────
/// `cch` characters at `o`, 8-bit or UTF-16 by `wide`, and where they end. `bounds` (where an SST's CONTINUE records
/// start): a run crossing one goes on after a fresh flag byte. Data ending early ends the string; a lone surrogate half
/// (an emoji split by a record, or damage) becomes U+FFFD, not a crash.
private func biffStr(_ b: [UInt8], _ o: Int, _ cch: Int, wide: Bool, bounds: Set<Int> = []) -> (text: String, end: Int) {
    var units: [UInt16] = [], i = o, wide = wide
    for _ in 0..<cch {
        if bounds.contains(i) { guard i < b.count else { break }; wide = b[i] & 1 != 0; i += 1 }
        if wide { guard i + 1 < b.count else { break }; units.append(UInt16(u16(b, i))); i += 2 }
        else { guard i < b.count else { break }; units.append(UInt16(b[i])); i += 1 }
    }
    return (String(decoding: units, as: UTF16.self), i)
}
private func readDouble(_ b: [UInt8], _ o: Int) -> Double {
    o + 8 <= b.count ? Double(bitPattern: UInt64(truncatingIfNeeded: u64(b, o))) : 0
}
private func decodeRK(_ rk: UInt32) -> Double {
    let div100 = (rk & 1) != 0, isInt = (rk & 2) != 0
    let v = isInt ? Double(Int32(bitPattern: rk & 0xFFFFFFFC) >> 2)
                  : Double(bitPattern: UInt64(rk & 0xFFFFFFFC) << 32)
    return div100 ? v / 100 : v
}

/// Shared string table: SST + CONTINUE payloads concatenated, `bounds` = where each CONTINUE starts. Handles
/// char data spanning a record boundary, where the continuation begins with a fresh compression-flag byte.
/// Rich/ext bytes are skipped.
private func parseSST(_ flat: [UInt8], _ bounds: Set<Int>) -> [String] {
    guard flat.count >= 8 else { return [] }
    let unique = u32(flat, 4), end = flat.count
    var p = 8, out: [String] = [], count = 0
    while count < unique, p + 3 <= end {
        let cch = u16(flat, p), grbit = Int(flat[p + 2])
        p += 3
        var cRun = 0, cbExt = 0
        if grbit & 0x08 != 0, p + 2 <= end { cRun = u16(flat, p); p += 2 }   // rich runs
        if grbit & 0x04 != 0, p + 4 <= end { cbExt = u32(flat, p); p += 4 }   // ext (phonetic)
        let s = biffStr(flat, p, cch, wide: grbit & 1 != 0, bounds: bounds)
        p = s.end + cRun * 4 + cbExt   // skip formatting runs + phonetic data
        out.append(s.text); count += 1
    }
    return out
}

// ── Workbook stream → sheets ───────────────────────────────────────────────
func xlsToSheets(_ path: String, rowLimit: Int = 5000, cancelled: () -> Bool = { false }) -> [SheetGrid]? {
    // Mapped and parsed in place: the workbook stream is the only heap copy of the file.
    guard let data = fileData(path, max: kMaxOfficeBytes, options: .mappedIfSafe),
          let cfb = cfbParse(data), let wb = cfbStream(cfb, "Workbook") ?? cfbStream(cfb, "Book") else { return nil }
    return biffParse(wb, rowLimit: rowLimit, cancelled: cancelled)
}

private func biffParse(_ b: [UInt8], rowLimit: Int, cancelled: () -> Bool) -> [SheetGrid]? {
    let n = b.count
    var boundsheets: [(pos: Int, name: String)] = []
    var xfIfmt: [Int] = [], formats: [Int: String] = [:], sst: [String] = []

    // Globals substream: BOUNDSHEET / XF / FORMAT / SST until the first EOF.
    var o = 0
    while o + 4 <= n {
        let type = u16(b, o), len = u16(b, o + 2), d = o + 4
        guard d + len <= n else { break }
        if type == 0x000A { o = d + len; break }   // EOF of globals
        switch type {
        case 0x0085 where d + 8 <= n:   // BOUNDSHEET
            let cch = Int(b[d + 6]), flags = Int(b[d + 7])
            boundsheets.append((u32(b, d), biffStr(b, d + 8, cch, wide: flags & 1 != 0).text))
        case 0x00E0 where d + 4 <= n:   // XF → number-format index
            xfIfmt.append(u16(b, d + 2))
        case 0x041E where d + 5 <= n:   // FORMAT → custom code for ifmt
            formats[u16(b, d)] = biffStr(b, d + 5, u16(b, d + 2), wide: Int(b[d + 4]) & 1 != 0).text
        case 0x00FC:   // SST (+ CONTINUE)
            var flat = Array(b[d..<d + len]), bounds = Set<Int>(), p = d + len
            while p + 4 <= n, u16(b, p) == 0x003C {
                let l = u16(b, p + 2); bounds.insert(flat.count); flat.append(contentsOf: b[p + 4..<min(p + 4 + l, n)]); p += 4 + l
            }
            sst = parseSST(flat, bounds); o = p; continue
        default: break
        }
        o += 4 + len
    }
    guard !boundsheets.isEmpty else { return nil }

    // Per-cell formatting is a plain array lookup + formatNum — no re-parsing the code per cell.
    let kinds = numFmtKinds(xfIfmt, formats)
    func num(_ v: Double, _ xf: Int) -> String {
        formatNum(v, numFmt(kinds, xf))   // Double overload — no round-trip
    }

    var sheets: [SheetGrid] = []
    for bs in boundsheets {
        var cells: [Int: [Int: String]] = [:], maxCol = 0, maxRow = -1
        func put(_ row: Int, _ col: Int, _ v: String) {
            guard !v.isEmpty, row <= rowLimit, col >= 0 else { return }
            cells[row, default: [:]][col] = v
            if col > maxCol { maxCol = col }; if row > maxRow { maxRow = row }
        }
        var p = bs.pos, seen = 0
        while p + 4 <= n {
            seen += 1
            if seen & 0x3FFF == 0, cancelled() { return nil }   // scrolled away → abort in-flight parse
            let type = u16(b, p), len = u16(b, p + 2), d = p + 4
            guard d + len <= n else { break }
            if type == 0x000A { break }   // EOF of this sheet substream
            switch type {
            case 0x00FD where len >= 10:   // LABELSST
                let isst = u32(b, d + 6)
                if isst >= 0, isst < sst.count { put(u16(b, d), u16(b, d + 2), sst[isst]) }
            case 0x027E where len >= 10:   // RK
                put(u16(b, d), u16(b, d + 2), num(decodeRK(UInt32(truncatingIfNeeded: u32(b, d + 6))), u16(b, d + 4)))
            case 0x00BD where len >= 6:    // MULRK (run of RK cells in one row)
                let row = u16(b, d); var col = u16(b, d + 2), k = d + 4
                while k + 6 <= d + len - 2 {
                    put(row, col, num(decodeRK(UInt32(truncatingIfNeeded: u32(b, k + 2))), u16(b, k)))
                    k += 6; col += 1
                }
            case 0x0203 where len >= 14:   // NUMBER
                put(u16(b, d), u16(b, d + 2), num(readDouble(b, d + 6), u16(b, d + 4)))
            case 0x0204 where len >= 9:    // LABEL (inline unicode)
                put(u16(b, d), u16(b, d + 2), biffStr(b, d + 9, u16(b, d + 6), wide: Int(b[d + 8]) & 1 != 0).text)
            case 0x0205 where len >= 8:    // BOOLERR
                put(u16(b, d), u16(b, d + 2), b[d + 7] != 0 ? "#ERR" : (b[d + 6] != 0 ? "TRUE" : "FALSE"))
            case 0x0006 where len >= 14:   // FORMULA (result 8 bytes; 0xFFFF marker = non-numeric)
                let row = u16(b, d), col = u16(b, d + 2)
                if b[d + 12] == 0xFF, b[d + 13] == 0xFF {
                    switch b[d + 6] {
                    case 1: put(row, col, b[d + 8] != 0 ? "TRUE" : "FALSE")
                    case 2: put(row, col, "#ERR")
                    case 0:   // string result → next STRING record
                        let no = p + 4 + len
                        if no + 4 <= n, u16(b, no) == 0x0207, no + 7 <= n {
                            put(row, col, biffStr(b, no + 7, u16(b, no + 4), wide: Int(b[no + 6]) & 1 != 0).text)
                        }
                    default: break
                    }
                } else {
                    put(row, col, num(readDouble(b, d + 6), u16(b, d + 4)))
                }
            default: break
            }
            p += 4 + len
        }
        if maxRow >= 0 {
            var rows: [[Int: String]] = []
            for r in 0...min(maxRow, rowLimit) { rows.append(cells[r] ?? [:]) }
            sheets.append(SheetGrid(name: bs.name, rows: rows, maxCol: maxCol))
        }
    }
    return sheets.isEmpty ? nil : sheets
}
