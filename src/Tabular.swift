import Foundation

// MARK: - Table/list viewers → selectable HTML for TextWebHost.
// csv/tsv/tab → grid; archives (zip/tar/gz/7z) → file tree. Both copyable.

// ── CSV/TSV → grid ──────────────────────────────────────────────────────────
// A long cell (e.g. a column header) won't blow out the table: max-width + ellipsis,
// full text stays in the DOM (copied whole) and in title (hover tooltip).
// Sticky header: column names stay visible while scrolling. Read prefix (1MB cap).

/// Delimiter from the first line — comma/tab/semicolon/pipe (European csv = ";").
func sniffDelimiter(_ text: String) -> Character {
    let firstLine = text.prefix { !$0.isNewline }
    var best: Character = ",", bestN = -1
    for d: Character in [",", "\t", ";", "|"] {
        let n = firstLine.reduce(0) { $1 == d ? $0 + 1 : $0 }
        if n > bestN { bestN = n; best = d }
    }
    return best
}

/// RFC4180 parse: quotes, "" as an escaped quote, delimiters/newlines inside quotes.
/// Scans Unicode SCALARS (4 bytes each) rather than Array(text) ([Character] is ~16 bytes each) — the
/// CSV structure is all ASCII, so the grapheme merge isn't needed; CRLF is handled explicitly.
func parseDelimited(_ text: String, delimiter: Character) -> [[String]] {
    var rows: [[String]] = [], row: [String] = [], field = ""
    var inQuotes = false, started = false
    let delim = delimiter.unicodeScalars.first!
    let s = Array(text.unicodeScalars)
    var i = 0
    while i < s.count {
        let c = s[i]
        if inQuotes {
            if c == "\"" {
                if i + 1 < s.count, s[i + 1] == "\"" { field.unicodeScalars.append("\""); i += 2; continue }
                inQuotes = false
            } else { field.unicodeScalars.append(c) }
            i += 1; continue
        }
        if c == "\"" { inQuotes = true; started = true }
        else if c == delim { row.append(field); field = ""; started = true }
        else if c == "\n" { row.append(field); rows.append(row); row = []; field = ""; started = false }
        else if c == "\r" {   // \r or \r\n — end of row (skip the paired \n)
            row.append(field); rows.append(row); row = []; field = ""; started = false
            if i + 1 < s.count, s[i + 1] == "\n" { i += 1 }
        } else { field.unicodeScalars.append(c); started = true }
        i += 1
    }
    if started || !field.isEmpty || !row.isEmpty { row.append(field); rows.append(row) }
    return rows
}

/// Is the text "essentially a table"? (GTFS stops.txt = csv in .txt). Count the delimiter PER LINE
/// (raw count, no CSV parsing — robust to truncation/quotes) and take the mode. Real csv:
/// ≥90% of lines have the same delimiter count. Prose: the count jumps around → no dominant mode.
/// The 0.1 margin absorbs rare lines with a comma inside quotes. mode ≥ 1 = at least 2 columns.
func looksTabular(_ text: String) -> Bool {
    let delim = sniffDelimiter(text)
    let lines = text.split(omittingEmptySubsequences: true, whereSeparator: { $0.isNewline }).prefix(50)
    guard lines.count >= 2 else { return false }
    var hist: [Int: Int] = [:]
    for line in lines { hist[line.reduce(0) { $1 == delim ? $0 + 1 : $0 }, default: 0] += 1 }
    guard let mode = hist.max(by: { $0.value < $1.value }), mode.key >= 1 else { return false }
    return Double(mode.value) / Double(lines.count) >= 0.9
}

func delimitedToHTML(_ path: String, rowLimit: Int = 5000) -> String? {
    guard let raw = readTextPrefix(path, maxBytes: kMaxPreviewBytes), !raw.isEmpty else { return nil }
    let ext = fileExt(path)
    let delim: Character = (ext == "tsv" || ext == "tab") ? "\t" : sniffDelimiter(raw)
    let rows = parseDelimited(raw, delimiter: delim)
    guard let header = rows.first else { return nil }
    let width = rows.map { $0.count }.max() ?? 0   // every row padded to the widest
    func cells(_ r: [String], _ tag: String) -> String { gridCells(width, tag) { $0 < r.count ? r[$0] : "" } }
    var body = "<thead><tr>\(cells(header, "th"))</tr></thead><tbody>"
    for r in rows.dropFirst().prefix(rowLimit) { body += "<tr>\(cells(r, "td"))</tr>" }
    body += "</tbody>"
    return htmlDoc(kDarkCSS + gridCSS(), body: "<table>\(body)</table>")
}

// ── Archive → file tree (zip/tar/gz/7z…) ────────────────────────────────────
// bsdtar (/usr/bin/tar) via libarchive lists the whole family in one call. nil =
// couldn't read (encrypted/corrupt/unsupported) → present falls back to the card.

/// File tree HTML + the file count (for the "name | N" title, so no second `tar` spawn). nil = couldn't read.
/// The listing is streamed: the first `entryLimit` entries (archive order) are kept, the rest only counted,
/// so a million-entry archive costs no more memory than a small one.
func archiveToHTML(_ path: String, entryLimit: Int = 10000, cancelled: () -> Bool) -> (html: String, count: Int)? {
    // tar -tvf line: perms links owner group SIZE mon day time/year name…
    struct Entry { let path: String; let isDir: Bool; let size: Int64 }
    var entries: [Entry] = [], fileCount = 0, pending = Data()
    func take(_ line: Substring) {
        let parts = line.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count >= 9 else { return }
        let isDir = parts[0].hasPrefix("d")
        if !isDir { fileCount += 1 }   // excludes directories, as the title expects
        guard entries.count < entryLimit else { return }
        entries.append(Entry(path: parts[8...].joined(separator: " "), isDir: isDir, size: Int64(parts[4]) ?? 0))
    }
    let ok = runTool("/usr/bin/tar", ["-tvf", path], cancelled: cancelled) { chunk in
        pending.append(contentsOf: chunk)
        guard let nl = pending.lastIndex(of: 0x0A) else { return true }
        String(decoding: pending[pending.startIndex..<nl], as: UTF8.self).split(separator: "\n").forEach(take)
        pending = Data(pending[pending.index(after: nl)...])   // the unfinished last line waits for the next chunk
        return true
    }
    String(decoding: pending, as: UTF8.self).split(separator: "\n").forEach(take)
    guard ok, !entries.isEmpty else { return nil }

    // Folders from the paths (a zip may list none of its own): each sums the files under it, shown when it's folded.
    final class Folder { var sub: [String: Folder] = [:]; var files: [(name: String, size: Int64)] = []; var count = 0; var size: Int64 = 0 }
    let root = Folder()
    var listed = 0
    for e in entries {
        var comps = e.path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard let last = comps.popLast() else { continue }
        if e.isDir { comps.append(last) }
        var f = root
        for c in comps {
            if f.sub[c] == nil { f.sub[c] = Folder() }
            f = f.sub[c]!
        }
        guard !e.isDir else { continue }
        f.files.append((last, e.size)); listed += 1
        var up = root
        up.count += 1; up.size += e.size
        for c in comps { up = up.sub[c]!; up.count += 1; up.size += e.size }
    }
    let size = { (n: Int64) in ByteCountFormatter.string(fromByteCount: n, countStyle: .file) }
    // The top level open, every folder below it folded to one line — a 7 000-file archive reads as its few folders.
    var body = "<div class=\"hdr\"><span>File</span><span class=\"sz\">Size</span></div>"
    func emit(_ f: Folder, _ path: String, _ depth: Int) {
        for name in f.sub.keys.sorted() {
            let d = f.sub[name]!, p = path + name + "/"
            let sum = d.count == 0 ? "empty" : "\(d.count) file\(d.count == 1 ? "" : "s") · \(size(d.size))"
            body += "<details\(depth == 0 ? " open" : "")><summary class=\"e dir\" style=\"--d:\(depth)\">"
                + "<span class=\"nm\" title=\"\(escAttr(p))\">\(htmlEscape(name))/</span><span class=\"sz\">\(sum)</span></summary>"
            emit(d, p, depth + 1)
            body += "</details>"
        }
        for file in f.files.sorted(by: { $0.name < $1.name }) {
            body += "<div class=\"e\" style=\"--d:\(depth)\"><span class=\"nm\" title=\"\(escAttr(path + file.name))\">"
                + "\(htmlEscape(file.name))</span><span class=\"sz\">\(size(file.size))</span></div>"
        }
    }
    emit(root, "", 0)
    if fileCount > listed { body += "<div class=\"more\">\(fileCount - listed) more files not listed</div>" }
    let css = kDarkCSS + """
    html,body{font:13px/1.6 \(kMonoFont)}
    .hdr{position:sticky;top:0;display:flex;justify-content:space-between;
      background:\(kTheme.elevated);padding:8px 16px;
      font:600 11px/1 \(kSansFont);letter-spacing:.06em;color:\(kTheme.fg2);
      text-transform:uppercase;border-bottom:1px solid \(kTheme.border)}
    .e{display:flex;justify-content:space-between;gap:24px;align-items:baseline;
      padding:2px 16px 2px calc(var(--d)*22px + 30px);white-space:nowrap}
    .e:hover{background:rgba(255,255,255,0.05)}
    .nm{overflow:hidden;text-overflow:ellipsis}
    summary{list-style:none;cursor:default}
    summary::-webkit-details-marker{display:none}
    .dir .nm{font-weight:600;color:\(kTheme.fg)}
    .e.dir{padding-left:calc(var(--d)*22px + 16px)}   /* its ▸ fills the 14px a file name is indented by */
    .dir .nm::before{content:"▸";display:inline-block;width:14px;color:\(kTheme.fg2)}
    details[open]>.dir .nm::before{content:"▾"}
    .sz{color:\(kTheme.fg2);font-variant-numeric:tabular-nums;flex:0 0 auto}
    .more{padding:8px 16px;color:\(kTheme.fg2);font-family:\(kSansFont)}
    """
    return (htmlDoc(css, body: body), fileCount)
}
