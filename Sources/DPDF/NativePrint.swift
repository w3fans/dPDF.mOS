import AppKit
import PDFKit

enum PrintError: LocalizedError {
    case invalidRange(Int)
    case restricted
    case customActualSize
    case quickRequiresUnencrypted
    case unconfirmed(String)
    case unavailable
    case unsupportedDestination
    case failed

    var errorDescription: String? {
        switch self {
        case .invalidRange(let count): return "Enter up to 64 page ranges within 1–\(count), such as 1–3,7."
        case .restricted: return "This PDF does not allow printing."
        case .customActualSize: return "Actual Size is unavailable for custom page units. Choose Fit to Paper."
        case .quickRequiresUnencrypted: return "Choose Print for password-protected PDFs."
        case .unconfirmed(let response):
            let message = "CUPS did not confirm the job. Check the print queue before sending it again."
            return response.isEmpty ? message : message + "\n\n" + response
        case .unavailable: return "macOS could not prepare the print job."
        case .unsupportedDestination: return "Choose a printer, Preview, or Save as PDF."
        case .failed: return "The print operation did not complete."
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
        let document = try opened.documentForPrinting()
        let count = document.pageCount
        let selected = try pages.indices(count: count)
        if let reviewState { try ReviewRevisions.prepareForPrint(document, state: reviewState) }
        if !fit {
            for index in selected {
                var unit: CGPDFReal = 1
                if let dictionary = document.page(at: index)?.pageRef?.dictionary,
                   CGPDFDictionaryGetNumber(dictionary, "UserUnit", &unit), unit != 1 {
                    throw PrintError.customActualSize
                }
            }
        }
        if selected.count != count {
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

    func chooseDestination() -> Bool {
        let panel = operation.printPanel
        panel.options = [.showsCopies, .showsPaperSize, .showsOrientation, .showsPreview]
        let previous = NSPrintOperation.current
        NSPrintOperation.current = operation
        defer { NSPrintOperation.current = previous }
        return panel.runModal(with: operation.printInfo) == NSApplication.ModalResponse.OK.rawValue
    }

    func run(protecting sources: [PDFSource], pdfDestination: () -> URL?) throws {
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
            try PDFSource.check(output, against: sources)
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("dpdf-print-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: directory) }
            let temporary = directory.appendingPathComponent("print.pdf")
            info.dictionary()[key] = temporary
            try deliver()
            try PDFSource.write(Data(contentsOf: temporary), to: output, protecting: sources)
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
