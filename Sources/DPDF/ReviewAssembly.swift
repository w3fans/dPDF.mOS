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
                       tool: URL, execution: PrintExecution? = nil) throws -> Data {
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
        var update = ObjectUpdate(highestID: highestID, objects: [:])
        if case .replaceReview(let metadata) = catalog {
            guard let trailer = source.objects["trailer"] as? [String: Any],
                  let trailerValue = trailer["value"] as? [String: Any], let root = trailerValue["/Root"] as? String,
                  var dictionary = try source.object(root) as? [String: Any] else { throw ReviewError.outputUnavailable }
            dictionary["/dPDFReview"] = metadata.map { "u:" + String(decoding: $0, as: UTF8.self) }
            update.objects["obj:" + root] = ["value": dictionary]
        }

        for (pageIndex, changes) in changes {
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
        return try Data(contentsOf: output, options: .mappedIfSafe)
    }

    private struct ObjectUpdate {
        var highestID: Int
        var objects: [String: Any]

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

        private mutating func add(_ object: [String: Any]) throws -> String {
            guard highestID < Int32.max else { throw ReviewError.outputUnavailable }
            highestID += 1
            let reference = "\(highestID) 0 R"
            objects["obj:" + reference] = object
            return reference
        }
    }
}
