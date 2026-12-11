import AppKit

final class ReviewSidebar: NSStackView, NSTableViewDataSource, NSTableViewDelegate, NSTextViewDelegate {
    private let table = NSTableView()
    private let editorScroll = NSTextView.scrollableTextView()
    private var editor: NSTextView { editorScroll.documentView as! NSTextView }
    private let status = NSTextField(labelWithString: "")
    private let textUndo = UndoManager()
    private lazy var visibility = NSButton(checkboxWithTitle: "Show Remarks", target: self,
                                          action: #selector(toggleVisibility))
    private lazy var update = NSButton(title: "Update Text", target: self, action: #selector(updateText))
    private lazy var remove = NSButton(title: "Remove", target: self, action: #selector(removeRemark))
    private lazy var undo = NSButton(title: "Undo", target: self, action: #selector(undoEdit))
    private lazy var redo = NSButton(title: "Redo", target: self, action: #selector(redoEdit))
    private var remarks: [ReviewRevisions.RemarkLocation] = []
    private var scope: UUID?
    private var canEdit = false
    private var reloading = false

    var didSelectRemark: ((ReviewRevisions.RemarkLocation) -> Void)?
    var didEditRemark: ((ReviewRevisions.RemarkLocation, String?) -> Void)?
    var didToggleVisibility: ((Bool) -> Void)?
    var didStepHistory: ((Bool) -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        distribution = .fill
        orientation = .vertical
        alignment = .leading
        spacing = 6
        edgeInsets = NSEdgeInsets(top: 6, left: 8, bottom: 8, right: 8)

        table.addTableColumn(NSTableColumn(identifier: NSUserInterfaceItemIdentifier("Remark")))
        table.headerView = nil
        table.style = .sourceList
        table.dataSource = self
        table.delegate = self
        table.setAccessibilityLabel("Review remarks")
        let list = NSScrollView()
        list.documentView = table
        list.hasVerticalScroller = true
        list.heightAnchor.constraint(greaterThanOrEqualToConstant: 70).isActive = true
        list.setContentHuggingPriority(.defaultLow, for: .vertical)

        editor.setAccessibilityLabel("Review remark text")
        editor.isRichText = false
        editor.allowsUndo = true
        editor.delegate = self
        editor.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        editor.textContainerInset = NSSize(width: 4, height: 4)
        editorScroll.borderType = .bezelBorder
        editorScroll.heightAnchor.constraint(equalToConstant: 74).isActive = true
        status.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        status.textColor = .secondaryLabelColor

        update.controlSize = .small
        remove.controlSize = .small
        remove.setAccessibilityLabel("Remove review remark")
        undo.controlSize = .small
        redo.controlSize = .small
        undo.setAccessibilityLabel("Undo Review Edit")
        redo.setAccessibilityLabel("Redo Review Edit")
        let commands = NSStackView(views: [update, remove])
        commands.spacing = 4
        let history = NSStackView(views: [undo, redo])
        history.spacing = 4
        for view in [visibility, status, list, editorScroll, commands, history] {
            addArrangedSubview(view)
        }
        for view in [status, list, editorScroll] {
            view.widthAnchor.constraint(equalTo: widthAnchor, constant: -16).isActive = true
        }
        updateSelection()
        undo.isEnabled = false
        redo.isEnabled = false
    }

    required init?(coder: NSCoder) { nil }

    func clearSelection(in scope: UUID) {
        if self.scope == scope { table.deselectAll(nil) }
    }

    func show(_ review: ReviewRevisions?, in scope: UUID?, canEdit: Bool, isBusy: Bool) {
        let previous = self.scope == scope ? selectedRemark : nil
        let changedDocument = self.scope != scope
        self.scope = scope
        self.canEdit = canEdit && !isBusy
        visibility.state = review?.state.visible == true ? .on : .off
        visibility.isEnabled = review != nil && !isBusy
        undo.isEnabled = self.canEdit && review?.canUndo == true
        redo.isEnabled = self.canEdit && review?.canRedo == true
        let next = review?.visibleRemarks ?? []
        status.stringValue = review?.state.visible == false ? "Remarks hidden" : "No visible remarks"
        status.isHidden = !next.isEmpty
        let unchanged = remarks.elementsEqual(next) {
            $0.id == $1.id && $0.text == $1.text && $0.bounds == $1.bounds && $0.page === $1.page
        }
        if changedDocument || !unchanged {
            reloading = true
            remarks = next
            table.reloadData()
            if let previous, let row = remarks.firstIndex(where: { $0.id == previous.id }) {
                table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            } else {
                table.deselectAll(nil)
            }
            reloading = false
            if changedDocument || previous?.id != selectedRemark?.id || previous?.text != selectedRemark?.text {
                resetEditor()
            }
        }
        updateSelection()
    }

    private var selectedRemark: ReviewRevisions.RemarkLocation? {
        remarks.indices.contains(table.selectedRow) ? remarks[table.selectedRow] : nil
    }

    private func updateSelection() {
        let hasSelection = selectedRemark != nil
        editor.isSelectable = hasSelection
        editor.isEditable = hasSelection && canEdit
        update.isEnabled = editor.isEditable
        remove.isEnabled = editor.isEditable
    }

    func numberOfRows(in tableView: NSTableView) -> Int { remarks.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let remark = remarks[row]
        let summary = remark.text.split(whereSeparator: \.isNewline).first.map(String.init)
        let label = NSTextField(labelWithString: "Page \(remark.pageNumber) · \(summary ?? remark.kind.capitalized)")
        label.lineBreakMode = .byTruncatingTail
        label.toolTip = remark.text.isEmpty ? nil : remark.text
        return label
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !reloading else { return }
        resetEditor()
        updateSelection()
        if let selectedRemark { didSelectRemark?(selectedRemark) }
    }

    func undoManager(for view: NSTextView) -> UndoManager? { textUndo }

    private func resetEditor() {
        editor.string = selectedRemark?.text ?? ""
        textUndo.removeAllActions()
    }

    @objc private func undoEdit() { didStepHistory?(true) }
    @objc private func redoEdit() { didStepHistory?(false) }
    @objc private func toggleVisibility() { didToggleVisibility?(visibility.state == .on) }
    @objc private func updateText() {
        if let selectedRemark, canEdit { didEditRemark?(selectedRemark, editor.string) }
    }
    @objc private func removeRemark() {
        if let selectedRemark, canEdit { didEditRemark?(selectedRemark, nil) }
    }
}
