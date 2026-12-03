import AppKit
import PDFKit

extension ReaderUISmoke {
    static func verifyTabs(tab first: ReaderTab, workspace: Workspace, directory: URL, snapshot: URL?) throws {
        let source = first.opened
        let originalSize = workspace.window.frame.size
        let strip = workspace.tabStrip
        for index in 2...12 {
            let url = directory.appendingPathComponent("Tab \(index) — reader fixture.pdf")
            try source.snapshot.write(to: url)
            try workspace.addTab(OpenedPDF(url: url))
        }
        guard let last = workspace.tabs.last else { throw Failure(message: "The tab strip did not open the fixture copies.") }
        settle(workspace)
        try require(workspace.tabs.count == 12 && workspace.active === last,
                    "Opening twelve PDFs did not select the newest document.")
        try assertTabVisible(last, workspace: workspace)
        if let snapshot, let content = workspace.window.contentView {
            try PDFSource.write(ReaderRaster.ppm(view: content), to: snapshot, protecting: workspace.tabs.map { $0.opened.source })
        }

        strip.contentView.scroll(to: .zero)
        strip.reflectScrolledClipView(strip.contentView)
        workspace.select(last)
        settle(workspace)
        try require(abs(strip.documentVisibleRect.minX) < 1, "Refreshing the tab labels overrode manual scrolling.")
        print("tabs: opening twelve PDFs reveals the active tab and complete close control")

        try switchTab(workspace, backward: false)
        try assertTabVisible(first, workspace: workspace)
        try switchTab(workspace, backward: true)
        try assertTabVisible(last, workspace: workspace)
        print("tabs: Control-Tab and Control-Shift-Tab wrap and reveal their selected document")

        workspace.showFind()
        workspace.searchField.stringValue = "payment"
        workspace.submitFind()
        try wait("last tab search") { !last.search.searching }
        try require(!last.search.matches.isEmpty, "Use the shared sample contract PDF for the tab search.")
        last.setLayout(.singlePage)
        last.go(to: 2)
        last.setZoom(1.25)
        try edit(workspace.pageField, value: "999", in: workspace)
        try switchTab(workspace, backward: false)
        try require(workspace.active === first && workspace.pageField.currentEditor() == nil
                    && workspace.window.firstResponder === first.view && last.pageNumber == 2,
                    "The unfinished page field crossed a document switch.")
        workspace.showFind()
        workspace.searchField.stringValue = "Authorized signature"
        workspace.submitFind()
        try wait("first tab search") { !first.search.searching }
        try require(!first.search.matches.isEmpty, "The first document search returned no matches.")
        try edit(workspace.zoomField, value: "250%", in: workspace)
        try switchTab(workspace, backward: true)
        try require(workspace.zoomField.currentEditor() == nil && workspace.window.firstResponder === last.view
                    && workspace.zoomField.stringValue == "125%" && last.search.query == "payment"
                    && workspace.searchField.stringValue == last.search.query && first.search.query == "Authorized signature",
                    "The tab switch leaked uncommitted zoom or search state.")
        workspace.hideFind()
        print("tabs: switching cancels unfinished fields and restores tab-local search and reader focus")

        workspace.closeDocument()
        guard let remaining = workspace.active else { throw Failure(message: "Closing the last tab lost its neighbor.") }
        try require(workspace.tabs.count == 11 && remaining === workspace.tabs.last, "Closing the active tab selected the wrong neighbor.")
        let originalContent = workspace.window.contentView?.bounds.size ?? originalSize
        for adjustment in [CGFloat(180), -80] {
            workspace.window.setContentSize(NSSize(width: originalContent.width + adjustment, height: originalContent.height))
            settle(workspace)
            try assertTabVisible(remaining, workspace: workspace)
        }
        workspace.tabs.dropLast(3).forEach { workspace.close($0) }
        try assertTabVisible(remaining, workspace: workspace)
        try require(abs(strip.documentVisibleRect.minX) < 1, "A short tab list retained an obsolete scroll offset.")
        workspace.tabs.forEach { workspace.close($0) }
        workspace.showFind()
        workspace.nextMatch()
        try require(workspace.active == nil && workspace.searchField.isHiddenOrHasHiddenAncestor,
                    "Find opened without a document.")
        let reopened = try workspace.addTab(OpenedPDF(url: source.url))
        settle(workspace)
        try assertTabVisible(reopened, workspace: workspace)
        try require(abs(strip.documentVisibleRect.minX) < 1 && reopened.search.query.isEmpty
                    && Data(contentsOf: source.url) == source.snapshot, "Reopening inherited stale tab state or changed the source.")
        print("tabs: resizing, closure and reopening preserve tab visibility and identity")
        print("tabs: complete")
    }

    static func verifyViewport(tab: ReaderTab, workspace: Workspace) throws {
        let view = tab.view
        let document = tab.opened.document
        try require(document.pageCount >= 38, "Use a sample PDF with at least 38 pages for the viewport diagnostic.")
        let window = workspace.window
        let size = window.contentView?.bounds.size ?? window.frame.size
        settle(workspace)
        guard let scroll = view.documentView?.enclosingScrollView else { throw Failure(message: "Missing reader scroll view.") }
        for style in [NSScroller.Style.overlay, .legacy] {
            scroll.scrollerStyle = style
            scroll.tile()
            settle(workspace)
            try verifyViewportLayouts(tab: tab, workspace: workspace, windowSize: size)
        }
        let oldZoom = tab.zoomFactor
        try require(!workspace.zoomField.visibleRect.isEmpty, "The numeric zoom field is clipped.")
        workspace.zoomField.stringValue = "0%"
        workspace.enterZoom()
        try require(abs(tab.zoomFactor - oldZoom) < 0.001, "An invalid numeric zoom changed the view.")
        try verifyAnchor(in: workspace, tab: tab, change: "numeric zoom") {
            workspace.zoomField.stringValue = "175%"
            workspace.enterZoom()
        }
        try require(abs(tab.zoomFactor - 1.75) < 0.001, "The reader did not apply 175% zoom.")
        try edit(workspace.zoomField, value: "250%", in: workspace)
        guard let escape = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                           timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                           characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53)
        else { throw Failure(message: "AppKit could not create the Escape event.") }
        window.sendEvent(escape)
        try require(workspace.zoomField.currentEditor() == nil && workspace.zoomField.stringValue == "175%",
                    "Escape did not restore the last applied zoom.")
        tab.go(to: 38)
        guard let target = document.page(at: 37) else { throw Failure(message: "The reading fixture lost page 38.") }
        try wait("explicit facing-page jump") {
            let visible = view.convert(target.bounds(for: view.displayBox), from: target).standardized
                .intersection(view.readingViewport)
            return tab.pageNumber == 38 && !visible.isEmpty && visible.width >= 24
        }
        try require(try Data(contentsOf: tab.opened.url) == tab.opened.snapshot, "Viewport smoke changed the source PDF.")
        print("viewport: numeric zoom and explicit jumps in a zoomed spread verified")
        print("viewport: complete")
    }

    private static func verifyViewportLayouts(tab: ReaderTab, workspace: Workspace, windowSize size: CGSize) throws {
        let view = tab.view
        let window = workspace.window
        let document = tab.opened.document
        for layout: PDFDisplayMode in [.singlePage, .singlePageContinuous, .twoUp] {
            for mode: ZoomMode in [.fixed, .width] {
                for rotation in [0, 90] {
                    tab.setLayout(layout)
                    tab.go(to: 7)
                    for _ in 0..<4 where tab.readingPosition(on: 7).rotation != rotation { workspace.rotate() }
                    try require(tab.readingPosition(on: 7).rotation == rotation, "The reader did not apply the requested rotation.")
                    if mode == .fixed { tab.setZoom(2) } else { workspace.fitWidth() }
                    settle(workspace)
                    guard let page = document.page(at: 6) else { throw Failure(message: "The reading fixture lost page 7.") }
                    let crop = page.bounds(for: .cropBox)
                    view.placeViewport(on: page, anchor: CGPoint(x: crop.minX + crop.width * 0.6,
                                                                 y: crop.minY + crop.height * 0.56))
                    if layout == .twoUp && mode == .fixed {
                        let frame = view.convert(crop, from: page).standardized
                        let gap = CGPoint(x: frame.maxX + 3, y: frame.midY)
                        view.placeViewport(on: page, anchor: view.convert(gap, to: page))
                    }
                    settle(workspace)
                    try verifyAnchor(in: workspace, tab: tab, change: "zoom in") { workspace.zoomIn() }
                    try verifyAnchor(in: workspace, tab: tab, change: "zoom out") { workspace.zoomOut() }
                    if mode == .width { workspace.fitWidth(); settle(workspace) }
                    try verifyAnchor(in: workspace, tab: tab, change: "sidebar close") { workspace.toggleSidebar() }
                    try verifyAnchor(in: workspace, tab: tab, change: "Find open") { workspace.showFind() }
                    try verifyAnchor(in: workspace, tab: tab, change: "window resize") {
                        window.setContentSize(NSSize(width: size.width + 140, height: max(window.contentMinSize.height, size.height - 70)))
                    }
                    try verifyAnchor(in: workspace, tab: tab, change: "window restore") { window.setContentSize(size) }
                    try verifyAnchor(in: workspace, tab: tab, change: "sidebar open") { workspace.toggleSidebar() }
                    try verifyAnchor(in: workspace, tab: tab, change: "Find close") { workspace.hideFind() }
                    print("viewport: layout=\(layout.rawValue) zoom=\(mode) rotation=\(rotation) retained the reading point")
                }
            }
        }
    }

    private static func verifyAnchor(in workspace: Workspace, tab: ReaderTab, change: String, perform: () -> Void) throws {
        let view = tab.view
        guard let page = view.page(for: view.viewportCenter, nearest: true) ?? view.currentPage else {
            throw Failure(message: "No page at the viewport during \(change).")
        }
        let before = view.readingViewport
        let crop = page.bounds(for: view.displayBox)
        let center = view.convert(view.viewportCenter, to: page)
        let anchor = CGPoint(x: min(max(center.x, crop.minX), crop.maxX),
                             y: min(max(center.y, crop.minY), crop.maxY))
        let edge = view.convert(anchor, from: page)
        let relative = CGPoint(x: min(max((edge.x - before.minX) / before.width, 0), 1),
                               y: min(max((edge.y - before.minY) / before.height, 0), 1))
        perform()
        settle(workspace)
        guard let clip = view.documentView?.enclosingScrollView?.contentView else {
            throw Failure(message: "Missing scroll viewport after \(change).")
        }
        let current = clip.convert(view.convert(anchor, from: page), from: view)
        let after = view.readingViewport
        let target = clip.convert(CGPoint(x: after.minX + after.width * relative.x,
                                          y: after.minY + after.height * relative.y), from: view)
        var proposed = clip.bounds
        proposed.origin.x += current.x - target.x
        proposed.origin.y += current.y - target.y
        let expected = clip.constrainBoundsRect(proposed).origin
        let error = hypot(expected.x - clip.bounds.minX, expected.y - clip.bounds.minY)
        let errorDescription = String(format: "%.2f", Double(error))
        try require(error <= 3, "The reading point moved \(errorDescription) screen points during \(change) (layout \(view.displayMode.rawValue), \(tab.zoomMode), page \(tab.pageNumber), anchor \(anchor), viewport \(before.size) → \(after.size), origin \(clip.bounds.origin), expected \(expected)).")
    }

    private static func assertTabVisible(_ tab: ReaderTab, workspace: Workspace) throws {
        let strip = workspace.tabStrip
        guard workspace.active === tab, let index = workspace.tabs.firstIndex(where: { $0 === tab }),
              let groups = strip.documentView?.subviews, groups.indices.contains(index) else {
            throw Failure(message: "The expected reader tab is inactive.")
        }
        try require(strip.documentVisibleRect.insetBy(dx: -0.5, dy: -0.5).contains(groups[index].frame),
                    "The selected tab or its close control is clipped.")
    }

    private static func switchTab(_ workspace: Workspace, backward: Bool) throws {
        guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero,
                                           modifierFlags: backward ? [.control, .shift] : [.control],
                                           timestamp: 0, windowNumber: workspace.window.windowNumber, context: nil,
                                           characters: "\t", charactersIgnoringModifiers: "\t", isARepeat: false, keyCode: 48)
        else { throw Failure(message: "AppKit could not create the tab shortcut.") }
        try require(workspace.window.performKeyEquivalent(with: event), "The tab shortcut was not handled.")
        settle(workspace)
    }

    private static func edit(_ field: NSTextField, value: String, in workspace: Workspace) throws {
        guard workspace.window.makeFirstResponder(field), let editor = field.currentEditor() else {
            throw Failure(message: "The reader could not focus a numeric entry field.")
        }
        editor.string = value
    }

    private static func settle(_ workspace: Workspace) {
        workspace.window.contentView?.layoutSubtreeIfNeeded()
        workspace.window.displayIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.035))
    }
}
