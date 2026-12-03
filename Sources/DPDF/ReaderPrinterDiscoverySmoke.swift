import AppKit
import PDFKit

enum ReaderPrinterDiscoverySmoke {
    static let executableOption = "DPDF_SMOKE_PRINTER_HELPER"
    private typealias Failure = ReaderUISmoke.Failure

    static func run(_ input: URL, environment: [String: String]) throws {
        guard let executablePath = environment[executableOption],
              let readyPath = environment["DPDF_SMOKE_HELPER_READY"],
              let armPath = environment["DPDF_SMOKE_HELPER_ARM"] else {
            throw Failure(message: "Printer discovery needs an executable and fixture gate paths.")
        }
        let helper = URL(fileURLWithPath: executablePath)
        let ready = URL(fileURLWithPath: readyPath)
        let arm = URL(fileURLWithPath: armPath)
        let files = FileManager.default
        defer { try? files.removeItem(at: arm) }
        NSApplication.shared.setActivationPolicy(.accessory)
        let workspace = Workspace()
        workspace.show()
        defer { workspace.window.orderOut(nil) }
        let original = try Data(contentsOf: input)

        for scenario in ["select", "close", "quit"] {
            try? files.removeItem(at: ready)
            try Data().write(to: arm)
            workspace.openFiles([input])
            try ReaderUISmoke.wait("the reader tab to open") { !workspace.openingFiles }
            guard let tab = workspace.active else { throw Failure(message: "The print fixture did not open.") }
            let quickPrint = NSMenuItem(title: "Quick Print…", action: #selector(Workspace.quickPrintDocument), keyEquivalent: "")
            try ReaderUISmoke.wait("the Quick Print command to become available") { workspace.validateMenuItem(quickPrint) }
            var presented = false
            var selected = ""
            var titles: [String] = []
            workspace.discoverQuickPrintPrinters(executable: helper) { alert in
                presented = true
                let controls = alert.accessoryView as? NSStackView
                let picker = controls?.arrangedSubviews.compactMap { $0 as? NSPopUpButton }
                    .first { $0.accessibilityLabel() == "Printer" }
                titles = picker?.itemTitles ?? []
                selected = picker?.titleOfSelectedItem ?? ""
                return .alertSecondButtonReturn
            }
            try ReaderUISmoke.wait("the gated printer query") {
                (try? String(contentsOf: ready, encoding: .utf8)).flatMap(Int32.init) != nil
            }
            guard let pid = Int32(try String(contentsOf: ready, encoding: .utf8)), pid > 1, kill(pid, 0) == 0 else {
                throw Failure(message: "The fixture printer query did not start.")
            }
            tab.go(to: 25)
            try ReaderUISmoke.wait("page 25 while printer discovery remains gated") {
                tab.pageNumber == 25 && tab.view.visiblePages.contains { tab.opened.document.index(for: $0) == 24 }
            }
            try ReaderUISmoke.require(!presented && kill(pid, 0) == 0, "Discovery blocked reading or opened its picker prematurely.")
            print("helper: rendered page 25 while printer discovery remained stalled")
            switch scenario {
            case "select":
                try files.removeItem(at: arm)
                try ReaderUISmoke.wait("the completed printer picker") { presented }
                try ReaderUISmoke.require(titles == ["System Default", "Fixture printer (dpdf-fixture-a)",
                                                     "Fixture printer (dpdf-fixture-b)", "Other Printer…"]
                                          && selected == "Fixture printer (dpdf-fixture-b)" && workspace.active === tab,
                                          "Printer discovery lost stable queue IDs or the selected default.")
                workspace.close(tab)
            case "close":
                workspace.close(tab)
                try ReaderUISmoke.wait("printer child exit after tab close") { kill(pid, 0) != 0 }
                try files.removeItem(at: arm)
                try ReaderUISmoke.require(!presented && workspace.active == nil, "A closed tab opened a printer picker.")
            default:
                var reply: Bool?
                try ReaderUISmoke.require(workspace.requestQuit { reply = $0 } == .terminateLater,
                                          "Quit did not wait for printer discovery.")
                try ReaderUISmoke.wait("printer child exit and Quit reply") { reply != nil && kill(pid, 0) != 0 }
                try ReaderUISmoke.require(reply == true && !presented, "Quit opened a printer picker or returned before cancellation.")
                print("helper: owned printer discovery stayed pending until normal shutdown")
            }
        }
        try ReaderUISmoke.require(try Data(contentsOf: input) == original, "Printer discovery changed the source.")
    }
}
