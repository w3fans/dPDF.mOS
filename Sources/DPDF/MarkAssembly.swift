import Foundation
import PDFKit

enum MarkAssembly {
    static func add(_ marks: [PlacedPDFMark], to document: PDFDocument, source: Data,
                    tool: URL) throws -> (Data, [Int: Set<String>]) {
        let files = FileManager.default
        let directory = files.temporaryDirectory.appendingPathComponent("dpdf-marks-" + UUID().uuidString)
        try files.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: directory) }
        let input = directory.appendingPathComponent("source.pdf")
        let appearances = directory.appendingPathComponent("appearances.pdf")
        let patch = directory.appendingPathComponent("update.json")
        let output = directory.appendingPathComponent("marked.pdf")
        var identifiers: [Int: Set<String>] = [:]
        let groups = Dictionary(grouping: marks, by: \.pageIndex)
        let markedPages = groups.keys.sorted()
        // A PDF-backed page preserves the annotation name when PDFKit writes its appearance.
        let template = try blankDocument(pageCount: markedPages.count)
        for (templateIndex, index) in markedPages.enumerated() {
            guard let page = document.page(at: index), let blank = template.page(at: templateIndex),
                  let placements = groups[index] else {
                throw PDFMarkError.invalidPlacement
            }
            blank.setBounds(page.bounds(for: .mediaBox), for: .mediaBox)
            blank.setBounds(page.bounds(for: .cropBox), for: .cropBox)
            blank.rotation = page.rotation
            for placement in placements {
                let id = UUID().uuidString
                blank.addAnnotation(try placement.mark.annotation(on: page, identifier: id))
                identifiers[index, default: []].insert(id)
            }
        }
        guard let templateBytes = template.dataRepresentation(),
              files.createFile(atPath: input.path, contents: source, attributes: [.posixPermissions: 0o600]),
              files.createFile(atPath: appearances.path, contents: templateBytes, attributes: [.posixPermissions: 0o600]) else {
            throw PDFMarkError.outputUnavailable
        }
        let original = try PageAssembly.DocumentMetadata(from: input, into: directory.appendingPathComponent("source.json"),
                                                         tool: tool)
        let generated = try PageAssembly.DocumentMetadata(from: appearances, into: directory.appendingPathComponent("appearances.json"),
                                                          tool: tool, includeStreams: true)
        guard let highestID = original.header["maxobjectid"] as? Int, highestID >= 0,
              generated.pages.count == markedPages.count, original.pages.count == document.pageCount else {
            throw PDFMarkError.outputUnavailable
        }
        var update = ObjectUpdate(source: generated.objects, highestID: highestID)
        for (templateIndex, pageIndex) in markedPages.enumerated() {
            guard let reference = original.pages[pageIndex]["object"] as? String,
                  var page = try original.object(reference) as? [String: Any],
                  let required = identifiers[pageIndex] else { throw PDFMarkError.outputUnavailable }
            let entries = try generated.annotationEntries(on: templateIndex)
            guard entries.count == required.count else { throw PDFMarkError.outputUnavailable }
            var annotations = try original.annotationEntries(on: pageIndex)
            for entry in entries {
                guard var mark = try generated.resolveReferences(entry) as? [String: Any],
                      mark["/Subtype"] as? String == "/Stamp", mark["/AP"] != nil,
                      let name = mark["/NM"] as? String, name.hasPrefix("u:"),
                      required.contains(String(name.dropFirst(2))) else { throw PDFMarkError.outputUnavailable }
                mark.removeValue(forKey: "/P")
                guard var imported = try update.importValue(mark) as? [String: Any] else {
                    throw PDFMarkError.outputUnavailable
                }
                imported["/P"] = reference
                annotations.append(try update.add(["value": imported]))
            }
            page["/Annots"] = annotations
            update.objects["obj:" + reference] = ["value": page]
        }
        // Keep qpdf's page-tree flags and leave inline base64 slashes unescaped.
        let json = try JSONSerialization.data(withJSONObject: ["qpdf": [original.header, update.objects]],
                                              options: .withoutEscapingSlashes)
        try json.write(to: patch)
        try PageAssembly.run(tool, arguments: [input.path, "--update-from-json=" + patch.path, "--stream-data=preserve",
                                                "--object-streams=preserve", "--min-version=1.4", output.path])
        try PageAssembly.run(tool, arguments: ["--check", output.path])
        return (try Data(contentsOf: output, options: .mappedIfSafe), identifiers)
    }

    private static func blankDocument(pageCount: Int) throws -> PDFDocument {
        let bytes = NSMutableData()
        var box = CGRect(x: 0, y: 0, width: 612, height: 792)
        guard let consumer = CGDataConsumer(data: bytes), let context = CGContext(consumer: consumer, mediaBox: &box, nil)
        else { throw PDFMarkError.outputUnavailable }
        for _ in 0..<pageCount {
            context.beginPDFPage(nil)
            context.endPDFPage()
        }
        context.closePDF()
        guard let document = PDFDocument(data: bytes as Data) else { throw PDFMarkError.outputUnavailable }
        return document
    }

    private struct ObjectUpdate {
        let source: [String: Any]
        var highestID: Int
        var objects: [String: Any] = [:]
        private var importedReferences: [String: String] = [:]

        init(source: [String: Any], highestID: Int) {
            self.source = source
            self.highestID = highestID
        }

        mutating func add(_ object: Any) throws -> String {
            let reference = try allocate()
            objects["obj:" + reference] = object
            return reference
        }

        mutating func importValue(_ value: Any) throws -> Any {
            if let dictionary = value as? [String: Any] {
                return try dictionary.mapValues { try importValue($0) }
            }
            if let array = value as? [Any] {
                return try array.map { try importValue($0) }
            }
            guard let reference = value as? String, reference.first?.isNumber == true,
                  reference.hasSuffix(" R") else { return value }
            if let existing = importedReferences[reference] { return existing }
            guard let object = source["obj:" + reference] as? [String: Any] else { throw PDFMarkError.outputUnavailable }
            let target = try allocate()
            importedReferences[reference] = target
            let imported = try importValue(object)
            objects["obj:" + target] = imported
            return target
        }

        private mutating func allocate() throws -> String {
            guard highestID < Int32.max else { throw PDFMarkError.outputUnavailable }
            highestID += 1
            return "\(highestID) 0 R"
        }
    }
}
