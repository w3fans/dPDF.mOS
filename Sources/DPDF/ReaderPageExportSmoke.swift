import AppKit
import PDFKit

enum ReaderPageExportSmoke {
    static let options: Set<String> = [
        "DPDF_SMOKE_HELPER", "DPDF_SMOKE_HELPER_READY", "DPDF_SMOKE_HELPER_ARM",
        "DPDF_SMOKE_HELPER_DESTINATION", "DPDF_SMOKE_HELPER_PAGE_INPUTS",
    ]

    private enum Mode: String {
        case close = "pages-save"
        case retry = "pages-retry"
        case metadata = "image-preflight"
        case imageUnits = "image-unit-write"
        case quit = "image-save"

        var replacesImage: Bool { self == .metadata || self == .imageUnits || self == .quit }
    }

    private typealias Failure = ReaderUISmoke.Failure

    static func run(_ input: URL, mode rawMode: String, environment: [String: String]) throws {
        guard let mode = Mode(rawValue: rawMode),
              let readyPath = environment["DPDF_SMOKE_HELPER_READY"],
              let armPath = environment["DPDF_SMOKE_HELPER_ARM"],
              let outputPath = environment["DPDF_SMOKE_HELPER_DESTINATION"],
              let paths = environment["DPDF_SMOKE_HELPER_PAGE_INPUTS"] else {
            throw Failure(message: "Page export smoke needs a supported helper mode and fixture paths.")
        }
        let source = try OpenedPDF(url: input)
        let output = URL(fileURLWithPath: outputPath)
        let ready = URL(fileURLWithPath: readyPath)
        let arm = URL(fileURLWithPath: armPath)
        try PDFSource.check(output, against: [source.source])
        let prior = try Data(contentsOf: output)
        let entries = try JSONDecoder().decode([String].self, from: Data(paths.utf8))
        let inputs = try entries.map { try PageInput(url: URL(fileURLWithPath: $0)) }
        let edit = PageEdit(mode: mode.replacesImage ? .replace : (mode == .retry ? .append : .extract),
                            pages: mode.replacesImage ? "2" : "1-5", sourcePages: "", inputs: inputs)

        NSApplication.shared.setActivationPolicy(.accessory)
        let workspace = Workspace()
        let tab = try workspace.addTab(source)
        workspace.show()
        defer { workspace.window.orderOut(nil) }
        try ReaderUISmoke.require(source.document.pageCount == 50, "Use the shared 50-page contract fixture.")
        try Data().write(to: arm)
        defer { try? FileManager.default.removeItem(at: arm) }
        var result: Result<Void, Error>?
        workspace.writeEditedCopy(of: tab, edit: edit, to: output) { result = $0 }
        try ReaderUISmoke.wait("the gated export helper") { FileManager.default.fileExists(atPath: readyPath) }
        guard let pid = Int32(try String(contentsOf: ready, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)),
              pid > 1, kill(pid, 0) == 0 else {
            throw Failure(message: "The gated export helper is missing.")
        }
        tab.go(to: 25)
        try ReaderUISmoke.wait("the provisional page 25 frame") {
            tab.pageNumber == 25 && tab.view.visiblePages.contains { source.document.index(for: $0) == 24 }
        }
        try ReaderUISmoke.require(result == nil && kill(pid, 0) == 0,
                                  "The test did not navigate while the export helper was stalled.")
        print("helper: rendered page 25 while page export helper remained stalled")

        var quitReply: Bool?
        if mode == .retry {
            let item = NSMenuItem(title: "Cancel Page Export", action: #selector(Workspace.cancelPageExport), keyEquivalent: "")
            try ReaderUISmoke.require(workspace.validateMenuItem(item), "The foreground export could not be cancelled.")
            workspace.cancelPageExport()
        } else if mode == .quit {
            try ReaderUISmoke.require(workspace.requestQuit { quitReply = $0 } == .terminateLater,
                                      "Quit did not wait for the page export helper.")
        } else {
            workspace.close(tab)
        }
        try ReaderUISmoke.wait("page export cancellation and helper exit") {
            result != nil && kill(pid, 0) != 0 && (mode != .quit || quitReply != nil)
        }
        guard case .failure(let error)? = result, case PDFExportError.cancelled = error else {
            throw Failure(message: "The cancelled page export reported the wrong result.")
        }
        try ReaderUISmoke.require(try Data(contentsOf: output) == prior && tab.savedCopy == nil,
                                  "The cancelled export published a copy or replaced the existing destination.")
        switch mode {
        case .retry:
            try FileManager.default.removeItem(at: arm)
            let urls = entries.map { URL(fileURLWithPath: $0) }
            try ReaderPasswordSmoke.drive([
                ("Edit Pages", { dialog in
                    guard let operation = dialog.views.compactMap({ $0 as? NSPopUpButton })
                        .first(where: { $0.item(withTitle: PageEditMode.append.rawValue) != nil }) else { return false }
                    operation.selectItem(withTitle: PageEditMode.append.rawValue)
                    return dialog.click("Continue")
                }),
            ]) {
                workspace.runPageEditor(choosingInputs: { _ in urls }) { _ in output }
            }
            try ReaderUISmoke.wait("the retried page export to reopen") { workspace.active?.opened.url == output }
            try ReaderUISmoke.require(workspace.active?.opened.url == output
                                      && workspace.active?.opened.document.pageCount == 55,
                                      "The retry did not publish and open the 55-page copy.")
            print("helper: page export retry published 55 pages after cancelling its prior generation")
        case .quit:
            try ReaderUISmoke.require(quitReply == true, "Quit did not finish after cancelling the export.")
            print("helper: quit waited for the page export to cancel and reap its helper")
        default:
            try ReaderUISmoke.require(workspace.active == nil && workspace.tabs.isEmpty,
                                      "The closed tab reopened after cancellation.")
            print("helper: tab close cancelled page export without publishing a late result")
        }
        try ReaderUISmoke.require(try Data(contentsOf: input) == source.snapshot, "The page export changed its source.")
    }
}
