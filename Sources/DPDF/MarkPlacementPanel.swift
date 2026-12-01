import AppKit
import PDFKit

final class MarkPlacementPanel: NSObject, NSTextFieldDelegate {
    private let image: CGImage
    private var adjustments: MarkImageAdjustments
    private var prepared: CGImage?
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
    private let widthStatus = NSTextField(labelWithString: "")
    private var defaultWidthAction: ((Double) throws -> Void)?

    init(image: CGImage, page: PDFPage, saved: SavedMark? = nil, original: CGImage? = nil) {
        self.image = original ?? image
        adjustments = original.flatMap { _ in saved?.cleanup } ?? MarkImageAdjustments(image: original ?? image)
        prepared = image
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

    func run(pageNumber: Int, saveToLibrary: ((PDFMark, MarkImageAdjustments) throws -> Bool)? = nil,
             saveDefaultWidth: ((Double) throws -> Void)? = nil) -> PDFMark? {
        let alert = NSAlert()
        alert.messageText = "Place a Signature or Stamp"
        alert.informativeText = "Click the preview or enter a position on page \(pageNumber). Editing a PDF can invalidate its existing digital signatures."
        kind.addItems(withTitles: SavedMark.kinds)
        kind.setAccessibilityLabel("Mark type")
        removePaper.state = adjustments.removeWhite ? .on : .off
        if let saved {
            kind.selectItem(withTitle: saved.kind)
            width.stringValue = String(saved.widthMM)
            opacity.stringValue = String(saved.opacity * 100)
        }
        let controls = NSStackView(views: [
            kind, NSButton(title: "Crop & Clean…", target: self, action: #selector(openStudio)),
            removePaper, row("Width (mm)", width), row("Opacity (%)", opacity),
            row("Center from left (%)", horizontal), row("Center from top (%)", vertical)
        ])
        controls.orientation = .vertical
        controls.alignment = .leading
        controls.spacing = 8
        if let saveDefaultWidth {
            defaultWidthAction = saveDefaultWidth
            controls.addArrangedSubview(NSButton(title: "Save Default Width", target: self,
                                                  action: #selector(saveWidth)))
            controls.addArrangedSubview(widthStatus)
        }
        defer { defaultWidthAction = nil }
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
                    if try saveToLibrary?(mark, adjustments) == true {
                        alert.informativeText = "Saved to the marks library. Choose a position to save a marked PDF."
                    }
                } catch {
                    alert.informativeText = error.localizedDescription
                }
                continue
            }
            if prepared == nil {
                alert.informativeText = "Wait for the cleaned preview."
                continue
            }
            alert.informativeText = "Enter a width that fits, opacity from 1 to 100, and position percentages from 0 to 100."
        }
    }

    func controlTextDidChange(_ notification: Notification) {
        refreshPreview()
    }

    @objc private func saveWidth() {
        guard let value = decimalValue(width), value.isFinite, value > 0 else {
            widthStatus.stringValue = "Enter a positive width."
            return
        }
        do {
            try defaultWidthAction?(value)
            widthStatus.stringValue = "Default width saved."
        } catch {
            let alert = NSAlert(error: error)
            alert.runModal()
        }
    }

    @objc private func togglePaperRemoval() {
        let previous = adjustments
        let previousImage = prepared
        adjustments.removeWhite = removePaper.state == .on
        let settings = adjustments
        prepared = nil
        removePaper.isEnabled = false
        let image = self.image
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = settings.render(image)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                prepared = result ?? previousImage
                removePaper.isEnabled = true
                if result == nil {
                    adjustments = previous
                    removePaper.state = previous.removeWhite ? .on : .off
                }
                refreshPreview()
            }
        }
    }

    @objc private func openStudio() {
        guard removePaper.isEnabled,
              let (settings, result) = MarkStudioPanel(image: image, settings: adjustments).run() else { return }
        adjustments = settings
        prepared = result
        removePaper.state = settings.removeWhite ? .on : .off
        refreshPreview()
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
        guard let prepared else { return nil }
        let numbers = [width, opacity, horizontal, vertical].compactMap(decimalValue)
        guard numbers.count == 4 else { return nil }
        return PDFMark(image: prepared, label: kind.titleOfSelectedItem ?? "Mark", widthMM: numbers[0],
                       opacity: numbers[1] / 100, center: CGPoint(x: numbers[2] / 100, y: 1 - numbers[3] / 100))
    }

    private func decimalValue(_ field: NSTextField) -> Double? {
        let text = field.stringValue.trimmingCharacters(in: .whitespaces)
        return Double(text.replacingOccurrences(of: Locale.current.decimalSeparator ?? ".", with: "."))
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
