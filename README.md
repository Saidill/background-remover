# Cutout

Native macOS app (SwiftUI + Apple Vision) for **removing or recoloring an image's background** and
**stamping text watermarks** on photos and documents. Everything runs on-device, with no backend.
Saved files keep the original's pixel size, DPI, orientation, color profile, bit depth and metadata.
Pixels the app doesn't change stay byte-for-byte identical (in PNG/TIFF output).

## Build
```bash
./scripts/build-app.sh            # → build/BackgroundRemover.app (no Xcode needed, macOS 15+)
open build/BackgroundRemover.app
cp -R build/BackgroundRemover.app /Applications/   # optional
swift scripts/make-icon.swift     # regenerate Resources/AppIcon.icns
```

## Use
Drop an image (or **Open** ⌘O), then **Export** (⌘S).

**Background tool (BG)**: **Keep** / **Remove** / **Color**.
- Drag across the image to compare before/after. The loupe (status bar) shows real pixels.
- **Sharpness** and **Trim halo** tune the cut edge.

**Watermark tool (MARK)**: text, font, bold, outline, size, opacity, rotation and color.
- **Single**: drag the text anywhere (it snaps to center and margins), or use the 3×3 auto-align grid plus margin.
- **Tile**: diagonal repeat across the page, with adjustable spacing.

**Export** opens a sheet with real, pre-measured file sizes:
- Format: PNG/TIFF (lossless), JPEG, HEIC, or PDF. JPEG can't hold transparency, so *Remove* on a JPEG
  defaults to HEIC (small and transparent). PNG is one click away.
- PDF: one page sized to the source DPI. The image is embedded as JPEG (with a soft mask for transparency),
  so it is about as small as a JPEG, not a raw-pixel dump.
- Quality: **High** (visually lossless), **Original** (default: the file size matches the source, within about 5%),
  or **Low** (smallest). All keep the same pixels, DPI, profile and metadata.

**Merge PDF** (top bar, ⇧⌘M): drop or add PDFs and images, then **Merge & Save**.
- A live preview shows every output page at its true relative size, so mismatched sizes are visible before saving.
- Each file can be reordered (drag), rotated 90°, removed, or given a page size: **Original**, **A4** or **Letter**.
  **Page size · all files** sets every file at once.
- A4/Letter pages are scaled to fit and centered. **Orientation** is Auto (follows the content), Portrait or
  Landscape, and **Margin** is None, Small or Large.
- Pages are copied as vectors: text stays sharp and embedded JPEGs aren't re-encoded. Each image becomes one
  JPEG-compressed page. Password-protected PDFs are rejected. Links and form fields aren't carried over.

**Convert PDF** (top bar, ⇧⌘C): drop a PDF, pick a format and pages (`1-3, 5`), then **Convert & Save**.
- **JPG / PNG / TIFF / HEIC**: one image per page at 72, 150 or 300 DPI (`name-01.jpg`, `name-02.jpg`, …).
- **Word**: exact look. Each page becomes a full-page picture in a .docx with matching page sizes. Text isn't editable.
- **Word Text**: editable .docx with fonts, sizes and page breaks. The layout is simplified.
- **RTF / TXT**: editable rich text or plain text.
- Scanned pages (no text layer) are read with on-device OCR (Apple Vision) for Word Text, RTF and TXT.

**Sign PDF** (top bar, ⇧⌘G): sign a PDF with your signature image without converting the PDF.
- **Import…** a signature: a transparent PNG, or a photo or scan of ink on white paper. The paper is removed
  automatically and the image is cropped to the ink. Imported signatures are kept in
  `~/Library/Application Support/Cutout/Signatures` for next time.
- Click a signature to place it on the current page. Drag to move it, drag a corner to resize it
  (the aspect ratio is locked), and press ⌫ to delete it. **All pages** copies it to the same spot on every page
  (useful for initials).
- The saved file is the original PDF with the signature added. Pages are not re-rendered, so text stays real,
  selectable text. **Flatten** (default) makes the signature part of the page; this also flattens form fields.
  **Editable** adds it as a stamp annotation that other PDF apps can still move.

**PDF Tools** (top bar, ⇧⌘T): one sheet with seven page tools. Drop a PDF, pick a tool on the left, then save.
Every tool keeps page content as it is (text stays real, selectable text; nothing is rasterized).
- **Organize**: click pages to select them, drag to reorder, rotate left/right, delete, reverse. Bookmarks and links
  follow their pages.
- **Split**: every page, every N pages, custom ranges (`1-3, 4-8, 9-`: one file per range), or extract selected pages
  into one file. Several parts are saved as `name-01.pdf`, `name-02.pdf`, …
- **Compress** (reduce file size), three modes. The real output size is measured before saving:
  - **Preset**: Light (200 DPI), Recommended (144 DPI) or Extreme (96 DPI). Only images are re-encoded (JPEG); text
    and vector art stay selectable. If a file can't get smaller it is saved unchanged.
  - **Target size**: for upload forms with a limit (200 KB, 500 KB, 1 MB, 2 MB, 5 MB or any size you type). Picks the
    highest quality that fits, keeping text first. If that isn't enough it can turn pages into images (optionally
    grayscale). If even that can't fit, it says so and offers the smallest possible file.
  - **Custom**: choose the method (*Keep text* or *Page images*), resolution (40–300 DPI), JPEG quality, and grayscale.
    Page images are the strongest option for scans and graphics-heavy pages, but text is no longer selectable and
    links and form fields are dropped.
- **Page numbers**: six positions, `1` / `1 / N` / `Page 1 of N`, start number, size, margin and color. A page range
  such as `2-` skips the cover (numbering then starts on page 2). Numbers sit at the visible edge of rotated pages too.
- **Watermark**: vector text stamped on chosen pages: single or tiled, size, opacity, rotation and color, with a live
  preview on every page.
- **Protect**: open password, plus optional no-printing / no-copying restrictions (locked with a separate random owner
  key). PDFKit writes standard 128-bit RC4 encryption: fine for casual privacy, not for highly sensitive data.
- **Unlock**: removes the password and restrictions (you need the password for files that ask for one). After unlocking,
  the other tools work on the open copy. Merge, Convert and Sign reject locked PDFs, so unlock those here first.

## How the edges stay sharp
Vision's mask is only about 512 px, so it is refined at full resolution with a guided filter (snaps to
real image edges) and Blur-Fusion foreground estimation (removes old-background color bleed).
Vision only runs when Remove or Color is used. Keep + watermark never touches it.
Editing runs on a ≤ 2048 px proxy (a slider change takes about 50 ms). Full resolution is rendered only for export,
and for the loupe once settings settle.

## Command line
```bash
B=build/BackgroundRemover.app/Contents/MacOS/BackgroundRemover
$B --process in.jpg out.png                                   # remove background
$B --process in.jpg out.jpg --color 438EDB --crisp 2 --trim 0.1
$B --process scan.png out.png --keep --watermark "CONFIDENTIAL" --wm-tile --wm-rotation 30 --wm-opacity 0.3
$B --process in.jpg out.jpg --keep --watermark "© Me" --wm-pos 0.9,0.95 --wm-size 4 --quality low
$B --process in.jpg out.pdf --quality low                     # image → compressed PDF
$B --merge merged.pdf a.pdf photo.jpg b.pdf                   # merge PDFs + images, in order
$B --merge merged.pdf a.pdf wide.pdf --a4 --portrait --margin small   # every page → A4 portrait
$B --convert doc.pdf page.jpg --dpi 300                       # → page-01.jpg, page-02.jpg, …
$B --convert doc.pdf doc.docx                                 # Word, exact layout
$B --convert doc.pdf doc.docx --text --pages 1-3              # Word, editable text (OCR for scans)
$B --sign contract.pdf signed.pdf sig.png --page 2 --at 360,90 --width 150   # points from bottom-left
$B --organize doc.pdf out.pdf --order 3,1-2 --rotate 90         # keep pages 3,1,2 in that order, rotated
$B --split doc.pdf part.pdf --ranges "1-3,4-"                   # → part-01.pdf, part-02.pdf (or --every N, --extract 2,5)
$B --compress doc.pdf small.pdf --level extreme                 # light | recommended | extreme
$B --compress scan.pdf upload.pdf --target 500KB --gray         # best quality under 500 KB (--no-page-images keeps text)
$B --compress scan.pdf small.pdf --page-images --dpi 96 --quality 0.5 --gray   # custom
$B --protect doc.pdf locked.pdf --password s3cret --no-copy     # --no-print too
$B --unlock locked.pdf open.pdf --password s3cret
$B --number doc.pdf numbered.pdf --format page-of --position bottom-right --pages 2-
$B --stamp doc.pdf draft.pdf --text "DRAFT" --tile --opacity 0.2
```

## Tests
```bash
./scripts/test.sh                       # all unit tests (Swift Testing, no Xcode needed)
./scripts/test.sh --filter Compress     # one suite
```
PDF tool tests build their own PDFs in memory (`Tests/BackgroundRemoverTests/Fixtures.swift`).

Building without Xcode: the macOS 27 Command Line Tools don't include SwiftUI's macro plugin, so
`build-app.sh` builds against the newest installed macOS 26 SDK instead.
