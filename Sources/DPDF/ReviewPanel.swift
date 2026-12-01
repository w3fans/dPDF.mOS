import AppKit

enum ReviewPanel {
    enum RemarkEdit {
        case text(String)
        case remove
    }

    static func newRevisionLabel() -> String? {
        let label = NSTextField(frame: CGRect(x: 0, y: 0, width: 330, height: 24))
        label.placeholderString = "Optional label"
        label.setAccessibilityLabel("Revision label")
        let alert = NSAlert()
        alert.messageText = "New Review Revision"
        alert.informativeText = "Leave the label blank to use the next revision number."
        alert.accessoryView = label
        alert.window.initialFirstResponder = label
        alert.addButton(withTitle: "Create Revision")
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn ? label.stringValue : nil
    }

    static func newRemark(revision: String) -> (ReviewRevisions.Kind, String)? {
        let kinds = NSPopUpButton()
        kinds.addItems(withTitles: ["Note", "Highlight Area", "Underline Area"])
        kinds.setAccessibilityLabel("Remark type")
        let text = NSTextField()
        text.placeholderString = "Remark text"
        text.setAccessibilityLabel("Remark text")
        text.widthAnchor.constraint(equalToConstant: 330).isActive = true
        let revisionLabel = NSTextField(labelWithString: "Active revision: \(revision)")
        revisionLabel.lineBreakMode = .byTruncatingTail
        revisionLabel.toolTip = revision
        revisionLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 330).isActive = true
        let controls = NSStackView(views: [revisionLabel, kinds, text])
        controls.orientation = .vertical
        controls.alignment = .leading
        controls.spacing = 8
        controls.frame.size = controls.fittingSize
        let alert = NSAlert()
        alert.messageText = "Add Review Remark"
        alert.accessoryView = controls
        alert.window.initialFirstResponder = text
        alert.addButton(withTitle: "Place on Page")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        return (ReviewRevisions.Kind.allCases[kinds.indexOfSelectedItem], text.stringValue)
    }

    static func chooseRemark(in review: ReviewRevisions, editing: Bool = false) -> ReviewRevisions.RemarkLocation? {
        let remarks = review.visibleRemarks
        let alert = NSAlert()
        alert.messageText = editing ? "Edit Review Remark" : "Go to Review Remark"
        guard !remarks.isEmpty else {
            alert.informativeText = "The current review filter shows no remarks."
            alert.runModal()
            return nil
        }
        let labels = Dictionary(uniqueKeysWithValues: review.revisions.map { ($0.id, $0.label) })
        let picker = NSPopUpButton()
        picker.setAccessibilityLabel("Visible review remarks")
        for (index, remark) in remarks.enumerated() {
            let excerpt = remark.text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            let summary = excerpt.isEmpty ? remark.kind : String(excerpt.prefix(72))
            picker.addItem(withTitle: "\(index + 1). Page \(remark.pageNumber) · \(labels[remark.revision] ?? "") · \(summary)")
            picker.itemArray.last?.toolTip = remark.text
        }
        picker.frame.size = picker.fittingSize
        picker.frame.size.width = min(435, picker.frame.width)
        alert.accessoryView = picker
        alert.addButton(withTitle: editing ? "Edit Remark" : "Go to Remark")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn, remarks.indices.contains(picker.indexOfSelectedItem) else {
            return nil
        }
        return remarks[picker.indexOfSelectedItem]
    }

    static func editRemark(_ remark: ReviewRevisions.RemarkLocation) -> RemarkEdit? {
        let frame = CGRect(x: 0, y: 0, width: 360, height: 110)
        let scroll = NSScrollView(frame: frame)
        scroll.borderType = .bezelBorder
        scroll.hasVerticalScroller = true
        let text = NSTextView(frame: frame)
        text.isRichText = false
        text.autoresizingMask = .width
        text.string = remark.text
        text.font = .systemFont(ofSize: NSFont.systemFontSize)
        text.setAccessibilityLabel("Remark text")
        scroll.documentView = text

        let alert = NSAlert()
        alert.messageText = "Edit Review Remark"
        alert.informativeText = "Page \(remark.pageNumber)"
        alert.accessoryView = scroll
        alert.window.initialFirstResponder = text
        alert.addButton(withTitle: "Update Text")
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Remove Remark").hasDestructiveAction = true
        switch alert.runModal() {
        case .alertFirstButtonReturn: return .text(text.string)
        case .alertThirdButtonReturn: return .remove
        default: return nil
        }
    }

    static func run(_ review: ReviewRevisions) -> ReviewState? {
        let saved = review.state
        let visible = NSButton(checkboxWithTitle: "Show Review Remarks", target: nil, action: nil)
        visible.state = saved.visible ? .on : .off
        let active = NSPopUpButton()
        active.addItems(withTitles: review.revisions.map(\.label))
        active.selectItem(at: review.revisions.firstIndex { $0.id == saved.current } ?? 0)
        active.setAccessibilityLabel("Active review revision")
        let scope = NSPopUpButton()
        scope.addItems(withTitles: ["All Revisions", "Active Revision", "Selected Revisions"])
        scope.setAccessibilityLabel("Review revision filter")
        let selected: Set<Int>
        switch saved.filter {
        case .all:
            scope.selectItem(at: 0)
            selected = [saved.current]
        case .current:
            scope.selectItem(at: 1)
            selected = [saved.current]
        case .selected(let revisions):
            scope.selectItem(at: 2)
            selected = Set(revisions)
        }

        let checks = review.revisions.map { revision in
            let check = NSButton(checkboxWithTitle: revision.label, target: nil, action: nil)
            check.state = selected.contains(revision.id) ? .on : .off
            check.lineBreakMode = .byTruncatingTail
            return check
        }
        let list = NSStackView(views: checks)
        list.orientation = .vertical
        list.alignment = .leading
        list.spacing = 4
        list.edgeInsets = NSEdgeInsets(top: 6, left: 8, bottom: 6, right: 8)
        list.frame.size = CGSize(width: 350, height: list.fittingSize.height)
        let scroll = NSScrollView(frame: CGRect(x: 0, y: 0, width: 360, height: min(154, list.frame.height + 2)))
        scroll.hasVerticalScroller = list.frame.height > 154
        scroll.borderType = .bezelBorder
        scroll.documentView = list
        scroll.contentView.scroll(to: CGPoint(x: 0, y: max(0, list.frame.height - scroll.contentSize.height)))
        scroll.setAccessibilityLabel("Revisions for the selected filter")
        for control in [active, scope] {
            control.widthAnchor.constraint(lessThanOrEqualToConstant: 360).isActive = true
        }
        active.cell?.lineBreakMode = .byTruncatingTail
        for check in checks {
            check.widthAnchor.constraint(lessThanOrEqualToConstant: 328).isActive = true
            check.toolTip = check.title
        }
        let controls = NSStackView(views: [visible,
                                          NSTextField(labelWithString: "Active revision"), active,
                                          NSTextField(labelWithString: "Show remarks from"), scope, scroll])
        controls.orientation = .vertical
        controls.alignment = .leading
        controls.spacing = 7
        controls.frame.size = controls.fittingSize

        let alert = NSAlert()
        alert.messageText = "Review Revisions"
        alert.informativeText = "Choose which review remarks to show in this tab."
        alert.accessoryView = controls
        alert.addButton(withTitle: "Apply")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn,
              review.revisions.indices.contains(active.indexOfSelectedItem) else { return nil }

        let filter: ReviewFilter
        switch scope.indexOfSelectedItem {
        case 1: filter = .current
        case 2: filter = .selected(zip(review.revisions, checks).filter { $0.1.state == .on }.map { $0.0.id })
        default: filter = .all
        }
        return ReviewState(current: review.revisions[active.indexOfSelectedItem].id,
                           visible: visible.state == .on, filter: filter)
    }
}
