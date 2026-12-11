import AppKit
import PDFKit

enum ReaderPhysicalSmoke {
    static let options: Set<String> = [
        "DPDF_SMOKE_PHYSICAL", "DPDF_SMOKE_PHYSICAL_EXPORT", "DPDF_SMOKE_PLACEMENT_IMAGE",
        "DPDF_SMOKE_PHYSICAL_GATE", "DPDF_SMOKE_PHYSICAL_READY", "DPDF_SMOKE_PHYSICAL_OTHER",
    ]

    private enum Mode: String {
        case normal
        case rotated = "rotated-crop"
        case malformedReview = "bad-review"
        case missingHelper = "missing-helper"
        case invalidUnit = "invalid-unit"
        case write = "recovery-write"
        case read = "recovery-read"
        case cancelRecovery = "recovery-cancel"
        case background
        case retry
    }

    private typealias Failure = ReaderUISmoke.Failure

    static func run(_ input: URL, mode rawMode: String, environment: [String: String]) throws {
        guard let mode = Mode(rawValue: rawMode) else {
            throw Failure(message: "Choose normal, rotated-crop, bad-review, missing-helper, invalid-unit, recovery-write, recovery-read, recovery-cancel, background or retry.")
        }
        let bytes = try Data(contentsOf: input)
        if mode == .cancelRecovery {
            try verifyRecoveryCancellation(input, bytes: bytes, environment: environment)
            return
        }
        let workspace = Workspace()
        NSApplication.shared.setActivationPolicy(.accessory)
        defer { workspace.window.orderOut(nil) }
        let tab: ReaderTab
        if mode == .write || mode == .read {
            guard let dataPath = environment["DPDF_DATA_DIR"], !dataPath.isEmpty else {
                throw Failure(message: "Physical recovery requires DPDF_DATA_DIR.")
            }
            let recovery = try DraftRecovery(root: URL(fileURLWithPath: dataPath, isDirectory: true)
                .appendingPathComponent("recovery", isDirectory: true))
            workspace.draftRecovery = recovery
            if mode == .read {
                let entries = try recovery.entries()
                guard entries.count == 1, let entry = entries.first else {
                    throw Failure(message: "Expected one saved physical mark checkpoint.")
                }
                let (retained, marks, _) = try recovery.load(entry.id)
                try ReaderUISmoke.require(retained.snapshot == bytes && marks.count == 1,
                                          "The checkpoint did not retain the physical fixture and mark.")
                try ReaderPasswordSmoke.driveRecovery([("Recover PDF Draft", { $0.click("Recover") })], in: workspace) {
                    workspace.recoverDraft()
                }
                try ReaderUISmoke.require(workspace.active?.recoveryID == entry.id, "The recovered physical draft is missing.")
            } else {
                try ReaderUISmoke.require(try recovery.entries().isEmpty, "Physical recovery requires an empty draft store.")
                workspace.openFiles([input])
                try ReaderUISmoke.wait("the reader tab to open") { !workspace.openingFiles }
            }
            guard let active = workspace.active else { throw Failure(message: "The physical recovery sample did not open.") }
            tab = active
        } else if mode == .missingHelper {
            let missing = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            tab = try workspace.addTab(OpenedPDF(url: input, protectedPDFTool: missing))
        } else {
            workspace.openFiles([input])
            try ReaderUISmoke.wait("the reader tab to open") { !workspace.openingFiles }
            guard let active = workspace.active else { throw Failure(message: "The physical sample did not open.") }
            tab = active
        }
        workspace.show()
        if mode == .background || mode == .retry {
            try verifyBackgroundPreparation(tab, in: workspace, environment: environment, retry: mode == .retry)
        } else {
            try ReaderUISmoke.wait("mixed page preparation") { tab.presentationExecution == nil }
        }
        let raw = try tab.opened.documentForAnnotationPreview()
        try ReaderUISmoke.require(raw.pageCount == 3 && tab.opened.snapshot == bytes,
                                  "Use the three-page mixed physical fixture.")
        let size = mode == .rotated ? CGSize(width: 792, height: 612) : CGSize(width: 612, height: 792)
        if mode == .missingHelper {
            try ReaderUISmoke.require(tab.opened.presentationUnits.isEmpty, "The missing-helper fixture received a rewritten preview.")
        } else {
            try ReaderUISmoke.require(tab.opened.presentationUnits == [2, 0.5, 1],
                                      "The reader did not retain the fixture’s mixed page units.")
        }
        if mode == .malformedReview {
            if case .success = tab.review { throw Failure(message: "The malformed review fixture unexpectedly loaded.") }
        }
        try verifyGeometry(tab, in: workspace, size: size, singlePageOnly: mode == .missingHelper)

        if mode == .invalidUnit {
            guard let page = raw.page(at: 2), PhysicalPDF.declaredUnit(of: page.pageRef) == nil else {
                throw Failure(message: "The invalid scale was not read from the test fixture.")
            }
            let mark = try fixtureMark(environment)
            do {
                try tab.addMark(mark, pageIndex: 2, sourcePage: page, protecting: [])
                throw Failure(message: "The reader accepted physical placement on an invalid page.")
            } catch PDFMarkError.invalidPageUnit {}
            try ReaderUISmoke.require(tab.marks.isEmpty && tab.pageNumber == 3, "Invalid placement changed the document or reading page.")
            print("physical: invalid dimensions retain reader frames and refuse physical placement")
        } else if mode == .write || mode == .read {
            try verifyRecovery(tab, in: workspace, mode: mode, raw: raw, environment: environment)
        } else {
            print("physical: page units, Fit Page, Fit Width and 100% passed")
        }
        try ReaderUISmoke.require(try Data(contentsOf: input) == bytes, "The physical diagnostic changed the source PDF.")
    }

    private static func verifyRecoveryCancellation(_ input: URL, bytes: Data, environment: [String: String]) throws {
        guard let dataPath = environment["DPDF_DATA_DIR"],
              let gatePath = environment["DPDF_SMOKE_PHYSICAL_GATE"],
              let readyPath = environment["DPDF_SMOKE_PHYSICAL_READY"],
              let otherPath = environment["DPDF_SMOKE_PHYSICAL_OTHER"] else {
            throw Failure(message: "Physical recovery cancellation needs checkpoint and helper fixtures.")
        }
        let files = FileManager.default
        let gate = URL(fileURLWithPath: gatePath)
        let ready = URL(fileURLWithPath: readyPath)
        let recovery = try DraftRecovery(root: URL(fileURLWithPath: dataPath, isDirectory: true)
            .appendingPathComponent("recovery", isDirectory: true))
        let entries = try recovery.entries()
        guard entries.count == 1, let entry = entries.first else { throw Failure(message: "The fixture checkpoint is missing.") }
        let workspace = Workspace()
        workspace.draftRecovery = recovery
        NSApplication.shared.setActivationPolicy(.accessory)
        workspace.openFiles([URL(fileURLWithPath: otherPath)])
        try ReaderUISmoke.wait("the reader tab to open") { !workspace.openingFiles }
        defer {
            workspace.window.orderOut(nil)
            try? files.removeItem(at: gate)
        }
        guard let reader = workspace.active else { throw Failure(message: "The independent reader did not open.") }
        let recover = NSMenuItem(title: "Recover PDF Draft", action: #selector(Workspace.recoverDraft), keyEquivalent: "")
        for quitting in [false, true] {
            try? files.removeItem(at: ready)
            try Data().write(to: gate)
            var readyPID: Int32?
            try ReaderPasswordSmoke.drive([("Recover PDF Draft", { $0.click("Recover") })]) {
                workspace.recoverDraft()
                try ReaderUISmoke.wait("the gated recovery helper") {
                    readyPID = (try? String(contentsOf: ready, encoding: .utf8))
                        .flatMap { Int32($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
                    return readyPID != nil
                }
            }
            guard let pid = readyPID, pid > 1, kill(pid, 0) == 0 else {
                throw Failure(message: "The recovery helper did not start.")
            }
            let target = quitting ? 25 : 24
            reader.go(to: target)
            try ReaderUISmoke.wait("independent reading while draft recovery is pending") {
                reader.pageNumber == target && workspace.active === reader &&
                    reader.view.visiblePages.contains { reader.opened.document.index(for: $0) == target - 1 }
            }
            var reply: Bool?
            if quitting {
                try ReaderUISmoke.require(workspace.requestQuit { reply = $0 } == .terminateLater,
                                          "Quit did not wait for recovery preparation.")
            } else {
                let cancel = NSMenuItem(title: "Cancel Draft Recovery", action: #selector(Workspace.cancelDraftRecovery), keyEquivalent: "")
                try ReaderUISmoke.require(workspace.validateMenuItem(cancel), "The pending recovery could not be cancelled.")
                workspace.cancelDraftRecovery()
            }
            try ReaderUISmoke.wait("recovery cancellation and helper exit") {
                kill(pid, 0) != 0 && workspace.validateMenuItem(recover) && (!quitting || reply != nil)
            }
            try ReaderUISmoke.require(workspace.tabs.count == 1 && workspace.active === reader && (!quitting || reply == true),
                                      "Cancelled recovery opened a tab or blocked Quit.")
            let (retained, marks, _) = try recovery.load(entry.id)
            try ReaderUISmoke.require(retained.snapshot == bytes && marks.count == 1,
                                      "Cancelled recovery lost the captured PDF or stamp.")
        }
        try ReaderUISmoke.require(try Data(contentsOf: input) == bytes, "Cancelled recovery changed the source file.")
        print("physical: cancelled recovery reaps its helper and keeps the original checkpoint")
    }

    private static func verifyBackgroundPreparation(_ tab: ReaderTab, in workspace: Workspace,
                                                    environment: [String: String], retry: Bool) throws {
        guard let gatePath = environment["DPDF_SMOKE_PHYSICAL_GATE"],
              let readyPath = environment["DPDF_SMOKE_PHYSICAL_READY"],
              let otherPath = environment["DPDF_SMOKE_PHYSICAL_OTHER"] else {
            throw Failure(message: "The background fixture needs a helper gate, readiness marker and second PDF.")
        }
        let files = FileManager.default
        let gate = URL(fileURLWithPath: gatePath)
        let ready = URL(fileURLWithPath: readyPath)
        defer { try? files.removeItem(at: gate) }
        try ReaderUISmoke.wait("a first reader frame with the helper still gated") {
            files.fileExists(atPath: readyPath) && tab.presentationExecution != nil && !tab.view.visiblePages.isEmpty
        }
        try ReaderUISmoke.require(tab.opened.presentationUnits.isEmpty, "The fixture missed provisional reader geometry.")
        do {
            try workspace.armMarkPlacement(fixtureMark(environment), in: tab, protecting: [])
            throw Failure(message: "Mark placement used unverified page geometry.")
        } catch PDFMarkError.preparingPageUnits {}

        tab.setLayout(.singlePage)
        tab.setZoom(1.5)
        workspace.showFind()
        workspace.searchField.stringValue = "Physical"
        workspace.submitFind()
        try ReaderUISmoke.wait("search with the helper still gated") { !tab.search.searching && tab.search.matches.count == 3 }
        tab.search.step(1)
        guard let rawPage = tab.opened.document.page(at: 1), let selection = tab.search.matches[1].pages.first?.selection(
            for: NSRange(location: 0, length: 8)) else { throw Failure(message: "Missing provisional text selection.") }
        tab.view.setCurrentSelection(selection, animate: false)
        let rawCrop = rawPage.bounds(for: .cropBox)
        tab.view.placeViewport(on: rawPage, anchor: CGPoint(x: rawCrop.midX, y: rawCrop.midY))
        let before = tab.readingPosition(on: 2)
        if retry {
            guard let oldPID = Int32(try String(contentsOf: ready, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)),
                  oldPID > 1, kill(oldPID, 0) == 0 else { throw Failure(message: "The original geometry helper did not stall.") }
            let item = NSMenuItem(title: "Retry Page Size Preparation", action: #selector(Workspace.retryPageSizes), keyEquivalent: "")
            try ReaderUISmoke.require(workspace.validateMenuItem(item), "The pending geometry could not be retried.")
            workspace.retryPageSizes()
            try ReaderUISmoke.wait("the replaced geometry helper to exit") { kill(oldPID, 0) != 0 }
            try files.removeItem(at: gate)
        } else {
            try files.removeItem(at: gate)
        }
        try ReaderUISmoke.wait("background physical geometry and restored search") {
            tab.presentationExecution == nil && !tab.search.searching && tab.search.matches.count == 3
        }
        let after = tab.readingPosition(on: 2)
        try ReaderUISmoke.require(tab.opened.presentationUnits == [2, 0.5, 1]
                                  && before.page == after.page && tab.pageNumber == 2
                                  && abs(tab.zoomFactor - 1.5) < 0.001 && tab.search.index == 1
                                  && tab.view.currentSelection?.string == selection.string,
                                  "Physical reflow lost the page, zoom, selected text or active search match.")
        guard let previous = before.anchor, let current = after.anchor else {
            throw Failure(message: "Physical reflow lost its reading anchor.")
        }
        try ReaderUISmoke.require(abs(previous.y - current.y) < 0.02,
                                  "Physical reflow changed the page-relative reading position.")

        try files.removeItem(at: ready)
        try Data().write(to: gate)
        workspace.openInNewTab()
        try ReaderUISmoke.wait("the reader tab to open") { !workspace.openingFiles }
        guard let background = workspace.active, background !== tab else {
            throw Failure(message: "The second mixed-unit tab did not open.")
        }
        workspace.openFiles([URL(fileURLWithPath: otherPath)])
        try ReaderUISmoke.wait("the reader tab to open") { !workspace.openingFiles }
        guard let other = workspace.active, other !== background else {
            throw Failure(message: "The ordinary PDF did not open while the helper was gated.")
        }
        try ReaderUISmoke.wait("the background tab’s gated helper") { files.fileExists(atPath: readyPath) }
        guard let pid = Int32(try String(contentsOf: ready, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw Failure(message: "The fixture did not report its helper process.")
        }
        if retry {
            var reply: Bool?
            try ReaderUISmoke.require(workspace.requestQuit { reply = $0 } == .terminateLater,
                                      "Quit did not wait for the background geometry helper.")
            try ReaderUISmoke.wait("the geometry helper to exit before Quit") { kill(pid, 0) != 0 && reply != nil }
            try ReaderUISmoke.require(reply == true && workspace.active === other && background.opened.presentationUnits.isEmpty,
                                      "Quit applied an abandoned layout or changed the active reader.")
            print("physical: retry replaced a stalled geometry helper and Quit waited for cancellation")
        } else {
            workspace.close(background)
            try ReaderUISmoke.wait("the closed tab’s helper to exit") { kill(pid, 0) != 0 }
            try ReaderUISmoke.require(workspace.active === other && other.pageNumber == 1
                                      && !workspace.tabs.contains(where: { $0 === background }),
                                      "A closed tab’s preparation changed the active reader.")
            print("physical: provisional reading, anchored reflow, restored search and closed-tab cancellation passed")
        }
        workspace.select(tab)
    }

    private static func verifyGeometry(_ tab: ReaderTab, in workspace: Workspace, size: CGSize,
                                       singlePageOnly: Bool) throws {
        let layouts: [PDFDisplayMode] = singlePageOnly ? [.singlePage] : [.singlePage, .singlePageContinuous, .twoUp]
        for layout in layouts {
            tab.setLayout(layout)
            workspace.actualSize()
            for pageNumber in 1...3 {
                tab.go(to: pageNumber)
                guard let page = tab.opened.document.page(at: pageNumber - 1) else {
                    throw Failure(message: "A physical fixture page is missing.")
                }
                let rect = tab.view.convert(page.bounds(for: .cropBox), from: page)
                try ReaderUISmoke.require(abs(rect.width - size.width) < 0.2 && abs(rect.height - size.height) < 0.2
                                          && abs(tab.zoomFactor - 1) < 0.001,
                                          "100% zoom did not display page \(pageNumber) at its physical dimensions in \(layout.rawValue): \(rect.size).")
            }
        }
        tab.setLayout(.singlePage)
        guard let scroll = tab.view.documentView?.enclosingScrollView else {
            throw Failure(message: "The physical reader scroll view is missing.")
        }
        for style in [NSScroller.Style.overlay, .legacy] {
            scroll.scrollerStyle = style
            scroll.tile()
            workspace.window.displayIfNeeded()
            try verifyFitModes(tab, in: workspace, style: style)
        }
    }

    private static func verifyFitModes(_ tab: ReaderTab, in workspace: Workspace, style: NSScroller.Style) throws {
        for pageNumber in [1, 3] {
            tab.go(to: pageNumber)
            guard let page = tab.opened.document.page(at: pageNumber - 1) else {
                throw Failure(message: "A fit fixture page is missing.")
            }
            workspace.fitPage()
            let viewport = tab.view.readingViewport
            let fitted = tab.view.convert(page.bounds(for: .cropBox), from: page)
            try ReaderUISmoke.require(fitted.width <= viewport.width + 0.5 && fitted.height <= viewport.height + 0.5
                                      && tab.pageNumber == pageNumber, "Fit Page cropped or changed the requested page.")
            workspace.fitWidth()
            let width = tab.view.convert(page.bounds(for: .cropBox), from: page).width
            let target = tab.view.readingViewport.width - 24
            try ReaderUISmoke.require(abs(width - target) < 1 && tab.pageNumber == pageNumber,
                                      "Fit Width on page \(pageNumber) with scrollbar style \(style.rawValue) measured \(width) points for \(target), current page \(tab.pageNumber).")
        }
    }

    private static func fixtureMark(_ environment: [String: String]) throws -> PDFMark {
        guard let path = environment["DPDF_SMOKE_PLACEMENT_IMAGE"] else {
            throw Failure(message: "Physical placement requires DPDF_SMOKE_PLACEMENT_IMAGE.")
        }
        let image = try ImagePageSource(url: URL(fileURLWithPath: path)).decodedImage()
        return PDFMark(image: image, label: "Stamp", widthMM: 40, heightMM: 20,
                       opacity: 1, center: CGPoint(x: 0.5, y: 0.5))
    }

    private static func verifyRecovery(_ tab: ReaderTab, in workspace: Workspace, mode: Mode, raw: PDFDocument,
                                       environment: [String: String]) throws {
        guard let page = raw.page(at: 0) else { throw Failure(message: "The first physical page is missing.") }
        if mode == .write {
            try tab.addMark(fixtureMark(environment), pageIndex: 0, sourcePage: page, protecting: [])
            try ReaderUISmoke.wait("durable physical mark checkpoint") {
                if case .saved = tab.checkpointState { return true }
                return false
            }
        }
        guard let draft = tab.marks.first, tab.marks.count == 1, draft.placement.pageIndex == 0 else {
            throw Failure(message: "The custom-unit draft mark is missing.")
        }
        let bounds = draft.bounds
        try ReaderUISmoke.require(abs(bounds.width * 25.4 / 72 - 40) < 0.02
                                  && abs(bounds.height * 25.4 / 72 - 20) < 0.02
                                  && abs(bounds.minX * 25.4 / 72 - 87.95) < 0.02
                                  && bounds.maxX > page.bounds(for: .cropBox).maxX,
                                  "The custom-unit draft lost its physical size or position.")
        if mode == .write {
            print("physical: custom-unit mark checkpoint committed")
            return
        }
        guard let path = environment["DPDF_SMOKE_PHYSICAL_EXPORT"] else {
            throw Failure(message: "Physical recovery export requires DPDF_SMOKE_PHYSICAL_EXPORT.")
        }
        let output = URL(fileURLWithPath: path)
        var finished: Result<Void, Error>?
        try workspace.writeMarkedCopy(of: tab, to: output) { finished = $0 }
        try ReaderUISmoke.wait("recovered physical mark export") { finished != nil }
        try finished?.get()
        try ReaderUISmoke.require(tab.marks.isEmpty && workspace.active?.opened.url == output,
                                  "The recovered marked copy did not reopen or retire its draft.")
        print("physical: custom-unit recovery retains a mark beyond raw coordinate bounds")
    }
}
