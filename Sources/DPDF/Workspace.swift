import AppKit
import CoreFoundation
import PDFKit
import UniformTypeIdentifiers

private final class PageEditModePicker: NSPopUpButton {
    let sourcePages = NSTextField()
    var mode: PageEditMode { PageEditMode.allCases[indexOfSelectedItem] }

    init(mode: PageEditMode) {
        super.init(frame: .zero, pullsDown: false)
        addItems(withTitles: PageEditMode.allCases.map(\.rawValue))
        selectItem(withTitle: mode.rawValue)
        target = self
        action = #selector(updateSourcePages)
        sourcePages.setAccessibilityLabel("Source page numbers")
        sourcePages.placeholderString = "Blank means all pages"
        updateSourcePages()
    }

    required init?(coder: NSCoder) { nil }

    @objc private func updateSourcePages() {
        sourcePages.isEnabled = mode.usesExternalFile
        sourcePages.stringValue = mode == .replace ? "1" : ""
    }
}

enum ReaderAppearance: String, CaseIterable {
    case system = "System"
    case light = "Light"
    case dark = "Dark"

    var appearance: NSAppearance? {
        switch self {
        case .system: return nil
        case .light: return NSAppearance(named: .aqua)
        case .dark: return NSAppearance(named: .darkAqua)
        }
    }
}

private extension UserDefaults {
    func storedBoolean(forKey key: String) -> Bool? {
        guard let value = object(forKey: key) as? NSNumber,
              CFGetTypeID(value) == CFBooleanGetTypeID() else { return nil }
        return value.boolValue
    }
}

private struct MarkPlacementInput {
    let prepared: CGImage
    let archived: CGImage?
    let originalBytes: Data?
    let sources: [PDFSource]
    let saved: SavedMark?
}

final class Workspace: NSObject, NSMenuItemValidation, NSOutlineViewDataSource, NSOutlineViewDelegate {
    private static let layoutModes: [PDFDisplayMode] = [.singlePage, .singlePageContinuous, .twoUp]
    private let preferences: UserDefaults?
    private var preferredLayout: PDFDisplayMode = .singlePageContinuous
    private var readerAppearance: ReaderAppearance = .system
    private(set) var preferredPrintFit = true
    let window = ReaderWindow(
        contentRect: NSRect(x: 0, y: 0, width: 1080, height: 760),
        styleMask: [.titled, .closable, .miniaturizable, .resizable],
        backing: .buffered,
        defer: false
    )

    private(set) var tabs: [ReaderTab] = []
    private(set) var active: ReaderTab?
    private let root = NSStackView()
    private let empty = FileDropView()
    private let reader = NSStackView()
    let tabStrip = TabStrip()
    private let canvas = NSView()
    private let sidebar = NSStackView()
    private let pageActions = NSView()
    let thumbnails = PDFThumbnailView()
    private var thumbnailUpdatePending = false
    private let outline = NSOutlineView()
    private let outlineScroll = NSScrollView()
    private let reviewSidebar = ReviewSidebar(frame: .zero)
    private let searchBar = NSStackView()
    private let pageGestureHint = NSTextField(labelWithString: "")
    private let markEditBar = MarkEditBar(frame: .zero)
    let searchField = NSSearchField()
    private let searchStatus = NSTextField(labelWithString: "")
    private var highlightUpdatePending = false
    private let readerStatus = NSTextField(labelWithString: "")
    private let reviewStatus = NSTextField(labelWithString: "")
    private let messageStatus = NSTextField(labelWithString: "")
    private var navigationFeedback: String?
    private let statusBar = NSStackView()
    let pageField = NSTextField()
    private let pageTotal = NSTextField(labelWithString: "")
    let zoomField = NSTextField()
    var markLibrary: MarkLibrary?
    var draftRecovery: DraftRecovery?
    private let recoveryPreferenceKey = "AutomaticallyBackUpDraftMarks"
    private var recoveryEnabled = true
    private let layoutMenu = NSPopUpButton()
    private weak var saveButton: NSButton?
    private weak var shareButton: NSButton?
    private var sharingPicker: NSSharingServicePicker?
    var offerShare: ((URL) -> Void)?
    private var documentControls: [NSControl] = []
    private var searchControls: [NSButton] = []
    private var searchVisible = false
    private var sidebarVisible = true
    private var modalInProgress = false {
        didSet {
            guard oldValue, !modalInProgress, openingFiles else { return }
            // Let the dialog's completion finish using its original tab first.
            DispatchQueue.main.async { [weak self] in self?.resumeReaderOpens() }
        }
    }
    private var activeSaves = 0
    private var draftExports = 0
    private var draftEditingIsBusy: Bool { activeSaves > draftExports }
    private var printExecution: PrintExecution?
    private struct RecoveryOperation {
        let execution: PrintExecution
        let status: String
        let cancellable: Bool
    }
    private var recoveryOperation: RecoveryOperation?
    var recoveryWorkInProgress: Bool { recoveryOperation != nil }
    private var recoveryMessage: String?
    private var presentationJobs: [ObjectIdentifier: PrintExecution] = [:]
    private weak var printOwner: ReaderTab?
    private var discoveringPrinters = false
    private var recentPrinter: RecentPrinter { RecentPrinter(defaults: preferences ?? .standard) }
    private enum ExportKind { case pages, draft }
    private struct CopyExport {
        let tab: ReaderTab
        let kind: ExportKind
        let execution: PrintExecution
    }

    private struct PreparedCopy {
        let staged: PDFStagedWrite
        let signedInputs: [String]

        init(_ staged: PDFStagedWrite, signedInputs: [String] = []) {
            self.staged = staged
            self.signedInputs = signedInputs
        }
    }
    private var copyExports: [ObjectIdentifier: CopyExport] = [:]
    private var helperQuitReply: ((Bool) -> Void)?
    private struct OpenRequest {
        let id = UUID()
        let execution = PrintExecution()
        let url: URL
        let reuseTabPath: String?
        let reservation: PDFSource?
    }
    private var pendingFiles: [OpenRequest] = []
    private var openingFile: OpenRequest?
    private var deferredOpenResult: Result<OpenedPDF, Error>?
    private var openFailureMessage: String?
    private weak var lastTabOpenedInQueue: ReaderTab?
    private let readPDF: (URL) throws -> OpenedPDF
    private let prepareSavedReview: (PDFDocument, PrintExecution) -> Result<ReviewRevisions, Error>?
    var openingFiles: Bool { openingFile != nil || !pendingFiles.isEmpty }
    var protectedReaderSources: [PDFSource] {
        tabs.map { $0.opened.source } + pendingFiles.compactMap(\.reservation) + [openingFile?.reservation].compactMap { $0 }
    }

    override convenience init() { self.init(preferences: nil) }

    init(preferences: UserDefaults?, readPDF: @escaping (URL) throws -> OpenedPDF = { try OpenedPDF(url: $0) },
         prepareSavedReview: @escaping (PDFDocument, PrintExecution) -> Result<ReviewRevisions, Error>? = {
             ReviewRevisions.prepareSaved(in: $0, execution: $1)
         }) {
        self.preferences = preferences
        self.readPDF = readPDF
        self.prepareSavedReview = prepareSavedReview
        super.init()
        if let preferences {
            sidebarVisible = preferences.storedBoolean(forKey: "ReaderSidebarVisible") ?? true
            preferredPrintFit = preferences.storedBoolean(forKey: "PrintFitsPaper") ?? true
            recoveryEnabled = preferences.storedBoolean(forKey: recoveryPreferenceKey) ?? true
            readerAppearance = (preferences.object(forKey: "ReaderAppearance") as? String)
                .flatMap(ReaderAppearance.init) ?? .system
            if let stored = preferences.object(forKey: "ReaderLayout") as? NSNumber,
               CFGetTypeID(stored) != CFBooleanGetTypeID(),
               let layout = Self.layoutModes.first(where: { stored == NSNumber(value: $0.rawValue) }) {
                preferredLayout = layout
            }
        }
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.title = "dPDF"
        window.appearance = readerAppearance.appearance
        window.contentMinSize = NSSize(width: 700, height: 440)
        window.center()
        window.workspace = self
        configureInterface()
        refreshControls()
        NotificationCenter.default.addObserver(
            self, selector: #selector(viewDidChange(_:)), name: .PDFViewPageChanged, object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(viewDidChange(_:)), name: .PDFViewScaleChanged, object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(visiblePagesDidChange(_:)), name: .PDFViewVisiblePagesChanged, object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(visiblePagesDidChange(_:)), name: NSView.boundsDidChangeNotification, object: nil
        )
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    private func configureInterface() {
        let content = NSView()
        window.contentView = content
        root.distribution = .fill
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 0
        pin(root, inside: content)

        let open = button("Open…", action: #selector(openPanel))
        let save = button("Save As…", action: #selector(savePanel), needsDocument: true)
        saveButton = save
        let share = icon("square.and.arrow.up", label: "Share PDF", action: #selector(sharePDF), needsDocument: true)
        shareButton = share
        let sidebarButton = icon("sidebar.left", label: "Toggle sidebar", action: #selector(toggleSidebar))
        let find = icon("magnifyingglass", label: "Find", action: #selector(showFind), needsDocument: true)
        let previous = icon("chevron.left", label: "Previous page", action: #selector(previousPage), needsDocument: true)
        let next = icon("chevron.right", label: "Next page", action: #selector(nextPage), needsDocument: true)
        configure(pageField, label: "Page number", action: #selector(jumpToPage), width: 46)
        configure(zoomField, label: "Zoom percentage", action: #selector(enterZoom), width: 64)
        pageTotal.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        pageTotal.textColor = .secondaryLabelColor

        let print = button("Print…", action: #selector(printDocument), needsDocument: true)
        let savedMarks = button("Saved Marks…", action: #selector(placeSavedMark), needsDocument: true)
        let firstRow = row([open, save, print, share, sidebarButton, find, savedMarks, spacer(),
                            previous, pageField, pageTotal, next])
        addRow(firstRow, to: root)
        separator(in: root)

        layoutMenu.addItems(withTitles: ["Single page", "Continuous", "Two pages"])
        layoutMenu.target = self
        layoutMenu.action = #selector(changeLayout)
        layoutMenu.setAccessibilityLabel("Page layout")
        documentControls.append(layoutMenu)
        let secondRow = row([
            icon("minus", label: "Zoom out", action: #selector(zoomOut), needsDocument: true),
            zoomField,
            icon("plus", label: "Zoom in", action: #selector(zoomIn), needsDocument: true),
            button("Fit Width", action: #selector(fitWidth), needsDocument: true),
            button("Fit Page", action: #selector(fitPage), needsDocument: true),
            button("100%", action: #selector(actualSize), needsDocument: true),
            spacer(), layoutMenu,
            icon("rotate.right", label: "Rotate view clockwise", action: #selector(rotate), needsDocument: true)
        ])
        addRow(secondRow, to: root)
        separator(in: root)
        addRow(tabStrip, to: root)

        searchField.placeholderString = "Find text in this document"
        searchField.sendsWholeSearchString = true
        searchField.target = self
        searchField.action = #selector(submitFind)
        searchField.setAccessibilityLabel("Find text in this document")
        searchStatus.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        searchStatus.textColor = .secondaryLabelColor
        searchStatus.setAccessibilityLabel("Search results")
        searchStatus.setContentCompressionResistancePriority(.required, for: .horizontal)
        searchControls = [
            icon("chevron.up", label: "Previous match", action: #selector(previousMatch)),
            icon("chevron.down", label: "Next match", action: #selector(nextMatch))
        ]
        configureRow(searchBar, items: [searchField, button("Search", action: #selector(restartFind))] + searchControls +
                     [searchStatus, icon("xmark", label: "Close find bar", action: #selector(hideFind))])
        addRow(searchBar, to: root)
        pageGestureHint.textColor = .secondaryLabelColor
        let placementRow = row([pageGestureHint, spacer()])
        placementRow.isHidden = true
        addRow(placementRow, to: root)
        configureMarkEditBar()
        addRow(markEditBar, to: root)

        reader.distribution = .fill
        reader.orientation = .horizontal
        reader.alignment = .top
        reader.spacing = 0
        addRow(reader, to: root)
        configureSidebar()
        reader.addArrangedSubview(sidebar)
        reader.addArrangedSubview(canvas)
        for view in [sidebar, canvas] {
            let height = view.heightAnchor.constraint(equalTo: reader.heightAnchor)
            height.priority = .defaultHigh
            height.isActive = true
        }
        configureStatusBar()

        empty.registerForDraggedTypes([.fileURL])
        empty.didDropFiles = { [weak self] in self?.openFiles($0) }
        let title = NSTextField(labelWithString: "Open a PDF")
        title.font = .systemFont(ofSize: 24, weight: .semibold)
        let hint = NSTextField(labelWithString: "Drop a PDF here or choose a file.")
        hint.textColor = .secondaryLabelColor
        let prompt = NSStackView(views: [title, hint, button("Open…", action: #selector(openPanel))])
        prompt.orientation = .vertical
        prompt.alignment = .centerX
        prompt.spacing = 10
        empty.addSubview(prompt)
        prompt.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            prompt.centerXAnchor.constraint(equalTo: empty.centerXAnchor),
            prompt.centerYAnchor.constraint(equalTo: empty.centerYAnchor)
        ])
        pin(empty, inside: canvas)
    }

    private func configureStatusBar() {
        readerStatus.setAccessibilityLabel("Reader status")
        reviewStatus.setAccessibilityLabel("Review status")
        readerStatus.setContentCompressionResistancePriority(.required, for: .horizontal)
        reviewStatus.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        messageStatus.setAccessibilityLabel("Reader message")
        messageStatus.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        for label in [readerStatus, reviewStatus, messageStatus] {
            label.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            label.textColor = .secondaryLabelColor
            label.lineBreakMode = .byTruncatingTail
        }
        configureRow(statusBar, items: [messageStatus, spacer(), readerStatus, reviewStatus])
        statusBar.edgeInsets = NSEdgeInsets(top: 3, left: 12, bottom: 3, right: 12)
        separator(in: root)
        root.addArrangedSubview(statusBar)
        statusBar.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true
        let insets = reviewStatus.alignmentRectInsets
        let horizontalInsets = max(0, insets.left) + max(0, insets.right)
        reviewStatus.widthAnchor.constraint(lessThanOrEqualTo: root.widthAnchor, multiplier: 0.45,
                                            constant: -horizontalInsets).isActive = true
    }

    private func configureSidebar() {
        sidebar.distribution = .fill
        sidebar.orientation = .vertical
        sidebar.alignment = .leading
        sidebar.spacing = 0
        sidebar.widthAnchor.constraint(equalToConstant: 190).isActive = true
        let selector = NSSegmentedControl(
            labels: ["Pages", "Bookmarks", "Review"], trackingMode: .selectOne,
            target: self, action: #selector(changeSidebar)
        )
        selector.controlSize = .small
        selector.setAccessibilityLabel("Reader sidebar section")
        selector.selectedSegment = 0
        addRow(row([selector]), to: sidebar)
        separator(in: sidebar)
        let editPages = button("Edit Pages…", action: #selector(editPages), needsDocument: true)
        editPages.translatesAutoresizingMaskIntoConstraints = false
        pageActions.addSubview(editPages)
        // AppKit aligns the bezel rather than the full frame on some macOS versions.
        let insets = editPages.alignmentRectInsets
        NSLayoutConstraint.activate([
            editPages.leadingAnchor.constraint(equalTo: pageActions.leadingAnchor, constant: max(12, insets.left)),
            editPages.trailingAnchor.constraint(lessThanOrEqualTo: pageActions.trailingAnchor, constant: -max(12, insets.right)),
            editPages.topAnchor.constraint(equalTo: pageActions.topAnchor, constant: 6 + max(0, insets.top)),
            editPages.bottomAnchor.constraint(equalTo: pageActions.bottomAnchor, constant: -6 - max(0, insets.bottom)),
        ])
        addRow(pageActions, to: sidebar)

        thumbnails.thumbnailSize = NSSize(width: 114, height: 140)
        thumbnails.maximumNumberOfColumns = 1
        thumbnails.allowsDragging = false
        thumbnails.backgroundColor = .controlBackgroundColor
        thumbnails.setAccessibilityLabel("Page thumbnails")
        addRow(thumbnails, to: sidebar)

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("Bookmarks"))
        outline.addTableColumn(column)
        outline.outlineTableColumn = column
        outline.headerView = nil
        outline.style = .sourceList
        outline.dataSource = self
        outline.delegate = self
        outline.setAccessibilityLabel("Bookmarks")
        outlineScroll.documentView = outline
        outlineScroll.hasVerticalScroller = true
        outlineScroll.isHidden = true
        addRow(outlineScroll, to: sidebar)
        reviewSidebar.isHidden = true
        addRow(reviewSidebar, to: sidebar)
        reviewSidebar.didSelectRemark = { [weak self] remark in
            guard let self, let active, remark.page.document === active.opened.document else { return }
            cancelPageGesture()
            revealReviewRemark(remark, in: active)
        }
        reviewSidebar.didEditRemark = { [weak self] remark, text in
            self?.withReview { tab, review in
                try review.editRemark(remark, replacingText: text, in: tab.view)
            }
        }
        reviewSidebar.didToggleVisibility = { [weak self] isVisible in
            self?.withReview(allowNew: true, preservingPlacement: true) { tab, review in
                var state = review.state
                state.visible = isVisible
                review.apply(state, to: tab.view)
            }
        }
        reviewSidebar.didStepHistory = { [weak self] undoing in
            if undoing { self?.undoReviewEdit() } else { self?.redoReviewEdit() }
        }
    }

    private func configureMarkEditBar() {
        markEditBar.didApply = { [weak self] size, opacity, locked in
            try self?.resizeSelectedMark(to: size, opacity: opacity, locked: locked)
        }
        markEditBar.didRemove = { [weak self] in
            self?.changeDraft { tab in
                if let index = tab.marks.firstIndex(where: { $0.id == tab.view.selectedDraft }) {
                    tab.removeMark(at: index)
                }
            }
        }
        markEditBar.didUndo = { [weak self] in self?.undoMark() }
        markEditBar.didRedo = { [weak self] in self?.redoMark() }
    }

    private func resizeSelectedMark(to size: CGSize, opacity: Double, locked: Bool) throws {
        guard let tab = active, !modalInProgress, activeSaves == 0,
              let index = tab.marks.firstIndex(where: { $0.id == tab.view.selectedDraft }) else { return }
        let placement = tab.marks[index].placement
        let original = placement.mark
        guard size != original.sizeMM || opacity != original.opacity || locked != original.isAspectLocked else { return }
        let source = try tab.opened.documentForAnnotationPreview()
        guard let page = source.page(at: placement.pageIndex) else { throw PDFMarkError.invalidPlacement }
        let replacement = PDFMark(image: original.image, label: original.label, widthMM: size.width,
                                  heightMM: size.height, opacity: opacity, center: original.center,
                                  aspectLocked: locked)
        try tab.replaceMark(at: index, with: replacement, sourcePage: page)
        rebuildTabs()
        refreshControls()
    }

    func openFiles(_ urls: [URL]) {
        enqueueFiles(urls, reusingExistingTabs: true)
    }

    @objc func openInNewTab() {
        guard !modalInProgress, !openingFiles, let url = active?.opened.url else { return }
        enqueueFiles([url], reusingExistingTabs: false)
    }

    private func enqueueFiles(_ urls: [URL], reusingExistingTabs: Bool) {
        guard !urls.isEmpty else {
            if !openingFiles && !modalInProgress && helperQuitReply == nil { show() }
            return
        }
        if !openingFiles { openFailureMessage = nil }
        var queued = Set(pendingFiles.compactMap(\.reuseTabPath))
        if let path = openingFile?.reuseTabPath { queued.insert(path) }
        for url in urls {
            let reservation = try? PDFSource(reserving: url)
            let path = reusingExistingTabs
                ? (reservation?.openedURL.path ?? (try? url.pdfCanonicalURL().path) ?? url.standardizedFileURL.path)
                : nil
            if let path, !queued.insert(path).inserted { continue }
            pendingFiles.append(OpenRequest(url: url, reuseTabPath: path, reservation: reservation))
        }
        resumeReaderOpens()
    }

    private func resumeReaderOpens() {
        guard !modalInProgress, helperQuitReply == nil else { return }
        if let result = deferredOpenResult {
            deferredOpenResult = nil
            if let request = openingFile { finishOpening(result, from: request.url) }
            openingFile = nil
        }
        guard openingFile == nil else { return }
        if !pendingFiles.isEmpty { show() }
        openNextFile()
    }

    private func openNextFile() {
        while let request = pendingFiles.first {
            pendingFiles.removeFirst()
            if let path = request.reuseTabPath, let tab = tabs.first(where: { $0.opened.source.openedURL.path == path }) {
                lastTabOpenedInQueue = nil
                select(tab)
                continue
            }
            openingFile = request
            refreshReaderStatus()
            DispatchQueue.global(qos: .userInitiated).async { [readPDF, prepareSavedReview, weak self] in
                let result = Result {
                    let opened = try readPDF(request.url)
                    try request.execution.checkPreparation()
                    opened.preparedSavedReview = prepareSavedReview(opened.document, request.execution)
                    try request.execution.checkPreparation()
                    return opened
                }
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.openingFile?.id == request.id else { return }
                    self.deferredOpenResult = result
                    self.resumeReaderOpens()
                }
            }
            return
        }
        if let tab = lastTabOpenedInQueue {
            lastTabOpenedInQueue = nil
            select(tab)
        }
        refreshReaderStatus()
    }

    private func discardReaderOpens() {
        openingFile?.execution.cancelPreparation()
        pendingFiles.removeAll()
        openingFile = nil
        deferredOpenResult = nil
        openFailureMessage = nil
        lastTabOpenedInQueue = nil
    }

    private func finishOpening(_ result: Result<OpenedPDF, Error>, from url: URL) {
        do {
            let opened = try result.get()
            if unlock(opened) {
                let showImmediately = active == nil || pendingFiles.isEmpty
                let tab = try addTab(opened, selectOnOpen: showImmediately, prepareInBackground: true)
                // Keep the displayed reader usable while a batch adds background tabs.
                lastTabOpenedInQueue = showImmediately ? nil : tab
            }
        } catch {
            openFailureMessage = "Could not open \(url.lastPathComponent). \(error.localizedDescription)"
        }
    }

    @discardableResult
    func addTab(_ opened: OpenedPDF, recoveryID: UUID = UUID(),
                recoveredMarks: [(PlacedPDFMark, [PDFSource])] = [], recoveredReview: Data? = nil,
                readingPosition: ReaderTab.ReadingPosition? = nil, selectOnOpen: Bool = true,
                prepareInBackground: Bool = false) throws -> ReaderTab {
        guard !opened.document.isLocked, opened.document.pageCount > 0 else {
            throw PDFError.invalidDocument
        }
        // Recovery restores drafts onto the final coordinate system before a tab becomes editable.
        let deferPresentation = prepareInBackground && recoveredMarks.isEmpty && recoveredReview == nil
        let tab = ReaderTab(opened, recoveryID: recoveryID, preparePresentation: !deferPresentation)
        if deferPresentation { preparePresentation(for: tab) }
        if tab.view.displayMode != preferredLayout { tab.setLayout(preferredLayout) }
        tab.pendingReadingPosition = readingPosition
        if !recoveredMarks.isEmpty { try tab.restoreMarks(recoveredMarks) }
        if let recoveredReview { try tab.restoreReview(recoveredReview) }
        tab.didChangeDraft = { [weak self, weak tab] in
            guard let self, let tab else { return }
            self.checkpoint(tab)
            if self.active === tab {
                self.refreshReviewSidebar()
                self.refreshMarkEditBar()
                self.refreshReaderStatus()
            }
        }
        tab.search.didUpdate = { [weak self, weak tab] selection in
            guard let self, let tab, active === tab else { return }
            if let selection { tab.reveal(selection) }
            tab.highlightMatches()
            refreshFind()
        }
        tab.view.registerForDraggedTypes([.fileURL])
        tab.view.didDropFiles = { [weak self] in self?.openFiles($0) }
        tab.view.didRequestPage = { [weak tab] direction in tab?.move(direction) }
        tab.view.didScrollViewport = { [weak self] in self?.scheduleHighlightUpdate() }
        tab.view.didSelectDraft = { [weak self, weak tab] in
            if let self, self.active === tab { self.refreshMarkEditBar() }
        }
        tab.view.didCommitDraft = { [weak tab, weak self] draft in
            guard let self, let tab, !self.modalInProgress else { return }
            tab.commitReaderEdit(draft)
            self.rebuildTabs()
            self.refreshControls()
        }
        tab.view.didRemoveDraft = { [weak tab, weak self] id in
            guard let self, let tab, !self.modalInProgress,
                  let index = tab.marks.firstIndex(where: { $0.id == id }) else { return }
            tab.removeMark(at: index)
            self.rebuildTabs()
            self.refreshControls()
        }
        tabs.append(tab)
        if selectOnOpen { select(tab) } else { rebuildTabs() }
        return tab
    }

    private static let presentationQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "si.idz.dpdf.macos.reader-presentation"
        queue.qualityOfService = .userInitiated
        queue.maxConcurrentOperationCount = 2
        return queue
    }()

    private func preparePresentation(for tab: ReaderTab, retry: Bool = false) {
        let execution = PrintExecution()
        guard let work = tab.opened.readerPresentationWork(execution: execution, retry: retry) else { return }
        tab.presentationExecution?.cancelPreparation()
        tab.presentationExecution = execution
        let id = ObjectIdentifier(execution)
        presentationJobs[id] = execution
        Self.presentationQueue.addOperation { [weak self, weak tab] in
            let presentation = work()
            let review = presentation.flatMap {
                ReviewRevisions.prepareSaved(in: $0.document, units: $0.units, execution: execution)
            }
            let runLoop = CFRunLoopGetMain()
            let modes = [RunLoop.Mode.default.rawValue, RunLoop.Mode.modalPanel.rawValue] as CFArray
            CFRunLoopPerformBlock(runLoop, modes) { [weak self, weak tab] in
                guard let self else { return }
                self.presentationJobs.removeValue(forKey: id)
                defer { self.finishHelperQuit() }
                guard let tab, tab.presentationExecution === execution,
                      tabs.contains(where: { $0 === tab }) else { return }
                tab.presentationExecution = nil
                if let presentation, !execution.wasCancelled, tab.marks.isEmpty, !tab.hasReviewDraft {
                    if active === tab { thumbnails.pdfView = nil }
                    tab.installReaderPresentation(presentation, review: review)
                    if active === tab {
                        outline.reloadData()
                        updateThumbnails()
                    }
                }
                if active === tab { refreshControls() }
            }
            CFRunLoopWakeUp(runLoop)
        }
    }

    @objc func retryPageSizes() {
        guard let tab = active, canRetryPageSizes(in: tab) else { return }
        cancelPageGesture()
        preparePresentation(for: tab, retry: true)
        refreshReaderStatus()
    }

    private func canRetryPageSizes(in tab: ReaderTab) -> Bool {
        !modalInProgress && helperQuitReply == nil && activeSaves == 0 &&
            tab.marks.isEmpty && !tab.hasReviewDraft && tab.opened.needsReaderPresentation && tab.opened.assemblyTool != nil
    }

    func show() {
        window.makeKeyAndOrderFront(nil)
    }

    func select(_ tab: ReaderTab) {
        if active !== tab {
            navigationFeedback = nil
            let cancelledField = pageField.abortEditing() || zoomField.abortEditing()
            let cancelledSearchEdit = searchField.abortEditing()
            if let active {
                active.search.cancelPendingSearch()
                active.view.cancelViewportAnchors()
                cancelPageGesture()
                active.view.removeFromSuperview()
            }
            thumbnails.pdfView = nil
            active = tab
            pin(tab.view, inside: canvas)
            outline.reloadData()
            searchField.stringValue = tab.search.query
            if cancelledField || cancelledSearchEdit || !searchVisible { window.makeFirstResponder(tab.view) }
        }
        rebuildTabs()
        refreshControls()
        root.layoutSubtreeIfNeeded()
        tab.view.documentView?.enclosingScrollView?.contentView.postsBoundsChangedNotifications = true
        tab.refit()
        if tab.pendingReadingPosition != nil {
            tab.restorePendingReadingPosition()
            refreshControls()
        }
        tab.highlightMatches()
        if tab.hasReview, !tab.reviewWasOpened {
            DispatchQueue.main.async { [weak self, weak tab] in
                guard let self, let tab, active === tab else { return }
                _ = tab.review
                refreshReviewSidebar()
                refreshReaderStatus()
            }
        }
        updateThumbnails()
    }

    func close(_ tab: ReaderTab) {
        guard !modalInProgress, let index = tabs.firstIndex(where: { $0 === tab }) else { return }
        if (!tab.marks.isEmpty || tab.hasReviewDraft),
           !confirmDiscardDrafts("Close \(tab.opened.url.lastPathComponent) and discard its drafts?") { return }
        if tab === active { cancelPageGesture() }
        if lastTabOpenedInQueue === tab { lastTabOpenedInQueue = nil }
        if printOwner === tab { printExecution?.cancelPreparation() }
        for job in copyExports.values where job.tab === tab { job.execution.cancelPreparation() }
        draftRecovery?.discardLater(tab.recoveryID) { [weak self] failure in
            guard let self, let failure else { return }
            recoveryMessage = "Could not remove the closed tab's recovery draft. \(failure)"
            refreshReaderStatus()
        }
        tab.presentationExecution?.cancelPreparation()
        tab.presentationExecution = nil
        tab.search.cancel()
        tabs.remove(at: index)
        if active === tab {
            if !tabs.isEmpty {
                select(tabs[min(index, tabs.count - 1)])
                return
            }
            tab.view.removeFromSuperview()
            active = nil
            thumbnails.pdfView = nil
            outline.reloadData()
            searchVisible = false
        }
        rebuildTabs()
        refreshControls()
    }

    func cycleTabs(_ direction: Int) {
        guard let active, let index = tabs.firstIndex(where: { $0 === active }) else { return }
        select(tabs[(index + direction + tabs.count) % tabs.count])
    }

    private func rebuildTabs() {
        tabStrip.update(tabs, active: active, select: { [weak self] in self?.select($0) },
                        close: { [weak self] in self?.close($0) })
    }

    private func unlock(_ opened: OpenedPDF) -> Bool {
        guard opened.document.isLocked else { return true }
        let wasModal = modalInProgress
        modalInProgress = true
        defer { modalInProgress = wasModal }
        return PDFPasswordPrompt(opened).run()
    }

    @objc func openPanel() {
        guard !modalInProgress else { return }
        show()
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.pdf]
        panel.allowsMultipleSelection = true
        modalInProgress = true
        panel.beginSheetModal(for: window) { [weak self] result in
            guard let self else { return }
            modalInProgress = false
            if result == .OK { openFiles(panel.urls) }
        }
    }

    @objc func savePanel() {
        saveCopy { panel, selected in
            panel.beginSheetModal(for: window) { response in
                selected(response == .OK ? panel.url : nil)
            }
        }
    }

    func saveCopy(completion: ((Result<Void, Error>) -> Void)? = nil,
                  chooseDestination: (NSSavePanel, @escaping (URL?) -> Void) -> Void) {
        guard let active, !modalInProgress, activeSaves == 0 else { return }
        let hasReviewDraft = active.hasReviewDraft
        let savingDraft = hasReviewDraft || !active.marks.isEmpty
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.pdf]
        panel.canCreateDirectories = true
        panel.directoryURL = active.opened.url.deletingLastPathComponent()
        let suffix = hasReviewDraft ? " review.pdf" : savingDraft ? " marked.pdf" : " copy.pdf"
        panel.nameFieldStringValue = active.opened.url.deletingPathExtension().lastPathComponent + suffix
        modalInProgress = true
        if savingDraft, !confirmEditedCopy(of: active.opened) {
            modalInProgress = false
            return
        }
        chooseDestination(panel) { [weak self] destination in
            guard let self else { return }
            modalInProgress = false
            guard let url = destination else { return }
            if !savingDraft {
                writeCopy(of: active, to: url, completion: completion)
            } else {
                do {
                    try writeMarkedCopy(of: active, to: url, allowUnencryptedOutput: active.opened.document.isEncrypted,
                                        completion: completion)
                } catch {
                    if let completion { completion(.failure(error)) }
                    else { presentError("Could not save \(url.lastPathComponent)", error: error) }
                }
            }
        }
    }

    @objc func printDocument() { choosePrintSettings() }

    @objc func quickPrintDocument() { discoverQuickPrintPrinters() }

    func discoverQuickPrintPrinters(executable: URL? = Bundle.main.executableURL,
                                    presentSettings: @escaping (NSAlert) -> NSApplication.ModalResponse = { $0.runModal() }) {
        guard let tab = active, !modalInProgress, activeSaves == 0 else { return }
        guard tab.marks.isEmpty, !tab.hasReviewDraft else {
            presentError("Unsaved PDF drafts", error: PDFMarkError.draftsRequireExport)
            return
        }
        guard let executable else {
            choosePrintSettings(discovery: PrintQueueDiscovery(queues: [], defaultID: nil), presentSettings: presentSettings)
            return
        }
        performPrintWork(cancellingOnCloseOf: tab, discoveringPrinters: true, {
            try PrintQueueDiscovery.load(using: executable, execution: $0)
        }) { [weak tab] workspace, result, quitting in
            guard !quitting, let tab, workspace.active === tab else { return }
            do {
                workspace.choosePrintSettings(discovery: try result.get(), presentSettings: presentSettings)
            } catch PrintError.cancelled {
                return
            } catch {
                workspace.choosePrintSettings(discovery: PrintQueueDiscovery(queues: [], defaultID: nil),
                                              presentSettings: presentSettings)
            }
        }
    }

    func choosePrintSettings(discovery: PrintQueueDiscovery? = nil,
                             presentSettings: (NSAlert) -> NSApplication.ModalResponse = { $0.runModal() },
                             submit: ((NativePrint.Preparation) -> Void)? = nil,
                             presentNativePrint: ((NativePrint, [PDFSource]) throws -> Void)? = nil,
                             quickPrintSpooler: URL = URL(fileURLWithPath: "/usr/bin/lp")) {
        guard let active, !modalInProgress, activeSaves == 0 else { return }
        guard active.marks.isEmpty, !active.hasReviewDraft else {
            presentError("Unsaved PDF drafts", error: PDFMarkError.draftsRequireExport)
            return
        }
        modalInProgress = true
        defer { modalInProgress = false }

        let scope = NSPopUpButton()
        scope.addItems(withTitles: ["All Pages", "Current Page (\(active.pageNumber))", "Page Ranges"])
        let ranges = NSTextField()
        ranges.placeholderString = "Ranges, e.g. 1–3,7"
        ranges.setAccessibilityLabel("Page ranges")
        ranges.widthAnchor.constraint(greaterThanOrEqualToConstant: 170).isActive = true
        let scaling = NSPopUpButton()
        scaling.addItems(withTitles: ["Fit to Paper", "Actual Size"])
        scaling.selectItem(at: preferredPrintFit ? 0 : 1)
        let quick = discovery != nil
        let queues = discovery?.queues ?? []
        let queue = NSPopUpButton()
        let fallback = recentPrinter.quickPrintFallback
        let defaultTitle = "System Default"
        let otherTitle = "Other Printer…"
        if quick {
            queue.setAccessibilityLabel("Printer")
            let names = Dictionary(grouping: queues, by: \.displayName)
            queue.addItem(withTitle: defaultTitle)
            for item in queues {
                let needsID = names[item.displayName]?.count != 1 || [defaultTitle, otherTitle].contains(item.displayName)
                queue.addItem(withTitle: needsID ? "\(item.displayName) (\(item.id))" : item.displayName)
            }
            queue.addItem(withTitle: otherTitle)
            switch fallback {
            case .systemDefault?: queue.selectItem(at: 0)
            case .manual?: queue.selectItem(at: queue.numberOfItems - 1)
            default:
                let preferredID = recentPrinter.queue(among: queues)?.id ?? discovery?.defaultID
                if let index = queues.firstIndex(where: { $0.id == preferredID }) {
                    queue.selectItem(at: index + 1)
                }
            }
        }
        let settings = NSAlert()
        settings.messageText = (quick ? "Quick Print " : "Print ") + active.opened.url.lastPathComponent
        if quick {
            settings.informativeText = queues.isEmpty ? "No printers were discovered. Use System Default or enter a CUPS queue name."
                : "Choose a printer, pages, and scaling."
        } else {
            settings.informativeText = "Choose pages and scaling before opening the macOS print dialog."
        }
        let controls = NSStackView(views: (quick ? [queue] : []) + [scope, ranges, scaling])
        controls.orientation = .vertical
        controls.alignment = .leading
        controls.spacing = 8
        settings.accessoryView = controls
        controls.frame.size = controls.fittingSize
        settings.addButton(withTitle: quick ? "Print" : "Continue")
        settings.addButton(withTitle: "Cancel")

        while presentSettings(settings) == .alertFirstButtonReturn {
            let pages: PDFPageSelection
            switch scope.indexOfSelectedItem {
            case 1: pages = .current(active.pageNumber)
            case 2: pages = .ranges(ranges.stringValue)
            default: pages = .all
            }
            do {
                let fit = scaling.indexOfSelectedItem == 0
                let hasReview = active.hasReview
                let reviewState = hasReview && active.reviewWasOpened ? try? active.review.get().state : nil
                let useSavedReviewState = hasReview && !active.reviewWasOpened
                let owner = hasReview ? active : nil
                if quick {
                    let destination: QuickPrint.Destination
                    switch queue.indexOfSelectedItem {
                    case 0:
                        destination = .systemDefault
                    case queue.numberOfItems - 1:
                        _ = try pages.indices(count: active.opened.document.pageCount)
                        guard let name = chooseManualPrintQueue(initial: fallback?.queueID ?? "", present: presentSettings)
                        else { return }
                        destination = .manual(name)
                    default:
                        let index = queue.indexOfSelectedItem - 1
                        guard queues.indices.contains(index) else { throw PrintError.unsupportedDestination }
                        destination = .installed(queues[index].id)
                    }
                    let job = try QuickPrint(opened: active.opened, pages: pages, fit: fit, queue: destination.queueID,
                                             reviewState: reviewState, useSavedReviewState: useSavedReviewState)
                    rememberPrintScaling(fit: fit)
                    submitQuickPrint(job, to: destination, among: queues, spooler: quickPrintSpooler,
                                     cancellingOnCloseOf: owner)
                    return
                }
                let job = try NativePrint.Preparation(opened: active.opened, pages: pages, fit: fit,
                                                      reviewState: reviewState, useSavedReviewState: useSavedReviewState)
                if let submit { submit(job) }
                else { submitNativePrint(job, cancellingOnCloseOf: owner, present: presentNativePrint) }
                return
            } catch let error as PrintError {
                switch error {
                case .invalidRange, .invalidPageSize:
                    settings.informativeText = error.localizedDescription
                default:
                    presentError("Could not print", error: error)
                    return
                }
            } catch {
                presentError("Could not print", error: error)
                return
            }
        }
    }

    private func chooseManualPrintQueue(initial: String, present: (NSAlert) -> NSApplication.ModalResponse) -> String? {
        let prompt = NSAlert()
        prompt.messageText = "Other Printer"
        prompt.informativeText = "Enter the CUPS queue name."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 250, height: 24))
        field.stringValue = initial
        field.setAccessibilityLabel("CUPS queue name")
        prompt.accessoryView = field
        prompt.addButton(withTitle: "Print")
        prompt.addButton(withTitle: "Cancel")
        prompt.window.initialFirstResponder = field
        while present(prompt) == .alertFirstButtonReturn {
            let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty, !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) { return name }
            prompt.informativeText = "Enter a nonempty CUPS queue name on one line."
        }
        return nil
    }

    func submitQuickPrint(_ job: QuickPrint, to destination: QuickPrint.Destination, among queues: [PrintQueue],
                          spooler: URL = URL(fileURLWithPath: "/usr/bin/lp"), cancellingOnCloseOf owner: ReaderTab? = nil) {
        performPrintWork(cancellingOnCloseOf: owner, {
            try job.submit(execution: $0, spooler: spooler)
        }) { workspace, result, quitting in
            workspace.finishQuickPrint(result, to: destination, among: queues, quitting: quitting)
        }
    }

    func submitNativePrint(_ job: NativePrint.Preparation, info: NSPrintInfo = .shared,
                           cancellingOnCloseOf owner: ReaderTab? = nil,
                           present: ((NativePrint, [PDFSource]) throws -> Void)? = nil) {
        performPrintWork(cancellingOnCloseOf: owner, { try job.prepare(execution: $0) }) { workspace, result, quitting in
            guard !quitting else { return }
            workspace.modalInProgress = true
            defer { workspace.modalInProgress = false }
            do {
                let print = try NativePrint(prepared: result.get(), info: info, recentPrinter: workspace.recentPrinter)
                let sourcesAtDialog = [job.source] + workspace.protectedReaderSources
                if let present {
                    try present(print, sourcesAtDialog)
                } else {
                    guard print.chooseDestination() else { return }
                    workspace.rememberPrintScaling(fit: job.fit)
                    try print.run(protecting: sourcesAtDialog,
                                  checkingNewSources: { workspace.protectedReaderSources }) {
                        let panel = NSSavePanel()
                        panel.allowedContentTypes = [.pdf]
                        panel.nameFieldStringValue = job.title + " print.pdf"
                        return panel.runModal() == .OK ? panel.url : nil
                    }
                }
            } catch PrintError.cancelled {
                return
            } catch {
                workspace.presentError("Could not print", error: error)
            }
        }
    }

    private func performPrintWork<Value: Sendable>(cancellingOnCloseOf owner: ReaderTab?, discoveringPrinters: Bool = false,
                                                   _ work: @escaping (PrintExecution) throws -> Value,
                                                   completion: @escaping (Workspace, Result<Value, Error>, Bool) -> Void) {
        guard printExecution == nil else { return }
        let execution = PrintExecution()
        printExecution = execution
        printOwner = owner
        self.discoveringPrinters = discoveringPrinters
        activeSaves += 1
        refreshControls()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result { try work(execution) }
            // AppKit runs the modal-panel mode while an application quit is deferred.
            let runLoop = CFRunLoopGetMain()
            let modes = [RunLoop.Mode.default.rawValue, RunLoop.Mode.modalPanel.rawValue] as CFArray
            CFRunLoopPerformBlock(runLoop, modes) { [weak self] in
                guard let self else { return }
                self.printExecution = nil
                self.printOwner = nil
                self.discoveringPrinters = false
                self.activeSaves -= 1
                self.refreshControls()
                completion(self, execution.wasCancelled ? .failure(PrintError.cancelled) : result, self.helperQuitReply != nil)
                self.finishHelperQuit()
            }
            CFRunLoopWakeUp(runLoop)
        }
    }

    private func finishQuickPrint(_ result: Result<String, Error>, to destination: QuickPrint.Destination,
                                  among queues: [PrintQueue], quitting: Bool) {
        do {
            let id = try result.get()
            recentPrinter.rememberQuickPrint(destination, among: queues)
            if !quitting {
                let alert = NSAlert()
                alert.messageText = "Print job submitted"
                let name = destination.queueID.map { id in queues.first(where: { $0.id == id })?.displayName ?? id }
                    ?? "The system default printer"
                alert.informativeText = "\(name) accepted job \(id)."
                alert.beginSheetModal(for: window)
            }
        } catch PrintError.cancelled {
            // The print command never started.
        } catch let error as PrintError {
            if case .unconfirmed = error {
                presentError("Quick Print could not confirm submission", error: error)
            } else {
                presentError("Could not print", error: error)
            }
        } catch {
            presentError("Could not print", error: error)
        }
    }

    @objc func editPages() { runPageEditor(choosing: choosePageEditDestination) }

    func runPageEditor(choosingInputs: ((PageEditMode) -> [URL]?)? = nil, choosing destination: (OpenedPDF) -> URL?) {
        guard let active, !modalInProgress, activeSaves == 0 else { return }
        guard active.marks.isEmpty, !active.hasReviewDraft else {
            presentError("Unsaved PDF drafts", error: PDFMarkError.draftsRequireExport)
            return
        }
        let original = active.opened
        guard original.document.allowsDocumentAssembly else {
            presentError("Could not edit pages", error: PageEditError.restricted)
            return
        }
        let current = active.pageNumber
        modalInProgress = true
        defer { modalInProgress = false }

        let pending = active.pendingPageEditorSettings
        let action = PageEditModePicker(mode: pending?.mode ?? .extract)
        let pages = NSTextField(string: pending?.pages ?? String(current))
        pages.setAccessibilityLabel("Page numbers or order")
        let incoming = action.sourcePages
        if let pending { incoming.stringValue = pending.sourcePages }
        for field in [pages, incoming] {
            field.widthAnchor.constraint(greaterThanOrEqualToConstant: 170).isActive = true
        }
        let controls = NSStackView(views: [
            action, NSTextField(labelWithString: "Pages, order, or target"), pages,
            NSTextField(labelWithString: "Source pages for Insert, Replace, or Append"), incoming
        ])
        controls.orientation = .vertical
        controls.alignment = .leading
        controls.spacing = 6

        let alert = NSAlert()
        alert.messageText = "Edit Pages"
        alert.informativeText = "Enter ranges such as 3–5,1–2, or a target page for Insert or Replace. A blank range selects every page."
        alert.accessoryView = controls
        controls.frame.size = controls.fittingSize
        alert.addButton(withTitle: "Continue")
        alert.addButton(withTitle: "Cancel")
        while alert.runModal() == .alertFirstButtonReturn {
            let mode = action.mode
            let range = pages.stringValue
            if mode != .reorder || range != String(current) {
                do {
                    try PageEdit(mode: mode, pages: range, sourcePages: incoming.stringValue, inputs: [])
                        .validateSelection(pageCount: original.document.pageCount)
                } catch {
                    alert.informativeText = error.localizedDescription
                    continue
                }
            }
            preparePageExport(of: active, mode: mode, range: range, sourcePages: incoming.stringValue,
                              current: current, choosingInputs: choosingInputs ?? choosePageEditInputs, choosing: destination)
            return
        }
    }

    private func preparePageExport(of tab: ReaderTab, mode: PageEditMode, range: String, sourcePages: String,
                                   current: Int, choosingInputs: (PageEditMode) -> [URL]?,
                                   choosing destination: (OpenedPDF) -> URL?) {
        let original = tab.opened
        var selectedPages = range
        if mode == .reorder {
            let typed = selectedPages == String(current) ? nil : selectedPages
            guard let order = PageReorderPanel(document: original.document).run(currentPage: current, typedOrder: typed)
            else { return }
            selectedPages = order
        }
        guard confirmEditedCopy(of: original) else { return }
        guard let inputs = mode.usesExternalFile ? choosingInputs(mode) : [],
              let destination = destination(original) else { return }
        let settings = ReaderTab.PageEditorSettings(mode: mode, pages: selectedPages, sourcePages: sourcePages)
        tab.pendingPageEditorSettings = settings
        let complete: (Result<Void, Error>) -> Void = { [weak self, weak tab] result in
            switch result {
            case .success:
                tab?.pendingPageEditorSettings = nil
            case .failure(PDFExportError.cancelled):
                break
            case .failure(let error):
                self?.presentError("Could not save \(destination.lastPathComponent)", error: error)
            }
        }
        startPageExport(of: tab, to: destination, allowUnencryptedOutput: original.document.isEncrypted,
                        completion: complete) { execution in
            let snapshots = try inputs.map {
                try PageInput(url: $0, protectedPDFTool: original.assemblyTool, execution: execution)
            }
            return PageEdit(mode: settings.mode, pages: settings.pages, sourcePages: settings.sourcePages, inputs: snapshots)
        }
    }

    private func choosePageEditInputs(for mode: PageEditMode) -> [URL]? {
        let panel = NSOpenPanel()
        panel.title = "Choose PDF, PNG, or JPEG Files"
        panel.allowedContentTypes = [.data]
        panel.allowsMultipleSelection = mode == .append
        return panel.runModal() == .OK ? panel.urls : nil
    }

    private func choosePageEditDestination(of source: OpenedPDF) -> URL? {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.pdf]
        panel.directoryURL = source.url.deletingLastPathComponent()
        panel.nameFieldStringValue = source.url.deletingPathExtension().lastPathComponent + " edited.pdf"
        return panel.runModal() == .OK ? panel.url : nil
    }

    @objc func cancelPageExport() {
        cancelExports(.pages)
    }

    @objc func cancelDraftExports() {
        cancelExports(.draft)
    }

    private func cancelExports(_ kind: ExportKind) {
        for job in copyExports.values where job.tab === active && job.kind == kind {
            job.execution.cancelPreparation()
        }
    }

    func confirmEditedCopy(of source: OpenedPDF) -> Bool {
        let encrypted = source.document.isEncrypted
        let signed = PDFSignatures.hasSignedFields(in: source.document)
        guard encrypted || signed else { return true }
        if signed {
            var message = "Edits can invalidate existing digital signatures in the copy. The original PDF is preserved."
            if encrypted {
                message += " The edited copy will open without a password."
            }
            return confirmCopyWarning("Existing digital signatures", message: message)
        }
        return confirmCopyWarning("Save an unencrypted edited copy?",
                                  message: "The edited PDF will open without a password. The original keeps its password protection.")
    }

    private func confirmSignedPageInputs(_ names: [String]) -> Bool {
        let subject = names.count == 1 ? "“\(names[0])”" : "\(names.count) selected PDFs"
        return confirmCopyWarning("Existing digital signatures in page inputs",
                                  message: "Importing pages from \(subject) can invalidate digital signatures in the edited copy. The input PDFs are preserved.")
    }

    private func confirmCopyWarning(_ title: String, message: String) -> Bool {
        let wasModal = modalInProgress
        modalInProgress = true
        defer { modalInProgress = wasModal }
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: "Continue")
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn
    }

    @objc func placeMark() {
        runMarkPlacement { try importMarkImage() }
    }

    @objc func pasteMark() {
        runMarkPlacement { try pasteMarkImage(from: .general) }
    }

    private func pasteMarkImage(from clipboard: NSPasteboard, maxPixels: Int = 4096) throws -> MarkPlacementInput {
        for type in [.png, NSPasteboard.PasteboardType(UTType.jpeg.identifier), .tiff] {
            if let data = clipboard.data(forType: type),
               let image = try? ImagePageSource.decodePastedImage(data, maxPixels: maxPixels) {
                return MarkPlacementInput(prepared: image, archived: nil, originalBytes: data, sources: [], saved: nil)
            }
        }
        throw PDFMarkError.invalidClipboard
    }

    @objc func marksStudio() { openMarksStudio(pasteboard: .general) }

    func openMarksStudio(pasteboard: NSPasteboard, selectImage: (() -> URL?)? = nil) {
        guard !modalInProgress, activeSaves == 0 else { return }
        cancelPageGesture()
        do {
            if let (tab, mark, sources, saved) = try prepareStudioPlacement(pasteboard: pasteboard, selectImage: selectImage),
               active === tab {
                try armMarkPlacement(mark, in: tab, protecting: sources, saved: saved)
            }
        } catch {
            presentError("Could not open Marks Studio", error: error)
        }
    }

    private func prepareStudioPlacement(pasteboard: NSPasteboard,
                                        selectImage: (() -> URL?)?) throws -> (ReaderTab, PDFMark, [PDFSource], SavedMark?)? {
        modalInProgress = true
        defer { modalInProgress = false }
        let library = try markLibrary ?? MarkLibrary.local()
        let scan = try library.scan()
        let entries = scan.entries
        let alert = NSAlert()
        alert.messageText = "Marks Studio"
        alert.informativeText = scan.message(entries.isEmpty ? "Import or paste an image to create a saved mark."
            : "Choose a saved mark to edit, or import or paste an image.")
        alert.addButton(withTitle: "Import Image…")
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Paste Image")
        let editResponse = NSApplication.ModalResponse(rawValue: NSApplication.ModalResponse.alertFirstButtonReturn.rawValue + 3)
        let picker = makeSavedMarkPicker(entries, prompt: "Choose a saved mark")
        if !entries.isEmpty {
            alert.addButton(withTitle: "Edit Saved Mark…")
            alert.accessoryView = picker
        }
        let sourceLimit = ImagePageSource.sourceSideLimit
        let input: MarkPlacementInput?
        switch alert.runModal() {
        case .alertFirstButtonReturn: input = try importMarkImage(selectImage: selectImage, maxPixels: sourceLimit)
        case .alertThirdButtonReturn: input = try pasteMarkImage(from: pasteboard, maxPixels: sourceLimit)
        case editResponse:
            let index = picker.indexOfSelectedItem - 1
            guard entries.indices.contains(index) else { return nil }
            input = try loadSavedMark(entries[index], from: library)
        default: return nil
        }
        guard var input else { return nil }
        let original = input.archived ?? input.prepared
        let settings = input.saved?.cleanup ?? MarkImageAdjustments(image: original)
        let studio = MarkStudioPanel(image: original, settings: settings)
        let tab = active
        let canPlace = tab?.opened.document.allowsCommenting == true && tab?.presentationExecution == nil
        let placement = studio.runAsset(saved: input.saved, canPlace: canPlace, replaceSource: { action in
            let replacement: MarkPlacementInput?
            switch action {
            case .importImage: replacement = try importMarkImage(selectImage: selectImage, maxPixels: sourceLimit)
            case .pasteImage: replacement = try pasteMarkImage(from: pasteboard, maxPixels: sourceLimit)
            }
            guard let replacement else { return nil }
            input = replacement
            return replacement.prepared
        }, save: { mark, name, notes, settings in
            try library.saveStudioAsset(mark, name: name, notes: notes, original: input.originalBytes.map { ($0, settings) })
        }, saveSize: { saved, width, height in
            try library.setDefaultSize(width: width, height: height, for: saved)
        })
        guard let tab, let (mark, saved) = placement else { return nil }
        var sources = input.sources
        if let saved, saved.id != input.saved?.id {
            sources.append(try library.image(for: saved).source)
            if let original = try library.original(for: saved) { sources.append(original.source) }
        }
        return (tab, mark, sources, saved)
    }

    func armMarkPlacement(_ mark: PDFMark, in tab: ReaderTab, protecting sources: [PDFSource],
                          saved: SavedMark? = nil) throws {
        guard tab.presentationExecution == nil else { throw PDFMarkError.preparingPageUnits }
        let source = try tab.opened.documentForAnnotationPreview()
        tab.view.armMarkPlacement { [weak self, weak tab] page, point in
            guard let self, let tab, active === tab else { return }
            pageGestureHint.superview?.isHidden = true
            guard !modalInProgress, activeSaves == 0 else { return }
            let index = tab.opened.document.index(for: page)
            let crop = page.bounds(for: .cropBox)
            guard (0..<source.pageCount).contains(index), crop.contains(point),
                  let originalPage = source.page(at: index) else { return }
            let center = PDFMark.normalizedPoint(point, in: crop, rotation: originalPage.rotation)
            do {
                try tab.addMark(mark.positioned(at: center), pageIndex: index, sourcePage: originalPage,
                                protecting: sources)
                tab.view.selectDraft(tab.marks.last?.id)
                recordMarkUse(saved)
                rebuildTabs()
                refreshControls()
            } catch {
                presentError("Could not place mark", error: error)
            }
        }
        pageGestureHint.stringValue = "Click a page to place the mark. Press Esc to cancel."
        pageGestureHint.superview?.isHidden = false
        window.makeFirstResponder(tab.view)
    }

    private func makeSavedMarkPicker(_ entries: [SavedMark], prompt: String? = nil) -> NSPopUpButton {
        let picker = NSPopUpButton()
        let menu = NSMenu()
        menu.autoenablesItems = false
        if let prompt { menu.addItem(withTitle: prompt, action: nil, keyEquivalent: "").isEnabled = false }
        for entry in entries {
            let item = menu.addItem(withTitle: savedMarkTitle(entry), action: nil, keyEquivalent: "")
            let used = entry.lastUsed.map { "Last placed \($0.formatted(date: .abbreviated, time: .shortened))" }
            item.toolTip = [entry.notes, used].compactMap { $0 }.joined(separator: "\n")
        }
        picker.menu = menu
        picker.selectItem(at: 0)
        picker.setAccessibilityLabel("Saved mark")
        picker.frame.size = picker.fittingSize
        picker.frame.size.width = min(picker.frame.width, 360)
        return picker
    }

    private func savedMarkTitle(_ entry: SavedMark) -> String {
        let width = entry.widthMM.formatted(.number.precision(.fractionLength(0...2)))
        return "\(entry.name) (\(entry.kind), \(width) mm)"
    }

    @objc func placeSavedMark() {
        runMarkPlacement {
            let library = try markLibrary ?? MarkLibrary.local()
            let scan = try library.scan()
            let entries = scan.entries
            let alert = NSAlert()
            alert.messageText = "Saved Signatures and Stamps"
            alert.addButton(withTitle: entries.isEmpty ? "Import Image…" : "Place on PDF…")
            alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1B}"
            if entries.isEmpty {
                alert.informativeText = scan.message(scan.unavailable.isEmpty
                    ? "Import an image to add your first saved mark." : "Import an image to create a new mark.")
                return alert.runModal() == .alertFirstButtonReturn ? try importMarkImage() : nil
            }
            if entries.count == 1, let entry = entries.first {
                alert.informativeText = scan.message(savedMarkTitle(entry))
                return alert.runModal() == .alertFirstButtonReturn ? try loadSavedMark(entry, from: library) : nil
            }
            alert.informativeText = scan.message("Choose a saved mark to place at its preferred size.")
            let picker = makeSavedMarkPicker(entries)
            alert.accessoryView = picker
            guard alert.runModal() == .alertFirstButtonReturn,
                  entries.indices.contains(picker.indexOfSelectedItem) else { return nil }
            return try loadSavedMark(entries[picker.indexOfSelectedItem], from: library)
        }
    }

    private func loadSavedMark(_ mark: SavedMark, from library: MarkLibrary) throws -> MarkPlacementInput {
        var saved = mark
        let image = try library.image(for: saved)
        let original = try library.original(for: saved)
        let sourceLimit = saved.cleanup?.sourceLongestSide
            ?? (saved.assetSettings == nil ? 4096 : ImagePageSource.sourceSideLimit)
        guard (1...ImagePageSource.sourceSideLimit).contains(sourceLimit) else { throw MarkLibraryError.unavailable }
        let archived = try original.map {
            try ImagePageSource.decodePastedImage($0.bytes, maxPixels: sourceLimit)
        }
        if let settings = saved.assetSettings, let archived {
            let bounds = CGRect(x: 0, y: 0, width: archived.width, height: archived.height)
            saved.cleanup = settings.adjustments(fullImage: bounds)
            saved.cleanup?.sourceLongestSide = max(archived.width, archived.height)
        }
        return MarkPlacementInput(prepared: try image.decodedImage(maxPixels: ImagePageSource.pixelCountLimit), archived: archived,
                                  originalBytes: original?.bytes,
                                  sources: [image.source] + (original.map { [$0.source] } ?? []), saved: saved)
    }

    private func importMarkImage(selectImage: (() -> URL?)? = nil, maxPixels: Int = 4096) throws -> MarkPlacementInput? {
        let selected = selectImage ?? chooseMarkImage
        guard let imageURL = selected() else { return nil }
        let image = try ImagePageSource(url: imageURL)
        return MarkPlacementInput(prepared: try image.decodedImage(maxPixels: maxPixels), archived: nil, originalBytes: image.bytes,
                                  sources: [image.source], saved: nil)
    }

    private func chooseMarkImage() -> URL? {
        let input = NSOpenPanel()
        input.title = "Choose a Signature or Stamp Image"
        input.allowedContentTypes = [.png, .jpeg]
        return input.runModal() == .OK ? input.url : nil
    }

    private func saveMarkToLibrary(_ mark: PDFMark, adjustments: MarkImageAdjustments,
                                   input: MarkPlacementInput) throws -> Bool {
        let alert = NSAlert()
        alert.messageText = "Save Mark to Library"
        alert.informativeText = "Give this mark a name. You can also add notes."
        let name = NSTextField(frame: NSRect(x: 0, y: 0, width: 230, height: 24))
        name.setAccessibilityLabel("Mark name")
        name.stringValue = input.saved?.name ?? ""
        let notes = NSTextField(frame: name.frame)
        notes.setAccessibilityLabel("Mark notes")
        notes.stringValue = input.saved?.notes ?? ""
        for field in [name, notes] {
            field.widthAnchor.constraint(greaterThanOrEqualToConstant: 260).isActive = true
        }
        let fields = NSStackView(views: [NSTextField(labelWithString: "Name"), name,
                                         NSTextField(labelWithString: "Notes"), notes])
        fields.orientation = .vertical
        fields.alignment = .leading
        fields.spacing = 6
        fields.frame.size = fields.fittingSize
        alert.accessoryView = fields
        alert.window.initialFirstResponder = name
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return false }
        let library = try markLibrary ?? MarkLibrary.local()
        let original = input.originalBytes.map { ($0, adjustments) }
        try library.save(mark, name: name.stringValue, notes: notes.stringValue, original: original)
        return true
    }

    private func runMarkPlacement(load: () throws -> MarkPlacementInput?) {
        guard let active, active.presentationExecution == nil, !modalInProgress, activeSaves == 0 else { return }
        modalInProgress = true
        defer { modalInProgress = false }
        let opened = active.opened
        let pageNumber = active.pageNumber
        do {
            let document = try opened.documentForAnnotationPreview()
            guard let page = document.page(at: pageNumber - 1) else { throw PDFMarkError.invalidPlacement }
            guard let input = try load() else { return }
            let queued = active.marks.filter { $0.placement.pageIndex == pageNumber - 1 }.map { $0.placement.mark }
            let placement = MarkPlacementPanel(image: input.prepared, page: page, saved: input.saved,
                                               original: input.archived, drafts: queued)
            let saveDefaultSize: ((Double, Double?) throws -> Void)? = input.saved.map { saved in
                { width, height in
                    let library = try self.markLibrary ?? MarkLibrary.local()
                    try library.setDefaultSize(width: width, height: height, for: saved)
                }
            }
            guard let mark = placement.run(pageNumber: pageNumber, saveToLibrary: { mark, settings in
                try self.saveMarkToLibrary(mark, adjustments: settings, input: input)
            }, saveDefaultSize: saveDefaultSize, addToDraft: { mark in
                try active.addMark(mark, pageIndex: pageNumber - 1, sourcePage: page, protecting: input.sources)
                self.recordMarkUse(input.saved)
                self.rebuildTabs()
                self.refreshControls()
            }) else { return }
            guard confirmEditedCopy(of: opened) else { return }
            let panel = NSSavePanel()
            panel.allowedContentTypes = [.pdf]
            panel.directoryURL = opened.url.deletingLastPathComponent()
            panel.nameFieldStringValue = opened.url.deletingPathExtension().lastPathComponent + " marked.pdf"
            guard panel.runModal() == .OK, let destination = panel.url else { return }
            let additional = PlacedPDFMark(mark: mark, pageIndex: pageNumber - 1)
            try writeMarkedCopy(of: active, appending: additional, to: destination, protecting: input.sources,
                                allowUnencryptedOutput: opened.document.isEncrypted) { [weak self] result in
                switch result {
                case .success: self?.recordMarkUse(input.saved)
                case .failure(PDFExportError.cancelled): break
                case .failure(let error): self?.presentError("Could not place mark", error: error)
                }
            }
        } catch {
            presentError("Could not place mark", error: error)
        }
    }

    func writeMarkedCopy(of tab: ReaderTab, appending mark: PlacedPDFMark? = nil,
                         to destination: URL, protecting extraSources: [PDFSource] = [],
                         allowUnencryptedOutput: Bool = false, completion: ((Result<Void, Error>) -> Void)? = nil) throws {
        if tab.hasReview {
            let review = try tab.review.get()
            try writeReviewCopy(of: tab, review: review, state: review.state, to: destination,
                                appending: mark, protecting: extraSources, allowUnencryptedOutput: allowUnencryptedOutput,
                                completion: completion)
            return
        }
        let placements = tab.marks.map(\.placement) + (mark.map { [$0] } ?? [])
        let protected = tabs.map { $0.opened.source } + tab.marks.flatMap(\.sources) + extraSources
        let opened = tab.opened
        try PDFSource.check(destination, against: protected + [opened.source])
        let execution = PrintExecution()
        publishDraftCopy(of: tab, to: destination, page: mark.map { $0.pageIndex + 1 } ?? tab.pageNumber,
                         execution: execution, retire: { tab.clearMarks() }, completion: completion) {
            try PDFMark.stage(placements, from: opened, to: destination, protecting: protected,
                              allowUnencryptedOutput: allowUnencryptedOutput, execution: execution)
        }
    }

    private func recordMarkUse(_ mark: SavedMark?) {
        if let mark, let library = try? markLibrary ?? MarkLibrary.local() {
            try? library.recordUse(of: mark)
        }
    }

    @objc func undoMark() { changeDraft { $0.undoMark() } }

    @objc func selectTextArea() {
        guard let tab = active, !modalInProgress else { return }
        cancelPageGesture()
        tab.view.armTextSelection { [weak self] in self?.pageGestureHint.superview?.isHidden = true }
        pageGestureHint.stringValue = "Drag over the text to select it. Press Esc to cancel."
        pageGestureHint.superview?.isHidden = false
        window.makeFirstResponder(tab.view)
    }

    @objc func newReviewRevision() {
        withReview(allowNew: true) { tab, review in
            if let label = ReviewPanel.newRevisionLabel() {
                try review.addRevision(label: label, to: tab.view)
            }
        }
    }

    @objc func addReviewRemark() {
        withReview(allowNew: true) { tab, review in
            guard let revision = review.revisions.first(where: { $0.id == review.state.current }),
                  let (kind, contents) = ReviewPanel.newRemark(revision: revision.label) else { return }
            try armReviewPlacement(kind, contents: contents, tab: tab, review: review)
        }
    }

    func armReviewPlacement(_ kind: ReviewRevisions.Kind, contents: String, tab: ReaderTab,
                            review: ReviewRevisions) throws {
        guard contents.utf8.count <= 4096,
              kind != .note || !contents.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ReviewError.invalidRemark
        }
        reviewSidebar.clearSelection(in: tab.recoveryID)
        tab.view.armReviewPlacement(isNote: kind == .note) { [weak self, weak tab] page, rectangle in
            guard let self, let tab, self.active === tab else { return }
            self.pageGestureHint.superview?.isHidden = true
            do {
                try review.addRemark(kind: kind, text: contents, rectangle: rectangle, on: page, to: tab.view)
                self.refreshControls()
            } catch {
                self.presentError("Could not place review remark", error: error)
            }
        }
        pageGestureHint.stringValue = kind == .note
            ? "Click the page to place the note. Press Esc to cancel."
            : "Drag on the page to mark an area. Press Esc to cancel."
        pageGestureHint.superview?.isHidden = false
        window.makeFirstResponder(tab.view)
    }

    @discardableResult
    func cancelPageGesture() -> Bool {
        pageGestureHint.superview?.isHidden = true
        return active?.view.cancelPageGesture() == true
    }

    fileprivate func dismissReaderTools() -> Bool {
        guard let tab = active, !modalInProgress else { return false }
        let cancelledGesture = cancelPageGesture()
        let cancelledDrag = tab.view.cancelDraftDrag()
        let clearedSelection = tab.view.currentSelection != nil
        if clearedSelection { tab.view.clearSelection() }
        let deselectedMark = !cancelledGesture && !cancelledDrag && tab.view.selectedDraft != nil
        if deselectedMark { tab.view.selectDraft(nil) }
        let cancelledPage = pageField.abortEditing()
        let cancelledZoom = zoomField.abortEditing()
        let hadFeedback = navigationFeedback != nil
        navigationFeedback = nil
        if searchVisible {
            hideFind()
            return true
        }
        guard cancelledGesture || cancelledDrag || clearedSelection || deselectedMark || cancelledPage || cancelledZoom || hadFeedback
        else { return false }
        window.makeFirstResponder(tab.view)
        refreshPageAndScale()
        return true
    }

    @objc func undoReviewEdit() {
        withReview(allowNew: true) { tab, review in try review.stepDraft(undoing: true, in: tab.view) }
    }

    @objc func redoReviewEdit() {
        withReview(allowNew: true) { tab, review in try review.stepDraft(undoing: false, in: tab.view) }
    }

    fileprivate func stepHistoryShortcut(undoing: Bool) -> Bool {
        guard let active, !modalInProgress else { return false }
        if sidebarVisible && !reviewSidebar.isHidden {
            if !draftEditingIsBusy, active.reviewWasOpened, let review = try? active.review.get(),
               undoing ? review.canUndo : review.canRedo {
                if undoing { undoReviewEdit() } else { redoReviewEdit() }
            }
            return true
        }
        guard undoing ? active.canUndoMark : active.canRedoMark else { return false }
        if undoing { undoMark() } else { redoMark() }
        return true
    }

    @objc func reviewRevisions() {
        withReview(preservingPlacement: true) { tab, review in
            guard let state = ReviewPanel.run(review) else { return }
            if state.current != review.state.current { cancelPageGesture() }
            review.apply(state, to: tab.view)
        }
    }

    @objc func goToReviewRemark() {
        withReview { tab, review in
            if let remark = ReviewPanel.chooseRemark(in: review) {
                revealReviewRemark(remark, in: tab)
            }
        }
    }

    @objc func editReviewRemark() {
        withReview { tab, review in
            guard let remark = ReviewPanel.chooseRemark(in: review, editing: true) else { return }
            revealReviewRemark(remark, in: tab)
            if let edit = ReviewPanel.editRemark(remark) {
                switch edit {
                case .text(let text): try review.editRemark(remark, replacingText: text, in: tab.view)
                case .remove: try review.editRemark(remark, replacingText: nil, in: tab.view)
                }
            }
        }
    }

    private func revealReviewRemark(_ remark: ReviewRevisions.RemarkLocation, in tab: ReaderTab) {
        tab.go(to: remark.pageNumber)
        tab.view.go(to: remark.bounds, on: remark.page)
    }

    @objc func exportReviewCopy() { runReviewExport(choosing: chooseReviewCopyDestination) }

    func runReviewExport(choosing destination: (OpenedPDF, Bool) -> URL?) {
        guard activeSaves == 0 else { return }
        withReview(errorTitle: "Could not export review copy") { tab, review in
            let choices = NSPopUpButton()
            choices.addItems(withTitles: ["Current Tab Filter", "Show All Revisions", "Clean Copy (Remove Review Remarks)"])
            choices.setAccessibilityLabel("Review copy visibility")
            choices.frame.size = choices.fittingSize
            let alert = NSAlert()
            alert.messageText = "Export Review Copy"
            alert.informativeText = "Choose which remarks the copy will show."
            alert.accessoryView = choices
            alert.addButton(withTitle: "Continue")
            alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
            let clean = choices.indexOfSelectedItem == 2
            let changesSource = !clean || ReviewRevisions.hasMetadata(in: tab.opened.document) || !tab.marks.isEmpty
            guard !changesSource || confirmEditedCopy(of: tab.opened) else { return }
            var state = review.state
            if choices.indexOfSelectedItem == 1 {
                state.visible = true
                state.filter = .all
            }
            guard let destination = destination(tab.opened, clean) else { return }
            try writeReviewCopy(of: tab, review: review, state: state, clean: clean, to: destination,
                                allowUnencryptedOutput: changesSource && tab.opened.document.isEncrypted)
        }
    }

    private func chooseReviewCopyDestination(of source: OpenedPDF, clean: Bool) -> URL? {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.pdf]
        panel.directoryURL = source.url.deletingLastPathComponent()
        panel.nameFieldStringValue = source.url.deletingPathExtension().lastPathComponent
            + (clean ? " clean.pdf" : " review.pdf")
        return panel.runModal() == .OK ? panel.url : nil
    }

    func writeReviewCopy(of tab: ReaderTab, review: ReviewRevisions, state: ReviewState, clean: Bool = false,
                         to destination: URL, appending mark: PlacedPDFMark? = nil,
                         protecting extraSources: [PDFSource] = [], allowUnencryptedOutput: Bool = false,
                         completion: ((Result<Void, Error>) -> Void)? = nil) throws {
        let currentPage = mark.map { $0.pageIndex + 1 } ?? tab.pageNumber
        let protected = tabs.map { $0.opened.source } + tab.marks.flatMap(\.sources) + extraSources
        let placements = tab.marks.map(\.placement) + (mark.map { [$0] } ?? [])
        try PDFSource.check(destination, against: protected + [tab.opened.source])
        let execution = PrintExecution()
        let prepare = try review.prepareExport(of: tab.opened, with: state, clean: clean, to: destination,
                                               protecting: protected, marks: placements,
                                               allowUnencryptedOutput: allowUnencryptedOutput, execution: execution)
        let retire: (() throws -> Void)? = clean ? nil : {
            try review.retireDraft(in: tab.view)
            tab.clearMarks()
        }
        publishDraftCopy(of: tab, to: destination, page: currentPage, execution: execution, retire: retire, completion: completion,
                         prepare: prepare)
    }

    private func withReview(errorTitle: String = "Could not work with review",
                            allowNew: Bool = false, preservingPlacement: Bool = false,
                            _ action: (ReaderTab, ReviewRevisions) throws -> Void) {
        guard let tab = active, tab.presentationExecution == nil,
              !modalInProgress, !draftEditingIsBusy, allowNew || tab.hasReview else { return }
        if !preservingPlacement || !tab.view.hasPendingReviewPlacement { cancelPageGesture() }
        modalInProgress = true
        defer {
            modalInProgress = false
            refreshControls()
        }
        do {
            let review = try tab.review.get()
            try action(tab, review)
        } catch {
            presentError(errorTitle, error: error)
        }
    }

    @objc func redoMark() { changeDraft { $0.redoMark() } }
    @objc func removeLastMark() { changeDraft { $0.removeLastMark() } }

    @objc func editDraftMarks() {
        guard let tab = active, !tab.marks.isEmpty, !modalInProgress, !draftEditingIsBusy else { return }
        modalInProgress = true
        defer { modalInProgress = false }
        let picker = NSPopUpButton()
        picker.addItems(withTitles: tab.marks.enumerated().map { index, draft in
            "\(index + 1). Page \(draft.placement.pageIndex + 1) — \(draft.placement.mark.label)"
        })
        picker.setAccessibilityLabel("Draft mark")
        picker.frame.size = picker.fittingSize
        let alert = NSAlert()
        alert.messageText = "Draft Marks"
        alert.informativeText = "Choose a mark to edit or remove."
        alert.accessoryView = picker
        alert.addButton(withTitle: "Edit Mark…")
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Remove Mark")
        let response = alert.runModal()
        let index = picker.indexOfSelectedItem
        guard response == .alertFirstButtonReturn || response == .alertThirdButtonReturn,
              tab.marks.indices.contains(index) else { return }
        let selected = tab.marks[index].placement
        if response == .alertThirdButtonReturn {
            tab.removeMark(at: index)
        } else {
            do {
                let source = try tab.opened.documentForAnnotationPreview()
                guard let page = source.page(at: selected.pageIndex) else { throw PDFMarkError.invalidPlacement }
                let others = tab.marks.enumerated().compactMap { position, item in
                    position != index && item.placement.pageIndex == selected.pageIndex ? item.placement.mark : nil
                }
                let panel = MarkPlacementPanel(image: selected.mark.image, page: page, drafts: others,
                                               editing: selected.mark)
                guard let updated = panel.run(pageNumber: selected.pageIndex + 1) else { return }
                try tab.replaceMark(at: index, with: updated, sourcePage: page)
            } catch {
                presentError("Could not edit draft mark", error: error)
                return
            }
        }
        tab.go(to: selected.pageIndex + 1)
        rebuildTabs()
        refreshControls()
    }

    private func changeDraft(_ change: (ReaderTab) -> Void) {
        guard let active, !modalInProgress else { return }
        change(active)
        rebuildTabs()
        refreshControls()
    }

    func requestQuit(reply: @escaping (Bool) -> Void) -> NSApplication.TerminateReply {
        guard printExecution != nil || recoveryWorkInProgress || !copyExports.isEmpty || !presentationJobs.isEmpty else {
            guard confirmQuit() else { return .terminateCancel }
            discardReaderOpens()
            return .terminateNow
        }
        if helperQuitReply == nil {
            helperQuitReply = reply
            printExecution?.cancelPreparation()
            cancelDraftRecovery()
            for job in copyExports.values { job.execution.cancelPreparation() }
            for job in presentationJobs.values { job.cancelPreparation() }
        }
        return .terminateLater
    }

    private func finishHelperQuit() {
        guard printExecution == nil, !recoveryWorkInProgress, copyExports.isEmpty, presentationJobs.isEmpty,
              let reply = helperQuitReply else { return }
        let quit = confirmQuit()
        helperQuitReply = nil
        if quit { discardReaderOpens() }
        reply(quit)
        if !quit { resumeReaderOpens() }
    }

    private func confirmQuit() -> Bool {
        if tabs.contains(where: { !$0.marks.isEmpty || $0.hasReviewDraft }) {
            guard !modalInProgress, confirmDiscardDrafts("Quit and discard all unsaved drafts?") else { return false }
            for tab in tabs { draftRecovery?.discard(tab.recoveryID) }
        }
        draftRecovery?.finishQueuedOperations()
        return true
    }

    func configureDraftRecovery() {
        draftRecovery = try? DraftRecovery.local()
    }

    private func checkpoint(_ tab: ReaderTab) {
        let attempt = UUID()
        tab.recoveryAttempt = attempt
        tab.checkpointState = nil
        guard !tab.marks.isEmpty || tab.hasReviewDraft else {
            draftRecovery?.discardLater(tab.recoveryID) { [weak self, weak tab] failure in
                guard let self, let tab, tab.recoveryAttempt == attempt, let failure else { return }
                tab.checkpointState = .failed(failure)
                if active === tab { refreshMarkEditBar() }
            }
            return
        }
        guard recoveryEnabled else { return }
        guard let recovery = draftRecovery else {
            tab.checkpointState = .failed(DraftRecoveryError.unavailable.localizedDescription)
            return
        }
        do {
            let review = try tab.hasReviewDraft ? tab.review.get().checkpoint() : nil
            tab.checkpointState = .pending
            recovery.checkpoint(id: tab.recoveryID, url: tab.opened.url, snapshot: tab.opened.snapshot,
                                source: tab.opened.source, marks: tab.marks, review: review) { [weak self, weak tab] state in
                guard let self, let tab, tab.recoveryAttempt == attempt, recoveryEnabled else { return }
                tab.checkpointState = state
                if active === tab { refreshMarkEditBar() }
            }
        } catch {
            tab.checkpointState = .failed(error.localizedDescription)
            recovery.reportFailure(error)
        }
    }

    @objc func toggleDraftRecovery() {
        guard !modalInProgress, !recoveryWorkInProgress else { return }
        recoveryEnabled.toggle()
        preferences?.set(recoveryEnabled, forKey: recoveryPreferenceKey)
        if recoveryEnabled {
            if draftRecovery == nil { draftRecovery = try? DraftRecovery.local() }
            for tab in tabs where !tab.marks.isEmpty || tab.hasReviewDraft {
                checkpoint(tab)
            }
        } else {
            draftRecovery?.suspendWrites()
            for tab in tabs { tab.recoveryAttempt = UUID() }
        }
        refreshMarkEditBar()
    }

    @objc func recoverDraft() {
        guard !modalInProgress, recoveryEnabled, !recoveryWorkInProgress else { return }
        do {
            if draftRecovery == nil { draftRecovery = try DraftRecovery.local() }
            guard let draftRecovery else { throw DraftRecoveryError.unavailable }
            performRecoveryWork(in: draftRecovery, status: "Finding saved PDF drafts…",
                                failureTitle: "Could not recover draft", work: { _ in
                (try draftRecovery.entries(), draftRecovery.status())
            }) { workspace, saved in
                workspace.chooseSavedDraft(saved.0, storeStatus: saved.1, from: draftRecovery)
            }
        } catch {
            presentError("Could not recover draft", error: error)
        }
    }

    private func chooseSavedDraft(_ saved: [DraftRecoveryEntry], storeStatus: String?, from recovery: DraftRecovery) {
        guard !modalInProgress else {
            recoveryMessage = "Finish the open dialog, then try recovering the draft again."
            refreshReaderStatus()
            return
        }
        let entries = saved.filter { entry in !tabs.contains(where: { $0.recoveryID == entry.id }) }
        modalInProgress = true
        defer { modalInProgress = false }
        let alert = NSAlert()
        alert.messageText = "Recover PDF Draft"
        if entries.isEmpty {
            alert.informativeText = storeStatus ?? "There are no saved drafts to reopen."
            alert.runModal()
            return
        }
        let picker = NSPopUpButton()
        picker.addItems(withTitles: entries.enumerated().map { "\($0.offset + 1). \($0.element.name)" })
        picker.setAccessibilityLabel("Saved PDF draft")
        picker.frame.size = picker.fittingSize
        picker.frame.size.width = min(390, picker.frame.width)
        alert.accessoryView = picker
        alert.addButton(withTitle: "Recover")
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Discard Saved Draft…")
        let result = alert.runModal()
        guard entries.indices.contains(picker.indexOfSelectedItem) else { return }
        let selected = entries[picker.indexOfSelectedItem]
        if result == .alertFirstButtonReturn {
            reopenSavedDraft(selected.id, from: recovery)
        } else if result == .alertThirdButtonReturn,
                  confirmDiscardDrafts("Discard the saved draft for \(selected.name)?") {
            performRecoveryWork(in: recovery, status: "Discarding saved PDF draft…", cancellable: false,
                                failureTitle: "Could not discard draft", work: { _ in
                try recovery.discardChecked(selected.id)
            }) { workspace, _ in
                workspace.recoveryMessage = "Discarded saved PDF draft."
            }
        }
    }

    @objc func cancelDraftRecovery() {
        guard let recoveryOperation, recoveryOperation.cancellable else { return }
        recoveryOperation.execution.cancelPreparation()
    }

    private typealias RecoveredDraft = (OpenedPDF, [(PlacedPDFMark, [PDFSource])], Data?)

    private func reopenSavedDraft(_ id: UUID, from recovery: DraftRecovery) {
        let originatingTab = active?.recoveryID
        performRecoveryWork(in: recovery, status: "Recovering PDF draft…",
                            failureTitle: "Could not recover draft", work: { _ in try recovery.load(id) }) { workspace, draft in
            if draft.0.document.isLocked {
                guard !workspace.modalInProgress else {
                    workspace.recoveryMessage = "Finish the open dialog, then try recovering the draft again."
                    return
                }
                try workspace.unlockDraft(draft)
            }
            try workspace.prepareRecoveredDraft(draft, id: id, originatingTab: originatingTab)
        }
    }

    private func prepareRecoveredDraft(_ draft: RecoveredDraft, id: UUID, originatingTab: UUID?) throws {
        let attach = { (workspace: Workspace, presentation: OpenedPDF.ReaderPresentation?) throws in
            if let presentation { draft.0.installReaderPresentation(presentation) }
            let select = workspace.active == nil ||
                (!workspace.modalInProgress && workspace.active?.recoveryID == originatingTab)
            try workspace.attachDraft(draft, id: id, selectOnOpen: select)
        }
        let execution = PrintExecution()
        if let work = draft.0.readerPresentationWork(execution: execution) {
            performRecoveryWork(status: "Preparing recovered PDF pages…", execution: execution,
                                failureTitle: "Could not recover draft", work: { _ in work() }, completion: attach)
        } else {
            try attach(self, nil)
        }
    }

    private func performRecoveryWork<T>(in recovery: DraftRecovery? = nil, status: String, cancellable: Bool = true,
                                        execution: PrintExecution = PrintExecution(),
                                        failureTitle: String, work: @escaping (PrintExecution) throws -> T,
                                        onFailure: ((Error) -> Void)? = nil,
                                        completion: @escaping (Workspace, T) throws -> Void) {
        recoveryOperation = RecoveryOperation(execution: execution, status: status, cancellable: cancellable)
        recoveryMessage = nil
        refreshReaderStatus()
        let run = { [weak self] in
            let result = Result {
                try execution.checkPreparation()
                return try work(execution)
            }
            let runLoop = CFRunLoopGetMain()
            let modes = [RunLoop.Mode.default.rawValue, RunLoop.Mode.modalPanel.rawValue] as CFArray
            CFRunLoopPerformBlock(runLoop, modes) { [weak self] in
                guard let self, self.recoveryOperation?.execution === execution else { return }
                self.recoveryOperation = nil
                defer {
                    self.refreshReaderStatus()
                    self.finishHelperQuit()
                }
                guard !execution.wasCancelled else { return }
                do {
                    try completion(self, result.get())
                } catch DraftRecoveryError.cancelled {
                    return
                } catch {
                    onFailure?(error)
                    if self.modalInProgress {
                        self.recoveryMessage = "\(failureTitle). \(error.localizedDescription)"
                    } else {
                        self.presentError(failureTitle, error: error)
                    }
                }
            }
            CFRunLoopWakeUp(runLoop)
        }
        if let recovery { recovery.enqueue(run) }
        else { Self.presentationQueue.addOperation { run() } }
    }

    @objc func deleteRecoveryDrafts() {
        guard !modalInProgress, !recoveryWorkInProgress else { return }
        modalInProgress = true
        let alert = NSAlert()
        alert.messageText = "Delete all recovery drafts?"
        alert.informativeText = "This deletes local PDF checkpoints, including review drafts and signature and stamp images. You can still save the work in your open tabs."
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Delete Recovery Drafts")
        let confirmed = alert.runModal() == .alertSecondButtonReturn
        modalInProgress = false
        guard confirmed else { return }
        var attempts: [UUID: UUID] = [:]
        for tab in tabs {
            tab.recoveryAttempt = UUID()
            attempts[tab.recoveryID] = tab.recoveryAttempt
            tab.checkpointState = nil
        }
        refreshMarkEditBar()
        let markFailed: (Error) -> Void = { [weak self] error in
            guard let self else { return }
            for tab in self.tabs where attempts[tab.recoveryID] == tab.recoveryAttempt {
                tab.checkpointState = .failed(error.localizedDescription)
            }
            self.refreshMarkEditBar()
        }
        do {
            if draftRecovery == nil { draftRecovery = try DraftRecovery.local() }
            guard let draftRecovery else { throw DraftRecoveryError.unavailable }
            performRecoveryWork(in: draftRecovery, status: "Deleting local recovery drafts…", cancellable: false,
                                failureTitle: "Could not delete recovery drafts",
                                work: { _ in try draftRecovery.discardAll() }, onFailure: markFailed) { workspace, _ in
                workspace.recoveryMessage = "Deleted local recovery drafts."
            }
        } catch {
            markFailed(error)
            presentError("Could not delete recovery drafts", error: error)
        }
    }

    @discardableResult
    func restoreDraft(_ id: UUID, from recovery: DraftRecovery, unlockWith: ((OpenedPDF) -> Bool)? = nil) throws -> ReaderTab {
        let draft = try recovery.load(id)
        try unlockDraft(draft, unlockWith: unlockWith)
        return try attachDraft(draft, id: id)
    }

    private func unlockDraft(_ draft: RecoveredDraft, unlockWith: ((OpenedPDF) -> Bool)? = nil) throws {
        let opened = draft.0
        if opened.document.isLocked {
            guard unlockWith?(opened) ?? unlock(opened) else { throw DraftRecoveryError.cancelled }
        }
    }

    @discardableResult
    private func attachDraft(_ draft: RecoveredDraft, id: UUID, selectOnOpen: Bool = true) throws -> ReaderTab {
        let (opened, marks, review) = draft
        let tab = try addTab(opened, recoveryID: id, recoveredMarks: marks, recoveredReview: review, selectOnOpen: selectOnOpen)
        tab.checkpointState = .saved
        refreshMarkEditBar()
        if let page = marks.last?.0.pageIndex { tab.go(to: page + 1) }
        return tab
    }

    private func confirmDiscardDrafts(_ title: String) -> Bool {
        let wasModal = modalInProgress
        modalInProgress = true
        defer { modalInProgress = wasModal }
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = "Choose Cancel to return to the PDF and export your changes."
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Discard Drafts")
        return alert.runModal() == .alertSecondButtonReturn
    }

    @objc func revealSavedFile() {
        revealHandoffFile { NSWorkspace.shared.activateFileViewerSelecting([$0]) }
    }

    func revealHandoffFile(using reveal: (URL) -> Void) {
        guard let url = savedFileForHandoff(title: "Show in Finder", verb: "Reveal") else { return }
        reveal(url)
    }

    @objc func sharePDF() {
        guard let button = shareButton, let target = savedFileForHandoff(title: "Share PDF", verb: "Share") else { return }
        if let offerShare {
            offerShare(target)
        } else {
            sharingPicker?.close()
            let picker = NSSharingServicePicker(items: [target])
            sharingPicker = picker
            picker.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        }
    }

    @objc func copySavedFilePath() {
        copyHandoffPath(to: .general)
    }

    func copyHandoffPath(to clipboard: NSPasteboard) {
        guard let url = savedFileForHandoff(title: "Copy PDF Path", verb: "Copy Path to") else { return }
        clipboard.clearContents()
        clipboard.setString(url.path, forType: .string)
    }

    private func savedFileForHandoff(title: String, verb: String) -> URL? {
        guard let tab = active, !modalInProgress, activeSaves == 0 else { return nil }
        modalInProgress = true
        defer { modalInProgress = false }
        if tab.hasReviewDraft || !tab.marks.isEmpty || tab.view.hasPendingMarkPlacement {
            let alert = NSAlert()
            alert.messageText = "Save a Copy Before Sharing"
            alert.informativeText = "Finish or cancel any pending placement, then save the PDF with your edits."
            alert.runModal()
            return nil
        }
        var target = tab.opened.url
        if let copy = tab.savedCopy {
            let alert = NSAlert()
            alert.messageText = title
            alert.informativeText = copy.lastPathComponent
            alert.addButton(withTitle: "\(verb) Saved Copy")
            alert.addButton(withTitle: "\(verb) Original File")
            alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
            let result = alert.runModal()
            if result == .alertFirstButtonReturn {
                target = copy
            } else if result != .alertSecondButtonReturn {
                return nil
            }
        }
        guard let resolved = try? target.pdfCanonicalURL(),
              (try? resolved.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
              FileManager.default.isReadableFile(atPath: resolved.path) else {
            let alert = NSAlert()
            alert.messageText = "PDF Unavailable"
            alert.informativeText = "Save a new copy or reopen the file before sharing."
            alert.runModal()
            return nil
        }
        return resolved
    }

    func writeCopy(of tab: ReaderTab, to url: URL, completion: ((Result<Void, Error>) -> Void)? = nil) {
        let opened = tab.opened
        let protected = tabs.filter { $0 !== tab }.map { $0.opened.source }
        publishCopy(of: tab, to: url, reopen: false, completion: completion) {
            PreparedCopy(try opened.stageCopy(to: url, protecting: protected))
        }
    }

    func writeEditedCopy(of tab: ReaderTab, edit: PageEdit, to url: URL, allowUnencryptedOutput: Bool = false,
                         completion: ((Result<Void, Error>) -> Void)? = nil) {
        startPageExport(of: tab, to: url, allowUnencryptedOutput: allowUnencryptedOutput, completion: completion) { _ in edit }
    }

    private func startPageExport(of tab: ReaderTab, to url: URL, allowUnencryptedOutput: Bool,
                                 completion: ((Result<Void, Error>) -> Void)?,
                                 prepareEdit: @escaping (PrintExecution) throws -> PageEdit) {
        guard !copyExports.values.contains(where: { $0.kind == .pages }) else { return }
        let opened = tab.opened
        let protected = tabs.filter { $0 !== tab }.map { $0.opened.source }
        let execution = PrintExecution()
        let job = CopyExport(tab: tab, kind: .pages, execution: execution)
        publishCopy(of: tab, to: url, reopen: true, export: job, completion: completion) {
            let edit = try prepareEdit(execution)
            let signedInputs = edit.signedInputNames
            let staged = try edit.stage(opened, to: url, protecting: protected,
                                        allowUnencryptedOutput: allowUnencryptedOutput, execution: execution)
            return PreparedCopy(staged, signedInputs: signedInputs)
        }
    }

    private func publishDraftCopy(of tab: ReaderTab, to url: URL, page: Int, execution: PrintExecution, retire: (() throws -> Void)?,
                                  completion: ((Result<Void, Error>) -> Void)?, prepare: @escaping () throws -> PDFStagedWrite) {
        let generation = tab.draftGeneration
        let readingPosition = tab.readingPosition(on: page)
        let job = CopyExport(tab: tab, kind: .draft, execution: execution)
        publishCopy(of: tab, to: url, reopen: false, export: job, didPublish: { workspace in
            if tab.draftGeneration == generation, workspace.tabs.contains(where: { $0 === tab }) { try retire?() }
            let opened = try OpenedPDF(url: url)
            if workspace.unlock(opened) {
                try workspace.addTab(opened, readingPosition: readingPosition,
                                     selectOnOpen: workspace.active == nil || workspace.active === tab)
            }
        }, completion: completion) {
            PreparedCopy(try prepare())
        }
    }

    private func publishCopy(of tab: ReaderTab, to url: URL, reopen: Bool, export: CopyExport? = nil,
                             didPublish: ((Workspace) throws -> Void)? = nil,
                             completion: ((Result<Void, Error>) -> Void)? = nil,
                             prepare: @escaping () throws -> PreparedCopy) {
        activeSaves += 1
        if let export { copyExports[ObjectIdentifier(export.execution)] = export }
        if export?.kind == .draft { draftExports += 1 }
        refreshControls()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result { try prepare() }
            let finish = { [weak self] in
                guard let self else { return }
                let approved = Result {
                    if let export, export.execution.wasCancelled {
                        (try? result.get())?.staged.discard()
                        throw PDFExportError.cancelled
                    }
                    let copy = try result.get()
                    if !copy.signedInputs.isEmpty, !self.confirmSignedPageInputs(copy.signedInputs) {
                        copy.staged.discard()
                        throw PDFExportError.cancelled
                    }
                    if let export, export.execution.wasCancelled {
                        copy.staged.discard()
                        throw PDFExportError.cancelled
                    }
                    return copy.staged
                }
                self.activeSaves -= 1
                if export?.kind == .draft { self.draftExports -= 1 }
                if let export { self.copyExports.removeValue(forKey: ObjectIdentifier(export.execution)) }
                self.refreshControls()
                defer { if export != nil { self.finishHelperQuit() } }
                do {
                    try approved.get().publish(protecting: self.protectedReaderSources + tab.marks.flatMap(\.sources))
                    tab.savedCopy = url
                    if reopen {
                        self.show()
                        self.finishOpening(Result { try OpenedPDF(url: url) }, from: url)
                    }
                    try didPublish?(self)
                    completion?(.success(()))
                } catch PDFExportError.cancelled {
                    completion?(.failure(PDFExportError.cancelled))
                } catch {
                    if let completion { completion(.failure(error)) }
                    else { self.presentError("Could not save \(url.lastPathComponent)", error: error) }
                }
            }
            if export != nil {
                // During Quit, AppKit services the modal-panel run loop.
                let runLoop = CFRunLoopGetMain()
                let modes = [RunLoop.Mode.default.rawValue, RunLoop.Mode.modalPanel.rawValue] as CFArray
                CFRunLoopPerformBlock(runLoop, modes, finish)
                CFRunLoopWakeUp(runLoop)
            } else {
                DispatchQueue.main.async(execute: finish)
            }
        }
    }

    private func presentError(_ title: String, error: Error) {
        let wasModal = modalInProgress
        modalInProgress = true
        defer { modalInProgress = wasModal }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = error.localizedDescription
        alert.runModal()
    }

    @objc func closeDocument() {
        if let active { close(active) } else { window.performClose(nil) }
    }

    @objc func showFind() {
        guard active != nil else { return }
        searchVisible = true
        refreshControls()
        window.makeFirstResponder(searchField)
        searchField.selectText(nil)
    }

    @objc func hideFind() {
        searchVisible = false
        searchField.abortEditing()
        active?.search.cancelPendingSearch()
        searchField.stringValue = active?.search.query ?? ""
        refreshControls()
        window.makeFirstResponder(active?.view)
    }

    @objc func submitFind() { active?.search.submit(searchField.stringValue) }
    @objc private func restartFind() {
        active?.search.submit(searchField.currentEditor()?.string ?? searchField.stringValue, restarting: true)
    }
    @objc func nextMatch() { active?.search.step(1) }
    @objc func previousMatch() { active?.search.step(-1) }
    fileprivate func findWithFunctionKey(direction: Int) -> Bool {
        guard !modalInProgress, let tab = active else { return false }
        if !searchVisible {
            searchVisible = true
            refreshControls()
        }
        tab.search.step(direction)
        return true
    }
    @objc func nextPage() { active?.move(1) }
    @objc func previousPage() { active?.move(-1) }

    @objc func jumpToPage() {
        guard let active else { return }
        if let number = UInt(pageField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)), number > 0 {
            navigationFeedback = nil
            active.go(to: Int(min(number, UInt(active.opened.document.pageCount))))
        } else {
            navigationFeedback = "Enter a page number starting at 1."
            NSSound.beep()
        }
        window.makeFirstResponder(active.view)
        refreshPageAndScale()
    }

    @objc func enterZoom() {
        guard let active else { return }
        var value = zoomField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.last == "%" {
            value = value.dropLast().trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let percent = Int(value), (10...600).contains(percent) {
            navigationFeedback = nil
            active.setZoom(CGFloat(percent) / 100)
        } else {
            navigationFeedback = "Enter a whole zoom percentage from 10% to 600%."
            NSSound.beep()
        }
        window.makeFirstResponder(active.view)
        refreshPageAndScale()
    }

    @objc func zoomIn() { changeZoom(by: 1.2) }
    @objc func zoomOut() { changeZoom(by: 1 / 1.2) }
    @objc func actualSize() { active?.setZoom(1) }
    @objc func fitWidth() { active?.fit(.width) }
    @objc func fitPage() { active?.fit(.page) }
    @objc func rotate() { active?.rotate() }

    private func changeZoom(by factor: CGFloat) {
        if let active { active.setZoom(active.zoomFactor * factor) }
    }

    @objc private func changeLayout() {
        guard Self.layoutModes.indices.contains(layoutMenu.indexOfSelectedItem) else { return }
        setReadingLayout(Self.layoutModes[layoutMenu.indexOfSelectedItem])
    }

    func setReadingLayout(_ layout: PDFDisplayMode) {
        guard Self.layoutModes.contains(layout) else { return }
        preferredLayout = layout
        preferences?.set(layout.rawValue, forKey: "ReaderLayout")
        active?.setLayout(layout)
        refreshPageAndScale()
    }

    @objc func changeAppearance(_ sender: NSMenuItem) {
        guard let choice = sender.representedObject as? String, let appearance = ReaderAppearance(rawValue: choice) else {
            return
        }
        readerAppearance = appearance
        window.appearance = appearance.appearance
        preferences?.set(appearance.rawValue, forKey: "ReaderAppearance")
    }

    func rememberPrintScaling(fit: Bool) {
        preferredPrintFit = fit
        preferences?.set(fit, forKey: "PrintFitsPaper")
    }

    @objc func toggleSidebar() {
        sidebarVisible.toggle()
        preferences?.set(sidebarVisible, forKey: "ReaderSidebarVisible")
        refreshControls()
        updateThumbnails()
    }

    @objc private func changeSidebar(_ selector: NSSegmentedControl) {
        let showsPages = selector.selectedSegment == 0
        pageActions.isHidden = !showsPages
        thumbnails.isHidden = !showsPages
        outlineScroll.isHidden = selector.selectedSegment != 1
        reviewSidebar.isHidden = selector.selectedSegment != 2
        updateThumbnails()
        refreshReviewSidebar()
        refreshReaderStatus()
    }

    private func updateThumbnails() {
        guard sidebarVisible, !thumbnails.isHidden, let tab = active else {
            thumbnails.pdfView = nil
            return
        }
        guard thumbnails.pdfView !== tab.view, !thumbnailUpdatePending else { return }
        thumbnailUpdatePending = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            thumbnailUpdatePending = false
            guard sidebarVisible, !thumbnails.isHidden, let tab = active else { return }
            // Give the active page a display pass before PDFThumbnailView requests images.
            tab.view.displayIfNeeded()
            guard active === tab, sidebarVisible, !thumbnails.isHidden else { return }
            thumbnails.pdfView = tab.view
        }
    }

    private func refreshReviewSidebar() {
        guard !reviewSidebar.isHidden else { return }
        let review = active.flatMap { $0.hasReview || $0.reviewWasOpened ? try? $0.review.get() : nil }
        reviewSidebar.show(review, in: active?.recoveryID, canEdit: active?.opened.document.allowsCommenting == true,
                           isBusy: draftEditingIsBusy || active?.presentationExecution != nil)
    }

    @objc private func viewDidChange(_ notification: Notification) {
        guard let active, notification.object as? PDFView === active.view else { return }
        navigationFeedback = nil
        if notification.name == .PDFViewPageChanged { active.updateFixedZoom() }
        refreshPageAndScale()
        scheduleHighlightUpdate()
    }

    @objc private func visiblePagesDidChange(_ notification: Notification) {
        guard let active else { return }
        if notification.name == .PDFViewVisiblePagesChanged {
            guard notification.object as? PDFView === active.view else { return }
        } else {
            guard let clip = notification.object as? NSClipView,
                  clip === active.view.documentView?.enclosingScrollView?.contentView else { return }
        }
        scheduleHighlightUpdate()
    }

    private func scheduleHighlightUpdate() {
        guard let active, !active.search.matches.isEmpty, !highlightUpdatePending else { return }
        highlightUpdatePending = true
        // PDFKit updates visible pages after the scroll callbacks. Coalesce to the next frame.
        let timer = Timer(timeInterval: 1.0 / 60, repeats: false) { [weak self] _ in
            guard let self else { return }
            highlightUpdatePending = false
            self.active?.highlightMatches()
        }
        RunLoop.main.add(timer, forMode: .common)
    }

    private func refreshControls() {
        let hasDocument = active != nil
        let documentURL = active?.opened.url
        if window.representedURL != documentURL {
            window.representedURL = documentURL
            window.title = documentURL?.lastPathComponent ?? "dPDF"
        }
        documentControls.forEach { $0.isEnabled = hasDocument }
        saveButton?.isEnabled = hasDocument && activeSaves == 0
        shareButton?.isEnabled = hasDocument && activeSaves == 0
        if active?.hasReviewDraft == true {
            saveButton?.title = "Save Review Copy…"
        } else {
            saveButton?.title = active?.marks.isEmpty == false ? "Save Marked Copy…" : "Save As…"
        }
        empty.isHidden = hasDocument
        sidebar.isHidden = !hasDocument || !sidebarVisible
        tabStrip.isHidden = !hasDocument
        searchBar.isHidden = !hasDocument || !searchVisible
        refreshReviewSidebar()
        refreshMarkEditBar()
        if let active {
            layoutMenu.selectItem(at: Self.layoutModes.firstIndex(of: active.view.displayMode) ?? 1)
        }
        refreshPageAndScale()
        refreshFind()
    }

    private func refreshMarkEditBar() {
        let mark = active.flatMap { tab in tab.marks.first(where: { $0.id == tab.view.selectedDraft }) }
        let hasMarks = active?.marks.isEmpty == false
        let hasDraft = hasMarks || active?.hasReviewDraft == true
        markEditBar.show(mark, hasMarks: hasMarks,
                         canUndo: active?.canUndoMark == true, canRedo: active?.canRedoMark == true,
                         isBusy: draftEditingIsBusy, hasDraft: hasDraft, recoveryEnabled: recoveryEnabled,
                         recoveryState: active?.checkpointState)
    }

    private func refreshPageAndScale() {
        if pageField.currentEditor() == nil {
            pageField.stringValue = active.map { String($0.pageNumber) } ?? ""
        }
        pageTotal.stringValue = active.map { "/ \($0.opened.document.pageCount)" } ?? ""
        if zoomField.currentEditor() == nil {
            zoomField.stringValue = active.map { "\(Int(($0.zoomFactor * 100).rounded()))%" } ?? ""
        }
        refreshReaderStatus()
    }

    private func refreshReaderStatus() {
        let message: String?
        if activeSaves > 0 { message = discoveringPrinters && printOwner === active ? "Finding printers…" : "Working…" }
        else if let recoveryOperation { message = recoveryOperation.status }
        else if openingFiles { message = "Opening PDF…" }
        else if active?.presentationExecution != nil { message = "Preparing page sizes…" }
        else if let navigationFeedback { message = navigationFeedback }
        else if let recoveryMessage { message = recoveryMessage }
        else if let openFailureMessage { message = openFailureMessage }
        else { message = active?.opened.needsReaderPresentation == true ? "Page sizes unavailable" : nil }
        statusBar.isHidden = active == nil && message == nil
        readerStatus.isHidden = active == nil
        messageStatus.stringValue = message ?? ""
        messageStatus.isHidden = message == nil
        messageStatus.toolTip = message
        guard let tab = active else {
            reviewStatus.isHidden = true
            return
        }
        let layout = Self.layoutModes.firstIndex(of: tab.view.displayMode) ?? 1
        let layoutName = layoutMenu.item(at: layout)?.title ?? "Continuous"
        let zoom = Int((tab.zoomFactor * 100).rounded())
        readerStatus.stringValue = "Page \(tab.pageNumber) of \(tab.opened.document.pageCount) · \(layoutName) · \(zoom)%"
        let context = tab.reviewStatus
        reviewStatus.stringValue = context ?? ""
        reviewStatus.isHidden = context == nil
        reviewStatus.toolTip = context
    }

    private func refreshFind() {
        searchStatus.stringValue = active?.search.status ?? ""
        let canStep = active.map { !$0.search.searching && !$0.search.matches.isEmpty } ?? false
        searchControls.forEach { $0.isEnabled = canStep }
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(changeAppearance(_:)):
            menuItem.state = menuItem.representedObject as? String == readerAppearance.rawValue ? .on : .off
            return true
        case #selector(toggleSidebar):
            menuItem.state = sidebarVisible ? .on : .off
            return active != nil
        case #selector(retryPageSizes):
            return active.map(canRetryPageSizes(in:)) == true
        case #selector(exportReviewCopy):
            return !modalInProgress && activeSaves == 0 && active?.hasReview == true && active?.presentationExecution == nil
        case #selector(reviewRevisions), #selector(goToReviewRemark):
            return !modalInProgress && !draftEditingIsBusy && active?.hasReview == true && active?.presentationExecution == nil
        case #selector(newReviewRevision), #selector(addReviewRemark), #selector(editReviewRemark):
            return !modalInProgress && !draftEditingIsBusy && active.map {
                let document = $0.opened.document
                return (menuItem.action != #selector(editReviewRemark) || $0.hasReview)
                    && $0.presentationExecution == nil && !document.isLocked && document.allowsCommenting
            } == true
        case #selector(undoReviewEdit), #selector(redoReviewEdit):
            guard !modalInProgress, !draftEditingIsBusy, let tab = active, tab.reviewWasOpened,
                  let review = try? tab.review.get() else { return false }
            return menuItem.action == #selector(undoReviewEdit) ? review.canUndo : review.canRedo
        case #selector(toggleDraftRecovery):
            menuItem.state = recoveryEnabled ? .on : .off
            return !modalInProgress && !recoveryWorkInProgress
        case #selector(recoverDraft): return !modalInProgress && recoveryEnabled && !recoveryWorkInProgress
        case #selector(cancelDraftRecovery):
            return recoveryOperation.map { $0.cancellable && !$0.execution.wasCancelled } == true
        case #selector(deleteRecoveryDrafts): return !modalInProgress && !recoveryWorkInProgress
        case #selector(openPanel): return true
        case #selector(openInNewTab): return !modalInProgress && !openingFiles && active != nil
        case #selector(marksStudio): return !modalInProgress && activeSaves == 0
        case #selector(closeDocument): return !modalInProgress
        case #selector(cancelPageExport), #selector(cancelDraftExports):
            let kind: ExportKind = menuItem.action == #selector(cancelPageExport) ? .pages : .draft
            return copyExports.values.contains {
                $0.tab === active && $0.kind == kind && (try? $0.execution.checkPreparation()) != nil
            }
        case #selector(undoMark): return !modalInProgress && active?.canUndoMark == true
        case #selector(redoMark): return !modalInProgress && active?.canRedoMark == true
        case #selector(removeLastMark), #selector(editDraftMarks):
            return !modalInProgress && active?.marks.isEmpty == false
        case #selector(placeMark), #selector(pasteMark), #selector(placeSavedMark):
            return active != nil && active?.presentationExecution == nil && activeSaves == 0 && !modalInProgress
        case #selector(savePanel), #selector(sharePDF), #selector(revealSavedFile), #selector(copySavedFilePath),
             #selector(printDocument), #selector(quickPrintDocument),
             #selector(editPages):
            return active != nil && activeSaves == 0 && !modalInProgress
        default: return active != nil
        }
    }

    private func outlineChildren(_ item: Any?) -> [ReaderBookmark] {
        (item as? ReaderBookmark)?.children ?? active?.bookmarks ?? []
    }

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        outlineChildren(item).count
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        (item as? ReaderBookmark)?.children.isEmpty == false
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        let children = outlineChildren(item)
        guard children.indices.contains(index) else { return NSNull() }
        return children[index]
    }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        NSTextField(labelWithString: (item as? ReaderBookmark)?.label ?? "")
    }

    func outlineViewSelectionDidChange(_ notification: Notification) {
        guard outline.selectedRow >= 0,
              let item = outline.item(atRow: outline.selectedRow) as? ReaderBookmark,
              let active,
              let destination = item.destination, let number = item.pageNumber,
              destination.page?.document === active.opened.document else { return }
        active.go(to: number)
        active.view.go(to: destination)
    }

    private func configure(_ field: NSTextField, label: String, action: Selector, width: CGFloat) {
        field.placeholderString = label
        field.setAccessibilityLabel(label)
        field.alignment = .center
        field.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        field.target = self
        field.action = action
        field.widthAnchor.constraint(equalToConstant: width).isActive = true
        documentControls.append(field)
    }

    private func button(_ title: String, action: Selector, needsDocument: Bool = false) -> NSButton {
        let button = NSButton(title: title, target: self, action: action)
        if needsDocument { documentControls.append(button) }
        return button
    }

    private func icon(_ name: String, label: String, action: Selector, needsDocument: Bool = false) -> NSButton {
        let button = NSButton(
            image: NSImage(systemSymbolName: name, accessibilityDescription: label) ?? NSImage(),
            target: self, action: action
        )
        button.bezelStyle = .texturedRounded
        button.setAccessibilityLabel(label)
        button.toolTip = label
        if needsDocument { documentControls.append(button) }
        return button
    }
}

final class ReaderWindow: NSWindow {
    weak var workspace: Workspace?

    override func sendEvent(_ event: NSEvent) {
        if attachedSheet == nil, let workspace {
            if event.type == .keyDown {
                if event.keyCode == 53, workspace.dismissReaderTools() { return }
                if event.charactersIgnoringModifiers == "\u{F706}" {
                    let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
                    if modifiers.isEmpty || modifiers == .shift,
                       workspace.findWithFunctionKey(direction: modifiers.contains(.shift) ? -1 : 1) { return }
                }
            }
            if let reader = workspace.active?.view {
                switch event.type {
                case .leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown:
                    reader.cancelViewportAnchors()
                default: break
                }
                if event.type == .scrollWheel, reader.handleWheelZoom(event) { return }
                if reader.handlePageGesture(event) { return }
            }
        }
        if attachedSheet == nil, workspace?.active?.view.handleDraftEvent(event) == true { return }
        super.sendEvent(event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if attachedSheet == nil, event.charactersIgnoringModifiers?.lowercased() == "z",
           modifiers == .command || modifiers == [.command, .shift] {
            let undoing = modifiers == .command
            if let text = firstResponder as? NSTextView {
                if let manager = text.undoManager, undoing ? manager.canUndo : manager.canRedo {
                    if undoing { manager.undo() } else { manager.redo() }
                    return true
                }
                return super.performKeyEquivalent(with: event)
            }
            if workspace?.stepHistoryShortcut(undoing: undoing) == true { return true }
        }
        if event.keyCode == 48, event.modifierFlags.intersection([.command, .control, .option]) == .control,
           attachedSheet == nil, workspace?.active != nil {
            workspace?.cycleTabs(event.modifierFlags.contains(.shift) ? -1 : 1)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

private final class FileDropView: NSView {
    var didDropFiles: (([URL]) -> Void)?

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

private func row(_ items: [NSView]) -> NSStackView {
    let view = NSStackView()
    configureRow(view, items: items)
    return view
}

private func configureRow(_ view: NSStackView, items: [NSView]) {
    view.distribution = .fill
    view.orientation = .horizontal
    view.alignment = .centerY
    view.spacing = 6
    view.edgeInsets = NSEdgeInsets(top: 6, left: 12, bottom: 6, right: 12)
    items.forEach { view.addArrangedSubview($0) }
}

private func spacer() -> NSView {
    let view = NSView()
    view.setContentHuggingPriority(.defaultLow, for: .horizontal)
    return view
}

private func addRow(_ view: NSView, to stack: NSStackView) {
    stack.addArrangedSubview(view)
    let width = view.widthAnchor.constraint(equalTo: stack.widthAnchor)
    width.priority = .defaultHigh
    width.isActive = true
}

private func separator(in stack: NSStackView) {
    let box = NSBox()
    box.boxType = .separator
    addRow(box, to: stack)
}

private func pin(_ view: NSView, inside parent: NSView) {
    parent.addSubview(view)
    view.translatesAutoresizingMaskIntoConstraints = false
    NSLayoutConstraint.activate([
        view.topAnchor.constraint(equalTo: parent.topAnchor),
        view.bottomAnchor.constraint(equalTo: parent.bottomAnchor),
        view.leadingAnchor.constraint(equalTo: parent.leadingAnchor),
        view.trailingAnchor.constraint(equalTo: parent.trailingAnchor)
    ])
}
