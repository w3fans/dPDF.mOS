import AppKit

final class MarkEditBar: NSStackView, NSTextFieldDelegate {
    private let width = NSTextField()
    private let height = NSTextField()
    private let opacity = NSTextField()
    private let feedback = NSTextField(labelWithString: "")
    private let recovery = NSTextField(labelWithString: "")
    private let fields = NSStackView()
    private lazy var lock = NSButton(checkboxWithTitle: "Lock Ratio", target: self, action: #selector(toggleLock))
    private lazy var apply = makeButton("Apply", #selector(applyValues))
    private lazy var reset = makeButton("Reset Size", #selector(resetSize))
    private lazy var remove = makeButton("Remove", #selector(removeMark))
    private lazy var undo = makeButton("Undo", #selector(undoMark))
    private lazy var redo = makeButton("Redo", #selector(redoMark))
    private var draft: DraftMark?
    private weak var lastDimension: NSTextField?

    var didApply: ((CGSize, Double, Bool) throws -> Void)?
    var didRemove: (() -> Void)?
    var didUndo: (() -> Void)?
    var didRedo: (() -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        orientation = .vertical
        alignment = .leading
        spacing = 4
        edgeInsets = NSEdgeInsets(top: 4, left: 12, bottom: 4, right: 12)
        setAccessibilityLabel("Draft mark controls")
        lock.controlSize = .small
        let dimensions: [NSView] = [
            dimension("Width", label: "Draft mark width in millimetres", field: width, suffix: "mm"),
            dimension("Height", label: "Draft mark height in millimetres", field: height, suffix: "mm"),
            dimension("Opacity", label: "Draft mark opacity percentage", field: opacity, suffix: "%"),
            lock
        ]
        let commands = NSStackView(views: [apply, reset, remove, undo, redo])
        commands.spacing = 6
        let sizes = NSStackView(views: dimensions)
        sizes.spacing = 6
        fields.orientation = .vertical
        fields.alignment = .leading
        fields.spacing = 3
        fields.addArrangedSubview(sizes)
        fields.addArrangedSubview(commands)
        addArrangedSubview(fields)
        recovery.setAccessibilityLabel("Draft recovery status")
        for label in [recovery, feedback] {
            label.textColor = .secondaryLabelColor
            label.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            label.lineBreakMode = .byTruncatingTail
            label.isHidden = true
            addArrangedSubview(label)
            label.widthAnchor.constraint(equalTo: widthAnchor, constant: -24).isActive = true
        }
    }

    required init?(coder: NSCoder) { nil }

    func show(_ next: DraftMark?, hasMarks: Bool, canUndo: Bool, canRedo: Bool, isBusy: Bool,
              hasDraft: Bool, recoveryEnabled: Bool, recoveryState: DraftRecovery.CheckpointState?) {
        let old = draft?.placement.mark
        let mark = next?.placement.mark
        let changed = next?.id != draft?.id || mark?.sizeMM != old?.sizeMM
            || mark?.opacity != old?.opacity || mark?.isAspectLocked != old?.isAspectLocked
        draft = next
        fields.isHidden = !hasMarks && !canUndo && !canRedo
        isHidden = fields.isHidden && !hasDraft
        recovery.isHidden = !hasDraft
        updateRecovery(enabled: recoveryEnabled, state: recoveryState)
        let canEdit = next != nil && !isBusy
        let editingControls: [NSControl] = [width, height, opacity, lock, apply, reset, remove]
        editingControls.forEach { $0.isEnabled = canEdit }
        undo.isEnabled = canUndo && !isBusy
        redo.isEnabled = canRedo && !isBusy
        if changed { loadFields() }
    }

    private func updateRecovery(enabled: Bool, state: DraftRecovery.CheckpointState?) {
        recovery.toolTip = nil
        guard enabled else {
            recovery.stringValue = "Recovery off"
            recovery.setAccessibilityHelp(nil)
            return
        }
        switch state {
        case .pending: recovery.stringValue = "Recovery pending"
        case .saved: recovery.stringValue = "Recovery saved"
        case .retrying(let message):
            recovery.stringValue = "Recovery retrying"
            recovery.toolTip = message
        case .failed(let message):
            recovery.stringValue = "Recovery failed"
            recovery.toolTip = message
        case nil: recovery.stringValue = "Recovery not saved"
        }
        recovery.setAccessibilityHelp(recovery.toolTip)
    }

    private func loadFields() {
        let mark = draft?.placement.mark
        width.stringValue = mark.map { formatted($0.sizeMM.width) } ?? ""
        height.stringValue = mark.map { formatted($0.sizeMM.height) } ?? ""
        opacity.stringValue = mark.map { formatted($0.opacity * 100) } ?? ""
        lock.state = mark?.isAspectLocked == true ? .on : .off
        lastDimension = nil
        feedback.isHidden = true
    }

    private func dimension(_ title: String, label: String, field: NSTextField, suffix: String) -> NSStackView {
        field.setAccessibilityLabel(label)
        field.controlSize = .small
        field.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        field.alignment = .right
        field.delegate = self
        field.target = self
        field.action = #selector(applyValues)
        field.widthAnchor.constraint(equalToConstant: 46).isActive = true
        let unit = NSTextField(labelWithString: suffix)
        let name = NSTextField(labelWithString: title)
        for label in [name, unit] { label.font = .systemFont(ofSize: NSFont.smallSystemFontSize) }
        let row = NSStackView(views: [name, field, unit])
        row.spacing = 3
        return row
    }

    private func makeButton(_ title: String, _ action: Selector) -> NSButton {
        let button = NSButton(title: title, target: self, action: action)
        button.controlSize = .small
        return button
    }

    func controlTextDidChange(_ notification: Notification) {
        guard let field = notification.object as? NSTextField, field === width || field === height else { return }
        lastDimension = field
        if lock.state == .on { synchronize(from: field) }
    }

    @objc private func toggleLock() {
        if lock.state == .on { synchronize(from: lastDimension ?? width) }
    }

    private func synchronize(from field: NSTextField) {
        guard let size = draft?.placement.mark.sizeMM, let value = read(field), value > 0 else { return }
        let ratio = size.height / size.width
        let other = field === height ? width : height
        other.stringValue = formatted(field === height ? value / ratio : value * ratio)
    }

    @objc private func applyValues() { commit(reset: false) }
    @objc private func resetSize() { commit(reset: true) }
    @objc private func removeMark() { didRemove?() }
    @objc private func undoMark() { didUndo?() }
    @objc private func redoMark() { didRedo?() }

    private func commit(reset: Bool) {
        guard let mark = draft?.placement.mark, let didApply else { return }
        guard let alpha = read(opacity), (0...100).contains(alpha) else {
            showError("Enter opacity from 0 to 100 percent.")
            return
        }
        let locked = lock.state == .on
        let size: CGSize
        if reset {
            size = mark.defaultSizeMM ?? mark.sizeMM
        } else {
            guard var w = read(width), var h = read(height), w > 0, h > 0 else {
                showError("Enter positive dimensions in millimetres.")
                return
            }
            if locked {
                let usesSharedLimits = MarkAsset.supportsSize(width: mark.sizeMM.width, height: mark.sizeMM.height)
                guard !usesSharedLimits || MarkAsset.supportsSize(width: w, height: h) else {
                    showError(MarkLibraryError.invalidSize.localizedDescription)
                    return
                }
                let ratio = mark.sizeMM.height / mark.sizeMM.width
                if lastDimension === height { w = h / ratio } else { h = w * ratio }
                guard w.isFinite, h.isFinite, w > 0, h > 0,
                      !usesSharedLimits || MarkAsset.supportsSize(width: w, height: h) else {
                    showError(MarkLibraryError.invalidSize.localizedDescription)
                    return
                }
            }
            size = CGSize(width: w, height: h)
        }
        do {
            try didApply(size, alpha / 100, locked)
            loadFields()
        } catch {
            showError(error.localizedDescription)
        }
    }

    private func showError(_ message: String) {
        feedback.stringValue = message
        feedback.isHidden = false
    }

    private func read(_ field: NSTextField) -> Double? {
        let text = field.stringValue.trimmingCharacters(in: .whitespaces)
        return Double(text.replacingOccurrences(of: Locale.current.decimalSeparator ?? ".", with: "."))
            .flatMap { $0.isFinite ? $0 : nil }
    }

    private func formatted(_ value: Double) -> String {
        value.formatted(.number.grouping(.never).precision(.fractionLength(0...6)))
    }
}
