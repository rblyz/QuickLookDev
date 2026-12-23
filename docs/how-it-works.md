# How QuickLookDev works

One process (`qldev`): a `CGEventTap` + a non-activating floating panel with a
**multi-host dispatcher**. It replaces Quick Look's panel in Finder; types it has
no renderer for are shown by `QLPreviewView` inside it.

1. The spacebar is intercepted by the event tap, which runs on its own thread and
   never waits for the UI. If focus isn't in a text field, the space is swallowed,
   the Finder selection is fetched once (Accessibility, AppleScript as a fallback,
   off the tap thread) and the preview for the selected file is shown — of **any**
   type. While the panel is open, Finder's selection notifications make it follow
   at once (mouse clicks too), with a 1 s poll as a safety net; with it closed,
   Finder is neither observed nor polled.
2. The dispatcher picks a host by file type (see [Renderers](#renderers)).
3. The panel appears with `orderFrontRegardless()` and is never key or active, so
   Finder keeps focus: arrow keys move the Finder selection and the panel follows.
   With a few files selected, the tap keeps `←`/`→` to page through them.
   - `Cmd+A` / `Cmd+C` go to the preview only while the cursor is over a text, PDF
     or recognised-text image preview (over a native Quick Look text preview,
     `Cmd+C` copies the whole text). Anywhere else they stay Finder's.
   - Pinch and `Cmd`+scroll are caught by a second event tap (the gesture arrives
     before Finder sees it) that runs only while the panel is on screen; with it
     closed, only key presses pass through the daemon.

The panel is a share of the screen it opens on, the same for all content so that
arrowing through a folder doesn't resize it: 70 % × 85 % of the work area, at most
1400 pt wide. An archive listing gets 40 % × 70 %, at most 760 pt wide; the info
card is 560 × 200 pt.

`.ts`/`.mts` are rendered directly (highlight.js) with no native fallback: the
UTI `.ts` → MPEG can't be overridden and an app extension is beaten by the
system's `Movie.qlgenerator`, so self-rendering is the only path.

## Renderers

The engine behind each type. What each one shows: [What it previews](../README.md#what-it-previews);
the exact routing: [files-and-layout.md](files-and-layout.md); the size gates: [limitations.md](limitations.md).

| Type | Engine |
|---|---|
| **Code, text, developer files** | `WKWebView` page shell + highlight.js, where it has the language |
| **Markdown** | marked + highlight.js |
| **Jupyter** (`.ipynb`) | own renderer + marked / highlight.js |
| **Word** (`.doc`/`.docx`/`.rtf`) | `NSAttributedString` → paginated PDF → `PDFHost` |
| **Spreadsheets** (`.xlsx`, `.xls`) | own OOXML / BIFF+OLE2 parser |
| **Presentations** (`.pptx`) | own positional renderer: shapes, images, tables and charts placed where the slide puts them |
| **CSV/TSV** | own parser |
| **Archives** | `bsdtar` |
| **Property lists** (`.plist`) | `plutil` |
| **Provisioning** (`.mobileprovision`/`.provisionprofile`) | `security cms -D` |
| **PDF** | `PDFView` + own page rail (every page in place from the first frame); Vision OCR for scanned pages |
| **Icons** (`.ico`/`.icns`/`.cur`) | ImageIO → HTML; sizes past 256×256 are named, not drawn: at 256 pt they'd look the same |
| **SVG** | WebKit, as an `<img>` (AppKit's own SVG renderer misdraws some files) |
| **Web pages** (`.html`/`.htm`) | `WKWebView`, the file loaded as it is |
| **Images** | `NSImageView` + VisionKit (Live Text) |
| **Audio / video** | `AVPlayerView`, which honours a video's own orientation |
| **Fonts** | own specimen page |
| **Folders & unsupported files** | info card |
| Everything else | `QLPreviewView`: native Quick Look generators (iWork / …) |

- **Scanned PDFs.** A page with no text of its own gets an OCR text layer
  (Vision): the pages on screen when the file opens and whenever scrolling stops
  for a second, about a second a page; pages scrolled past aren't read, `Cmd+A`
  reads the rest. Upside-down and sideways scans are read too: the first page
  read sets which way is up, and while the view isn't turned that way the Rotate
  button is lit and sets it upright in one click.
- **Images.** An image taller than 2.4:1 (wider than 3.75:1) is fitted to the
  panel's width (height), top- (left-) aligned, never enlarged past one image
  pixel per screen pixel, and scrolled with two fingers; double-click returns to
  that fit. An image smaller than the panel shows at its own size, not stretched.
  Up to 120 MB of decode (an animated image: up to 800 MB) an image is decoded on
  the main thread as it's first drawn; past that, off the main thread before it
  shows. **Rotate** turns the view; it makes no rotated copy of the bitmap.

## Rendering and security

All HTML-rendered previews share one long-lived `WKWebView` (`TextWebHost`):

- **Code, text, plists, markdown and notebooks** render in a page shell loaded
  once; each file is pushed in as data, so arrowing through a folder doesn't
  re-ship ~160 KB of JS per file. Spreadsheets, slides, archives and fonts are
  documents of their own.
- **Generated previews run only our own scripts.** Every page we build carries a
  Content-Security-Policy with a fresh per-document nonce on our `<script>`s and
  `default-src 'none'`: raw HTML inside a `.md` / `.ipynb` (inline `<script>`,
  `onerror=` handlers, `javascript:` links) stays inert, nothing is fetched
  (images only from inline `data:`), and links don't navigate. Notebook
  `text/html` outputs that need their own scripts (plotly, bokeh…) therefore
  render inert, and remote images in markdown don't load.
- **A local `.html` / `.htm` renders as in a browser, but can't send.** Its
  scripts run, and the images, styles, fonts and scripts it references load,
  local or remote. A content rule list blocks `fetch`/XHR, WebSocket,
  `sendBeacon`/`ping` and popups; forms and links can't leave local files, so the
  page can't swap itself for a remote one either. Read access is limited to the
  file's folder, and WebKit's file-origin rules keep its script from reading the
  bytes of the files next to it. Storage is non-persistent and wiped before every
  page, and a page starts with Web Storage cleared, even of what the page before
  wrote on its way out. The limit: each remote resource is still a request, so its
  server sees your IP and that the page was opened, and a script can put data into
  the URL of an image it adds.

## Project layout

The daemon is split into modules in `src/` (a single Swift target, compiled by glob):

| File | Purpose |
|---|---|
| `src/main.swift` | Entry point: single-instance flock, event taps on their own thread + watchdog, run loop |
| `src/Config.swift` | Constants (paths, timings, Carbon `kVK_*` keycodes) + global state |
| `src/HTML.swift` | macOS dark-theme colours → CSS, font stacks, `htmlDoc` (CSP + nonce) / `htmlEscape` helpers, grid cells, icon-size and SVG pages |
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
algorithms, otherwise `security import` complains about the MAC). It runs in a
temporary directory, away from the clone, and deletes the unencrypted key once
the identity is in the keychain:

```bash
cd "$(mktemp -d)"
openssl req -x509 -newkey rsa:2048 -keyout key.pem -out cert.pem -days 3650 -nodes \
  -subj "/CN=qldev-sign" \
  -addext "basicConstraints=critical,CA:true" \
  -addext "keyUsage=critical,digitalSignature" \
  -addext "extendedKeyUsage=critical,codeSigning"
openssl pkcs12 -export -macalg sha1 -certpbe PBE-SHA1-3DES -keypbe PBE-SHA1-3DES \
  -inkey key.pem -in cert.pem -out qldev-sign.p12 -passout pass:qldev -name qldev-sign
security import qldev-sign.p12 -k ~/Library/Keychains/login.keychain-db -P qldev -A -T /usr/bin/codesign
rm -f key.pem cert.pem qldev-sign.p12
```

On the first build after this, macOS asks for your login keychain password on behalf of
`codesign` ("codesign wants to access key … in your keychain"): enter it and choose
**Always Allow**, or every build asks again.

A self-signed cert doesn't pass policy trust (`find-identity -p codesigning` won't
list it — that's normal), but `codesign` still signs with it and TCC matches by the
designated requirement. Grant Accessibility (and Finder Automation) once and rebuilds keep the grant.
