import AppKit
import PDFKit

enum ZoomMode: Equatable {
    case width
    case page
    case fixed
}

final class ReaderTab {
    let opened: OpenedPDF
    let view = ReaderPageView()
    let search: DocumentSearch
    private(set) var zoomMode: ZoomMode = .width
    private weak var activeHighlight: PDFSelection?
    private weak var styledFirstMatch: PDFSelection?

    var pageNumber: Int {
        guard let page = view.currentPage else { return 1 }
        return opened.document.index(for: page) + 1
    }

    init(_ opened: OpenedPDF) {
        self.opened = opened
        self.search = DocumentSearch(document: opened.document)
        view.backgroundColor = .underPageBackgroundColor
        view.displayBox = .cropBox
        view.displayMode = .singlePageContinuous
        view.displaysAsBook = false
        view.document = opened.document
        view.minScaleFactor = 0.1
        view.maxScaleFactor = 6
        view.didResize = { [weak self] in self?.refit() }
        view.didRequestZoom = { [weak self] factor, point in
            guard let self else { return }
            self.setZoom(self.view.scaleFactor * factor, at: point)
        }
    }

    func go(to number: Int) {
        guard (1...opened.document.pageCount).contains(number),
              let page = opened.document.page(at: number - 1) else { return }
        view.go(to: page)
        refit()
    }

    func move(_ direction: Int) {
        let count = opened.document.pageCount
        let isFacing = view.displayMode == .twoUp
        let first = isFacing ? (pageNumber - 1) / 2 * 2 + 1 : pageNumber
        let target = first + direction * (isFacing ? 2 : 1)
        guard (1...count).contains(target) else { return }
        go(to: target)
    }

    func setLayout(_ layout: PDFDisplayMode) {
        let page = pageNumber
        view.displayMode = layout
        go(to: page)
    }

    func rotate() {
        let number = pageNumber
        // This is a display-only document. Save As never serializes it.
        for index in 0..<opened.document.pageCount {
            if let page = opened.document.page(at: index) {
                page.rotation = (page.rotation + 90) % 360
            }
        }
        view.layoutDocumentView()
        go(to: number)
    }

    func fit(_ mode: ZoomMode) {
        zoomMode = mode
        refit()
    }

    func setZoom(_ factor: CGFloat, at point: NSPoint? = nil) {
        zoomMode = .fixed
        view.scale(to: factor, at: point)
    }

    func refit() {
        guard zoomMode != .fixed, view.bounds.width > 30, view.bounds.height > 30,
              let page = view.currentPage else { return }
        let pages: [PDFPage]
        if view.displayMode == .twoUp {
            let first = (pageNumber - 1) / 2 * 2
            pages = [opened.document.page(at: first), opened.document.page(at: first + 1)].compactMap { $0 }
        } else {
            pages = [page]
        }
        let sizes = pages.map { page in
            let size = page.bounds(for: view.displayBox).size
            return page.rotation % 180 == 0 ? size : NSSize(width: size.height, height: size.width)
        }
        let width = sizes.reduce(0) { $0 + $1.width }
        let height = sizes.map(\.height).max() ?? 0
        guard width > 0, height > 0 else { return }
        let widthScale = (view.bounds.width - 24) / width
        let heightScale = (view.bounds.height - 22) / height
        let factor = zoomMode == .width ? widthScale : min(widthScale, heightScale)
        view.scale(to: factor)
    }

    func reveal(_ selection: PDFSelection) {
        if let page = selection.pages.first {
            go(to: opened.document.index(for: page) + 1)
        }
        view.go(to: selection)
    }

    func highlightMatches() {
        let passiveColor = NSColor.systemYellow.withAlphaComponent(0.55)
        if let first = search.matches.first {
            if first !== styledFirstMatch {
                search.matches.forEach { $0.color = passiveColor }
                styledFirstMatch = first
            }
            activeHighlight?.color = passiveColor
            activeHighlight = search.matches[search.index]
            activeHighlight?.color = NSColor.systemOrange.withAlphaComponent(0.75)
            view.highlightedSelections = search.matches
        } else {
            activeHighlight = nil
            styledFirstMatch = nil
            view.highlightedSelections = nil
        }
    }
}

final class ReaderPageView: PDFView {
    var didResize: (() -> Void)?
    var didRequestZoom: ((CGFloat, NSPoint) -> Void)?
    var didDropFiles: (([URL]) -> Void)?
    var didRequestPage: ((Int) -> Void)?
    override var acceptsFirstResponder: Bool { true }

    override func selectAll(_ sender: Any?) {
        guard let page = currentPage, page.numberOfCharacters > 0 else {
            clearSelection()
            return
        }
        let range = NSRange(location: 0, length: page.numberOfCharacters)
        setCurrentSelection(page.selection(for: range), animate: false)
    }

    override func setFrameSize(_ newSize: NSSize) {
        let changed = frame.size != newSize
        super.setFrameSize(newSize)
        if changed, let didResize {
            DispatchQueue.main.async(execute: didResize)
        }
    }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 116: didRequestPage?(-1)
        case 121: didRequestPage?(1)
        default: super.keyDown(with: event)
        }
    }

    override func scrollWheel(with event: NSEvent) {
        if event.modifierFlags.contains(.command), event.scrollingDeltaY != 0 {
            let point = convert(event.locationInWindow, from: nil)
            didRequestZoom?(exp(event.scrollingDeltaY * 0.025), point)
        } else {
            super.scrollWheel(with: event)
        }
    }

    override func magnify(with event: NSEvent) {
        didRequestZoom?(1 + event.magnification, convert(event.locationInWindow, from: nil))
    }

    func scale(to factor: CGFloat, at location: NSPoint? = nil) {
        let candidate = min(maxScaleFactor, max(minScaleFactor, factor))
        guard candidate.isFinite, abs(scaleFactor - candidate) > 0.0001 else { return }
        let point = location ?? NSPoint(x: bounds.midX, y: bounds.midY)
        let page = self.page(for: point, nearest: true)
        let anchor = page.map { convert(point, to: $0) }

        scaleFactor = candidate

        guard let page, let anchor, let scroll = documentView?.enclosingScrollView else { return }
        let clip = scroll.contentView
        let newPoint = clip.convert(convert(anchor, from: page), from: self)
        let target = clip.convert(point, from: self)
        var bounds = clip.bounds
        bounds.origin.x += newPoint.x - target.x
        bounds.origin.y += newPoint.y - target.y
        clip.scroll(to: clip.constrainBoundsRect(bounds).origin)
        scroll.reflectScrolledClipView(clip)
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        pdfFileURLs(sender).isEmpty ? [] : .copy
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let urls = pdfFileURLs(sender)
        guard !urls.isEmpty, let didDropFiles else { return false }
        didDropFiles(urls)
        return true
    }
}

func pdfFileURLs(_ sender: NSDraggingInfo) -> [URL] {
    let options: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
    let urls = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: options) as? [URL]
    return (urls ?? []).filter { $0.pathExtension.lowercased() == "pdf" }
}
