import AppKit
import PDFKit

final class MarkPlacementPanel: NSObject, NSTextFieldDelegate {
    private let image: CGImage
    private var adjustments: MarkImageAdjustments
    private var prepared: CGImage?
    private let page: PDFPage
    private let kind = NSPopUpButton()
    private let width = NSTextField(string: "40")
    private let height = NSTextField()
    private let opacity = NSTextField(string: "100")
    private let horizontal = NSTextField(string: "50")
    private let vertical = NSTextField(string: "50")
    private lazy var removePaper = NSButton(checkboxWithTitle: "Remove White Background",
                                            target: self, action: #selector(togglePaperRemoval))
    private lazy var lockAspect = NSButton(checkboxWithTitle: "Lock Aspect Ratio",
                                            target: self, action: #selector(toggleAspect))
    private let preview: MarkPagePreview
    private let saved: SavedMark?
    private let editing: PDFMark?
    private let widthStatus = NSTextField(labelWithString: "")
    private var defaultSizeAction: ((Double, Double?) throws -> Void)?

    init(image: CGImage, page: PDFPage, saved: SavedMark? = nil, original: CGImage? = nil,
         drafts: [PDFMark] = [], editing: PDFMark? = nil) {
        self.image = original ?? image
        adjustments = original.flatMap { _ in saved?.cleanup } ?? MarkImageAdjustments(image: original ?? image)
        prepared = image
        self.page = page
        self.saved = saved
        self.editing = editing
        let box = page.bounds(for: .cropBox)
        let size = page.rotation % 180 == 0 ? box.size : CGSize(width: box.height, height: box.width)
        let scale = min(390 / size.width, 340 / size.height)
        let previewSize = CGSize(width: size.width * scale, height: size.height * scale)
        preview = MarkPagePreview(page: page, size: previewSize, drafts: drafts)
        super.init()
        preview.didChoosePosition = { [weak self] in self?.setCenter($0) }
        preview.didResize = { [weak self] in self?.resize(from: $0, to: $1) }
    }

    func run(pageNumber: Int, saveToLibrary: ((PDFMark, MarkImageAdjustments) throws -> Bool)? = nil,
             saveDefaultSize: ((Double, Double?) throws -> Void)? = nil,
             addToDraft: ((PDFMark) throws -> Void)? = nil) -> PDFMark? {
        let alert = NSAlert()
        alert.messageText = "Place a Signature or Stamp"
        alert.informativeText = "Click or drag the mark on page \(pageNumber). Drag its corner to resize. Editing a PDF can invalidate existing digital signatures."
        kind.addItems(withTitles: SavedMark.kinds)
        kind.setAccessibilityLabel("Mark type")
        removePaper.state = adjustments.removeWhite ? .on : .off
        if let editing {
            alert.messageText = "Edit Draft Mark"
            kind.selectItem(withTitle: editing.label)
            opacity.stringValue = String(Double(editing.opacity * 100))
            horizontal.stringValue = String(Double(editing.center.x * 100))
            vertical.stringValue = String(Double((1 - editing.center.y) * 100))
        } else if let saved {
            kind.selectItem(withTitle: saved.kind)
            opacity.stringValue = String(saved.opacity * 100)
        }
        resetSize()
        let controls = NSStackView(views: [
            kind, NSButton(title: "Crop & Clean…", target: self, action: #selector(openStudio)),
            removePaper, row("Width (mm)", width), row("Height (mm)", height),
            lockAspect, NSButton(title: "Reset Size", target: self, action: #selector(resetSize)),
            row("Opacity (%)", opacity),
            row("Center from left (%)", horizontal), row("Center from top (%)", vertical)
        ])
        controls.orientation = .vertical
        controls.alignment = .leading
        controls.spacing = 8
        if let saveDefaultSize {
            defaultSizeAction = saveDefaultSize
            controls.addArrangedSubview(NSButton(title: "Save Default Size", target: self,
                                                  action: #selector(saveSize)))
            controls.addArrangedSubview(widthStatus)
        }
        defer { defaultSizeAction = nil }
        let layout = NSStackView(views: [preview, controls])
        layout.alignment = .top
        layout.spacing = 14
        layout.frame.size = layout.fittingSize
        alert.accessoryView = layout
        alert.addButton(withTitle: editing == nil ? "Save Marked Copy…" : "Apply Changes")
        alert.addButton(withTitle: "Cancel")
        if saveToLibrary != nil { alert.addButton(withTitle: "Save to Library…") }
        let draftResponse = addToDraft.map { _ in
            let response = NSApplication.ModalResponse(rawValue: NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
                                                        + alert.buttons.count)
            alert.addButton(withTitle: "Add to Draft")
            return response
        }
        refreshPreview()

        while true {
            let response = alert.runModal()
            guard response == .alertFirstButtonReturn || response == draftResponse ||
                    (response == .alertThirdButtonReturn && saveToLibrary != nil) else { return nil }
            if let mark = currentMark(), (try? mark.placement(on: page)) != nil {
                if response == .alertFirstButtonReturn { return mark }
                do {
                    if response == draftResponse, let addToDraft {
                        try addToDraft(mark)
                        return nil
                    }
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
            alert.informativeText = "Enter dimensions that fit, opacity from 1 to 100, and positions from 0 to 100."
        }
    }

    func controlTextDidChange(_ notification: Notification) {
        if lockAspect.state == .on, let field = notification.object as? NSTextField {
            if field === height, let value = decimalValue(height), value.isFinite, value > 0 {
                width.stringValue = String(value / imageRatio)
            } else if field === width {
                synchronizeHeight()
            }
        }
        refreshPreview()
    }

    @objc private func saveSize() {
        guard let size = dimensions() else {
            widthStatus.stringValue = "Enter positive dimensions."
            return
        }
        do {
            try defaultSizeAction?(size.width, size.height)
            widthStatus.stringValue = "Default size saved."
        } catch {
            let alert = NSAlert(error: error)
            alert.runModal()
        }
    }

    @objc private func toggleAspect() {
        if lockAspect.state == .on { synchronizeHeight() }
        refreshPreview()
    }

    @objc private func resetSize() {
        width.stringValue = String(editing.map { Double($0.widthMM) } ?? saved?.widthMM ?? 40)
        if let savedHeight = editing?.heightMM ?? saved?.heightMM {
            lockAspect.state = .off
            height.stringValue = String(savedHeight)
        } else {
            lockAspect.state = .on
            synchronizeHeight()
        }
        refreshPreview()
    }

    private var imageRatio: Double {
        let current = prepared ?? image
        return Double(current.height) / Double(current.width)
    }

    private func synchronizeHeight() {
        guard let value = decimalValue(width), value.isFinite, value > 0 else { return }
        height.stringValue = String(value * imageRatio)
    }

    private func setCenter(_ point: CGPoint) {
        horizontal.stringValue = String(format: "%.4f", point.x * 100)
        vertical.stringValue = String(format: "%.4f", (1 - point.y) * 100)
        refreshPreview()
    }

    private func resize(from rect: CGRect, to pointer: CGPoint) {
        let pageSize = PDFMark.pageSizeMM(on: page)
        let maximumWidth = (1 - rect.minX) * pageSize.width
        let maximumHeight = (1 - rect.minY) * pageSize.height
        let requestedWidth = (pointer.x - rect.minX) * pageSize.width
        let requestedHeight = (pointer.y - rect.minY) * pageSize.height
        let ratio = imageRatio
        let size: CGSize
        if lockAspect.state == .on {
            let projected = (requestedWidth + ratio * requestedHeight) / (1 + ratio * ratio)
            let maxWidth = min(maximumWidth, maximumHeight / ratio)
            let resizedWidth = min(max(0.1, projected), maxWidth)
            size = CGSize(width: resizedWidth, height: resizedWidth * ratio)
        } else {
            size = CGSize(width: min(max(0.1, requestedWidth), maximumWidth),
                          height: min(max(0.1, requestedHeight), maximumHeight))
        }
        width.stringValue = String(Double(size.width))
        height.stringValue = String(Double(size.height))
        setCenter(CGPoint(x: rect.minX + size.width / (2 * pageSize.width),
                          y: rect.minY + size.height / (2 * pageSize.height)))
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
                if lockAspect.state == .on { synchronizeHeight() }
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
        if lockAspect.state == .on { synchronizeHeight() }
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
        guard let prepared, let size = dimensions() else { return nil }
        let numbers = [opacity, horizontal, vertical].compactMap(decimalValue)
        guard numbers.count == 3 else { return nil }
        return PDFMark(image: prepared, label: kind.titleOfSelectedItem ?? "Mark", widthMM: size.width,
                       heightMM: size.height, opacity: numbers[0] / 100,
                       center: CGPoint(x: numbers[1] / 100, y: 1 - numbers[2] / 100))
    }

    private func dimensions() -> (width: Double, height: Double?)? {
        guard let w = decimalValue(width), w.isFinite, w > 0 else { return nil }
        if lockAspect.state == .on { return (w, nil) }
        guard let h = decimalValue(height), h.isFinite, h > 0 else { return nil }
        return (w, h)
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
    private enum Drag {
        case move(offset: CGPoint)
        case resize(rect: CGRect, offset: CGPoint)
    }

    private let size: CGSize
    private let thumbnail: NSImage
    private let drafts: [(CGRect, PDFMark)]
    private var drag: Drag?
    var didChoosePosition: ((CGPoint) -> Void)?
    var didResize: ((CGRect, CGPoint) -> Void)?
    var mark: (CGRect, PDFMark)? { didSet { needsDisplay = true } }

    init(page: PDFPage, size: CGSize, drafts: [PDFMark]) {
        self.size = size
        thumbnail = page.thumbnail(of: CGSize(width: size.width * 2, height: size.height * 2), for: .cropBox)
        self.drafts = drafts.compactMap { mark in (try? mark.placement(on: page)).map { ($0, mark) } }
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
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        for (rect, mark) in drafts { drawMark(mark, at: rect, in: context) }
        guard let (rect, mark) = mark else { return }
        drawMark(mark, at: rect, in: context)
        let frame = drawingRect(rect)
        NSColor.controlAccentColor.setStroke()
        NSBezierPath(rect: frame).stroke()
        NSColor.controlAccentColor.setFill()
        let corner = resizeCorner(of: rect)
        CGRect(x: corner.x - 3, y: corner.y - 3, width: 6, height: 6).fill()
    }

    private func drawingRect(_ rect: CGRect) -> CGRect {
        CGRect(x: rect.minX * bounds.width, y: rect.minY * bounds.height,
               width: rect.width * bounds.width, height: rect.height * bounds.height)
    }

    private func drawMark(_ mark: PDFMark, at rect: CGRect, in context: CGContext) {
        context.saveGState()
        context.setAlpha(mark.opacity)
        context.draw(mark.image, in: drawingRect(rect))
        context.restoreGState()
    }

    override func mouseDown(with event: NSEvent) {
        let location = convert(event.locationInWindow, from: nil)
        guard bounds.contains(location) else { return }
        window?.makeFirstResponder(nil)
        let point = normalized(location)
        if let (rect, _) = mark {
            let corner = resizeCorner(of: rect)
            if abs(location.x - corner.x) <= 8 && abs(location.y - corner.y) <= 8 {
                drag = .resize(rect: rect, offset: CGPoint(x: rect.maxX - point.x, y: rect.maxY - point.y))
                return
            }
            if rect.contains(point) {
                drag = .move(offset: CGPoint(x: rect.midX - point.x, y: rect.midY - point.y))
                return
            }
        }
        didChoosePosition?(point)
        drag = .move(offset: .zero)
    }

    override func mouseDragged(with event: NSEvent) {
        let point = normalized(convert(event.locationInWindow, from: nil))
        switch drag {
        case .move(let offset):
            didChoosePosition?(CGPoint(x: min(1, max(0, point.x + offset.x)),
                                       y: min(1, max(0, point.y + offset.y))))
        case .resize(let rect, let offset):
            didResize?(rect, CGPoint(x: point.x + offset.x, y: point.y + offset.y))
        case nil:
            break
        }
    }

    override func mouseUp(with event: NSEvent) {
        drag = nil
    }

    private func normalized(_ location: CGPoint) -> CGPoint {
        CGPoint(x: location.x / bounds.width, y: location.y / bounds.height)
    }

    private func resizeCorner(of rect: CGRect) -> CGPoint {
        CGPoint(x: min(bounds.width - 3, rect.maxX * bounds.width),
                y: min(bounds.height - 3, rect.maxY * bounds.height))
    }
}
