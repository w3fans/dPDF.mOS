import AppKit
import Darwin
import PDFKit

struct QuickPrint: Sendable {
    enum Destination: Equatable, Sendable {
        case systemDefault
        case installed(String)
        case manual(String)

        var queueID: String? {
            switch self {
            case .systemDefault: return nil
            case .installed(let id), .manual(let id): return id
            }
        }
    }

    struct Spool {
        let data: Data
        let arguments: [String]
    }

    private let snapshot: OpenedPDF.PrintSnapshot
    private let selected: IndexSet
    private let pageCount: Int
    private let reviewState: ReviewState?
    private let useSavedReviewState: Bool
    private let fit: Bool
    private let options: [String]
    private let ranges: String?
    private let assemblyTool: URL?

    init(opened: OpenedPDF, pages: PDFPageSelection, fit: Bool, queue: String?,
         reviewState: ReviewState? = nil, useSavedReviewState: Bool = false) throws {
        snapshot = try opened.printSnapshot()
        pageCount = opened.document.pageCount
        selected = try pages.indices(count: pageCount)
        self.reviewState = reviewState
        self.useSavedReviewState = useSavedReviewState
        self.fit = fit
        options = (queue.map { ["-d", $0] } ?? []) + [
            "-t", opened.url.deletingPathExtension().lastPathComponent,
            "-n", "1", "-o", "document-format=application/pdf",
            "-o", "print-scaling=\(fit ? "fit" : "none")", "-o", "number-up=1", "-o", "job-sheets=none",
        ]
        assemblyTool = snapshot.isEncrypted ? nil : opened.assemblyTool
        if !snapshot.isEncrypted, selected.count != pageCount {
            ranges = selected.rangeView.map { range in
                let first = range.lowerBound + 1
                return range.count == 1 ? String(first) : "\(first)-\(range.upperBound)"
            }.joined(separator: ",")
        } else {
            ranges = nil
        }
    }

    func preparedForSubmission(execution: PrintExecution = PrintExecution()) throws -> Spool {
        try execution.checkPreparation()
        var data = snapshot.bytes
        let document = snapshot.isEncrypted || reviewState != nil || useSavedReviewState
            ? try snapshot.documentForPrinting() : nil
        if !fit {
            let quartz = document?.documentRef ?? CGDataProvider(data: data as CFData).flatMap(CGPDFDocument.init)
            guard let quartz, quartz.numberOfPages == pageCount else { throw PrintError.unavailable }
            // CUPS receives the original vector units. Validate them before sending the snapshot.
            _ = try NativePrint.requiresPhysicalScaling(in: quartz, selecting: selected,
                                                        checkCancellation: execution.checkPreparation)
        }
        if let document {
            guard document.pageCount == pageCount else { throw PrintError.unavailable }
            if let assemblyTool, let updated = try? ReviewRevisions.streamPreservingPrint(
                data, document: document, state: reviewState, useSavedState: useSavedReviewState,
                tool: assemblyTool, execution: execution
            ) {
                data = updated
            } else {
                try execution.checkPreparation()
                let appliedReview = try ReviewRevisions.prepareForPrint(document, state: reviewState,
                                                                       useSavedState: useSavedReviewState,
                                                                       checkCancellation: execution.checkPreparation)
                if snapshot.isEncrypted {
                    data = try NativePrint.printablePDF(document, selecting: selected,
                                                        highQuality: snapshot.allowsHighQualityPrinting(in: document,
                                                                                                        execution: execution),
                                                        checkCancellation: execution.checkPreparation)
                } else if appliedReview {
                    guard let updated = document.dataRepresentation(),
                          let reopened = PDFDocument(data: updated), reopened.pageCount == pageCount else {
                        throw PrintError.unavailable
                    }
                    data = updated
                }
            }
        }
        var spoolRanges = ranges
        if let assemblyTool, ranges != nil, selected.rangeView.count > 1,
           let compact = try? PageAssembly.printSubset(of: data, pages: selected, tool: assemblyTool,
                                                       execution: execution) {
            data = compact
            spoolRanges = nil
        }
        try execution.checkPreparation()
        return Spool(data: data, arguments: options + (spoolRanges.map { ["-P", $0] } ?? []) + ["-"])
    }

    func submit(execution: PrintExecution = PrintExecution(),
                spooler: URL = URL(fileURLWithPath: "/usr/bin/lp")) throws -> String {
        let spool = try preparedForSubmission(execution: execution)
        var name = Array(FileManager.default.temporaryDirectory.appendingPathComponent("dpdf-spool-XXXXXX").path.utf8CString)
        let descriptor = mkstemp(&name)
        guard descriptor >= 0 else { throw PDFError.systemError() }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        // lp reads the snapshot from stdin. No document path is passed to it.
        guard unlink(name) == 0 else { throw PDFError.systemError() }
        try handle.write(contentsOf: spool.data)
        try handle.seek(toOffset: 0)

        let command = Process()
        command.executableURL = spooler
        command.arguments = spool.arguments
        var environment = ProcessInfo.processInfo.environment
        environment["LC_ALL"] = "C"
        command.environment = environment
        command.standardInput = handle
        let response = Pipe()
        command.standardOutput = response
        command.standardError = response
        try execution.launch(command, submitting: true)
        let timeout = DispatchWorkItem {
            if command.isRunning { kill(command.processIdentifier, SIGKILL) }
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 30, execute: timeout)
        defer { timeout.cancel() }
        let output = String(decoding: response.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        command.waitUntilExit()
        guard command.terminationStatus == 0,
              let range = output.range(of: #"(?m)^request id is \S+-[0-9]+"#, options: .regularExpression) else {
            throw PrintError.unconfirmed(String(output.prefix(1000)).trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return String(output[range].dropFirst("request id is ".count))
    }
}

final class PrintExecution: @unchecked Sendable {
    private enum Phase { case preparing, cancelled, submitting }
    private let lock = NSLock()
    private var phase = Phase.preparing
    private var helper: Process?

    var wasCancelled: Bool { lock.withLock { phase == .cancelled } }

    func cancelPreparation() {
        lock.withLock {
            guard phase == .preparing else { return }
            phase = .cancelled
            if let helper, helper.isRunning { kill(helper.processIdentifier, SIGKILL) }
        }
    }

    func checkPreparation() throws {
        try lock.withLock {
            guard phase == .preparing else { throw PrintError.cancelled }
        }
    }

    func launch(_ process: Process, submitting: Bool) throws {
        try lock.withLock {
            // Launch and the cancellation check are atomic. After lp starts,
            // let it report the outcome because CUPS may already own the job.
            guard phase == .preparing else { throw PrintError.cancelled }
            try process.run()
            if submitting {
                phase = .submitting
            } else {
                helper = process
            }
        }
    }

    func finishedPreparing(with process: Process) {
        lock.withLock {
            if helper === process { helper = nil }
        }
    }
}
