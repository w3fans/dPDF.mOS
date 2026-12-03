import AppKit
import PDFKit

enum ReaderPhysicalSmoke {
    static let options: Set<String> = ["DPDF_SMOKE_PHYSICAL", "DPDF_SMOKE_PHYSICAL_EXPORT", "DPDF_SMOKE_PLACEMENT_IMAGE"]

    private enum Mode: String {
        case normal
        case rotated = "rotated-crop"
        case malformedReview = "bad-review"
        case missingHelper = "missing-helper"
        case invalidUnit = "invalid-unit"
        case write = "recovery-write"
        case read = "recovery-read"
    }

    private typealias Failure = ReaderUISmoke.Failure

    static func run(_ input: URL, mode rawMode: String, environment: [String: String]) throws {
        guard let mode = Mode(rawValue: rawMode) else {
            throw Failure(message: "Choose normal, rotated-crop, bad-review, missing-helper, invalid-unit, recovery-write or recovery-read.")
        }
        let bytes = try Data(contentsOf: input)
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
                try ReaderPasswordSmoke.drive([("Recover PDF Draft", { $0.click("Recover") })]) { workspace.recoverDraft() }
            } else {
                try ReaderUISmoke.require(try recovery.entries().isEmpty, "Physical recovery requires an empty draft store.")
                workspace.openFiles([input])
            }
            guard let active = workspace.active else { throw Failure(message: "The physical recovery sample did not open.") }
            tab = active
        } else if mode == .missingHelper {
            let missing = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            tab = try workspace.addTab(OpenedPDF(url: input, protectedPDFTool: missing))
        } else {
            workspace.openFiles([input])
            guard let active = workspace.active else { throw Failure(message: "The physical sample did not open.") }
            tab = active
        }
        workspace.show()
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
            try ReaderUISmoke.require(abs(width - (tab.view.readingViewport.width - 24)) < 1
                                      && tab.pageNumber == pageNumber, "Fit Width lost the page or used the wrong crop width.")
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
