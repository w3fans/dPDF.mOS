import AppKit
import PDFKit

enum ReaderReviewedPrintSmoke {
    static let modes: Set<String> = ["print-review-close", "print-review-shutdown", "print-review-quick-close", "print-review-submitted"]
    static let spoolerOption = "DPDF_SMOKE_PRINT_SPOOLER"

    private typealias Failure = ReaderUISmoke.Failure

    static func run(_ input: URL, mode: String, environment: [String: String]) throws {
        guard let armPath = environment["DPDF_SMOKE_HELPER_ARM"],
              let readyPath = environment["DPDF_SMOKE_HELPER_READY"],
              let spoolerPath = environment[spoolerOption] else {
            throw Failure(message: "Reviewed print smoke requires gated helper and spooler fixtures.")
        }
        let arm = URL(fileURLWithPath: armPath)
        let ready = URL(fileURLWithPath: readyPath)
        let spooler = URL(fileURLWithPath: spoolerPath)
        let spoolerReady = spooler.appendingPathExtension("started")
        let bytes = try Data(contentsOf: input)
        let files = FileManager.default
        defer { try? files.removeItem(at: arm) }
        let quick = mode == "print-review-quick-close" || mode == "print-review-submitted"
        let submitted = mode == "print-review-submitted"
        NSApplication.shared.setActivationPolicy(.accessory)
        let suite = "si.idz.dpdf.print-smoke." + UUID().uuidString
        guard let preferences = UserDefaults(suiteName: suite) else { throw Failure(message: "Could not isolate print preferences.") }
        defer { preferences.removePersistentDomain(forName: suite) }
        let workspace = Workspace(preferences: preferences)
        workspace.openFiles([input])
        try ReaderUISmoke.wait("the reader tab to open") { !workspace.openingFiles }
        defer { workspace.window.orderOut(nil) }
        guard let tab = workspace.active, tab.hasReview, tab.opened.document.pageCount == 50 else {
            throw Failure(message: "Use a reviewed 50-page contract fixture.")
        }
        let queue = PrintQueue(id: "DPDFLifecycle", displayName: "Fixture printer")
        let discovery = quick ? PrintQueueDiscovery(queues: [queue], defaultID: queue.id) : nil
        var sawSettings = false
        var presented = false
        try Data().write(to: arm)
        workspace.choosePrintSettings(discovery: discovery, presentSettings: { settings in
            guard let controls = settings.accessoryView as? NSStackView,
                  let scope = controls.arrangedSubviews.compactMap({ $0 as? NSPopUpButton })
                    .first(where: { $0.itemTitles.contains("Page Ranges") }),
                  let ranges = controls.arrangedSubviews.compactMap({ $0 as? NSTextField })
                    .first(where: { $0.accessibilityLabel() == "Page ranges" }) else { return .alertSecondButtonReturn }
            scope.selectItem(withTitle: "Page Ranges")
            ranges.stringValue = "2–3"
            sawSettings = true
            return .alertFirstButtonReturn
        }, presentNativePrint: { _, _ in presented = true }, quickPrintSpooler: spooler)
        try ReaderUISmoke.require(sawSettings, "The native print settings did not accept the requested page range.")
        let marker = submitted ? spoolerReady : ready
        var pid: Int32?
        try ReaderUISmoke.wait("the gated print helper") {
            pid = (try? String(contentsOf: marker, encoding: .utf8)).flatMap(Int32.init)
            return pid != nil
        }
        guard let pid, pid > 1, kill(pid, 0) == 0 else { throw Failure(message: "The gated print helper did not start.") }

        tab.go(to: 25)
        try ReaderUISmoke.wait("page 25 while the reviewed print is pending") {
            tab.pageNumber == 25 && tab.view.visiblePages.contains { tab.opened.document.index(for: $0) == 24 }
        }
        let printMenu = NSMenuItem(title: "Print…", action: #selector(Workspace.printDocument), keyEquivalent: "")
        try ReaderUISmoke.require(!presented && !workspace.validateMenuItem(printMenu) && kill(pid, 0) == 0,
                                  "The test missed the stalled print preparation.")
        print("helper: rendered page 25 while reviewed print helper remained stalled")

        if mode == "print-review-shutdown" || submitted {
            if submitted {
                workspace.close(tab)
                try ReaderUISmoke.require(kill(pid, 0) == 0, "Closing the tab interrupted an in-flight CUPS submission.")
            }
            var reply: Bool?
            try ReaderUISmoke.require(workspace.requestQuit { reply = $0 } == .terminateLater,
                                      "Quit did not wait for the pending print helper.")
            if submitted {
                try ReaderUISmoke.require(reply == nil && kill(pid, 0) == 0, "Quit interrupted an in-flight CUPS submission.")
                try files.removeItem(at: arm)
            }
            try ReaderUISmoke.wait("the reviewed print helper to exit and Quit to finish") {
                reply != nil && kill(pid, 0) != 0
            }
            try ReaderUISmoke.require(reply == true && !presented, "Quit handed off a stalled native print job.")
            if submitted {
                try ReaderUISmoke.require(RecentPrinter(defaults: preferences).queue(among: [queue]) == queue,
                                          "The in-flight submission did not finish and record its queue.")
            }
            print(submitted ? "helper: tab close and Quit preserved an in-flight CUPS submission"
                            : "helper: owned reviewed print preparation stayed pending until normal shutdown")
        } else {
            workspace.openInNewTab()
            try ReaderUISmoke.wait("the reader tab to open") { !workspace.openingFiles }
            guard let unrelated = workspace.active, unrelated !== tab else {
                throw Failure(message: "The second tab did not open while preparing a review print.")
            }
            workspace.close(unrelated)
            try ReaderUISmoke.require(workspace.active === tab && kill(pid, 0) == 0,
                                      "Closing another tab cancelled the print.")
            workspace.openInNewTab()
            try ReaderUISmoke.wait("the reader tab to open") { !workspace.openingFiles }
            guard let surviving = workspace.active, surviving !== tab else {
                throw Failure(message: "The surviving reader tab did not open.")
            }
            workspace.close(tab)
            try ReaderUISmoke.wait("source tab closure to reap the helper and release print controls") {
                kill(pid, 0) != 0 && workspace.validateMenuItem(printMenu)
            }
            try ReaderUISmoke.require(workspace.active === surviving && workspace.tabs.count == 1 && !presented,
                                      "The cancelled print changed the surviving tab or handed off a job.")
            print("helper: tab close cancelled reviewed print before native handoff")
        }
        try ReaderUISmoke.require(submitted == files.fileExists(atPath: spoolerReady.path),
                                  "Cancelled print preparation started the CUPS fixture.")
        try ReaderUISmoke.require(try Data(contentsOf: input) == bytes, "Printing changed its source PDF.")
    }
}
