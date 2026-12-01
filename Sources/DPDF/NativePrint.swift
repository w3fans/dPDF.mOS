import AppKit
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

struct RecentPrinter {
    private static let key = "LastSuccessfulPrinter"
    var defaults = UserDefaults.standard

    func name(among queues: [String]) -> String? {
        guard let saved = defaults.string(forKey: Self.key), queues.contains(saved) else { return nil }
        return saved
    }

    func submit(to queue: String, among queues: [String], deliver: () throws -> Void) throws {
        try deliver()
        if queues.contains(queue) { defaults.set(queue, forKey: Self.key) }
    }
}

final class NativePrint {
    private let document: PDFDocument
    private let operation: NSPrintOperation
    private let recentPrinter: RecentPrinter?

    init(opened: OpenedPDF, pages: PDFPageSelection, fit: Bool, info: NSPrintInfo = .shared,
         recentPrinter: RecentPrinter? = nil, reviewState: ReviewState? = nil) throws {
        let source = try opened.printSnapshot()
        var document = try source.documentForPrinting()
        let count = document.pageCount
        let selected = try pages.indices(count: count)
        if let reviewState { try ReviewRevisions.prepareForPrint(document, state: reviewState) }
        let needsPhysicalUnits = !fit && selected.contains { Self.userUnit(of: document.page(at: $0)) != 1 }
        // Removing pages from a protected document can be denied independently of printing.
        if document.isEncrypted || needsPhysicalUnits {
            let data = try Self.printablePDF(document, selecting: selected,
                                             highQuality: source.allowsHighQualityPrinting(in: document))
            guard let snapshot = PDFDocument(data: data) else { throw PrintError.unavailable }
            document = snapshot
        } else if selected.count != count {
            let removed = IndexSet(integersIn: 0..<count).subtracting(selected)
            for index in removed.reversed() { document.removePage(at: index) }
        }
        let settings = info.copy() as! NSPrintInfo
        if let name = recentPrinter?.name(among: NSPrinter.printerNames), let printer = NSPrinter(name: name) {
            settings.printer = printer
        }
        settings.dictionary()[NSPrintInfo.AttributeKey.allPages] = true
        settings.scalingFactor = 1
        guard let operation = document.printOperation(
            for: settings, scalingMode: fit ? .pageScaleToFit : .pageScaleNone, autoRotate: true
        ) else { throw PrintError.unavailable }
        operation.jobTitle = opened.url.deletingPathExtension().lastPathComponent
        operation.showsPrintPanel = false
        self.document = document
        self.operation = operation
        self.recentPrinter = recentPrinter
    }

    private static func userUnit(of page: PDFPage?) -> CGFloat {
        var unit: CGPDFReal = 1
        if let dictionary = page?.pageRef?.dictionary {
            _ = CGPDFDictionaryGetNumber(dictionary, "UserUnit", &unit)
        }
        return unit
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
            let unit = userUnit(of: page)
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

    func run(protecting sources: [PDFSource], checkingNewSources: () -> [PDFSource] = { [] },
             pdfDestination: () -> URL?) throws {
        let info = operation.printInfo
        switch info.jobDisposition {
        case .spool:
            if let recentPrinter {
                try recentPrinter.submit(to: info.printer.name, among: NSPrinter.printerNames, deliver: deliver)
            } else {
                try deliver()
            }
        case .preview:
            try deliver()
        case .save:
            let key = NSPrintInfo.AttributeKey.jobSavingURL
            guard let output = info.dictionary()[key] as? URL ?? pdfDestination() else { return }
            let protected = sources + checkingNewSources()
            try PDFSource.check(output, against: protected)
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("dpdf-print-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: directory) }
            let temporary = directory.appendingPathComponent("print.pdf")
            info.dictionary()[key] = temporary
            try deliver()
            let staged = try PDFSource.stage(Data(contentsOf: temporary), to: output, protecting: protected)
            try staged.publish(protecting: checkingNewSources())
        case .cancel:
            return
        default:
            throw PrintError.unsupportedDestination
        }
    }

    private func deliver() throws {
        guard operation.run() else { throw PrintError.failed }
    }
}
