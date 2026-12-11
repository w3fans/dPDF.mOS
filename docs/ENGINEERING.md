# dPDF for macOS engineering contract

**Contract revision 7.** [contract.json](contract.json) pins the upstream
product reference to [dPDF v0.1.71](https://github.com/w3fans/dPDF/tree/914f45f0c5b3298998a7e391ea214761af8a4347)
and records the verification fixture hashes. The common engineering rules
below were originally synchronized from
[primary dPDF commit `b9afaad0f084be9985cf21c4541498585b183518`](https://github.com/w3fans/dPDF/tree/b9afaad0f084be9985cf21c4541498585b183518),
which is also the commit tagged `v0.1.59`. The Mac code, history and release
tags live in the separate `w3fans/dPDF.mOS` repository.

## Common rules

These are the applicable rules from upstream's **Development and release
workflow**, **Product specification**, **Requirements matrix**, **Architecture**
and **Validation** at the pinned commit.

- Work in focused pull requests from current `main`. Record meaningful changes
  under **Unreleased** and keep requirement IDs, applicability, evidence and
  limitations current. Require applicable checks and review before merging.
- Treat accepted user-visible behavior as a regression baseline. Add a test or
  reproducible acceptance check. Keep exact source and executable hashes and
  distinguish implementation, automated tests, interactive acceptance and
  real-user acceptance. Skipped jobs supply no evidence.
- Preserve originals. Opening, navigation, finding, zoom and view rotation are
  read-only workflows. Unchanged Save As writes the bytes captured at open,
  including encrypted inputs. Edited copies must protect source paths, symlinks
  and hard links, survive write failure, and preserve unaffected page content.
- Keep text selection separate from search and review highlights. Select All
  targets the current PDF page with reader focus. Editable controls retain
  native text selection and copy. Search is case-insensitive, wraps across
  occurrences and is bounded to 10,000 matches.
- Native printing must validate all/current/range, cancellation, fit and actual
  physical scale, and Print to PDF source safety. Record physical printing and
  compact-job performance independently of print-to-file and queue-only tests.
- Prove live-object removal before qualifying a Secure Signature Block. Keep
  signature, annotation, revision and draft-recovery claims scoped to their
  actual supported behavior. Never use sample fixtures as physical or operator
  acceptance.
- Use synthetic fixtures. Public trees exclude user PDFs, stamp/signature
  assets, recovery snapshots, secrets, signing keys, workstation configuration
  and private agent files. This Mac repository has one project-wide public
  `AGENTS.md` as contributor guidance.
- Reconcile remote history before exporting local changes. Preserve the Mac
  bundle identifier, dependencies, architecture and signed distribution
  identities. The release owner approves version and packaging changes
  separately from normal pull requests.

## Native architecture and verification

SwiftPM builds the existing AppKit shell and PDFKit reader for macOS 13 or newer.
The app identifier is `si.idz.dpdf.macos`. `OpenedPDF` owns the immutable source
bytes and protects destination identity. Each `ReaderTab` owns a PDF view and
search state. Keep platform adapters and window behavior close to those
responsibilities. Preserve this architecture when adding controls or tooling.

```sh
./build test
./verify
```

`./build test` runs XCTest and assembles a local app. `./verify` archives a commit,
runs source policy and optimized native XCTest, builds the same source into a
bundle, and records the commit, tree, toolchain, runtime architecture, binary
architecture and artifact hashes. Its output includes logs, a receipt and the
76-case PDFKit raster comparison report from the shared Fedora fixture corpus.
The receipt verifies the report against the exact built binary and contract.
The AppKit file-dialog test runs in its own XCTest process. The remaining
Swift-discovered tests run in bounded groups from the same build, and the
runner checks that every selected case started.
Set `DPDF_BUILD_ROOT` or `DPDF_VERIFY_ROOT` to redirect generated output.
Both commands are noninteractive. Local verification skips the general pasteboard test.
The hosted VM runs it without touching a developer's clipboard. A bundled source fixture is attributed in
[NOTICE](../NOTICE). There are no network dependencies in the verification
command.

GitHub checks **Repository policy**, **Apple silicon** and **Intel** are defined
for the public repository. Require them on `main` and require owner review for
changes to guarded tests and workflows. Hosted jobs use read-only credentials
and carry no distribution secrets. Treat each architecture as independently
verified only after its execution receipt passes. Compilation is separate
evidence. Record whether the execution environment is hosted or physical.

### Paired reader timing

Run the same generated PDFs through two local native builds:

```sh
python3 Scripts/compare-reader.py \
  --baseline /path/to/old/dPDF.app/Contents/MacOS/dPDF \
  --candidate /path/to/new/dPDF.app/Contents/MacOS/dPDF \
  --output /path/to/reader-comparison.json
```

The default is five runs per build across six workloads. Use `--repeat 3`
and `--case 50-large-image` for a shorter scan comparison. The report measures
headless PDFKit timing and each process's peak resident memory in KiB.
Differences greater than 10 percent flag metrics for investigation.
Run with `--buffer-probe` in place of `--case` to compare peak memory on
Fedora's one-page PDF with 64 MiB of padding. That mode defaults to three
runs per build.

### Shared mark library verification

On macOS, run this optional check with a built app, Python 3.11 or newer,
Rust 1.92 or newer, and a local checkout of the primary dPDF repository.
Cargo needs the pinned dependencies available in its cache or from crates.io.

```sh
python3 Tests/check-mark-portability.py --upstream-git /path/to/dPDF \
  --app local-build/dPDF.app
```

The script extracts the mark library, image decoder, and storage code from
the upstream commit recorded in `docs/contract.json` and checks the probe's
dependencies against the upstream lockfile. It creates PNG and JPEG assets in
the native Marks Studio. The upstream code opens and resizes these assets, then
imports a new asset from the original image. The Mac CLI reads both results.
The check also compares the existing image bytes and Mac opacity file after
the upstream write. The script prints the upstream commit and Mac executable
hash for the run.

## Native acceptance

Use generated PDFs. Record the exact commit, artifact hash, macOS version,
architecture and display scale where relevant. Attach logs or a concise result.

- **Keyboard, windows and clipboard.** Open two PDFs, use Control-Tab in both
  directions, resize across displays, and check that each document remembers
  its view. In continuous mode, go to page 2, press ⌘A and ⌘C, then paste into
  TextEdit. Only page 2 text should appear. In Find and page input, keyboard
  shortcuts should apply to the focused field.
- **Finder and dialogs.** Use both Finder Open With and file drop. Exercise
  mixed filenames, multi-file open, cancellation and an encrypted PDF.
  In Save As verify exact bytes and refusal to replace an open source or alias.
- **Retina and accessibility.** Repeat page search, crop/rotation and zoom at
  1× and 2×. Check anchored zoom, reading position after resize, keyboard
  focus order and VoiceOver names. A bitmap rendered offscreen is rendering
  evidence only.
- **Printing.** When native printing is available in the app, verify page 7 and
  disjoint ranges, cancel, compare Fit and Actual Size with a ruler, and check
  source protection in Print to PDF. A system-queue job only qualifies that queue.
- **Installation.** On each supported architecture, verify a clean install,
  Finder Open With and opening from the installed bundle. Record Developer ID,
  notarization and Gatekeeper evidence for a signed distribution separately.

On an Accessibility-enabled desktop test host, run the Launch Services check
with the assembled bundle and three generated PDFs:

```sh
xcrun swift Tests/check-launch-services.swift /path/to/dPDF.app \
  "Pogodba Ž 100% #1.PDF" "Second file.pdf" "Third file.pdf"
```

Use an idle dPDF session so the check can isolate the launched instance. It
checks the active represented file, desktop tab order, warm alias reuse and
original PDF bytes. The JSON result includes the tested executable hash.

## Versions

Record the native bundle short version, native build number, upstream product
version, upstream Git commit and contract revision as distinct fields. Preserve
the Mac preview lineage: `v0.1.54-m1` maps to native version `0.1.54` and build
`1`. The approved release flow assigns subsequent versions; a documentation or
governance update does not allocate a version. A new upstream contract sync
does not automatically change either native bundle field.

Before allocating a Mac prerelease, compare the pinned contract version with
the latest available release tag in the primary public repository and verify
its commit and fixture. If the versions differ, reconcile them and record the
feature differences before tagging. For releases based on a new upstream
version, derive the `m` suffix from the Mac tags for that version.
