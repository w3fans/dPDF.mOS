import Foundation
import PDFKit

// A presentation PDF has physical points on every page. All document writes
// still use the original snapshot, with the original page coordinate system.
enum PhysicalPDF {
    static func hasMixedUnits(_ document: PDFDocument) -> Bool {
        guard let source = document.documentRef, source.numberOfPages > 1 else { return false }
        let first = unit(of: source.page(at: 1))
        return (2...source.numberOfPages).contains { unit(of: source.page(at: $0)) != first }
    }

    static func prepare(_ bytes: Data, document: PDFDocument, tool: URL, password: String?,
                        execution: PrintExecution? = nil) throws
        -> (PDFDocument, [CGFloat])? {
        try execution?.checkPreparation()
        guard !document.isLocked, let original = document.documentRef else { return nil }
        let units = (0..<original.numberOfPages).map { unit(of: original.page(at: $0 + 1)) }
        guard let first = units.first, units.contains(where: { $0 != first }) else { return nil }

        let fm = FileManager.default
        let scratch = fm.temporaryDirectory.appendingPathComponent("dpdf-geometry-" + UUID().uuidString)
        try fm.createDirectory(at: scratch, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: scratch) }
        let source = scratch.appendingPathComponent("source.pdf")
        let jsonLimit = 64 * 1024 * 1024
        let inspect = ["--json", "--json-stream-data=none", "--json-key=pages", "--json-key=qpdf", source.path]
        let jsonBytes: Data
        try write(bytes, to: source)
        if document.isEncrypted {
            jsonBytes = try ProtectedPDF.run(tool, arguments: inspect, password: password ?? "", outputLimit: jsonLimit,
                                             execution: execution)
        } else {
            let structure = scratch.appendingPathComponent("structure.json")
            try write(Data(), to: structure)
            let handle = try FileHandle(forWritingTo: structure)
            defer { try? handle.close() }
            try PageAssembly.run(tool, arguments: inspect, stdout: handle, execution: execution)
            let size = try structure.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            guard (1...jsonLimit).contains(size) else { throw PageEditError.assemblyFailed }
            jsonBytes = try Data(contentsOf: structure)
        }
        guard let json = try JSONSerialization.jsonObject(with: jsonBytes) as? [String: Any],
              let pages = json["pages"] as? [[String: Any]], pages.count == units.count,
              let qpdf = json["qpdf"] as? [[String: Any]], qpdf.count == 2,
              let maxObject = qpdf[0]["maxobjectid"] as? Int, (1...10_000_000).contains(maxObject) else {
            throw PageEditError.assemblyFailed
        }
        let references = pages.compactMap { $0["object"] as? String }
        guard references.count == units.count, Set(references).count == units.count else {
            throw PageEditError.assemblyFailed
        }
        var editor = Editor(objects: qpdf[1], nextObject: maxObject + 1,
                            pageUnits: Dictionary(uniqueKeysWithValues: zip(references, units)))
        for index in units.indices where units[index] != 1 {
            try execution?.checkPreparation()
            guard let page = original.page(at: index + 1) else { throw PageEditError.assemblyFailed }
            try editor.scalePage(references[index], page: page, unit: units[index])
        }
        editor.scaleDestinations()

        let patch = scratch.appendingPathComponent("geometry.json")
        let result = scratch.appendingPathComponent("appearance.pdf")
        try write(JSONSerialization.data(withJSONObject: ["qpdf": [["jsonversion": 2], editor.changes]]), to: patch)
        let update = [source.path, "--update-from-json=" + patch.path, "--stream-data=preserve",
                      "--object-streams=preserve", result.path]
        if document.isEncrypted {
            _ = try ProtectedPDF.run(tool, arguments: update, password: password ?? "", outputLimit: 0, execution: execution)
        } else {
            try PageAssembly.run(tool, arguments: update, execution: execution)
        }
        try execution?.checkPreparation()
        guard let presentation = PDFDocument(data: try Data(contentsOf: result)),
              presentation.isEncrypted == document.isEncrypted else { throw PageEditError.assemblyFailed }
        if presentation.isLocked {
            guard presentation.unlock(withPassword: password ?? "") else { throw PageEditError.assemblyFailed }
        }
        guard !presentation.isLocked, presentation.pageCount == units.count,
              presentation.permissionsStatus == document.permissionsStatus,
              presentation.accessPermissions == document.accessPermissions else { throw PageEditError.assemblyFailed }
        for index in units.indices where units[index] != 1 {
            guard let page = presentation.page(at: index)?.pageRef,
                  let previous = original.page(at: index + 1),
                  unit(of: page) == 1 else { throw PageEditError.assemblyFailed }
            let actual = page.getBoxRect(.cropBox)
            let expected = previous.getBoxRect(.cropBox).applying(.init(scaleX: units[index], y: units[index]))
            guard abs(actual.width - expected.width) < 0.02, abs(actual.height - expected.height) < 0.02 else {
                throw PageEditError.assemblyFailed
            }
        }
        return (presentation, units)
    }

    private static func write(_ bytes: Data, to url: URL) throws {
        guard FileManager.default.createFile(atPath: url.path, contents: bytes, attributes: [.posixPermissions: 0o600]) else {
            throw PageEditError.assemblyFailed
        }
    }

    static func unit(of page: CGPDFPage?) -> CGFloat {
        declaredUnit(of: page) ?? 1
    }

    static func declaredUnit(of page: CGPDFPage?) -> CGFloat? {
        guard let dictionary = page?.dictionary else { return 1 }
        var object: CGPDFObjectRef?
        guard CGPDFDictionaryGetObject(dictionary, "UserUnit", &object) else { return 1 }
        guard let object else { return nil }
        if CGPDFObjectGetType(object) == .null { return 1 }
        var value: CGPDFReal = 0
        guard CGPDFDictionaryGetNumber(dictionary, "UserUnit", &value),
              value.isFinite, value * 0.1 > 0, value <= 75_000 else { return nil }
        return value
    }

    private struct Editor {
        let objects: [String: Any]
        var nextObject: Int
        let pageUnits: [String: CGFloat]
        var changes: [String: Any] = [:]
        private var scaledAnnotations: [String: CGFloat] = [:]

        init(objects: [String: Any], nextObject: Int, pageUnits: [String: CGFloat]) {
            self.objects = objects
            self.nextObject = nextObject
            self.pageUnits = pageUnits
        }

        private func resolve(_ value: Any) throws -> Any {
            var value = value
            for _ in 0..<16 {
                guard let reference = value as? String, reference.hasSuffix(" R") else { return value }
                guard let record = objects["obj:" + reference] as? [String: Any] else { throw PageEditError.assemblyFailed }
                guard let item = record["value"] else { return value }
                value = item
            }
            throw PageEditError.assemblyFailed
        }

        mutating func scalePage(_ reference: String, page: CGPDFPage, unit: CGFloat) throws {
            guard var dictionary = try resolve(reference) as? [String: Any] else { throw PageEditError.assemblyFailed }
            let boxes: [(String, CGPDFBox)] = [
                ("/MediaBox", .mediaBox), ("/CropBox", .cropBox), ("/BleedBox", .bleedBox),
                ("/TrimBox", .trimBox), ("/ArtBox", .artBox),
            ]
            for (name, box) in boxes {
                let rect = page.getBoxRect(box)
                dictionary[name] = [rect.minX, rect.minY, rect.maxX, rect.maxY].map { $0 * unit }
            }
            dictionary["/UserUnit"] = 1
            if let contents = dictionary["/Contents"] {
                let value = try resolve(contents)
                let streams = value is NSNull ? [] : value as? [Any] ?? [contents]
                if !streams.isEmpty {
                    let factor = String(format: "%.18f", locale: Locale(identifier: "en_US_POSIX"), Double(unit))
                    guard let encoded = Double(factor), encoded > 0, abs(encoded - Double(unit)) < 0.000000000001
                    else { throw PageEditError.assemblyFailed }
                    let prefix = stream("q\n\(factor) 0 0 \(factor) 0 0 cm\n")
                    let suffix = stream("\nQ\n")
                    dictionary["/Contents"] = [prefix as Any] + streams + [suffix]
                }
            }
            if let value = dictionary["/Annots"], let annotations = try resolve(value) as? [Any] {
                dictionary["/Annots"] = try annotations.map { try scaleAnnotation($0, unit: unit) }
            }
            changes["obj:" + reference] = ["value": dictionary]
        }

        private mutating func stream(_ value: String) -> String {
            let reference = "\(nextObject) 0 R"
            nextObject += 1
            changes["obj:" + reference] = ["stream": ["dict": [String: Any](), "data": Data(value.utf8).base64EncodedString()]]
            return reference
        }

        private mutating func scaleAnnotation(_ value: Any, unit: CGFloat) throws -> Any {
            guard var annotation = try resolve(value) as? [String: Any] else { throw PageEditError.assemblyFailed }
            let reference = value as? String
            if let reference, let previous = scaledAnnotations[reference] {
                guard previous == unit else { throw PageEditError.assemblyFailed }
                return value
            }
            for key in ["/Rect", "/QuadPoints", "/L", "/Vertices", "/CL", "/RD", "/InkList", "/Border", "/LL", "/LLE", "/LLO"] {
                if let original = annotation[key] { annotation[key] = try scaledValue(original, unit: unit) }
            }
            if let original = annotation["/BS"], var border = try resolve(original) as? [String: Any] {
                for key in ["/W", "/D"] {
                    if let original = border[key] { border[key] = try scaledValue(original, unit: unit) }
                }
                annotation["/BS"] = border
            }
            if let reference {
                scaledAnnotations[reference] = unit
                changes["obj:" + reference] = ["value": annotation]
                return reference
            }
            return annotation
        }

        private func scaledValue(_ value: Any, unit: CGFloat, depth: Int = 0) throws -> Any {
            guard depth < 16 else { throw PageEditError.assemblyFailed }
            let value = try resolve(value)
            if let array = value as? [Any] { return try array.map { try scaledValue($0, unit: unit, depth: depth + 1) } }
            if let number = value as? NSNumber { return number.doubleValue * Double(unit) }
            return value
        }

        mutating func scaleDestinations() {
            for (key, entry) in objects {
                guard let record = (changes[key] ?? entry) as? [String: Any], let value = record["value"],
                      let adjusted = adjustedDestinations(value) else { continue }
                changes[key] = ["value": adjusted]
            }
        }

        private func adjustedDestinations(_ value: Any) -> Any? {
            if var array = value as? [Any] {
                if array.count >= 2, let page = array[0] as? String, let unit = pageUnits[page], unit != 1,
                   let mode = array[1] as? String {
                    let positions: [Int]
                    switch mode {
                    case "/XYZ": positions = [2, 3]
                    case "/FitR": positions = [2, 3, 4, 5]
                    case "/FitH", "/FitV", "/FitBH", "/FitBV": positions = [2]
                    default: positions = []
                    }
                    for index in positions where array.indices.contains(index) {
                        if let number = (try? resolve(array[index])) as? NSNumber {
                            array[index] = number.doubleValue * Double(unit)
                        }
                    }
                    return positions.isEmpty ? nil : array
                }
                var changed = false
                for index in array.indices {
                    if let updated = adjustedDestinations(array[index]) {
                        array[index] = updated
                        changed = true
                    }
                }
                return changed ? array : nil
            }
            if var dictionary = value as? [String: Any] {
                var changed = false
                for (key, value) in dictionary {
                    if let updated = adjustedDestinations(value) {
                        dictionary[key] = updated
                        changed = true
                    }
                }
                return changed ? dictionary : nil
            }
            return nil
        }
    }
}
