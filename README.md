# QuickLookDev

A full replacement for **Quick Look** on macOS — press the spacebar in Finder and
get a floating preview for **any** file, each type rendered by a dedicated host.

It grew out of a single annoyance: `.ts` / `.mts` files map to the MPEG
transport-stream UTI, so native Quick Look shows a blank "video" placeholder
instead of the TypeScript source. That UTI can't be overridden, so the only fix
was to stop relying on native Quick Look and render everything ourselves.

**Result:** spacebar on any file → a non-activating floating panel. Code gets
syntax highlighting + line numbers, documents get real pages, spreadsheets get a
grid, archives get a file tree, presentations get laid-out slides — and the text
stays **selectable and copyable** everywhere. Finder never loses focus, arrow
keys keep navigating the file list, and the panel follows along seamlessly;
with a few files selected, `←`/`→` page through just those.

**How it compares:** [QuickLookDev vs. stock Quick Look](docs/vs-quick-look.md) — what macOS
shows as a bare icon, raw text or mojibake, and what QuickLookDev shows instead.

> **Requires Accessibility permission** (it uses a `CGEventTap` to catch the
> spacebar before Finder does). It watches the Finder selection and renders local
> files; no telemetry. A previewed `.html` page loads what it references, but its
> scripts can't use fetch/XHR, sockets, beacons or forms to send data out (see
> [Rendering and security](#rendering-and-security) for the limit).

---

## What it can preview

| Type | Engine | What you get |
|---|---|---|
| **Code** (`.ts`/`.mts`/`.js`/`.py`/`.go`/`.rs`/`.swift`/… ~150 exts) | `WKWebView` + highlight.js | syntax highlighting, **line numbers**, select + `Cmd+A`/`Cmd+C` |
| **Text** (`.txt`/`.json`/`.xml`/`.yaml`/`.log`/…) | `WKWebView` | selectable text; minified JSON is auto-pretty-printed |
| **Developer files** (`.env`, `.gitignore`, `Dockerfile`, `Makefile`, `go.sum`, `.service`…) | `WKWebView` + highlight.js | dotfiles, extensionless files and extensions macOS doesn't know open as text when their content is text; a copy reads as what it copies (`settings.json.backup`, `nginx.conf.bak`, `app.log.1`, `notes.txt~`) |
| **Markdown** (`.md`/`.markdown`/…) | marked + highlight.js | rendered markdown (headings/tables/code), dark theme, copyable |
| **Jupyter** (`.ipynb`) | own renderer + marked/highlight.js | notebook cells: markdown, highlighted code, outputs (stdout, images, HTML tables, errors) |
| **Word** (`.doc`/`.docx`/`.rtf`) | `NSAttributedString` → paginated PDF → `PDFHost` | **real pages + thumbnail rail**, layout/tables/images preserved, copyable |
| **Spreadsheets** (`.xlsx`, `.xls`) | own OOXML / BIFF+OLE2 parser | Excel-style grid (column letters, row numbers, number/date formats), selectable text; `.xls` legacy binary too |
| **Presentations** (`.pptx`) | own positional renderer | **laid-out slides** (shapes/images/tables/charts positioned), theme colors, **thumbnail rail**, copyable |
| **CSV/TSV** (`.csv`/`.tsv`/`.tab`, and `.txt` that is really a table) | own parser | grid with sticky header, long cells clipped with tooltip, copyable |
| **Archives** (`.zip`/`.tar`/`.gz`/`.7z`/…) | `bsdtar` | **file tree** with sizes: the top level open, each folder below folded to one line with its file count and size, a click unfolds it |
| **Property lists** (`.plist`) | `plutil` | binary or XML plist → readable, highlighted XML |
| **Provisioning** (`.mobileprovision`/`.provisionprofile`) | `security cms -D` | CMS-wrapped plist decoded to readable XML |
| **PDF** | `PDFView` + own page rail | page map (every page in place from the first frame), pinch zoom, **rotate**, copyable; **scanned pages get an OCR text layer** (Vision), about a second a page, for the pages on screen — at once, and again whenever scrolling stops for a second; pages scrolled past aren't read, `Cmd+A` reads them all — upside-down and sideways scans too, and a scan lying sideways lights the Rotate button, which sets it upright in one click |
| **Icons** (`.ico`/`.icns`/`.cur`) | ImageIO → HTML | **every size** the file holds side by side, labelled, unsmoothed (a favicon's 16/32/48) |
| **SVG** | WebKit, as an `<img>` | drawn as a browser draws it (AppKit's own SVG renderer misdraws some files), fitted to the panel, zoom; its scripts don't run |
| **Images** (`.png`/`.jpg`/`.heic`/…) | `NSImageView` + VisionKit | **rotate** + **pinch zoom** (or `Cmd`+scroll), animated GIFs play; long screenshots / panoramas fit the panel width / height and scroll; **Live Text**: text in the image is selectable and copyable |
| **Audio / video** | `AVPlayerView` | autoplay, correct orientation, **rotate** (video), album art (audio) |
| **Folders & unsupported files** | info card | icon, size, type / item count, modified date (folder size fills in as it is summed: `> 12 GB` → `14.2 GB`); a folder with hidden items says how many, with the ⇧⌘. shortcut that toggles them |
| **Fonts** (`.ttf`/`.otf`/`.ttc`/`.woff`/`.woff2`) | own specimen page | glyphs, sample text, styles of the family; fonts over 24 MB go to native Quick Look |
| Everything else | `QLPreviewView` | native Quick Look generators (iWork / …) |

The title bar shows a detail per type: `name | 42` lines (code/text), files
(archives), pages (PDF/Word), slides (`.pptx`), `1920×1080` (images), sizes (icons),
`3:45` (media).

Common controls across hosts: pinch / `Cmd`+scroll zoom, double-click to reset
zoom, a toolbar with **Open with…**, **Copy / share** (copy file, copy path, open
in Telegram), and **Rotate** for images/video/PDF (the button, or a two-finger rotate on the trackpad — a quarter turn per gesture).

## What it can't do (limitations)

The full list of what is rendered here, what is handed to native Quick Look and why, and where the
installed parts live: [docs/files-and-layout.md](docs/files-and-layout.md).

- **macOS only.** It's built on AppKit, Quick Look, PDFKit, AVKit and a
  `CGEventTap`. There is no cross-platform story.
- **Word pages are re-paginated, not the original layout.** `.doc`/`.docx` are
  flow documents with no stored page breaks; we lay them out with the Cocoa text
  system, so page boundaries are ours, not Word's. Complex tables and some
  advanced formatting render approximately. Large documents parse on the main
  thread (an `NSAttributedString` constraint) and can briefly stutter.
- **No in-preview search (`Cmd+F`).** The panel is intentionally never key
  (Finder keeps keyboard focus), so a search field can't take typed input without
  breaking the focus model. Not implemented.
- **Presentations: charts show data, not the chart.** `.pptx` chart frames are
  rendered as their underlying data tables (nothing hidden, still copyable);
  SmartArt and vector chart visuals are not drawn. Color shading (tint/shade)
  and some inherited master styles are approximated. Capped at 50 slides.
- **`.ts`/`.mts` are always treated as TypeScript**, never as MPEG transport
  streams — by design (see below). If you actually preview transport streams,
  this is the wrong tool.
- **Text is read in its own encoding** up to a 1 MB cap per file (previews the head
  of huge files rather than loading everything into RAM): UTF-8, UTF-16 (with or
  without a BOM), and legacy code pages — Cyrillic (Windows-1251, KOI8-R, DOS 866),
  Western and Central European, Greek, Turkish, Baltic, Hebrew, Arabic, Vietnamese,
  Thai, Chinese (GBK, Big5), Japanese (Shift_JIS, EUC-JP), Korean — picked by which
  reading looks most like text. Checked on one sample per code page; a short file
  with few non-ASCII letters can still be read in a wrong one.
- **Images: long ones scroll, they don't shrink.** An image more than 3× taller
  (wider) than the panel's aspect is fitted to the panel width (height), top-
  (left-) aligned, never enlarged past one image pixel per screen pixel, and
  scrolled with two fingers; double-click returns to that fit. The panel keeps
  its usual size. Every image is decoded in full for display — one over 100 MP as a
  100 MP copy, without Live Text. **Rotate** turns the view,
  it makes no rotated copy of the bitmap.
- **Folder sizes fill in.** The item count and date show at once; the size
  follows: the last size seen for that folder this session, or a growing lower
  bound `> 18.4 GB · 43 items` while the walk runs, then the exact figure. The
  walk stops as soon as you move to another file / close the panel. The size is
  bytes on disk with each hard-linked file counted once and other volumes not
  entered (what `du -x` says), so it can be below Finder's.
- **Hidden items are pointed out.** The item count is what Finder shows; dotfiles
  and other hidden entries add a line — `3 hidden items · ⇧⌘. toggles them in
  Finder` — unless Finder is set to always show hidden files.
- **Several folders selected → one card with the totals.** `3 folders`, items
  and size summed over all of them (a hard link shared between them counts
  once), no date. Anything selected inside a selected folder — list view's
  `Cmd+A` also selects the contents of expanded folders — is already part of it
  and doesn't count again.
- **A few files selected → page through them.** Up to 10 files (no folders):
  the first one, `←`/`→` go through the selected ones only (round the ends), the
  title says `2 of 5 · name`. Finder's selection stays as it is; `↑`/`↓` are
  Finder's and move it.
- **More files, or files with folders → one card counting them.** `327 files,
  36 folders`, the four biggest kinds (`81 text files · 63 PDFs · 61 images ·
  44 archives · 78 other`), the size summed like a folder's, the dates from
  oldest to newest. All of Downloads (363 items) shows in 0.9 s: reading each
  selected item from Finder costs ~1.5 ms; the same selection again opens at once.
  Icon and gallery views show Accessibility only the items on screen (27 of 300
  after `Cmd+A`), so there several selected items are read through AppleScript
  instead: exact, ~5 ms an item (300 files in 0.6–1.9 s). A lone item is AX's only
  right after a plain arrow key (it leaves exactly one selected): stepping stays as
  fast as in list view, Space or a click costs AppleScript's ~70 ms.
- **Not verified: the selection in Recents and in Finder windows on another
  Space.** The selection is read through Accessibility from the focused file
  view; verified in icon, list, column and gallery views, the Desktop, a second
  tab, search results and when switching between Finder windows. Elsewhere an
  item may not expose its file to AX — then the AppleScript fallback answers,
  untested there too. A file an editor has just saved by replacing it (TextMate,
  atomic writes) is one such item: Finder's AX names the deleted original until
  it rebuilds the row, and the fallback answers (verified in list view).
- Not sandboxed, not notarized, no App Store distribution. It's a local developer
  tool that needs Accessibility rights.

---

## Quick start

```bash
git clone https://github.com/rblyz/QuickLookDev.git && cd QuickLookDev
./qldev.sh install
```

After installing:

1. macOS asks once for Accessibility: **System Settings → Privacy & Security → Accessibility →
   QuickLookDev**, turn it on.
2. That's it: the daemon waits for the grant and starts within a couple of seconds.
3. The first time Accessibility can't name the selected file (one an editor has just saved), macOS asks to let
   QuickLookDev control Finder: **Allow**, then press Space again (the press that raised the dialog opens nothing;
   other files keep opening while it waits). Refused, such files don't open until it is turned on in
   **System Settings → Privacy & Security → Automation → QuickLookDev → Finder**.

It installs as `/Applications/QuickLookDev.app` — a background agent with no Dock icon, so the
Accessibility list and Activity Monitor show it by name and icon; the process is `qldev`.

Turned off or deleted from the list, it waits quietly — macOS asks again only after the next install. To bring it back,
turn it on, or **+** → Applications → QuickLookDev.

To remove it: `./qldev.sh uninstall` first, then delete QuickLookDev from the Accessibility list. A daemon whose grant
is taken away while it runs has its event taps refused by macOS, which drops every event they pass on; qldev
notices and exits on the next event, but stopping it first never puts input at risk.

No external apps or dependencies are required — syntax highlighting and markdown
are rendered by bundled `highlight.js` + `marked` (installed alongside the daemon).

## How it works

One process (`qldev`): a `CGEventTap` + a non-activating floating panel with a
**multi-host dispatcher** — a full replacement for native Quick Look, not an
overlay on top of it.

1. The spacebar is intercepted by the event tap, which runs on its own thread and
   never waits for the UI. If focus isn't in a text field, the space is swallowed,
   the Finder selection is fetched once (Accessibility, AppleScript as a fallback,
   off the tap thread) and the preview for the selected file is shown — of **any**
   type. While the panel is open, Finder's selection notifications make it follow
   at once (mouse clicks too), with a 1 s poll as a safety net; with it closed,
   Finder is neither observed nor polled.
2. The dispatcher picks a host by file type (see the table above).
3. The panel is shown via `orderFrontRegardless()` — **without activating** the
   process: Finder keeps focus, arrow keys navigate the file list, and the panel
   follows (paging through a few selected files, the tap keeps `←`/`→`). The panel is **never key** — so the spacebar and arrows are always
   ours, while text selection is done with the mouse or `Cmd+A`, and `Cmd+C`
   copies through a bridge — both only with the cursor over a text/PDF preview
   or an image with recognised text (over a native Quick Look preview of a text
   file, `Cmd+C` alone: it copies the whole text);
   elsewhere they stay Finder's (select all / copy files). Pinch zoom and `Cmd`+scroll over the panel are caught by a second
   event tap (the gesture arrives as an `NSEventTypeGesture` before Finder sees it),
   enabled only while the panel is on screen — with it closed, only key presses
   pass through the daemon.

`.ts`/`.mts` are rendered directly (highlight.js) with no native fallback: the
UTI `.ts` → MPEG can't be overridden and an app extension is beaten by the
system's `Movie.qlgenerator`, so self-rendering is the only path — proven
experimentally.

### Rendering and security

All HTML-rendered previews share one long-lived `WKWebView` (`TextWebHost`):

- **Code, text, plists, markdown and notebooks** render inside a page shell that
  is loaded once: highlight.js and marked are parsed once per shell, and each file
  is pushed in as data (`callAsyncJavaScript` arguments), so arrowing through a
  folder doesn't re-ship ~160 KB of JS per file. Spreadsheets, slides, archives
  and fonts are whole documents of their own; the shell is reloaded on the next
  code/markdown file.
- **Generated previews run only our own scripts.** Every page we build carries a
  Content-Security-Policy with a fresh per-document nonce on our `<script>`s and
  `default-src 'none'`: raw HTML inside a `.md` / `.ipynb` (inline `<script>`,
  `onerror=` handlers, `javascript:` links) stays inert, nothing is fetched
  (images only from inline `data:`), and links don't navigate. Notebook
  `text/html` outputs that need their own scripts (plotly, bokeh…) therefore
  render inert, and remote images in markdown don't load.
- **A local `.html` / `.htm` renders like in a browser, with sending shut**: its
  layout, its scripts and whatever it references — local or remote images,
  styles, fonts, CDN scripts — load. Every dedicated way a script sends data is shut: `fetch`
  / XHR, WebSocket, `sendBeacon` / `ping` and popups are blocked by a content rule
  list, and forms and links can't leave local files, so the page can't swap
  itself for a remote one either. Read access is scoped to the file's folder;
  WebKit's file-origin rules keep the script from reading neighbouring files'
  bytes. The web view uses a non-persistent data store wiped before every page, and
  a page starts with Web Storage cleared — even what the page before wrote on its way out.
  The limit: loading a remote resource is itself a request — its server sees
  your IP and that the page was opened, and a script could put data into the
  address of an image it adds.

## Project layout

The daemon is split into modules in `src/` (a single Swift target, compiled by glob):

| File | Purpose |
|---|---|
| `src/main.swift` | Entry point: single-instance flock, event taps on their own thread + watchdog, run loop |
| `src/Config.swift` | Constants (paths, timings, Carbon `kVK_*` keycodes) + global state |
| `src/HTML.swift` | System theme → CSS, font stacks, `htmlDoc` (CSP + nonce) / `htmlEscape` helpers, grid cells, icon-size and SVG pages |
| `src/Logging.swift` | Rotating file log |
| `src/Selection.swift` | Finder selection via Accessibility (AppleScript fallback), followed by AX notifications only while the panel is open, frontmost-app tracking |
| `src/Classification.swift` | `hostKind`/`codeLanguage`/`isCodeFile` + panel sizing + format helpers |
| `src/Hosts.swift` | Hosts: `Zoomable`, Image/PDF (+ page rail, OCR text layer)/InfoCard/TextWeb (+ its code/markdown page shell) + toolbar |
| `src/Office.swift` | zip reader, docx/doc→PDF, xlsx→grid, pptx→slides, markdown, ipynb |
| `src/XLS.swift` | legacy `.xls`: OLE2 compound file + BIFF records → grid |
| `src/Font.swift` | font specimen page |
| `src/Tabular.swift` | csv/tsv→grid, archives→file tree |
| `src/FloatingPreview.swift` | Non-activating panel, dispatcher by file type |
| `src/EventTap.swift` | Key + zoom tap callbacks + show/refresh/close |
| `qldev.sh` | `build` / `install` / `uninstall` (generates the LaunchAgent, installs assets) |
| `assets/` | highlight.js + marked (self-rendering, copied into the app's `Resources`); the syntax palette is inlined in `HTML.swift` |
| `icon/` | the app icon: `qldev.svg` (source) and `qldev.icns` |
| `Package.swift` | Manifest for IDE/SourceKit only (module context); the real build is `qldev.sh` |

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

## Stable code signature (grant survives rebuilds)

Ad-hoc signing changes the cdhash on every rebuild, which drops the Accessibility
grant. The fix is a self-signed `qldev-sign` identity in the login keychain:
the designated requirement is tied to the cert leaf, not the cdhash, so the grant
survives any rebuild. `qldev.sh build` signs with it **automatically** (default
`QLDEV_IDENTITY=qldev-sign`); you don't need to set anything if the
certificate is already in the keychain.

If the certificate doesn't exist, create it via the CLI (LibreSSL needs legacy p12
algorithms, otherwise `security import` complains about the MAC):

```bash
openssl req -x509 -newkey rsa:2048 -keyout key.pem -out cert.pem -days 3650 -nodes \
  -subj "/CN=qldev-sign" \
  -addext "basicConstraints=critical,CA:true" \
  -addext "keyUsage=critical,digitalSignature" \
  -addext "extendedKeyUsage=critical,codeSigning"
openssl pkcs12 -export -macalg sha1 -certpbe PBE-SHA1-3DES -keypbe PBE-SHA1-3DES \
  -inkey key.pem -in cert.pem -out qldev-sign.p12 -passout pass:qldev -name qldev-sign
security import qldev-sign.p12 -k ~/Library/Keychains/login.keychain-db -P qldev -A -T /usr/bin/codesign
```

On the first build after this, macOS asks for your login keychain password on behalf of
`codesign` ("codesign wants to access key … in your keychain"): enter it and choose
**Always Allow**, or every build asks again.

A self-signed cert doesn't pass policy trust (`find-identity -p codesigning` won't
list it — that's normal), but `codesign` still signs with it and TCC matches by the
designated requirement. Grant Accessibility (and Finder Automation) once and rebuilds keep the grant.

## Requirements

- macOS 15+ (tested on Tahoe 26.7)
- Xcode Command Line Tools (Swift 6)
- Accessibility permission for QuickLookDev
- Automation permission for QuickLookDev → Finder (asked on first need)

No external apps or dependencies — everything is bundled.

## License

[MIT](LICENSE) © Ruslan Blyzniuk. The bundled `assets/` (highlight.js, marked)
carry their own permissive licenses — keep their headers intact.
