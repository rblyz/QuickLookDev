# Limitations

What QuickLookDev doesn't do, or does only in part. What it renders itself and where its
installed parts live: [files-and-layout.md](files-and-layout.md).

- **macOS only.** It's built on AppKit, Quick Look, PDFKit, AVKit and a
  `CGEventTap`.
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
  and some inherited master styles are approximated.
- **`.ts`/`.mts` are always TypeScript**, never MPEG transport streams
  ([why](how-it-works.md)). If you preview transport streams, this is the wrong tool.
- **Text is read in its own encoding**: UTF-8, UTF-16 (with or without a BOM), and
  legacy code pages — Cyrillic (Windows-1251, KOI8-R, DOS 866), Western and Central
  European, Greek, Turkish, Baltic, Hebrew, Arabic, Vietnamese, Thai, Chinese (GBK,
  Big5), Japanese (Shift_JIS, EUC-JP), Korean — picked by which reading looks most
  like text. Checked on one sample per code page; a short file with few non-ASCII
  letters can still be read in a wrong one.
- **Very large images are reduced.** Up to 200 MP an image is decoded in full:
  100 MP at 16 bits a channel, 50 MP for floating-point EXR, and half of each with a
  mirrored EXIF orientation. Above that it is decoded at 1/2, 1/4 or 1/8 of its
  sides, without Live Text; past that, or when ImageIO can't read it, it shows the
  info card. BMP, GIF, TGA, WebP and EXR are decoded whole before they are reduced,
  so past 2 GB of decode (500 MP at 8 bits a channel, 125 MP for EXR) they show the
  info card.
- **No Live Text from 8192 px.** VisionKit doesn't analyse an image with a side of
  8192 px or more, so long screenshots show without it.
- **Folder sizes can be below Finder's.** The size is bytes on disk with each
  hard-linked file counted once and other volumes not entered (what `du -x` says).
- **Large selections in icon and gallery views are slower.** In a folder whose items
  don't all fit on screen, Finder shows Accessibility only the items on screen, so
  several selected items, or one opened with Space or a click rather than reached
  with an arrow key, are read through AppleScript: about 5 ms an item (300 files in
  under 2 s) and ~70 ms for a single file, against ~1.5 ms an item through
  Accessibility.
- **Not tested: Recents, and Finder windows on another Space.** The selection is
  read through Accessibility from the focused file view (tested in icon, list,
  column and gallery views, the Desktop, tabs and search results). Where
  Accessibility can't name a selected item, as with a file an editor has just saved
  by replacing it, the AppleScript fallback answers.
- **Not sandboxed, not notarized**, no App Store distribution. It's a local developer
  tool that needs Accessibility rights.

## Shown, but not in full

| What | Limit |
|---|---|
| markdown, CSV | the first 1 MB of the file, cut at a line end: the head of a huge file, not all of it in RAM |
| text and code past 1 MB | all of it, read in parts of 512 rows as you scroll; highlighting is per part (a comment or string spanning two parts loses its colour at the seam); a line past 4 KB goes on in rows of its own; `Cmd+A`, `Cmd+C` copies the first 64 MB, and a note over the text says how much of the file that is; a UTF-16 file shows its first 1 MB |
| spreadsheets and CSV | the first 5 000 rows and 512 columns per sheet |
| presentations | the first 50 slides; pictures past 64 MB of inlined data per deck (each picture counted once) are left out |
| archives | the first 10 000 entries |
| notebooks | HTML outputs that need their own scripts (plotly, bokeh) are shown inert; widget views fall back to plain text |
| markdown, notebooks | a web link opens in the default browser when clicked; links to files and `mailto:` go nowhere; remote images do not load |
| local `.html` | paths from the site root (`/logo.svg`) do not resolve, as in a browser opening the file |

## Handed to native Quick Look

When a renderer gives up on a file, the file goes to the info card, and from there to
native Quick Look if Quick Look can preview it.

| Files | Reason |
|---|---|
| `.xlsx` | not a zip (truncated download, password-protected), or worksheets + shared strings over 120 MB uncompressed |
| `~$name.xlsx` and other Office lock files | not a document |
| `.xls` | over 80 MB, not a real Excel file (HTML saved as `.xls`), no workbook inside |
| `.pptx` | over 80 MB, not a zip, no slide size in it |
| `.doc`, `.docx`, `.rtf` | over 80 MB, unreadable, or empty |
| `.ipynb` | over 80 MB, or not valid notebook JSON |
| fonts | over 24 MB |
| `.svg` | over 32 MB |
| `.pdf` | not a PDF inside |
| `.plist`, provisioning profiles | not a property list / not a signed profile |
| `.csv`, `.tsv`, `.tab` | empty file |
| archives | `tar` cannot list them: a single gzipped file that is not a tar (`data.dat.gz`), encrypted or damaged archives |
