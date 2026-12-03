import AppKit

final class TabStrip: NSScrollView {
    private let tabList = NSView()
    private weak var selectedGroup: NSView?
    private weak var selectedTab: ReaderTab?
    private var viewportWidth: CGFloat = 0

    init() {
        super.init(frame: .zero)
        drawsBackground = false
        hasHorizontalScroller = true
        autohidesScrollers = true
        horizontalScrollElasticity = .none
        documentView = tabList
        heightAnchor.constraint(equalToConstant: 39).isActive = true
        setAccessibilityLabel("Open PDFs")
    }

    required init?(coder: NSCoder) { nil }

    func update(_ tabs: [ReaderTab], active: ReaderTab?, select: @escaping (ReaderTab) -> Void,
                close: @escaping (ReaderTab) -> Void) {
        let previousOrigin = contentView.bounds.origin
        let selectionChanged = selectedTab !== active
        selectedTab = active
        tabList.subviews.forEach { $0.removeFromSuperview() }
        selectedGroup = nil
        var x: CGFloat = 12
        for tab in tabs {
            let title = tab.opened.url.lastPathComponent
            let tabButton = TabButton(title: tab.marks.isEmpty ? title : title + " •") { select(tab) }
            tabButton.bezelStyle = tab === active ? .rounded : .recessed
            tabButton.lineBreakMode = .byTruncatingMiddle
            tabButton.toolTip = tab.opened.url.path
            if !tab.marks.isEmpty {
                tabButton.setAccessibilityLabel(title + ", unsaved marks")
            }
            if tab === active { tabButton.setAccessibilityValue("Selected") }

            let closeButton = TabButton(title: "×") { close(tab) }
            closeButton.bezelStyle = .recessed
            closeButton.toolTip = "Close \(title)"
            closeButton.setAccessibilityLabel(closeButton.toolTip)
            let tabSize = tabButton.intrinsicContentSize
            let closeSize = closeButton.intrinsicContentSize
            let tabWidth = min(172, tabSize.width)
            let height = max(tabSize.height, closeSize.height)
            let group = NSView(frame: NSRect(x: x, y: 0, width: tabWidth + 1 + closeSize.width, height: height))
            tabButton.frame = NSRect(x: 0, y: (height - tabSize.height) / 2, width: tabWidth, height: tabSize.height)
            closeButton.frame = NSRect(x: tabWidth + 1, y: (height - closeSize.height) / 2,
                                       width: closeSize.width, height: closeSize.height)
            group.addSubview(tabButton)
            group.addSubview(closeButton)
            tabList.addSubview(group)
            if tab === active { selectedGroup = group }
            x = group.frame.maxX + 6
        }
        tabList.setFrameSize(NSSize(width: tabs.isEmpty ? 0 : x + 6, height: contentView.bounds.height))
        centerTabButtons()
        positionTabs(from: previousOrigin, revealSelection: selectionChanged)
    }

    override func tile() {
        super.tile()
        let height = contentView.bounds.height
        if tabList.frame.height != height {
            tabList.setFrameSize(NSSize(width: tabList.frame.width, height: height))
            centerTabButtons()
        }
        let width = contentView.bounds.width
        let widthChanged = width != viewportWidth
        viewportWidth = width
        positionTabs(from: contentView.bounds.origin, revealSelection: widthChanged)
    }

    private func centerTabButtons() {
        for group in tabList.subviews {
            group.setFrameOrigin(NSPoint(x: group.frame.minX, y: (tabList.frame.height - group.frame.height) / 2))
        }
    }

    private func positionTabs(from origin: NSPoint, revealSelection: Bool) {
        var visible = contentView.bounds
        visible.origin.x = origin.x
        if revealSelection, let selectedGroup, visible.width > 0 {
            if selectedGroup.frame.minX < visible.minX { visible.origin.x = selectedGroup.frame.minX }
            if selectedGroup.frame.maxX > visible.maxX { visible.origin.x = selectedGroup.frame.maxX - visible.width }
        }
        let constrained = contentView.constrainBoundsRect(visible).origin
        if constrained != contentView.bounds.origin {
            contentView.scroll(to: constrained)
            reflectScrolledClipView(contentView)
        }
    }
}

private final class TabButton: NSButton {
    private let handler: () -> Void

    init(title: String, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(frame: .zero)
        self.title = title
        target = self
        action = #selector(activate)
        controlSize = .small
    }

    required init?(coder: NSCoder) { nil }

    @objc private func activate() { handler() }
}
