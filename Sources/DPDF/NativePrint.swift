import AppKit
import ApplicationServices
import PDFKit

enum PrintError: LocalizedError {
    case invalidRange(Int)
    case restricted
    case invalidPageSize
    case unconfirmed(String)
    case unavailable
    case unsupportedDestination
    case failed
    case cancelled

    var errorDescription: String? {
        switch self {
        case .invalidRange(let count): return "Enter up to 64 page ranges within 1–\(count), such as 1–3,7."
        case .restricted: return "This PDF does not allow printing."
        case .invalidPageSize: return "A selected page has an invalid physical size."
        case .unconfirmed(let response):
            let message = "CUPS did not confirm the job. Check the print queue before sending it again."
            return response.isEmpty ? message : message + "\n\n" + response
        case .unavailable: return "macOS could not prepare the print job."
        case .unsupportedDestination: return "Choose a printer, Preview, or Save as PDF."
        case .failed: return "The print operation did not complete."
        case .cancelled: return "Quick Print was cancelled before submission."
        }
    }
}

enum PDFPageSelection {
    case all
    case current(Int)
    case ranges(String)

    func indices(count: Int) throws -> IndexSet {
        guard count > 0 else { throw PrintError.invalidRange(count) }
        switch self {
        case .all:
            return IndexSet(integersIn: 0..<count)
        case .current(let page):
            guard (1...count).contains(page) else { throw PrintError.invalidRange(count) }
            return IndexSet(integer: page - 1)
        case .ranges(let text):
            let groups = text.replacingOccurrences(of: "–", with: "-").split(
                separator: ",", maxSplits: 64, omittingEmptySubsequences: false)
            guard (1...64).contains(groups.count) else { throw PrintError.invalidRange(count) }
            var pages = IndexSet()
            for group in groups {
                let ends = group.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
                guard let firstText = ends.first, let lastText = ends.last,
                      let first = Int(firstText.trimmingCharacters(in: .whitespaces)),
                      let last = Int(lastText.trimmingCharacters(in: .whitespaces)),
                      first > 0, first <= last, last <= count else { throw PrintError.invalidRange(count) }
                pages.insert(integersIn: (first - 1)..<last)
            }
            return pages
        }
    }
}

struct PrintQueue: Codable, Equatable, Sendable {
    let id: String
    let displayName: String

    static func installed() -> [PrintQueue] {
        var printers: Unmanaged<CFArray>?
        guard PMServerCreatePrinterList(nil, &printers) == noErr, let list = printers?.takeRetainedValue()
        else { return [] }
        return (0..<CFArrayGetCount(list)).compactMap { index in
            CFArrayGetValueAtIndex(list, index).flatMap { queue(for: OpaquePointer($0)) }
        }.sorted { first, second in
            let order = first.displayName.localizedStandardCompare(second.displayName)
            return order == .orderedSame ? first.id < second.id : order == .orderedAscending
        }
    }

    static func selected(in info: NSPrintInfo) -> PrintQueue? {
        var printer: PMPrinter?
        guard PMSessionGetCurrentPrinter(OpaquePointer(info.pmPrintSession()), &printer) == noErr,
              let printer else { return nil }
        return queue(for: printer)
    }

    private static func queue(for printer: PMPrinter) -> PrintQueue? {
        guard let id = printerString(PMPrinterGetID(printer)), !id.isEmpty else { return nil }
        return PrintQueue(id: id, displayName: printerString(PMPrinterGetName(printer)) ?? id)
    }

    // Older SDKs import these borrowed PrintCore strings as Unmanaged.
    private static func printerString(_ value: Unmanaged<CFString>?) -> String? {
        value?.takeUnretainedValue() as String?
    }

    private static func printerString(_ value: CFString?) -> String? {
        value as String?
    }

    func select(in info: NSPrintInfo) {
        guard let printer = PMPrinterCreateFromPrinterID(id as CFString) else { return }
        defer { PMRelease(UnsafeRawPointer(printer)) }
        if PMSessionSetCurrentPMPrinter(OpaquePointer(info.pmPrintSession()), printer) == noErr {
            info.updateFromPMPrintSettings()
        }
    }
}

struct RecentPrinter {
    private static let key = "LastSuccessfulPrinter"
    private static let quickPrintFallbackKey = "LastQuickPrintFallback"
    var defaults = UserDefaults.standard

    var quickPrintFallback: QuickPrint.Destination? {
        guard let value = defaults.object(forKey: Self.quickPrintFallbackKey) as? String else { return nil }
        return value.isEmpty ? .systemDefault : .manual(value)
    }

    func queue(among queues: [PrintQueue]) -> PrintQueue? {
        guard let saved = defaults.object(forKey: Self.key) as? String else { return nil }
        if let match = queues.first(where: { $0.id == saved }) { return match }
        // Earlier builds saved the display name. Only restore an unambiguous match.
        let legacy = queues.filter { $0.displayName == saved }
        return legacy.count == 1 ? legacy.first : nil
    }

    func submit(to queueID: String, among queues: [PrintQueue], deliver: () throws -> Void) throws {
        try deliver()
        rememberQuickPrint(.installed(queueID), among: queues)
    }

    func rememberQuickPrint(_ destination: QuickPrint.Destination, among queues: [PrintQueue]) {
        switch destination {
        case .systemDefault:
            defaults.set("", forKey: Self.quickPrintFallbackKey)
        case .manual(let id):
            defaults.set(id, forKey: Self.quickPrintFallbackKey)
            defaults.set(id, forKey: Self.key)
        case .installed(let id):
            guard queues.contains(where: { $0.id == id }) else { return }
            defaults.removeObject(forKey: Self.quickPrintFallbackKey)
            defaults.set(id, forKey: Self.key)
        }
    }
}

final class NativePrint {
    enum Outcome {
        case completed(printer: String?)
        case cancelled
    }

    struct Preparation: Sendable {
        let source: PDFSource
        let title: String
        let fit: Bool
        private let snapshot: OpenedPDF.PrintSnapshot
        private let pageCount: Int
        private let selected: IndexSet
        private let assemblyTool: URL?
        private let reviewState: ReviewState?
        private let useSavedReviewState: Bool

        init(opened: OpenedPDF, pages: PDFPageSelection, fit: Bool, reviewState: ReviewState? = nil,
             useSavedReviewState: Bool = false) throws {
            snapshot = try opened.printSnapshot()
            pageCount = opened.document.pageCount
            selected = try pages.indices(count: pageCount)
            assemblyTool = snapshot.isEncrypted ? nil : opened.assemblyTool
            source = opened.source
            title = opened.url.deletingPathExtension().lastPathComponent
            self.fit = fit
            self.reviewState = reviewState
            self.useSavedReviewState = useSavedReviewState
        }

        func prepare(execution: PrintExecution = PrintExecution()) throws -> Prepared {
            try execution.checkPreparation()
            var document = try snapshot.documentForPrinting()
            guard document.pageCount == pageCount else { throw PrintError.unavailable }
            var needsPhysicalUnits = false
            if !fit {
                guard let quartz = document.documentRef, quartz.numberOfPages == pageCount else {
                    throw PrintError.unavailable
                }
                needsPhysicalUnits = try NativePrint.requiresPhysicalScaling(in: quartz, selecting: selected,
                                                                             checkCancellation: execution.checkPreparation)
            }
            if selected.count != pageCount, !needsPhysicalUnits, let assemblyTool,
               let compact = try? compactDocument(document, tool: assemblyTool, execution: execution) {
                try execution.checkPreparation()
                return Prepared(document: compact, title: title, fit: fit)
            }
            try execution.checkPreparation()
            try ReviewRevisions.prepareForPrint(document, state: reviewState, useSavedState: useSavedReviewState,
                                                checkCancellation: execution.checkPreparation)
            // Protected documents may prohibit removing pages independently of print permissions.
            if document.isEncrypted || needsPhysicalUnits {
                let highQuality = snapshot.allowsHighQualityPrinting(in: document, execution: execution)
                try execution.checkPreparation()
                let data = try NativePrint.printablePDF(document, selecting: selected, highQuality: highQuality,
                                                        checkCancellation: execution.checkPreparation)
                guard let rendered = PDFDocument(data: data) else { throw PrintError.unavailable }
                document = rendered
            } else if selected.count != pageCount {
                let removed = IndexSet(integersIn: 0..<pageCount).subtracting(selected)
                for index in removed.reversed() {
                    try execution.checkPreparation()
                    document.removePage(at: index)
                }
            }
            try execution.checkPreparation()
            guard document.pageCount == selected.count else { throw PrintError.unavailable }
            return Prepared(document: document, title: title, fit: fit)
        }

        private func compactDocument(_ document: PDFDocument, tool: URL, execution: PrintExecution) throws -> PDFDocument {
            let filtered = try ReviewRevisions.streamPreservingPrint(snapshot.bytes, document: document, state: reviewState,
                                                                     useSavedState: useSavedReviewState, tool: tool,
                                                                     execution: execution)
            let data = try PageAssembly.printSubset(of: filtered, pages: selected, tool: tool,
                                                    execution: execution, preserveCatalog: true)
            guard let compact = PDFDocument(data: data), compact.pageCount == selected.count,
                  compact.allowsPrinting else { throw PrintError.unavailable }
            return compact
        }
    }

    // The worker owns this separate document until preparation returns. The print
    // operation takes it over on the main thread without sharing the reader document.
    struct Prepared: @unchecked Sendable {
        fileprivate let document: PDFDocument
        fileprivate let title: String
        fileprivate let fit: Bool
    }

    private let document: PDFDocument
    private let operation: NSPrintOperation
    private let recentPrinter: RecentPrinter?

    convenience init(opened: OpenedPDF, pages: PDFPageSelection, fit: Bool, info: NSPrintInfo = .shared,
                     recentPrinter: RecentPrinter? = nil, reviewState: ReviewState? = nil) throws {
        let preparation = try Preparation(opened: opened, pages: pages, fit: fit, reviewState: reviewState)
        try self.init(prepared: preparation.prepare(), info: info, recentPrinter: recentPrinter)
    }

    init(prepared: Prepared, info: NSPrintInfo = .shared, recentPrinter: RecentPrinter? = nil,
         showsProgress: Bool = true) throws {
        let document = prepared.document
        let settings = info.copy() as! NSPrintInfo
        recentPrinter?.queue(among: PrintQueue.installed())?.select(in: settings)
        settings.dictionary()[NSPrintInfo.AttributeKey.allPages] = true
        settings.scalingFactor = 1
        guard let operation = document.printOperation(
            for: settings, scalingMode: prepared.fit ? .pageScaleToFit : .pageScaleNone, autoRotate: true
        ) else { throw PrintError.unavailable }
        operation.jobTitle = prepared.title
        operation.showsPrintPanel = false
        if !showsProgress { operation.showsProgressPanel = false }
        self.document = document
        self.operation = operation
        self.recentPrinter = recentPrinter
    }

    static func requiresPhysicalScaling(in document: CGPDFDocument, selecting indices: IndexSet,
                                        checkCancellation: () throws -> Void) throws -> Bool {
        var requiresScaling = false
        for index in indices {
            try checkCancellation()
            guard let page = document.page(at: index + 1) else { throw PrintError.unavailable }
            guard let unit = PhysicalPDF.declaredUnit(of: page) else { throw PrintError.invalidPageSize }
            if unit != 1 { requiresScaling = true }
        }
        return requiresScaling
    }

    // PDFKit's print operation measures PDF coordinates in 1/72-inch points.
    // Put the physical units into its page boxes before sending the job.
    static func printablePDF(_ document: PDFDocument, selecting indices: IndexSet, highQuality: Bool,
                             checkCancellation: () throws -> Void = {}) throws -> Data {
        guard !document.isLocked, document.allowsPrinting else { throw PrintError.restricted }
        let rasterDPI: CGFloat? = !highQuality ? 150 : document.allowsCopying ? nil : 300
        let data = NSMutableData()
        guard let consumer = CGDataConsumer(data: data), let context = CGContext(consumer: consumer, mediaBox: nil, nil) else {
            throw PrintError.unavailable
        }
        for index in indices {
            try checkCancellation()
            guard let page = document.page(at: index) else { throw PrintError.unavailable }
            guard let unit = PhysicalPDF.declaredUnit(of: page.pageRef) else { throw PrintError.invalidPageSize }
            let crop = page.bounds(for: .cropBox)
            let sideways = page.rotation % 180 != 0
            let width = (sideways ? crop.height : crop.width) * unit
            let height = (sideways ? crop.width : crop.height) * unit
            guard width.isFinite, height.isFinite, width > 0, height > 0 else { throw PrintError.invalidPageSize }
            var box = CGRect(x: 0, y: 0, width: width, height: height)
            let media = Data(bytes: &box, count: MemoryLayout<CGRect>.size)
            context.beginPDFPage([kCGPDFContextMediaBox as String: media] as CFDictionary)
            for annotation in page.annotations { annotation.shouldDisplay = annotation.shouldPrint }
            if let dpi = rasterDPI {
                let pixelScale = min(dpi / 72, 8192 / max(width, height), sqrt(32_000_000 / width / height))
                let pixelsWide = max(1, Int((width * pixelScale).rounded(.down)))
                let pixelsHigh = max(1, Int((height * pixelScale).rounded(.down)))
                guard let image = CGContext(data: nil, width: pixelsWide, height: pixelsHigh, bitsPerComponent: 8,
                                            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
                    throw PrintError.unavailable
                }
                image.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
                image.fill(CGRect(x: 0, y: 0, width: pixelsWide, height: pixelsHigh))
                image.scaleBy(x: CGFloat(pixelsWide) / width * unit, y: CGFloat(pixelsHigh) / height * unit)
                page.draw(with: .cropBox, to: image)
                guard let raster = image.makeImage() else { throw PrintError.unavailable }
                context.draw(raster, in: box)
            } else {
                context.saveGState()
                context.scaleBy(x: unit, y: unit)
                page.draw(with: .cropBox, to: context)
                context.restoreGState()
            }
            context.endPDFPage()
        }
        try checkCancellation()
        context.closePDF()
        guard let snapshot = PDFDocument(data: data as Data), snapshot.pageCount == indices.count,
              !snapshot.isEncrypted else {
            throw PrintError.unavailable
        }
        return data as Data
    }

    func chooseDestination() -> Bool {
        let panel = operation.printPanel
        panel.options = [.showsCopies, .showsPaperSize, .showsOrientation, .showsPreview]
        let previous = NSPrintOperation.current
        NSPrintOperation.current = operation
        defer { NSPrintOperation.current = previous }
        return panel.runModal(with: operation.printInfo) == NSApplication.ModalResponse.OK.rawValue
    }

    @discardableResult
    func run(protecting sources: [PDFSource], checkingNewSources: () throws -> [PDFSource] = { [] },
             expectedOutputPages: Int? = nil, pdfDestination: () -> URL?) throws -> Outcome {
        let info = operation.printInfo
        if expectedOutputPages != nil, info.jobDisposition != .save {
            throw PrintError.unsupportedDestination
        }
        switch info.jobDisposition {
        case .spool:
            let selected = PrintQueue.selected(in: info)
            if let recentPrinter, let selected {
                try recentPrinter.submit(to: selected.id, among: PrintQueue.installed(), deliver: deliver)
            } else {
                try deliver()
            }
            return .completed(printer: selected?.id)
        case .preview:
            try deliver()
            return .completed(printer: nil)
        case .save:
            let key = NSPrintInfo.AttributeKey.jobSavingURL
            guard let output = info.dictionary()[key] as? URL ?? pdfDestination() else { return .cancelled }
            let protected = try sources + checkingNewSources()
            try PDFSource.check(output, against: protected)
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("dpdf-print-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: directory) }
            let temporary = directory.appendingPathComponent("print.pdf")
            info.dictionary()[key] = temporary
            try deliver()
            let staged = try PDFSource.stage(Data(contentsOf: temporary), to: output, protecting: protected)
            if let expectedOutputPages, try staged.pageCount() != expectedOutputPages {
                throw PrintError.failed
            }
            try staged.publish(protecting: checkingNewSources())
            return .completed(printer: nil)
        case .cancel:
            return .cancelled
        default:
            throw PrintError.unsupportedDestination
        }
    }

    private func deliver() throws {
        guard operation.run() else { throw PrintError.failed }
    }
}
