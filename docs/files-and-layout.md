# What QuickLookDev shows itself, what it hands to Quick Look, and where it lives

Facts below are read from the code (`src/Classification.swift` → `hostKind`,
`src/FloatingPreview.swift` → `present` / `loadAsync` / `showGenericCard`) and were checked
on screen. Limits are the constants in `src/Config.swift`.

## 1. Three possible outcomes of a spacebar

| Outcome | What you see | When |
|---|---|---|
| **Own renderer** | QuickLookDev's panel with its own view of the file | the type is in the table of section 2 and the file could be read |
| **Info card → native Quick Look inside our panel** | a compact card (icon, size, type, date); a moment later it is replaced by the system Quick Look view if Quick Look can preview the file | types qldev has no renderer for, and files its renderer gave up on (section 3) |
| **Not intercepted** | the system Quick Look, as if QuickLookDev were not installed | section 4 |

The card stays a card when Quick Look has nothing either (no content thumbnail for the file).

## 2. Rendered by QuickLookDev

Routing is by extension first, then by the system type of the extension.

| Files | Shown as |
|---|---|
| folders (not packages / `.app`) | info card: hidden items counted with the ⇧⌘. hint (unless Finder always shows them); item count and date at once, then the size: the last known one, a growing `> 12 GB` during the walk, the exact one at the end; several selected folders → one card, items and size summed |
| several files selected (2–10, no folders) | the first one; ←/→ page through the selected ones, the title says `2 of 5 · name` |
| more than 10 files, or files with folders | one card: files and folders counted, the four biggest kinds, the size summed like a folder's, the dates from oldest to newest |
| `.ts`, `.mts` | always TypeScript source, never an MPEG transport stream |
| `.doc`, `.docx`, `.rtf`, and a text file that is RTF inside (TextEdit's rich text saved as `.txt`) | paginated PDF with a thumbnail rail |
| `.xlsx`, `.xls` | grid with sheet tabs |
| `.pptx` | laid-out slides with a thumbnail rail |
| `.csv`, `.tsv`, `.tab`, and a `.txt` that is really a table | grid |
| `.md`, `.markdown`, `.mdown`, `.mkd`, `.mdwn`, `.ipynb` | rendered markdown / notebook |
| `.plist`, `.mobileprovision`, `.provisionprofile` | readable XML |
| `.ttf`, `.otf`, `.ttc`, `.woff`, `.woff2` | font specimen |
| code by extension (165 extensions in `kCodeLangByExt`), dotfiles (`.env`, `.gitignore`…), extensionless text files (`Dockerfile`, `LICENSE`), copies read as what they copy (`settings.json.backup`, `nginx.conf.bak`, `app.log.1`, `notes.txt~`), and any extension the system doesn't know whose content is text (`go.sum`, `.properties`, `.service`, `.out`) | highlighted source with line numbers |
| audio and video | player |
| an MP4 saved as `.gif` (messengers do this) | player |
| `.pdf` | PDF with a thumbnail rail and Rotate; scanned pages on screen get an OCR text layer once scrolling stops for a second, whichever way up they were scanned |
| images, including `.heic`, real `.gif` | image view (zoom, rotate; long screenshots scroll; Live Text) |
| `.svg` | drawn by WebKit as an image (no scripts), fitted to the panel; zoom; over 32 MB → native Quick Look |
| `.ico`, `.icns`, `.cur` holding several sizes | every size up to 256×256 side by side, labelled, pixel-sharp; larger sizes listed by name (one size: the image view) |
| archives the system `tar` can list (`.zip`, `.tar`, `.tar.gz`, `.7z`, `.jar`…) | file tree, folders folded below the top level |
| `.html`, `.htm` | the page itself: scripts and remote resources load; fetch/XHR, sockets, beacons and forms are blocked |
| any other text type | plain text, selectable |

## 3. Handed to the info card (and from there to native Quick Look when it can preview)

**No renderer for the type**

- everything not listed in section 2: iWork documents (`.pages`, `.numbers`, `.key`), disk images
  (`.dmg`), `.rar`, applications and other packages, design files (`.sketch`),
  binaries, unknown extensions whose content is not text.

**The renderer gave up on this particular file**

| Files | Reason |
|---|---|
| `.xlsx` | not a zip (truncated download, password-protected), or worksheets + shared strings over 120 MB uncompressed |
| `~$name.xlsx` and other Office lock files | not a document |
| `.xls` | over 80 MB, not a real Excel file (HTML saved as `.xls`), no workbook inside |
| `.pptx` | over 80 MB, not a zip, no slide size in it |
| `.doc`, `.docx`, `.rtf` | over 80 MB, unreadable, or empty |
| `.pdf` | not a PDF inside |
| `.plist`, provisioning profiles | not a property list / not a signed profile |
| `.csv`, `.tsv`, `.tab` | empty file |
| `.ipynb` | not valid notebook JSON |
| archives | `tar` cannot list them: a single gzipped file that is not a tar (`data.dat.gz`), encrypted or damaged archives |

Checked on screen: a junk `.pdf`, a junk `.xlsx` and a truncated `.xlsx` end on the card; an empty
`.csv` and a junk `.plist` end in the native Quick Look view.

**Shown, but not in full**

| What | Limit |
|---|---|
| text, code, markdown, CSV | the first 1 MB of the file (cut at a line end), in its own encoding (see [limitations.md](limitations.md)) |
| spreadsheets and CSV | the first 5 000 rows and 512 columns per sheet |
| presentations | the first 50 slides; charts are shown as their data tables, SmartArt is not drawn; pictures past 64 MB of inlined data per deck (each placement counts) are empty boxes |
| archives | the first 10 000 entries |
| notebooks | HTML outputs that need their own scripts (plotly, bokeh) are shown inert; widget views fall back to plain text |
| markdown, notebooks | links are inert (only `#anchors` work), remote images do not load |
| local `.html` | paths from the site root (`/logo.svg`) do not resolve, as in a browser opening the file |

## 4. Not intercepted at all — the system Quick Look answers

- Finder is not the frontmost app: Open / Save dialogs of other apps, Spotlight, Mail attachments.
- The cursor is in a text field in Finder (rename, search, Go to Folder): the space is typed.
- A modifier key is held with the space.
- The daemon is not running, or macOS has no Accessibility permission for QuickLookDev.

With nothing selected in Finder the space is swallowed and nothing opens. The same when Accessibility
can't name the selected file (one an editor has just saved by replacing it) and QuickLookDev may not
control Finder (Automation).

## 5. Where things live

| What | Path |
|---|---|
| source | wherever you cloned the repository |
| the program (process `qldev`) | `/Applications/QuickLookDev.app` |
| highlight.js and marked used by the previews | `QuickLookDev.app/Contents/Resources/` |
| autostart (LaunchAgent, `KeepAlive`: restarts after a crash or `killall`) | `~/Library/LaunchAgents/com.qldev.daemon.plist` |
| log, only with `./qldev.sh install --debug` (rotates at 1 MB) | `~/Library/Logs/qldev.log` |
| process stdout / stderr, debug install only | `~/Library/Logs/qldev.out.log` |
| single-instance lock | `~/Library/Caches/qldev.lock` |
| the build that last ran (only a build's first start asks macOS for Accessibility) | `~/Library/Preferences/com.qldev.daemon.plist` |
| crash reports (system folder, cleaned by macOS) | `~/Library/Logs/DiagnosticReports/qldev-*.ips` |
| code-signing identity that keeps the Accessibility grant across rebuilds | `qldev-sign` in the login keychain |
| Accessibility grant | System Settings → Privacy & Security → Accessibility → QuickLookDev |
| Automation grant (the AppleScript fallback for the Finder selection) | System Settings → Privacy & Security → Automation → QuickLookDev → Finder |

Nothing else is installed: no kernel extension, no Quick Look plug-in, no helper app.

```
cd <the cloned repository>
./qldev.sh build        # rebuild and replace QuickLookDev.app
killall qldev           # restart (launchd brings it back within a second)
./qldev.sh install      # build + LaunchAgent (add --debug for a log)
./qldev.sh uninstall    # remove the app, the LaunchAgent, logs and lock — before removing it from Accessibility

pgrep -x qldev && echo running
footprint $(pgrep -x qldev) | grep Footprint
tail -f ~/Library/Logs/qldev.log   # debug install
```
