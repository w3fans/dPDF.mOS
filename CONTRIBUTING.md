# Contributing to dPDF for macOS

Use macOS with Xcode and Python 3. The app uses SwiftPM, AppKit and PDFKit.
The [engineering contract](docs/ENGINEERING.md) contains the upstream revision,
the common rules, and macOS-specific checks. The
[requirements matrix](docs/PARITY.md) lists implemented and pending behavior.

1. Branch from current `main` and keep the change focused.
2. Add a regression test or a reproducible native acceptance check. Update the
   relevant contract row and add an entry under **Unreleased** in the changelog.
3. Run `./build test`. Commit the change and run `./verify` to test and identify the
   exact packaged executable.
4. Open a pull request and obtain applicable checks and review before merging.
   Keep release version changes and distribution signing with the release owner.

The verification command uses local fixtures and needs no GitHub credentials,
test printer, package installation, or private service. See the
[native acceptance checklist](docs/ENGINEERING.md#native-acceptance) for checks
that require a desktop operator or hardware.
