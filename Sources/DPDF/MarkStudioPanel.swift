import AppKit

final class MarkStudioPanel: NSObject, NSTextFieldDelegate {
    enum SourceAction {
        case importImage
        case pasteImage
    }

    private static let renderer = DispatchQueue(label: "si.idz.dpdf.macos.mark-studio", qos: .userInitiated)
    private var image: CGImage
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
    private var didPrepare: ((CGImage) -> Void)?

    init(image: CGImage, settings: MarkImageAdjustments) {
        self.image = image
        source = MarkStudioPreview(image: image)
        super.init()
        setAdjustments(settings)
        source.didSelect = { [weak self] crop in
            self?.setCrop(crop)
            self?.refresh()
        }
    }

    private func setAdjustments(_ settings: MarkImageAdjustments) {
        setCrop(settings.crop)
        angle.stringValue = String(settings.deskew)
        white.integerValue = settings.white
        black.integerValue = settings.black
        removePaper.state = settings.removeWhite ? .on : .off
    }

    func run() -> (MarkImageAdjustments, CGImage)? {
        let alert = makeAlert(title: "Crop and Clean Mark")
        applyButton = alert.addButton(withTitle: "Apply")
        alert.addButton(withTitle: "Cancel")
        refresh()
        defer { pending?.cancel() }
        return alert.runModal() == .alertFirstButtonReturn ? prepared : nil
    }

    func runAsset(saved: SavedMark?, canPlace: Bool,
                  replaceSource: (SourceAction) throws -> CGImage?,
                  save: (PDFMark, String, String, MarkImageAdjustments) throws -> SavedMark,
                  saveSize: (SavedMark, Double, Double?) throws -> Void) -> (PDFMark, SavedMark?)? {
        var currentAsset = saved
        let fields = MarkAssetFields(saved: saved, image: image)
        let alert = makeAlert(title: "Marks Studio", additional: fields.controls)
        let instructions = alert.informativeText
        func nextResponse() -> NSApplication.ModalResponse {
            .init(rawValue: NSApplication.ModalResponse.alertFirstButtonReturn.rawValue + alert.buttons.count)
        }
        applyButton = alert.addButton(withTitle: "Save New Asset")
        alert.addButton(withTitle: "Cancel")
        var placeResponse: NSApplication.ModalResponse?
        if canPlace {
            placeResponse = nextResponse()
            alert.addButton(withTitle: "Place on PDF…")
        }
        let saveSizeResponse = nextResponse()
        let saveSizeButton = alert.addButton(withTitle: "Save Default Size")
        saveSizeButton.isEnabled = saved != nil
        let importResponse = nextResponse()
        alert.addButton(withTitle: "Import Image…")
        let pasteResponse = nextResponse()
        alert.addButton(withTitle: "Paste Image")
        didPrepare = fields.setPreview
        refresh()
        defer {
            pending?.cancel()
            didPrepare = nil
        }
        while true {
            let response = alert.runModal()
            if response == .alertSecondButtonReturn || response.rawValue < 0 { return nil }
            if response == importResponse || response == pasteResponse {
                do {
                    if let replacement = try replaceSource(response == importResponse ? .importImage : .pasteImage) {
                        currentAsset = nil
                        saveSizeButton.isEnabled = false
                        image = replacement
                        source.image = replacement
                        result.image = nil
                        setAdjustments(MarkImageAdjustments(image: replacement))
                        fields.reset(saved: nil, image: replacement)
                        alert.informativeText = instructions
                        refresh()
                    }
                } catch {
                    alert.informativeText = error.localizedDescription
                }
                continue
            }
            guard let (settings, preview) = prepared, let mark = fields.mark(image: preview) else {
                alert.informativeText = fields.validationMessage
                continue
            }
            do {
                if response == .alertFirstButtonReturn {
                    let entry = try save(mark, fields.name.stringValue, fields.notes.stringValue, settings)
                    currentAsset = entry
                    saveSizeButton.isEnabled = true
                    alert.informativeText = "Saved \(entry.name) to the local library."
                    continue
                }
                if response == placeResponse { return (mark, currentAsset) }
                guard response == saveSizeResponse, let saved = currentAsset else { return nil }
                let savedSettings = saved.cleanup ?? MarkImageAdjustments(image: image)
                guard settings.hasSameCleanup(as: savedSettings) else {
                    alert.informativeText = "Save a new asset to keep the changed cleanup."
                    continue
                }
                try saveSize(saved, Double(mark.widthMM), mark.heightMM)
                alert.informativeText = "Default size saved."
            } catch {
                alert.informativeText = error.localizedDescription
            }
        }
    }

    private func makeAlert(title: String, additional: NSView? = nil) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = "Drag a crop on the original or enter pixel bounds. Positive deskew turns clockwise."
        let pictures = stack([
            stack([NSTextField(labelWithString: "Original"), source], vertical: true),
            stack([NSTextField(labelWithString: "Cleaned Preview"), result], vertical: true)
        ])
        let crop = zip(["X", "Y", "Width", "Height"], cropFields).map { field($0.0, $0.1, prefix: "Crop ") }
        let reset = NSButton(title: "Reset Crop", target: self, action: #selector(resetCrop))
        let cropControls = stack(crop + [reset])
        let cleanupControls = stack([field("Deskew (°)", angle), removePaper, field("White", white), field("Black", black)])
        let controls = stack([pictures, cropControls, cleanupControls, stack([paper, status])] + [additional].compactMap { $0 },
                             vertical: true)
        controls.frame.size = controls.fittingSize
        alert.accessoryView = controls
        return alert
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
                if let rendered { didPrepare?(rendered) }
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
              let whiteLevel = Int(white.stringValue), (1...255).contains(whiteLevel),
              let blackLevel = Int(black.stringValue), (0..<whiteLevel).contains(blackLevel) else { return nil }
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
            field.stringValue = String(Int(value))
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

private final class MarkAssetFields: NSObject, NSTextFieldDelegate {
    let name = NSTextField()
    let notes = NSTextField()
    let controls = NSStackView()
    private let kind = NSPopUpButton()
    private let width = NSTextField()
    private let height = NSTextField()
    private let opacity = NSTextField()
    private lazy var lock = NSButton(checkboxWithTitle: "Lock Aspect Ratio", target: self, action: #selector(syncSize))
    private var ratio: Double
    private var defaultWidthText: String?
    private weak var lastDimension: NSTextField?
    private var usesPortableLimits = true

    var validationMessage: String {
        let dimensions = usesPortableLimits ? "dimensions from 0.1 to 300 mm" : "positive dimensions"
        return "Wait for the cleaned preview and enter \(dimensions) and opacity from 0 to 100."
    }

    init(saved: SavedMark?, image: CGImage) {
        ratio = Double(image.height) / Double(image.width)
        super.init()
        kind.addItems(withTitles: SavedMark.kinds)
        kind.setAccessibilityLabel("Mark type")
        width.delegate = self
        height.delegate = self
        let identity = NSStackView(views: [labeled("Mark name", name, width: 140), kind,
                                          labeled("Mark notes", notes, width: 150)])
        let size = NSStackView(views: [labeled("Width (mm)", width, width: 52), labeled("Height (mm)", height, width: 52),
                                      lock, labeled("Opacity (%)", opacity, width: 52)])
        let layout = [identity, size]
        controls.orientation = .vertical
        controls.alignment = .leading
        controls.spacing = 6
        layout.forEach(controls.addArrangedSubview)
        reset(saved: saved, image: image)
    }

    func reset(saved: SavedMark?, image: CGImage) {
        ratio = Double(image.height) / Double(image.width)
        lastDimension = nil
        usesPortableLimits = saved.map {
            MarkAsset.supportsSize(width: $0.widthMM, height: $0.heightMM ?? $0.widthMM * ratio)
        } ?? true
        name.stringValue = saved?.name ?? ""
        notes.stringValue = saved?.notes ?? ""
        kind.selectItem(withTitle: saved?.kind ?? "Signature")
        defaultWidthText = saved == nil ? String(MarkAsset.defaultWidthMM(heightPerWidth: ratio)) : nil
        width.stringValue = saved.map { String($0.widthMM) } ?? defaultWidthText ?? ""
        height.stringValue = saved?.heightMM.map { String($0) } ?? ""
        opacity.stringValue = String((saved?.opacity ?? 1) * 100)
        lock.state = saved?.heightMM == nil ? .on : .off
        syncSize()
    }

    func controlTextDidChange(_ notification: Notification) {
        guard let field = notification.object as? NSTextField, field === width || field === height else { return }
        lastDimension = field
        defaultWidthText = nil
        syncSize()
    }

    func setPreview(_ image: CGImage) {
        ratio = Double(image.height) / Double(image.width)
        if width.stringValue == defaultWidthText {
            let value = String(MarkAsset.defaultWidthMM(heightPerWidth: ratio))
            defaultWidthText = value
            width.stringValue = value
        }
        syncSize()
    }

    @objc private func syncSize() {
        guard lock.state == .on else { return }
        let heightDrives = lastDimension === height
        guard let value = number(heightDrives ? height : width) else { return }
        let size = lockedSize(from: value, heightDrives: heightDrives)
        guard validSize(size) else { return }
        let other = heightDrives ? width : height
        other.stringValue = String(format: "%.4f", heightDrives ? size.width : size.height)
    }

    func mark(image: CGImage) -> PDFMark? {
        guard let enteredWidth = number(width), let enteredHeight = number(height), let opacity = number(opacity),
              (0...100).contains(opacity), let label = kind.titleOfSelectedItem else { return nil }
        let entered = CGSize(width: enteredWidth, height: enteredHeight)
        guard validSize(entered) else { return nil }
        let locked = lock.state == .on
        let heightDrives = lastDimension === height
        let size = locked ? lockedSize(from: heightDrives ? enteredHeight : enteredWidth, heightDrives: heightDrives) : entered
        guard validSize(size) else { return nil }
        return PDFMark(image: image, label: label, widthMM: size.width, heightMM: locked ? nil : size.height,
                       opacity: opacity / 100, center: CGPoint(x: 0.5, y: 0.5))
    }

    private func lockedSize(from value: Double, heightDrives: Bool) -> CGSize {
        heightDrives ? CGSize(width: value / ratio, height: value) : CGSize(width: value, height: value * ratio)
    }

    private func validSize(_ size: CGSize) -> Bool {
        if usesPortableLimits { return MarkAsset.supportsSize(width: size.width, height: size.height) }
        return size.width.isFinite && size.height.isFinite && size.width > 0 && size.height > 0
    }

    private func number(_ field: NSTextField) -> Double? {
        let decimal = Locale.current.decimalSeparator ?? "."
        let value = Double(field.stringValue.trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: decimal, with: "."))
        return value.flatMap { $0.isFinite ? $0 : nil }
    }

    private func labeled(_ title: String, _ field: NSTextField, width: CGFloat) -> NSStackView {
        field.setAccessibilityLabel(title)
        field.cell?.isScrollable = true
        field.widthAnchor.constraint(equalToConstant: width).isActive = true
        return NSStackView(views: [NSTextField(labelWithString: title), field])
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
