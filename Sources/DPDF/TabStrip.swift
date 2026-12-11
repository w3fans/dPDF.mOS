import AppKit

final class TabStrip: NSScrollView {
    private let tabList = NSView()
    private var groupsByTab: [ObjectIdentifier: TabGroup] = [:]
    private var selectTab: ((ReaderTab) -> Void)?
    private var closeTab: ((ReaderTab) -> Void)?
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
        selectTab = select
        closeTab = close
        let openTabs = Set(tabs.map(ObjectIdentifier.init))
        for id in groupsByTab.keys.filter({ !openTabs.contains($0) }) {
            groupsByTab.removeValue(forKey: id)?.removeFromSuperview()
        }
        selectedGroup = nil
        var x: CGFloat = 12
        let groups = tabs.map { tab -> TabGroup in
            let id = ObjectIdentifier(tab)
            let group: TabGroup
            if let existing = groupsByTab[id] {
                group = existing
            } else {
                group = TabGroup(tab: tab, select: { [weak self] in self?.selectTab?(tab) },
                                 close: { [weak self] in self?.closeTab?(tab) })
                groupsByTab[id] = group
                tabList.addSubview(group)
            }
            group.update(selected: tab === active, hasMarks: !tab.marks.isEmpty)
            if group.frame.minX != x { group.setFrameOrigin(NSPoint(x: x, y: group.frame.minY)) }
            if tab === active { selectedGroup = group }
            x = group.frame.maxX + 6
            return group
        }
        if !tabList.subviews.elementsEqual(groups, by: { $0 === $1 }) { tabList.subviews = groups }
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
            let y = (tabList.frame.height - group.frame.height) / 2
            if group.frame.minY != y { group.setFrameOrigin(NSPoint(x: group.frame.minX, y: y)) }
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

private final class TabGroup: NSView {
    private let title: String
    private let tabButton: TabButton
    private let closeButton: TabButton
    private var isSelected: Bool?
    private var showsMarks: Bool?

    init(tab: ReaderTab, select: @escaping () -> Void, close: @escaping () -> Void) {
        let title = tab.opened.url.lastPathComponent
        self.title = title
        tabButton = TabButton(title: title, handler: select)
        closeButton = TabButton(title: "×", handler: close)
        super.init(frame: .zero)
        tabButton.lineBreakMode = .byTruncatingMiddle
        tabButton.toolTip = tab.opened.url.path
        closeButton.bezelStyle = .recessed
        closeButton.toolTip = "Close \(title)"
        closeButton.setAccessibilityLabel(closeButton.toolTip)
        addSubview(tabButton)
        addSubview(closeButton)
    }

    required init?(coder: NSCoder) { nil }

    func update(selected: Bool, hasMarks: Bool) {
        guard isSelected != selected || showsMarks != hasMarks else { return }
        isSelected = selected
        showsMarks = hasMarks
        tabButton.bezelStyle = selected ? .rounded : .recessed
        tabButton.title = hasMarks ? title + " •" : title
        tabButton.setAccessibilityLabel(hasMarks ? title + ", unsaved marks" : nil)
        tabButton.setAccessibilityValue(selected ? "Selected" : nil)
        let tabSize = tabButton.intrinsicContentSize
        let closeSize = closeButton.intrinsicContentSize
        let tabWidth = min(172, tabSize.width)
        let height = max(tabSize.height, closeSize.height)
        setFrameSize(NSSize(width: tabWidth + 1 + closeSize.width, height: height))
        tabButton.frame = NSRect(x: 0, y: (height - tabSize.height) / 2, width: tabWidth, height: tabSize.height)
        closeButton.frame = NSRect(x: tabWidth + 1, y: (height - closeSize.height) / 2,
                                   width: closeSize.width, height: closeSize.height)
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
