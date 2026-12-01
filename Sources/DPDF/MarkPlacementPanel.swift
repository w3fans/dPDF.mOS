import AppKit
import PDFKit

final class MarkPlacementPanel: NSObject, NSTextFieldDelegate {
    private let image: CGImage
    private var cleanedImage: CGImage?
    private let page: PDFPage
    private let kind = NSPopUpButton()
    private let width = NSTextField(string: "40")
    private let opacity = NSTextField(string: "100")
    private let horizontal = NSTextField(string: "50")
    private let vertical = NSTextField(string: "50")
    private lazy var removePaper = NSButton(checkboxWithTitle: "Remove White Background",
                                            target: self, action: #selector(togglePaperRemoval))
    private let preview: MarkPagePreview
    private let saved: SavedMark?

    init(image: CGImage, page: PDFPage, saved: SavedMark? = nil) {
        self.image = image
        self.page = page
        self.saved = saved
        let box = page.bounds(for: .cropBox)
        let size = page.rotation % 180 == 0 ? box.size : CGSize(width: box.height, height: box.width)
        let scale = min(390 / size.width, 340 / size.height)
        let previewSize = CGSize(width: size.width * scale, height: size.height * scale)
        preview = MarkPagePreview(page: page, size: previewSize)
        super.init()
        preview.didChoosePosition = { [weak self] point in
            guard let self else { return }
            horizontal.stringValue = String(Int((point.x * 100).rounded()))
            vertical.stringValue = String(Int(((1 - point.y) * 100).rounded()))
            refreshPreview()
        }
    }

    func run(pageNumber: Int, saveToLibrary: ((PDFMark) throws -> Bool)? = nil) -> PDFMark? {
        let alert = NSAlert()
        alert.messageText = "Place a Signature or Stamp"
        alert.informativeText = "Click the preview or enter a position on page \(pageNumber). Editing a PDF can invalidate its existing digital signatures."
        kind.addItems(withTitles: ["Signature", "Stamp"])
        kind.setAccessibilityLabel("Mark type")
        if let saved {
            kind.selectItem(withTitle: saved.kind)
            width.stringValue = String(saved.widthMM)
            opacity.stringValue = String(saved.opacity * 100)
        }
        let controls = NSStackView(views: [
            kind, removePaper, row("Width (mm)", width), row("Opacity (%)", opacity),
            row("Center from left (%)", horizontal), row("Center from top (%)", vertical)
        ])
        controls.orientation = .vertical
        controls.alignment = .leading
        controls.spacing = 8
        let layout = NSStackView(views: [preview, controls])
        layout.alignment = .top
        layout.spacing = 14
        layout.frame.size = layout.fittingSize
        alert.accessoryView = layout
        alert.addButton(withTitle: "Save Marked Copy…")
        alert.addButton(withTitle: "Cancel")
        if saveToLibrary != nil { alert.addButton(withTitle: "Save to Library…") }
        refreshPreview()

        while true {
            let response = alert.runModal()
            guard response == .alertFirstButtonReturn || response == .alertThirdButtonReturn else { return nil }
            if let mark = currentMark(), (try? mark.placement(on: page)) != nil {
                if response == .alertFirstButtonReturn { return mark }
                do {
                    if try saveToLibrary?(mark) == true {
                        alert.informativeText = "Saved to the marks library. Choose a position to save a marked PDF."
                    }
                } catch {
                    alert.informativeText = error.localizedDescription
                }
                continue
            }
            if removePaper.state == .on, cleanedImage == nil {
                alert.informativeText = "Removing the white background. Wait for the preview or turn off background removal."
                continue
            }
            alert.informativeText = "Enter a width that fits, opacity from 1 to 100, and position percentages from 0 to 100."
        }
    }

    func controlTextDidChange(_ notification: Notification) {
        refreshPreview()
    }

    @objc private func togglePaperRemoval() {
        guard removePaper.state == .on, cleanedImage == nil else {
            refreshPreview()
            return
        }
        removePaper.isEnabled = false
        let image = self.image
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = MarkImageCleanup.removeWhite(from: image)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                cleanedImage = result
                removePaper.isEnabled = true
                if result == nil { removePaper.state = .off }
                refreshPreview()
            }
        }
    }

    private func row(_ title: String, _ field: NSTextField) -> NSStackView {
        field.delegate = self
        field.setAccessibilityLabel(title)
        field.widthAnchor.constraint(equalToConstant: 55).isActive = true
        let row = NSStackView(views: [NSTextField(labelWithString: title), field])
        row.alignment = .firstBaseline
        return row
    }

    private func currentMark() -> PDFMark? {
        guard let workingImage = removePaper.state == .on ? cleanedImage : image else { return nil }
        let numbers = [width, opacity, horizontal, vertical].compactMap { field in
            let text = field.stringValue.trimmingCharacters(in: .whitespaces)
            let separator = Locale.current.decimalSeparator ?? "."
            return Double(text.replacingOccurrences(of: separator, with: "."))
        }
        guard numbers.count == 4 else { return nil }
        return PDFMark(image: workingImage, label: kind.titleOfSelectedItem ?? "Mark", widthMM: numbers[0],
                       opacity: numbers[1] / 100, center: CGPoint(x: numbers[2] / 100, y: 1 - numbers[3] / 100))
    }

    private func refreshPreview() {
        let mark = currentMark()
        preview.mark = mark.flatMap { mark in
            (try? mark.placement(on: page)).map { ($0, mark) }
        }
    }
}

private final class MarkPagePreview: NSView {
    private let size: CGSize
    private let thumbnail: NSImage
    var didChoosePosition: ((CGPoint) -> Void)?
    var mark: (CGRect, PDFMark)? { didSet { needsDisplay = true } }

    init(page: PDFPage, size: CGSize) {
        self.size = size
        thumbnail = page.thumbnail(of: CGSize(width: size.width * 2, height: size.height * 2), for: .cropBox)
        super.init(frame: CGRect(origin: .zero, size: size))
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel("Page preview")
    }

    required init?(coder: NSCoder) { nil }

    override var intrinsicContentSize: NSSize { size }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.white.setFill()
        bounds.fill()
        thumbnail.draw(in: bounds)
        guard let (rect, mark) = mark, let context = NSGraphicsContext.current?.cgContext else { return }
        context.saveGState()
        context.setAlpha(mark.opacity)
        context.draw(mark.image, in: CGRect(x: rect.minX * bounds.width, y: rect.minY * bounds.height,
                                            width: rect.width * bounds.width, height: rect.height * bounds.height))
        context.restoreGState()
    }

    override func mouseDown(with event: NSEvent) {
        let location = convert(event.locationInWindow, from: nil)
        guard bounds.contains(location) else { return }
        window?.makeFirstResponder(nil)
        didChoosePosition?(CGPoint(x: location.x / bounds.width, y: location.y / bounds.height))
    }
}
