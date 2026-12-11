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
                spooler: URL = URL(fileURLWithPath: "/usr/bin/lp"),
                responseTimeout: DispatchTimeInterval = .seconds(30)) throws -> String {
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
        let finished = DispatchSemaphore(value: 0)
        command.terminationHandler = { _ in finished.signal() }
        try execution.launch(command, submitting: true)
        try? response.fileHandleForWriting.close()
        let deadline = DispatchTime.now() + responseTimeout
        var receipt = SubmissionReceipt()
        let fullyRead = receipt.drain(response.fileHandleForReading, until: deadline)
        try? response.fileHandleForReading.close()
        let ended = finished.wait(timeout: deadline) == .success
        if !ended, command.isRunning {
            kill(command.processIdentifier, SIGKILL)
        }
        command.waitUntilExit()
        guard fullyRead, ended, command.terminationStatus == 0, let requestID = receipt.requestID else {
            throw PrintError.unconfirmed(receipt.diagnostic)
        }
        return requestID
    }

    private struct SubmissionReceipt {
        private static let retainedBytes = 4096
        private static let prefix = "request id is "
        private var diagnostics = Data()
        private var line: [UInt8] = []
        private var discardingLongLine = false
        private(set) var requestID: String?

        var diagnostic: String {
            String(String(decoding: diagnostics, as: UTF8.self).prefix(1000))
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }

        mutating func drain(_ handle: FileHandle, until deadline: DispatchTime) -> Bool {
            var source = pollfd(fd: handle.fileDescriptor, events: Int16(POLLIN), revents: 0)
            var buffer = [UInt8](repeating: 0, count: 16 * 1024)
            while true {
                let now = DispatchTime.now().uptimeNanoseconds
                guard now < deadline.uptimeNanoseconds else { return false }
                let milliseconds = (deadline.uptimeNanoseconds - now) / 1_000_000 + 1
                let ready = poll(&source, 1, Int32(clamping: milliseconds))
                if ready < 0, errno == EINTR { continue }
                guard ready > 0 else { return false }
                let count = buffer.withUnsafeMutableBytes { read(source.fd, $0.baseAddress, $0.count) }
                if count < 0, errno == EINTR { continue }
                guard count >= 0 else { return false }
                if count == 0 {
                    finishLine()
                    return true
                }
                consume(buffer.prefix(count))
            }
        }

        private mutating func consume(_ bytes: ArraySlice<UInt8>) {
            diagnostics.append(contentsOf: bytes.prefix(Self.retainedBytes - diagnostics.count))
            for byte in bytes {
                if requestID != nil { break }
                if byte == 10 {
                    finishLine()
                } else if line.count < Self.retainedBytes {
                    line.append(byte)
                } else {
                    discardingLongLine = true
                }
            }
        }

        private mutating func finishLine() {
            if requestID == nil, !discardingLongLine, line.starts(with: Self.prefix.utf8) {
                let text = String(decoding: line, as: UTF8.self)
                if let range = text.range(of: #"^request id is \S+-[0-9]+"#, options: .regularExpression) {
                    requestID = String(text[range].dropFirst(Self.prefix.count))
                }
            }
            line.removeAll(keepingCapacity: true)
            discardingLongLine = false
        }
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
