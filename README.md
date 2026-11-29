# dPDF for macOS

dPDF is a native PDF reader with document tabs, page navigation, in-document
Find, and exact-byte Save As. The macOS development build uses AppKit and PDFKit.
See the [coverage record](docs/PARITY.md) for the comparison with dPDF 0.1.54.

Mac releases use the upstream version followed by a Mac revision, such as
`v0.1.54-m1`. Revisions increase for each prerelease based on that upstream
version. The macOS bundle stores the two numbers separately, and About dPDF
shows the full version.

## Build locally

Run `./build test` from this source directory with Xcode or the Xcode Command
Line Tools available. The script mirrors the Swift package into
`/app/dPDF.mOS/local-build`, runs the fixture suite there, and assembles
`/app/dPDF.mOS/local-build/dPDF.app`. Use `./build` to build without the tests.
The bundle targets macOS 13 or newer. The local build uses no distribution
credentials.

## Read a PDF

- Open with ⌘O, drop PDFs onto the reader, or use Open With from Finder.
  Switch tabs with Control-Tab and Control-Shift-Tab. Close the active tab with ⌘W.
- Use the page field, page arrows, Page Up and Page Down, thumbnails, or bookmarks.
  Choose Single page, Continuous, or Two pages from the layout menu.
- Enter a zoom from 10% to 600%, choose Fit Width or Fit Page, or use the
  trackpad to zoom. Rotate changes the reading view.
- Use ⌘F and Enter to find text. Repeated Enter, ⌘G, or F3 advances one match.
  Shift-⌘G or Shift-F3 goes back. Search highlights are temporary.
- Use ⌘S or ⌘⇧S to write the exact bytes opened to a separate PDF, even after
  rotating the view or unlocking an encrypted PDF.

dPDF-owned files are available under [Apache License 2.0](LICENSE).
See [NOTICE](NOTICE) for attribution.
