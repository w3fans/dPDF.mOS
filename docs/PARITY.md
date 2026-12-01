# macOS coverage against dPDF 0.1.58

Upstream product version 0.1.58 is pinned to the public development contract in
[ENGINEERING.md](ENGINEERING.md). The public-source README, Cargo
manifest, workspace UI, application and document operations, licensing, and
validation fixtures describe a Fedora and Windows reader development preview.
Its stable reader, physical printer acceptance, and production Secure Signature
Block are still milestone work.

The Mac reader uses AppKit for the window, controls and file dialogs. Each tab
owns a PDFKit view and an immutable snapshot of the original bytes. AppKit
provides the responder chain and Finder document-open events without bridging a
SwiftUI shell to PDFKit. The build bundles only dPDF code and its notices.
[PDFKit document API](https://developer.apple.com/documentation/pdfkit/pdfdocument)

| Workflow | dPDF 0.1.58 reference | macOS development build |
| --- | --- | --- |
| Open and navigate (R-READ-1–3, R-READ-7–9) | File picker, dropped and command-line PDFs, multiple tabs, page entry, thumbnails, bookmarks and password retry. | Native picker, Finder/Launch Services, drop, command-line file paths and password prompt. Each tab retains its own PDFKit view, page, layout, zoom, and search. Picker, multi-file delivery, bookmarks and tab selection exercised in the packaged app. Finder drag and password dialog remain manual acceptance cases. |
| Render and select (R-READ-4–5, R-READ-13) | PDFium software rendering, viewport and thumbnail caches, rectangular text selection, and three layouts. | PDFKit crop-box rendering, native text selection and copy, thumbnails, single page, continuous and two-page views. Generated crop/rotation fixtures verify a rendered page and match bounds. The shared fixture tests Control-Tab, current-page Select All and control accessibility labels. Clipboard readback runs on isolated CI hosts only. Rectangular selection, renderer equivalence and VoiceOver remain open. |
| Zoom and rotation (R-READ-6, R-READ-11) | Fit width/page, 100%, 10–600%, center/pointer zoom, reflow anchors and physical `/UserUnit` scaling. | Fit width/page, 100%, percentage entry, trackpad zoom, Command-wheel zoom and view rotation. The tests verify zoom, layout and tab restoration. Anchor tolerances across display scales remain unmeasured. PDFKit ignores physical `/UserUnit` in this view path. Equivalent US Letter fixtures with units 0.5, 1 and 2 measured 1224×1584, 612×792 and 306×396 view points at 100%. Mixed-unit parity needs rendering or geometry support beyond a single PDFView scale factor. |
| Find (R-READ-10) | Case-insensitive occurrence-level search, temporary geometry, previous/next wrapping, 10,000-match cap. | Asynchronous PDFKit search per tab, temporary highlights and the same cap. Tests cover 100 occurrences on 50 pages, mixed crop/rotation, case insensitivity, exactly 10,000 matches, overflow, cancellation, empty and absent queries, and wrap. The packaged contract shows the active and secondary matches on the same page. |
| Save As (R-INT-2, R-INT-5) | Atomic copy of the immutable input, including encrypted bytes, with source-identity protection. | Reads and retains the original data, writes a sibling temporary file, then renames it over the destination. Protects open source paths, hard links and symlink aliases. Tests cover existing destination replacement, a changed or deleted input, view rotation, encrypted bytes and invalid destinations. A copy exported and reopened with native dialogs passed `cmp`. |
| Print (R-PRN-1–6) | GTK/CUPS and Windows system dialogs, range and current page, fit or actual size, 300-DPI targets, and Quick Print. | Native Print supports all/current/disjoint ranges, Fit to Paper, Actual Size on standard PDF page units, and protected Print to PDF. The dialog preselects the last successfully submitted queue if still available. Tests cover failed-submission and file-output preservation and fallback when a queue is absent. XCTest covers the native dialog cancellation, page ordering, source bytes and hard-link rejection. A Xerox WorkCentre 6605DN IPP Everywhere queue reported one sheet completed in 26 seconds through the same AppKit print code. The hardware test supplied settings programmatically. Physical ruler measurements, custom-unit Actual Size and the reference direct-PDF Quick Print optimization remain open. [PDFKit print operation](https://developer.apple.com/documentation/pdfkit/pdfdocument/printoperation(for:scalingmode:autorotate:)) |
| Page operations (R-PAGE-1–8) | qpdf-based replace, insert, remove, reorder, extract, merge and rotate into a new copy. Also accepts bounded PNG/JPEG inputs. | The Pages sidebar and the File menu open the same native PDFKit page editor. The sidebar action starts on the current page and fits at the minimum reader width. Page edits export and open a separate copy. Extract/remove/rotate accept ranges, reorder accepts a typed permutation, and insert/replace/append accept PDF or bounded PNG/JPEG inputs. A ten-page replacement fixture preserves page 1–9 text, crop boxes and an annotation. A rotated/cropped scan fixture verifies page size and both input files. Page edits refuse PDFs with dPDF review metadata because PDFKit leaves the existing catalog data in place when pages move. The original and an existing output remain byte-identical on refusal. Thumbnail drag, encrypted editing, exact untouched streams, forms, and bookmark/link interoperability remain unqualified. |
| Marks (R-SIG-1–7) | Local signature/stamp library, image cleanup, millimetre sizing, placement and export with per-tab undo. The toolbar also places a saved asset at its preferred size. | PNG/JPEG and clipboard image import, white-background removal, an image studio with drag or numeric pixel crop, deskew and black/white levels, click, drag or numeric positioning and drag resizing in the current-page preview, independent millimetre width and height with aspect lock and reset, opacity and export to a separate PDF. A private local library stores named assets with original bytes, prepared images, cleanup settings, kind, optional notes, and preferred width and opacity. Crop & Clean reopens with the saved source and parameters. Older entries retain the prepared image they were saved with. The reader toolbar reopens an asset at that size, verified by reloading one and measuring its emitted annotation on a cropped, rotated PDF. The export contains a printable image appearance in a standard stamp annotation. XCTest covers all four rotations with a nonzero crop origin, transparency, custom page units, existing marks, and byte preservation for the source PDF and image. A JPEG fixture verifies red and blue ink and underlying page content after background removal. A separate two-page export and its native Print to PDF output were rendered in Poppler. The panel can save new default dimensions and records when a saved mark is added to a draft or successfully exported. Native tests drive drag and numeric sizing on a rotated custom-unit PDF and measure both dimensions in the exported annotation. Multiple marks remain in their source tab until export. The reader shows draft overlays and supports selecting any draft by page, editing it with the placement controls, removing it, and undoing and redoing additions, edits, and removals. Saving exports them together and clears history after success. The reader handles draft selection, dragging, resize handles, and Delete. Native events verify move and resize after display rotation on a custom-unit PDF, and each gesture is one undo action. A local checkpoint can restore mark drafts after restarting. |
| Review (R-REM-1–6) | Owned native PDF notes, highlights and underlines, revisions, filters, and edited/clean-copy export. | The reader parses the upstream review catalog and links revisions to owned PDFKit annotations. A tab-local view filter supports all, active, selected, and hidden remarks. The reader can jump to a visible remark using the native annotation’s page, bounds, and text. Export Review Copy persists the current filter or shows all revisions in a separate PDF, including owned annotation display and print flags. A Fedora-format fixture covers Unicode labels, updated native text and page, preservation of foreign annotations and source bytes, and exporting an already exported review. Clean Copy removes the review catalog and owned remark threads while preserving foreign annotations and source bytes. Owned popup and reply threads inherit their root remark’s visibility in the reader and the exported copy. Creating and editing remarks and revisions remain open. |
| Recovery (R-INT-3) | Local drafts can be restored or discarded. The source PDF remains unchanged. | Mark changes produce a private local checkpoint. The File menu controls automatic backups and reopens or discards existing checkpoints. A privacy command deletes all backups while keeping open work and the source PDF. Verified with the original PDF replaced before recovering, then a protected export to a separate file. Review draft recovery remains open. |
| Secure Signature Block (R-SSB-1–8) | Experimental prototype is separate from production. | Pending. Independent live-content removal, preservation and editor checks are required. |
| Send back (R-SHR-1–2) | Practical saved-file reveal and path-copy fallbacks. | File menu exposes Show in Finder and Copy File Path for the saved PDF. |
| Packaging and integration (R-PLAT-6–7, R-UI-6) | Platform packaging and registration qualification are separate from reader tests. | The static policy check verifies Finder PDF viewer registration. XCTest dispatches Control-Tab through the window and opens and cancels real Open and Save As sheets. Installer execution, real Finder drops and deeper keyboard focus acceptance are separately tracked. |

## Upstream changes since 0.1.54

For 0.1.58, the Mac shows page and zoom values at the minimum reader size, offers the last saved copy from its source tab through native sharing, and rechecks open files before publishing a staged Save As.

Native tests cover the 0.1.57 Pages sidebar and saved-mark shortcuts, the
0.1.56 search-limit boundary and printer choice, and the 0.1.55 page and zoom
field cancellation on document switches. High-bit-depth mark exports are
checked for complete PDF image streams and test-rendered in Poppler.
Native fixtures cover review reply isolation. Review draft recovery remains open.
The primary repository also changed its PDFium pin and Linux and Windows
publication tooling. The native Mac build uses system PDFKit and its own
release lane.

## Validation

`./build test` ran under `/app/dPDF.mOS` on Apple silicon with macOS 27.2.1.
Nine XCTest cases use generated fixtures and an AppKit workspace window. The
suite also exercises selected-tab visibility when twelve tabs overflow the strip.
The packaged smoke used generated 50-page and cropped/rotated 3-page PDFs,
verified 100 matches, stepped to the third match on page 2, selected a bookmark,
rotated and fit the view, saved a copy and reopened it via the file picker.
The contract and UI-exported copy both had SHA-256
`c6327e578b0acda7e5279551c4889b0059c01581ff7534710af4cfc1dffa5a86`.
The current contract adds the upstream fixture, current-page selection and
Control-Tab regressions, and an AppKit print-engine diagnostic. Run `./verify`
for exact-source and exact-artifact receipts. The GitHub workflow defines
separate Apple silicon and Intel execution jobs. macOS 13 execution, operator
Retina and accessibility acceptance, physical print scale, installation, signing and
release qualification require separate evidence.
