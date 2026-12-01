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
        let (templateBytes, drawn) = try drawAppearances(marks, on: document)
        guard files.createFile(atPath: input.path, contents: source, attributes: [.posixPermissions: 0o600]),
              files.createFile(atPath: appearances.path, contents: templateBytes, attributes: [.posixPermissions: 0o600]) else {
            throw PDFMarkError.outputUnavailable
        }
        let original = try PageAssembly.DocumentMetadata(from: input, into: directory.appendingPathComponent("source.json"),
                                                         tool: tool)
        let generated = try PageAssembly.DocumentMetadata(from: appearances, into: directory.appendingPathComponent("appearances.json"),
                                                          tool: tool, includeStreams: true)
        guard let highestID = original.header["maxobjectid"] as? Int, highestID >= 0,
              generated.pages.count == drawn.count, original.pages.count == document.pageCount else {
            throw PDFMarkError.outputUnavailable
        }
        var update = ObjectUpdate(source: generated.objects, highestID: highestID)
        var identifiers: [Int: Set<String>] = [:]
        let markedPages = Dictionary(grouping: drawn.indices, by: { drawn[$0].pageIndex })
        for (pageIndex, appearanceIndices) in markedPages {
            guard let reference = original.pages[pageIndex]["object"] as? String,
                  var page = try original.object(reference) as? [String: Any] else { throw PDFMarkError.outputUnavailable }
            var annotations = try original.annotationEntries(on: pageIndex)
            for index in appearanceIndices {
                let stamp = drawn[index]
                let appearance = try update.addAppearance(from: generated, at: index, size: stamp.bounds.size)
                let name = UUID().uuidString
                let annotation: [String: Any] = [
                    "/Type": "/Annot", "/Subtype": "/Stamp", "/P": reference, "/NM": "u:" + name,
                    "/Contents": "u:" + stamp.label, "/F": 4,
                    "/Rect": [stamp.bounds.minX, stamp.bounds.minY, stamp.bounds.maxX, stamp.bounds.maxY],
                    "/AP": ["/N": appearance],
                ]
                identifiers[pageIndex, default: []].insert(name)
                annotations.append(try update.add(["value": annotation]))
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

    private struct DrawnStamp {
        let pageIndex: Int
        let bounds: CGRect
        let label: String
    }

    private static func drawAppearances(_ marks: [PlacedPDFMark], on document: PDFDocument) throws -> (Data, [DrawnStamp]) {
        let bytes = NSMutableData()
        guard let consumer = CGDataConsumer(data: bytes), let context = CGContext(consumer: consumer, mediaBox: nil, nil)
        else { throw PDFMarkError.outputUnavailable }
        let drawn = try marks.map { placement in
            guard let page = document.page(at: placement.pageIndex) else { throw PDFMarkError.invalidPlacement }
            let mark = placement.mark
            let (bounds, rotation) = try mark.pageGeometry(on: page)
            let image = try mark.appearanceImage()
            let box = CGRect(origin: .zero, size: bounds.size)
            let mediaBox = withUnsafeBytes(of: box) { Data($0) }
            context.beginPDFPage([kCGPDFContextMediaBox as String: mediaBox] as CFDictionary)
            PDFMark.drawAppearance(image, opacity: mark.opacity, bounds: box, rotation: rotation, in: context)
            context.endPDFPage()
            return DrawnStamp(pageIndex: placement.pageIndex, bounds: bounds, label: mark.label)
        }
        context.closePDF()
        return (bytes as Data, drawn)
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

        mutating func addAppearance(from generated: PageAssembly.DocumentMetadata, at index: Int,
                                    size: CGSize) throws -> String {
            guard let reference = generated.pages[index]["object"] as? String,
                  let page = try generated.object(reference) as? [String: Any],
                  let contents = generated.pages[index]["contents"] as? [String], contents.count == 1,
                  let record = source["obj:" + contents[0]] as? [String: Any],
                  var stream = record["stream"] as? [String: Any],
                  var dictionary = stream["dict"] as? [String: Any],
                  stream["data"] is String else { throw PDFMarkError.outputUnavailable }
            // A Quartz page's paint operators and resources also form an annotation appearance.
            dictionary["/Type"] = "/XObject"
            dictionary["/Subtype"] = "/Form"
            dictionary["/BBox"] = [0, 0, size.width, size.height]
            dictionary["/Resources"] = page["/Resources"] ?? [:] as [String: Any]
            dictionary["/Group"] = page["/Group"]
            stream["dict"] = try importValue(dictionary)
            return try add(["stream": stream])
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
