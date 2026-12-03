import Foundation
import PDFKit

enum PageAssembly {
    struct Selection {
        let source: Int
        let pages: [Int]
    }

    static func hasAnnotationThreads(in document: PDFDocument, pages: IndexSet) -> Bool {
        for index in pages {
            guard let page = document.page(at: index)?.pageRef?.dictionary else { continue }
            var annotations: CGPDFArrayRef?
            guard CGPDFDictionaryGetArray(page, "Annots", &annotations), let annotations else { continue }
            for entry in 0..<CGPDFArrayGetCount(annotations) {
                var annotation: CGPDFDictionaryRef?
                guard CGPDFArrayGetDictionary(annotations, entry, &annotation), let annotation else { continue }
                var linked: CGPDFDictionaryRef?
                if CGPDFDictionaryGetDictionary(annotation, "IRT", &linked)
                    || CGPDFDictionaryGetDictionary(annotation, "Popup", &linked) { return true }
                var subtype: UnsafePointer<CChar>?
                if CGPDFDictionaryGetName(annotation, "Subtype", &subtype), let subtype,
                   String(cString: subtype) == "Popup",
                   CGPDFDictionaryGetDictionary(annotation, "Parent", &linked) { return true }
            }
        }
        return false
    }

    static func stage(sources: [Data], selections: [Selection], rotation: (pages: IndexSet, degrees: Int)? = nil,
                      replacement: (page: Int, unit: CGFloat)? = nil,
                      preserveCatalog: Bool = true, reviewedSource: PDFDocument? = nil,
                      reviewedDonors: [Int: PDFDocument] = [:], copiedThreads: Set<Int> = [],
                      tool: URL, to destination: URL, protecting protected: [PDFSource],
                      execution: PrintExecution? = nil) throws -> PDFStagedWrite {
        let data = try assemble(sources: sources, selections: selections, rotation: rotation,
                                replacement: replacement, preserveCatalog: preserveCatalog,
                                reviewedSource: reviewedSource, reviewedDonors: reviewedDonors,
                                copiedThreads: copiedThreads, tool: tool, execution: execution)
        try execution?.checkPreparation()
        return try PDFSource.stage(data, to: destination, protecting: protected)
    }

    static func printSubset(of data: Data, pages: IndexSet, tool: URL, execution: PrintExecution?,
                            preserveCatalog: Bool = false) throws -> Data {
        try assemble(sources: [data], selections: [.init(source: 0, pages: Array(pages))],
                     preserveCatalog: preserveCatalog, tool: tool, sizeLimit: 256 * 1024 * 1024, execution: execution)
    }

    private static func assemble(sources: [Data], selections: [Selection], rotation: (pages: IndexSet, degrees: Int)? = nil,
                                 replacement: (page: Int, unit: CGFloat)? = nil, preserveCatalog: Bool,
                                 reviewedSource: PDFDocument? = nil,
                                 reviewedDonors: [Int: PDFDocument] = [:], copiedThreads: Set<Int> = [], tool: URL,
                                 sizeLimit: Int? = nil, execution: PrintExecution? = nil) throws -> Data {
        func verifiedReview(_ source: PDFDocument) throws -> ReviewRevisions {
            do {
                return try ReviewRevisions(document: source, requireVerifiedThreads: true) { try execution?.checkPreparation() }
            }
            catch { throw PageEditError.reviewMetadata }
        }
        let originalReview = try reviewedSource.map(verifiedReview)
        let files = FileManager.default
        let temporary = files.temporaryDirectory.appendingPathComponent("dpdf-assembly-" + UUID().uuidString)
        try files.createDirectory(at: temporary, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: temporary) }
        var urls = try sources.enumerated().map { index, bytes in
            try execution?.checkPreparation()
            let url = temporary.appendingPathComponent("source-\(index).pdf")
            guard files.createFile(atPath: url.path, contents: bytes, attributes: [.posixPermissions: 0o600]) else {
                throw PageEditError.assemblyFailed
            }
            return url
        }
        var namespaces = Set([originalReview?.workspacePrefix].compactMap { $0 })
        for (index, donor) in reviewedDonors.sorted(by: { $0.key < $1.key }) {
            let prefix = try verifiedReview(donor).workspacePrefix
            if !namespaces.insert(prefix).inserted {
                urls[index] = try renameReviewAnnotations(in: urls[index], document: donor, prefix: prefix,
                                                         index: index, temporary: temporary, tool: tool, execution: execution)
            }
        }
        var result = temporary.appendingPathComponent("result.pdf")
        var job: [String: Any] = [
            "outputFile": result.path,
            "pages": selections.filter { !$0.pages.isEmpty }.map {
                ["file": urls[$0.source].path, "range": range($0.pages)]
            },
            "streamData": "preserve",
            "objectStreams": "preserve",
        ]
        if preserveCatalog {
            job["inputFile"] = urls[0].path
        } else {
            job["empty"] = ""
        }
        let jobURL = temporary.appendingPathComponent("assembly.json")
        try JSONSerialization.data(withJSONObject: job).write(to: jobURL)
        var arguments = ["--job-json-file=" + jobURL.path]
        // The rotation option has different JSON types in qpdf 11 and 12.
        if let rotation {
            let sign = rotation.degrees > 0 ? "+" : ""
            arguments.append("--rotate=\(sign)\(rotation.degrees):" + range(Array(rotation.pages)))
        }
        try run(tool, arguments: arguments, execution: execution)
        if !copiedThreads.isEmpty {
            result = try restoreCopiedAnnotationThreads(from: urls, copiedThreads: copiedThreads, selections: selections,
                                                        in: result, temporary: temporary, tool: tool, execution: execution)
        }
        if let replacement {
            result = try restoreReplacementMetadata(from: urls[0], in: result, page: replacement.page,
                                                    unit: replacement.unit, temporary: temporary, tool: tool, execution: execution)
        }
        if preserveCatalog, let reviewedSource, let originalReview {
            let order = selections.flatMap { selection in
                selection.pages.map { selection.source == 0 ? Optional($0) : nil }
            }
            result = try restoreReviewMetadata(from: reviewedSource, review: originalReview, pageOrder: order,
                                               in: result, temporary: temporary, tool: tool, execution: execution)
        }
        if let sizeLimit {
            guard let size = try result.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                  (1...sizeLimit).contains(size) else { throw PageEditError.assemblyFailed }
        }
        try run(tool, arguments: ["--check", result.path], execution: execution)
        let data = try Data(contentsOf: result, options: .mappedIfSafe)
        let count = selections.reduce(0) { $0 + $1.pages.count }
        guard let document = PDFDocument(data: data), count > 0, document.pageCount == count, !document.isEncrypted else {
            throw PageEditError.assemblyFailed
        }
        return data
    }

    private static func range(_ pages: [Int]) -> String {
        guard let first = pages.first else { return "" }
        var segments: [String] = []
        var start = first
        var previous = first
        for page in pages.dropFirst() {
            if page != previous + 1 {
                segments.append(start == previous ? String(start + 1) : "\(start + 1)-\(previous + 1)")
                start = page
            }
            previous = page
        }
        segments.append(start == previous ? String(start + 1) : "\(start + 1)-\(previous + 1)")
        return segments.joined(separator: ",")
    }

    static func run(_ tool: URL, arguments: [String], stdout: FileHandle = .nullDevice,
                    execution: PrintExecution? = nil) throws {
        let task = Process()
        task.executableURL = tool
        task.arguments = arguments
        task.standardInput = FileHandle.nullDevice
        task.standardOutput = stdout
        task.standardError = FileHandle.nullDevice
        if let execution {
            try execution.launch(task, submitting: false)
        } else {
            try task.run()
        }
        let timeout = DispatchWorkItem {
            if task.isRunning { task.terminate() }
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 60, execute: timeout)
        defer {
            timeout.cancel()
            execution?.finishedPreparing(with: task)
        }
        task.waitUntilExit()
        guard task.terminationStatus == 0 else { throw PageEditError.assemblyFailed }
    }
}
