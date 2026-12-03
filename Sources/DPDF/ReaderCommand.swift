import AppKit
import PDFKit

enum ReaderCommand {
    private enum Command: String, CaseIterable {
        case help = "--help"
        case version = "--version"
        case probe = "--probe"
        case page = "--probe-page"
        case search = "--probe-search"
        case select = "--probe-select"
        case render = "--render-page"
        case assemble = "--assemble"
        case overlay = "--overlay"
        case review = "--review"
        case marks = "--marks"
        case nativePrint = "--native-print"
        case testNativePrint = "--test-native-print"
        case benchmark = "--benchmark-reader"
        case renderTiles = "--check-render-tiles"
        case smokeUI = "--smoke-ui"
        case smokeAbout = "--smoke-about"
        case smokeMarks = "--smoke-marks"

        var usage: String {
            switch self {
            case .help, .version: return rawValue
            case .probe: return rawValue + " PDF"
            case .page: return rawValue + " PDF PAGE"
            case .search: return rawValue + " PDF QUERY"
            case .select: return rawValue + " PDF PAGE X Y WIDTH HEIGHT"
            case .render: return rawValue + " PDF PAGE OUTPUT.ppm [WIDTH]"
            case .assemble: return rawValue + " OPERATION INPUT OUTPUT PAGES SOURCE_PAGES [SOURCE ...]"
            case .overlay: return rawValue + " INPUT PDF_OUTPUT PLACEMENTS.json"
            case .review: return rawValue + " inspect INPUT | export INPUT OUTPUT MODEL visible|current|clean"
            case .marks: return MarkCommand.usage
            case .nativePrint: return rawValue + " SOURCE CURRENT RANGE fit|actual [PRINTER] [OPEN_PATHS.json] < SNAPSHOT.pdf"
            case .testNativePrint: return rawValue + " SOURCE OUTPUT.pdf CURRENT RANGE fit|actual"
            case .benchmark: return rawValue + " PDF [--compare-eager]"
            case .renderTiles: return rawValue + " PDF PAGE WIDTH HEIGHT ROTATION [REFERENCE.ppm]"
            case .smokeUI: return rawValue + " SAMPLE.pdf"
            case .smokeAbout: return rawValue + " OUTPUT.ppm [dark]"
            case .smokeMarks: return rawValue + " IMAGE (requires an explicit DPDF_DATA_DIR)"
            }
        }

        var argumentCount: ClosedRange<Int> {
            switch self {
            case .help, .version: return 0...0
            case .probe, .smokeUI, .smokeMarks: return 1...1
            case .page, .search: return 2...2
            case .select: return 6...6
            case .render: return 3...4
            case .assemble: return 5...Int.max
            case .overlay: return 3...3
            case .review: return 2...5
            case .marks: return 1...6
            case .nativePrint: return 4...6
            case .testNativePrint: return 5...5
            case .benchmark, .smokeAbout: return 1...2
            case .renderTiles: return 5...6
            }
        }
    }

    private struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    static var installedVersion: String? {
        guard let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
              let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String else { return nil }
        return "\(version)-m\(build)"
    }

    static func runIfRequested(_ arguments: [String]) -> Int32? {
        guard let first = arguments.first,
              let command = Command(rawValue: first == "-h" ? "--help" : first) else { return nil }
        do {
            try run(command, arguments: Array(arguments.dropFirst()))
            return EXIT_SUCCESS
        } catch {
            FileHandle.standardError.write(Data("dPDF: \(error.localizedDescription)\n".utf8))
            return EXIT_FAILURE
        }
    }

    private static func run(_ command: Command, arguments: [String]) throws {
        guard command.argumentCount.contains(arguments.count) else { throw Failure(message: "Usage: dPDF " + command.usage) }
        switch command {
        case .help:
            print("Usage: dPDF [PDF ...]")
            for option in Command.allCases { print("       dPDF " + option.usage) }
            print("Page operations: replace, insert, remove, extract, merge, rotate-right, rotate-left, reorder.")
            return
        case .version:
            print(installedVersion.map { "dPDF \($0) (reader development preview)" } ?? "dPDF (unbundled development build)")
            return
        case .assemble:
            try assemble(arguments)
            return
        case .overlay:
            try overlay(arguments)
            return
        case .review:
            try review(arguments)
            return
        case .marks:
            try MarkCommand.run(arguments)
            return
        case .nativePrint, .testNativePrint:
            try PrintCommand.run(arguments, diagnostic: command == .testNativePrint)
            return
        case .benchmark:
            guard arguments.count == 1 || arguments[1] == "--compare-eager" else {
                throw Failure(message: "Usage: dPDF " + command.usage)
            }
            let file = URL(fileURLWithPath: arguments[0])
            try printJSON(ReaderBenchmark.measure(file, compareEager: arguments.count == 2, render: ReaderRaster.render))
            return
        case .smokeUI:
            try ReaderUISmoke.run(URL(fileURLWithPath: arguments[0]))
            return
        case .smokeAbout:
            guard arguments.count == 1 || arguments[1] == "dark" else {
                throw Failure(message: "Usage: dPDF " + command.usage)
            }
            try AboutPanel.smoke(output: URL(fileURLWithPath: arguments[0]), dark: arguments.count == 2)
            return
        case .smokeMarks:
            try MarkStudioSmoke.run(URL(fileURLWithPath: arguments[0]))
            return
        case .renderTiles:
            guard let width = Int(arguments[2]), let height = Int(arguments[3]), let turn = Int(arguments[4]) else {
                throw ReaderTileCheck.Failure.budget
            }
            try ReaderTileCheck.validate(width: width, height: height, turn: turn)
            let source = try OpenedPDF(url: URL(fileURLWithPath: arguments[0]))
            let document = source.document
            guard !document.isLocked, let number = Int(arguments[1]), number > 0, number <= document.pageCount,
                  let page = document.page(at: number - 1) else {
                throw Failure(message: "Choose an unlocked PDF and an existing page number.")
            }
            let output = arguments.count == 6 ? URL(fileURLWithPath: arguments[5]) : nil
            if output != nil { try checkExtraction(document) }
            let result = try ReaderTileCheck.measure(page, width: width, height: height, turn: turn, output: output,
                                                     protecting: [source.source])
            try printJSON(result.report)
            guard result.exact else { throw ReaderTileCheck.Failure.mismatch }
            return
        default:
            break
        }

        let start = ProcessInfo.processInfo.systemUptime
        let source = try OpenedPDF(url: URL(fileURLWithPath: arguments[0]))
        let document = source.document
        guard !document.isLocked else { throw Failure(message: "This PDF requires a password.") }
        let opened = ProcessInfo.processInfo.systemUptime
        if command == .search {
            try checkExtraction(document)
            try search(document, query: arguments[1])
            return
        }
        let number = command == .probe ? 1 : Int(arguments[1]) ?? 0
        guard (1...document.pageCount).contains(number), let page = document.page(at: number - 1) else {
            throw Failure(message: "Page number must be between 1 and \(document.pageCount).")
        }

        switch command {
        case .select:
            try checkExtraction(document)
            try select(page, arguments: arguments.dropFirst(2))
        case .render:
            try checkExtraction(document)
            let width = arguments.count == 4 ? Int(arguments[3]) ?? 0 : 1000
            guard (32...3072).contains(width) else { throw Failure(message: "Raster width must be between 32 and 3072.") }
            let destination = URL(fileURLWithPath: arguments[2])
            try PDFSource.check(destination, against: [source.source])
            let raster = try ReaderRaster.render(page, width: width)
            try PDFSource.write(try ReaderRaster.ppm(raster), to: destination, protecting: [source.source])
        case .probe, .page:
            let raster = try ReaderRaster.render(page, width: 1000)
            let rendered = ProcessInfo.processInfo.systemUptime
            let bytes = try ReaderRaster.pixels(in: raster)
            let checksum = bytes.reduce(UInt64(0xcbf29ce484222325)) { ($0 ^ UInt64($1)) &* 0x100000001b3 }
            let count = document.allowsCopying ? page.string?.unicodeScalars.count ?? 0 : 0
            print("pages=\(document.pageCount) first_frame=\(raster.width)x\(raster.height) text_chars=\(count)"
                  + " open_ms=\(Int((opened - start) * 1000)) first_frame_ms=\(Int((rendered - start) * 1000))"
                  + " rgba_checksum=\(String(format: "%016llx", checksum))")
        default:
            break
        }
    }

    private static func assemble(_ arguments: [String]) throws {
        let operations: [String: PageEditMode] = [
            "replace": .replace, "insert": .insert, "remove": .remove, "extract": .extract,
            "merge": .append, "rotate-right": .rotate, "rotate-left": .rotateCounterclockwise, "reorder": .reorder,
        ]
        let operation = arguments[0]
        guard let mode = operations[operation] else { throw Failure(message: "Unknown page operation: \(operation)") }
        let paths = arguments.dropFirst(5)
        guard mode.usesExternalFile ? !paths.isEmpty : paths.isEmpty,
              (mode != .insert && mode != .replace) || paths.count == 1 else {
            throw Failure(message: "Insert and replace take one source, merge takes one or more, and other operations take none.")
        }
        guard let tool = ProtectedPDF.installedTool else {
            throw Failure(message: "Install qpdf to assemble pages while preserving the original page streams.")
        }
        let source = try OpenedPDF(url: URL(fileURLWithPath: arguments[1]), protectedPDFTool: tool)
        let destination = URL(fileURLWithPath: arguments[2])
        let inputs: [PageInput] = try paths.map { path in
            let url = URL(fileURLWithPath: path)
            if ["png", "jpg", "jpeg"].contains(url.pathExtension.lowercased()) {
                return .image(try ImagePageSource(url: url))
            }
            return .pdf(try OpenedPDF(url: url, protectedPDFTool: tool))
        }
        let edit = PageEdit(mode: mode, pages: arguments[3], sourcePages: arguments[4], inputs: inputs)
        if PDFSignatures.hasSignedFields(in: source.document) || inputs.contains(where: {
            if case .pdf(let pdf) = $0 { return PDFSignatures.hasSignedFields(in: pdf.document) }
            return false
        }) {
            FileHandle.standardError.write(Data("Page assembly can invalidate existing digital signatures in the edited copy.\n".utf8))
        }
        let staged = try edit.stage(source, to: destination, protecting: [])
        let count = try staged.pageCount()
        try staged.publish(protecting: [])
        print("saved_pages=\(count) output=\(destination.path)")
    }

    private static func overlay(_ arguments: [String]) throws {
        guard let tool = ProtectedPDF.installedTool else {
            throw Failure(message: "Install qpdf to place images while preserving the original page streams.")
        }
        let source = try OpenedPDF(url: URL(fileURLWithPath: arguments[0]), protectedPDFTool: tool)
        let destination = URL(fileURLWithPath: arguments[1])
        let recipe = URL(fileURLWithPath: arguments[2])
        if PDFSignatures.hasSignedFields(in: source.document) {
            FileHandle.standardError.write(Data("Overlay placement can invalidate existing digital signatures in the edited copy.\n".utf8))
        }
        let count = try OverlayAssembly.write(source, recipe: recipe, to: destination, tool: tool)
        print("saved_pages=\(count) output=\(destination.path)")
    }

    private static func review(_ arguments: [String]) throws {
        if arguments[0] == "inspect", arguments.count == 2 {
            let source = try OpenedPDF(url: URL(fileURLWithPath: arguments[1]))
            let data = try ReviewRevisions.inspect(source.document)
            print(data.map { String(decoding: $0, as: UTF8.self) } ?? "null")
            return
        }
        guard arguments[0] == "export", arguments.count == 5,
              let mode = ReviewRevisions.ExportMode(rawValue: arguments[4]) else {
            throw Failure(message: "Usage: dPDF " + Command.review.usage)
        }
        guard let tool = ProtectedPDF.installedTool else {
            throw Failure(message: "Install qpdf to export review remarks while preserving the original page streams.")
        }
        let source = try OpenedPDF(url: URL(fileURLWithPath: arguments[1]), protectedPDFTool: tool)
        let destination = URL(fileURLWithPath: arguments[2])
        let recipe = URL(fileURLWithPath: arguments[3])
        if PDFSignatures.hasSignedFields(in: source.document) {
            FileHandle.standardError.write(Data("Review export can invalidate existing digital signatures in the edited copy.\n".utf8))
        }
        let count = try ReviewRevisions.export(source, recipe: recipe, mode: mode, to: destination, tool: tool)
        print("saved_pages=\(count) output=\(destination.path)")
    }

    private static func checkExtraction(_ document: PDFDocument) throws {
        guard document.allowsCopying else { throw Failure(message: "This PDF does not allow content extraction.") }
    }

    private static func search(_ document: PDFDocument, query: String) throws {
        let search = DocumentSearch(document: document)
        search.submit(query)
        while search.searching { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        var rectangles = 0
        var first: [CGFloat] = []
        for hit in search.matches {
            let lines = hit.selectionsByLine()
            for line in lines.isEmpty ? [hit] : lines {
                for page in line.pages {
                    let bounds = line.bounds(for: page).intersection(page.bounds(for: .cropBox))
                    guard !bounds.isEmpty else { continue }
                    rectangles += 1
                    if first.isEmpty {
                        let rect = ReviewGeometry(rectangle: bounds, on: page).normalized
                        first = [rect.minX, rect.minY, rect.width, rect.height]
                    }
                }
            }
        }
        try printJSON(["matches": search.matches.count, "rectangles": rectangles, "truncated": search.truncated, "first": first])
    }

    private static func select(_ page: PDFPage, arguments: ArraySlice<String>) throws {
        let values = arguments.compactMap(Double.init).map { CGFloat($0) }
        guard values.count == 4, values.allSatisfy(\.isFinite),
              values[0] >= -0.00001, values[1] >= -0.00001, values[2] > 0, values[3] > 0,
              values[0] + values[2] <= 1.00001, values[1] + values[3] <= 1.00001,
              let geometry = page.pageRef else {
            throw Failure(message: "Text selection must be a nonempty rectangle inside the page.")
        }
        let unit = CGRect(x: 0, y: 0, width: 1, height: 1)
        let bounds = CGRect(x: values[0], y: 1 - values[1] - values[3], width: values[2], height: values[3])
        let transform = geometry.getDrawingTransform(.cropBox, rect: unit, rotate: 0, preserveAspectRatio: false)
        let selection = page.selection(for: bounds.intersection(unit).applying(transform.inverted()))
        let lines = selection?.selectionsByLine().compactMap(\.string) ?? []
        try printJSON(["text": lines.isEmpty ? selection?.string ?? "" : lines.joined(separator: "\n")])
    }

    private static func printJSON(_ fields: [String: Any]) throws {
        let bytes = try JSONSerialization.data(withJSONObject: fields, options: .sortedKeys)
        print(String(decoding: bytes, as: UTF8.self))
    }
}
