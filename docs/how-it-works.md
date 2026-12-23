# How QuickLookDev works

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
2. The dispatcher picks a host by file type (see [What it previews](../README.md#what-it-previews)).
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

## Renderers

Every type, the engine behind it and what it shows:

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
| **Icons** (`.ico`/`.icns`/`.cur`) | ImageIO → HTML | **every size** up to 256×256 side by side, labelled, unsmoothed (a favicon's 16/32/48); larger sizes listed by name — at 256 pt they'd look the same |
| **SVG** | WebKit, as an `<img>` | drawn as a browser draws it (AppKit's own SVG renderer misdraws some files), fitted to the panel, zoom; its scripts don't run |
| **Images** (`.png`/`.jpg`/`.heic`/…) | `NSImageView` + VisionKit | **rotate** + **pinch zoom** (or `Cmd`+scroll), animated GIFs play; long screenshots / panoramas fit the panel width / height and scroll; **Live Text**: text in the image is selectable and copyable |
| **Audio / video** | `AVPlayerView` | autoplay, correct orientation, **rotate** (video), album art (audio) |
| **Folders & unsupported files** | info card | icon, size, type / item count, modified date (folder size fills in as it is summed: `> 12 GB` → `14.2 GB`); a folder with hidden items says how many, with the ⇧⌘. shortcut that toggles them |
| **Fonts** (`.ttf`/`.otf`/`.ttc`/`.woff`/`.woff2`) | own specimen page | glyphs, sample text, styles of the family; fonts over 24 MB go to native Quick Look |
| Everything else | `QLPreviewView` | native Quick Look generators (iWork / …) |

## Rendering and security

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
