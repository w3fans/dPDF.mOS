import AppKit
import PDFKit

enum ReaderUISmoke {
    private struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    static func run(_ input: URL) throws {
        let optionalModes = ProcessInfo.processInfo.environment.keys.filter { $0.hasPrefix("DPDF_SMOKE_") }.sorted()
        try require(optionalModes.isEmpty, "Unsupported macOS smoke options: \(optionalModes.joined(separator: ", ")).")
        let source = try OpenedPDF(url: input)
        let document = source.document
        try require(!document.isLocked && document.allowsCopying && document.pageCount >= 2,
                    "Use an unlocked, copy-enabled sample PDF with at least two pages.")
        guard let page = document.page(at: 0), let text = page.string,
              let payment = text.range(of: "payment"), text.contains("Authorized signature:"),
              let selection = page.selection(for: NSRange(payment, in: text)) else {
            throw Failure(message: "Use the shared sample contract PDF for reader smoke testing.")
        }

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

        let saved = directory.appendingPathComponent("saved copy Ω.pdf")
        workspace.saveCopy { _, choose in choose(saved) }
        try wait("Save As") { tab.savedCopy == saved }
        try require(try Data(contentsOf: saved) == source.snapshot, "Save As changed the original PDF bytes.")
        try require(try Data(contentsOf: input) == source.snapshot, "The smoke run changed the PDF input.")
        print("smoke: Save As after view changes wrote byte-identical PDF")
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

    private static func wait(_ step: String, until ready: () -> Bool) throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        while !ready() {
            try require(ProcessInfo.processInfo.systemUptime < deadline, "Timed out waiting for \(step).")
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
    }

    private static func require(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
        guard try condition() else { throw Failure(message: message) }
    }
}
