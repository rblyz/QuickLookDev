# Limitations

The full list of what is rendered here, what is handed to native Quick Look and why, and where the
installed parts live: [files-and-layout.md](files-and-layout.md).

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
- **Images: long ones scroll, they don't shrink.** An image taller than 2.4:1
  (wider than 3.75:1) is fitted to the panel width (height), top-
  (left-) aligned, never enlarged past one image pixel per screen pixel, and
  scrolled with two fingers; double-click returns to that fit. The panel keeps
  its usual size. Every image up to 200 MP (100 MP at 16 bits a channel) is decoded in
  full for display; a bigger one at a half, a quarter or an eighth of its sides (past
  that, or one ImageIO can't read, the info card), without Live Text. Past 120 MB of
  decode an image is decoded off the main thread before it shows. An image smaller than
  the panel shows at its own size, not stretched. **Rotate** turns the view,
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
