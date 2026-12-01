import AppKit

final class MarkStudioPanel: NSObject, NSTextFieldDelegate {
    private static let renderer = DispatchQueue(label: "si.idz.dpdf.macos.mark-studio", qos: .userInitiated)
    private let image: CGImage
    private let source: MarkStudioPreview
    private let result = MarkStudioPreview()
    private let cropFields = (0..<4).map { _ in NSTextField() }
    private let angle = NSTextField()
    private let white = NSTextField()
    private let black = NSTextField()
    private let status = NSTextField(labelWithString: "")
    private lazy var removePaper = NSButton(checkboxWithTitle: "Remove White Background",
                                            target: self, action: #selector(refresh))
    private lazy var paper = NSButton(checkboxWithTitle: "Paper Background",
                                      target: self, action: #selector(changeBackground))
    private var applyButton: NSButton?
    private var pending: DispatchWorkItem?
    private var generation = UUID()
    private var prepared: (MarkImageAdjustments, CGImage)?

    init(image: CGImage, settings: MarkImageAdjustments) {
        self.image = image
        source = MarkStudioPreview(image: image)
        super.init()
        setCrop(settings.crop)
        angle.stringValue = String(settings.deskew)
        white.integerValue = settings.white
        black.integerValue = settings.black
        removePaper.state = settings.removeWhite ? .on : .off
        source.didSelect = { [weak self] crop in
            self?.setCrop(crop)
            self?.refresh()
        }
    }

    func run() -> (MarkImageAdjustments, CGImage)? {
        let alert = NSAlert()
        alert.messageText = "Crop and Clean Mark"
        alert.informativeText = "Drag a crop on the original or enter pixel bounds. Positive deskew turns clockwise."
        let pictures = stack([
            stack([NSTextField(labelWithString: "Original"), source], vertical: true),
            stack([NSTextField(labelWithString: "Cleaned Preview"), result], vertical: true)
        ])
        let crop = zip(["X", "Y", "Width", "Height"], cropFields).map { field($0.0, $0.1, prefix: "Crop ") }
        let reset = NSButton(title: "Reset Crop", target: self, action: #selector(resetCrop))
        let cropControls = stack(crop + [reset])
        let cleanupControls = stack([field("Deskew (°)", angle), removePaper, field("White", white), field("Black", black)])
        let controls = stack([pictures, cropControls, cleanupControls, stack([paper, status])], vertical: true)
        controls.frame.size = controls.fittingSize
        alert.accessoryView = controls
        applyButton = alert.addButton(withTitle: "Apply")
        alert.addButton(withTitle: "Cancel")
        refresh()
        defer { pending?.cancel() }
        return alert.runModal() == .alertFirstButtonReturn ? prepared : nil
    }

    func controlTextDidChange(_ notification: Notification) {
        refresh()
    }

    @objc private func resetCrop() {
        setCrop(CGRect(x: 0, y: 0, width: image.width, height: image.height))
        refresh()
    }

    @objc private func changeBackground() {
        result.showPaper = paper.state == .on
    }

    @objc private func refresh() {
        pending?.cancel()
        let ticket = UUID()
        generation = ticket
        prepared = nil
        applyButton?.isEnabled = false
        let removeWhite = removePaper.state == .on
        white.isEnabled = removeWhite
        black.isEnabled = removeWhite
        guard let settings = readSettings(removeWhite: removeWhite) else {
            source.selection = nil
            result.image = nil
            status.stringValue = "Enter valid crop bounds, angle and levels."
            return
        }
        source.selection = settings.crop
        status.stringValue = "Preparing preview…"
        let image = self.image
        let work = DispatchWorkItem { [weak self] in
            let rendered = settings.render(image)
            DispatchQueue.main.async { [weak self] in
                guard let self, generation == ticket else { return }
                prepared = rendered.map { (settings, $0) }
                result.image = rendered
                applyButton?.isEnabled = rendered != nil
                status.stringValue = rendered.map { "\($0.width) × \($0.height) px" } ?? "Could not render the crop."
            }
        }
        pending = work
        Self.renderer.asyncAfter(deadline: .now() + .milliseconds(90), execute: work)
    }

    private func readSettings(removeWhite: Bool) -> MarkImageAdjustments? {
        let values = cropFields.compactMap { Int($0.stringValue.trimmingCharacters(in: .whitespaces)) }
        let decimal = Locale.current.decimalSeparator ?? "."
        let degrees = Double(angle.stringValue.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: decimal, with: "."))
        guard values.count == 4, values[0] >= 0, values[1] >= 0, values[2] > 0, values[3] > 0,
              values[0] <= image.width, values[1] <= image.height,
              values[2] <= image.width - values[0], values[3] <= image.height - values[1],
              let degrees, (-15...15).contains(degrees),
              let whiteLevel = Int(white.stringValue), (150...255).contains(whiteLevel),
              let blackLevel = Int(black.stringValue), (0...149).contains(blackLevel) else { return nil }
        var settings = MarkImageAdjustments(image: image)
        settings.crop = CGRect(x: values[0], y: values[1], width: values[2], height: values[3])
        settings.deskew = degrees
        settings.removeWhite = removeWhite
        settings.white = whiteLevel
        settings.black = blackLevel
        return settings
    }

    private func setCrop(_ crop: CGRect) {
        for (field, value) in zip(cropFields, [crop.minX, crop.minY, crop.width, crop.height]) {
            field.integerValue = Int(value)
        }
    }

    private func field(_ title: String, _ text: NSTextField, prefix: String = "") -> NSStackView {
        text.delegate = self
        text.setAccessibilityLabel(prefix + title)
        text.widthAnchor.constraint(equalToConstant: 55).isActive = true
        return stack([NSTextField(labelWithString: title), text])
    }

    private func stack(_ views: [NSView], vertical: Bool = false) -> NSStackView {
        let stack = NSStackView(views: views)
        stack.orientation = vertical ? .vertical : .horizontal
        stack.alignment = vertical ? .leading : .centerY
        stack.spacing = vertical ? 9 : 8
        return stack
    }
}

private final class MarkStudioPreview: NSView {
    var image: CGImage? {
        didSet { displayImage = image.map { NSImage(cgImage: $0, size: .zero) }; needsDisplay = true }
    }
    var selection: CGRect? { didSet { needsDisplay = true } }
    var showPaper = false { didSet { needsDisplay = true } }
    var didSelect: ((CGRect) -> Void)?
    private var dragStart: CGPoint?
    private var displayImage: NSImage?

    init(image: CGImage? = nil) {
        self.image = image
        displayImage = image.map { NSImage(cgImage: $0, size: .zero) }
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel(image == nil ? "Cleaned image preview" : "Original image crop preview")
    }

    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: 290, height: 190) }

    override func draw(_ dirtyRect: NSRect) {
        (showPaper ? NSColor(srgbRed: 0.84, green: 0.88, blue: 0.92, alpha: 1) : .white).setFill()
        bounds.fill()
        guard let displayImage, let image else { return }
        let target = imageRect(image)
        displayImage.draw(in: target, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        if let selection {
            let scale = target.width / CGFloat(image.width)
            let area = CGRect(x: target.minX + selection.minX * scale, y: target.minY + selection.minY * scale,
                              width: selection.width * scale, height: selection.height * scale)
            NSColor.systemBlue.setStroke()
            NSBezierPath(rect: area.insetBy(dx: 0.5, dy: 0.5)).stroke()
        }
    }

    override func mouseDown(with event: NSEvent) {
        guard didSelect != nil, let image else { return }
        window?.makeFirstResponder(nil)
        let point = convert(event.locationInWindow, from: nil)
        if imageRect(image).contains(point) { dragStart = point }
    }

    override func mouseDragged(with event: NSEvent) {
        if let crop = crop(for: event) { selection = crop }
    }

    override func mouseUp(with event: NSEvent) {
        defer { dragStart = nil }
        if let crop = crop(for: event) { didSelect?(crop) }
    }

    private func crop(for event: NSEvent) -> CGRect? {
        guard let start = dragStart, let image else { return nil }
        let end = convert(event.locationInWindow, from: nil)
        let target = imageRect(image)
        let scale = target.width / CGFloat(image.width)
        guard scale > 0, start != end else { return nil }
        let x = (min(start.x, end.x) - target.minX) / scale
        let y = (min(start.y, end.y) - target.minY) / scale
        let rect = CGRect(x: x, y: y, width: abs(end.x - start.x) / scale, height: abs(end.y - start.y) / scale)
        let crop = rect.integral.intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return crop.isEmpty ? nil : crop
    }

    private func imageRect(_ image: CGImage) -> CGRect {
        let scale = min(bounds.width / CGFloat(image.width), bounds.height / CGFloat(image.height))
        let width = CGFloat(image.width) * scale
        let height = CGFloat(image.height) * scale
        return CGRect(x: (bounds.width - width) / 2, y: (bounds.height - height) / 2, width: width, height: height)
    }
}
