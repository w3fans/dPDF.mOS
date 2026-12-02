import AppKit

enum PrintCommand {
    private struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    static func run(_ arguments: [String], diagnostic: Bool) throws {
        let file = URL(fileURLWithPath: arguments[0])
        let offset = diagnostic ? 2 : 1
        guard let current = Int(arguments[offset]), current >= 0 else {
            throw Failure(message: "Enter a zero-based current page index.")
        }
        let scaling = arguments[offset + 2]
        guard scaling == "fit" || scaling == "actual" else {
            throw Failure(message: "Print scaling must be fit or actual.")
        }

        let sourceHandle = try FileHandle(forReadingFrom: file)
        defer { try? sourceHandle.close() }
        let source = try PDFSource(url: file, descriptor: sourceHandle.fileDescriptor)
        let bytes = try readPDF(from: diagnostic ? sourceHandle : .standardInput)
        let opened = try OpenedPDF(url: file, snapshot: bytes, source: source)
        guard !opened.document.isLocked else { throw PrintError.restricted }
        let count = opened.document.pageCount
        guard current < count else { throw PrintError.invalidRange(count) }
        let range = arguments[offset + 1]
        let selection: PDFPageSelection
        switch range {
        case "": selection = .all
        case "current": selection = .current(current + 1)
        default: selection = .ranges(range)
        }
        let pages = try selection.indices(count: count)
        let info = NSPrintInfo(dictionary: [:])
        let destination = diagnostic ? URL(fileURLWithPath: arguments[1]) : nil
        let paths = !diagnostic && arguments.count == 6 ? URL(fileURLWithPath: arguments[5]) : nil

        if let destination {
            try PDFSource.check(destination, against: [source])
            info.jobDisposition = .save
            info.dictionary()[NSPrintInfo.AttributeKey.jobSavingURL] = destination
            info.paperSize = NSSize(width: 210 * 72 / 25.4, height: 297 * 72 / 25.4)
            info.topMargin = 36
            info.bottomMargin = 36
            info.leftMargin = 36
            info.rightMargin = 36
        } else if arguments.count >= 5, !arguments[4].isEmpty {
            let queues = PrintQueue.installed()
            let requested = arguments[4]
            let byName = queues.filter { $0.displayName == requested }
            guard let queue = queues.first(where: { $0.id == requested }) ?? (byName.count == 1 ? byName.first : nil) else {
                throw Failure(message: "The requested printer is not available or its name is ambiguous.")
            }
            queue.select(in: info)
        }
        let manifestSource = try paths.map(fileSource)
        let preparation = try NativePrint.Preparation(opened: opened, pages: selection, fit: scaling == "fit",
                                                      useSavedReviewState: true)
        let prepared = try preparation.prepare()
        let application = NSApplication.shared
        if !diagnostic {
            application.setActivationPolicy(.accessory)
            application.activate(ignoringOtherApps: true)
        }
        let printJob = try NativePrint(prepared: prepared, info: info, showsProgress: !diagnostic)
        guard diagnostic || printJob.chooseDestination() else {
            try report(.cancelled, pages: pages)
            return
        }
        do {
            let outcome = try printJob.run(protecting: [source] + (manifestSource.map { [$0] } ?? []),
                                           checkingNewSources: { try protectedSources(paths) },
                                           expectedOutputPages: diagnostic ? pages.count : nil) { destination }
            try report(outcome, pages: pages)
        } catch PDFError.protectedSource where !diagnostic {
            try writeReceipt(["status": "rejected", "message": PDFError.protectedSource.localizedDescription])
        }
    }

    private static func readPDF(from handle: FileHandle) throws -> Data {
        let limit = 256 * 1024 * 1024
        var bytes = Data()
        while let chunk = try handle.read(upToCount: min(1024 * 1024, limit + 1 - bytes.count)), !chunk.isEmpty {
            bytes.append(chunk)
            guard bytes.count <= limit else { throw Failure(message: "Print snapshots must be at most 256 MiB.") }
        }
        return bytes
    }

    private static func fileSource(_ url: URL) throws -> PDFSource {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        return try PDFSource(url: url, descriptor: handle.fileDescriptor)
    }

    private static func protectedSources(_ manifest: URL?) throws -> [PDFSource] {
        guard let manifest else { return [] }
        let handle = try FileHandle(forReadingFrom: manifest)
        defer { try? handle.close() }
        let source = try PDFSource(url: manifest, descriptor: handle.fileDescriptor)
        let limit = 1024 * 1024
        guard let data = try handle.read(upToCount: limit + 1), data.count <= limit else {
            throw Failure(message: "Could not read the protected print paths.")
        }
        let paths = try JSONDecoder().decode([String].self, from: data)
        return try [source] + paths.map { try fileSource(URL(fileURLWithPath: $0)) }
    }

    private static func report(_ outcome: NativePrint.Outcome, pages: IndexSet) throws {
        switch outcome {
        case .completed(let printer):
            try writeReceipt(["status": "submitted", "pages_drawn": Array(pages),
                              "remember_printer": printer as Any? ?? NSNull(), "engine": "appkit"])
        case .cancelled:
            try writeReceipt(["status": "cancelled", "pages_drawn": [],
                              "remember_printer": NSNull(), "engine": "appkit"])
        }
    }

    private static func writeReceipt(_ receipt: [String: Any]) throws {
        let bytes = try JSONSerialization.data(withJSONObject: receipt, options: [.sortedKeys])
        FileHandle.standardOutput.write(bytes + Data("\n".utf8))
    }
}
