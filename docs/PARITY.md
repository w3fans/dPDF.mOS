# macOS coverage against dPDF 0.1.71

Upstream product version 0.1.71 is pinned to the public development contract in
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

| Workflow | dPDF 0.1.71 reference | macOS development build |
| --- | --- | --- |
| Open and navigate (R-READ-1–3, R-READ-7–9) | File picker, dropped and command-line PDFs, multiple tabs, page entry, thumbnails, bookmarks and password retry. | Native picker, Finder/Launch Services, drop, command-line file paths and password prompt. Each tab retains its own PDFKit view, page, layout, zoom, and search. Picker, multi-file delivery, bookmarks and tab selection exercised in the packaged app. Page entry clamps positive page numbers to the end of the document and shows feedback for invalid page and zoom input. Two-page navigation keeps the same side between spreads. Native tests exercise invalid input beside a long review label and both sides of a zoomed spread. A native pasteboard regression drives both drop destinations, cancellation, duplicate paths and symbolic links, tab switching, and source-byte preservation. The test uses AppKit callbacks and exercises the same open queue as the picker, Finder and CLI. Opening the same canonical path again retains its tab, page and zoom. Disk reads and initial PDF parsing for new tabs run in the background. A gated 320-page fixture verifies that the current reader can navigate while the next file is loading, that queued files open in order, and that copy publication protects queued paths and hard links. File → Open PDF in New Tab opens a separate view. The packaged password smoke drives the native prompt and verifies that repeated open requests do not create extra prompts. Authentication runs off the main thread, Escape cancels the attempt, and the prompt rejects passwords outside the shared 4,096-byte single-line format. A gated regression checks cancellation and verifies that a late authentication result cannot open the PDF. Physical Finder drag replay remains unqualified. |
| Render and select (R-READ-4–5, R-READ-13) | PDFium software rendering, viewport and thumbnail caches, rectangular text selection, and three layouts. | PDFKit crop-box rendering, native text selection and copy, thumbnails, single page, continuous and two-page views. Generated crop/rotation fixtures verify a rendered page and match bounds. The shared fixture tests Control-Tab, current-page Select All and control accessibility labels. Clipboard readback runs on isolated CI hosts only. Option-drag or Edit → Select Text in Area selects text in a rectangle. Native window events verify a two-column selection before and after zoom and rotation and that Esc clears it. Renderer equivalence and VoiceOver remain open. |
| Zoom and rotation (R-READ-6, R-READ-11) | Fit width/page, 100%, 10–600%, center/pointer zoom, reflow anchors and physical `/UserUnit` scaling. | Fit width/page, 100%, percentage entry, trackpad zoom, Command-wheel zoom and view rotation. The tests verify zoom, layout and tab restoration. A native fixed-zoom regression checks the pointer anchor and the reading anchor across layout change and rotation. Native tests exercise Command-wheel over margins and page gaps and preserve the reading anchor when changing between fit modes and Actual Size on a long continuous PDF. Anchor tolerances across physical display scales remain unmeasured. The reader normalizes the PDFKit zoom factor by the page’s physical `/UserUnit` in Single Page and by the document’s uniform unit in Continuous and Two Pages. A native regression measures rotated and cropped pages with units 0.5, 1, and 2, including navigation at a fixed percentage. With qpdf installed, a mixed-unit PDF opens with a separate physical-coordinate presentation. Native tests measure all three units in continuous and facing layouts, text geometry, internal link destinations, and checked exports that translate review and mark coordinates back into the original PDF units. Without qpdf, mixed Continuous and Two Pages use PDFKit’s native geometry. Tests for password-protected mixed layouts verify owner and reader unlock, retained encryption and access permissions, and a byte-identical Save As. Complex annotation types remain unqualified. |
| Find (R-READ-10) | Case-insensitive occurrence-level search, temporary geometry, previous/next wrapping, 10,000-match cap. | Asynchronous PDFKit search per tab, temporary highlights and the same cap. Tests cover 100 occurrences on 50 pages, mixed crop/rotation, case insensitivity, exactly 10,000 matches, overflow, cancellation, empty and absent queries, and wrap. The packaged contract shows the active and secondary matches on the same page. Closing Find cancels an unfinished query without moving the reader. A regression verifies cancellation through Escape, retrying the same query and retaining completed matches. Search starts or restarts the query. Return steps through an already completed query. Switching tabs cancels unfinished searches and retains completed results. The native regression drives the Search button and checks tab position and result restoration. Find sends only visible-page highlights to PDFKit. A 240-page regression checks that all 10,000 retained matches remain navigable, including wrap, while highlights follow page jumps and continuous scrolling. |
| Save As (R-INT-2, R-INT-5) | Atomic copy of the immutable input, including encrypted bytes, with source-identity protection. | Reads and retains the original data, writes a sibling temporary file, then renames it over the destination using the same open directory. A native regression moves and recreates the destination folder and retargets a folder alias. The export refuses both, keeps prior outputs and removes its staged PDF. The regression also verifies saving to a drop folder that can be written but cannot be listed. Protects open source paths, hard links and symlink aliases. Tests cover existing destination replacement, a changed or deleted input, view rotation, encrypted bytes and invalid destinations. A copy exported and reopened with native dialogs passed `cmp`. |
| Print (R-PRN-1–6) | GTK/CUPS and Windows system dialogs, range and current page, fit or actual size, 300-DPI targets, and Quick Print. | Native Print supports all/current/disjoint ranges, Fit to Paper, Actual Size on standard and custom PDF page units, and protected Print to PDF. The native dialog and Quick Print share the last successfully submitted queue by stable ID. Quick Print shows display names and sends the selected queue ID to CUPS. System Default and Other Printer work when discovery is empty or unavailable. A fixture verifies the literal CUPS arguments and original PDF bytes for both choices, including retrying a blank queue name and restoring the last successful manual choice. Tests cover legacy display names, renamed queues and ambiguous names. Native Print prepares the selected snapshot, review filter and any required raster pages off the UI thread, then creates the AppKit print operation on the main thread. With qpdf, unencrypted selections that need no physical-unit conversion first prepare a compact vector PDF with the document catalog and active review print flags. A regression checks compressed streams, crop/rotation, print flags and AppKit Print to PDF page order. PDFKit remains the fallback if the helper fails. A native test navigates during a stalled helper, verifies it is reaped on Quit before the dialog opens, and checks that a successful background job still protects the closed source and its aliases. Native Print and Save as PDF build a separate snapshot of the selected pages even when page editing is forbidden. They rasterize password-protected pages when the document limits print quality or prohibits copying. A system Print-to-PDF test checks selected pages, ciphertext preservation, refusal with printing disabled, extractable text only when allowed, and image dimensions corresponding to 150 and 300 dpi at source page size. Both print paths check high-quality permission with qpdf for reader passwords because PDFKit can report it for a low-quality-only file. When the check is unavailable, the job uses a 150 dpi raster at source page size. Tests cover failed-submission and file-output preservation and fallback when a queue is absent. XCTest covers the native dialog cancellation, page ordering, source bytes and hard-link rejection. The active review filter controls which owned remarks print. An AppKit Print to PDF regression compares rendered review and foreign highlights for the same source. Unsaved marks or review changes must be exported before printing or editing pages. A Xerox WorkCentre 6605DN IPP Everywhere queue reported one sheet completed in 26 seconds through the same AppKit print code. The hardware test supplied settings programmatically. File → Quick Print submits an unencrypted PDF snapshot via macOS CUPS, with validated ranges and the requested scaling. Disjoint ranges use a private vector PDF subset with qpdf, prepared off the UI thread, and fall back to CUPS ranges if assembly fails. Fixtures verify these paths against the immutable opened bytes, including text, crop, rotation, page units, and review print flags, even when the file on disk is replaced. When an unlocked PDF allows printing, Quick Print prepares only the selected pages in the background from a separate document opened from captured bytes. Review-filter preparation also runs in the background. A native test navigates the source tab while a protected job runs, captures the actual spool data with a fixture process, and checks cropped page geometry after the source path is replaced. For unencrypted Quick Print jobs, qpdf updates only owned review annotation flags. Tests verify byte-identical compressed page streams in complete and disjoint jobs, retained foreign annotations and PDFKit fallback on helper failure. Rendering and review traversal check cancellation between pages, and quitting reaps the review helper before submission. Tests preserve source ciphertext, refuse printing when denied, and verify a raster-only spool PDF when copying is denied. A native Print to PDF regression measures doubled glyph extent for a rotated, cropped page with a UserUnit of 2. On Quit, Quick Print cancels and reaps qpdf before CUPS launch or waits for the bounded submission result. A native run-loop regression exercises both phases with fixture processes and checks that an unconfirmed submission runs only once. Physical ruler measurements remain open. [PDFKit print operation](https://developer.apple.com/documentation/pdfkit/pdfdocument/printoperation(for:scalingmode:autorotate:)) |
| Page operations (R-PAGE-1–8) | qpdf-based replace, insert, remove, reorder, extract, merge and rotate into a new copy. Also accepts bounded PNG/JPEG inputs. | The Pages sidebar and the File menu open the same native PDFKit page editor. The sidebar action starts on the current page and fits at the minimum reader width. Page edits export and open a separate copy. Extract Pages builds a fresh catalog, as on Fedora. When extracting or importing pages with qpdf, retained PDF annotation threads keep their popup and reply links. Native fixtures verify a reviewed extract and a cross-page reply in an ordinary PDF. A qpdf fixture verifies raw streams, crop boxes, rotations and a retained annotation, and checks that source outlines and catalog settings are omitted only on extraction. Extract accepts ranges in the entered order, including repeated pages. Remove and both rotation directions apply each selected page once. A blank range selects every page. Reorder accepts a complete permutation expressed as page numbers or ranges. A regression verifies repeated extraction in reverse page order, raw stream bytes and distinct cross-page reply targets. Insert, replace, and append accept PDF or bounded PNG/JPEG inputs. Insert and append preserve the entered order and allow repeated pages. A blank selection includes every source page, and append applies the selection to each donor. A regression checks raw streams from two donors and each repeated page’s popup links. A ten-page replacement fixture preserves page 1–9 text, crop boxes and an annotation. A rotated/cropped scan fixture verifies page size and both input files. JPEG replacement verifies byte-identical embedded data for an unmodified scan and a fitted-width 300-dpi limit for a wide scan. Resized or EXIF-oriented scans use compact DCT streams. A color fixture verifies phone-photo orientation, and an oversized physical page is refused before publication. With qpdf, replacement scans retain the target page’s coordinate unit. The regression checks rotated pages at units 0.5 and 2, physical raster sizing, original streams on untouched pages and bookmark/link destinations. With qpdf, edits to a reviewed primary PDF reconcile the catalog against the retained annotation threads and their new page positions. A generated review fixture verifies reorder, rotate, remove, insert, append, replacement and extraction, retaining original stream bytes and checking revision settings, replies, visibility and foreign annotations. With qpdf, insert, append, and replace accept reviewed donors and carry their annotations and reply links. The base document keeps its own revision catalog. A clone with the same workspace imports its annotations under a separate name, so they also survive Save Clean Copy. Malformed reviews refuse assembly. The original and any existing output remain byte-identical on refusal. With qpdf installed, unlocked protected sources that allow assembly can be edited into an unencrypted copy after confirmation. A native test rotates a page and checks the text, annotation, outline, protected source bytes, and refusal when assembly is denied. The reorder panel uses a native thumbnail table with drag insertion targets, move buttons, typed preview, and reset. The modal regression drives the table and move controls, checks insertion index handling, reopens the copy and verifies page text, rotations, and source bytes. With qpdf installed, rotate, reorder, extract, remove, insert, and append assemble from the exact PDF snapshots and preserve their streams. A regression checks raw content bytes, a retained bookmark’s destination after reorder, and donor bytes. The replacement workflow preserves the base and donor page streams and retargets bookmarks from the replaced page to the incoming page. A regression checks the raw content and the replacement bookmark’s destination. The reader prepares page edits in the background and rechecks open source files before publishing the staged output. The replacement test verifies inline and indirect internal links, legacy named destinations, a nested name tree, retained AcroForm field values, and unchanged external links. Boolean bookmark coordinates are refused before publication, matching Fedora; an existing destination and both input PDFs stay byte-identical. The table scrolls while dragging near either edge and resolves each insertion from the current pointer and viewport. A native modal regression drives scroll and drop callbacks on an 18-page PDF. It checks edge clamping, outside-drop refusal, the exported order and original bytes. Physical pointer replay, encrypted donor files, and complex forms remain unqualified. |
| Marks (R-SIG-1–7) | Local signature/stamp library, image cleanup, millimetre sizing, placement and export with per-tab undo. The toolbar also places a saved asset at its preferred size. | PNG/JPEG and clipboard image import, white-background removal, an image studio with drag or numeric pixel crop, deskew and black/white levels, click, drag or numeric positioning and drag resizing in the current-page preview, independent millimetre width and height with aspect lock and reset, opacity and export to a separate PDF. A private local library stores named assets with original bytes, prepared images, cleanup settings, kind, optional notes, and preferred width and opacity. Marks Studio opens from File even with no PDF. It imports PNG/JPEG or pastes an image, preserves the original and cleanup, and saves the name, kind, notes, opacity and millimetre dimensions. Reopening an asset restores its settings and supports changing its default size or placing it directly on an open PDF. Place on PDF arms the reader, where a page click creates a selected draft at the prepared size. The native regression verifies Escape, page navigation before placement, undo and redo, and export coordinates after view rotation on a cropped page with custom PDF units. A native regression drives the studio, reloads the asset, measures the resulting PDF stamp and verifies source bytes. Crop & Clean reopens with the saved source and parameters. Older entries retain the prepared image they were saved with. The reader toolbar reopens an asset at that size, verified by reloading one and measuring its emitted annotation on a cropped, rotated PDF. The export contains a printable image appearance in a standard stamp annotation. When qpdf is available, a marks-only export draws appearances with Core Graphics, adds their annotations to the original PDF objects, and retains the original page streams. A four-page test exports at each rotation, compares raw page streams and checks rendered ink and transparency. Review exports with marks require qpdf and update the review catalog, remarks, and mark appearances in one rewrite that retains the original page streams. Before publication, mixed exports compare raw page content and streams reachable from inherited page resources, including nested forms, scan masks, tiling patterns and fonts, accounting for renumbered objects. Verification also follows the page transparency group to its embedded color profile. A scanned PDF regression changes only the profile stream and checks that export refuses publication while retaining the existing copy and drafts. The scanned-PDF regression checks both printable marks and verifies that a rewrite that recompresses page content leaves the destination and drafts intact. Filtered and clean review exports update the annotation and catalog objects without reserializing page content. Tests compare stored stream bytes in marked, filtered and clean copies, including a compressed, rotated two-page PDF and an image-only PDF with an embedded JPEG. The no-qpdf test checks that a mixed export keeps drafts and leaves the destination untouched. Review-only and marks-only workflows retain their PDFKit fallback. Review catalog rewrites accept inline and multiline classic PDF trailers and identify catalog, remark, ownership and visibility failures before publishing. The no-qpdf writer attaches standard authored annotations directly to the saved PDF page tree, with the same markup appearance and minimum PDF 1.4 version as the qpdf path. Tests inspect the saved Form streams and measure the rendered highlight and underline on a rotated page. A fixture covers attachment to pages with and without existing annotations, retention of a foreign author, and rejection of a mismatched page tree. Export verification checks the page, revision, kind, and text of each retained or new review remark, and reports unexpected reply or popup counts. Draft preparation runs in the background and publishes against the sources open at completion. A native regression switches tabs, edits a mark and a remark during export, checks the captured draft in the copy, and protects a destination opened while preparation was running. Marked and reviewed copies restore the captured page, layout, zoom, view rotation, and reading anchor. A native regression selects a background copy and compares both viewport coordinates and the rotation stored in the PDF. XCTest covers all four rotations with a nonzero crop origin, transparency, custom page units, existing marks, and byte preservation for the source PDF and image. A JPEG fixture verifies red and blue ink and underlying page content after background removal. A separate two-page export and its native Print to PDF output were rendered in Poppler. The panel can save new default dimensions and records when a saved mark is added to a draft or successfully exported. Native tests drive drag and numeric sizing on a rotated custom-unit PDF and measure both dimensions in the exported annotation. Multiple marks remain in their source tab until export. The reader shows draft overlays and supports selecting any draft by page, editing it with the placement controls, removing it, and undoing and redoing additions, edits, and removals. Saving exports them together and clears history after success. The reader handles draft selection, dragging, resize handles, Delete, and Escape to cancel an active drag. It exposes inline Apply, width and height in millimetres, 0–100 percent opacity, aspect lock, Reset Size, Remove, Undo and Redo. A native regression verifies custom locked ratios, tab isolation, and persistence of reset dimensions through draft recovery and export. Native events verify move and resize after display rotation on a custom-unit PDF, and each gesture is one undo action. The toolbar shows a direct Place button and identifies the asset when exactly one mark is saved. Multiple assets use the picker. Escape dismisses the saved-mark dialog. Return in the inline opacity field applies the change, with native key-event coverage for both actions. A local checkpoint can restore mark drafts after restarting. |
| Review (R-REM-1–6) | Owned native PDF notes, highlights and underlines, revisions, filters, and edited/clean-copy export. | The reader parses the upstream review catalog and links revisions to owned PDFKit annotations. A tab-local view filter supports all, active, selected, and hidden remarks. Opening a reviewed PDF restores its saved filter in the reader before attaching thumbnails. Annotation graph preparation runs on the background open or password worker, and on the page-size worker when it produces a new presentation. A gated test navigates the previous tab during preparation and verifies that the installed reader uses the prepared review. A regression covers externally changed visibility flags on owned remarks and a cross-page reply, unchanged foreign annotations, and byte-identical Save As. The Review sidebar lists visible owned remarks, jumps to their page and bounds, shows an editable text area, and supports Update Text, Remove and Show Remarks. Native controls are tested at the minimum reader size, across tab switches, and through an edited-copy round trip. Save As opens the native destination picker directly for review drafts and exports the active tab filter. A sheet regression checks the saved filter and print flags. Export Review Copy persists the current filter or shows all revisions in a separate PDF, including owned annotation display and print flags. A Fedora-format fixture covers Unicode labels and confirms review exports update the stored page, bounds, and text after external edits, drop a deleted remark from the review catalog, and preserve foreign annotations and source bytes. The same fixture re-exports a review copy. Clean Copy removes the review catalog and owned remark threads while preserving foreign annotations and source bytes. Owned popup and reply threads inherit their root remark’s visibility in the reader and the exported copy. The reader creates named or numbered revisions and places notes, highlights, and underlines as native annotations. Review drafts have separate undo and redo history. The Review sidebar exposes history buttons and handles native Undo and Redo shortcuts while visible. A native regression sends shortcuts through the window and verifies isolation between review drafts, draft marks, and uncommitted remark text. A rotated-crop fixture exercises native clicks and drags and verifies the exported revision catalog, printable annotations, and source bytes. The edit dialog updates a remark’s text or removes its owned thread. Native tests verify undo, reopened text with retained replies, thread removal, and preservation of foreign annotations. One export saves pending review remarks, signatures, and stamps. A clean output includes marks and leaves both kinds of draft in the source tab. An existing reviewed PDF accepts more marks without losing review data. |
| Existing digital signatures (R-INT-4) | Ask before exporting edits that can invalidate an existing signature. | Page, mark, and review exports share the native confirmation. Insert, replace and append also check the exact donor snapshots for digital signatures. The native append regression cancels and then confirms the warning, verifies original stream bytes after confirmation, and checks that cancellation preserves an existing destination. A generated fixture covers the signature dictionary, a blank field, a catalog certification entry, Cancel, and byte-identical ordinary Save As. |
| Recovery (R-INT-3) | Local drafts can be restored or discarded. The source PDF remains unchanged. | Marks, revisions, and review remarks share one private local checkpoint per source tab. The File menu controls automatic backups and reopens or discards existing checkpoints. The reader shows the active tab’s pending, saved, retrying, failed, or disabled state for mark and review drafts. A test temporarily removes the recovery directory, observes a retry, restores storage without further editing, and reopens the automatically saved snapshot. It also checks that another tab can save independently and that disabling recovery retains earlier checkpoints. A privacy command deletes all backups while keeping open work. Tests reopen legacy mark-only archives, recover review-only and mixed drafts, then export after the original PDF has been replaced. Failed export preserves the checkpoint. A protected mixed draft stores source ciphertext, asks for the password on recovery, and can export an unencrypted marked and reviewed copy with confirmation and qpdf when the source permits commenting. |
| Secure Signature Block (R-SSB-1–8) | Experimental prototype is separate from production. | Native generated-only diagnostic covers the 32 geometry cases, indirect resources and 14 refusal fixtures. Production baking, the region editor and digital seals remain open. |
| Send back (R-SHR-1–2) | Practical saved-file reveal and path-copy fallbacks. | Share PDF, Show in Finder, and Copy File Path use the source tab’s original file or latest saved copy. A native regression verifies the save prompt for pending marks, placed marks, and review drafts. |
| Status bar (R-UI-4) | Page and total, layout, zoom, and the active review revision and visibility. | The native window reports those values and indicates when a save or print operation is in progress. A native regression drives page, layout, zoom, and review changes and checks long revision labels at the minimum window width. |
| Reader and print preferences | Theme, sidebar visibility, layout, printer and print scaling persist between launches. | Native preferences remember appearance, sidebar visibility, last selected layout for new tabs, printer after submission, and scaling. A fresh workspace restores saved controls and leaves unknown preference values intact. |
| Packaging and integration (R-PLAT-6–7, R-UI-6) | Platform packaging and registration qualification are separate from reader tests. | The static policy check verifies Finder PDF viewer registration. XCTest dispatches Control-Tab through the window and opens and cancels real Open and Save As sheets. Installer execution, real Finder drops and deeper keyboard focus acceptance are separately tracked. |

## Upstream changes since 0.1.54

The Launch Services acceptance check drives the packaged reader through a
multi-file launch and subsequent opens, including a Unicode filename and an
alias of an open PDF. The native window represents its active file and names
it in the title. The check verifies tab order, alias reuse and original bytes.

The 0.1.65–0.1.68 alignment adopts the shared reader fixture that exercises
broken bookmarks and non-regular PDF inputs. Page-copy dialogs start in the
source folder. Continuous navigation adjusts horizontal position to reveal a
narrower target page and preserves a fully visible portion of a wider page.
Mark and cleanup inputs reject special files before reading, saved mark
metadata reads use a bounded descriptor, and rotated mark placement preserves
physical dimensions at the page edges. The raster corpus retains its original
0.1.64 fixture provenance.

The Mac uses a serial background open queue and native preferences. A native
regression stalls a 320-page open, queues requests through open and save
sheets, and checks tab order, duplicate suppression and original PDF bytes.
An active sheet keeps its source tab until it closes. Native startup checks
restore valid preferences and use defaults for wrong-type values, fractional
layout numbers and unknown layouts. They confirm that fallback leaves the
stored values intact and that numeric printer preferences cannot select a
queue. The Fedora preferences-file FIFO fixture remains unqualified on macOS.
The AppKit drop regression puts a no-writer named pipe before a valid PDF.
The reader reports the failed file in its status bar and opens the next PDF
without an intervening dialog. The test also checks feedback in an empty
reader and confirms that the pipe and both input PDFs are preserved.
The 180-PDF AppKit drop fixture opens every file in order and leaves the
displayed reader usable while intermediate tabs load in the background.
The final PDF is selected, Control-Tab visits each tab in order and scrolls
it into view, and the original files remain byte-identical. Tab controls
survive selection and insertion, and the close button removes its own tab.
PDFKit owns native display layout and thumbnail scheduling.
The native keyboard regression checks the Command-A menu binding and sends
its action through the focused AppKit responder while placement is armed. It
verifies selection on the current PDF page, selection in the Find field and
untouched placement state. Placement ignores native scrollbar clicks.

For 0.1.59, native print output checks PDF sources opened during destination selection and rechecks them before publication. Review dialogs keep long revision labels within the control widths.

For 0.1.58, the Mac shows page and zoom values at the minimum reader size, offers the last saved copy from its source tab through native sharing, and rechecks open files before publishing a staged Save As.

Native tests cover the 0.1.57 Pages sidebar and saved-mark shortcuts, the
0.1.56 search-limit boundary and printer choice, and the 0.1.55 page and zoom
field cancellation on document switches. High-bit-depth mark exports are
checked for complete PDF image streams and test-rendered in Poppler.
Native fixtures cover review reply isolation and recovery of review-only and mixed drafts.
The primary repository also changed its PDFium pin and Linux and Windows
publication tooling. The native Mac build uses system PDFKit and its own
release lane.

PDFKit renders the continuous viewport. dPDF chooses the resize anchor from the visible pages and coalesces resize work. Fit and reading-position changes use the clipped PDF area so scrollbars that take up space are outside the anchor geometry. A 640-page regression checks the reading point at fixed zoom and Fit Width and checks that navigation takes precedence over a queued resize. In a zoomed two-page spread, a page jump brings the requested side into view. The native regression checks both sides and a fitted spread. The active reader gets a display pass before dPDF attaches the thumbnail sidebar. A 120-page regression checks deferred attachment, tab switching and hidden sidebar sections. PDFKit controls page rendering and adjacent-page prefetch order. Cross-platform rendering throughput and prefetch priority remain unmeasured.

The 0.1.69–0.1.70 alignment accepts indirect review catalog metadata and
null annotation arrays. The native recovery picker offers a saved checkpoint
once while its draft stays open and keeps the stored copy until save or discard.
The deletion dialog reports an unavailable store, preserves checkpoints and
live drafts, and retries successfully after the original folder returns. A
redirected folder cannot receive new checkpoints. Marks Studio and CLI import
share proportional defaults for tall
images, and locked draft sizes are checked before the ratio is applied.
Packaged checks cover cleanup-settings aliases and unchanged source streams.
The Fedora 0.1.71 alignment covers review changes, recovery, navigation, and
benchmark reporting. Automatic revision names skip existing labels. At exactly 1 MiB,
the native review test refuses edits that would grow the metadata, preserves
the active revision and undo history, and retries successfully after a remark
is shortened. The benchmark flags changes strictly above 10 percent and
flags a positive change from zero without computing a percentage for it.
Closing a tab queues removal of its checkpoint behind earlier recovery work.
A native test holds the recovery worker while the tab closes and the remaining
PDF navigates. Quit drains queued removals after discard is confirmed, and a
removal error appears in the reader status bar. A separate recovery test opens
the retained PDF with a stamp and 240 large remarks from a new recovery session
after the file on disk has been replaced.
The continuous-layout regression leaves a page with three draft remarks and a
stamp, verifies that their bounds are outside the visible viewport, then
returns to the page and checks the displayed remarks and rendered stamp.
PDFKit resolves rectangular selection directly. A native drag over a blank
area clears the previous text and its copy state. The upstream PDFium update,
isolated Linux CUPS fixtures, and Fedora RPM and Windows installer changes
apply to their respective platforms.
The native print helper accepts Fedora's summary receipt mode. The test
keeps the summary bounded for 100,000 selected pages and preserves the
detailed format for diagnostics. The native Review sidebar clears the selected
remark and its unapplied edit when arming new placement. Selecting an existing
remark cancels placement. Changing only visibility or the revision filter
preserves the armed remark. The AppKit regression drives both dialogs and places
a new note on a rotated PDF page.

## Headless reader

The Mac app executable runs the Fedora reader probes for opening, page
metadata, search, rectangular selection and PPM rendering without opening a
window. The unchanged upstream reader suite checks rotation and crop
coordinates, case-insensitive occurrence counts and the 10,000-hit boundary.
Native tests confirm that Find and Find Next stay inactive before a PDF is open.
F3 and Shift-F3 reveal Find and step through the active document's saved
results. These keys keep focus and any unsubmitted query where they were.
The AppKit keyboard regression checks both directions, wrapping and Command-G.
Additional packaged checks validate the native version, PPM dimensions and
source-alias protection. Probe timings and pixel checksums describe PDFKit.
The `--benchmark-reader PDF [--compare-eager]` command emits the shared benchmark
JSON for PDFKit. It measures read, load, metadata, first-frame, and render times
with a bounded 64 MiB diagnostic raster cache. The optional comparison checks
physical crop boxes and rotation from Core Graphics against loaded PDFKit pages.
The system links PDFKit at launch, so the report records zero for a separate
engine bind. Timings are for the headless diagnostic.
`Scripts/compare-reader.py` alternates baseline and candidate runs on the same
Mac across Fedora's six generated reader workloads. The JSON report records
executable and PDF hashes, raw measurements, medians and differences exceeding
the upstream 10 percent investigation threshold. Reports are published
atomically after both executable hashes are rechecked. The packaged test
verifies direct, symbolic and hard-link output refusal and checks that a failed
benchmark preserves an existing report.
Each run also records peak resident memory in KiB from the individual child
process. The `--buffer-probe` mode uses Fedora's 64 MiB padded PDF to compare
headless reader buffer costs, and the packaged test checks its size, rendering
and report data.
The `--check-render-tiles` diagnostic renders at fixed canvas dimensions and
quarter turns using the same PDFKit drawing path as the page probe. Tile cores have a 64-pixel sampling margin. Quarter turns are applied to sampled
pixels to keep Quartz interpolation independent of the requested orientation.
Both buffers of a turned tile fit the existing 1 MiB tile budget. The diagnostic compares each core against
the full-page reference and reports native edge differences. The command
returns failure when any pixel differs and can save a PPM reference to a
separate path.
With a graphical login, `--smoke-ui SAMPLE.pdf` opens the shared contract sample
in the AppKit reader and verifies the first page, thumbnails, text drag, Select
All, Find, tab switching, page entry, facing view rotation, fit and byte-identical
Save As. It checks refusal of another open PDF, a missing folder, and a
directory destination. It exercises invalid range feedback through the native
print settings controls and opens and cancels the macOS print panel. Its
scratch copies are local and the original stays untouched.
With `DPDF_SMOKE_TABS`, the native window tests twelve tabs, manual scrolling,
keyboard wrap, tab-local search and numeric fields, and closure and reopening.
`DPDF_SMOKE_TAB_SNAPSHOT` captures the selected overflow tab. With
`DPDF_SMOKE_VIEWPORT`, the window checks page-relative reading position during
zoom, toggling Find and the sidebar, and resizing across three layouts, two
zoom modes, and two rotations with both native scrollbar styles. When the
viewport center falls in a margin or gap, the nearest page edge keeps its
relative viewport position, subject to the scroll bounds. The viewport applies one follow-up correction
after a deferred PDFKit layout and drops obsolete corrections on navigation
or input. A native regression displaces the clip view after zoom and checks
anchor recovery and immediate navigation with the original tolerances.
`DPDF_SMOKE_PHYSICAL` checks mixed page units at 100%, Fit Page and Fit Width
with rotated crops, malformed review metadata, an unavailable helper and an
invalid page unit. Its restart scenarios compare physical stamp geometry and
original page streams after export. Fit Page and Fit Width are checked with
legacy and overlay scrollbars, including after draft recovery. Page fit uses
the clipped viewport after AppKit lays out legacy scrollbars. A gated qpdf fixture verifies that the native
reader stays interactive during mixed-unit preparation and restores its viewport,
selected text and Find state when the new geometry arrives. It also checks that
closing the tab cancels its helper. View → Retry Page Size Preparation replaces
a stalled helper without accepting its result. Quit waits for cancelled
page-size preparation before exiting. Recovery prepares mixed page units before
opening the restored draft, while another PDF remains readable. File → Cancel
Draft Recovery and Quit reap the helper and preserve the original checkpoint.
Draft lookup, loading, discard and Delete Recovery Drafts use the serial
checkpoint worker. The reader shows the pending operation and disables duplicate
recovery commands. A gated native regression navigates an open PDF while lookup
and deletion wait, cancels and retries lookup, reopens a saved remark, and
verifies that deleting its checkpoint preserves the open draft and both sources.
The page export diagnostic gates the qpdf
assembly, image replacement metadata and unit rewrite separately. It checks
that the reader can navigate, closing or quitting reaps the helper without
publishing a copy, and File → Cancel Page Export allows a successful retry.
Draft export checks gate decryption, annotation metadata, mark appearances,
review updates and original-stream verification. File → Cancel Review or Mark
Export keeps pending marks and remarks recoverable and lets the user retry.
Closing a tab cancels its export after the existing draft discard confirmation.
Quit waits for cancellation before presenting the draft discard confirmation.
A stalled PrintCore discovery fixture checks that Quick Print preserves reader
navigation and native printer IDs. Closing the source tab or quitting cancels
its helper before the printer picker can appear. A reviewed-print fixture gates
qpdf, navigates the source, then verifies source-tab close and Quit cancel
preparation before AppKit or CUPS handoff. A separate fake CUPS submission
completes after source-tab close, and Quit waits for its result.
Quick Print drains the CUPS response within the submission deadline and keeps
bounded diagnostic text. The regression recognizes a request ID after a large
response, requires a successful helper exit, and confirms that a response pipe
left open by a child process does not hang the reader or resubmit the job.
Quick Print and AppKit both reject invalid declared units on selected pages
before an Actual Size job is submitted. The regression replaces the source path
after opening and verifies that the check uses the captured PDF. Valid Quick
Print pages retain their original vector data and CUPS scaling options.
Other Fedora reader smoke modes remain open.
The smoke also verifies Escape in the native Share choice, the original-file
Finder selection, the saved-copy handoff, and canonical path readback on a
private AppKit pasteboard. Missing files and unsaved review drafts leave the
pasteboard unchanged. The diagnostic observes the selected handoff URLs.
`DPDF_SMOKE_PASSWORD=unlock|cancel|queue` drives the native secure password
dialog on generated fixtures. It verifies retry and input clearing, Escape,
queued opens, an exact encrypted Save As, and the confirmation and printable
stamp in an unencrypted edited copy. The packaged suite tests AES-128 and
AES-256, including a Unicode password with leading and trailing spaces.
It also corrects an invalid page range before the unencrypted-copy warning,
declines the export, then confirms a repeated and reordered extraction.
The packaged check compares the stored page streams with a decrypted fixture
and verifies the source ciphertext.
The same check rejects the encrypted source as a destination, reopens the
page editor with its previous range, and retries with a separate destination.
When Core Graphics accepts a Unicode password that PDFKit rejects, qpdf
prepares an encrypted reading copy with a temporary password, the same
permission bits, and the same authenticated role. Save As writes the original
ciphertext. A restricted fixture checks both reader and owner credentials,
low-quality printing, denied edits, and byte-identical copies.
`DPDF_SMOKE_RECOVERY=write|read|discard|clear` uses a separate store under
an explicit `DPDF_DATA_DIR`. The packaged check starts a separate process
for recovery, exercises the native menus and confirmation prompts, and
verifies that changed or missing source PDFs stay untouched. It also checks
that a Unicode-protected PDF's checkpoint retains the original ciphertext
without storing the password, prompts again on recovery, and retires the
checkpoint after a successful marked review export.
`DPDF_SMOKE_REVIEW` exercises native revision creation, placement, history and
the current-revision selector. Its edit and restart modes check clean copies,
failed and overlapping exports, hidden remarks, and checkpoint retirement.
The replacement mode removes an existing note and verifies that the new note
gets a separate identity and carries no reply from the removed thread.
The thumbnail mode toggles a saved highlight and compares raster colors in the
native sidebar. The missing-helper mode checks the visible error and continued
reading on two pages, then retries the same mixed export when qpdf returns.
The About menu opens an AppKit panel with the full Mac version, author, Mac
project links, bundled license and notices, and the same support URL and QR
destination as Fedora. `--smoke-about OUTPUT.ppm [dark]` writes the panel
and scrolled details as local captures without visiting a link. The component
notice identifies AppKit and PDFKit as the Mac frameworks.
`--smoke-marks IMAGE` drives native Marks Studio with a generated PNG or JPEG
and an explicit, empty library under `DPDF_DATA_DIR`. It verifies crop, deskew,
the captured original, saved dimensions, placement cancellation and reuse of
the cleaned pixels in a PDF draft. The editor can import or paste a replacement
source without reopening the picker. The smoke checks that an invalid paste
keeps the active asset, a successful replacement resets crop and asset fields,
and saving retains both the captured replacement bytes and the original asset.
Marks Studio crops accepted images at up to 16,000 pixels on their longest side.
A 14,000-pixel PNG checks source coordinates, saved-mark reopening, large
draft recovery, and compatibility with older crops made at 4,096 pixels.
The smoke also saves, resizes and places a mark within the same studio session.
Size-only saves refuse unsaved crop or cleanup changes. Library use is recorded
when the newly saved mark is actually placed on the PDF.
Marks Studio saves compatible PNG and JPEG assets in the shared library format.
The packaged checks verify schema metadata, cleanup, sizing, original bytes and
the two PNG images. Mac opacity is stored alongside shared metadata. TIFF,
previously downsampled crops and values outside the shared bounds can still be
saved as native Mac assets.
The shared mark verification also exercises the pinned upstream reader and
writer against native Studio assets in both directions. It runs the upstream
Rust modules on the Mac test host.
The native Studio and saved-mark placement dialogs disclose entries with
unreadable metadata while keeping valid assets selectable. The packaged
fixture opens a valid asset through both dialogs alongside a future-schema
entry and checks the unsupported metadata bytes.
`DPDF_SMOKE_MARKS_CLIPBOARD` exercises pasting from a private AppKit pasteboard.
`DPDF_SMOKE_MARKS_SNAPSHOT` captures the open studio to a PPM file.
The Fedora-compatible `--assemble` entry point uses the native page assembly
backend with qpdf. Its packaged tests verify all eight operation names, ordered
and repeated page selections, exact raw page streams, last-page replacement
bookmarks, and source and destination preservation on failure.
Native and command-line assembly detect PNG and JPEG signatures before trying
the PDF reader. The GUI reads the selected files in the cancellable export
worker. The fixtures append mixed sources with misleading or missing
extensions, compare retained streams, and reject output aliases of image inputs.
Scan resampling preserves the fitted rectangle calculated from the original
image. Packaged tests inspect the image transform after resampling a thin scan
and check the shared 16,000-pixel side and 128 MiB decoded limits.
High-bit-depth PNG replacement emits 8-bit color and alpha samples. A
packaged fixture checks complete streams, rendered transparency and color,
and unchanged scans and untouched PDF pages.
Overlay placement, scan replacement and Actual Size printing accept a null
UserUnit as standard scale and reject invalid declared units. Overlay export
checks placement against the same physical precision limit as Fedora.
The command-line `--overlay` accepts Fedora placement recipes and adds editable
image objects without rewriting original page streams. The packaged test checks
physical placement on a rotated and cropped page with a custom unit, alpha, and
protection of the PDF, image, and recipe.
The command-line `--review` reads and exports the shared JSON model, including
its visibility filters and clean copies. Packaged checks cover ownership,
cross-page movement of existing remarks and replies, byte-identical streams,
and rejection of a different workspace or aliased output.
The native scanned-PDF regression also verifies exact page streams and JPEG
bytes when exporting pending remarks with a signature and stamp, then filtering
or cleaning the reopened copy. A rewrite detected by the qpdf path leaves the
destination intact. The same fixture independently changes a nested Form
stream, a scanned image's soft mask, a tiling pattern, a transparency color
profile, an embedded thumbnail, page-level XMP metadata and an application stream
in the page's `/PieceInfo` dictionary. It also checks the document output
intent's embedded color profile. Each change prevents publication.
Successful mixed, filtered and clean copies retain the original stream bytes.
A PDF with saved stamps requires qpdf for review rewrites.
The packaged overlay check ports Fedora's 192 geometry cases across page units,
crop boxes, page and mark rotation, and opacity. It verifies the physical
matrix dimensions, original content stream bytes, and exact pixels outside
the placement. The CLI rejects a no-writer placement JSON pipe before reading
it and leaves prior output and input files intact.
The packaged page-edit check compares all nine retained renders and the donor
render in the ten-page replacement fixture. It also checks the Fedora nested
bookmark fixture after replacement and overlay, including named destinations,
bookmark zoom and styling, and chained and external actions. It resolves both
inline and indirect PDF action dictionaries before comparing their values.
Marks Studio accepts either dimension while the aspect ratio is locked. It
keeps the most recently edited dimension through cleanup preview updates and
rejects out-of-range portable dimensions before saving or placing a mark. A
native fixture enters the height, reopens the saved asset and measures the
resulting stamp appearance in a PDF with custom page units.
The `--marks` entry point implements Fedora’s cleanup, import, list, and sizing
commands. Marks Studio and the CLI share the default Mac library. CLI imports
keep the original image, cleaned PNG, thumbnail, and portable JSON metadata.
The Mac reader opens both portable assets and existing Mac entries. Packaged
checks cover crop and deskew, locked and free sizing, protected inputs, and
unsupported metadata.
The `--native-print` helper reads the PDF snapshot from standard input and
opens the AppKit print dialog. Its `--test-native-print` counterpart writes an
AppKit print-to-PDF file with a fixed A4 setup. Packaged checks cover all or
current pages, disjoint ranges, source aliases, and physical units in both
scaling modes. The receipt reports the selected pages and AppKit engine; GTK
raster metrics are specific to Fedora.

The experimental `--probe-block NEW_DIRECTORY GENERATED_CASE` command matches
Fedora’s generated fixture entry point. It accepts cases 0–31 and the named
graph and refusal fixtures. The native implementation checks the fixture’s
page graph and paint operators, rasterizes the region at nominal 400 dpi with
Core Graphics, and writes the combined image and removal control PDFs via
qpdf. The second page keeps its stored content stream. The packaged verifier
compares outside pixels, checks extraction and original-resource removal, and
tests output-directory protection and refusal of input paths. The optional
Poppler pass independently checks rendered appearance and text extraction.
Production secure export is disabled.

## Validation

`./build test` ran under `/app/dPDF.mOS` on Apple silicon with macOS 27.2.1.
Native XCTest uses generated fixtures and an AppKit workspace window. The
suite exercises selected-tab visibility when twelve tabs overflow the strip.
The routine packaged gate also runs 76 shared raster cases, including inherited
geometry, negative origins, forms, JPEG and large scanned pages. It retains
per-case pixel comparisons, the binary hash and the upstream revision. The
initial Apple silicon run on v0.1.64-m54 reported zero changed pixels in all 76 cases.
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
