# QuickLookDev

A Quick Look replacement for macOS developers: press Space in Finder to preview code with highlighting, Markdown, notebooks, Office files, PDFs with OCR, archives, icons and dotfiles.

**Finder keeps focus.** Arrow keys keep walking the file list, the preview follows, and the text in it is selectable and copyable.

> macOS maps `.ts` to the MPEG transport-stream type, so Quick Look shows an icon instead of your TypeScript — and that mapping can't be overridden. Markdown shows as raw `#` and `**`, notebooks and dotfiles get a bare icon, archives can't be looked into. QuickLookDev takes over the spacebar and renders every file itself.

![TypeScript in Quick Look and in QuickLookDev](docs/screenshots/typescript.png)

## Install

```bash
git clone https://github.com/rblyz/QuickLookDev.git && cd QuickLookDev && ./qldev.sh install
```

1. macOS asks once for Accessibility: **System Settings → Privacy & Security → Accessibility → QuickLookDev**, turn it on. The daemon waits for the grant and starts within a couple of seconds.
2. The first time Accessibility can't name the selected file (one an editor has just saved), macOS asks to let QuickLookDev control Finder: **Allow**, then press Space again.

No external apps or dependencies — highlight.js and marked are bundled. It installs as `/Applications/QuickLookDev.app`, a background agent with no Dock icon; the process is `qldev`.

To remove it: `./qldev.sh uninstall` first, then delete QuickLookDev from the Accessibility list.

## Quick Look vs. QuickLookDev

Same file, spacebar in Finder. Stock Quick Look on macOS 26.7 with no third-party Quick Look extensions on the left, QuickLookDev on the right. The full comparison, including where the two are on par: [docs/vs-quick-look.md](docs/vs-quick-look.md).

### Markdown, rendered

Headings, tables and highlighted code blocks instead of raw `#`, `|` and `**`.

![README.md in Quick Look and in QuickLookDev](docs/screenshots/markdown.png)

### Jupyter notebooks

Cells with rendered markdown, highlighted code and their outputs: stdout, HTML tables, charts, errors. Quick Look shows an icon.

![A notebook in Quick Look and in QuickLookDev](docs/screenshots/notebook.png)

### Dotfiles and config files

`.env`, `.gitignore`, `Dockerfile`, `Makefile`, `.toml`, `.service`, `go.sum` — any file that is text opens as text with line numbers, highlighted where the language is known.

![.env in Quick Look and in QuickLookDev](docs/screenshots/dotenv.png)

### Backups read as the file they copy

`settings.json.backup`, `nginx.conf.bak`, `dump.sql.old`, `app.log.1`, `notes.txt~` preview as JSON, nginx config, SQL, a log. Minified JSON is pretty-printed.

![settings.json.backup in Quick Look and in QuickLookDev](docs/screenshots/backup.png)

### Archives as a file tree — and where they came from

The tree without extracting: each folder folds to one line with its file count and size and unfolds on a click. A strip under the title names the site and the app a download came from, with a link to the page.

![A zip in Quick Look and in QuickLookDev](docs/screenshots/archive.png)

### Every icon size

`.icns`, `.ico`, `.cur`: every size up to 256×256 side by side and labelled, one pixel to one point — a missing or blurry small size shows at once. Larger sizes are listed by name.

![An .icns in Quick Look and in QuickLookDev](docs/screenshots/icons.png)

### Text in legacy encodings

Windows-1251, KOI8-R, UTF-16 without a BOM, Shift_JIS, GBK, Big5 and more are detected and read in their own encoding instead of as mojibake.

![A Windows-1251 text file in Quick Look and in QuickLookDev](docs/screenshots/encoding.png)

## What it previews

| Type | What you get |
|---|---|
| **Code** — `.ts`, `.js`, `.py`, `.go`, `.rs`, `.swift`, … ~150 extensions | syntax highlighting, line numbers, a wrap toggle |
| **Text** — `.txt`, `.json`, `.xml`, `.yaml`, `.log`, … | selectable text in its own encoding; minified JSON pretty-printed |
| **Developer files** — `.env`, `.gitignore`, `Dockerfile`, `Makefile`, `go.sum`, `.service`, … | highlighted text; copies (`.bak`, `.backup`, `.orig`, `.1`, `~`) read as the file they copy |
| **Markdown** | rendered: headings, tables, highlighted code |
| **Jupyter** `.ipynb` | cells: markdown, highlighted code, outputs (stdout, images, HTML tables, errors) |
| **Word** `.doc`, `.docx`, `.rtf` | real pages with a thumbnail rail, tables and images preserved |
| **Spreadsheets** `.xlsx`, `.xls` | an Excel-style grid: column letters, row numbers, number and date formats |
| **Presentations** `.pptx` | laid-out slides with theme colors and a thumbnail rail |
| **CSV / TSV** | a grid with a sticky header |
| **Archives** `.zip`, `.tar`, `.gz`, `.7z`, … | a file tree with sizes, folders folded |
| **Property lists** `.plist`, `.mobileprovision` | binary or CMS-wrapped plists as readable, highlighted XML |
| **PDF** | page rail, pinch zoom, rotate; scanned pages get an OCR text layer |
| **Images** | rotate, pinch zoom, animated GIFs, long screenshots scroll, Live Text |
| **Icons** `.ico`, `.icns`, `.cur` | every size up to 256×256 side by side; larger ones listed |
| **SVG** | drawn as a browser draws it; its scripts don't run |
| **Fonts** `.ttf`, `.otf`, `.ttc`, `.woff`, `.woff2` | a specimen: glyphs, sample text, the family's styles |
| **Audio / video** | autoplay, rotate (video), album art (audio) |
| **Folders** | size on disk, item count, hidden items |
| Everything else | the native Quick Look view inside the panel (iWork, …) |

The title bar shows a counter per type: `name | 42` lines, files in an archive, pages, slides, `1920×1080`, icon sizes, `3:45`.

What is rendered here, what is handed to native Quick Look and why, and where the installed parts live: [docs/files-and-layout.md](docs/files-and-layout.md).

## Built for the keyboard

- **Finder never loses focus** — the panel never activates, so `↑`/`↓` keep walking the list and the preview follows, without a click
- **A few files selected** — up to 10: `←`/`→` page through just those, the title says `2 of 5 · name`
- **Many files, or files with folders** — one card counting them: `327 files, 36 folders`, the biggest kinds, the summed size, the date range
- **Copy from any preview** — select with the mouse or `Cmd+A`, copy with `Cmd+C`, in code, documents, spreadsheets, slides, PDFs and text in images
- **Zoom and rotate** — pinch or `Cmd`+scroll, double-click to reset; a two-finger rotate turns images, video and PDFs a quarter per gesture
- **Toolbar** — Open with…, copy the file or its path, share

## Safe by default

- **Local only** — it reads the Finder selection and renders local files. No network calls of its own, no telemetry
- **Generated previews run only their own scripts** — raw HTML inside Markdown or a notebook stays inert, nothing is fetched
- **HTML pages can't send data out** — fetch/XHR, WebSocket, beacons, popups and forms are blocked; read access is scoped to the page's folder
- **Hostile files get a capped preview or the info card**, never a hang or a crash: zip bombs, cyclic OLE sector chains, huge images, named pipes

The limit for HTML pages and the rest of the security model: [docs/how-it-works.md](docs/how-it-works.md#rendering-and-security).

## Limitations

- **macOS only** — built on AppKit, Quick Look, PDFKit, AVKit and a `CGEventTap`
- **`.ts` / `.mts` are always TypeScript**, never MPEG transport streams — by design
- **Word pages are re-paginated** — `.doc`/`.docx` store no page breaks, so page boundaries are the Cocoa text system's, not Word's
- **No `Cmd+F`** — the panel is never key, so Finder keeps keyboard focus, and a search field can't take typed input
- **`.pptx` charts show their data**, not the chart; SmartArt isn't drawn; capped at 50 slides
- **Text previews read the first 1 MB** of a file
- **Not sandboxed, not notarized**, not on the App Store — a local developer tool that needs Accessibility

Every limit in detail: [docs/limitations.md](docs/limitations.md).

## Managing the daemon

```bash
./qldev.sh build             # rebuild the binary only
./qldev.sh install           # build + LaunchAgent + assets; no log
./qldev.sh install --debug   # the same, with a log: events, errors, event-tap call counts every 30 s
./qldev.sh uninstall         # full removal — run it BEFORE removing qldev from Accessibility

tail -f ~/Library/Logs/qldev.log       # debug install only
tail -f ~/Library/Logs/qldev.out.log   # debug install only: process stdout/stderr
killall qldev                # restart (KeepAlive brings it back)
```

Rebuilding keeps the Accessibility grant when the build is signed with a stable self-signed identity: [docs/how-it-works.md](docs/how-it-works.md#stable-code-signature-grant-survives-rebuilds).

## How it works

One process, `qldev`: a `CGEventTap` catches the spacebar before Finder does, reads the Finder selection through Accessibility (AppleScript as a fallback) and shows a non-activating floating panel. A dispatcher picks a renderer by file type. The architecture, the rendering and security model and the source layout: [docs/how-it-works.md](docs/how-it-works.md).

## Requirements

- macOS 15+ (tested on Tahoe 26.7)
- Xcode Command Line Tools (Swift 6)
- Accessibility permission for QuickLookDev
- Automation permission for QuickLookDev → Finder (asked on first need)

## License

[MIT](LICENSE) © Ruslan Blyzniuk. The bundled `assets/` (highlight.js, marked) carry their own permissive licenses — keep their headers intact.
