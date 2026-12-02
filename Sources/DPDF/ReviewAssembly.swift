import Foundation
import CoreGraphics

enum ReviewAssembly {
    enum Catalog {
        case keep
        case replaceReview(Data?)
    }

    enum Edit {
        case remove
        case update(flags: Int, text: String?)
    }

    struct Remark {
        let kind: String
        let name: String
        let text: String
        let subject: String
        let flags: Int
        let bounds: CGRect
        let quad: [CGPoint]
    }

    struct PageChanges {
        var existing: [Int: Edit] = [:]
        var additions: [Remark] = []
    }

    static func export(_ bytes: Data, pageCount: Int, changes: [Int: PageChanges], catalog: Catalog,
                       marks: MarkAssembly.Request? = nil, tool: URL,
                       execution: PrintExecution? = nil) throws -> (data: Data, markIdentifiers: [Int: Set<String>]) {
        try execution?.checkPreparation()
        let files = FileManager.default
        let directory = files.temporaryDirectory.appendingPathComponent("dpdf-review-" + UUID().uuidString)
        try files.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: directory) }
        let input = directory.appendingPathComponent("source.pdf")
        let patch = directory.appendingPathComponent("update.json")
        let output = directory.appendingPathComponent("review.pdf")
        guard files.createFile(atPath: input.path, contents: bytes, attributes: [.posixPermissions: 0o600]) else {
            throw ReviewError.outputUnavailable
        }
        let source = try PageAssembly.DocumentMetadata(from: input, into: directory.appendingPathComponent("source.json"),
                                                       tool: tool, execution: execution)
        guard source.pages.count == pageCount, let highestID = source.header["maxobjectid"] as? Int, highestID >= 0
        else { throw ReviewError.outputUnavailable }
        let appearances = try marks.flatMap { try MarkAssembly.prepare($0, in: directory, tool: tool) }
        var update = ObjectUpdate(highestID: highestID)
        var identifiers: [Int: Set<String>] = [:]
        if case .replaceReview(let metadata) = catalog {
            guard let trailer = source.objects["trailer"] as? [String: Any],
                  let trailerValue = trailer["value"] as? [String: Any], let root = trailerValue["/Root"] as? String,
                  var dictionary = try source.object(root) as? [String: Any] else { throw ReviewError.outputUnavailable }
            dictionary["/dPDFReview"] = metadata.map { "u:" + String(decoding: $0, as: UTF8.self) }
            update.objects["obj:" + root] = ["value": dictionary]
        }

        let markedPages = appearances?.stampsByPage ?? [:]
        for pageIndex in Set(changes.keys).union(markedPages.keys).sorted() {
            let changes = changes[pageIndex] ?? PageChanges()
            try execution?.checkPreparation()
            guard source.pages.indices.contains(pageIndex), let reference = source.pages[pageIndex]["object"] as? String,
                  var page = try source.object(reference) as? [String: Any] else { throw ReviewError.outputUnavailable }
            let original = try source.annotationEntries(on: pageIndex)
            guard changes.existing.keys.allSatisfy(original.indices.contains) else { throw ReviewError.outputUnavailable }
            var annotations: [Any] = []
            for (index, entry) in original.enumerated() {
                switch changes.existing[index] {
                case nil:
                    annotations.append(entry)
                case .remove:
                    break
                case .update(let flags, let text):
                    guard var annotation = try source.resolveReferences(entry) as? [String: Any] else {
                        throw ReviewError.outputUnavailable
                    }
                    annotation["/F"] = flags
                    if let text { annotation["/Contents"] = "u:" + text }
                    if let object = entry as? String {
                        update.objects["obj:" + object] = ["value": annotation]
                        annotations.append(entry)
                    } else {
                        annotations.append(annotation)
                    }
                }
            }
            for remark in changes.additions {
                annotations.append(try update.addRemark(remark, to: reference))
            }
            if let appearances, let stamps = markedPages[pageIndex] {
                for stamp in stamps {
                    let name = UUID().uuidString
                    annotations.append(try update.addStamp(stamp, name: name, to: reference, from: appearances.template))
                    identifiers[pageIndex, default: []].insert(name)
                }
            }
            page["/Annots"] = annotations
            update.objects["obj:" + reference] = ["value": page]
        }
        let json = try JSONSerialization.data(withJSONObject: ["qpdf": [source.header, update.objects]],
                                              options: .withoutEscapingSlashes)
        try json.write(to: patch)
        try PageAssembly.run(tool, arguments: [input.path, "--update-from-json=" + patch.path, "--stream-data=preserve",
                                                "--object-streams=preserve", "--min-version=1.4", output.path],
                             execution: execution)
        try PageAssembly.run(tool, arguments: ["--check", output.path], execution: execution)
        return (try Data(contentsOf: output, options: .mappedIfSafe), identifiers)
    }

    private struct ObjectUpdate {
        var highestID: Int
        var objects: [String: Any] = [:]
        private var importedReferences: [String: String] = [:]

        init(highestID: Int) { self.highestID = highestID }

        mutating func addStamp(_ stamp: MarkAssembly.DrawnStamp, name: String, to page: String,
                               from template: PageAssembly.DocumentMetadata) throws -> String {
            let bounds = stamp.bounds
            let appearance = try addAppearance(from: template, at: stamp.templateIndex, size: bounds.size)
            let annotation: [String: Any] = [
                "/Type": "/Annot", "/Subtype": "/Stamp", "/P": page, "/NM": "u:" + name,
                "/Contents": "u:" + stamp.label, "/F": 4,
                "/Rect": [bounds.minX, bounds.minY, bounds.maxX, bounds.maxY],
                "/AP": ["/N": appearance],
            ]
            return try add(["value": annotation])
        }

        mutating func addRemark(_ remark: Remark, to page: String) throws -> String {
            let bounds = remark.bounds
            let underlined = remark.kind == "Underline"
            let color: [Double] = underlined ? [0.15, 0.35, 0.85] : [1, 0.8, 0]
            var annotation: [String: Any] = [
                "/Type": "/Annot", "/Subtype": "/" + remark.kind, "/P": page,
                "/NM": "u:" + remark.name, "/Contents": "u:" + remark.text, "/Subj": "u:" + remark.subject,
                "/F": remark.flags, "/C": color,
                "/Rect": [bounds.minX, bounds.minY, bounds.maxX, bounds.maxY],
            ]
            if remark.kind == "Text" {
                annotation["/Name"] = "/Note"
            } else {
                guard remark.quad.count == 4 else { throw ReviewError.outputUnavailable }
                annotation["/QuadPoints"] = remark.quad.flatMap { [bounds.minX + $0.x, bounds.minY + $0.y] }
                annotation["/AP"] = ["/N": try addMarkupAppearance(remark, underlined: underlined)]
            }
            return try add(["value": annotation])
        }

        private mutating func addMarkupAppearance(_ remark: Remark, underlined: Bool) throws -> String {
            let size = remark.bounds.size
            func coordinates(_ point: CGPoint) -> String {
                String(format: "%.6f %.6f", locale: Locale(identifier: "en_US_POSIX"), point.x, point.y)
            }
            let operators: String
            var resources: [String: Any] = [:]
            if underlined {
                let top = remark.quad[0]
                let bottom = remark.quad[2]
                let offset = CGPoint(x: (top.x - bottom.x) * 0.08, y: (top.y - bottom.y) * 0.08)
                let ends = remark.quad.suffix(2).map { coordinates(CGPoint(x: $0.x + offset.x, y: $0.y + offset.y)) }
                operators = "q 0.15 0.35 0.85 RG 1 w \(ends[0]) m \(ends[1]) l S Q\n"
            } else {
                resources["/ExtGState"] = ["/Highlight": ["/ca": 0.35, "/BM": "/Multiply"]]
                operators = "q /Highlight gs 1 0.8 0 rg 0 0 \(coordinates(CGPoint(x: size.width, y: size.height))) re f Q\n"
            }
            let dictionary: [String: Any] = [
                "/Type": "/XObject", "/Subtype": "/Form", "/Resources": resources,
                "/BBox": [0, 0, size.width, size.height],
            ]
            return try add(["stream": ["dict": dictionary, "data": Data(operators.utf8).base64EncodedString()]])
        }

        private mutating func addAppearance(from generated: PageAssembly.DocumentMetadata, at index: Int,
                                    size: CGSize) throws -> String {
            guard let reference = generated.pages[index]["object"] as? String,
                  let page = try generated.object(reference) as? [String: Any],
                  let contents = generated.pages[index]["contents"] as? [String], contents.count == 1,
                  let record = generated.objects["obj:" + contents[0]] as? [String: Any],
                  var stream = record["stream"] as? [String: Any],
                  var dictionary = stream["dict"] as? [String: Any],
                  stream["data"] is String else { throw PDFMarkError.outputUnavailable }
            // A Quartz page's paint operators and resources also form an annotation appearance.
            dictionary["/Type"] = "/XObject"
            dictionary["/Subtype"] = "/Form"
            dictionary["/BBox"] = [0, 0, size.width, size.height]
            dictionary["/Resources"] = page["/Resources"] ?? [:] as [String: Any]
            dictionary["/Group"] = page["/Group"]
            stream["dict"] = try importValue(dictionary, from: generated.objects)
            return try add(["stream": stream])
        }

        private mutating func importValue(_ value: Any, from source: [String: Any]) throws -> Any {
            if let dictionary = value as? [String: Any] {
                return try dictionary.mapValues { try importValue($0, from: source) }
            }
            if let array = value as? [Any] {
                return try array.map { try importValue($0, from: source) }
            }
            guard let reference = value as? String, reference.first?.isNumber == true,
                  reference.hasSuffix(" R") else { return value }
            if let existing = importedReferences[reference] { return existing }
            guard let object = source["obj:" + reference] as? [String: Any] else { throw PDFMarkError.outputUnavailable }
            let target = try reserveReference()
            importedReferences[reference] = target
            objects["obj:" + target] = try importValue(object, from: source)
            return target
        }

        private mutating func add(_ object: [String: Any]) throws -> String {
            let reference = try reserveReference()
            objects["obj:" + reference] = object
            return reference
        }

        private mutating func reserveReference() throws -> String {
            guard highestID < Int32.max else { throw ReviewError.outputUnavailable }
            highestID += 1
            return "\(highestID) 0 R"
        }
    }
}
