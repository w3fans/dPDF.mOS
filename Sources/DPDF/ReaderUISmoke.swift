import AppKit
import PDFKit

enum ReaderUISmoke {
    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    static func run(_ input: URL) throws {
        let environment = ProcessInfo.processInfo.environment
        let modes = Set(environment.keys.filter { $0.hasPrefix("DPDF_SMOKE_") })
        let password = environment["DPDF_SMOKE_PASSWORD"]
        let recovery = environment["DPDF_SMOKE_RECOVERY"]
        let review = environment["DPDF_SMOKE_REVIEW"]
        let physical = environment["DPDF_SMOKE_PHYSICAL"]
        let helper = environment["DPDF_SMOKE_HELPER"]
        let readerOptions: Set<String> = ["DPDF_SMOKE_TABS", "DPDF_SMOKE_TAB_SNAPSHOT", "DPDF_SMOKE_VIEWPORT"]
        var supported = readerOptions
        if password != nil { supported.formUnion(ReaderPasswordSmoke.options) }
        if recovery != nil { supported.formUnion(ReaderRecoverySmoke.options) }
        if review != nil { supported.formUnion(ReaderReviewSmoke.options) }
        if physical != nil { supported.formUnion(ReaderPhysicalSmoke.options) }
        if let helper {
            supported.formUnion(ReaderPageExportSmoke.options)
            if ReaderDraftExportSmoke.modes.contains(helper) {
                supported.formUnion(["DPDF_SMOKE_PLACEMENT_IMAGE", "DPDF_SMOKE_PASSWORD_VALUE"])
            }
            if helper == "print-discovery" { supported.insert(ReaderPrinterDiscoverySmoke.executableOption) }
            if ReaderReviewedPrintSmoke.modes.contains(helper) { supported.insert(ReaderReviewedPrintSmoke.spoolerOption) }
        }
        let unknown = modes.subtracting(supported)
        try require(unknown.isEmpty, "Unsupported macOS smoke options: \(unknown.sorted().joined(separator: ", ")).")
        let tabs = modes.contains("DPDF_SMOKE_TABS")
        let viewport = modes.contains("DPDF_SMOKE_VIEWPORT")
        try require([tabs, viewport, physical != nil, helper != nil,
                     password != nil || physical == nil && recovery != nil || review != nil].filter { $0 }.count <= 1,
                    "Choose one macOS smoke mode at a time.")
        if let helper {
            if helper == "print-discovery" {
                try ReaderPrinterDiscoverySmoke.run(input, environment: environment)
            } else if ReaderReviewedPrintSmoke.modes.contains(helper) {
                try ReaderReviewedPrintSmoke.run(input, mode: helper, environment: environment)
            } else if ReaderDraftExportSmoke.modes.contains(helper) {
                try ReaderDraftExportSmoke.run(input, mode: helper, environment: environment)
            } else {
                try ReaderPageExportSmoke.run(input, mode: helper, environment: environment)
            }
            return
        }
        if let physical {
            try require(recovery == nil || physical == "recovery-" + (recovery ?? ""),
                        "A physical diagnostic requires its matching recovery mode.")
            try ReaderPhysicalSmoke.run(input, mode: physical, environment: environment)
            return
        }
        if let review {
            try require(password == nil && (recovery == nil || recovery == "review"),
                        "Choose a review diagnostic without a separate password or recovery mode.")
            try ReaderReviewSmoke.run(input, mode: review, environment: environment)
            return
        }
        if let recovery {
            try require(password == nil || password == "unlock", "Recovery supports only the unlock password option.")
            try ReaderRecoverySmoke.run(input, mode: recovery, environment: environment)
            return
        }
        if let password {
            try ReaderPasswordSmoke.run(input, mode: password, environment: environment)
            return
        }
        let tabSnapshot = environment["DPDF_SMOKE_TAB_SNAPSHOT"].map { URL(fileURLWithPath: $0) }
        try require(tabs || tabSnapshot == nil, "A tab snapshot requires DPDF_SMOKE_TABS.")
        let source = try OpenedPDF(url: input)
        let document = source.document
        try require(!document.isLocked && document.allowsCopying && document.pageCount >= 2,
                    "Use an unlocked, copy-enabled sample PDF with at least two pages.")
        let application = NSApplication.shared
        application.setActivationPolicy(.accessory)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("dpdf-ui-smoke-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let workspace = Workspace()
        let tab = try workspace.addTab(source)
        workspace.show()
        defer { workspace.window.orderOut(nil) }
        if tabs {
            try verifyTabs(tab: tab, workspace: workspace, directory: directory, snapshot: tabSnapshot)
            return
        }
        if viewport {
            try verifyViewport(tab: tab, workspace: workspace)
            return
        }

        guard let page = document.page(at: 0), let text = page.string,
              let payment = text.range(of: "payment"), text.contains("Authorized signature:"),
              let selection = page.selection(for: NSRange(payment, in: text)) else {
            throw Failure(message: "Use the shared sample contract PDF for reader smoke testing.")
        }

        tab.setLayout(.singlePage)
        workspace.fitPage()
        workspace.window.displayIfNeeded()
        try wait("first page and thumbnails") {
            tab.view.visiblePages.contains(page) && workspace.thumbnails.pdfView === tab.view
        }
        print("smoke: first page and thumbnails ready; pages=\(document.pageCount) bookmarks=\(document.outlineRoot?.numberOfChildren ?? 0)")

        try verifySelection(selection, on: page, tab: tab, workspace: workspace)
        try verifySearch(tab: tab, workspace: workspace)
        try verifyNavigation(tab: tab, workspace: workspace, directory: directory)

        try verifySaveAs(tab: tab, workspace: workspace, directory: directory)
        try verifyShare(tab: tab, workspace: workspace, directory: directory)
        try verifyPrint(tab: tab, workspace: workspace)
        try require(try Data(contentsOf: input) == source.snapshot, "The smoke run changed the PDF input.")
        print("smoke: complete")
    }

    private static func verifySelection(_ selection: PDFSelection, on page: PDFPage, tab: ReaderTab,
                                        workspace: Workspace) throws {
        let bounds = selection.bounds(for: page).insetBy(dx: -2, dy: -2)
        try require(!bounds.isEmpty, "The sample's first match has no visible text bounds.")
        let start = CGPoint(x: bounds.minX, y: bounds.maxY)
        let end = CGPoint(x: bounds.maxX, y: bounds.minY)
        workspace.selectTextArea()
        for (type, point) in [(NSEvent.EventType.leftMouseDown, start), (.leftMouseDragged, end), (.leftMouseUp, end)] {
            let location = tab.view.convert(tab.view.convert(point, from: page), to: nil)
            guard let event = NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
                                                timestamp: 0, windowNumber: workspace.window.windowNumber,
                                                context: nil, eventNumber: 0, clickCount: 1, pressure: 1) else {
                throw Failure(message: "AppKit could not create the sample text drag.")
            }
            workspace.window.sendEvent(event)
        }
        let region = tab.view.currentSelection?.string ?? ""
        try require(region.contains("payment") && !region.contains("Authorized signature:"),
                    "The native text drag did not select the sample region.")
        try require(tab.view.tryToPerform(#selector(NSText.selectAll(_:)), with: nil)
                    && tab.view.currentSelection?.string?.contains("Authorized signature:") == true,
                    "Select All did not read the full sample page.")
        tab.view.clearSelection()
        print("smoke: native text-region drag and Select All extract expected text")
    }

    private static func verifySearch(tab: ReaderTab, workspace: Workspace) throws {
        workspace.showFind()
        workspace.searchField.stringValue = "cancelled-find-fixture"
        workspace.submitFind()
        workspace.hideFind()
        try require(!tab.search.searching && tab.search.matches.isEmpty, "Closing Find did not cancel its pending query.")
        workspace.showFind()
        workspace.searchField.stringValue = "obsolete-query-that-is-not-in-the-fixture"
        workspace.submitFind()
        workspace.searchField.stringValue = "payment"
        workspace.submitFind()
        try wait("Find results") { !tab.search.searching }
        try require(tab.search.query == "payment" && tab.search.matches.count > 1, "Find did not retain the latest sample query.")
        try require(tab.search.matches.allSatisfy { match in
            match.pages.contains { !match.bounds(for: $0).isEmpty }
        }, "A search match has no visible bounds.")
        let previous = tab.search.index
        workspace.nextMatch()
        try require(tab.search.index == (previous + 1) % tab.search.matches.count, "Next Match did not advance.")
        workspace.hideFind()
        print("smoke: search found \(tab.search.matches.count) occurrences")
    }

    private static func verifyNavigation(tab: ReaderTab, workspace: Workspace, directory: URL) throws {
        let count = tab.opened.document.pageCount
        tab.setLayout(.singlePageContinuous)
        let target = min(50, count)
        tab.go(to: target)
        try wait("continuous page navigation") {
            tab.pageNumber == target && tab.view.visiblePages.count < min(10, count + 1)
        }
        let secondURL = directory.appendingPathComponent("second tab.pdf")
        try tab.opened.snapshot.write(to: secondURL)
        let second = try workspace.addTab(OpenedPDF(url: secondURL))
        let key = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.control],
                                   timestamp: 0, windowNumber: workspace.window.windowNumber, context: nil,
                                   characters: "\t", charactersIgnoringModifiers: "\t", isARepeat: false, keyCode: 48)
        try require(key.map { workspace.window.performKeyEquivalent(with: $0) } == true && workspace.active === tab,
                    "Control-Tab did not select the first document.")
        workspace.select(second)
        workspace.close(second)
        try require(workspace.active === tab && tab.pageNumber == target, "Closing a tab changed the original reading position.")
        print("smoke: native tab switching and continuous navigation ready")

        tab.setLayout(.twoUp)
        workspace.rotate()
        workspace.fitPage()
        try require(tab.readingPosition(on: tab.pageNumber).rotation == 90 && tab.zoomMode == .page,
                    "The facing view did not rotate and fit the pages.")
        tab.setLayout(.singlePage)
        workspace.pageField.stringValue = "0"
        let beforeInvalid = tab.pageNumber
        workspace.jumpToPage()
        try require(tab.pageNumber == beforeInvalid, "An invalid page entry moved the reader.")
        workspace.pageField.stringValue = String(count + 5)
        workspace.jumpToPage()
        try require(tab.pageNumber == count, "Page entry did not clamp to the last page.")
        workspace.pageField.stringValue = "1"
        workspace.jumpToPage()
        try require(tab.pageNumber == 1, "Page entry did not return to page 1.")
        print("smoke: page entry reached the last page (clamped) and page 1")
    }

    private static func verifySaveAs(tab: ReaderTab, workspace: Workspace, directory: URL) throws {
        func save(to destination: URL) throws -> Result<Void, Error> {
            var result: Result<Void, Error>?
            workspace.saveCopy(completion: { result = $0 }) { _, choose in choose(destination) }
            try wait("Save As") { result != nil }
            guard let result else { throw Failure(message: "Save As did not return a result.") }
            return result
        }

        let saved = directory.appendingPathComponent("saved copy Ω.pdf")
        try save(to: saved).get()
        try require(try Data(contentsOf: saved) == tab.opened.snapshot, "Save As changed the original PDF bytes.")
        print("smoke: Save As after view changes wrote byte-identical PDF")

        let secondURL = directory.appendingPathComponent("second tab.pdf")
        let second = try workspace.addTab(OpenedPDF(url: secondURL), selectOnOpen: false)
        defer { workspace.close(second) }
        let refusedSource = try save(to: secondURL)
        guard case .failure(let sourceError) = refusedSource, case PDFError.protectedSource = sourceError else {
            throw Failure(message: "Save As did not protect the other open PDF.")
        }
        let missing = directory.appendingPathComponent("missing folder")
        let refusedMissing = try save(to: missing.appendingPathComponent("out.pdf"))
        guard case .failure(let missingError) = refusedMissing, (missingError as? POSIXError)?.code == .ENOENT else {
            throw Failure(message: "Save As did not report the missing destination folder.")
        }
        let folder = directory.appendingPathComponent("existing folder.pdf", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let refusedFolder = try save(to: folder)
        guard case .failure(let folderError) = refusedFolder, case PDFError.invalidDestination = folderError else {
            throw Failure(message: "Save As did not refuse a directory destination.")
        }
        try require(try Data(contentsOf: secondURL) == second.opened.snapshot
                    && Data(contentsOf: saved) == tab.opened.snapshot && tab.savedCopy == saved,
                    "A refused Save As changed the open PDF or the earlier copy.")
        try require(!FileManager.default.fileExists(atPath: missing.path)
                    && (try folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
                    "A refused Save As changed a destination folder.")
        print("smoke: invalid Save As destinations refused; open documents and earlier copy intact")
    }

    private static func verifyShare(tab: ReaderTab, workspace: Workspace, directory: URL) throws {
        guard let saved = tab.savedCopy else { throw Failure(message: "Save As left no copy to share.") }
        let expected = try saved.pdfCanonicalURL()
        var offers: [URL] = []
        workspace.offerShare = { offers.append($0) }
        defer { workspace.offerShare = nil }
        try driveShare([("Share PDF", .button("Share Saved Copy"))]) { workspace.sharePDF() }
        try require(offers == [expected], "Share did not offer the saved copy.")
        try driveShare([("Share PDF", .escape)]) { workspace.sharePDF() }
        try require(offers == [expected], "Escaping Share unexpectedly offered a file.")

        var revealed: URL?
        try driveShare([("Show in Finder", .button("Reveal Original File"))]) {
            workspace.revealHandoffFile { revealed = $0 }
        }
        try require(try revealed == tab.opened.url.pdfCanonicalURL(), "Finder handoff selected the wrong file.")

        let clipboard = NSPasteboard.withUniqueName()
        defer { clipboard.releaseGlobally() }
        try driveShare([("Copy PDF Path", .button("Copy Path to Saved Copy"))]) {
            workspace.copyHandoffPath(to: clipboard)
        }
        try require(clipboard.string(forType: .string) == expected.path, "Copy File Path did not copy the saved file.")

        let alias = directory.appendingPathComponent("saved copy link.pdf")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: saved)
        let aliasTab = try workspace.addTab(OpenedPDF(url: alias))
        clipboard.clearContents()
        clipboard.setString("Before resolving the link", forType: .string)
        try driveShare([]) { workspace.copyHandoffPath(to: clipboard) }
        workspace.close(aliasTab)
        try require(clipboard.string(forType: .string) == expected.path && workspace.active === tab,
                    "Copy File Path did not resolve the alias to the saved file.")

        let moved = directory.appendingPathComponent("temporarily moved.pdf")
        try FileManager.default.moveItem(at: saved, to: moved)
        let unchanged = "Keep the existing pasteboard contents"
        clipboard.clearContents()
        clipboard.setString(unchanged, forType: .string)
        try driveShare([("Copy PDF Path", .button("Copy Path to Saved Copy")), ("PDF Unavailable", .button("OK"))]) {
            workspace.copyHandoffPath(to: clipboard)
        }
        try FileManager.default.moveItem(at: moved, to: saved)
        try require(clipboard.string(forType: .string) == unchanged, "A missing saved file changed the pasteboard.")

        let review = try tab.review.get()
        guard let page = tab.view.currentPage else { throw Failure(message: "The reader has no page for the draft remark.") }
        let crop = page.bounds(for: .cropBox)
        let note = CGRect(x: crop.midX, y: crop.midY, width: 20, height: 20)
        try review.addRemark(kind: .note, text: "Smoke review draft", rectangle: note, on: page, to: tab.view)
        try driveShare([("Save a Copy Before Sharing", .button("OK"))]) { workspace.copyHandoffPath(to: clipboard) }
        try require(tab.hasReviewDraft && clipboard.string(forType: .string) == unchanged,
                    "An unsaved review changed the pasteboard or lost its draft.")
        workspace.undoReviewEdit()
        print("smoke: Share, Finder and Copy File Path selected the expected files; missing and unsaved files refused")
    }

    private enum ShareAction { case button(String), escape }

    private static func driveShare(_ steps: [(String, ShareAction)], run: () -> Void) throws {
        func views(in view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views(in:)) }
        var completed = 0
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        let timer = Timer(timeInterval: 0.06, repeats: true) { _ in
            MainActor.assumeIsolated {
                guard let window = NSApp.modalWindow, let root = window.contentView else { return }
                if ProcessInfo.processInfo.systemUptime > deadline {
                    NSApp.stopModal(withCode: .alertThirdButtonReturn)
                    return
                }
                guard steps.indices.contains(completed) else { return }
                let (title, action) = steps[completed]
                let controls = views(in: root)
                guard controls.compactMap({ $0 as? NSTextField }).contains(where: { $0.stringValue == title }) else {
                    return
                }
                switch action {
                case .button(let name):
                    guard let button = controls.compactMap({ $0 as? NSButton }).first(where: { $0.title == name })
                    else { return }
                    completed += 1
                    button.performClick(nil)
                case .escape:
                    guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                                       timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                                       characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
                                                       isARepeat: false, keyCode: 53) else { return }
                    completed += 1
                    window.sendEvent(event)
                }
            }
        }
        RunLoop.main.add(timer, forMode: .modalPanel)
        defer { timer.invalidate() }
        run()
        try require(completed == steps.count && ProcessInfo.processInfo.systemUptime <= deadline,
                    "The native sharing dialog did not complete the expected choices.")
    }

    private static func verifyPrint(tab: ReaderTab, workspace: Workspace) throws {
        let count = tab.opened.document.pageCount
        let invalid = ["0", "3-1", String(count + 1), "1-3;7", "a", "1-2-3"]
        var responses = 0
        var submitted = false
        var issue: String?
        workspace.choosePrintSettings(presentSettings: { settings in
            let step = responses
            responses += 1
            if step > 0, settings.informativeText != PrintError.invalidRange(count).localizedDescription {
                issue = "Print settings did not explain the invalid range \(invalid[step - 1])."
                return .alertSecondButtonReturn
            }
            guard step < invalid.count else { return .alertSecondButtonReturn }
            guard let controls = settings.accessoryView as? NSStackView,
                  let scope = controls.arrangedSubviews.first as? NSPopUpButton,
                  let ranges = controls.arrangedSubviews.compactMap({ $0 as? NSTextField }).first,
                  let rangeItem = scope.item(withTitle: "Page Ranges") else {
                issue = "Print settings did not show the page range controls."
                return .alertSecondButtonReturn
            }
            scope.select(rangeItem)
            ranges.stringValue = invalid[step]
            return .alertFirstButtonReturn
        }, submit: { _ in submitted = true })
        if let issue { throw Failure(message: issue) }
        try require(!submitted && responses == invalid.count + 1, "An invalid range reached print submission.")
        print("smoke: invalid/out-of-bounds print ranges refused without submitting a job")

        let job = try NativePrint(opened: tab.opened, pages: .current(1), fit: true)
        var observedDialog = false
        let timer = Timer(timeInterval: 0.4, repeats: false) { _ in
            MainActor.assumeIsolated {
                observedDialog = NSApp.modalWindow != nil
                NSApp.stopModal(withCode: .cancel)
            }
        }
        RunLoop.main.add(timer, forMode: .modalPanel)
        defer { timer.invalidate() }
        try require(!job.chooseDestination() && observedDialog, "The macOS print dialog did not open and cancel.")
        print("smoke: macOS print dialog opened and cancelled without a print job")
    }

    static func wait(_ step: String, until ready: () -> Bool) throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        while !ready() {
            try require(ProcessInfo.processInfo.systemUptime < deadline, "Timed out waiting for \(step).")
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
    }

    static func require(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
        guard try condition() else { throw Failure(message: message) }
    }
}
