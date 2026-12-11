import AppKit
import PDFKit

enum ZoomMode: Equatable {
    case width
    case page
    case fixed
}

struct DraftMark {
    var id = UUID()
    let placement: PlacedPDFMark
    let sources: [PDFSource]
    let bounds: CGRect
    let rotation: Int

    var imageBytes: Int {
        let image = placement.mark.image
        return image.bytesPerRow * image.height
    }
}

final class ReaderTab {
    struct ReadingPosition {
        let page: Int
        let layout: PDFDisplayMode
        let zoomMode: ZoomMode
        let fixedZoom: CGFloat
        let rotation: Int
        let anchor: CGPoint?
    }

    let opened: OpenedPDF
    let view = ReaderPageView()
    let search: DocumentSearch
    private var cachedBookmarks: [ReaderBookmark]?
    var bookmarks: [ReaderBookmark] {
        if let cachedBookmarks { return cachedBookmarks }
        let bookmarks = ReaderBookmark.roots(in: opened.document)
        cachedBookmarks = bookmarks
        return bookmarks
    }
    var savedCopy: URL?
    struct PageEditorSettings {
        let mode: PageEditMode
        let pages: String
        let sourcePages: String
    }

    var pendingPageEditorSettings: PageEditorSettings?
    private var cachedReview: Result<ReviewRevisions, Error>?
    var review: Result<ReviewRevisions, Error> {
        if let cachedReview { return cachedReview }
        let prepared = opened.preparedSavedReview ?? Result {
            try ReviewRevisions(document: opened.document, newWorkspace: UUID(),
                                presentationUnits: opened.presentationUnits)
        }
        opened.preparedSavedReview = nil
        let result = prepared.map { review in
            observeReview(review)
            review.apply(review.state, to: view)
            return review
        }
        cachedReview = result
        return result
    }
    private(set) var reviewWasOpened = false
    private lazy var savedReviewStatus = ReviewRevisions.savedStatusSummary(in: opened.document)
    var reviewStatus: String? {
        if reviewWasOpened, hasReview { return try? review.get().statusSummary }
        return savedReviewStatus
    }
    var hasReviewDraft: Bool { reviewWasOpened && (try? review.get().hasDraft) == true }
    var hasReview: Bool { ReviewRevisions.hasMetadata(in: opened.document) || hasReviewDraft }
    private(set) var zoomMode: ZoomMode = .width
    private var fixedZoom: CGFloat = 1
    private var displayRotation = 0
    var pendingReadingPosition: ReadingPosition?
    private var uniformUnit: CGFloat?
    private weak var highlightedQueryFirst: PDFSelection?
    private var highlightedIndex: Int?
    private var highlightedMatches: [Int] = []
    private(set) var marks: [DraftMark] = []
    private(set) var draftGeneration = UUID()
    let recoveryID: UUID
    var recoveryAttempt = UUID()
    var checkpointState: DraftRecovery.CheckpointState?
    var didChangeDraft: (() -> Void)?
    var presentationExecution: PrintExecution?
    private var markUndo: [[DraftMark]] = []
    private var markRedo: [[DraftMark]] = []

    var canUndoMark: Bool { !markUndo.isEmpty }
    var canRedoMark: Bool { !markRedo.isEmpty }

    private func observeReview(_ review: ReviewRevisions) {
        reviewWasOpened = true
        review.didChangeDraft = { [weak self] in self?.draftChanged() }
    }

    func restoreReview(_ checkpoint: Data) throws {
        let restored = try ReviewRevisions.restoreCheckpoint(checkpoint, in: view, presentationUnits: opened.presentationUnits)
        observeReview(restored)
        cachedReview = .success(restored)
    }

    func addMark(_ mark: PDFMark, pageIndex: Int, sourcePage: PDFPage, protecting sources: [PDFSource]) throws {
        guard presentationExecution == nil else { throw PDFMarkError.preparingPageUnits }
        let draft = try makeDraft(mark, pageIndex: pageIndex, sourcePage: sourcePage, protecting: sources)
        try commitMarks(marks + [draft])
    }

    func replaceMark(at index: Int, with mark: PDFMark, sourcePage: PDFPage) throws {
        guard marks.indices.contains(index) else { throw PDFMarkError.invalidPlacement }
        let previous = marks[index]
        var updated = marks
        var mark = mark
        mark.defaultSizeMM = previous.placement.mark.defaultSizeMM ?? previous.placement.mark.sizeMM
        var replacement = try makeDraft(mark, pageIndex: previous.placement.pageIndex, sourcePage: sourcePage,
                                        protecting: previous.sources)
        replacement.id = previous.id
        updated[index] = replacement
        try commitMarks(updated)
    }

    func commitReaderEdit(_ draft: DraftMark) {
        guard let index = marks.firstIndex(where: { $0.id == draft.id }) else { return }
        var updated = marks
        updated[index] = draft
        changeMarks(to: updated)
    }

    private func makeDraft(_ mark: PDFMark, pageIndex: Int, sourcePage: PDFPage,
                           protecting sources: [PDFSource]) throws -> DraftMark {
        var mark = mark
        if mark.defaultSizeMM == nil { mark.defaultSizeMM = mark.sizeMM }
        let page = opened.presentationUnits.isEmpty ? sourcePage : opened.document.page(at: pageIndex) ?? sourcePage
        let (bounds, rotation) = try mark.pageGeometry(on: page, rotation: sourcePage.rotation)
        return DraftMark(placement: PlacedPDFMark(mark: mark, pageIndex: pageIndex),
                         sources: sources, bounds: bounds, rotation: rotation)
    }

    private func commitMarks(_ next: [DraftMark]) throws {
        guard Self.draftBytes(next) <= 64 * 1024 * 1024 else { throw PDFMarkError.draftsTooLarge }
        changeMarks(to: next)
    }

    func removeLastMark() {
        removeMark(at: marks.count - 1)
    }

    func removeMark(at index: Int) {
        guard marks.indices.contains(index) else { return }
        var next = marks
        next.remove(at: index)
        changeMarks(to: next)
    }

    func undoMark() {
        guard let previous = markUndo.popLast() else { return }
        markRedo.append(marks)
        showMarks(previous)
    }

    func redoMark() {
        guard let next = markRedo.popLast() else { return }
        markUndo.append(marks)
        showMarks(next)
    }

    func clearMarks() {
        markUndo.removeAll()
        markRedo.removeAll()
        showMarks([])
    }

    private func changeMarks(to next: [DraftMark]) {
        markRedo.removeAll()
        markUndo.append(marks)
        while !markUndo.isEmpty && (markUndo.count > 64 ||
            Self.draftBytes(next + markUndo.flatMap { $0 }) > 64 * 1024 * 1024) {
            markUndo.removeFirst()
        }
        showMarks(next)
    }

    private static func draftBytes(_ drafts: [DraftMark]) -> Int {
        var seen = Set<ObjectIdentifier>()
        return drafts.reduce(0) { total, draft in
            seen.insert(ObjectIdentifier(draft.placement.mark.image)).inserted ? total + draft.imageBytes : total
        }
    }

    private func showMarks(_ next: [DraftMark]) {
        marks = next
        view.updateDrafts(next)
        draftChanged()
    }

    private func draftChanged() {
        draftGeneration = UUID()
        didChangeDraft?()
    }

    func restoreMarks(_ entries: [(PlacedPDFMark, [PDFSource])]) throws {
        let document = try opened.documentForAnnotationPreview()
        let drafts = try entries.map { placement, sources in
            guard let page = document.page(at: placement.pageIndex) else { throw PDFMarkError.invalidPlacement }
            return try makeDraft(placement.mark, pageIndex: placement.pageIndex, sourcePage: page, protecting: sources)
        }
        guard Self.draftBytes(drafts) <= 64 * 1024 * 1024 else { throw PDFMarkError.draftsTooLarge }
        showMarks(drafts)
    }

    var pageNumber: Int {
        guard let page = view.currentPage else { return 1 }
        return opened.document.index(for: page) + 1
    }

    init(_ opened: OpenedPDF, recoveryID: UUID = UUID(), preparePresentation: Bool = true) {
        if preparePresentation { opened.prepareReaderPresentation() }
        self.opened = opened
        self.recoveryID = recoveryID
        self.search = DocumentSearch(document: opened.document)
        view.backgroundColor = .underPageBackgroundColor
        view.displayBox = .cropBox
        view.displayMode = .singlePageContinuous
        view.displaysAsBook = false
        view.pageOverlayViewProvider = view
        view.document = opened.document
        view.minScaleFactor = 0.1
        view.maxScaleFactor = 6
        view.didResize = { [weak self] page in self?.refit(anchoredOn: page) }
        view.didRequestZoom = { [weak self] factor, point in
            guard let self else { return }
            self.setZoom(self.zoomFactor * factor, at: point)
        }
    }

    func installReaderPresentation(_ presentation: OpenedPDF.ReaderPresentation,
                                   review preparedReview: Result<ReviewRevisions, Error>?) {
        let position = pendingReadingPosition ?? readingPosition(on: pageNumber)
        let oldReview = reviewWasOpened ? try? review.get().state : nil
        let selectedRanges = view.currentSelection.map { selection in
            selection.pages.map { page in
                (opened.document.index(for: page), (0..<selection.numberOfTextRanges(on: page)).map {
                    selection.range(at: $0, on: page)
                })
            }
        } ?? []
        view.cancelViewportAnchors()
        opened.installReaderPresentation(presentation, review: preparedReview)
        uniformUnit = nil
        displayRotation = 0
        cachedReview = nil
        cachedBookmarks = nil
        reviewWasOpened = false
        highlightedQueryFirst = nil
        highlightedIndex = nil
        highlightedMatches = []
        view.document = opened.document
        view.documentView?.enclosingScrollView?.contentView.postsBoundsChangedNotifications = true
        if let oldReview, let updated = try? review.get() { updated.apply(oldReview, to: view) }
        search.replaceDocument(opened.document)
        pendingReadingPosition = position
        if view.window != nil { restorePendingReadingPosition() }
        let selections = selectedRanges.flatMap { index, ranges -> [PDFSelection] in
            guard let page = opened.document.page(at: index) else { return [] }
            return ranges.compactMap { page.selection(for: $0) }
        }
        if let selection = selections.first {
            selection.add(Array(selections.dropFirst()))
            view.setCurrentSelection(selection, animate: false)
        }
    }

    func go(to number: Int) {
        guard (1...opened.document.pageCount).contains(number),
              let page = opened.document.page(at: number - 1) else { return }
        view.cancelViewportAnchors()
        view.go(to: page)
        updateFixedZoom()
        refit()
        if view.displayMode == .twoUp || view.displayMode == .singlePageContinuous {
            view.revealPageWidth(page, preservingPannedPosition: view.displayMode == .singlePageContinuous)
        }
    }

    func move(_ direction: Int) {
        let current = pageNumber
        let step = view.displayMode == .twoUp ? 2 : 1
        let target = min(opened.document.pageCount, max(1, current + direction * step))
        guard target != current else { return }
        go(to: target)
    }

    func setLayout(_ layout: PDFDisplayMode) {
        guard view.displayMode != layout else { return }
        let page = pageNumber
        view.preservingViewport(on: view.currentPage) {
            view.displayMode = layout
            go(to: page)
        }
        view.documentView?.enclosingScrollView?.contentView.postsBoundsChangedNotifications = true
    }

    func rotate() {
        let number = pageNumber
        view.preservingViewport(on: view.currentPage) {
            setDisplayRotation((displayRotation + 90) % 360)
            go(to: number)
        }
    }

    private func setDisplayRotation(_ rotation: Int) {
        let delta = (rotation - displayRotation + 360) % 360
        guard delta != 0 else { return }
        displayRotation = rotation
        // This is a display-only document. Save As uses the original bytes.
        for index in 0..<opened.document.pageCount {
            if let page = opened.document.page(at: index) { page.rotation = (page.rotation + delta) % 360 }
        }
        view.layoutDocumentView()
    }

    func readingPosition(on targetPage: Int) -> ReadingPosition {
        var anchor: CGPoint?
        if targetPage == pageNumber, let page = view.currentPage {
            let crop = page.bounds(for: view.displayBox)
            if crop.width > 0, crop.height > 0 {
                let point = view.convert(view.viewportCenter, to: page)
                anchor = CGPoint(x: (point.x - crop.minX) / crop.width, y: (point.y - crop.minY) / crop.height)
            }
        }
        return ReadingPosition(page: targetPage, layout: view.displayMode, zoomMode: zoomMode,
                               fixedZoom: fixedZoom, rotation: displayRotation, anchor: anchor)
    }

    func restorePendingReadingPosition() {
        guard let position = pendingReadingPosition,
              let page = opened.document.page(at: position.page - 1) else { return }
        pendingReadingPosition = nil
        view.displayMode = position.layout
        setDisplayRotation(position.rotation)
        zoomMode = position.zoomMode
        fixedZoom = position.fixedZoom
        go(to: position.page)
        if let anchor = position.anchor {
            let crop = page.bounds(for: view.displayBox)
            let point = CGPoint(x: crop.minX + anchor.x * crop.width, y: crop.minY + anchor.y * crop.height)
            view.placeViewport(on: page, anchor: point)
        }
    }

    func fit(_ mode: ZoomMode) {
        view.cancelViewportAnchors()
        zoomMode = mode
        refit()
    }

    func setZoom(_ factor: CGFloat, at point: NSPoint? = nil) {
        guard factor.isFinite else { return }
        view.cancelViewportAnchors()
        zoomMode = .fixed
        fixedZoom = min(6, max(0.1, factor))
        updateFixedZoom(at: point)
    }

    var zoomFactor: CGFloat { view.scaleFactor / zoomUnit }

    func updateFixedZoom(at point: NSPoint? = nil) {
        guard zoomMode == .fixed else { return }
        let unit = zoomUnit
        updateZoomLimits(for: unit)
        view.scale(to: fixedZoom * unit, at: point)
    }

    private var zoomUnit: CGFloat {
        guard let page = view.currentPage else { return 1 }
        let unit = PhysicalPDF.unit(of: page.pageRef)
        if view.displayMode == .singlePage { return unit }
        if let uniformUnit { return uniformUnit }
        guard unit != 1, let document = opened.document.documentRef else { return 1 }
        let uniform = (0..<document.numberOfPages).allSatisfy {
            PhysicalPDF.unit(of: document.page(at: $0 + 1)) == unit
        }
        uniformUnit = uniform ? unit : 1
        return uniformUnit ?? 1
    }

    private func updateZoomLimits(for unit: CGFloat) {
        let minimum = unit * 0.1
        let maximum = unit * 6
        if view.maxScaleFactor != maximum { view.maxScaleFactor = maximum }
        if view.minScaleFactor != minimum { view.minScaleFactor = minimum }
    }

    func refit(anchoredOn anchorPage: PDFPage? = nil) {
        let viewport = view.readingViewport
        guard zoomMode != .fixed, viewport.width > 30, viewport.height > 30,
              let page = anchorPage ?? view.currentPage else { return }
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
        updateZoomLimits(for: zoomUnit)
        view.scaleToFit(pageSize: CGSize(width: width, height: height), fitHeight: zoomMode == .page)
    }

    func reveal(_ selection: PDFSelection) {
        if let page = selection.pages.first {
            go(to: opened.document.index(for: page) + 1)
        }
        view.cancelViewportAnchors()
        view.go(to: selection)
    }

    func highlightMatches() {
        guard !search.searching, let first = search.matches.first else {
            highlightedQueryFirst = nil
            highlightedIndex = nil
            highlightedMatches = []
            view.highlightedSelections = nil
            return
        }
        let indices = search.matchIndices(on: view.visibleReaderPages())
        let index = search.index
        guard highlightedQueryFirst !== first || highlightedIndex != index || highlightedMatches != indices else { return }
        highlightedQueryFirst = first
        highlightedIndex = index
        highlightedMatches = indices
        let passiveColor = NSColor.systemYellow.withAlphaComponent(0.55)
        let activeColor = NSColor.systemOrange.withAlphaComponent(0.75)
        let highlights = indices.map { matchIndex in
            let match = search.matches[matchIndex]
            match.color = matchIndex == index ? activeColor : passiveColor
            return match
        }
        view.highlightedSelections = highlights.isEmpty ? nil : highlights
    }
}

final class ReaderPageView: PDFView, PDFPageOverlayViewProvider {
    private enum ViewportTarget {
        case point(CGPoint)
        case fraction(CGPoint)

        func point(in viewport: CGRect) -> CGPoint {
            switch self {
            case .point(let point): return point
            case .fraction(let fraction):
                return CGPoint(x: viewport.minX + viewport.width * fraction.x,
                               y: viewport.minY + viewport.height * fraction.y)
            }
        }
    }

    private struct ViewportAnchor {
        let page: PDFPage
        let point: CGPoint
        let target: ViewportTarget
    }

    private struct PageGesture {
        enum Action {
            case click((PDFPage, CGPoint) -> Void)
            case area((PDFPage, CGRect) -> Void)
        }
        enum Purpose {
            case textSelection, mark, reviewRemark
        }
        let action: Action
        let purpose: Purpose
        let isTemporary: Bool
        var start: (PDFPage, CGPoint)?
    }

    var didResize: ((PDFPage?) -> Void)?
    var didScrollViewport: (() -> Void)?
    var didRequestZoom: ((CGFloat, NSPoint) -> Void)?
    var didDropFiles: (([URL]) -> Void)?
    var didRequestPage: ((Int) -> Void)?
    var didCommitDraft: ((DraftMark) -> Void)?
    var didRemoveDraft: ((UUID) -> Void)?
    var didSelectDraft: (() -> Void)?
    private(set) var selectedDraft: UUID?
    private var draftsByPage: [Int: [DraftMark]] = [:]
    private var draftOverlays: [PDFPage: DraftPageOverlay] = [:]
    private weak var trackingOverlay: DraftPageOverlay?
    private var pageGesture: PageGesture?
    var hasPendingMarkPlacement: Bool { pageGesture?.purpose == .mark }
    var hasPendingReviewPlacement: Bool { pageGesture?.purpose == .reviewRemark }
    private var gestureOutline: CALayer?
    private weak var rectangularSelection: PDFSelection?
    private var resizePending = false
    private var resizeAnchor: ViewportAnchor?
    private var viewportCorrection: UUID?
    override var acceptsFirstResponder: Bool { true }

    func armReviewPlacement(isNote: Bool, place: @escaping (PDFPage, CGRect) -> Void) {
        cancelPageGesture()
        if isNote {
            pageGesture = PageGesture(action: .click { page, point in
                let crop = page.bounds(for: .cropBox)
                let width = min(24, crop.width)
                let height = min(24, crop.height)
                let rect = CGRect(x: min(max(point.x, crop.minX), crop.maxX - width),
                                  y: min(max(point.y - height, crop.minY), crop.maxY - height),
                                  width: width, height: height)
                place(page, rect)
            }, purpose: .reviewRemark, isTemporary: false)
        } else {
            pageGesture = PageGesture(action: .area(place), purpose: .reviewRemark, isTemporary: false)
        }
    }

    func armMarkPlacement(_ action: @escaping (PDFPage, CGPoint) -> Void) {
        cancelPageGesture()
        pageGesture = PageGesture(action: .click(action), purpose: .mark, isTemporary: false)
    }

    func armTextSelection(completion: @escaping () -> Void) {
        cancelPageGesture()
        pageGesture = PageGesture(action: .area { [weak self] page, rectangle in
            self?.selectText(in: rectangle, on: page)
            completion()
        }, purpose: .textSelection, isTemporary: false)
    }

    private func selectText(in rectangle: CGRect, on page: PDFPage) {
        window?.makeFirstResponder(self)
        setCurrentSelection(page.selection(for: rectangle), animate: false)
        rectangularSelection = currentSelection
    }

    override func copy(_ sender: Any?) {
        if !copyRectangularSelection(to: .general) { super.copy(sender) }
    }

    func copyRectangularSelection(to pasteboard: NSPasteboard) -> Bool {
        guard document?.allowsCopying == true, let selection = rectangularSelection,
              selection === currentSelection else { return false }
        let lines = selection.selectionsByLine().compactMap(\.string)
        let text = lines.isEmpty ? selection.string ?? "" : lines.joined(separator: "\n")
        guard !text.isEmpty else { return false }
        pasteboard.clearContents()
        return pasteboard.setString(text, forType: .string)
    }

    @discardableResult
    func cancelPageGesture() -> Bool {
        let wasArmed = pageGesture != nil
        pageGesture = nil
        gestureOutline?.removeFromSuperlayer()
        gestureOutline = nil
        return wasArmed
    }

    func handlePageGesture(_ event: NSEvent) -> Bool {
        let point = convert(event.locationInWindow, from: nil)
        let clickedPage: PDFPage?
        if event.type == .leftMouseDown, pageGesture != nil || event.modifierFlags.contains(.option),
           readingViewport.contains(point), !isOverScroller(event.locationInWindow) {
            clickedPage = page(for: point, nearest: false)
        } else {
            clickedPage = nil
        }
        if pageGesture == nil, clickedPage != nil {
            pageGesture = PageGesture(action: .area { [weak self] page, rectangle in
                self?.selectText(in: rectangle, on: page)
            }, purpose: .textSelection, isTemporary: true)
        }
        guard let gesture = pageGesture else { return false }
        if let page = clickedPage {
            let native = convert(point, to: page)
            if case .click(let action) = gesture.action {
                cancelPageGesture()
                action(page, native)
            } else {
                pageGesture?.start = (page, native)
            }
            return true
        }
        guard case .area(let action) = gesture.action, let (page, start) = gesture.start,
              event.type == .leftMouseDragged || event.type == .leftMouseUp else {
            return false
        }
        let end = convert(point, to: page)
        let rect = CGRect(x: min(start.x, end.x), y: min(start.y, end.y),
                          width: abs(end.x - start.x), height: abs(end.y - start.y))
            .intersection(page.bounds(for: .cropBox))
        if event.type == .leftMouseUp {
            gestureOutline?.removeFromSuperlayer()
            gestureOutline = nil
            pageGesture?.start = nil
            guard !rect.isEmpty, rect.width >= 1, rect.height >= 1 else {
                if gesture.isTemporary { cancelPageGesture() }
                return true
            }
            cancelPageGesture()
            action(page, rect)
        } else {
            if gestureOutline == nil {
                wantsLayer = true
                let shape = CALayer()
                shape.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.18).cgColor
                shape.borderColor = NSColor.controlAccentColor.cgColor
                shape.borderWidth = 1
                layer?.addSublayer(shape)
                gestureOutline = shape
            }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            gestureOutline?.frame = convert(rect, from: page)
            CATransaction.commit()
        }
        return true
    }

    private func isOverScroller(_ windowPoint: CGPoint) -> Bool {
        guard let scroll = documentView?.enclosingScrollView, let container = scroll.superview else { return false }
        var target = scroll.hitTest(container.convert(windowPoint, from: nil))
        while let view = target, view !== scroll {
            if view is NSScroller { return true }
            target = view.superview
        }
        return false
    }

    func updateDrafts(_ marks: [DraftMark]) {
        if !marks.contains(where: { $0.id == selectedDraft }) { selectDraft(nil) }
        draftsByPage = Dictionary(grouping: marks, by: { $0.placement.pageIndex })
        guard let document else { return }
        for (page, overlay) in draftOverlays {
            overlay.marks = draftsByPage[document.index(for: page)] ?? []
        }
    }

    func selectDraft(_ id: UUID?) {
        guard id != selectedDraft else { return }
        selectedDraft = id
        for overlay in draftOverlays.values {
            if id == nil { overlay.cancelDrag() }
            overlay.needsDisplay = true
        }
        didSelectDraft?()
    }

    func cancelDraftDrag() -> Bool {
        guard let trackingOverlay, trackingOverlay.cancelDrag() else { return false }
        self.trackingOverlay = nil
        return true
    }

    func handleDraftEvent(_ event: NSEvent) -> Bool {
        switch event.type {
        case .leftMouseDown:
            trackingOverlay = nil
            let location = convert(event.locationInWindow, from: nil)
            guard bounds.contains(location) else { return false }
            if let content = window?.contentView,
               let overlay = content.hitTest(content.superview?.convert(event.locationInWindow, from: nil)
                                             ?? event.locationInWindow) as? DraftPageOverlay {
                trackingOverlay = overlay
                overlay.mouseDown(with: event)
                return true
            }
            selectDraft(nil)
        case .leftMouseDragged:
            if let trackingOverlay {
                trackingOverlay.mouseDragged(with: event)
                return true
            }
        case .leftMouseUp:
            if let overlay = trackingOverlay {
                trackingOverlay = nil
                overlay.mouseUp(with: event)
                return true
            }
        default:
            break
        }
        return false
    }

    func pdfView(_ view: PDFView, overlayViewFor page: PDFPage) -> NSView? {
        if let overlay = draftOverlays[page] { return overlay }
        guard let document else { return nil }
        let overlay = DraftPageOverlay(reader: self, page: page)
        overlay.marks = draftsByPage[document.index(for: page)] ?? []
        draftOverlays[page] = overlay
        return overlay
    }

    func pdfView(_ view: PDFView, willEndDisplayingOverlayView overlayView: NSView, for page: PDFPage) {
        draftOverlays.removeValue(forKey: page)
    }

    override func selectAll(_ sender: Any?) {
        guard let page = currentPage, page.numberOfCharacters > 0 else {
            clearSelection()
            return
        }
        let range = NSRange(location: 0, length: page.numberOfCharacters)
        setCurrentSelection(page.selection(for: range), animate: false)
    }

    override func setFrameSize(_ newSize: NSSize) {
        let scheduleResize = frame.size != newSize && !resizePending && didResize != nil
        if scheduleResize {
            viewportCorrection = nil
            resizePending = true
            if window != nil, bounds.width > 30, bounds.height > 30 {
                resizeAnchor = captureViewport()
            }
        }
        super.setFrameSize(newSize)
        if scheduleResize {
            // Live resizing can enter an AppKit tracking loop on the main thread.
            RunLoop.main.perform(inModes: [.common]) { [weak self] in
                guard let self else { return }
                let anchor = resizeAnchor
                resizeAnchor = nil
                resizePending = false
                didResize?(anchor?.page)
                if let anchor, window != nil, anchor.page.document === document {
                    placeViewport(anchor)
                }
            }
        }
    }

    func cancelViewportAnchors() {
        resizeAnchor = nil
        viewportCorrection = nil
    }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 51, 117:
            if let selectedDraft { didRemoveDraft?(selectedDraft) } else { super.keyDown(with: event) }
        case 53 where selectedDraft != nil:
            selectDraft(nil)
        case 53 where currentSelection != nil:
            clearSelection()
        case 116: didRequestPage?(-1)
        case 121: didRequestPage?(1)
        default: super.keyDown(with: event)
        }
    }

    override func scrollWheel(with event: NSEvent) {
        cancelViewportAnchors()
        guard !handleWheelZoom(event) else { return }
        super.scrollWheel(with: event)
        didScrollViewport?()
    }

    func handleWheelZoom(_ event: NSEvent) -> Bool {
        guard event.modifierFlags.contains(.command), event.scrollingDeltaY != 0,
              let didRequestZoom else { return false }
        let windowPoint = event.window == nil
            ? window?.convertPoint(fromScreen: event.locationInWindow) ?? event.locationInWindow
            : event.locationInWindow
        let point = convert(windowPoint, from: nil)
        guard bounds.contains(point) else { return false }
        didRequestZoom(exp(event.scrollingDeltaY * 0.025), point)
        return true
    }

    override func magnify(with event: NSEvent) {
        didRequestZoom?(1 + event.magnification, convert(event.locationInWindow, from: nil))
    }

    func scale(to factor: CGFloat, at location: NSPoint? = nil) {
        let candidate = min(maxScaleFactor, max(minScaleFactor, factor))
        guard candidate.isFinite, abs(scaleFactor - candidate) > 0.0001 else { return }
        preservingViewport(at: location) { scaleFactor = candidate }
    }

    func scaleToFit(pageSize: CGSize, fitHeight: Bool) {
        func fittedScale() -> CGFloat {
            let viewport = readingViewport
            let width = (viewport.width - 24) / pageSize.width
            let height = (viewport.height - 22) / pageSize.height
            return min(maxScaleFactor, max(minScaleFactor, fitHeight ? min(width, height) : width))
        }
        layoutSubtreeIfNeeded()
        let initial = fittedScale()
        guard initial.isFinite, abs(scaleFactor - initial) > 0.0001 else { return }
        preservingViewport {
            scaleFactor = initial
            // Legacy scrollers can change the clipped viewport as this scale takes effect.
            documentView?.enclosingScrollView?.tile()
            layoutSubtreeIfNeeded()
            let updated = fittedScale()
            if updated.isFinite, abs(scaleFactor - updated) > 0.0001 { scaleFactor = updated }
        }
    }

    func preservingViewport(on preferredPage: PDFPage? = nil, at location: NSPoint? = nil,
                            changing change: () -> Void) {
        layoutSubtreeIfNeeded()
        let anchor = captureViewport(on: preferredPage, at: location)
        change()
        if let anchor { placeViewport(anchor) }
    }

    var readingViewport: CGRect {
        guard let clip = documentView?.enclosingScrollView?.contentView else { return bounds }
        // A legacy scrollbar occupies space inside the PDF view but outside the clip view.
        let visible = convert(clip.bounds, from: clip).intersection(bounds)
        return visible.isEmpty ? bounds : visible
    }

    var viewportCenter: CGPoint {
        let viewport = readingViewport
        return CGPoint(x: viewport.midX, y: viewport.midY)
    }

    func visibleReaderPages() -> [PDFPage] {
        let visible = visiblePages
        let fallback = visible.isEmpty ? currentPage.map { [$0] } ?? [] : visible
        guard displayMode == .singlePageContinuous, let document,
              let centerPage = page(for: viewportCenter, nearest: true), !visible.contains(centerPage) else {
            return fallback
        }
        // After a scroll PDFKit can report the previous visible pages while hit testing
        // already reflects the new viewport. Resolve the visible vertical band directly.
        let viewport = readingViewport
        let edges = [CGPoint(x: viewport.midX, y: viewport.minY), CGPoint(x: viewport.midX, y: viewport.maxY)]
        let indices = (edges.compactMap { page(for: $0, nearest: true) } + [centerPage]).map(document.index(for:))
        guard let first = indices.min(), let last = indices.max(), first >= 0, last < document.pageCount else {
            return fallback
        }
        return (first...last).compactMap { document.page(at: $0) }.filter { page in
            convert(page.bounds(for: displayBox), from: page).standardized.intersects(viewport)
        }
    }

    private func viewportPage(at point: CGPoint) -> PDFPage? {
        guard displayMode == .singlePageContinuous else { return page(for: point, nearest: true) }
        // The visible page rectangles also handle points in the gap between pages.
        return visibleReaderPages().map { page in
            let rect = convert(page.bounds(for: displayBox), from: page).standardized
            let x = max(rect.minX - point.x, point.x - rect.maxX, 0)
            let y = max(rect.minY - point.y, point.y - rect.maxY, 0)
            return (page: page, distance: x * x + y * y)
        }.min { $0.distance < $1.distance }?.page ?? currentPage
    }

    private func captureViewport(on preferredPage: PDFPage? = nil, at location: CGPoint? = nil) -> ViewportAnchor? {
        let viewport = readingViewport
        guard viewport.width > 0, viewport.height > 0 else { return nil }
        let point = location ?? CGPoint(x: viewport.midX, y: viewport.midY)
        guard let page = preferredPage ?? viewportPage(at: point) else { return nil }
        let frame = convert(page.bounds(for: displayBox), from: page).standardized
        guard !frame.isEmpty else { return nil }
        // A center in a margin or a spread gap anchors the nearest visible edge.
        let edge = CGPoint(x: min(max(point.x, frame.minX), frame.maxX),
                           y: min(max(point.y, frame.minY), frame.maxY))
        let target: ViewportTarget
        if location != nil {
            target = .point(edge)
        } else {
            target = .fraction(CGPoint(x: min(max((edge.x - viewport.minX) / viewport.width, 0), 1),
                                       y: min(max((edge.y - viewport.minY) / viewport.height, 0), 1)))
        }
        return ViewportAnchor(page: page, point: convert(edge, to: page), target: target)
    }

    func placeViewport(on page: PDFPage, anchor: CGPoint, at point: CGPoint? = nil) {
        placeViewport(ViewportAnchor(page: page, point: anchor,
                                     target: point.map(ViewportTarget.point) ?? .fraction(CGPoint(x: 0.5, y: 0.5))))
    }

    private func placeViewport(_ anchor: ViewportAnchor) {
        viewportCorrection = nil
        adjustViewport(anchor)
        guard window != nil else { return }
        let correction = UUID()
        viewportCorrection = correction
        // PDFKit can update the page frame after its synchronous scale or
        // layout pass. Reapply the same anchor once the run loop settles.
        RunLoop.main.perform(inModes: [.common]) { [weak self] in
            guard let self, viewportCorrection == correction else { return }
            viewportCorrection = nil
            guard window != nil, anchor.page.document === document else { return }
            adjustViewport(anchor)
        }
    }

    private func adjustViewport(_ anchor: ViewportAnchor) {
        layoutSubtreeIfNeeded()
        guard let scroll = documentView?.enclosingScrollView else { return }
        scroll.layoutSubtreeIfNeeded()
        let clip = scroll.contentView
        // Some PDFKit versions adjust the document view during the first scroll
        // after changing scale. Measure the remaining error from the new layout.
        for _ in 0..<3 {
            let newPoint = clip.convert(convert(anchor.point, from: anchor.page), from: self)
            let target = clip.convert(anchor.target.point(in: readingViewport), from: self)
            let dx = newPoint.x - target.x
            let dy = newPoint.y - target.y
            guard abs(dx) > 0.25 || abs(dy) > 0.25 else { break }
            let bounds = clip.bounds
            let origin = clip.constrainBoundsRect(bounds.offsetBy(dx: dx, dy: dy)).origin
            guard origin != bounds.origin else { break }
            clip.setBoundsOrigin(origin)
            scroll.reflectScrolledClipView(clip)
            scroll.layoutSubtreeIfNeeded()
        }
        didScrollViewport?()
    }

    func revealPageWidth(_ page: PDFPage, preservingPannedPosition: Bool) {
        let frame = convert(page.bounds(for: displayBox), from: page).standardized
        let viewport = readingViewport
        guard !frame.isEmpty, frame.minX < viewport.minX || frame.maxX > viewport.maxX else { return }
        if preservingPannedPosition, frame.minX <= viewport.minX, frame.maxX >= viewport.maxX { return }
        let pageEdge = CGPoint(x: frame.minX, y: viewport.midY)
        let viewportEdge = CGPoint(x: viewport.minX + 8, y: viewport.midY)
        placeViewport(on: page, anchor: convert(pageEdge, to: page), at: viewportEdge)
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

private final class DraftPageOverlay: NSView {
    private struct Drag {
        let draft: DraftMark
        let start: CGPoint
        let frame: CGRect
        let resizing: Bool
    }

    private weak var reader: ReaderPageView?
    private let page: PDFPage
    private var drag: Drag?
    private var candidate: DraftMark?
    var marks: [DraftMark] = [] { didSet { cancelDrag(); needsDisplay = true } }

    init(reader: ReaderPageView, page: PDFPage) {
        self.reader = reader
        self.page = page
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { nil }

    override func hitTest(_ point: NSPoint) -> NSView? {
        mark(at: convert(point, from: superview)) == nil ? nil : self
    }

    override func mouseDown(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        guard let reader, let draft = mark(at: local),
              let frame = try? draft.placement.mark.placement(on: page, rotation: draft.rotation) else { return }
        let resize = reader.selectedDraft == draft.id && nearHandle(local, of: draft)
        reader.selectDraft(draft.id)
        reader.clearSelection()
        window?.makeFirstResponder(reader)
        drag = Drag(draft: draft, start: normalized(local, rotation: draft.rotation), frame: frame, resizing: resize)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let drag else { return }
        let point = normalized(convert(event.locationInWindow, from: nil), rotation: drag.draft.rotation)
        let dx = point.x - drag.start.x
        let dy = point.y - drag.start.y
        if dx == 0, dy == 0 {
            candidate = nil
            needsDisplay = true
            return
        }
        let frame = drag.frame
        let original = drag.draft.placement.mark
        let updated: PDFMark
        if drag.resizing {
            let area = PDFMark.pageSizeMM(on: page, rotation: drag.draft.rotation)
            guard area.width > 0, area.height > 0 else { return }
            let ratio = original.isAspectLocked ? Double(original.sizeMM.height / original.sizeMM.width) : nil
            let pointer = CGPoint(x: frame.maxX + dx, y: frame.maxY + dy)
            let size = PDFMark.resized(from: frame, to: pointer, area: area, ratio: ratio)
            updated = original.positioned(at: CGPoint(x: frame.minX + size.width / (2 * area.width),
                                                      y: frame.minY + size.height / (2 * area.height)),
                                          width: size.width, height: original.heightMM != nil ? Double(size.height) : nil)
        } else {
            let center = CGPoint(x: min(1 - frame.width / 2, max(frame.width / 2, frame.midX + dx)),
                                 y: min(1 - frame.height / 2, max(frame.height / 2, frame.midY + dy)))
            updated = original.positioned(at: center)
        }
        guard let geometry = try? updated.pageGeometry(on: page, rotation: drag.draft.rotation) else { return }
        candidate = DraftMark(id: drag.draft.id,
                              placement: PlacedPDFMark(mark: updated, pageIndex: drag.draft.placement.pageIndex),
                              sources: drag.draft.sources, bounds: geometry.bounds, rotation: geometry.rotation)
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        let updated = candidate
        let previous = drag?.draft.bounds
        cancelDrag()
        if let updated, updated.bounds != previous { reader?.didCommitDraft?(updated) }
    }

    @discardableResult
    func cancelDrag() -> Bool {
        guard drag != nil || candidate != nil else { return false }
        drag = nil
        candidate = nil
        needsDisplay = true
        return true
    }

    private func localPoint(_ point: CGPoint) -> CGPoint {
        guard let reader else { return .zero }
        return convert(reader.convert(point, from: page), from: reader)
    }

    private func pagePoint(_ local: CGPoint) -> CGPoint {
        guard let reader else { return .zero }
        return reader.convert(convert(local, to: reader), to: page)
    }

    private func normalized(_ local: CGPoint, rotation: Int) -> CGPoint {
        PDFMark.normalizedPoint(pagePoint(local), in: page.bounds(for: .cropBox), rotation: rotation)
    }

    private func mark(at point: CGPoint) -> DraftMark? {
        if let selected = marks.first(where: { $0.id == reader?.selectedDraft }), nearHandle(point, of: selected) {
            return selected
        }
        let coordinate = pagePoint(point)
        return marks.last { $0.bounds.contains(coordinate) }
    }

    private func nearHandle(_ point: CGPoint, of draft: DraftMark) -> Bool {
        let corner = handle(of: draft)
        return abs(point.x - corner.x) <= 8 && abs(point.y - corner.y) <= 8
    }

    private func handle(of draft: DraftMark) -> CGPoint {
        let bounds = draft.bounds
        switch draft.rotation {
        case 90: return localPoint(CGPoint(x: bounds.minX, y: bounds.maxY))
        case 180: return localPoint(CGPoint(x: bounds.minX, y: bounds.minY))
        case 270: return localPoint(CGPoint(x: bounds.maxX, y: bounds.minY))
        default: return localPoint(CGPoint(x: bounds.maxX, y: bounds.maxY))
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard !marks.isEmpty, let reader, let context = NSGraphicsContext.current?.cgContext else { return }
        let origin = localPoint(.zero)
        let x = localPoint(CGPoint(x: 1, y: 0))
        let y = localPoint(CGPoint(x: 0, y: 1))
        context.saveGState()
        context.concatenate(CGAffineTransform(a: x.x - origin.x, b: x.y - origin.y,
                                              c: y.x - origin.x, d: y.y - origin.y,
                                              tx: origin.x, ty: origin.y))
        let displayed = marks.map { $0.id == candidate?.id ? candidate ?? $0 : $0 }
        for draft in displayed {
            let mark = draft.placement.mark
            let sideways = draft.rotation % 180 != 0
            let width = sideways ? draft.bounds.height : draft.bounds.width
            let height = sideways ? draft.bounds.width : draft.bounds.height
            context.saveGState()
            context.translateBy(x: draft.bounds.midX, y: draft.bounds.midY)
            context.rotate(by: CGFloat(draft.rotation) * .pi / 180)
            context.setAlpha(mark.opacity)
            context.draw(mark.image, in: CGRect(x: -width / 2, y: -height / 2, width: width, height: height))
            context.restoreGState()
        }
        context.restoreGState()
        if let selected = displayed.first(where: { $0.id == reader.selectedDraft }) {
            let a = localPoint(selected.bounds.origin)
            let b = localPoint(CGPoint(x: selected.bounds.maxX, y: selected.bounds.maxY))
            NSColor.controlAccentColor.setStroke()
            NSBezierPath(rect: CGRect(x: min(a.x, b.x), y: min(a.y, b.y),
                                      width: abs(a.x - b.x), height: abs(a.y - b.y))).stroke()
            NSColor.controlAccentColor.setFill()
            let corner = handle(of: selected)
            CGRect(x: corner.x - 3, y: corner.y - 3, width: 6, height: 6).fill()
        }
    }
}

func pdfFileURLs(_ sender: NSDraggingInfo) -> [URL] {
    let options: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
    let urls = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: options) as? [URL]
    return (urls ?? []).filter { $0.pathExtension.lowercased() == "pdf" }
}
