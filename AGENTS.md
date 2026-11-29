# dPDF for macOS contributor instructions

Work in this repository's AppKit/PDFKit implementation. Read
[CONTRIBUTING.md](CONTRIBUTING.md) and [the engineering contract](docs/ENGINEERING.md)
before editing. The local [requirements matrix](docs/PARITY.md) defines the
protected baseline and identifies the checks that support each claim.

- Preserve the PDF opened by the reader and the exact-byte Save As path. Test
  behavior through the native entry point when changing it.
- Add or update tests and acceptance evidence for every changed contract. Keep
  existing tests and report gaps by platform and test method.
- Run `./build test` while iterating and `./verify` on the committed revision.
- Keep release versions, credentials, user documents and workstation state out
  of ordinary changes. Use the hosted checks and owner review for workflow,
  contract and test changes.
