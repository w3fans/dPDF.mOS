import AppKit
import PDFKit

enum ReaderDraftExportSmoke {
    static let modes: Set<String> = ["overlay-close", "overlay-save", "overlay-review", "overlay-quit", "protected-export"]
    private typealias Failure = ReaderUISmoke.Failure

    static func run(_ input: URL, mode: String, environment: [String: String]) throws {
        guard let readyPath = environment["DPDF_SMOKE_HELPER_READY"],
              let armPath = environment["DPDF_SMOKE_HELPER_ARM"],
              let outputPath = environment["DPDF_SMOKE_HELPER_DESTINATION"],
              let markPath = environment["DPDF_SMOKE_PLACEMENT_IMAGE"],
              let dataPath = environment["DPDF_DATA_DIR"] else {
            throw Failure(message: "Draft export smoke needs helper, mark and checkpoint fixture paths.")
        }
        let source = try OpenedPDF(url: input)
        let encrypted = source.document.isEncrypted
        if encrypted {
            guard let password = environment["DPDF_SMOKE_PASSWORD_VALUE"], source.unlock(withPassword: password) else {
                throw Failure(message: "The protected export fixture did not unlock.")
            }
        }
        let output = URL(fileURLWithPath: outputPath)
        let ready = URL(fileURLWithPath: readyPath)
        let arm = URL(fileURLWithPath: armPath)
        let asset = try ImagePageSource(url: URL(fileURLWithPath: markPath))
        try PDFSource.check(output, against: [source.source, asset.source])
        let prior = try Data(contentsOf: output)
        let recovery = try DraftRecovery(root: URL(fileURLWithPath: dataPath, isDirectory: true))
        NSApplication.shared.setActivationPolicy(.accessory)
        let workspace = Workspace()
        workspace.draftRecovery = recovery
        let tab = try workspace.addTab(source)
        workspace.show()
        defer { workspace.window.orderOut(nil) }
        guard source.document.pageCount == 50, let page = source.document.page(at: 0) else {
            throw Failure(message: "Use the shared 50-page contract fixture.")
        }
        let image = try asset.decodedImage()
        let mark = PDFMark(image: image, label: "Signature", widthMM: 29, opacity: 0.8, center: CGPoint(x: 0.55, y: 0.35))
        try tab.addMark(mark, pageIndex: 0, sourcePage: page, protecting: [asset.source])
        let mixed = mode == "overlay-review" || mode == "overlay-quit"
        let initialNote = "Draft before cancellation"
        if mixed {
            try tab.review.get().addRemark(kind: .note, text: initialNote,
                rectangle: CGRect(x: 100, y: 400, width: 24, height: 24), on: page, to: tab.view)
        }
        try ReaderUISmoke.wait("durable draft before export") {
            if case .saved = tab.checkpointState { return true }
            return false
        }
        try Data().write(to: arm)
        defer { try? FileManager.default.removeItem(at: arm) }
        var result: Result<Void, Error>?
        func export() throws {
            try workspace.writeMarkedCopy(of: tab, to: output, allowUnencryptedOutput: encrypted) { result = $0 }
        }
        try export()
        try ReaderUISmoke.wait("the gated draft export helper") { FileManager.default.fileExists(atPath: readyPath) }
        let pidText = try String(contentsOf: ready, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let pid = Int32(pidText), pid > 1, kill(pid, 0) == 0 else {
            throw Failure(message: "The gated draft export helper is missing.")
        }
        tab.go(to: 25)
        try ReaderUISmoke.wait("page 25 while the draft export is pending") {
            tab.pageNumber == 25 && tab.view.visiblePages.contains { source.document.index(for: $0) == 24 }
        }
        try ReaderUISmoke.require(result == nil && kill(pid, 0) == 0, "The reader did not navigate during a stalled draft export.")

        let closes = mode == "overlay-close"
        let quits = mode == "overlay-quit"
        var quitReply: Bool?
        if closes {
            try ReaderPasswordSmoke.drive([("Close \(input.lastPathComponent) and discard its drafts?",
                                            { $0.click("Discard Drafts") })]) { workspace.close(tab) }
        } else if quits {
            try ReaderPasswordSmoke.drive([("Quit and discard all unsaved drafts?", { $0.click("Cancel") })]) {
                let response = workspace.requestQuit { quitReply = $0 }
                if response == .terminateLater {
                    try? ReaderUISmoke.wait("the quit reply") { quitReply != nil }
                }
            }
        } else {
            let item = NSMenuItem(title: "Cancel Review or Mark Export", action: #selector(Workspace.cancelDraftExports), keyEquivalent: "")
            try ReaderUISmoke.require(workspace.validateMenuItem(item), "The foreground draft export could not be cancelled.")
            workspace.cancelDraftExports()
        }
        try ReaderUISmoke.wait("draft export cancellation and helper exit") { result != nil && kill(pid, 0) != 0 }
        guard case .failure(let error)? = result, case PDFExportError.cancelled = error else {
            throw Failure(message: "The cancelled draft export reported the wrong result.")
        }
        try ReaderUISmoke.require(try Data(contentsOf: output) == prior && tab.savedCopy == nil,
                                  "A cancelled draft export replaced its destination.")
        if closes {
            try ReaderUISmoke.require(try workspace.active == nil && recovery.entries().isEmpty,
                                      "Closing the draft reopened the reader or kept a discarded checkpoint.")
        } else {
            let (retainedSource, retainedMarks, retainedReview) = try recovery.load(tab.recoveryID)
            try ReaderUISmoke.require(workspace.active === tab && tab.marks.count == 1
                                      && tab.hasReviewDraft == mixed && (retainedReview != nil) == mixed
                                      && retainedSource.snapshot == source.snapshot && retainedMarks.count == 1,
                                      "The cancelled export lost a draft or its durable checkpoint.")
            if quits {
                try ReaderUISmoke.require(quitReply == false, "Cancelling Quit did not keep the draft open.")
            }
            if mixed, let review = try? tab.review.get(), let note = review.visibleRemarks.first {
                try review.editRemark(note, replacingText: "Draft saved after retry", in: tab.view)
            }
            try FileManager.default.removeItem(at: arm)
            result = nil
            try export()
            try ReaderUISmoke.wait("retried draft export") { result != nil }
            try result?.get()
            let reopened = try OpenedPDF(url: output)
            try ReaderUISmoke.require(try reopened.document.page(at: 0)?.annotations.contains { $0.type == "Stamp" && $0.shouldPrint } == true
                                      && !tab.hasReviewDraft && tab.marks.isEmpty && recovery.entries().isEmpty,
                                      "The retry lost the printable signature or left the checkpoint behind.")
            if mixed {
                try ReaderUISmoke.require(try ReviewRevisions(document: reopened.document).visibleRemarks.map(\.text) == ["Draft saved after retry"],
                                          "The mixed retry did not retain the current review text.")
            }
        }
        try ReaderUISmoke.require(try Data(contentsOf: input) == source.snapshot, "The draft export changed its source.")
        print("helper: draft export cancellation protected the destination and resolved the native helper")
    }
}
