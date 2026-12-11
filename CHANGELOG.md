# Changelog

## Unreleased

## 0.1.71-m1 - 2026-12-11

- Run all 76 shared raster fixture cases in Mac verification and retain their exact-build report.
- Verify every page render in the ten-page replacement fixture and protect nested bookmarks and chained actions through replacement and overlay.
- Skip existing automatic review revision labels, report the 1 MiB edit limit, and match Fedora's benchmark threshold and zero-baseline behavior.
- Keep tab closing responsive while recovery storage is busy and verify that large reviews reopen with their placed stamps.
- Keep the reader usable while finding, restoring, discarding, or deleting saved drafts. Show the pending operation and allow cancelling a queued restore.
- Verify that review exports with signatures or stamps preserve the document's embedded output color profile.
- Verify that marks and remarks remain visible after returning to a reviewed page and that selecting an empty rectangle clears the preceding text selection.

## 0.1.70-m18 - 2026-12-11

- Reject non-regular placement JSON before it can stall overlay export. Run the 192 shared overlay geometry and opacity cases in packaged verification.

## 0.1.70-m17 - 2026-12-11

- Reopen Find with F3 or Shift-F3 and step through results without replacing unsubmitted search text.

## 0.1.70-m16 - 2026-12-11

- Edit either dimension in Marks Studio while keeping the aspect ratio locked. Reject invalid portable dimensions before saving or placing the mark.

## 0.1.70-m15 - 2026-12-11

- Keep the current reader visible while a batch opens background tabs. Reuse tab controls and verify the Fedora 180-PDF drop and keyboard order on macOS.

## 0.1.70-m14 - 2026-12-11

- Report failed opens in the reader status bar so a named pipe or another invalid input cannot pause the remaining PDF opens.

## 0.1.70-m13 - 2026-12-11

- Verify original application streams in the page's `/PieceInfo` dictionary before publishing review copies with signatures or stamps.

## 0.1.70-m12 - 2026-12-11

- Bound Quick Print response memory and wait time. Preserve a valid CUPS request ID after verbose output and report unconfirmed submissions without retrying.

## 0.1.70-m11 - 2026-12-11

- Check physical page units in Actual Size Quick Print before sending the job to CUPS. Preserve the vector snapshot for valid pages.

## 0.1.70-m10 - 2026-12-11

- Record peak resident memory for each Mac reader benchmark run. Add Fedora's 64 MiB padded PDF buffer comparison.

## 0.1.70-m9 - 2026-12-11

- Open PDF URLs directly from Launch Services and show the active document in the native window title and proxy. Verify multi-file launch, Unicode names and reuse of open tabs.

## 0.1.70-m8 - 2026-12-11

- Keep scrollbar clicks from placing a pending signature, stamp or review remark. Verify that Command-A selects page text or the focused field while placement is armed.

## 0.1.70-m7 - 2026-12-11

- Fall back to reader defaults when saved preference types are invalid. Ignore numeric values stored as print queue names.

## 0.1.70-m6 - 2026-12-11

- Keep the active PDF in place while an open or save dialog is showing. Resume queued requests in order after the dialog closes.

## 0.1.70-m5 - 2026-12-11

- Keep draft checkpoints in the original recovery folder and report when the folder is unavailable. Preserve open drafts and checkpoint data when deletion is refused.

## 0.1.70-m4 - 2026-12-11

- Add a paired PDFKit reader benchmark for two Mac builds using Fedora's six generated PDF workloads. Protect the tested executables and existing reports.

## 0.1.70-m3 - 2026-12-11

- Separate editing an existing review remark from placing a new one. Changing the review filter keeps the pending placement text.

## 0.1.70-m2 - 2026-12-11

- Preserve original embedded thumbnails and page-level metadata when exporting review remarks with signatures or stamps. Refuse publication if either stream changes.

## 0.1.70-m1 - 2026-12-11

- Prepare saved PDF reviews in the background when opening a PDF, unlocking it or restoring mixed page sizes. The saved visibility filter still applies before the reader attaches thumbnails.
- Skip broken bookmark destinations, reveal mixed-width pages at fixed zoom and start edited-page copy dialogs in the source folder.
- Reject non-regular PDF and mark inputs without waiting for pipe writers. Bound mark metadata reads.
- Preserve physical mark dimensions when clamping placement to a rotated page edge.
- Reopen reviews with indirect metadata and cleared annotation arrays while retaining the original page streams.
- Use proportional defaults for tall marks, validate sizes before applying an aspect lock, and cover cleanup settings aliases in the export tests.
- Offer bounded print summaries for large jobs while retaining detailed diagnostic receipts.
- Stabilize rotated scan and JPEG tile comparisons by turning sampled pixels within the existing tile memory budget.

## 0.1.64-m56 - 2026-12-03

- Add the generated-only block probe for the Fedora fixtures. It uses Core Graphics at 400 dpi and verifies that the fixture’s live block objects are gone and that the second page is preserved.
- Stabilize the rotated JPEG tile comparison within the existing raster memory cap.

## 0.1.64-m55 - 2026-12-03

- Preserve embedded page transparency color profiles when exporting review remarks with signatures or stamps. Refuse publication if the original profile stream changes.

## 0.1.64-m54 - 2026-12-03

- Treat a null PDF UserUnit as standard page scale. Refuse invalid scale values for scan replacement and Actual Size printing, and check overlay placement against the shared physical precision limit.

## 0.1.64-m53 - 2026-12-03

- Refuse to publish a staged export if its destination folder has moved or been redirected. Remove the staged PDF from the original directory.

## 0.1.64-m52 - 2026-12-03

- Warn before publishing page edits that import pages from a digitally signed PDF. Cancel preserves the originals and any existing export file.

## 0.1.64-m51 - 2026-12-03

- Quick Print can use the CUPS system default or a manually entered queue, including when printer discovery cannot list any queues.

## 0.1.64-m50 - 2026-12-03

- Check passwords in the background. Escape cancels an in-progress unlock, including the qpdf fallback for Unicode passwords. Match Fedora’s single-line password limit.

## 0.1.64-m49 - 2026-12-03

- Read and parse PDFs in the background when opening files. Keep the current reader usable and protect files waiting to open from being overwritten by an export.

## 0.1.64-m48 - 2026-12-03

- Switch to the existing tab when opening a PDF again through the picker, Finder, command line, or drop. File → Open PDF in New Tab opens a separate view.

## 0.1.64-m47 - 2026-12-03

- Retarget inline and indirect internal links when replacing a page. Refuse invalid Boolean bookmark coordinates before touching the destination.

## 0.1.64-m46 - 2026-12-03

- Verify original page resource streams, including tiling patterns and embedded fonts, before publishing review copies with signatures or stamps.

## 0.1.64-m45 - 2026-12-03

- Embed high-bit-depth PNG scans with 8-bit color and transparency samples, matching Fedora’s exported page representation.

## 0.1.64-m44 - 2026-12-03

- Keep the fitted placement of thin scans when resampling them for PDF page assembly. Reject inputs above the shared decoding limits before raster allocation.

## 0.1.64-m43 - 2026-12-03

- Identify PDF, PNG and JPEG page inputs by their contents and read them in the cancellable export job. Mixed input lists also accept files with missing or misleading extensions.

## 0.1.64-m42 - 2026-12-03

- Restore the page operation and ranges when reopening the editor after a failed or cancelled export.

## 0.1.64-m41 - 2026-12-03

- Validate page selections in the editor before asking for export confirmation or a destination. Correct the range in the same dialog.

## 0.1.64-m40 - 2026-12-03

- Add a Search button to Find and cancel unfinished searches when switching document tabs. Completed results stay with their tabs.

## 0.1.64-m39 - 2026-12-03

- Report unavailable marks in the Studio and placement dialogs while keeping valid marks selectable. The CLI identifies unreadable entries.

## 0.1.64-m38 - 2026-12-03

- Read and resize shared marks created with Fedora’s usual directory permissions. Directories writable by other users are rejected.

## 0.1.64-m37 - 2026-12-03

- Save compatible Marks Studio assets in the shared dPDF format, with the original image, cleaned PNG, thumbnail and portable cleanup settings. macOS retains its opacity setting and keeps native entries for sources such as TIFF.

## 0.1.64-m36 - 2026-12-03

- Keep Marks Studio open after saving a new asset so it can be resized or placed immediately. Require a new asset save when the crop or cleanup changes.

## 0.1.64-m35 - 2026-12-03

- Crop and clean source images up to 16,000 pixels on their longest side in Marks Studio. Keep the saved crop coordinate scale and preserve the cleaned image dimensions through draft recovery.

## 0.1.64-m34 - 2026-12-03

- Import or paste a replacement image directly in Marks Studio. A failed replacement leaves the current image and edits available.

## 0.1.64-m33 - 2026-12-03

- Reuse an existing reader tab when dropping the same PDF again, including through a symbolic link. Open each distinct PDF in a multi-file drop once and in the order received.

## 0.1.64-m32 - 2026-12-03

- Verify that review exports with signatures or stamps preserve the original image mask streams, including masks on scanned images inside nested PDF forms.

## 0.1.64-m31 - 2026-12-03

- Retry stalled or failed mixed-unit page preparation from the View menu. Cancel older work and wait for pending page-size helpers to exit on Quit.

## 0.1.64-m30 - 2026-12-03

- Prepare mixed-unit draft geometry in the background. Cancel recovery from the File menu or wait for its helper to exit on Quit. A cancelled recovery leaves the checkpoint available for retry.

## 0.1.64-m29 - 2026-12-03

- Cancel pending reviewed print preparation when its source tab closes. Keep an in-flight CUPS submission running and wait for its result on Quit.

## 0.1.64-m28 - 2026-12-03

- Discover Quick Print queues without blocking the PDF reader. Keep the printer choice tied to its source tab and stop discovery when that tab closes or the app quits.

## 0.1.64-m27 - 2026-12-03

- Recalculate page fit when legacy scrollbars change the clipped viewport. Check both scrollbar styles when opening and recovering mixed-unit PDFs.

## 0.1.64-m26 - 2026-12-03

- Cancel pending signature, stamp and review exports without publishing a partial copy. Keep the saved draft available for retry when cancelling from the File menu or staying in the app after Quit.

## 0.1.64-m25 - 2026-12-03

- Cancel pending page exports from the File menu, on tab close, or on Quit. Stop qpdf before an abandoned export can replace its destination, then allow a fresh export.

## 0.1.64-m24 - 2026-12-03

- Display mixed-unit PDFs while page sizes are prepared in the background. Preserve the reading position, zoom, selected text and Find match when the physical layout is ready. Cancel preparation when its tab closes.

## 0.1.64-m23 - 2026-12-03

- Refuse physical-size marks on pages with invalid PDF scale values. Verify Fit Page, Fit Width, 100% zoom, and recovered stamp geometry on mixed-unit PDFs.

## 0.1.64-m22 - 2026-12-03

- Check native thumbnail rendering when hiding and restoring review highlights. Check that mixed review exports preserve reading and drafts when qpdf is missing and can be retried after installation.

## 0.1.64-m21 - 2026-12-03

- Add native review smoke modes for revision authoring, filtered and clean exports, interrupted review recovery, and replacing a saved note without carrying its old reply.

## 0.1.64-m20 - 2026-12-03

- Verify original page content and nested Form and image streams before saving review copies with signatures or stamps. Exercise mixed, filtered, and clean exports on a nested JPEG scan.

## 0.1.64-m19 - 2026-12-03

- Add cross-process draft recovery checks for changed and missing source PDFs, explicit discard, clearing disabled recovery, and password-protected drafts. Keep diagnostic preferences separate from the reader’s preferences.

## 0.1.64-m18 - 2026-12-03

- Open Unicode-password PDFs through qpdf when PDFKit rejects a valid password. Retain the reader or owner role, exact document permissions, and original encrypted bytes for Save As.

## 0.1.64-m17 - 2026-12-03

- Keep the nearest page edge at the same relative viewport position when zooming or resizing from a margin or spread gap. Verify the anchor with legacy and overlay scrollbars.

## 0.1.64-m16 - 2026-12-03

- Restore the reading anchor after PDFKit finishes a deferred layout pass. Discard pending corrections when the reader navigates or interacts with a newer view.

## 0.1.64-m15 - 2026-12-03

- Add native password workflow smoke modes for retry, Escape, and queued opens. Verify byte-identical encrypted Save As and explicit confirmation before writing an unencrypted marked copy.

## 0.1.64-m14 - 2026-12-03

- Preserve manual tab-strip scrolling when labels refresh, and retain the page reading point during viewport resizing in single-page and facing views. Add the tab and viewport reader diagnostics.

## 0.1.64-m13 - 2026-12-03

- Resolve saved PDF links before sharing, revealing a file in Finder, or copying its path. Extend the reader smoke test to cover choosing an original or saved copy, Escape, missing files, and unsaved review drafts.

## 0.1.64-m12 - 2026-12-03

- Add a native Marks Studio diagnostic for imported and pasted images, crop and deskew, stored default size, cancellation and saved-mark placement.

## 0.1.64-m11 - 2026-12-03

- Add a native About window with project links, local license and notices, and a support QR code. Add the Fedora-compatible About rendering diagnostic.

## 0.1.64-m10 - 2026-12-03

- Extend the native reader smoke test to verify safe Save As refusals, print range feedback and cancellation of the macOS print dialog.

## 0.1.64-m9 - 2026-12-03

- Add a native reader smoke command that opens the shared sample contract and exercises text selection, Find, tabs, page entry, view rotation, fit and byte-identical Save As.

## 0.1.64-m8 - 2026-12-03

- Verify original page streams when re-exporting review PDFs that already contain signatures or stamps. Apply the same check to filtered and clean copies. Require qpdf when a review rewrite would otherwise risk altering the streams of a stamped PDF.

## 0.1.64-m7 - 2026-12-03

- Declare PDF 1.4 or newer for native review copies that add markup appearances. Verify the saved highlight and underline streams and their rendered colors on a rotated page.

## 0.1.64-m6 - 2026-12-03

- Add the headless detail-tile check for PDFKit. It compares independently rendered tiles with the full-page reference and can save the reference as a protected PPM output.

## 0.1.64-m5 - 2026-12-03

- Write new review notes, highlights, and underlines directly into the PDF when qpdf is unavailable. New remarks use the same annotation types, geometry, and markup appearances as the qpdf export.

## 0.1.64-m4 - 2026-12-03

- Add the headless reader benchmark for PDFKit, with first-frame timings, an ordered render workload, bounded cache reporting, and optional page geometry comparison.

## 0.1.64-m3 - 2026-12-03

- Preserve standard annotation IDs when exporting new review remarks without qpdf, including on PDFKit versions that omit the IDs when saving.
- Verify rotation and layout reading anchors from the visible PDF area under both scrollbar styles.

## 0.1.64-m2 - 2026-12-03

- Add native print command-line entry points for an interactive print job and a file-only diagnostic. The diagnostic checks page selection and physical size through the AppKit print engine.

## 0.1.64-m1 - 2026-12-03

- Show a direct Place button with the saved mark’s name and size when the library holds one asset. Find commands keep the search panel closed when no PDF is open.

- Use the visible PDF area to keep the reading point through zoom, fit, resize, and saved-copy navigation when scrollbars take up space.
- Verify every saved review remark against the exported model and report missing remarks, changed text or placement, and lost or added thread annotations separately.

## 0.1.63-m4 - 2026-12-03

- Add Fedora’s command-line mark cleanup, import, list, and sizing. Imported assets use Fedora’s portable library format and open in Mac Marks Studio alongside existing Mac assets.

## 0.1.63-m3 - 2026-12-03

- Verify original page content and page image streams byte for byte before publishing a review copy with signatures or stamps. When verification fails, the destination and pending edits are preserved.

## 0.1.63-m2 - 2026-12-02

- Add Fedora’s command-line review inspection and export. Review copies keep original page streams and preserve foreign annotations. Retained replies and popups follow their remark when it moves to another page.

## 0.1.63-m1 - 2026-12-02

- Escape dismisses the saved signature and stamp picker. Return in the opacity field applies the draft opacity.
- Add Fedora’s command-line `--overlay` with physical placement, clockwise quarter turns, and opacity. Editable images go in a separate drawing stream and preserve the original page streams.

## 0.1.62-m6 - 2026-12-02

- Add Fedora’s eight command-line page assembly operations. Edited PDFs retain the original page streams and source files stay unchanged.

## 0.1.62-m5 - 2026-12-02

- Correct remaining scroll offset after PDFKit lays out a new scale so the reader keeps its reading point.
- Accept both inline and multiline PDF trailers when writing review metadata without qpdf. Report which verification step failed if an exported review copy cannot be published.

## 0.1.62-m4 - 2026-12-02

- Add Fedora-compatible headless reader probes for PDF opening, page rendering, search and rectangular text selection. The Mac app executable also reports its version and renders pages to PPM.

## 0.1.62-m3 - 2026-12-02

- Restore the saved review filter when opening a PDF, even if an external editor changed the visibility flags on owned remarks. Apply the filter before attaching the thumbnail sidebar.
- Build native printer selection with older and newer macOS SDKs.

## 0.1.62-m2 - 2026-12-02

- Cancel unfinished searches when Find closes so a late result cannot move the reader. Reopening Find lets you run the same query again.
- Anchor Command-wheel zoom to the nearest page edge in margins and page gaps. Keep the current reading position when changing fit modes.

## 0.1.62-m1 - 2026-12-02

- Export review remarks, signatures, and stamps in one qpdf rewrite. Keep the original page streams, including embedded JPEG scans.

- Draw Find highlights only on visible pages. Keep the document-wide match count and next/previous navigation.

## 0.1.61-m7 - 2026-12-02

- Prepare selected pages for the macOS print dialog as a compact vector PDF when qpdf is available. Preserve the selected pages’ streams, crop boxes and review visibility.

## 0.1.61-m6 - 2026-12-02

- Send Quick Print jobs to the chosen printer’s CUPS queue ID. Share the most recently successful printer between the Mac print dialog and Quick Print, even when its display name changes.

## 0.1.61-m5 - 2026-12-02

- Jump to the last page when the entered page number exceeds the document length. Show feedback for invalid page and zoom entries and keep the same side when stepping between two-page spreads.

## 0.1.61-m4 - 2026-12-02

- Preserve original PDF page streams when qpdf applies a review filter for Quick Print. Keep the saved source bytes unchanged and honor the selected remark visibility.

## 0.1.61-m3 - 2026-12-02

- Keep the replaced page’s PDF coordinate unit when importing a scan with qpdf. Size the JPEG raster for the resulting physical page.

## 0.1.61-m2 - 2026-12-02

- Give the active PDF view a display pass before attaching sidebar thumbnails. Detach thumbnails when the Pages sidebar is hidden.

## 0.1.61-m1 - 2026-12-02

- Bring the requested page into view when jumping in a zoomed two-page spread.
- Keep resized and EXIF-rotated JPEG scans compressed as JPEG in edited PDFs. Match Fedora’s 200-inch physical size limit for imported image pages.

## 0.1.60-m4 - 2026-12-02

- Extract pages in the entered order, including repeated pages. Accept ranges in the reorder preview and use a blank range to select all pages.

## 0.1.60-m3 - 2026-12-02

- Keep the reading point centered when resizing Continuous view. Choose the anchor from the visible pages and refit once for each batch of resize events.

## 0.1.60-m2 - 2026-12-02

- Rotate selected pages counterclockwise. Insert or append selected source pages in the entered order, including repeated pages. A blank append selection includes every page from each file.

## 0.1.60-m1 - 2026-12-02

- Review copies with signatures or stamps require qpdf to keep the original page streams. If qpdf is unavailable, the export preserves the drafts and leaves the destination untouched.

## 0.1.59-m40 - 2026-12-02

- Show the current page, layout, zoom, and review context in the window status bar. Long revision labels truncate within the status bar and remain available in the tooltip.

## 0.1.59-m39 - 2026-12-02

- Escape dismisses Find, clears the page text selection, and discards unfinished page-number and zoom input. Submitted search results remain in their tab.

## 0.1.59-m38 - 2026-12-02

- Require a saved copy before sharing drafts or pending marks. Share PDF, Show in Finder, and Copy File Path offer the original file and the latest saved copy.

## 0.1.59-m37 - 2026-12-02

- Account for AppKit button alignment insets so the Pages sidebar keeps the full Edit Pages button inside its row.

## 0.1.59-m36 - 2026-12-02

- Find qpdf in configured, bundled, PATH, and Homebrew installations. Use the same page rotation option with qpdf 11 and 12.

## 0.1.59-m35 - 2026-12-02

- Keep the page editing button, draft mark controls, and review revision picker within their panels on macOS 15. Verify replacement page streams directly alongside extracted text.

## 0.1.59-m34 - 2026-12-02

- Add Undo and Redo to the Review sidebar. Command-Z and Shift-Command-Z follow the active review or mark history, and text edits keep their own history.

## 0.1.59-m33 - 2026-12-02

- Save a review draft directly through the native destination picker using the current tab filter. The dedicated review export still offers all revisions and a clean copy.

## 0.1.59-m32 - 2026-12-02

- Preserve the original PDF page streams when qpdf exports review remarks with signatures or stamps. Filtered and clean copies also preserve page streams and retain unrelated annotation threads.

## 0.1.59-m31 - 2026-12-02

- Draw signature and stamp appearances with Core Graphics for qpdf-backed exports. This avoids background PDFKit annotation serialization while preserving the original page streams.

## 0.1.59-m30 - 2026-12-01

- Reopen marked and reviewed copies at the captured reading position, including layout, zoom, view rotation, and scroll position. A copy opened in the background restores that view when selected.

## 0.1.59-m29 - 2026-12-01

- Prepare mark, review, and clean-copy exports in the background. Keep edits made after export begins, leave the selected tab in place if the reader switches documents, and protect PDFs opened before the copy is saved.

## 0.1.59-m28 - 2026-12-01

- Use qpdf when available to save signatures and stamps as annotations while preserving the original page streams. PDFKit remains available for marks-only export with qpdf absent.

## 0.1.59-m27 - 2026-12-01

- Preserve linked annotation replies and popups when extracting or importing PDF pages with qpdf, including replies on a different selected page and annotations created outside dPDF.

## 0.1.59-m26 - 2026-12-01

- Insert, append, or replace pages using a reviewed PDF. Imported notes, replies, and popups stay on their pages as PDF annotations. The base document retains its own review history, including when a donor is a copy of the same review.

## 0.1.59-m25 - 2026-12-01

- Edit pages of reviewed PDFs with qpdf. Reindex retained remarks, preserve their replies and revision visibility, and remove catalog entries for pages removed or replaced. Extract Pages keeps the selected annotations in a fresh PDF.

## 0.1.59-m24 - 2026-12-01

- Prepare system Print jobs in the background before opening the macOS print dialog. Quit cancels preparation, and Save as PDF protects the original print source even if its tab was closed during preparation.

## 0.1.59-m23 - 2026-12-01

- System Print and Save as PDF use only the selected pages of protected documents, even when page editing is forbidden. Rasterize at up to 150 dpi for low-quality printing and up to 300 dpi when high-quality printing is allowed but copying is disabled. These resolutions are measured at the source page size. Quick Print and system Print verify high-quality permissions with qpdf for reader passwords and use the 150 dpi raster path when that check is unavailable.

## 0.1.59-m22 - 2026-12-01

- Prepare password-protected and reviewed Quick Print PDFs in the background so the reader stays available. A print job keeps its original snapshot, page selection, permissions and review filter. Quit cancels preparation at page boundaries before submission.

## 0.1.59-m21 - 2026-12-01

- On Quit, cancel Quick Print preparation before CUPS starts. If submission has already started, keep the app alive for its bounded result and report an unconfirmed outcome without resending the job.

## 0.1.59-m20 - 2026-12-01

- Send only the selected pages for disjoint Quick Print ranges when qpdf is available. Preserve vector streams, page units, rotation and annotation print flags. If preparation fails, send the original opened snapshot with the selected ranges to CUPS.

## 0.1.59-m19 - 2026-12-01

- Hold a dragged thumbnail near the top or bottom of Reorder Pages to scroll. The reader uses the row under the pointer after scrolling and cancels drops outside the list.

## 0.1.59-m18 - 2026-12-01

- Show backup status for the active tab’s mark and review drafts. Retry temporary storage errors and a full recovery store without requiring another edit. Turning recovery off suspends backups and disables the Recover Draft command until it is turned back on.

## 0.1.59-m17 - 2026-12-01

- Edit a draft signature or stamp directly in the reader with millimetre dimensions, 0–100 percent opacity, aspect lock, Reset Size, Remove, Undo and Redo. Draft recovery preserves the locked ratio and original dimensions. Escape also cancels an active drag.

## 0.1.59-m16 - 2026-12-01

- Place a prepared signature or stamp directly on any page from Marks Studio. Click the reader page to create a selected, undoable draft at the prepared size, or press Escape to cancel.

## 0.1.59-m15 - 2026-12-01

- Open Marks Studio without a PDF to import or paste an image, clean it, and save a named signature or stamp. Reopen saved cleanup settings, update preferred dimensions, or place the prepared mark on an open PDF.

## 0.1.59-m14 - 2026-12-01

- Add a native Review sidebar that lists visible remarks, jumps to a selected remark, updates its text, removes it with undo, and toggles remark visibility in the active tab.

## 0.1.59-m13 - 2026-12-01

- Extract selected pages into a fresh PDF with their page annotations, matching Fedora's page-only export. Other page edits retain the source catalog.

## 0.1.59-m12 - 2026-12-01

- Apply physical page scaling to password-protected mixed-unit PDFs with qpdf installed. Preserve encryption, the reader’s access permissions, and the original bytes in Save As.

## 0.1.59-m11 - 2026-12-01

- Display mixed-unit pages at their physical sizes in Continuous and Two Pages with qpdf installed. Keep text, internal links, and edit coordinates aligned.

## 0.1.59-m10 - 2026-12-01

- Ask before exporting page edits, signatures, stamps, or remarks from a PDF containing existing digital signatures.

## 0.1.59-m9 - 2026-12-01

- Retarget named PDF destinations when replacing their page through qpdf. Preserve the destination mode and coordinates.

## 0.1.59-m8 - 2026-12-01

- Keep direct internal page links working when their destination page is replaced through qpdf. Verify that retained form fields and external links survive the edit.

## 0.1.59-m7 - 2026-12-01

- Keep the original JPEG data when a scan fits without rotation or resampling. Calculate the resampling limit from the image’s fitted physical size.

## 0.1.59-m6 - 2026-12-01

- Assemble edited PDFs in the background and recheck open source files before publishing the copy.

## 0.1.59-m5 - 2026-12-01

- Preserve original streams when replacing a page through qpdf. Bookmarks to the replaced page now follow its replacement.

## 0.1.59-m4 - 2026-12-01

- Preserve original PDF streams and objects when rotating, reordering, extracting, removing, inserting, or appending pages with qpdf installed.

## 0.1.59-m3 - 2026-12-01

- Keep the reading position through a layout change or view rotation at fixed zoom.

## 0.1.59-m2 - 2026-12-01

- Honor each page's physical units at 100% and fixed zoom in Single Page view. Continuous and facing-page layouts honor physical units when all pages use the same value.

## 0.1.59-m1 - 2026-12-01

- Keep long revision labels inside the native review dialogs.
- Protect PDFs already open or opened during Print to PDF before replacing the output.

## 0.1.58-m17 - 2026-12-01

- Preview page order by dragging numbered thumbnails, using move buttons, or typing the order before exporting a separate copy.

## 0.1.58-m16 - 2026-12-01

- Add signatures, stamps, and review remarks to unlocked PDFs that allow commenting. Recover protected drafts by entering the PDF password again.

## 0.1.58-m15 - 2026-12-01

- Edit pages of an unlocked password-protected PDF with qpdf installed. Page editing checks the PDF's permissions and asks before saving an unencrypted copy.

## 0.1.58-m14 - 2026-12-01

- Remember the reader layout, sidebar visibility, appearance, and print scaling between launches.

## 0.1.58-m13 - 2026-12-01

- Quick Print can send selected pages from an unlocked password-protected PDF when printing is allowed. Print preparation rasterizes copy-restricted or low-resolution pages.

## 0.1.58-m12 - 2026-12-01

- Synchronize exported review metadata with remarks moved, edited, or deleted in another PDF viewer.

## 0.1.58-m11 - 2026-12-01

- Honor custom PDF page units in Actual Size printing, including cropped and rotated pages.

## 0.1.58-m10 - 2026-12-01

- Send PDF data directly to an installed macOS print queue with Quick Print. Choose the printer, page range, and scaling before submitting.

## 0.1.58-m9 - 2026-12-01

- Select text in a rectangle with Option-drag or Edit → Select Text in Area. Copy the selected text with the native Copy command.

## 0.1.58-m8 - 2026-12-01

- Honor the current review filter in native print output. Ask users to export unsaved review drafts before printing or editing pages.

## 0.1.58-m7 - 2026-12-01

- Recover review-only drafts and drafts with signatures or stamps. Checkpoints retain the captured source and review visibility settings.

## 0.1.58-m6 - 2026-12-01

- Export review remarks together with signatures and stamps. Clean copies keep the marks while leaving both kinds of drafts available in the source tab.

## 0.1.58-m5 - 2026-12-01

- Update or remove a visible review remark. Reopen exported edits with their popup and replies intact, or export a removal that also deletes the owned thread.

## 0.1.58-m4 - 2026-12-01

- Create review revisions and place native PDF notes, area highlights, and area underlines. Undo and redo review drafts, then export them as a separate review PDF.

## 0.1.58-m3 - 2026-12-01

- Apply the parent review remark’s visibility to its popup and nested replies in the reader and in exported PDFs.

## 0.1.58-m2 - 2026-12-01

- Export a clean PDF copy that removes the dPDF review catalog, remarks, popups, and replies while retaining unrelated annotations.

## 0.1.58-m1 - 2026-12-01

- Share the last saved PDF copy directly from its source tab using the macOS share sheet.
- Protect PDFs opened while a Save As copy is being prepared. Verify the page and zoom fields at the minimum reader size.

## 0.1.57-m17 - 2026-12-01

- Export a separate review PDF that persists the current filter or shows all revisions. The copy keeps the dPDF review catalog and sets display and print flags for owned remarks.

## 0.1.57-m16 - 2026-12-01

- Navigate to visible review remarks by page, revision, or annotation text. Use each annotation’s current location and contents from the PDF.

## 0.1.57-m15 - 2026-12-01

- Read Fedora-authored dPDF review metadata and show or hide owned remarks by active or selected revisions in the reader, preserving foreign annotations and source bytes.

## 0.1.57-m14 - 2026-12-01

- Add a privacy command to delete all saved recovery drafts while preserving open work. Clean up incomplete staging files when recovery starts after an interrupted write.

## 0.1.57-m13 - 2026-12-01

- Back up mark drafts locally and reopen them after restarting, using the original PDF snapshot and saved mark images. An exported or deliberately discarded draft clears its checkpoint. The File menu can disable automatic backups or discard a saved draft.

## 0.1.57-m12 - 2026-12-01

- Select, move, resize, or delete a draft mark directly in the PDF reader. Each completed drag is a single undo action, and Escape cancels an active drag.

## 0.1.57-m11 - 2026-12-01

- Select any queued mark by page and change its position, size, opacity, or image cleanup before export. Edit and removal actions can be undone and redone within the same tab.

## 0.1.57-m10 - 2026-12-01

- Keep multiple unsaved marks in each tab and preview them in the reader. Undo, redo, or remove draft marks before saving them together in a separate PDF. Failed exports preserve the draft, and closing a marked tab or quitting asks before discarding it.

## 0.1.57-m9 - 2026-12-01

- Move and resize marks by dragging on the PDF preview. Enter width and height independently or lock the image ratio. Reset the size or save both dimensions as the library default.

## 0.1.57-m8 - 2026-12-01

- Update a saved mark’s default width from the placement panel. Track when saved marks are successfully exported while preserving their default size and notes.

## 0.1.57-m7 - 2026-12-01

- Preserve original imported image bytes and cleanup settings for new library marks. Reopen a saved mark in Crop & Clean, add notes, and classify marks as Signature, Stamp, Initials, or Other. Existing library marks still reopen from their prepared images.

## 0.1.57-m6 - 2026-12-01

- Crop imported mark images by dragging on the original or entering pixel bounds. Deskew and adjust black and white levels with a live cleaned preview on white or paper backgrounds.

## 0.1.57-m5 - 2026-12-01

- Fix clipped or incorrectly colored stamp appearances when exporting a high-bit-depth image. The exported PDF contains a complete 8-bit image stream with transparency.

## 0.1.57-m4 - 2026-12-01

- Discard uncommitted page and zoom text when switching documents, and return keyboard focus to the selected PDF if one of those fields was active.

## 0.1.57-m3 - 2026-12-01

- Save named signatures and stamps locally, then choose one from the reader toolbar to place at its saved millimetre width and opacity.

## 0.1.57-m2 - 2026-12-01

- Preselect the last successfully used printer when it remains available. Failed submissions, cancelled jobs and PDF output preserve the saved choice.

## 0.1.57-m1 - 2026-12-01

- Open Edit Pages directly from the Pages sidebar, with the current page selected.
- Synchronize the macOS engineering contract with upstream dPDF 0.1.57 and verify that a search with exactly 10,000 hits reports a complete result.

## 0.1.54-m6 - 2026-12-01

- Remove white paper from imported signatures and stamps in the placement preview. The cleanup runs in the background. The export test verifies colored ink and underlying PDF content through a JPEG import and a rendered copy.

## 0.1.54-m5 - 2026-12-01

- Place a visual signature or stamp from a PNG, JPEG or clipboard image using the current-page preview, millimetre sizing and opacity controls. Export a separate PDF with a printable stamp annotation and an embedded appearance.
- Cover crop and rotation, transparent pixels, physical width on custom PDF units, appearance preservation, and source-file protection with PDF fixtures.

## 0.1.54-m4 - 2026-11-30

- Protect PDFs with dPDF review revisions from page editing until revision page references can be carried forward. The regression test verifies that the source and an existing destination remain byte-identical.

## 0.1.54-m3 - 2026-11-30

- Added native page extraction, removal, rotation, typed reordering, insertion, replacement and appending into a separate PDF.
- Accept PDF, PNG and JPEG files for insertion, replacement and append, with size limits and photo orientation support for images.
- Added Finder reveal and Copy File Path for saved PDFs.

## 0.1.54-m2 - 2026-11-30

- Added native printing with all pages, current page, disjoint ranges, Fit to Paper, and Actual Size for standard page units.
- Print to PDF now preserves open source files and their aliases.
- Qualified one-page native submission to the Xerox printer and added print dialog, cancellation, range, and output safety regressions.

- Select All targets the current page when the PDF reader has focus.
- Added the pinned upstream reader fixture, native regression checks, and
  exact-source and artifact verification for contributors.

## 0.1.54-m1 - 2026-11-29

- Added the first native macOS PDF reader with document tabs, thumbnails and
  bookmarks, page navigation, layouts, zoom, and view rotation.
- Added per-document Find and byte-for-byte Save As with protection for open
  originals and their filesystem aliases.
- Added the local app bundle build, generated fixture suite, and reference
  coverage record.
