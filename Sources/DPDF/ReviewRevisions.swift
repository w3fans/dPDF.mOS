import AppKit
import PDFKit

enum ReviewFilter: Equatable, Decodable {
    case all
    case current
    case selected([Int])

    init(from decoder: Decoder) throws {
        if let value = try? decoder.singleValueContainer().decode(String.self) {
            switch value {
            case "all": self = .all
            case "current": self = .current
            default: throw ReviewError.invalid
            }
        } else {
            let value = try decoder.container(keyedBy: CodingKeys.self)
            self = .selected(try value.decode([Int].self, forKey: .selected))
        }
    }

    private enum CodingKeys: String, CodingKey { case selected }
}

struct ReviewState: Equatable {
    var current: Int
    var visible: Bool
    var filter: ReviewFilter

    func shows(_ revision: Int) -> Bool {
        guard visible else { return false }
        switch filter {
        case .all: return true
        case .current: return current == revision
        case .selected(let ids): return ids.contains(revision)
        }
    }
}

final class ReviewRevisions {
    struct Revision: Decodable {
        let id: Int
        let label: String
    }

    struct RemarkLocation {
        let page: PDFPage
        let pageNumber: Int
        let revision: Int
        let kind: String
        let bounds: CGRect
        let text: String
    }

    private struct Metadata: Decodable {
        enum Kind: String, Decodable {
            case note, highlight, underline

            var annotationType: String {
                switch self {
                case .note: return "Text"
                case .highlight: return "Highlight"
                case .underline: return "Underline"
                }
            }
        }

        struct Remark: Decodable {
            let id: Int
            let page: Int
            let revision: Int
            let kind: Kind
            let bounds: Bounds
            let text: String
        }

        struct Bounds: Decodable {
            let x: Double
            let y: Double
            let width: Double
            let height: Double

            var isValid: Bool {
                x >= 0 && y >= 0 && width > 0 && height > 0 && x + width <= 1.00001 && y + height <= 1.00001
            }
        }

        let schema_version: Int
        let workspace: String
        let revisions: [Revision]
        let current: Int
        let visible: Bool
        let filter: ReviewFilter
        let remarks: [Remark]

        func validate() throws {
            let revisionIDs = Set(revisions.map(\.id))
            guard (1...2).contains(schema_version), UUID(uuidString: workspace) != nil,
                  (1...64).contains(revisions.count), revisionIDs.count == revisions.count,
                  Set(revisions.map(\.label)).count == revisions.count, revisionIDs.contains(current),
                  revisions.allSatisfy({ (1...1_000_000).contains($0.id)
                      && !$0.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && $0.label.utf8.count <= 128 }),
                  remarks.count <= 1000, Set(remarks.map(\.id)).count == remarks.count,
                  remarks.allSatisfy({ (1...1_000_000).contains($0.id) && (0..<100_000).contains($0.page)
                      && revisionIDs.contains($0.revision) && $0.bounds.isValid && $0.text.utf8.count <= 4096 }) else {
                throw ReviewError.invalid
            }
            if filter == .current, schema_version < 2 { throw ReviewError.invalid }
            if case .selected(let ids) = filter, Set(ids).count != ids.count || !Set(ids).isSubset(of: revisionIDs) {
                throw ReviewError.invalid
            }
        }
    }

    private struct Managed {
        let annotation: PDFAnnotation
        let page: PDFPage
        let revision: Int
    }

    private static let key = "dPDFReview"
    private static let nameKey = PDFAnnotationKey(rawValue: "/NM")
    private static let flagsKey = PDFAnnotationKey(rawValue: "/F")
    let revisions: [Revision]
    private(set) var state: ReviewState
    private let annotations: [Managed]
    private let locations: [RemarkLocation]
    private let sourceMetadata: Data
    private let workspacePrefix: String
    var count: Int { annotations.count }
    var visibleRemarks: [RemarkLocation] { locations.filter { state.shows($0.revision) } }

    static func hasMetadata(in document: PDFDocument) -> Bool {
        guard let catalog = document.documentRef?.catalog else { return false }
        var value: CGPDFObjectRef?
        return CGPDFDictionaryGetObject(catalog, key, &value)
    }

    init(document: PDFDocument) throws {
        guard let catalog = document.documentRef?.catalog else { throw ReviewError.invalid }
        var string: CGPDFStringRef?
        guard CGPDFDictionaryGetString(catalog, Self.key, &string), let string,
              CGPDFStringGetLength(string) <= 2 * 1024 * 1024,
              let text = CGPDFStringCopyTextString(string) as String?, text.utf8.count <= 1024 * 1024,
              document.pageCount <= 100_000 else { throw ReviewError.invalid }
        let bytes = Data(text.utf8)
        let metadata: Metadata
        do {
            metadata = try JSONDecoder().decode(Metadata.self, from: bytes)
            try metadata.validate()
        } catch {
            throw ReviewError.invalid
        }
        let prefix = "dpdf-review:\(metadata.workspace):"
        let byName = Dictionary(uniqueKeysWithValues: metadata.remarks.map { ("\(prefix)\($0.id)", $0) })
        var seen = Set<String>()
        var items: [Managed] = []
        var locations: [RemarkLocation] = []
        var owners: [String: Int] = [:]
        var candidates: [(PDFAnnotation, PDFPage)] = []
        for index in 0..<document.pageCount {
            guard let page = document.page(at: index) else { continue }
            for annotation in page.annotations {
                candidates.append((annotation, page))
                if let name = Self.name(of: annotation), name.hasPrefix(prefix) {
                    guard seen.insert(name).inserted else { throw ReviewError.invalid }
                    guard let remark = byName[name], annotation.type == remark.kind.annotationType else { continue }
                    items.append(Managed(annotation: annotation, page: page, revision: remark.revision))
                    locations.append(RemarkLocation(page: page, pageNumber: index + 1, revision: remark.revision,
                                                    kind: remark.kind.annotationType, bounds: annotation.bounds,
                                                    text: annotation.contents ?? remark.text))
                    owners[name] = remark.revision
                }
            }
        }
        var owned = Set(items.map { ObjectIdentifier($0.annotation) })
        for (annotation, page) in candidates where !owned.contains(ObjectIdentifier(annotation)) {
            if let revision = Self.revision(ofParentOf: annotation, owners: owners) {
                items.append(Managed(annotation: annotation, page: page, revision: revision))
                owned.insert(ObjectIdentifier(annotation))
            }
        }
        revisions = metadata.revisions
        state = ReviewState(current: metadata.current, visible: metadata.visible, filter: metadata.filter)
        annotations = items
        self.locations = locations
        sourceMetadata = bytes
        workspacePrefix = prefix
    }

    private static func name(of annotation: PDFAnnotation) -> String? {
        annotation.value(forAnnotationKey: nameKey) as? String
    }

    private static func revision(ofParentOf annotation: PDFAnnotation, owners: [String: Int]) -> Int? {
        var current = annotation
        var visited = Set<ObjectIdentifier>()
        for _ in 0..<64 {
            guard visited.insert(ObjectIdentifier(current)).inserted,
                  let parent = current.value(forAnnotationKey: PDFAnnotationKey(rawValue: "/IRT"))
                    ?? current.value(forAnnotationKey: .parent) else { return nil }
            if let object = parent as? PDFAnnotation {
                if let name = name(of: object), let revision = owners[name] { return revision }
                current = object
            } else if let values = parent as? NSDictionary, let name = values["/NM"] as? String {
                return owners[name]
            } else {
                return nil
            }
        }
        return nil
    }

    func apply(_ state: ReviewState, to view: PDFView) {
        self.state = state
        var changed = Set<PDFPage>()
        for item in annotations {
            let flags = (item.annotation.value(forAnnotationKey: Self.flagsKey) as? NSNumber)?.intValue ?? 0
            let visible = state.shows(item.revision)
            let result = visible ? flags & ~(2 | 32) : flags | 2 | 32
            if result != flags, item.annotation.setValue(result, forAnnotationKey: Self.flagsKey) {
                changed.insert(item.page)
            }
        }
        for page in changed { view.annotationsChanged(on: page) }
    }

    static func writeCopy(of source: OpenedPDF, with state: ReviewState, to destination: URL,
                          protecting additional: [PDFSource]) throws {
        let protected = [source.source] + additional
        try PDFSource.check(destination, against: protected)
        let document = try source.documentForEditing(allowReviewMetadata: true)
        guard document.allowsCommenting else { throw PDFMarkError.restricted }
        let review = try ReviewRevisions(document: document)
        for item in review.annotations {
            let flags = (item.annotation.value(forAnnotationKey: flagsKey) as? NSNumber)?.intValue ?? 0
            let updated = state.shows(item.revision) ? (flags & ~(2 | 32)) | 4 : (flags & ~4) | 2 | 32
            guard flags == updated || item.annotation.setValue(updated, forAnnotationKey: flagsKey) else {
                throw ReviewError.outputUnavailable
            }
        }
        guard let serialized = document.dataRepresentation() else { throw ReviewError.outputUnavailable }
        let metadata = try review.metadata(with: state)
        let output = try ReviewCatalog.replacingMetadata(in: serialized, with: metadata)
        guard let reopened = PDFDocument(data: output), reopened.pageCount == document.pageCount else {
            throw ReviewError.outputUnavailable
        }
        let check = try ReviewRevisions(document: reopened)
        guard check.state == state, check.count == review.count,
              check.annotations.allSatisfy({ item in
                  let flags = (item.annotation.value(forAnnotationKey: flagsKey) as? NSNumber)?.intValue ?? 0
                  return flags & (2 | 4 | 32) == (state.shows(item.revision) ? 4 : 34)
              }) else { throw ReviewError.outputUnavailable }
        try PDFSource.write(output, to: destination, protecting: protected)
    }

    static func writeCleanCopy(of source: OpenedPDF, to destination: URL,
                               protecting additional: [PDFSource]) throws {
        let protected = [source.source] + additional
        try PDFSource.check(destination, against: protected)
        let document = try source.documentForEditing(allowReviewMetadata: true)
        guard document.allowsCommenting else { throw PDFMarkError.restricted }
        let review = try ReviewRevisions(document: document)
        let owned = try ReviewAnnotationGraph.owned(in: document, prefix: review.workspacePrefix)
        // Removing the note first can leave its popup in PDFKit's saved page.
        for item in owned where item.annotation.type == "Popup" { item.page.removeAnnotation(item.annotation) }
        for item in owned where item.annotation.type != "Popup" { item.page.removeAnnotation(item.annotation) }
        let expected = (0..<document.pageCount).map { annotationSignatures(on: document.page(at: $0)) }
        guard let serialized = document.dataRepresentation() else { throw ReviewError.outputUnavailable }
        let output = try ReviewCatalog.removingMetadata(in: serialized)
        guard let reopened = PDFDocument(data: output), reopened.pageCount == document.pageCount,
              !hasMetadata(in: reopened),
              (0..<reopened.pageCount).map({ annotationSignatures(on: reopened.page(at: $0)) }) == expected,
              try ReviewAnnotationGraph.owned(in: reopened, prefix: review.workspacePrefix).isEmpty else {
            throw ReviewError.outputUnavailable
        }
        try PDFSource.write(output, to: destination, protecting: protected)
    }

    private struct AnnotationSignature: Equatable {
        let name: String?
        let kind: String?
        let content: String?
        let flags: Int
    }

    private static func annotationSignatures(on page: PDFPage?) -> [AnnotationSignature] {
        (page?.annotations ?? []).map {
            AnnotationSignature(name: name(of: $0), kind: $0.type, content: $0.contents,
                                flags: ($0.value(forAnnotationKey: flagsKey) as? NSNumber)?.intValue ?? 0)
        }
    }

    private func metadata(with state: ReviewState) throws -> Data {
        guard var metadata = try JSONSerialization.jsonObject(with: sourceMetadata) as? [String: Any] else {
            throw ReviewError.invalid
        }
        metadata["current"] = state.current
        metadata["visible"] = state.visible
        switch state.filter {
        case .all: metadata["filter"] = "all"
        case .current:
            metadata["filter"] = "current"
            metadata["schema_version"] = 2
        case .selected(let revisions): metadata["filter"] = ["selected": revisions]
        }
        let encoded = try JSONSerialization.data(withJSONObject: metadata, options: [.sortedKeys, .withoutEscapingSlashes])
        guard encoded.count <= 1024 * 1024 else { throw ReviewError.outputUnavailable }
        let validated = try JSONDecoder().decode(Metadata.self, from: encoded)
        try validated.validate()
        return encoded
    }
}

enum ReviewError: LocalizedError {
    case invalid
    case outputUnavailable

    var errorDescription: String? {
        switch self {
        case .invalid: return "This PDF contains invalid or unsupported dPDF review metadata."
        case .outputUnavailable: return "dPDF could not verify the review copy."
        }
    }
}
