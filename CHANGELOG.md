# Changelog

## Unreleased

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
