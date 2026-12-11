import AppKit
import PDFKit

enum ReaderReviewSmoke {
    static let options: Set<String> = [
        "DPDF_SMOKE_REVIEW", "DPDF_SMOKE_REVIEW_OUTPUT", "DPDF_SMOKE_REVIEW_SNAPSHOT", "DPDF_SMOKE_PLACEMENT_IMAGE",
    ]

    private enum Mode: String {
        case edit, write, read
        case writeNotes = "write-notes"
        case readNotes = "read-notes"
        case replaceNote = "replace-note"
        case thumbnails, unavailable

        var restoring: Bool { self == .read || self == .readNotes }
        var stoppingAfterCheckpoint: Bool { self == .write || self == .writeNotes }
        var withMark: Bool { self != .writeNotes && self != .readNotes && self != .replaceNote }
    }

    private typealias Failure = ReaderUISmoke.Failure
    private static let note = "Worksheet note"
    private static let revised = "Updated note after older export"
    private static let replacement = "Fresh unrelated note after deletion"

    static func run(_ input: URL, mode rawMode: String, environment: [String: String]) throws {
        guard let mode = Mode(rawValue: rawMode) else {
            throw Failure(message: "Choose review mode edit, write, write-notes, read, read-notes, replace-note, thumbnails or unavailable.")
        }
        guard let directory = environment["DPDF_DATA_DIR"], !directory.isEmpty else {
            throw Failure(message: "Review smoke requires an explicit DPDF_DATA_DIR.")
        }
        let recovery = try DraftRecovery(root: URL(fileURLWithPath: directory, isDirectory: true)
            .appendingPathComponent("recovery", isDirectory: true))
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("dpdf-review-smoke-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: scratch) }
        let diskBytes = try Data(contentsOf: input)
        NSApplication.shared.setActivationPolicy(.accessory)
        let workspace = Workspace()
        workspace.draftRecovery = recovery
        defer { workspace.window.orderOut(nil) }
        let retryTool = scratch.appendingPathComponent("qpdf")

        let tab: ReaderTab
        let entries = try recovery.entries()
        if mode.restoring {
            guard entries.count == 1, let entry = entries.first else { throw Failure(message: "Expected one saved review checkpoint.") }
            let (opened, _, _) = try recovery.load(entry.id)
            try ReaderUISmoke.require(try opened.url.pdfCanonicalURL() == input.pdfCanonicalURL() && !opened.document.isLocked,
                                      "The checkpoint does not match the unlocked review fixture.")
            try ReaderPasswordSmoke.driveRecovery([("Recover PDF Draft", { $0.click("Recover") })], in: workspace) {
                workspace.recoverDraft()
            }
            guard let restored = workspace.active else { throw Failure(message: "The saved review did not reopen.") }
            tab = restored
            try ReaderUISmoke.require(tab.opened.snapshot == opened.snapshot, "The restored tab lost the captured PDF.")
        } else {
            try ReaderUISmoke.require(entries.isEmpty, "Review smoke authoring requires an empty draft store.")
            tab = try workspace.addTab(OpenedPDF(url: input, protectedPDFTool: mode == .unavailable ? retryTool : nil))
            workspace.show()
        }
        let review = try tab.review.get()
        if mode == .replaceNote {
            try replaceSavedNote(tab: tab, review: review, workspace: workspace, environment: environment)
        } else if mode == .thumbnails {
            try verifyThumbnails(tab: tab, review: review, workspace: workspace)
        } else if mode == .unavailable {
            try verifyHelperRetry(tab: tab, review: review, workspace: workspace, tool: retryTool,
                                  environment: environment)
        } else {
            if !mode.restoring {
                try author(tab: tab, review: review, workspace: workspace,
                           imagePath: mode.withMark ? environment["DPDF_SMOKE_PLACEMENT_IMAGE"] : nil,
                           withMark: mode.withMark)
            }
            try ReaderUISmoke.require(review.revisions.count == 3 && tab.hasReviewDraft
                                      && tab.marks.count == (mode.withMark ? 1 : 0),
                                      "The review draft, revisions or independent stamp are missing.")
            if let path = environment["DPDF_SMOKE_REVIEW_SNAPSHOT"], let content = workspace.window.contentView {
                try PDFSource.write(ReaderRaster.ppm(view: content), to: URL(fileURLWithPath: path),
                                    protecting: [tab.opened.source] + tab.marks.flatMap(\.sources))
            }
            if mode.stoppingAfterCheckpoint {
                try ReaderUISmoke.wait("the durable review checkpoint") {
                    if case .saved = tab.checkpointState { return true }
                    return false
                }
                try ReaderUISmoke.require(try recovery.entries().map(\.id) == [tab.recoveryID],
                                          "The draft checkpoint is missing.")
                print("review: mixed checkpoint durable; simulating interrupted process")
            } else {
                try verifyExports(tab: tab, review: review, workspace: workspace, recovery: recovery,
                                  scratch: scratch, output: output(from: environment))
            }
        }
        try ReaderUISmoke.require(try Data(contentsOf: input) == diskBytes, "The review diagnostic changed the source PDF.")
    }

    private static func verifyHelperRetry(tab: ReaderTab, review: ReviewRevisions, workspace: Workspace,
                                          tool: URL, environment: [String: String]) throws {
        guard let installed = ProtectedPDF.installedTool else {
            throw Failure(message: "The retry diagnostic requires an executable qpdf.")
        }
        try author(tab: tab, review: review, workspace: workspace,
                   imagePath: environment["DPDF_SMOKE_PLACEMENT_IMAGE"], withMark: true)
        let destination = try output(from: environment)
        let content = tab.opened.document.page(at: 0)?.string
        let message = ReviewError.streamPreservationUnavailable.localizedDescription
        let exportChoice: (String, (ReaderPasswordSmoke.Dialog) throws -> Bool) =
            ("Export Review Copy", { $0.click("Continue") })
        let chooseDestination: (OpenedPDF, Bool) -> URL? = { _, _ in destination }
        for page in [1, 2] {
            try ReaderPasswordSmoke.drive([exportChoice, ("Could not export review copy", { dialog in
                try ReaderUISmoke.require(dialog.hasText(message), "The missing helper error did not explain how to retry.")
                return dialog.click("OK")
            })]) { workspace.runReviewExport(choosing: chooseDestination) }
            tab.go(to: page)
            try ReaderUISmoke.wait("page navigation after failed export") {
                tab.pageNumber == page && tab.view.visiblePages.contains { tab.opened.document.index(for: $0) == page - 1 }
            }
            try ReaderUISmoke.require(workspace.active === tab && content?.contains("payment") == true
                                      && tab.hasReviewDraft && tab.marks.count == 1
                                      && !FileManager.default.fileExists(atPath: destination.path),
                                      "The failed export interrupted reading, lost drafts, or published an output.")
        }
        try FileManager.default.createSymbolicLink(at: tool, withDestinationURL: installed)
        try ReaderPasswordSmoke.drive([exportChoice]) { workspace.runReviewExport(choosing: chooseDestination) }
        try ReaderUISmoke.wait("the successful review export retry") {
            workspace.active !== tab && !tab.hasReviewDraft && tab.marks.isEmpty
        }
        guard let result = workspace.active else { throw Failure(message: "The retried copy did not reopen.") }
        try ReaderUISmoke.require(result.opened.url == destination && stampCount(result.opened.document) == 1
                                  && (try result.review.get()).visibleRemarks.map(\.text) == ["Final review"],
                                  "The successful retry lost the active review or printable signature.")
        print("review: unavailable helper and retry preserve reading with a visible error; export succeeds when qpdf returns")
    }

    private static func verifyThumbnails(tab: ReaderTab, review: ReviewRevisions, workspace: Workspace) throws {
        let thumbnails = workspace.thumbnails
        try ReaderUISmoke.wait("the reviewed document’s thumbnails") { thumbnails.pdfView === tab.view }
        func checkColors(highlight: Bool) throws {
            try ReaderUISmoke.wait("thumbnail with page marker and review visibility \(highlight)") {
                thumbnails.displayIfNeeded()
                guard let capture = try? ReaderRaster.ppm(view: thumbnails) else { return false }
                let pixels = capture.split(separator: 0x0a, maxSplits: 3, omittingEmptySubsequences: false).last ?? Data()
                let colors = pixels.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
                    var markerPixels = 0
                    var highlightPixels = 0
                    for index in stride(from: 0, to: bytes.count - 2, by: 3) {
                        let r = Int(bytes[index]), g = Int(bytes[index + 1]), b = Int(bytes[index + 2])
                        if r > 150 && g < 75 && b < 75 { markerPixels += 1 }
                        if r >= 235 && g >= 175 && b < 225 && r - b > 22 && g - b > 12 { highlightPixels += 1 }
                    }
                    // A few antialiased edge pixels are not an annotation-sized region.
                    return (markerPixels >= 20, highlightPixels >= 20)
                }
                return colors.0 && colors.1 == highlight
            }
        }
        try ReaderUISmoke.require(review.visibleRemarks.first?.kind == "Highlight",
                                  "Use a reviewed PDF containing an active highlight and the red page marker.")
        try checkColors(highlight: true)
        for visible in [false, true] {
            try ReaderPasswordSmoke.drive([("Review Revisions", { dialog in
                guard let checkbox = dialog.views.compactMap({ $0 as? NSButton })
                    .first(where: { $0.title == "Show Review Remarks" }) else { return false }
                checkbox.state = visible ? .on : .off
                return dialog.click("Apply")
            })]) { workspace.reviewRevisions() }
            try ReaderUISmoke.require(review.state.visible == visible && tab.pageNumber == 1,
                                      "The review filter changed the reading page or did not apply.")
            try checkColors(highlight: visible)
        }
        print("review: cleaned thumbnail refresh preserves the page marker and restores the highlight")
    }

    private static func author(tab: ReaderTab, review: ReviewRevisions, workspace: Workspace,
                               imagePath: String?, withMark: Bool) throws {
        tab.setLayout(.singlePage)
        workspace.fitPage()
        try place(.note, text: note, at: 1, tab: tab, review: review, workspace: workspace)
        for label in ["Révision PDF", "Final review"] {
            try ReaderPasswordSmoke.drive([("New Review Revision", { dialog in
                guard let field = dialog.views.compactMap({ $0 as? NSTextField })
                    .first(where: { $0.accessibilityLabel() == "Revision label" }) else { return false }
                field.stringValue = label
                field.currentEditor()?.string = label
                return dialog.click("Create Revision")
            })]) { workspace.newReviewRevision() }
            let kind: ReviewRevisions.Kind = review.state.current == 2 ? .highlight : .underline
            try place(kind, text: label, at: review.state.current, tab: tab, review: review, workspace: workspace)
        }
        if withMark {
            guard let imagePath, let page = tab.opened.document.page(at: 0) else {
                throw Failure(message: "The mixed review fixture requires DPDF_SMOKE_PLACEMENT_IMAGE.")
            }
            let image = try ImagePageSource(url: URL(fileURLWithPath: imagePath))
            let mark = PDFMark(image: try image.decodedImage(), label: "Signature", widthMM: 29,
                               heightMM: 17, opacity: 0.8, center: CGPoint(x: 0.55, y: 0.35))
            try tab.addMark(mark, pageIndex: 0, sourcePage: page, protecting: [image.source])
        }
        try showReviewSidebar(workspace)
        try shortcut(workspace, redo: false)
        try ReaderUISmoke.require(review.visibleRemarks.count == 2 && tab.marks.count == (withMark ? 1 : 0),
                                  "Undo did not isolate the review draft from mark history.")
        try shortcut(workspace, redo: true)
        try ReaderUISmoke.require(review.visibleRemarks.count == 3 && review.revisions.count == 3,
                                  "Redo did not restore the authored review.")
        print("review: remark Undo/Redo restored remarks and revisions")

        try ReaderPasswordSmoke.drive([("Review Revisions", { dialog in
            guard let selector = dialog.views.compactMap({ $0 as? NSPopUpButton })
                .first(where: { $0.accessibilityLabel() == "Active review revision" }),
                  let filter = dialog.views.compactMap({ $0 as? NSPopUpButton })
                .first(where: { $0.accessibilityLabel() == "Review revision filter" }) else { return false }
            selector.selectItem(withTitle: "Final review")
            filter.selectItem(withTitle: "Active Revision")
            return dialog.click("Apply")
        })]) { workspace.reviewRevisions() }
        try ReaderUISmoke.require(review.state.filter == .current && review.visibleRemarks.map(\.text) == ["Final review"]
                                  && tab.marks.count == (withMark ? 1 : 0),
                                  "The revision selector changed hidden remarks or the pending stamp.")
        print("review: revision selector state follows current filter and preserves hidden remarks and marks")
    }

    private static func verifyExports(tab: ReaderTab, review: ReviewRevisions, workspace: Workspace,
                                      recovery: DraftRecovery, scratch: URL, output: URL) throws {
        let markCount = tab.marks.count
        let invalid = scratch.appendingPathComponent("missing/export.pdf")
        var failed: Result<Void, Error>?
        try workspace.writeReviewCopy(of: tab, review: review, state: review.state, to: invalid) { failed = $0 }
        try ReaderUISmoke.wait("failed review save") { failed != nil }
        guard case .failure? = failed else { throw Failure(message: "Export to a missing parent unexpectedly succeeded.") }
        try ReaderUISmoke.require(tab.hasReviewDraft && tab.marks.count == markCount, "The failed export discarded drafts.")

        let cleanURL = scratch.appendingPathComponent("clean.pdf")
        try export(tab, review: review, workspace: workspace, clean: true, to: cleanURL)
        let cleaned = try OpenedPDF(url: cleanURL)
        try ReaderUISmoke.require(!ReviewRevisions.hasMetadata(in: cleaned.document)
                                  && stampCount(cleaned.document) == markCount && tab.hasReviewDraft && tab.marks.count == markCount,
                                  "The clean export changed the pending draft or lost its marks.")
        workspace.select(tab)

        var all = review.state
        all.filter = .all
        review.apply(all, to: tab.view)
        guard let first = review.visibleRemarks.first else { throw Failure(message: "The note is missing before export.") }
        let older = scratch.appendingPathComponent("older.pdf")
        var pending: Result<Void, Error>?
        try workspace.writeReviewCopy(of: tab, review: review, state: all, to: older) { pending = $0 }
        try review.editRemark(first, replacingText: revised, in: tab.view)
        try ReaderUISmoke.wait("the older review export") { pending != nil }
        try pending?.get()
        let olderPDF = try OpenedPDF(url: older)
        let olderReview = try ReviewRevisions(document: olderPDF.document, requireVerifiedThreads: true)
        let retainedOlderText = olderReview.visibleRemarks.first?.text == note
        try ReaderUISmoke.require(retainedOlderText && review.visibleRemarks.first?.text == revised
                                  && tab.hasReviewDraft && tab.marks.count == markCount,
                                  "The older export discarded newer review edits or included them prematurely.")
        workspace.select(tab)
        var current = review.state
        current.filter = .current
        review.apply(current, to: tab.view)
        try export(tab, review: review, workspace: workspace, clean: false, to: output)
        let result = try OpenedPDF(url: output)
        let exported = try ReviewRevisions(document: result.document, requireVerifiedThreads: true)
        try ReaderUISmoke.require(try exported.state.filter == .current && exported.revisions.count == 3
                                  && exported.count == 3 && exported.visibleRemarks.map(\.text) == ["Final review"]
                                  && result.document.page(at: 0)?.annotations.contains { $0.contents == revised } == true
                                  && stampCount(result.document) == markCount && !tab.hasReviewDraft && tab.marks.isEmpty
                                  && recovery.entries().isEmpty,
                                  "The saved review lost hidden remarks, stamps, or checkpoint retirement.")
        print("review: clean copy, failed retry, older-export guard, mixed save/reopen and recovery retirement passed")
    }

    private static func replaceSavedNote(tab: ReaderTab, review: ReviewRevisions, workspace: Workspace,
                                         environment: [String: String]) throws {
        guard review.visibleRemarks.count == 1, let original = review.visibleRemarks.first, original.kind == "Text" else {
            throw Failure(message: "Use a reviewed PDF containing one visible note with a reply.")
        }
        tab.setLayout(.singlePage)
        workspace.fitPage()
        try ReaderPasswordSmoke.drive([
            ("Edit Review Remark", { $0.click("Edit Remark") }),
            ("Edit Review Remark", { $0.click("Remove Remark") }),
        ]) { workspace.editReviewRemark() }
        try place(.note, text: replacement, at: original.pageNumber, tab: tab, review: review, workspace: workspace)
        let destination = try output(from: environment)
        try export(tab, review: review, workspace: workspace, clean: false, to: destination)
        let reopened = try OpenedPDF(url: destination)
        let saved = try ReviewRevisions(document: reopened.document, requireVerifiedThreads: true)
        try ReaderUISmoke.require(saved.count == 1 && saved.visibleRemarks.first?.id != original.id
                                  && saved.visibleRemarks.first?.text == replacement,
                                  "The replacement note reused the removed note's identity or reply.")
        print("review: deleted a saved note and exported its replacement")
    }

    private static func output(from environment: [String: String]) throws -> URL {
        guard let path = environment["DPDF_SMOKE_REVIEW_OUTPUT"] else { throw Failure(message: "Review smoke requires an output PDF path.") }
        return URL(fileURLWithPath: path)
    }

    private static func export(_ tab: ReaderTab, review: ReviewRevisions, workspace: Workspace, clean: Bool, to output: URL) throws {
        var result: Result<Void, Error>?
        try workspace.writeReviewCopy(of: tab, review: review, state: review.state, clean: clean, to: output) { result = $0 }
        try ReaderUISmoke.wait("the review copy") { result != nil }
        try result?.get()
    }

    private static func stampCount(_ document: PDFDocument) -> Int {
        (0..<document.pageCount).reduce(0) { count, index in
            count + (document.page(at: index)?.annotations.filter { $0.type == "Stamp" && $0.shouldPrint }.count ?? 0)
        }
    }

    private static func showReviewSidebar(_ workspace: Workspace) throws {
        func views(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views) }
        guard let root = workspace.window.contentView,
              let selector = views(root).compactMap({ $0 as? NSSegmentedControl })
                .first(where: { $0.accessibilityLabel() == "Reader sidebar section" }),
              let action = selector.action else { throw Failure(message: "The Review sidebar control is missing.") }
        selector.selectedSegment = 2
        try ReaderUISmoke.require(NSApp.sendAction(action, to: selector.target, from: selector),
                                  "The Review sidebar did not open.")
    }

    private static func shortcut(_ workspace: Workspace, redo: Bool) throws {
        guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: redo ? [.command, .shift] : [.command],
                                           timestamp: 0, windowNumber: workspace.window.windowNumber, context: nil,
                                           characters: redo ? "Z" : "z", charactersIgnoringModifiers: "z", isARepeat: false,
                                           keyCode: 6) else { throw Failure(message: "Could not dispatch review history.") }
        try ReaderUISmoke.require(workspace.window.performKeyEquivalent(with: event), "The Review history shortcut was not handled.")
    }

    private static func place(_ kind: ReviewRevisions.Kind, text: String, at number: Int, tab: ReaderTab,
                              review: ReviewRevisions, workspace: Workspace) throws {
        guard let page = tab.opened.document.page(at: number - 1) else { throw Failure(message: "The review sample needs another page.") }
        tab.go(to: number)
        workspace.window.displayIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        try workspace.armReviewPlacement(kind, contents: text, tab: tab, review: review)
        let crop = page.bounds(for: .cropBox)
        let start = CGPoint(x: crop.midX - 20, y: crop.midY + 10)
        let end = CGPoint(x: crop.midX + 30, y: crop.midY - 10)
        for (type, point) in [(NSEvent.EventType.leftMouseDown, start), (.leftMouseDragged, end), (.leftMouseUp, end)] {
            let location = tab.view.convert(tab.view.convert(point, from: page), to: nil)
            guard let event = NSEvent.mouseEvent(with: type, location: location, modifierFlags: [], timestamp: 0,
                                                windowNumber: workspace.window.windowNumber, context: nil,
                                                eventNumber: 0, clickCount: 1, pressure: 1) else {
                throw Failure(message: "Could not create the review marker gesture.")
            }
            workspace.window.sendEvent(event)
        }
    }
}
