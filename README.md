# QuickLookDev

**Quick Look for code on Mac** — view `.ts` TypeScript files, Markdown, JSON, YAML, Jupyter notebooks and dotfiles with the spacebar in Finder. One app replaces the spacebar preview: no Quick Look plugins to collect.

> macOS maps `.ts` to MPEG video, so Quick Look shows an icon instead of your TypeScript, and the mapping can't be overridden. Markdown shows as raw `#` and `**`; notebooks, dotfiles and archives get an icon. QuickLookDev takes over the spacebar in Finder, renders these itself and hands the rest to Quick Look inside its own panel.

![TypeScript in Quick Look and in QuickLookDev](docs/screenshots/typescript.png)

## Why it beats stock Quick Look

- **TypeScript `.ts` / `.mts`** — the source with highlighting and line numbers, not a bare icon
- **Markdown out of the box** — headings, tables, highlighted code; no separate Markdown extension to install
- **Notebooks, dotfiles, `.bak` copies, archives** — the content, where Quick Look shows a bare icon
- **Text recognition beyond images** — Apple's Live Text covers images; QuickLookDev also gives scanned PDF pages a text layer, even pages scanned upside down or sideways
- **Long screenshots stay readable** — a full-page capture fits the panel's width and scrolls, instead of shrinking into a strip too small to read; zoom shows the real pixels, not a reduced copy
- **Russian and other legacy encodings** — a Windows-1251 or KOI8-R file reads as Russian, not as mojibake; Greek, Hebrew, Arabic, Thai, Chinese, Japanese and Korean code pages too
- **Finder keeps focus** — arrow keys keep walking the list and the preview follows; text is selectable and copyable in every preview that shows text
- **The details in the title** — line count, image pixels, pages, slides, icon sizes, duration; and where a download came from

## Install

```bash
git clone https://github.com/rblyz/QuickLookDev.git && cd QuickLookDev && ./qldev.sh install
```

1. macOS asks once for Accessibility: **System Settings → Privacy & Security → Accessibility → QuickLookDev**, turn it on. The daemon waits for the grant and starts within a couple of seconds.
2. The first time Accessibility can't name the selection (a big folder in icon or gallery view, a file an editor has just saved), macOS asks to let QuickLookDev control Finder: **Allow**, then press Space again.

It builds from source with the Xcode Command Line Tools; nothing else to install — highlight.js and marked are bundled. It installs as `/Applications/QuickLookDev.app`, a background agent with no Dock icon; the process is `qldev`.

To remove it: `./qldev.sh uninstall` first, then delete QuickLookDev from the Accessibility list.

## Quick Look vs. QuickLookDev

Same file, spacebar in Finder. Stock Quick Look on macOS 26.7 with no third-party Quick Look extensions on the left, QuickLookDev on the right. The full comparison, including where the two are on par: [docs/vs-quick-look.md](docs/vs-quick-look.md).

### Markdown, rendered — no plugin needed

Headings, tables and highlighted code blocks instead of raw `#`, `|` and `**`, out of the box: no separate Quick Look extension to find and install.

![README.md in Quick Look and in QuickLookDev](docs/screenshots/markdown.png)

### Jupyter notebooks

Cells with rendered markdown, highlighted code and their outputs: stdout, HTML tables, charts, errors. Quick Look shows an icon.

![A notebook in Quick Look and in QuickLookDev](docs/screenshots/notebook.png)

### Dotfiles and config files

`.env`, `.gitignore`, `Dockerfile`, `Makefile`, `.toml`, `.service`, `go.sum` open as text with line numbers, highlighted where the language is known: by the extension, or by the name for `Dockerfile`, `Makefile` and `.env`.

![.env in Quick Look and in QuickLookDev](docs/screenshots/dotenv.png)

### Backups read as the file they copy

`settings.json.backup`, `nginx.conf.bak`, `dump.sql.old`, `app.log.1`, `notes.txt~` preview as JSON, nginx config, SQL, a log. Minified JSON is pretty-printed.

![settings.json.backup in Quick Look and in QuickLookDev](docs/screenshots/backup.png)

### Archives as a file tree — and where they came from

The tree without extracting: each folder folds to one line with its file count and size and unfolds on a click. A strip under the title names the site and the app a download came from, with a link to the page.

![A zip in Quick Look and in QuickLookDev](docs/screenshots/archive.png)

### Long screenshots, readable

A full-page screenshot — here 2880×11452 — fits the panel's width, sharp, and scrolls with two fingers. Quick Look shrinks the whole page into a narrow strip where no text can be read.

Zoom shows the real pixels: images up to 200 MP are decoded in full ([limits](docs/limitations.md)). Quick Look keeps a 24 MB copy of a 115 MP page that needs 460 MB at full size. Closing the panel gives the memory back within seconds.

![A full-page screenshot in Quick Look and in QuickLookDev](docs/screenshots/long-screenshot.png)

### Every icon size

`.icns`, `.ico`, `.cur`: every size up to 256×256 side by side and labelled, one pixel to one point — a missing or blurry small size shows at once. Larger sizes are listed by name.

![An .icns in Quick Look and in QuickLookDev](docs/screenshots/icons.png)

### Russian text, not mojibake

An old `readme.txt` in Windows-1251, KOI8-R or DOS 866 reads as Russian; Greek, Hebrew, Arabic, Thai, CJK and more are detected per file ([details](docs/limitations.md)).

![A Windows-1251 text file in Quick Look and in QuickLookDev](docs/screenshots/encoding.png)

### Text in scanned PDFs

Quick Look's Live Text reads images only. QuickLookDev also recognises the text on scanned PDF pages — the pages on screen, about a second a page — so it can be selected and copied line by line. A page scanned upside down or sideways is read too, and the lit Rotate button sets it upright in one click.

## What it previews

| Type | What you get |
|---|---|
| **Code** — `.ts`, `.js`, `.py`, `.go`, `.rs`, `.swift`, … 167 extensions | line numbers, a wrap toggle; syntax highlighting for 129 of them |
| **Text** — `.txt`, `.json`, `.xml`, `.yaml`, `.log`, … | selectable text in its own encoding; minified JSON pretty-printed |
| **Developer files** — `.env`, `.gitignore`, `Dockerfile`, `Makefile`, `go.sum`, `.service`, … | text with line numbers, highlighted where the language is known; copies (`.bak`, `.backup`, `.orig`, `.1`, `~`, …) read as the file they copy |
| **Markdown** | rendered: headings, tables, highlighted code |
| **Jupyter** `.ipynb` | cells: markdown, highlighted code, outputs (stdout, images, HTML tables, errors) |
| **Word** `.doc`, `.docx`, `.rtf` | real pages with a thumbnail rail; tables and images kept |
| **Spreadsheets** `.xlsx`, `.xls` | an Excel-style grid: column letters, row numbers, number and date formats |
| **Presentations** `.pptx` | laid-out slides with theme colors and a thumbnail rail |
| **CSV / TSV** | a grid with a sticky header |
| **Archives** `.zip`, `.tar`, `.gz`, `.7z`, … | a file tree with sizes, folders folded |
| **Property lists** `.plist`, `.mobileprovision` | binary or CMS-wrapped plists as readable, highlighted XML |
| **PDF** | page rail, pinch zoom, rotate; scanned pages get a text layer (OCR) |
| **Images** | rotate, pinch zoom, animated GIFs, long screenshots scroll, Live Text |
| **Icons** `.ico`, `.icns`, `.cur` | every size up to 256×256 side by side; larger ones listed |
| **SVG** | drawn as a browser draws it; its scripts don't run |
| **Web pages** `.html`, `.htm` | the page as a browser draws it, its sending blocked |
| **Fonts** `.ttf`, `.otf`, `.ttc`, `.woff`, `.woff2` | a specimen: glyphs, sample text, the family's styles |
| **Audio / video** | autoplay, rotate (video), album art (audio) |
| **Folders** | size on disk, item count, hidden items |
| Everything else | the native Quick Look view inside the panel (iWork, …) |

What is rendered here, what is handed to native Quick Look and why, and where the installed parts live: [docs/files-and-layout.md](docs/files-and-layout.md).

## Small things that add up

| | |
|---|---|
| **Counters in the title** | `rateLimiter.ts \| 36` lines, `express-master.zip \| 216` files, pages of a PDF or Word file, slides, `1920×1080` for an image, `7 sizes` for an icon, `3:45` for audio and video |
| **Where a download came from** | a strip under the title: the app that saved it, the date and the site, with a link to the page |
| **Finder keeps focus** | the panel never activates, so `↑`/`↓` keep walking the list and the preview follows, without a click |
| **A few files selected** | up to 10: `←`/`→` page through just those, the title says `2 of 5 · name` |
| **Many files, or files with folders** | one card counting them: `327 files, 36 folders`, the biggest kinds, the summed size, the date range |
| **Folders** | size on disk, filling in as it's summed; how many hidden items, with the ⇧⌘. shortcut that shows them |
| **Copy from the preview** | with the cursor over it: select with the mouse or `Cmd+A`, copy with `Cmd+C` — code, documents, spreadsheets, slides, PDFs, text in images |
| **Wrap toggle** | for code and text, in the title bar, remembered |
| **Zoom and rotate** | pinch or `Cmd`+scroll, double-click to reset; a two-finger rotate turns images, video and PDFs a quarter per gesture |
| **Toolbar** | open in the default app, copy the file, copy its path; with Telegram installed, open in Telegram (the file is copied, you paste it into the chat) |

## Safe by default

- **Local only** — it reads the Finder selection and renders local files. No network calls of its own, no telemetry
- **Generated previews run only their own scripts** — raw HTML inside Markdown or a notebook stays inert, nothing is fetched
- **HTML pages have their sending shut** — fetch/XHR, WebSocket, beacons, popups and forms are blocked; read access is scoped to the page's folder. Remote images, styles and scripts a page references still load
- **Hostile files get a capped preview or the info card**, never a hang or a crash: zip bombs, cyclic OLE sector chains, huge images, named pipes

What a local HTML page can still do, and the rest of the security model: [docs/how-it-works.md](docs/how-it-works.md#rendering-and-security).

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
./qldev.sh build             # rebuild and replace the app; killall qldev runs the new build
./qldev.sh install           # build + LaunchAgent + assets; no log
./qldev.sh install --debug   # the same, with a log: events, errors, event-tap call counts every 30 s
./qldev.sh uninstall         # full removal (see Install)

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
