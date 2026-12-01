import AppKit
import Darwin
import PDFKit

struct QuickPrint {
    let data: Data
    private let options: [String]
    private let ranges: String?
    private let subset: (pages: IndexSet, tool: URL)?

    var arguments: [String] { options + (ranges.map { ["-P", $0] } ?? []) + ["-"] }

    init(opened: OpenedPDF, pages: PDFPageSelection, fit: Bool, queue: String,
         reviewState: ReviewState? = nil) throws {
        let document = try opened.documentForPrinting()
        let selected = try pages.indices(count: document.pageCount)
        if let reviewState { try ReviewRevisions.prepareForPrint(document, state: reviewState) }
        if document.isEncrypted {
            data = try NativePrint.printablePDF(document, selecting: selected)
        } else if reviewState != nil {
            guard let updated = document.dataRepresentation(),
                  let reopened = PDFDocument(data: updated), reopened.pageCount == document.pageCount else {
                throw PrintError.unavailable
            }
            data = updated
        } else {
            data = opened.snapshot
        }
        options = [
            "-d", queue, "-t", opened.url.deletingPathExtension().lastPathComponent,
            "-n", "1", "-o", "document-format=application/pdf",
            "-o", "print-scaling=\(fit ? "fit" : "none")", "-o", "number-up=1", "-o", "job-sheets=none",
        ]
        if !document.isEncrypted, selected.count != document.pageCount {
            ranges = selected.rangeView.map { range in
                let first = range.lowerBound + 1
                return range.count == 1 ? String(first) : "\(first)-\(range.upperBound)"
            }.joined(separator: ",")
            subset = selected.rangeView.count > 1 ? opened.assemblyTool.map { (selected, $0) } : nil
        } else {
            ranges = nil
            subset = nil
        }
    }

    private init(data: Data, options: [String]) {
        self.data = data
        self.options = options
        ranges = nil
        subset = nil
    }

    func preparedForSubmission() -> QuickPrint {
        guard let subset,
              let compact = try? PageAssembly.printSubset(of: data, pages: subset.pages, tool: subset.tool) else {
            return self
        }
        return QuickPrint(data: compact, options: options)
    }

    func submit() throws -> String {
        let spool = preparedForSubmission()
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
        command.executableURL = URL(fileURLWithPath: "/usr/bin/lp")
        command.arguments = spool.arguments
        var environment = ProcessInfo.processInfo.environment
        environment["LC_ALL"] = "C"
        command.environment = environment
        command.standardInput = handle
        let response = Pipe()
        command.standardOutput = response
        command.standardError = response
        try command.run()
        let timeout = DispatchWorkItem {
            if command.isRunning { command.terminate() }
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
