import AppKit
import PDFKit

final class PageReorderPanel: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    private static let dragType = NSPasteboard.PasteboardType("si.idz.dpdf.macos.page-order")
    private let document: PDFDocument
    private let originalOrder: [Int]
    private let thumbnails = NSCache<NSNumber, NSImage>()
    private let table = NSTableView()
    private let field = NSTextField()
    private let status = NSTextField(labelWithString: "")
    private(set) var order: [Int]

    init(document: PDFDocument) {
        self.document = document
        originalOrder = (0..<document.pageCount).map { $0 + 1 }
        order = originalOrder
        super.init()
        thumbnails.countLimit = 40
        table.dataSource = self
        table.delegate = self
        table.headerView = nil
        table.rowHeight = 104
        table.usesAlternatingRowBackgroundColors = true
        table.setAccessibilityLabel("Pages in output order")
        table.addTableColumn(NSTableColumn(identifier: NSUserInterfaceItemIdentifier("page")))
        table.registerForDraggedTypes([Self.dragType])
        table.setDraggingSourceOperationMask(.move, forLocal: true)
        field.stringValue = orderString
        field.setAccessibilityLabel("Typed page order")
        field.cell?.isScrollable = true
        field.target = self
        field.action = #selector(previewTypedOrder)
        status.textColor = .secondaryLabelColor
    }

    var orderString: String { order.map(String.init).joined(separator: ",") }

    func run(currentPage: Int, typedOrder: String?) -> String? {
        if let typedOrder {
            field.stringValue = typedOrder
            previewTypedOrder()
        }
        let scroll = NSScrollView(frame: CGRect(x: 0, y: 0, width: 400, height: 330))
        scroll.borderType = .bezelBorder
        scroll.hasVerticalScroller = true
        scroll.documentView = table
        scroll.widthAnchor.constraint(equalToConstant: 400).isActive = true
        scroll.heightAnchor.constraint(equalToConstant: 330).isActive = true
        table.tableColumns.first?.width = 377
        field.widthAnchor.constraint(equalToConstant: 400).isActive = true
        let buttons = NSStackView(views: [
            NSButton(title: "Move Up", target: self, action: #selector(moveUp)),
            NSButton(title: "Move Down", target: self, action: #selector(moveDown)),
            NSButton(title: "Reset Order", target: self, action: #selector(resetOrder)),
        ])
        buttons.spacing = 8
        let controls = NSStackView(views: [scroll, buttons, NSTextField(labelWithString: "Page order"), field, status])
        controls.orientation = .vertical
        controls.alignment = .leading
        controls.spacing = 6
        controls.frame.size = controls.fittingSize

        let alert = NSAlert()
        alert.messageText = "Reorder Pages"
        alert.informativeText = "Drag a page above or below another page. Press Return in the order field to preview a typed sequence."
        alert.accessoryView = controls
        alert.addButton(withTitle: "Continue")
        alert.addButton(withTitle: "Cancel")
        if let selection = order.firstIndex(of: currentPage) {
            alert.window.layoutIfNeeded()
            table.selectRowIndexes(IndexSet(integer: selection), byExtendingSelection: false)
            table.scrollRowToVisible(selection)
        }
        while alert.runModal() == .alertFirstButtonReturn {
            if applyTypedOrder() { return orderString }
        }
        return nil
    }

    func numberOfRows(in tableView: NSTableView) -> Int { order.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let pageNumber = order[row]
        let key = NSNumber(value: pageNumber)
        let thumb = NSImageView()
        thumb.imageScaling = .scaleProportionallyDown
        thumb.widthAnchor.constraint(equalToConstant: 90).isActive = true
        thumb.heightAnchor.constraint(equalToConstant: 88).isActive = true
        if let cached = thumbnails.object(forKey: key) {
            thumb.image = cached
        } else if let page = document.page(at: pageNumber - 1) {
            let image = page.thumbnail(of: CGSize(width: 90, height: 88), for: .cropBox)
            thumbnails.setObject(image, forKey: key)
            thumb.image = image
        }
        let label = NSTextField(labelWithString: "Output \(row + 1) · Original page \(pageNumber)")
        let contents = NSStackView(views: [thumb, label])
        contents.alignment = .centerY
        contents.spacing = 12
        contents.edgeInsets = NSEdgeInsets(top: 6, left: 10, bottom: 6, right: 10)
        return contents
    }

    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
        guard order.indices.contains(row) else { return nil }
        let item = NSPasteboardItem()
        item.setString(String(order[row]), forType: Self.dragType)
        return item
    }

    private func localPageNumber(_ info: NSDraggingInfo) -> Int? {
        guard info.draggingSource as? NSTableView === table,
              table.visibleRect.contains(table.convert(info.draggingLocation, from: nil)),
              let value = info.draggingPasteboard.string(forType: Self.dragType) else { return nil }
        return Int(value)
    }

    func tableView(_ tableView: NSTableView, validateDrop info: NSDraggingInfo, proposedRow row: Int,
                   proposedDropOperation operation: NSTableView.DropOperation) -> NSDragOperation {
        guard localPageNumber(info) != nil, (0...order.count).contains(row) else { return [] }
        var target = row
        if operation == .on, row < order.count {
            let point = table.convert(info.draggingLocation, from: nil)
            if point.y > table.rect(ofRow: row).midY { target += 1 }
        }
        table.setDropRow(target, dropOperation: .above)
        return .move
    }

    func tableView(_ tableView: NSTableView, acceptDrop info: NSDraggingInfo, row: Int,
                   dropOperation: NSTableView.DropOperation) -> Bool {
        guard dropOperation == .above, let page = localPageNumber(info) else { return false }
        return movePage(page, before: row)
    }

    @discardableResult
    func movePage(_ page: Int, before row: Int) -> Bool {
        guard (0...order.count).contains(row), let from = order.firstIndex(of: page) else { return false }
        let destination = row > from ? row - 1 : row
        if destination != from {
            order.remove(at: from)
            order.insert(page, at: destination)
            reload(selecting: destination)
        }
        return true
    }

    @objc private func moveUp() {
        let row = table.selectedRow
        if row > 0 { _ = movePage(order[row], before: row - 1) }
    }

    @objc private func moveDown() {
        let row = table.selectedRow
        if row >= 0 && row + 1 < order.count { _ = movePage(order[row], before: row + 2) }
    }

    @objc func resetOrder() {
        order = originalOrder
        reload()
    }

    @objc private func previewTypedOrder() { _ = applyTypedOrder() }

    @discardableResult
    func applyTypedOrder(_ text: String? = nil) -> Bool {
        do {
            order = try PageEdit.pageOrder(text ?? field.stringValue, count: originalOrder.count)
            reload()
            return true
        } catch {
            status.stringValue = error.localizedDescription
            return false
        }
    }

    private func reload(selecting row: Int? = nil) {
        field.stringValue = orderString
        status.stringValue = ""
        table.reloadData()
        if let row {
            table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            table.scrollRowToVisible(row)
        }
    }
}
