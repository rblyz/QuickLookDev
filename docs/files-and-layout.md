# What QuickLookDev shows itself, what it hands to Quick Look, and where it lives

Its limits, the constants in `src/Config.swift`, are in [limitations.md](limitations.md).

## 1. Three possible outcomes of a spacebar

| Outcome | What you see | When |
|---|---|---|
| **Own renderer** | QuickLookDev's panel with its own view of the file | the type is in the table of section 2 and the file could be read |
| **Info card → native Quick Look inside our panel** | a compact card (icon, size, type, date); a moment later it is replaced by the system Quick Look view if Quick Look can preview the file | types QuickLookDev has no renderer for, and files its renderer gave up on (section 3) |
| **Not intercepted** | the system Quick Look, as if QuickLookDev were not installed | section 4 |

The card stays a card when Quick Look has nothing either (no content thumbnail for the file).

## 2. Rendered by QuickLookDev

Routing is by extension first, then by the system type of the extension.

| Files | Shown as |
|---|---|
| folders (not packages / `.app`) | info card: hidden items counted with the ⇧⌘. hint (unless Finder always shows them); item count and date at once, then the size: the last one seen for that folder, a growing `> 12 GB` during the walk, the exact one at the end; the walk stops when you move on or close the panel. Several selected folders → one card, items and size summed (a hard link shared between them counts once), no date |
| several files selected (2–10, no folders) | the first one; ←/→ page through the selected ones only, round the ends, the title says `2 of 5 · name`; Finder's selection stays as it is, ↑/↓ move it |
| more than 10 files, or files with folders | one card: files and folders counted, the four biggest kinds and the rest as "other", the size summed like a folder's, the dates from oldest to newest |
| `.ts`, `.mts` | always TypeScript source, never an MPEG transport stream |
| `.doc`, `.docx`, `.rtf`, and a text file that is RTF inside (TextEdit's rich text saved as `.txt`) | paginated PDF with a thumbnail rail |
| `.xlsx`, `.xls` | grid with sheet tabs |
| `.pptx` | laid-out slides with a thumbnail rail |
| `.csv`, `.tsv`, `.tab`, and a `.txt` that is really a table | grid |
| `.md`, `.markdown`, `.mdown`, `.mkd`, `.mdwn`, `.ipynb` | rendered markdown / notebook |
| `.plist`, `.mobileprovision`, `.provisionprofile` | readable XML |
| `.ttf`, `.otf`, `.ttc`, `.woff`, `.woff2` | font specimen |
| code by extension: 167 extensions (`.ts`, `.py`, `.toml`, `.service`, `.conf`, `.properties`…); a copy reads as what it copies (`settings.json.backup`, `nginx.conf.bak`, `app.log.1`, `notes.txt~`) | source with line numbers, highlighted for 129 of the extensions; the other 38 (`.dart`, `.scala`, `.tf`…) have no grammar in the bundled highlight.js and show as plain text |
| `Dockerfile`, `Containerfile`, `Makefile`, `GNUmakefile`, `.env` | highlighted by name (dockerfile, makefile, ini), with line numbers |
| other dotfiles (`.gitignore`, `.zshrc`) and extensionless text (`LICENSE`) | plain text with line numbers |
| any other extension the system doesn't know, if the content is text (`go.sum`, `.out`, `.cast`) | plain text with line numbers |
| audio and video | player |
| an MP4 saved as `.gif` (messengers do this) | player |
| `.pdf` | PDF with a thumbnail rail and Rotate; scanned pages get an OCR text layer ([when](how-it-works.md#renderers)) |
| images, including `.heic`, real `.gif` | image view (zoom, rotate; long screenshots scroll; Live Text) |
| `.svg` | drawn by WebKit as an image (no scripts), fitted to the panel; zoom |
| `.ico`, `.icns`, `.cur` holding several sizes | every size up to 256×256 side by side, labelled, pixel-sharp; larger sizes listed by name (one size: the image view) |
| archives the system `tar` can list (`.zip`, `.tar`, `.tar.gz`, `.7z`, `.jar`…) | file tree, folders folded below the top level |
| `.html`, `.htm` | the page itself: scripts and remote resources load; fetch/XHR, sockets, beacons and forms are blocked |
| any other text type (`.txt`, `.log`…) | plain text, selectable; line numbers only if the system types it as source code |

With several items selected, an item inside a selected folder (list view's `Cmd+A` also
selects the contents of expanded folders) is part of that folder and isn't counted again.

## 3. Handed to the info card (and from there to native Quick Look when it can preview)

**No renderer for the type**

- everything not listed in section 2: iWork documents (`.pages`, `.numbers`, `.key`), disk images
  (`.dmg`), `.rar`, applications and other packages, design files (`.sketch`),
  binaries, unknown extensions whose content is not text.

**The renderer gave up on this particular file**: over a size gate, or not what its
extension says. The list: [limitations.md → Handed to native Quick Look](limitations.md#handed-to-native-quick-look).

## 4. Not intercepted at all — the system Quick Look answers

- Finder is not the frontmost app: Open / Save dialogs of other apps, Spotlight, Mail attachments.
- The cursor is in a text field in Finder (rename, search, Go to Folder): the space is typed.
- A modifier key is held with the space.
- The daemon is not running, or macOS has no Accessibility permission for QuickLookDev.

With nothing selected in Finder the space is swallowed and nothing opens. The same when Accessibility
can't name the selection (a big folder in icon or gallery view, a file an editor has just saved by
replacing it) and QuickLookDev may not control Finder (Automation).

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
| preferences: the Wrap toggle, the player's time display, and which build last ran (only a build's first start asks macOS for Accessibility) | `~/Library/Preferences/com.qldev.daemon.plist` |
| crash reports (system folder, cleaned by macOS) | `~/Library/Logs/DiagnosticReports/qldev-*.ips` |
| code-signing identity that keeps the Accessibility grant across rebuilds | `qldev-sign` in the login keychain |
| Accessibility grant | System Settings → Privacy & Security → Accessibility → QuickLookDev |
| Automation grant (the AppleScript fallback for the Finder selection) | System Settings → Privacy & Security → Automation → QuickLookDev → Finder |

Nothing else is installed: no kernel extension, no Quick Look plug-in, no helper app.
`./qldev.sh uninstall` removes the app, the LaunchAgent, the logs, the lock and the preferences;
the source, the crash reports, the signing identity and the two grants stay.

Commands: [README → Managing the daemon](../README.md#managing-the-daemon). Two more checks:

```
pgrep -x qldev && echo running
footprint $(pgrep -x qldev) | grep Footprint
```
