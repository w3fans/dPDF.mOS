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

        var color: [Double] { kind == "Underline" ? [0.15, 0.35, 0.85] : [1, 0.8, 0] }

        var pageQuad: [CGFloat] { quad.flatMap { [bounds.minX + $0.x, bounds.minY + $0.y] } }

        func markupOperators() throws -> String {
            guard quad.count == 4 else { throw ReviewError.outputUnavailable }
            func coordinates(_ point: CGPoint) -> String {
                String(format: "%.6f %.6f", locale: Locale(identifier: "en_US_POSIX"), point.x, point.y)
            }
            if kind == "Underline" {
                let top = quad[0]
                let bottom = quad[2]
                let offset = CGPoint(x: (top.x - bottom.x) * 0.08, y: (top.y - bottom.y) * 0.08)
                let ends = quad.suffix(2).map { coordinates(CGPoint(x: $0.x + offset.x, y: $0.y + offset.y)) }
                return "q 0.15 0.35 0.85 RG 1 w \(ends[0]) m \(ends[1]) l S Q\n"
            }
            return "q /Highlight gs 1 0.8 0 rg 0 0 \(coordinates(CGPoint(x: bounds.width, y: bounds.height))) re f Q\n"
        }
    }

    struct PageChanges {
        var existing: [Int: Edit] = [:]
        var additions: [Remark] = []
    }

    struct ModelRemark {
        let page: Int
        let remark: Remark
    }

    struct ModelChanges {
        let prefix: String
        let remarks: [ModelRemark]
    }

    static func export(_ bytes: Data, pageCount: Int, changes: [Int: PageChanges], catalog: Catalog,
                       marks: MarkAssembly.Request? = nil, model: ModelChanges? = nil, tool: URL,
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
        let appearances = try marks.flatMap { try MarkAssembly.prepare($0, in: directory, tool: tool, execution: execution) }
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
        if let model { try update.apply(model, to: source) }
        let json = try JSONSerialization.data(withJSONObject: ["qpdf": [source.header, update.objects]],
                                              options: .withoutEscapingSlashes)
        try json.write(to: patch)
        try PageAssembly.run(tool, arguments: [input.path, "--update-from-json=" + patch.path, "--stream-data=preserve",
                                                "--object-streams=preserve", "--min-version=1.4", output.path],
                             execution: execution)
        try PageAssembly.run(tool, arguments: ["--check", output.path], execution: execution)
        try verifyPageStreams(source, from: input, in: output, directory: directory,
                              tool: tool, execution: execution)
        return (try Data(contentsOf: output, options: .mappedIfSafe), identifiers)
    }

    private struct PageStreams {
        let contents: [String]
        let images: [String: String]

        init(_ page: [String: Any]) throws {
            let failure = ReviewError.verificationFailed(.pageStreams)
            guard let contents = page["contents"] as? [String],
                  let images = page["images"] as? [[String: Any]] else { throw failure }
            self.contents = contents
            var references: [String: String] = [:]
            for image in images {
                guard let name = image["name"] as? String, let reference = image["object"] as? String,
                      references.updateValue(reference, forKey: name) == nil else { throw failure }
            }
            self.images = references
        }

        var orderedReferences: [String] {
            contents + images.keys.sorted().compactMap { images[$0] }
        }
    }

    private struct ResourceStreams {
        let objects: [String: Any]

        func dictionary(_ value: Any?) throws -> [String: Any] {
            guard let value, !(value is NSNull) else { return [:] }
            if let dictionary = value as? [String: Any] { return dictionary }
            if let reference = value as? String, let record = objects["obj:" + reference] as? [String: Any],
               let dictionary = record["value"] as? [String: Any] { return dictionary }
            throw ReviewError.verificationFailed(.pageStreams)
        }

        func pageXObjects(_ page: [String: Any]) throws -> [String: Any] {
            var reference = page["object"]
            var visited: Set<String> = []
            while let nodeID = reference as? String, visited.insert(nodeID).inserted {
                let node = try dictionary(nodeID)
                if let resources = node["/Resources"], !(resources is NSNull) {
                    return try xObjects(in: resources)
                }
                reference = node["/Parent"]
            }
            guard reference == nil || reference is NSNull else {
                throw ReviewError.verificationFailed(.pageStreams)
            }
            return [:]
        }

        func xObjects(in resources: Any?) throws -> [String: Any] {
            try dictionary(dictionary(resources)["/XObject"])
        }

        func stream(_ reference: String) throws -> [String: Any] {
            guard let record = objects["obj:" + reference] as? [String: Any],
                  let stream = record["stream"] as? [String: Any],
                  let dictionary = stream["dict"] as? [String: Any] else {
                throw ReviewError.verificationFailed(.pageStreams)
            }
            return dictionary
        }

        func imageMask(_ value: Any?) -> Any? {
            guard let reference = value as? String,
                  let record = objects["obj:" + reference] as? [String: Any] else { return value }
            return record["value"] ?? value
        }
    }

    private struct StreamPair: Hashable {
        let source: String
        let output: String
    }

    private static func verifyPageStreams(_ source: PageAssembly.DocumentMetadata, from input: URL, in output: URL,
                                          directory: URL, tool: URL, execution: PrintExecution?) throws {
        let failure = ReviewError.verificationFailed(.pageStreams)
        let manifest = directory.appendingPathComponent("output-pages.json")
        let metadata = try inspect(output, arguments: ["--json-key=pages", "--json-key=qpdf"], into: manifest,
                                   tool: tool, execution: execution)
        guard let outputPages = metadata["pages"] as? [[String: Any]], source.pages.count == outputPages.count,
              let outputObjects = metadata["qpdf"] as? [[String: Any]], outputObjects.count == 2
        else { throw failure }
        let original = try source.pages.map(PageStreams.init)
        let rewritten = try outputPages.map(PageStreams.init)
        guard zip(original, rewritten).allSatisfy({
            $0.contents.count == $1.contents.count && Set($0.images.keys) == Set($1.images.keys)
        }) else { throw failure }
        var pairs = Set(zip(original.flatMap(\.orderedReferences), rewritten.flatMap(\.orderedReferences))
            .map { StreamPair(source: $0.0, output: $0.1) })
        let sourceResources = ResourceStreams(objects: source.objects)
        let outputResources = ResourceStreams(objects: outputObjects[1])
        var pending: [StreamPair] = []
        func appendXObjects(_ before: [String: Any], _ after: [String: Any]) throws {
            guard Set(before.keys) == Set(after.keys) else { throw failure }
            for name in before.keys {
                guard let original = before[name] as? String, let rewritten = after[name] as? String
                else { throw failure }
                pending.append(StreamPair(source: original, output: rewritten))
            }
        }
        for (before, after) in zip(source.pages, outputPages) {
            try appendXObjects(sourceResources.pageXObjects(before), outputResources.pageXObjects(after))
        }
        var visited: Set<StreamPair> = []
        // Form XObjects can share resources or refer back to a previously visited form.
        while let pair = pending.popLast() {
            guard visited.insert(pair).inserted else { continue }
            try execution?.checkPreparation()
            let before = try sourceResources.stream(pair.source)
            let after = try outputResources.stream(pair.output)
            let subtype = before["/Subtype"] as? String
            guard subtype == after["/Subtype"] as? String else { throw failure }
            if subtype == "/Image" {
                for key in ["/SMask", "/Mask"] {
                    switch (sourceResources.imageMask(before[key]), outputResources.imageMask(after[key])) {
                    case (nil, nil), (is NSNull, is NSNull):
                        break
                    case (let original as String, let rewritten as String) where original == "/None" && rewritten == original:
                        break
                    case (let original as [Int], let rewritten as [Int]) where key == "/Mask" && original == rewritten:
                        break
                    case (let original as String, let rewritten as String)
                        where original.hasSuffix(" R") && rewritten.hasSuffix(" R"):
                        pending.append(StreamPair(source: original, output: rewritten))
                    default:
                        throw failure
                    }
                }
            }
            try appendXObjects(sourceResources.xObjects(in: before["/Resources"]),
                               outputResources.xObjects(in: after["/Resources"]))
            pairs.insert(pair)
        }
        let sourceFiles = try rawStreamFiles(pairs.map(\.source), from: input, directory: directory,
                                             tool: tool, execution: execution)
        let outputFiles = try rawStreamFiles(pairs.map(\.output), from: output, directory: directory,
                                             tool: tool, execution: execution)
        for pair in pairs {
            try execution?.checkPreparation()
            guard let source = sourceFiles[pair.source], let result = outputFiles[pair.output],
                  FileManager.default.contentsEqual(atPath: source, andPath: result) else { throw failure }
        }
    }

    private static func rawStreamFiles(_ references: [String], from pdf: URL, directory: URL, tool: URL,
                                       execution: PrintExecution?) throws -> [String: String] {
        guard !references.isEmpty else { return [:] }
        let failure = ReviewError.verificationFailed(.pageStreams)
        let prefix = directory.appendingPathComponent(pdf.deletingPathExtension().lastPathComponent + "-stream")
        let selection = try Set(references).sorted().map { reference in
            let fields = reference.split(separator: " ")
            guard fields.count == 3, Int(fields[0]) != nil, Int(fields[1]) != nil, fields[2] == "R"
            else { throw failure }
            return "--json-object=\(fields[0]),\(fields[1])"
        }
        // A qpdf argument file keeps large page sets within the process argument size limit.
        let arguments = prefix.appendingPathExtension("args")
        try Data(selection.joined(separator: "\n").utf8).write(to: arguments)
        let json = try inspect(pdf, arguments: ["--json-key=qpdf", "--json-stream-data=file", "--decode-level=none",
                                                "--json-stream-prefix=" + prefix.path, "@" + arguments.path],
                               into: prefix.appendingPathExtension("json"), tool: tool, execution: execution)
        guard let qpdf = json["qpdf"] as? [[String: Any]], qpdf.count == 2 else { throw failure }
        var files: [String: String] = [:]
        for reference in Set(references) {
            guard let record = qpdf[1]["obj:" + reference] as? [String: Any],
                  let stream = record["stream"] as? [String: Any],
                  let path = stream["datafile"] as? String else { throw failure }
            files[reference] = path
        }
        return files
    }

    private static func inspect(_ pdf: URL, arguments: [String], into manifest: URL, tool: URL,
                                execution: PrintExecution?) throws -> [String: Any] {
        let failure = ReviewError.verificationFailed(.pageStreams)
        guard FileManager.default.createFile(atPath: manifest.path, contents: nil, attributes: [.posixPermissions: 0o600])
        else { throw failure }
        let handle = try FileHandle(forWritingTo: manifest)
        defer { try? handle.close() }
        try PageAssembly.run(tool, arguments: ["--json"] + arguments + [pdf.path], stdout: handle, execution: execution)
        guard let size = try manifest.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 64 * 1024 * 1024,
              let contents = try JSONSerialization.jsonObject(with: Data(contentsOf: manifest)) as? [String: Any]
        else { throw failure }
        return contents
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
            try add(["value": remarkDictionary(remark, on: page, preserving: [:])])
        }

        private mutating func remarkDictionary(_ remark: Remark, on page: String,
                                               preserving original: [String: Any]) throws -> [String: Any] {
            let bounds = remark.bounds
            let values: [String: Any] = [
                "/Type": "/Annot", "/Subtype": "/" + remark.kind, "/P": page,
                "/NM": "u:" + remark.name, "/Contents": "u:" + remark.text, "/Subj": "u:" + remark.subject,
                "/F": remark.flags, "/C": remark.color,
                "/Rect": [bounds.minX, bounds.minY, bounds.maxX, bounds.maxY],
            ]
            var annotation = original.merging(values) { _, edited in edited }
            annotation.removeValue(forKey: "/AP")
            annotation.removeValue(forKey: "/QuadPoints")
            if remark.kind == "Text" {
                annotation["/Name"] = "/Note"
            } else {
                annotation["/QuadPoints"] = remark.pageQuad
                annotation["/AP"] = ["/N": try addMarkupAppearance(remark)]
            }
            return annotation
        }

        mutating func apply(_ model: ModelChanges, to source: PageAssembly.DocumentMetadata) throws {
            var entries: [ModelEntry] = []
            var roots: [String: ModelEntry] = [:]
            var children: [String: [String]] = [:]
            var pending: [(String, String)] = []
            let pages = try source.pages.map { page -> String in
                guard let reference = page["object"] as? String else { throw ReviewError.outputUnavailable }
                return reference
            }
            for index in pages.indices {
                for value in try source.annotationEntries(on: index) {
                    guard let annotation = try source.resolveReferences(value) as? [String: Any] else {
                        throw ReviewError.verificationFailed(.ownership)
                    }
                    let name = (annotation["/NM"] as? String).flatMap {
                        $0.hasPrefix("u:" + model.prefix) ? String($0.dropFirst(2)) : nil
                    }
                    let entry = ModelEntry(page: index, value: value, annotation: annotation, name: name)
                    if let name {
                        guard roots.updateValue(entry, forKey: name) == nil else { throw ReviewError.invalid }
                        if let reference = value as? String { pending.append((reference, name)) }
                        if let popup = annotation["/Popup"] as? String { pending.append((popup, name)) }
                    }
                    if let reference = value as? String {
                        for key in ["/Parent", "/IRT"] {
                            if let parent = annotation[key] as? String { children[parent, default: []].append(reference) }
                        }
                    }
                    entries.append(entry)
                }
            }

            var ownership: [String: String] = [:]
            while let (reference, owner) = pending.popLast() {
                if let prior = ownership[reference] {
                    guard prior == owner else { throw ReviewError.verificationFailed(.ownership) }
                    continue
                }
                guard let annotation = try source.object(reference) as? [String: Any],
                      ownership.count < 10_000 else { throw ReviewError.verificationFailed(.ownership) }
                ownership[reference] = owner
                pending.append(contentsOf: (children[reference] ?? []).map { ($0, owner) })
                if let popup = annotation["/Popup"] as? String { pending.append((popup, owner)) }
            }

            let wanted = Dictionary(uniqueKeysWithValues: model.remarks.map { ($0.remark.name, $0) })
            var annotations: [Int: [Any]] = [:]
            // Retire owned objects that remain reachable outside a page's annotation array.
            for (reference, name) in ownership {
                guard let target = wanted[name] else {
                    objects["obj:" + reference] = ["value": NSNull()]
                    continue
                }
                guard let annotation = try source.object(reference) as? [String: Any] else {
                    throw ReviewError.verificationFailed(.ownership)
                }
                objects["obj:" + reference] = ["value": related(annotation, for: target, on: pages[target.page])]
            }
            for entry in entries {
                if annotations[entry.page] == nil { annotations[entry.page] = [] }
                if entry.name != nil { continue } // Updated roots are appended in model order.
                if let owner = entry.owner(in: ownership) {
                    if let target = wanted[owner] {
                        annotations[target.page, default: []].append(entry.value is String ? entry.value
                            : related(entry.annotation, for: target, on: pages[target.page]))
                    }
                } else {
                    annotations[entry.page, default: []].append(entry.value)
                }
            }
            for entry in model.remarks {
                let remark = entry.remark
                let original = roots[remark.name]
                var dictionary = try remarkDictionary(remark, on: pages[entry.page], preserving: original?.annotation ?? [:])
                let originalFlags = original?.annotation["/F"] as? Int ?? 0
                dictionary["/F"] = (originalFlags & ~(2 | 4 | 32)) | remark.flags
                let reference: String
                if let previous = original?.value as? String {
                    reference = previous
                    objects["obj:" + previous] = ["value": dictionary]
                } else {
                    reference = try add(["value": dictionary])
                }
                annotations[entry.page, default: []].append(reference)
            }
            for (index, entries) in annotations {
                guard var page = try source.object(pages[index]) as? [String: Any] else {
                    throw ReviewError.outputUnavailable
                }
                if entries.isEmpty { page.removeValue(forKey: "/Annots") } else { page["/Annots"] = entries }
                objects["obj:" + pages[index]] = ["value": page]
            }
        }

        private func related(_ original: [String: Any], for target: ModelRemark, on page: String) -> [String: Any] {
            var annotation = original
            let flags = (original["/F"] as? Int) ?? 0
            annotation["/F"] = (flags & ~(2 | 4 | 32)) | target.remark.flags
            annotation["/P"] = page
            return annotation
        }

        private struct ModelEntry {
            let page: Int
            let value: Any
            let annotation: [String: Any]
            let name: String?

            func owner(in ownership: [String: String]) -> String? {
                if let reference = value as? String, let owner = ownership[reference] { return owner }
                return ["/Parent", "/IRT"].compactMap { key in
                    (annotation[key] as? String).flatMap { ownership[$0] }
                }.first
            }
        }

        private mutating func addMarkupAppearance(_ remark: Remark) throws -> String {
            let resources: [String: Any] = remark.kind == "Highlight"
                ? ["/ExtGState": ["/Highlight": ["/ca": 0.35, "/BM": "/Multiply"]]] : [:]
            let dictionary: [String: Any] = [
                "/Type": "/XObject", "/Subtype": "/Form", "/Resources": resources,
                "/BBox": [0, 0, remark.bounds.width, remark.bounds.height],
            ]
            return try add(["stream": ["dict": dictionary, "data": Data(remark.markupOperators().utf8).base64EncodedString()]])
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
