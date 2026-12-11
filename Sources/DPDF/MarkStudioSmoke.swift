import AppKit
import ImageIO
import PDFKit
import UniformTypeIdentifiers

enum MarkStudioSmoke {
    private struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    static func run(_ fixture: URL) throws {
        let environment = ProcessInfo.processInfo.environment
        guard let dataDirectory = environment["DPDF_DATA_DIR"], !dataDirectory.isEmpty else {
            throw Failure(message: "Studio smoke requires an explicit DPDF_DATA_DIR.")
        }
        let library = try MarkLibrary.local()
        let files = FileManager.default
        if files.fileExists(atPath: library.root.path) {
            try require(try files.contentsOfDirectory(atPath: library.root.path).isEmpty,
                        "Studio smoke requires an empty mark-library directory.")
        }
        let input = try ImagePageSource(url: fixture)
        let image = try input.decodedImage(maxPixels: ImagePageSource.sourceSideLimit)
        try require(image.width >= 8 && image.height >= 8, "Use a generated image at least eight pixels wide and high.")
        let scratch = files.temporaryDirectory.appendingPathComponent("dpdf-mark-smoke-" + UUID().uuidString)
        try files.createDirectory(at: scratch, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: scratch) }
        let copy = scratch.appendingPathComponent("working-image.png")
        try input.bytes.write(to: copy)

        NSApplication.shared.setActivationPolicy(.accessory)
        let workspace = Workspace()
        workspace.markLibrary = library
        workspace.show()
        defer { workspace.window.orderOut(nil) }
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let fromClipboard = environment["DPDF_SMOKE_MARKS_CLIPBOARD"] != nil
        if fromClipboard {
            pasteboard.clearContents()
            let format = CGImageSourceCreateWithData(input.bytes as CFData, nil).flatMap(CGImageSourceGetType)
            let type = NSPasteboard.PasteboardType(format.map { $0 as String } ?? UTType.png.identifier)
            try require(pasteboard.setData(input.bytes, forType: type), "Could not prepare the isolated image pasteboard.")
        }

        try drive("import, crop and save", steps: [
            { $0.click(fromClipboard ? "Paste Image" : "Import Image…") },
            { controls in
                guard let preview = controls.view("Original image crop preview"),
                      let kind = controls.view("Mark type") as? NSPopUpButton,
                      let deskew = controls.field("Deskew (°)"), let name = controls.field("Mark name"),
                      let cropWidth = controls.field("Crop Width"), let cropHeight = controls.field("Crop Height"),
                      let defaultWidth = controls.field("Width (mm)"), let defaultHeight = controls.field("Height (mm)")
                else { return false }
                try require(cropWidth.integerValue == image.width && cropHeight.integerValue == image.height,
                            "Studio reduced the source pixels before the crop was set.")
                let heightPerWidth = Double(image.height) / Double(image.width)
                try require(abs(defaultWidth.doubleValue - min(45, 100 / heightPerWidth)) < 0.001
                            && abs(defaultHeight.doubleValue - defaultWidth.doubleValue * heightPerWidth) < 0.001,
                            "Studio did not display proportional default dimensions.")
                try Data("changed after import".utf8).write(to: copy, options: .atomic)
                if fromClipboard {
                    pasteboard.clearContents()
                    pasteboard.setString("Changed after image capture", forType: .string)
                }
                name.stringValue = "Studio fixture stamp"
                kind.selectItem(withTitle: "Stamp")
                controls.field("Mark notes")?.stringValue = "Generated diagnostic fixture"
                controls.field("Width (mm)")?.stringValue = "60"
                controls.field("Opacity (%)")?.stringValue = "73"
                deskew.stringValue = "2"
                if image.width > 8192 {
                    cropWidth.stringValue = String(image.width * 2 / 3)
                    cropHeight.stringValue = String(image.height * 2 / 3)
                    cropWidth.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: cropWidth))
                } else {
                    try crop(preview, image: image, in: controls.window)
                }
                return true
            },
            { $0.click("Save New Asset") },
            { controls in
                guard let width = controls.field("Width (mm)"), let resize = controls.button("Save Default Size") else { return false }
                try require(try loadOnlyMark(in: library).widthMM == 60, "The new mark was not saved before resizing.")
                width.stringValue = "66"
                resize.performClick(nil)
                return true
            },
            { controls in
                try require(try loadOnlyMark(in: library).widthMM == 66, "The studio did not resize the newly saved mark.")
                return controls.click("Cancel")
            },
        ]) { workspace.openMarksStudio(pasteboard: pasteboard, selectImage: { copy }) }

        let imported = try loadOnlyMark(in: library)
        try require(try library.original(for: imported)?.bytes == input.bytes, "Studio did not preserve the captured source image.")
        guard let cleanup = imported.cleanup else { throw Failure(message: "Studio saved no cleanup settings.") }
        try require(imported.kind == "Stamp" && imported.widthMM == 66 && imported.heightMM == nil
                    && cleanup.crop.width < CGFloat(image.width) && cleanup.crop.height < CGFloat(image.height)
                    && imported.opacity == 0.73
                    && cleanup.deskew == 2, "The saved crop, type, deskew or physical size did not match the studio.")
        print("studio smoke: crop drag, deskew and captured-source save passed")
        if fromClipboard { print("studio smoke: isolated native pasteboard snapshot survived later changes") }

        try drive("reopen and save default size", steps: [
            selectSavedAsset,
            { controls in
                guard controls.button("Save New Asset") != nil, let width = controls.field("Width (mm)"),
                      let height = controls.field("Height (mm)"),
                      let deskew = controls.field("Deskew (°)") else { return false }
                try require(width.doubleValue == 66 && height.isEnabled && height.doubleValue > 0
                            && controls.button("Lock Aspect Ratio")?.state == .on,
                            "Studio did not reopen at its saved size and locked aspect ratio.")
                width.stringValue = "72"
                deskew.stringValue = "3"
                deskew.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: deskew))
                return true
            },
            { controls in
                guard controls.button("Save New Asset") != nil else { return false }
                return controls.click("Save Default Size")
            },
            { controls in
                guard let deskew = controls.field("Deskew (°)") else { return false }
                let message = controls.descendants.contains {
                    ($0 as? NSTextField)?.stringValue == "Save a new asset to keep the changed cleanup."
                }
                try require(try message && loadOnlyMark(in: library).widthMM == 66,
                            "Saving the default size accepted cleanup changes that were never saved.")
                deskew.stringValue = "2"
                deskew.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: deskew))
                return true
            },
            { controls in
                guard controls.button("Save New Asset") != nil else { return false }
                return controls.click("Save Default Size")
            },
            { controls in
                guard try loadOnlyMark(in: library).widthMM == 72 else { return false }
                if let path = environment["DPDF_SMOKE_MARKS_SNAPSHOT"] {
                    let output = URL(fileURLWithPath: path)
                    try PDFSource.write(ReaderRaster.ppm(view: controls.root), to: output, protecting: [input.source])
                }
                return controls.click("Cancel")
            },
        ]) { workspace.openMarksStudio(pasteboard: pasteboard) }
        let saved = try loadOnlyMark(in: library)
        try require(saved.widthMM == 72 && saved.heightMM == nil && saved.cleanup == cleanup,
                    "The preferred size or cleanup settings changed after reopening the library.")
        print("studio smoke: same-session sizing and changed-cleanup refusal preserved the saved asset")

        let url = scratch.appendingPathComponent("sample.pdf")
        try makeSample(at: url)
        let tab = try workspace.addTab(OpenedPDF(url: url))
        workspace.fitPage()
        try drive("reopen and arm placement", steps: [
            selectSavedAsset,
            { controls in
                guard controls.button("Save New Asset") != nil, let width = controls.field("Width (mm)") else { return false }
                try require(width.doubleValue == 72, "Studio did not reopen the updated default size.")
                width.stringValue = "84"
                return controls.click("Place on PDF…")
            },
        ]) { workspace.openMarksStudio(pasteboard: pasteboard) }
        try require(tab.view.hasPendingMarkPlacement && tab.marks.isEmpty && loadOnlyMark(in: library).lastUsed == nil,
                    "Arming placement changed the document or counted a mark as used.")
        try sendEscape(to: workspace.window)
        try require(!tab.view.hasPendingMarkPlacement && tab.marks.isEmpty, "Escape did not cancel the pending mark.")
        print("studio smoke: arming a saved asset did not record page usage")

        try drive("cancel saved-mark picker", steps: [
            { controls in
                guard controls.button("Place on PDF…") != nil else { return false }
                try sendEscape(to: controls.window)
                return true
            },
        ]) { workspace.placeSavedMark() }
        try require(tab.marks.isEmpty && loadOnlyMark(in: library).lastUsed == nil, "Cancelling the picker changed mark usage.")
        print("studio smoke: Escape canceled the saved-mark picker")

        try drive("place saved mark", steps: [
            { $0.click("Place on PDF…") },
            { controls in
                guard let width = controls.field("Width (mm)"), let add = controls.button("Add to Draft") else { return false }
                try require(width.doubleValue == 72 && loadOnlyMark(in: library).lastUsed == nil,
                            "Opening the placement panel changed saved dimensions or usage.")
                add.performClick(nil)
                return true
            },
        ]) { workspace.placeSavedMark() }
        let cleaned = try library.image(for: saved).decodedImage(maxPixels: ImagePageSource.pixelCountLimit)
        guard tab.marks.count == 1, let draft = tab.marks.first else {
            throw Failure(message: "Placement did not add exactly one draft to the active PDF.")
        }
        let placed = draft.placement.mark
        let placedPixels = placed.image.dataProvider?.data.map { $0 as Data }
        let savedPixels = cleaned.dataProvider?.data.map { $0 as Data }
        try require(placed.widthMM == 72 && placed.heightMM == nil && placed.opacity == 0.73
                    && placedPixels != nil && placedPixels == savedPixels
                    && loadOnlyMark(in: library).lastUsed != nil, "Placement changed the saved PNG, size or asset usage.")
        let recovery = try DraftRecovery(root: scratch.appendingPathComponent("recovery"))
        try recovery.write(id: tab.recoveryID, url: url, snapshot: tab.opened.snapshot, source: tab.opened.source,
                           marks: tab.marks, review: nil)
        let recovered = try recovery.load(tab.recoveryID).1.first?.0.mark.image
        try require(recovered?.width == cleaned.width && recovered?.height == cleaned.height,
                    "Draft recovery reduced the cleaned mark's pixel dimensions.")
        try require(try Data(contentsOf: url) == tab.opened.snapshot && Data(contentsOf: fixture) == input.bytes,
                    "Studio smoke changed the source image or PDF.")
        print("studio smoke: saved PNG and millimetre size reached the active PDF draft")
        try replaceStudioSource(in: workspace, tab: tab, library: library, saved: saved, original: input, image: image,
                                pasteboard: pasteboard, path: scratch.appendingPathComponent("replacement.png"),
                                fromClipboard: fromClipboard)
        if image.width > 4096 {
            try checkLegacyCrop(in: workspace, source: input, pasteboard: pasteboard,
                                library: MarkLibrary(root: scratch.appendingPathComponent("legacy-marks")))
            if cleaned.width > 8192 {
                print("studio smoke: full source pixels, large draft recovery and legacy crop coordinates passed")
            }
        }
        try checkUnavailableMark(in: workspace, pasteboard: pasteboard, library: library, saved: saved,
                                 root: scratch.appendingPathComponent("mixed-library"))
        print("studio smoke: complete")
    }

    private static func checkUnavailableMark(in workspace: Workspace, pasteboard: NSPasteboard,
                                             library: MarkLibrary, saved: SavedMark, root: URL) throws {
        let files = FileManager.default
        let futureID = "asset-future-format"
        let unavailable = root.appendingPathComponent(futureID)
        try files.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try files.createDirectory(at: unavailable, withIntermediateDirectories: false,
                                  attributes: [.posixPermissions: 0o700])
        let candidate = root.appendingPathComponent(saved.id)
        try files.copyItem(at: library.root.appendingPathComponent(saved.id), to: candidate)
        let metadata = unavailable.appendingPathComponent("metadata.json")
        var future = try library.asset(for: saved).json()
        future["id"] = futureID
        future["schema_version"] = 99
        let unsupported = try JSONSerialization.data(withJSONObject: future)
        try unsupported.write(to: metadata)

        let mixedLibrary = MarkLibrary(root: root)
        let scan = try mixedLibrary.scan()
        try require(scan.entries.map(\.id) == [saved.id] && scan.unavailable.count == 1
                    && scan.unavailable[0].contains(futureID), "The library scan misclassified a mark.")
        workspace.markLibrary = mixedLibrary
        let warning = "One saved mark is unavailable and was left unchanged."
        func checkWarning(_ controls: Controls) throws {
            try require(controls.descendants.contains { ($0 as? NSTextField)?.stringValue.contains(warning) == true },
                        "The mark picker did not disclose its unavailable entry.")
        }
        try drive("edit a mark beside unsupported metadata", steps: [
            { controls in
                try checkWarning(controls)
                return try selectSavedAsset(controls)
            },
            { controls in
                guard let name = controls.field("Mark name") else { return false }
                try require(name.stringValue == saved.name, "The studio did not open the valid asset.")
                return controls.click("Cancel")
            },
        ]) { workspace.openMarksStudio(pasteboard: pasteboard) }
        try drive("select a valid mark for placement", steps: [
            { controls in
                try checkWarning(controls)
                return controls.click("Place on PDF…")
            },
            { controls in
                guard let width = controls.field("Width (mm)") else { return false }
                try require(width.doubleValue == saved.widthMM, "Placement did not load the valid asset.")
                return controls.click("Cancel")
            },
        ]) { workspace.placeSavedMark() }
        try require(try Data(contentsOf: metadata) == unsupported, "The unsupported entry was modified.")
        print("studio smoke: both pickers disclosed the unavailable mark and opened the valid one")
    }

    private static func checkLegacyCrop(in workspace: Workspace, source: ImagePageSource, pasteboard: NSPasteboard,
                                        library: MarkLibrary) throws {
        let reduced = try source.decodedImage()
        var settings = MarkImageAdjustments(image: reduced)
        settings.sourceLongestSide = nil
        settings.crop = CGRect(x: 0, y: 0, width: reduced.width / 2, height: reduced.height)
        guard let cleaned = settings.render(reduced) else { throw Failure(message: "Could not render a legacy crop.") }
        let mark = PDFMark(image: cleaned, label: "Stamp", widthMM: 29, opacity: 1, center: CGPoint(x: 0.5, y: 0.5))
        try library.save(mark, name: "Legacy fixture", original: (source.bytes, settings))
        workspace.markLibrary = library
        try drive("reopen a legacy crop", steps: [
            selectSavedAsset,
            { controls in
                guard let width = controls.field("Crop Width") else { return false }
                try require(width.integerValue == cleaned.width, "Reopening an old mark changed the stored crop.")
                return controls.click("Reset Crop")
            },
            { controls in
                guard let width = controls.field("Crop Width") else { return false }
                try require(width.integerValue == reduced.width, "An old mark reopened on the wrong source pixel scale.")
                return controls.click("Cancel")
            },
        ]) { workspace.openMarksStudio(pasteboard: pasteboard) }
    }

    private static func replaceStudioSource(in workspace: Workspace, tab: ReaderTab, library: MarkLibrary, saved: SavedMark,
                                            original: ImagePageSource, image: CGImage, pasteboard: NSPasteboard,
                                            path: URL, fromClipboard: Bool) throws {
        guard let replacement = image.cropping(to: CGRect(x: 0, y: 0, width: image.width / 2, height: image.height)),
              let bytes = NSBitmapImageRep(cgImage: replacement).representation(using: .png, properties: [:]) else {
            throw Failure(message: "Could not create the replacement mark image.")
        }
        try bytes.write(to: path)
        pasteboard.clearContents()
        try require(pasteboard.setString("No image yet", forType: .string), "Could not set the invalid clipboard fixture.")
        try drive("replace the active source", steps: [
            selectSavedAsset,
            { controls in
                guard controls.field("Mark name") != nil else { return false }
                return controls.click("Paste Image")
            },
            { controls in
                guard let name = controls.field("Mark name") else { return false }
                try require(name.stringValue == saved.name && controls.button("Save Default Size") != nil,
                            "An invalid paste discarded the saved asset currently in the editor.")
                if fromClipboard {
                    pasteboard.clearContents()
                    try require(pasteboard.setData(bytes, forType: .png), "Could not set the replacement clipboard image.")
                }
                return controls.click(fromClipboard ? "Paste Image" : "Import Image…")
            },
            { controls in
                guard let name = controls.field("Mark name"), let width = controls.field("Crop Width") else { return false }
                try require(width.integerValue == replacement.width && name.stringValue.isEmpty
                            && controls.button("Save Default Size") == nil,
                            "Replacing the source did not reset the crop and detach the old asset.")
                pasteboard.clearContents()
                pasteboard.setString("Changed after replacing the source", forType: .string)
                try Data("changed after replacing the source".utf8).write(to: path, options: .atomic)
                name.stringValue = "Replacement fixture"
                return true
            },
            { $0.click("Save New Asset") },
            { $0.click("Place on PDF…") },
        ]) { workspace.openMarksStudio(pasteboard: pasteboard, selectImage: { path }) }
        let entries = try library.entries(strict: true)
        guard entries.count == 2, let added = entries.first(where: { $0.name == "Replacement fixture" }) else {
            throw Failure(message: "Expected the original and the replacement to be separate saved assets.")
        }
        try require(try library.original(for: added)?.bytes == bytes
                    && library.original(for: saved)?.bytes == original.bytes,
                    "Replacing the source changed the saved asset or lost the replacement bytes.")
        let priorMarks = tab.marks.count
        try require(tab.view.hasPendingMarkPlacement && added.lastUsed == nil, "Arming a new mark counted library use.")
        guard let page = tab.opened.document.page(at: 0) else { throw Failure(message: "Missing the placement page.") }
        workspace.window.displayIfNeeded()
        let box = page.bounds(for: .cropBox)
        let point = tab.view.convert(CGPoint(x: box.midX, y: box.midY), from: page)
        guard let click = NSEvent.mouseEvent(with: .leftMouseDown, location: tab.view.convert(point, to: nil), modifierFlags: [],
                                            timestamp: 0, windowNumber: workspace.window.windowNumber, context: nil,
                                            eventNumber: 0, clickCount: 1, pressure: 1) else {
            throw Failure(message: "Could not click the placement page.")
        }
        workspace.window.sendEvent(click)
        let used = try library.entries(strict: true).first { $0.id == added.id }
        try require(tab.marks.count == priorMarks + 1 && tab.marks.last?.placement.mark.image.width == replacement.width
                    && used?.lastUsed != nil, "Placement did not use the asset saved in the same editor session.")
        print("studio smoke: invalid paste retained edits and replacing the source saved the captured bytes")
        print("studio smoke: newly saved mark placed on the PDF and recorded library use")
    }

    private static func selectSavedAsset(_ controls: Controls) throws -> Bool {
        guard let picker = controls.view("Saved mark") as? NSPopUpButton,
              let open = controls.button("Edit Saved Mark…") else { return false }
        try require(picker.titleOfSelectedItem == "Choose a saved mark", "Saved mark picker skipped the selection prompt.")
        picker.selectItem(at: 1)
        open.performClick(nil)
        return true
    }

    private static func loadOnlyMark(in library: MarkLibrary) throws -> SavedMark {
        let entries = try library.entries(strict: true)
        guard entries.count == 1, let entry = entries.first else {
            throw Failure(message: "Expected exactly one saved smoke asset.")
        }
        return entry
    }

    private static func makeSample(at output: URL) throws {
        var box = CGRect(x: 0, y: 0, width: 612, height: 792)
        guard let pdf = CGContext(output as CFURL, mediaBox: &box, nil) else {
            throw Failure(message: "Could not create the placement sample.")
        }
        pdf.beginPDFPage(nil)
        pdf.setFillColor(NSColor.black.cgColor)
        pdf.fill(CGRect(x: 70, y: 70, width: 130, height: 1))
        pdf.endPDFPage()
        pdf.closePDF()
    }

    private static func crop(_ preview: NSView, image: CGImage, in window: NSWindow) throws {
        let size = preview.bounds.size
        let scale = min(size.width / CGFloat(image.width), size.height / CGFloat(image.height))
        let fitted = CGSize(width: scale * CGFloat(image.width), height: scale * CGFloat(image.height))
        let left = (size.width - fitted.width) / 2
        let top = (size.height - fitted.height) / 2
        let first = CGPoint(x: left + 0.18 * fitted.width, y: top + 0.12 * fitted.height)
        let last = CGPoint(x: left + 0.82 * fitted.width, y: top + 0.87 * fitted.height)
        for (type, point) in [(NSEvent.EventType.leftMouseDown, first), (.leftMouseDragged, last), (.leftMouseUp, last)] {
            guard let event = NSEvent.mouseEvent(with: type, location: preview.convert(point, to: nil), modifierFlags: [],
                                                timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                                eventNumber: 0, clickCount: 1, pressure: 1) else {
                throw Failure(message: "AppKit could not create the crop gesture.")
            }
            switch type {
            case .leftMouseDown: preview.mouseDown(with: event)
            case .leftMouseDragged: preview.mouseDragged(with: event)
            default: preview.mouseUp(with: event)
            }
        }
    }

    private static func sendEscape(to window: NSWindow) throws {
        guard let escape = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                            timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                            characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
                                            isARepeat: false, keyCode: 53) else {
            throw Failure(message: "AppKit could not create the Escape event.")
        }
        window.sendEvent(escape)
    }

    private struct Controls {
        let root: NSView
        let window: NSWindow
        let descendants: [NSView]

        init(root: NSView, window: NSWindow) {
            func views(in view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views(in:)) }
            self.root = root
            self.window = window
            descendants = views(in: root)
        }

        func button(_ title: String) -> NSButton? {
            descendants.compactMap { $0 as? NSButton }.first { $0.title == title && $0.isEnabled }
        }

        func view(_ label: String) -> NSView? { descendants.first { $0.accessibilityLabel() == label } }
        func field(_ label: String) -> NSTextField? { view(label) as? NSTextField }

        func click(_ title: String) -> Bool {
            guard let button = button(title) else { return false }
            button.performClick(nil)
            return true
        }
    }

    private static func drive(_ label: String, steps: [(Controls) throws -> Bool], run: () -> Void) throws {
        let end = ProcessInfo.processInfo.systemUptime + 6
        var step = 0
        var failure: Error?
        let timer = Timer(timeInterval: 0.06, repeats: true) { timer in
            MainActor.assumeIsolated {
                guard let window = NSApp.modalWindow, let root = window.contentView else { return }
                do {
                    if ProcessInfo.processInfo.systemUptime >= end {
                        let fields = Controls(root: root, window: window).descendants.compactMap { ($0 as? NSTextField)?.stringValue }
                        throw Failure(message: "Studio smoke timed out during \(label), step \(step + 1). Fields: \(fields).")
                    }
                    if step < steps.count, try steps[step](Controls(root: root, window: window)) { step += 1 }
                } catch {
                    failure = error
                    timer.invalidate()
                    NSApp.stopModal(withCode: .alertSecondButtonReturn)
                }
            }
        }
        RunLoop.main.add(timer, forMode: .modalPanel)
        defer { timer.invalidate() }
        run()
        if let failure { throw failure }
        try require(step == steps.count, "Studio smoke stopped during \(label), step \(step + 1).")
    }

    private static func require(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
        guard try condition() else { throw Failure(message: message) }
    }
}
