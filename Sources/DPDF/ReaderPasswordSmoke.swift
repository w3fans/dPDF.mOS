import AppKit
import PDFKit

enum ReaderPasswordSmoke {
    static let options: Set<String> = [
        "DPDF_SMOKE_PASSWORD", "DPDF_SMOKE_PASSWORD_VALUE", "DPDF_SMOKE_PASSWORD_SECOND",
        "DPDF_SMOKE_PASSWORD_COPY", "DPDF_SMOKE_PASSWORD_EDITED_OUTPUT", "DPDF_SMOKE_PASSWORD_SNAPSHOT",
        "DPDF_SMOKE_PASSWORD_PAGES_OUTPUT", "DPDF_SMOKE_PLACEMENT_IMAGE",
    ]

    private enum Mode: String { case cancel, unlock, queue }
    private typealias Failure = ReaderUISmoke.Failure

    static func run(_ input: URL, mode: String, environment: [String: String]) throws {
        guard let mode = Mode(rawValue: mode) else { throw Failure(message: "Choose password smoke mode unlock, cancel or queue.") }
        let source = try OpenedPDF(url: input)
        try ReaderUISmoke.require(source.document.isEncrypted && source.document.isLocked,
                                  "Use a generated password-protected sample PDF.")
        let password = environment["DPDF_SMOKE_PASSWORD_VALUE"]
        try ReaderUISmoke.require(mode == .cancel || password.map { !$0.isEmpty } == true,
                                  "Set the fixture password in DPDF_SMOKE_PASSWORD_VALUE.")
        let second = try openSecond(mode: mode, first: source, environment: environment)
        let snapshot = file("DPDF_SMOKE_PASSWORD_SNAPSHOT", environment)
        let copy = mode == .unlock ? file("DPDF_SMOKE_PASSWORD_COPY", environment) : nil
        let edited = mode == .unlock ? file("DPDF_SMOKE_PASSWORD_EDITED_OUTPUT", environment) : nil
        let extracted = mode == .unlock ? file("DPDF_SMOKE_PASSWORD_PAGES_OUTPUT", environment) : nil
        let imageURL = file("DPDF_SMOKE_PLACEMENT_IMAGE", environment)
        let image = try edited.flatMap { _ in try imageURL.map(ImagePageSource.init(url:)) }
        try ReaderUISmoke.require(edited == nil || image != nil, "An edited PDF smoke output requires DPDF_SMOKE_PLACEMENT_IMAGE.")
        let protected = [source.source] + [second?.source, image?.source].compactMap { $0 }
        let destinations = [snapshot, copy, edited, extracted].compactMap { $0 }
        try ReaderUISmoke.require(try Set(destinations.map { try $0.pdfCanonicalURL().path }).count == destinations.count,
                                  "Use separate smoke output paths.")
        for destination in destinations { try PDFSource.check(destination, against: protected) }

        NSApplication.shared.setActivationPolicy(.accessory)
        let workspace = Workspace()
        defer { workspace.window.orderOut(nil) }
        let initialTitle = "Unlock " + source.url.lastPathComponent
        let capture: (Dialog) throws -> Void = { dialog in
            if let snapshot { try PDFSource.write(ReaderRaster.ppm(view: dialog.root), to: snapshot, protecting: protected) }
        }
        if mode == .cancel {
            try drive([(initialTitle, { dialog in
                try capture(dialog)
                try dialog.escape()
                return true
            })]) {
                workspace.openFiles([source.url])
                try ReaderUISmoke.wait("the cancelled PDF open") { !workspace.openingFiles }
            }
            try ReaderUISmoke.require(workspace.tabs.isEmpty, "Cancelling the prompt opened a document tab.")
            print("password: Escape cancelled opening without creating a tab")
        } else if let password {
            let wrong = password == "deliberately-wrong-test-value" ? "another-invalid-fixture-value" : "deliberately-wrong-test-value"
            let retry = "The password did not match. Try again."
            var prompts: [(String, (Dialog) throws -> Bool)] = [
                (initialTitle, { dialog in
                    try capture(dialog)
                    guard let field = dialog.password else { return false }
                    dialog.enter(wrong, into: field)
                    if let second {
                        workspace.openFiles([source.url, second.url, second.url])
                        try ReaderUISmoke.require(dialog.entered(in: field) == wrong && workspace.tabs.isEmpty
                                                  && NSApp.modalWindow === dialog.window,
                                                  "A queued document interrupted the active password entry.")
                    }
                    return dialog.click("Unlock")
                }),
                (initialTitle, { dialog in
                    guard dialog.hasText(retry), let field = dialog.password else { return false }
                    try ReaderUISmoke.require(dialog.entered(in: field).isEmpty,
                                              "The retry prompt retained an incorrect password.")
                    dialog.enter(password, into: field)
                    return dialog.click("Unlock")
                }),
            ]
            if let second {
                prompts.append(("Unlock " + second.url.lastPathComponent, { dialog in
                    guard let field = dialog.password else { return false }
                    try ReaderUISmoke.require(dialog.entered(in: field).isEmpty && workspace.tabs.count == 1
                                              && workspace.active?.opened.url == source.url,
                                              "Queued password prompts lost their order or carried text into another file.")
                    dialog.enter(password, into: field)
                    return dialog.click("Unlock")
                }))
            }
            try drive(prompts) {
                workspace.openFiles([source.url])
                try ReaderUISmoke.wait("the queued protected PDF opens") { !workspace.openingFiles }
            }
            let expected = [source.url] + (second.map { [$0.url] } ?? [])
            try ReaderUISmoke.require(workspace.tabs.map { $0.opened.url } == expected
                                      && workspace.tabs.allSatisfy { $0.opened.document.isEncrypted && !$0.opened.document.isLocked },
                                      "The expected protected PDFs did not authenticate.")
            if let second {
                try ReaderUISmoke.require(try Data(contentsOf: second.url) == second.snapshot, "The queued PDF was changed.")
                print("password: queued prompts retained in-progress text and opened both PDFs")
            } else {
                guard let tab = workspace.active else { throw Failure(message: "The unlocked reader tab is missing.") }
                try ReaderUISmoke.wait("the unlocked PDF to render") { !tab.view.visiblePages.isEmpty }
                workspace.showFind()
                workspace.searchField.stringValue = "payment"
                workspace.submitFind()
                try ReaderUISmoke.wait("the unlocked PDF search") { !tab.search.searching }
                try ReaderUISmoke.require(!tab.search.matches.isEmpty, "The unlocked sample did not return expected search text.")
                workspace.hideFind()
                print("password: incorrect-password retry succeeded; authenticated reading ready")
                if let copy {
                    try saveCopy(workspace, to: copy)
                    let copied = try OpenedPDF(url: copy)
                    try ReaderUISmoke.require(copied.snapshot == source.snapshot && copied.document.isLocked,
                                              "Save As did not retain the exact encrypted PDF bytes.")
                    print("password: Save As preserved the encrypted source bytes")
                }
                if let extracted {
                    try extractProtectedPages(workspace, tab: tab, output: extracted)
                }
                if let edited, let image {
                    try saveEditedCopy(workspace, tab: tab, image: image, output: edited)
                }
            }
        }
        try ReaderUISmoke.require(try Data(contentsOf: input) == source.snapshot, "Password smoke changed the source PDF.")
    }

    private static func openSecond(mode: Mode, first: OpenedPDF, environment: [String: String]) throws -> OpenedPDF? {
        guard mode == .queue else { return nil }
        guard let url = file("DPDF_SMOKE_PASSWORD_SECOND", environment) else {
            throw Failure(message: "The queue diagnostic requires DPDF_SMOKE_PASSWORD_SECOND.")
        }
        try PDFSource.check(url, against: [first.source])
        let second = try OpenedPDF(url: url)
        try ReaderUISmoke.require(second.document.isEncrypted && second.document.isLocked,
                                  "The queued sample must also require a password.")
        return second
    }

    private static func file(_ key: String, _ environment: [String: String]) -> URL? {
        environment[key].map { URL(fileURLWithPath: $0) }
    }

    private static func saveCopy(_ workspace: Workspace, to output: URL, edited: Bool = false) throws {
        var result: Result<Void, Error>?
        let write = {
            workspace.saveCopy(completion: { result = $0 }) { _, choose in choose(output) }
        }
        if edited {
            try drive([("Save an unencrypted edited copy?", { $0.click("Continue") })], run: write)
        } else {
            write()
        }
        try ReaderUISmoke.wait("the protected PDF copy") { result != nil }
        try result?.get()
    }

    private static func saveEditedCopy(_ workspace: Workspace, tab: ReaderTab, image: ImagePageSource, output: URL) throws {
        let pixels = try image.decodedImage()
        let index = tab.pageNumber - 1
        guard let page = tab.opened.document.page(at: index) else { throw Failure(message: "The marked page is missing.") }
        let size = PDFMark.pageSizeMM(on: page)
        let ratio = CGFloat(pixels.width) / CGFloat(pixels.height)
        let mark = PDFMark(image: pixels, label: "Stamp", widthMM: min(36, size.width * 0.4, size.height * ratio * 0.4),
                           opacity: 1, center: CGPoint(x: 0.6, y: 0.5))
        try tab.addMark(mark, pageIndex: index, sourcePage: page, protecting: [image.source])
        let count = tab.opened.document.pageCount
        try saveCopy(workspace, to: output, edited: true)
        let reopened = try OpenedPDF(url: output)
        try ReaderUISmoke.require(!reopened.document.isEncrypted && reopened.document.pageCount == count
                                  && reopened.document.page(at: index)?.annotations.contains { $0.type == "Stamp" && $0.shouldPrint } == true,
                                  "The acknowledged edited copy lost its mark or page structure.")
        print("password: confirmed edited copy opens unencrypted and retains the printable stamp")
    }

    private static func extractProtectedPages(_ workspace: Workspace, tab: ReaderTab, output: URL) throws {
        let count = tab.opened.document.pageCount
        let selection = "\(count),1,\(count)"
        func rangeField(in dialog: Dialog) -> NSTextField? {
            dialog.views.compactMap { $0 as? NSTextField }
                .first { $0.accessibilityLabel() == "Page numbers or order" }
        }
        func select(_ range: String, in dialog: Dialog) -> Bool {
            guard let field = rangeField(in: dialog) else { return false }
            field.stringValue = range
            field.currentEditor()?.string = range
            return dialog.click("Continue")
        }
        var askedForDestination = false
        let warning = "Save an unencrypted edited copy?"
        try drive([
            ("Edit Pages", { select("0", in: $0) }),
            ("Edit Pages", { dialog in
                guard dialog.hasText(PageEditError.invalidRange(count).localizedDescription) else { return false }
                return select(selection, in: dialog)
            }),
            (warning, { $0.click("Cancel") }),
        ]) {
            workspace.runPageEditor { _ in
                askedForDestination = true
                return output
            }
        }
        try ReaderUISmoke.require(!askedForDestination && workspace.active === tab,
                                  "Declining the unencrypted page export requested a destination or switched tabs.")
        let protected = tab.opened.url
        var acknowledgedFailure = false
        try drive([
            ("Edit Pages", { select(selection, in: $0) }),
            (warning, { $0.click("Continue") }),
            ("Could not save " + protected.lastPathComponent, { dialog in
                guard dialog.hasText(PDFError.protectedSource.localizedDescription) else { return false }
                acknowledgedFailure = dialog.click("OK")
                return acknowledgedFailure
            }),
        ]) {
            workspace.runPageEditor { _ in protected }
            let deadline = ProcessInfo.processInfo.systemUptime + 7
            while !acknowledgedFailure && ProcessInfo.processInfo.systemUptime < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            }
        }
        try ReaderUISmoke.require(try Data(contentsOf: protected) == tab.opened.snapshot,
                                  "The rejected destination changed the encrypted source.")
        try drive([
            ("Edit Pages", { dialog in
                guard let field = rangeField(in: dialog) else { return false }
                try ReaderUISmoke.require(field.stringValue == selection, "Reopening the page editor lost the failed range.")
                return dialog.click("Continue")
            }),
            (warning, { $0.click("Continue") }),
        ]) {
            workspace.runPageEditor { _ in
                askedForDestination = true
                return output
            }
        }
        try ReaderUISmoke.require(askedForDestination, "Confirming the protected page export did not request a destination.")
        try ReaderUISmoke.wait("the protected page extraction to reopen") { workspace.active?.opened.url == output }
        try ReaderUISmoke.require(tab.pendingPageEditorSettings == nil && workspace.active?.pendingPageEditorSettings == nil,
                                  "A completed export left stale settings on the source or new tab.")
        guard let copy = workspace.active?.opened.document else { throw Failure(message: "The extracted PDF is missing.") }
        try ReaderUISmoke.require(!copy.isEncrypted && copy.pageCount == 3,
                                  "Confirmed extraction did not produce the expected unencrypted pages.")
        for (index, sourceIndex) in [count - 1, 0, count - 1].enumerated() {
            try ReaderUISmoke.require(copy.page(at: index)?.string == tab.opened.document.page(at: sourceIndex)?.string,
                                      "The extracted page order does not match the selected range.")
        }
        workspace.select(tab)
        print("password: invalid page range corrected before confirmation and ordered extraction")
        print("password: retry retained the range after refusal to overwrite the encrypted source")
    }

    struct Dialog {
        let window: NSWindow
        let root: NSView
        let views: [NSView]

        init(window: NSWindow, root: NSView) {
            func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
            self.window = window
            self.root = root
            views = descendants(root)
        }

        var password: NSSecureTextField? { views.compactMap { $0 as? NSSecureTextField }.first }
        func hasText(_ text: String) -> Bool { views.compactMap { $0 as? NSTextField }.contains { $0.stringValue == text } }

        func enter(_ value: String, into field: NSSecureTextField) {
            field.stringValue = value
            field.currentEditor()?.string = value
        }

        func entered(in field: NSSecureTextField) -> String { field.currentEditor()?.string ?? field.stringValue }

        func click(_ title: String) -> Bool {
            guard let button = views.compactMap({ $0 as? NSButton }).first(where: { $0.title == title }) else { return false }
            button.performClick(nil)
            return true
        }

        func escape() throws {
            guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                               timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                               characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
                                               isARepeat: false, keyCode: 53) else { throw Failure(message: "Could not dispatch Escape.") }
            window.sendEvent(event)
        }
    }

    static func driveRecovery(_ prompts: [(String, (Dialog) throws -> Bool)], in workspace: Workspace,
                              run: () throws -> Void) throws {
        try drive(prompts) {
            try run()
            try ReaderUISmoke.wait("draft recovery action") { !workspace.recoveryWorkInProgress }
        }
    }

    static func drive(_ prompts: [(String, (Dialog) throws -> Bool)], run: () throws -> Void) throws {
        var step = 0
        var error: Error?
        let deadline = ProcessInfo.processInfo.systemUptime + 7
        let timer = Timer(timeInterval: 0.06, repeats: true) { _ in
            MainActor.assumeIsolated {
                guard let window = NSApp.modalWindow, let root = window.contentView else { return }
                let dialog = Dialog(window: window, root: root)
                if dialog.hasText(OpenedPDF.unsupportedNativePasswordMessage) {
                    error = Failure(message: OpenedPDF.unsupportedNativePasswordMessage)
                    NSApp.stopModal(withCode: .alertSecondButtonReturn)
                    return
                }
                if ProcessInfo.processInfo.systemUptime > deadline {
                    error = Failure(message: "The expected password workflow dialog did not complete.")
                    NSApp.stopModal(withCode: .alertSecondButtonReturn)
                    return
                }
                guard prompts.indices.contains(step) else { return }
                let (title, action) = prompts[step]
                guard dialog.hasText(title) else { return }
                do {
                    if try action(dialog) { step += 1 }
                } catch let failure {
                    error = failure
                    NSApp.stopModal(withCode: .alertSecondButtonReturn)
                }
            }
        }
        RunLoop.main.add(timer, forMode: .modalPanel)
        defer { timer.invalidate() }
        try run()
        if let error { throw error }
        try ReaderUISmoke.require(step == prompts.count, "The password workflow ended before all expected dialogs.")
    }
}
