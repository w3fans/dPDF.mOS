# dPDF for macOS

dPDF is a native PDF reader with document tabs, page navigation, in-document
Find, and exact-byte Save As. The macOS development build uses AppKit and PDFKit.
See the [coverage record](docs/PARITY.md) for the comparison with dPDF 0.1.64.

The current Mac preview is `v0.1.64-m52`. About dPDF shows the full Mac
version and includes the local license, project links, and support QR code.
The [engineering contract](docs/ENGINEERING.md#versions) records the
version mapping and upstream identity separately.

## Build locally

Run `./build test` from this source directory with Xcode or the Xcode Command
Line Tools and Python 3 available. The script mirrors the Swift package into
`local-build`, runs the fixture suite there, and assembles
`local-build/dPDF.app`. Use `./build` to build without the tests. Set
`DPDF_BUILD_ROOT` to use a separate build directory.
The bundle targets macOS 13 or newer. The local build uses no distribution
credentials.

Run `./verify` to build and test an exact Git commit and produce an artifact
receipt. See [CONTRIBUTING.md](CONTRIBUTING.md) for the full workflow.

## Use Terminal

The app bundle executable, `dPDF.app/Contents/MacOS/dPDF`, accepts PDF paths
for the reader and supports headless `--probe`, `--probe-page`, `--probe-search`,
`--probe-select`, and `--render-page`. Use `--help` for argument order and
`--version` for the packaged Mac version. Page numbers start at 1. Selection
coordinates run from 0 to 1 from the top left of the rotated crop. Raster
output is binary PPM.

`--assemble` supports `extract`, `remove`, `reorder`, `rotate-right`,
`rotate-left`, `insert`, `replace`, and `merge`. It requires qpdf and writes
a separate PDF. Page lists use one-based ranges. Pass an empty string for
unused selections. For example, extract pages 3 and 1 in that order with
`dPDF --assemble extract input.pdf output.pdf "3,1" ""`.

`dPDF --overlay input.pdf output.pdf placements.json` adds editable PNG or
JPEG images to an edited copy using qpdf. Image paths are relative to the
recipe. Pages start at 1. The position is measured in millimetres from the
top left of the rotated crop. Opacity defaults to 1, and
`quarter_turns` defaults to 0 and turns clockwise.

```json
[
  {
    "page": 2,
    "image": "stamp.png",
    "geometry": {"x_mm": 25, "y_mm": 40, "width_mm": 40, "height_mm": 20, "quarter_turns": 1},
    "opacity": 0.8
  }
]
```

`dPDF --review inspect input.pdf` prints the saved review as JSON, or
`null` for a PDF without a review. Use `dPDF --review export input.pdf
output.pdf review.json current` to apply a model and keep its active filter.
Use `visible` to show all revisions or `clean` to remove owned remarks and
their threads. Review export requires qpdf.

## Read a PDF

- Open with ⌘O, drop PDFs onto the reader, or use Open With from Finder.
  Switch tabs with Control-Tab and Control-Shift-Tab. Close the active tab with ⌘W.
  Switching tabs discards unfinished page and zoom entries.
- Use the page field, page arrows, Page Up and Page Down, thumbnails, or bookmarks.
  Choose Single page, Continuous, or Two pages from the layout menu.
- Enter a zoom from 10% to 600%, choose Fit Width or Fit Page, or use the
  trackpad to zoom. Rotate changes the reading view.
- Use ⌘F and Enter to find text. Repeated Enter, ⌘G, or F3 advances one match.
  Shift-⌘G or Shift-F3 goes back. Search highlights are temporary.
- With the reader focused, ⌘A selects the text on the current page.
  Option-drag or choose **Edit → Select Text in Area** to select a rectangle.
  Use ⌘C to copy the selection and Esc to clear it.
- **View → Appearance** follows the system or selects Light or Dark.
  dPDF remembers the appearance, sidebar visibility, last chosen layout,
  and print scaling between launches.
- With qpdf installed, Continuous and Two Pages use each page’s physical
  size in an unencrypted PDF with mixed page units. Save As keeps the
  original bytes.
- Use ⌘P to choose pages, scaling, and a printer or PDF destination. Print to PDF
  writes a separate file. Actual Size supports standard PDF page units.
  When qpdf is available, dPDF prepares selected pages as a compact vector PDF before opening the print dialog.
  dPDF preselects the printer from the last successful submission when that queue is available.
- **File → Quick Print** submits PDF pages directly to CUPS. Choose an
  installed printer, **System Default**, or **Other Printer…** to enter a
  CUPS queue name. Then choose pages and scaling. The confirmation shows
  the CUPS job ID. Password-protected PDFs must be unlocked and allow
  printing. Quick Print preserves the encrypted source.
  With qpdf available, filtering review remarks for Quick Print keeps the
  original page streams in the job sent to CUPS.
- Choose **Edit Pages** in the Pages sidebar or the File menu to extract, remove, rotate, reorder, insert,
  replace, or append pages in a separate copy. Rotate pages clockwise or
  counterclockwise. Insert, replace and append accept PDF, PNG and JPEG.
  Extract preserves the entered page order and includes repeated pages.
  For insert and append, leave the source selection blank to include every page
  or enter ranges in the order you want them. Append applies the same selection
  to each chosen file. Page editing supports unlocked password-protected source
  PDFs that allow page assembly when qpdf is installed (`brew install qpdf`).
  dPDF checks the absolute path in `DPDF_QPDF_BINARY`, its executable directory,
  absolute directories in `PATH`, and the standard Homebrew locations, in that order.
  The editor asks before saving an unencrypted copy. Use an unencrypted PDF
  for inserted pages. Page editing requires a source without dPDF review revisions.
  When qpdf 11 or later is installed, rotation, reorder, extraction, removal,
  insertion, replacement, and append use qpdf to keep the original page
  streams. Bookmarks and internal links to a replaced page follow the replacement.
  JPEG scans carry their original image bytes when they need no rotation or
  resampling. Resized and EXIF-rotated scans stay JPEG-compressed. Image pages
  support physical widths and heights up to 200 inches.
  With qpdf installed, a scan replacing a page also keeps that page’s PDF
  coordinate unit, so its physical dimensions and print resolution agree.
  dPDF asks before exporting changes to a PDF containing existing digital signatures.
  **Reorder Pages** previews the output order. Drag thumbnails between rows,
  use the move buttons, or type an order such as `3–5,1–2` and press Return. Reset restores
  the original order and Cancel discards the preview.
- On the target page, choose **File → Marks** for a PNG or JPEG, or
  **Edit → Paste Signature or Stamp** for an image copied to the clipboard.
  Click the preview, drag a mark, or enter its position. Drag its handle to resize,
  or enter width and height in millimetres. Use **Lock Aspect Ratio** to keep the
  image proportional. **Remove White Background** makes white paper transparent.
  **Crop & Clean** lets you drag or enter pixel crop bounds, deskew up to 15° in
  either direction, and adjust black and white levels while previewing the result.
  **Save Marked Copy** opens a separate PDF with a printable stamp
  annotation. Use **Add to Draft** to place several marks on the same PDF
  before exporting. A dot identifies the tab with unsaved marks. Click a draft
  mark in the reader to select it, drag it or its resize handle, or press Delete
  to remove it. Escape cancels a drag. Use
  **Edit → Edit Draft Marks** to select a mark to edit or remove, and use
  **Edit** to undo or redo additions, edits, and removals. Save
  the marked copy before printing or editing pages.
- Review remarks, revisions, signatures, and stamps are backed up locally after a short pause. Use **File → Recover Draft**
  to reopen a checkpoint after restarting, even if the original PDF changed.
  **Automatically Back Up PDF Drafts** controls future checkpoints. The recovery
  picker can discard one checkpoint. **Delete All Recovery Drafts** removes
  the backup files and keeps the unsaved work in open tabs.
  If a PDF requires a password, enter it again to recover its draft.
  Unlocked PDFs that allow commenting support marks and review remarks.
  Exporting those edits as an unencrypted copy requires qpdf and confirmation.
- Use **View → New Review Revision** to create a revision. Choose **View →
  Add Review Remark** and click to place a note or drag to highlight or
  underline an area. Press Esc to cancel placement. **Undo Review Edit** and
  **Redo Review Edit** work within the current tab. Choose **Edit Review
  Remark** to update its text or remove it together with its replies.
- Use **View → Review Revisions** in a PDF with dPDF review metadata or a review draft to show
  all revisions, the active revision, or a selection. The filter applies to
  the current tab and follows each remark’s thread. **View → Go to Review Remark** lists visible remarks and
  jumps to the selected annotation. The current review filter also applies
  when printing. Export unsaved review drafts before printing or editing pages.
- In the Review sidebar, use **Undo**, **Redo**, ⌘Z, or ⇧⌘Z for review edits.
  While typing a remark, the shortcuts apply to the text being edited.
- **Save As** saves outstanding review drafts with the current tab filter and opens the destination picker directly.
- **File → Export Review Copy** writes a separate review PDF using the current
  tab filter or showing all revisions. The copy keeps the revision settings and
  uses the chosen visibility for display and printing. Choose **Clean Copy
  (Remove Review Remarks)** to remove dPDF review data, including popups and
  replies, while keeping unrelated annotations. A successful current-filter or
  all-revisions export saves outstanding review drafts, signatures, and
  stamps together and opens the copy. A clean copy includes signatures and
  stamps and keeps the drafts in the original tab. Review exports also carry
  forward changes to existing PDF remarks made in another viewer.
  Review copies with signatures or stamps require qpdf to preserve the original
  page streams. If qpdf is unavailable, the drafts remain open.
  **Save to Library** keeps the original and prepared images, cleanup settings,
  width, opacity, and optional notes on this Mac. Choose **Saved Marks** in the
  toolbar to reuse it or reopen the original in **Crop & Clean**.
  **Save Default Size** updates the selected library mark. The picker shows
  when the mark was last added to a draft or successfully exported.
- **Share PDF** opens the macOS share sheet for the source tab’s original or
  its most recent saved copy.
- **Show in Finder** and **Copy File Path** offer the same saved-file choice.
  Finish or cancel pending mark placement and save any draft edits before sharing.
- The status bar shows the current page, layout, zoom, and review revision.
- Press Escape to dismiss Find, clear the page selection, or cancel unfinished page and zoom input.
- Use ⌘S or ⌘⇧S to write the exact bytes opened to a separate PDF, even after
  rotating the view or unlocking an encrypted PDF.

dPDF-owned files are available under [Apache License 2.0](LICENSE).
See [NOTICE](NOTICE) for attribution.
