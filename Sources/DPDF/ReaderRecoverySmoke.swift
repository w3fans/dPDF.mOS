import AppKit
import PDFKit

enum ReaderRecoverySmoke {
    static let options: Set<String> = [
        "DPDF_SMOKE_RECOVERY", "DPDF_SMOKE_RECOVERY_OUTPUT", "DPDF_SMOKE_PLACEMENT_IMAGE",
        "DPDF_SMOKE_PASSWORD_VALUE", "DPDF_SMOKE_SNAPSHOT",
    ]

    private enum Mode: String { case write, read, discard, clear }
    private typealias Failure = ReaderUISmoke.Failure
    private typealias Dialog = ReaderPasswordSmoke.Dialog

    private static let note = "Recovery smoke review remark"
    private static let size = CGSize(width: 35, height: 25)
    private static let defaults = CGSize(width: 45, height: 22.5)

    static func run(_ input: URL, mode: String, environment: [String: String]) throws {
        guard let mode = Mode(rawValue: mode) else { throw Failure(message: "Choose recovery mode write, read, discard or clear.") }
        guard let directory = environment["DPDF_DATA_DIR"], !directory.isEmpty else {
            throw Failure(message: "Recovery smoke requires an explicit DPDF_DATA_DIR.")
        }
        let root = URL(fileURLWithPath: directory, isDirectory: true).appendingPathComponent("recovery", isDirectory: true)
        let recovery = try DraftRecovery(root: root)
        let entries = try recovery.entries()
        let password = environment["DPDF_SMOKE_PASSWORD_VALUE"]
        NSApplication.shared.setActivationPolicy(.accessory)
        let workspace = Workspace()
        workspace.draftRecovery = recovery
        defer { workspace.window.orderOut(nil) }

        if mode == .write {
            try ReaderUISmoke.require(entries.isEmpty, "Recovery smoke write requires an empty draft store.")
            guard let image = environment["DPDF_SMOKE_PLACEMENT_IMAGE"] else {
                throw Failure(message: "Recovery smoke write requires DPDF_SMOKE_PLACEMENT_IMAGE.")
            }
            try write(input: input, image: URL(fileURLWithPath: image), password: password, in: workspace, recovery: recovery)
            return
        }
        guard entries.count == 1, let entry = entries.first else {
            throw Failure(message: "Recovery smoke expects one saved fixture draft.")
        }
        let (retained, marks, reviewData) = try recovery.load(entry.id)
        try ReaderUISmoke.require(try retained.url.pdfCanonicalURL() == input.pdfCanonicalURL(),
                                  "The saved draft belongs to a different source PDF.")
        let currentBytes = try sourceBytes(at: input)
        try runRecoveryAction(mode, entry: entry, retained: retained, recoveredMarks: marks,
                              hasReview: reviewData != nil, environment: environment, in: workspace, recovery: recovery)
        try ReaderUISmoke.require(try sourceBytes(at: input) == currentBytes, "Recovery smoke changed the source PDF.")
    }

    private static func sourceBytes(at input: URL) throws -> Data? {
        do {
            return try Data(contentsOf: input)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return nil
        }
    }

    private static func write(input: URL, image: URL, password: String?, in workspace: Workspace,
                              recovery: DraftRecovery) throws {
        let source = try OpenedPDF(url: input)
        let prompts = try unlockPrompts(for: source, password: password)
        try ReaderPasswordSmoke.drive(prompts) {
            workspace.openFiles([input])
            try ReaderUISmoke.wait("the recovery sample to open") { !workspace.openingFiles }
        }
        guard let tab = workspace.active, let page = tab.opened.document.page(at: 0) else {
            throw Failure(message: "The recovery sample did not open.")
        }
        let asset = try ImagePageSource(url: image)
        let pixels = try asset.decodedImage()
        let mark = PDFMark(image: pixels, label: "Stamp", widthMM: size.width, heightMM: size.height, opacity: 0.7,
                           center: CGPoint(x: 0.58, y: 0.45), aspectLocked: false, defaultSizeMM: defaults)
        try tab.addMark(mark, pageIndex: 0, sourcePage: page, protecting: [asset.source])
        let crop = page.bounds(for: .cropBox)
        try tab.review.get().addRemark(kind: .note, text: note,
                                       rectangle: CGRect(x: crop.midX, y: crop.midY, width: 20, height: 20),
                                       on: page, to: tab.view)
        try ReaderUISmoke.wait("the durable checkpoint") {
            if case .saved = tab.checkpointState { return true }
            return false
        }
        let (retained, marks, review) = try recovery.load(tab.recoveryID)
        try ReaderUISmoke.require(retained.snapshot == source.snapshot && marks.count == 1 && review != nil,
                                  "The checkpoint did not retain the PDF, stamp and review draft.")
        try ReaderUISmoke.require(try Data(contentsOf: input) == source.snapshot, "Creating the draft changed the source PDF.")
        print("recovery: durable checkpoint written; simulating interrupted process")
    }

    private static func runRecoveryAction(_ mode: Mode, entry: DraftRecoveryEntry, retained: OpenedPDF,
                                          recoveredMarks: [(PlacedPDFMark, [PDFSource])], hasReview: Bool,
                                          environment: [String: String], in workspace: Workspace,
                                          recovery: DraftRecovery) throws {
        switch mode {
        case .read:
            var prompts: [(String, (Dialog) throws -> Bool)] = [("Recover PDF Draft", { $0.click("Recover") })]
            prompts += try unlockPrompts(for: retained, password: environment["DPDF_SMOKE_PASSWORD_VALUE"])
            try ReaderPasswordSmoke.driveRecovery(prompts, in: workspace) { workspace.recoverDraft() }
            guard let tab = workspace.active, let placed = tab.marks.first?.placement.mark else {
                throw Failure(message: "The recovered tab or stamp is missing.")
            }
            try ReaderUISmoke.require(tab.opened.snapshot == retained.snapshot && recoveredMarks.count == 1
                                      && tab.marks.count == 1 && placed.sizeMM == size && placed.defaultSizeMM == defaults
                                      && placed.opacity == 0.7 && !placed.isAspectLocked && hasReview,
                                      "The recovered mark or captured PDF differs from the saved checkpoint.")
            try ReaderUISmoke.require(try tab.review.get().visibleRemarks.map(\.text) == [note],
                                      "Recovery lost the review remark.")
            print("recovery: opened retained snapshot and physical mark with its review draft")
            guard let destination = environment["DPDF_SMOKE_RECOVERY_OUTPUT"] else {
                throw Failure(message: "Recovery smoke read requires DPDF_SMOKE_RECOVERY_OUTPUT.")
            }
            let output = URL(fileURLWithPath: destination)
            try save(tab: tab, in: workspace, output: output, recovery: recovery)
            print("recovery: saved recovered copy and retired its checkpoint")
        case .discard:
            try ReaderPasswordSmoke.driveRecovery([
                ("Recover PDF Draft", { $0.click("Discard Saved Draft…") }),
                ("Discard the saved draft for \(entry.name)?", { $0.click("Discard Drafts") }),
            ], in: workspace) { workspace.recoverDraft() }
            try ReaderUISmoke.require(try recovery.entries().isEmpty && workspace.tabs.isEmpty,
                                      "Discarding the saved draft left a checkpoint or opened a tab.")
            print("recovery: explicit discard removed the abandoned draft")
        case .clear:
            try clear(in: workspace, recovery: recovery, snapshot: environment["DPDF_SMOKE_SNAPSHOT"],
                      protecting: [retained.source] + recoveredMarks.flatMap { $0.1 })
        case .write:
            break
        }
    }

    private static func unlockPrompts(for source: OpenedPDF, password: String?) throws -> [(String, (Dialog) throws -> Bool)] {
        guard source.document.isLocked else { return [] }
        guard let password, !password.isEmpty else { throw Failure(message: "Set DPDF_SMOKE_PASSWORD_VALUE for the protected fixture.") }
        return [("Unlock \(source.url.lastPathComponent)", { dialog in
            guard let field = dialog.password else { return false }
            dialog.enter(password, into: field)
            return dialog.click("Unlock")
        })]
    }

    private static func save(tab: ReaderTab, in workspace: Workspace, output: URL, recovery: DraftRecovery) throws {
        try PDFSource.check(output, against: [tab.opened.source] + tab.marks.flatMap(\.sources))
        var saved: Result<Void, Error>?
        let write = {
            workspace.saveCopy(completion: { saved = $0 }) { _, choose in choose(output) }
        }
        if tab.opened.document.isEncrypted {
            try ReaderPasswordSmoke.drive([("Save an unencrypted edited copy?", { $0.click("Continue") })], run: write)
        } else {
            write()
        }
        try ReaderUISmoke.wait("the recovered PDF copy") { saved != nil }
        try saved?.get()
        let result = try OpenedPDF(url: output)
        try ReaderUISmoke.require(result.document.pageCount == tab.opened.document.pageCount
                                  && result.document.page(at: 0)?.annotations.contains { $0.type == "Stamp" && $0.shouldPrint } == true
                                  && recovery.entries().isEmpty && tab.marks.isEmpty && !tab.hasReviewDraft,
                                  "The recovered copy lost a page or stamp, or the checkpoint was not retired.")
        try ReaderUISmoke.require(try ReviewRevisions(document: result.document).visibleRemarks.map(\.text) == [note],
                                  "The recovered output lost the review remark.")
    }

    private static func clear(in workspace: Workspace, recovery: DraftRecovery, snapshot: String?,
                              protecting sources: [PDFSource]) throws {
        let command = NSMenuItem(title: "Recover Draft…", action: #selector(Workspace.recoverDraft), keyEquivalent: "")
        workspace.toggleDraftRecovery()
        try ReaderUISmoke.require(try !workspace.validateMenuItem(command) && recovery.entries().count == 1,
                                  "Disabling recovery did not retain the existing checkpoint.")
        func remove(_ path: String?) throws {
            try ReaderPasswordSmoke.driveRecovery([("Delete all recovery drafts?", { dialog in
                if let path {
                    try PDFSource.write(ReaderRaster.ppm(view: dialog.root), to: URL(fileURLWithPath: path), protecting: sources)
                }
                return dialog.click("Delete Recovery Drafts")
            })], in: workspace) { workspace.deleteRecoveryDrafts() }
            try ReaderUISmoke.require(try recovery.entries().isEmpty, "Delete All left recoverable drafts behind.")
        }
        try remove(snapshot)
        workspace.toggleDraftRecovery()
        try ReaderUISmoke.require(workspace.validateMenuItem(command), "Recovery did not turn back on.")
        try remove(nil)
        print("recovery: disabling kept drafts; delete-all removed them while off and on")
    }
}
