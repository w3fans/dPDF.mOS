import AppKit
import PDFKit

enum ReviewFilter: Equatable, Codable, Sendable {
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

    func encode(to encoder: Encoder) throws {
        switch self {
        case .all, .current:
            var value = encoder.singleValueContainer()
            try value.encode(self == .all ? "all" : "current")
        case .selected(let revisions):
            var value = encoder.container(keyedBy: CodingKeys.self)
            try value.encode(revisions, forKey: .selected)
        }
    }
}

struct ReviewState: Equatable, Codable, Sendable {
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
    struct Revision: Codable, Equatable {
        let id: Int
        let label: String
    }

    struct RemarkLocation {
        let id: Int
        let page: PDFPage
        let pageNumber: Int
        let revision: Int
        let kind: String
        let bounds: CGRect
        let text: String
    }

    enum Kind: String, Codable, CaseIterable {
        case note, highlight, underline

        var nativeType: PDFAnnotationSubtype {
            switch self {
            case .note: return .text
            case .highlight: return .highlight
            case .underline: return .underline
            }
        }
        var annotationType: String { String(nativeType.rawValue.dropFirst()) }
    }

    private struct Metadata: Codable {
        struct Remark: Codable, Equatable {
            let id: Int
            let page: Int
            let revision: Int
            let kind: Kind
            let bounds: Bounds
            var text: String
        }

        struct Bounds: Codable, Equatable {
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
        var visible: Bool
        var filter: ReviewFilter
        let remarks: [Remark]

        func validate(pageCount: Int) throws {
            let revisionIDs = Set(revisions.map(\.id))
            guard (1...2).contains(schema_version), UUID(uuidString: workspace) != nil,
                  (1...64).contains(revisions.count), revisionIDs.count == revisions.count,
                  Set(revisions.map(\.label)).count == revisions.count, revisionIDs.contains(current),
                  revisions.allSatisfy({ (1...1_000_000).contains($0.id)
                      && !$0.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && $0.label.utf8.count <= 128 }),
                  remarks.count <= 1000, Set(remarks.map(\.id)).count == remarks.count,
                  remarks.allSatisfy({ (1...1_000_000).contains($0.id) && (0..<pageCount).contains($0.page)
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
        let id: Int
        let isRoot: Bool
        let sourceIndex: Int?
    }

    private struct Placement: Equatable, Codable {
        var remark: Metadata.Remark
        let rectangle: CGRect
    }

    private struct Draft: Equatable, Codable {
        var revisions: [Revision] = []
        var placements: [Placement] = []
        var edits: [Int: Edit] = [:]
    }

    private enum Edit: Equatable, Codable {
        case text(String)
        case remove
    }

    private struct Checkpoint: Codable {
        let workspace: UUID
        let state: ReviewState
        let draft: Draft
    }

    private static let key = "dPDFReview"
    private static let nameKey = PDFAnnotationKey(rawValue: "/NM")
    private static let flagsKey = PDFAnnotationKey(rawValue: "/F")
    private let originalRevisions: [Revision]
    var revisions: [Revision] { originalRevisions + draft.revisions }
    private(set) var state: ReviewState
    private var annotations: [Managed]
    private var locations: [RemarkLocation]
    private let sourceMetadata: Data
    let workspacePrefix: String
    private let originalRemarkIDs: Set<Int>
    private let sourceRemarkIDs: Set<Int>
    private let nativeRectangles: [Int: CGRect]
    private let presentationUnits: [CGFloat]
    private var draft = Draft()
    private var draftAnnotations: [Managed] = []
    private var draftLocations: [RemarkLocation] = []
    private var undo: [Draft] = []
    private var redo: [Draft] = []
    var didChangeDraft: (() -> Void)?
    var hasDraft: Bool { draft != Draft() }
    var canUndo: Bool { !undo.isEmpty }
    var canRedo: Bool { !redo.isEmpty }
    var count: Int { annotations.count + draftAnnotations.count }
    var visibleRemarks: [RemarkLocation] {
        return (locations + draftLocations).compactMap { location in
            guard state.shows(location.revision), draft.edits[location.id] != .remove else { return nil }
            if case .text(let text) = draft.edits[location.id] {
                return RemarkLocation(id: location.id, page: location.page, pageNumber: location.pageNumber,
                                      revision: location.revision, kind: location.kind, bounds: location.bounds,
                                      text: text)
            }
            return location
        }
    }

    static func hasMetadata(in document: PDFDocument) -> Bool {
        guard let catalog = document.documentRef?.catalog else { return false }
        var value: CGPDFObjectRef?
        return CGPDFDictionaryGetObject(catalog, key, &value)
    }

    static func prepareSaved(in document: PDFDocument, units: [CGFloat] = [],
                             execution: PrintExecution) -> Result<ReviewRevisions, Error>? {
        guard !document.isLocked, hasMetadata(in: document) else { return nil }
        return Result {
            try execution.checkPreparation()
            let review = try ReviewRevisions(document: document, presentationUnits: units,
                                             checkCancellation: execution.checkPreparation)
            try execution.checkPreparation()
            return review
        }
    }

    var statusSummary: String {
        Self.statusSummary(visible: state.visible, label: revisions.first { $0.id == state.current }?.label)
    }

    static func savedStatusSummary(in document: PDFDocument) -> String? {
        guard let catalog = document.documentRef?.catalog, let bytes = try? catalogBytes(catalog),
              let metadata = try? decodeMetadata(bytes) else { return nil }
        return statusSummary(visible: metadata.visible, label: metadata.revisions.first { $0.id == metadata.current }?.label)
    }

    private static func statusSummary(visible: Bool, label: String?) -> String {
        let remarks = visible ? "Remarks on" : "Remarks off"
        return label.map { remarks + " · " + $0 } ?? remarks
    }

    private static func catalogBytes(_ catalog: CGPDFDictionaryRef) throws -> Data {
        var string: CGPDFStringRef?
        guard CGPDFDictionaryGetString(catalog, key, &string), let string,
              CGPDFStringGetLength(string) <= 2 * 1024 * 1024,
              let text = CGPDFStringCopyTextString(string) as String?, text.utf8.count <= 1024 * 1024 else {
            throw ReviewError.invalid
        }
        return Data(text.utf8)
    }

    private static func decodeMetadata(_ bytes: Data) throws -> Metadata {
        do {
            let metadata = try JSONDecoder().decode(Metadata.self, from: bytes)
            try metadata.validate(pageCount: 100_000)
            return metadata
        } catch {
            throw ReviewError.invalid
        }
    }

    init(document: PDFDocument, requireVerifiedThreads: Bool = false, newWorkspace: UUID? = nil,
         presentationUnits: [CGFloat] = [], checkCancellation: () throws -> Void = {}) throws {
        self.presentationUnits = presentationUnits
        guard let catalog = document.documentRef?.catalog, document.pageCount <= 100_000 else { throw ReviewError.invalid }
        let bytes: Data
        if !Self.hasMetadata(in: document), let workspace = newWorkspace {
            bytes = Data("""
                {"schema_version":2,"workspace":"\(workspace.uuidString.lowercased())","current":1,"visible":true,
                 "filter":"all","revisions":[{"id":1,"label":"Revision 1"}],"remarks":[]}
                """.utf8)
        } else {
            bytes = try Self.catalogBytes(catalog)
        }
        let metadata = try Self.decodeMetadata(bytes)
        let prefix = "dpdf-review:\(metadata.workspace):"
        let byName = Dictionary(uniqueKeysWithValues: metadata.remarks.map { ("\(prefix)\($0.id)", $0) })
        var seen = Set<String>()
        var items: [Managed] = []
        var locations: [RemarkLocation] = []
        var nativeRectangles: [Int: CGRect] = [:]
        var owners: [String: Int] = [:]
        for index in 0..<document.pageCount {
            try checkCancellation()
            guard let page = document.page(at: index) else { continue }
            for (annotationIndex, annotation) in page.annotations.enumerated() {
                if let name = Self.name(of: annotation), name.hasPrefix(prefix) {
                    guard seen.insert(name).inserted else { throw ReviewError.invalid }
                    guard let remark = byName[name], annotation.type == remark.kind.annotationType else { continue }
                    items.append(Managed(annotation: annotation, page: page, revision: remark.revision,
                                         id: remark.id, isRoot: true, sourceIndex: annotationIndex))
                    locations.append(RemarkLocation(id: remark.id, page: page, pageNumber: index + 1, revision: remark.revision,
                                                    kind: remark.kind.annotationType, bounds: annotation.bounds,
                                                    text: annotation.contents ?? remark.text))
                    owners[name] = remark.revision
                }
            }
        }
        do {
            let threads = try ReviewAnnotationGraph.owned(in: document, checkCancellation: checkCancellation) {
                owners[$0] != nil
            }
            let roots = Set(items.map { ObjectIdentifier($0.annotation) })
            for item in threads {
                if let remark = byName[item.owner], roots.contains(ObjectIdentifier(item.annotation)) {
                    nativeRectangles[remark.id] = item.rectangle
                } else if let remark = byName[item.owner] {
                    items.append(Managed(annotation: item.annotation, page: item.page, revision: remark.revision,
                                         id: remark.id, isRoot: false, sourceIndex: item.index))
                }
            }
        } catch {
            if requireVerifiedThreads { throw error }
        }
        originalRevisions = metadata.revisions
        state = ReviewState(current: metadata.current, visible: metadata.visible, filter: metadata.filter)
        annotations = items
        self.locations = locations
        self.nativeRectangles = nativeRectangles
        sourceMetadata = bytes
        workspacePrefix = prefix
        originalRemarkIDs = Set(metadata.remarks.map(\.id))
        sourceRemarkIDs = originalRemarkIDs.union(seen.compactMap { Int($0.dropFirst(prefix.count)) })
    }

    private static func name(of annotation: PDFAnnotation) -> String? {
        annotation.value(forAnnotationKey: nameKey) as? String
    }

    func addRevision(label: String, to view: PDFView) throws {
        guard let document = view.document, !document.isLocked, document.allowsCommenting else {
            throw PDFMarkError.restricted
        }
        let next = (revisions.map(\.id).max() ?? 0) + 1
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        let labels = Set(revisions.map(\.label))
        var name = trimmed
        if name.isEmpty {
            var number = labels.count + 1
            while labels.contains("Revision \(number)") { number += 1 }
            name = "Revision \(number)"
        }
        guard revisions.count < 64, next <= 1_000_000, name.utf8.count <= 128,
              !labels.contains(name) else { throw ReviewError.invalidRevision }
        var updated = draft
        updated.revisions.append(Revision(id: next, label: name))
        var state = state
        state.current = next
        try commit(updated, state: state, to: view)
    }

    func addRemark(kind: Kind, text: String, rectangle: CGRect, on page: PDFPage, to view: PDFView) throws {
        guard let document = view.document, !document.isLocked,
              document.allowsCommenting else { throw PDFMarkError.restricted }
        let pageIndex = document.index(for: page)
        let identifiers = originalRemarkIDs.union(draft.placements.map(\.remark.id))
        var next = (identifiers.max() ?? 0) + 1
        while sourceRemarkIDs.contains(next) { next += 1 }
        let crop = page.bounds(for: .cropBox)
        let rect = rectangle.standardized.intersection(crop)
        guard (0..<document.pageCount).contains(pageIndex), (1...1_000_000).contains(next),
              identifiers.count < 1000, !rect.isEmpty, text.utf8.count <= 4096,
              kind != .note || !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ReviewError.invalidRemark
        }
        let geometry = ReviewGeometry(rectangle: rect, on: page)
        let bounds = Metadata.Bounds(x: geometry.normalized.minX, y: geometry.normalized.minY,
                                     width: geometry.normalized.width, height: geometry.normalized.height)
        let remark = Metadata.Remark(id: next, page: pageIndex, revision: state.current, kind: kind,
                                     bounds: bounds, text: text)
        var updated = draft
        let unit = presentationUnit(on: pageIndex)
        updated.placements.append(Placement(remark: remark, rectangle: rect.applying(.init(scaleX: 1 / unit, y: 1 / unit))))
        try commit(updated, state: state, to: view)
    }

    func editRemark(_ location: RemarkLocation, replacingText text: String?, in view: PDFView) throws {
        guard let document = view.document, !document.isLocked, document.allowsCommenting else {
            throw PDFMarkError.restricted
        }
        guard visibleRemarks.contains(where: { $0.id == location.id }) else { throw ReviewError.invalidRemark }
        if let text {
            guard text.utf8.count <= 4096 else { throw ReviewError.invalidRemark }
            if text == location.text { return }
        }
        var updated = draft
        if let index = updated.placements.firstIndex(where: { $0.remark.id == location.id }) {
            if let text {
                updated.placements[index].remark.text = text
            } else {
                updated.placements.remove(at: index)
            }
        } else if let text {
            updated.edits[location.id] = locations.first(where: { $0.id == location.id })?.text == text
                ? nil : .text(text)
        } else {
            updated.edits[location.id] = .remove
        }
        try commit(updated, state: state, to: view)
    }

    private func commit(_ updated: Draft, state: ReviewState, to view: PDFView) throws {
        let previous = draft
        try replaceDraft(updated, state: state, in: view)
        undo.append(previous)
        if undo.count > 50 { undo.removeFirst() }
        redo.removeAll()
        didChangeDraft?()
    }

    func stepDraft(undoing: Bool, in view: PDFView) throws {
        guard let next = undoing ? undo.last : redo.last else { return }
        let previous = draft
        try replaceDraft(next, state: compatibleState(for: next), in: view)
        if undoing {
            undo.removeLast()
            redo.append(previous)
        } else {
            redo.removeLast()
            undo.append(previous)
        }
        didChangeDraft?()
    }

    func retireDraft(in view: PDFView) throws {
        let empty = Draft()
        try replaceDraft(empty, state: compatibleState(for: empty), in: view)
        undo.removeAll()
        redo.removeAll()
        didChangeDraft?()
    }

    func checkpoint() throws -> Data? {
        guard hasDraft, let workspace = workspaceID else { return nil }
        return try JSONEncoder().encode(Checkpoint(workspace: workspace, state: state, draft: draft))
    }

    static func restoreCheckpoint(_ data: Data, in view: PDFView, presentationUnits: [CGFloat] = []) throws -> ReviewRevisions {
        let saved = try JSONDecoder().decode(Checkpoint.self, from: data)
        guard let document = view.document, saved.draft != Draft(), !document.isLocked,
              document.allowsCommenting else { throw DraftRecoveryError.invalid }
        let review = try ReviewRevisions(document: document, newWorkspace: saved.workspace, presentationUnits: presentationUnits)
        let rootIDs = Set(review.locations.map(\.id))
        guard review.workspaceID == saved.workspace, Set(saved.draft.edits.keys).isSubset(of: rootIDs),
              saved.draft.placements.allSatisfy({ placement in
                  guard !review.sourceRemarkIDs.contains(placement.remark.id),
                        let page = document.page(at: placement.remark.page) else { return false }
                  let rect = review.presentationRectangle(for: placement)
                  guard !rect.isEmpty, [rect.minX, rect.minY, rect.maxX, rect.maxY].allSatisfy(\.isFinite),
                        page.bounds(for: .cropBox).contains(rect) else { return false }
                  let normalized = ReviewGeometry(rectangle: rect, on: page).normalized
                  let bounds = placement.remark.bounds
                  return abs(bounds.x - normalized.minX) < 0.00001 && abs(bounds.y - normalized.minY) < 0.00001
                      && abs(bounds.width - normalized.width) < 0.00001
                      && abs(bounds.height - normalized.height) < 0.00001
              }) else { throw DraftRecoveryError.invalid }
        try review.replaceDraft(saved.draft, state: saved.state, in: view)
        return review
    }

    private func compatibleState(for draft: Draft) -> ReviewState {
        var adjusted = state
        let revisions = originalRevisions + draft.revisions
        let ids = Set(revisions.map(\.id))
        if !ids.contains(adjusted.current) { adjusted.current = revisions.last?.id ?? 1 }
        if case .selected(let selected) = adjusted.filter {
            let kept = selected.filter { ids.contains($0) }
            adjusted.filter = kept.isEmpty && !selected.isEmpty ? .all : .selected(kept)
        }
        return adjusted
    }

    private func replaceDraft(_ next: Draft, state: ReviewState, in view: PDFView) throws {
        guard let document = view.document else { throw ReviewError.outputUnavailable }
        _ = try metadata(with: state, draft: next, pageCount: document.pageCount)
        let newAnnotations = try prepareAnnotations(for: next, in: document)
        var changed = Set<PDFPage>()
        for item in draftAnnotations {
            item.page.removeAnnotation(item.annotation)
            changed.insert(item.page)
        }
        for item in newAnnotations {
            item.page.addAnnotation(item.annotation)
            changed.insert(item.page)
        }
        let originals = Dictionary(uniqueKeysWithValues: locations.map { ($0.id, $0.text) })
        for item in annotations where item.isRoot && next.edits[item.id] != draft.edits[item.id] {
            if case .text(let text) = next.edits[item.id] {
                item.annotation.contents = text
            } else {
                item.annotation.contents = originals[item.id]
            }
            changed.insert(item.page)
        }
        draft = next
        draftAnnotations = newAnnotations
        draftLocations = zip(next.placements, newAnnotations).map { placed, item in
            RemarkLocation(id: placed.remark.id, page: item.page, pageNumber: placed.remark.page + 1, revision: item.revision,
                           kind: placed.remark.kind.annotationType, bounds: item.annotation.bounds, text: placed.remark.text)
        }
        apply(state, to: view, checkpointChanges: false)
        for page in changed { view.annotationsChanged(on: page) }
    }

    private func presentationUnit(on index: Int) -> CGFloat {
        presentationUnits.indices.contains(index) ? presentationUnits[index] : 1
    }

    private func presentationRectangle(for placement: Placement) -> CGRect {
        let unit = presentationUnit(on: placement.remark.page)
        return placement.rectangle.applying(.init(scaleX: unit, y: unit))
    }

    private func prepareAnnotations(for draft: Draft, in document: PDFDocument) throws -> [Managed] {
        let labels = Dictionary(uniqueKeysWithValues: (originalRevisions + draft.revisions).map { ($0.id, $0.label) })
        return try draft.placements.map { placement in
            let remark = placement.remark
            guard let page = document.page(at: remark.page), let label = labels[remark.revision] else {
                throw ReviewError.invalid
            }
            let rectangle = presentationRectangle(for: placement)
            let annotation = PDFAnnotation(bounds: rectangle, forType: remark.kind.nativeType, withProperties: nil)
            guard annotation.setValue("\(workspacePrefix)\(remark.id)", forAnnotationKey: Self.nameKey),
                  annotation.setValue(label, forAnnotationKey: PDFAnnotationKey(rawValue: "/Subj")) else {
                throw ReviewError.outputUnavailable
            }
            annotation.contents = remark.text
            annotation.shouldPrint = true
            annotation.color = remark.kind == .underline
                ? NSColor(srgbRed: 0.15, green: 0.35, blue: 0.85, alpha: 1)
                : NSColor(srgbRed: 1, green: 0.8, blue: 0, alpha: remark.kind == .highlight ? 0.35 : 1)
            if remark.kind != .note {
                annotation.quadrilateralPoints = ReviewGeometry(rectangle: rectangle, on: page).quad
            }
            return Managed(annotation: annotation, page: page, revision: remark.revision, id: remark.id,
                           isRoot: true, sourceIndex: nil)
        }
    }

    func apply(_ state: ReviewState, to view: PDFView, checkpointChanges: Bool = true) {
        let changedState = self.state != state
        self.state = state
        var changed = Set<PDFPage>()
        for item in annotations + draftAnnotations {
            let flags = (item.annotation.value(forAnnotationKey: Self.flagsKey) as? NSNumber)?.intValue ?? 0
            let visible = state.shows(item.revision) && draft.edits[item.id] != .remove
            let result = visible ? flags & ~(2 | 32) : flags | 2 | 32
            if result != flags, item.annotation.setValue(result, forAnnotationKey: Self.flagsKey) {
                changed.insert(item.page)
            }
        }
        for page in changed { view.annotationsChanged(on: page) }
        if checkpointChanges, changedState, hasDraft { didChangeDraft?() }
    }

    @discardableResult
    static func prepareForPrint(_ document: PDFDocument, state: ReviewState?, useSavedState: Bool = false,
                                checkCancellation: () throws -> Void = {}) throws -> Bool {
        let state = printState(in: document, state: state, useSavedState: useSavedState,
                               checkCancellation: checkCancellation)
        try checkCancellation()
        guard let state else { return false }
        let review = try ReviewRevisions(document: document, requireVerifiedThreads: true,
                                         checkCancellation: checkCancellation)
        try setPrintVisibility(of: review.annotations, state: state, checkCancellation: checkCancellation)
        return true
    }

    static func streamPreservingPrint(_ bytes: Data, document: PDFDocument, state: ReviewState?,
                                      useSavedState: Bool, tool: URL, execution: PrintExecution) throws -> Data {
        let state = printState(in: document, state: state, useSavedState: useSavedState,
                               checkCancellation: execution.checkPreparation)
        try execution.checkPreparation()
        guard let state else { return bytes }
        let review = try ReviewRevisions(document: document, requireVerifiedThreads: true,
                                         checkCancellation: execution.checkPreparation)
        var changes: [Int: ReviewAssembly.PageChanges] = [:]
        for item in review.annotations {
            try execution.checkPreparation()
            let flags = (item.annotation.value(forAnnotationKey: flagsKey) as? NSNumber)?.intValue ?? 0
            let updated = printFlags(flags, visible: state.shows(item.revision))
            if flags != updated {
                guard let index = item.sourceIndex else { throw ReviewError.outputUnavailable }
                changes[document.index(for: item.page), default: .init()].existing[index] = .update(flags: updated, text: nil)
            }
        }
        guard !changes.isEmpty else { return bytes }
        return try ReviewAssembly.export(bytes, pageCount: document.pageCount, changes: changes, catalog: .keep,
                                         tool: tool, execution: execution).data
    }

    private static func printState(in document: PDFDocument, state: ReviewState?, useSavedState: Bool,
                                   checkCancellation: () throws -> Void) -> ReviewState? {
        state ?? (useSavedState ? try? ReviewRevisions(document: document, checkCancellation: checkCancellation).state : nil)
    }

    private static func setPrintVisibility(of annotations: [Managed], state: ReviewState,
                                           checkCancellation: () throws -> Void = {}) throws {
        for item in annotations {
            try checkCancellation()
            let flags = (item.annotation.value(forAnnotationKey: flagsKey) as? NSNumber)?.intValue ?? 0
            let updated = printFlags(flags, visible: state.shows(item.revision))
            guard flags == updated || item.annotation.setValue(updated, forAnnotationKey: flagsKey) else {
                throw ReviewError.verificationFailed(.visibility)
            }
        }
    }

    private static func printFlags(_ flags: Int, visible: Bool) -> Int {
        visible ? (flags & ~(2 | 32)) | 4 : (flags & ~4) | 2 | 32
    }

    static func writeCopy(of source: OpenedPDF, with state: ReviewState, to destination: URL,
                          protecting additional: [PDFSource], including authoring: ReviewRevisions? = nil,
                          marks: [PlacedPDFMark] = [], allowUnencryptedOutput: Bool = false) throws {
        try stageCopy(of: source, with: state, to: destination, protecting: additional,
                      workspace: authoring?.workspaceID, draft: authoring?.draft ?? Draft(),
                      marks: marks, tool: exportTool(for: source, marks: marks),
                      allowUnencryptedOutput: allowUnencryptedOutput).publish(protecting: [])
    }

    func prepareExport(of source: OpenedPDF, with state: ReviewState, clean: Bool, to destination: URL,
                       protecting additional: [PDFSource], marks: [PlacedPDFMark],
                       allowUnencryptedOutput: Bool, execution: PrintExecution) throws -> () throws -> PDFStagedWrite {
        let tool = try Self.exportTool(for: source, marks: marks)
        let workspace = workspaceID
        let draft = self.draft
        let hasSourceReview = Self.hasMetadata(in: source.document)
        return {
            if clean {
                return try Self.stageCleanCopy(of: source, to: destination, protecting: additional,
                                               hasSourceReview: hasSourceReview, marks: marks, tool: tool,
                                               allowUnencryptedOutput: allowUnencryptedOutput, execution: execution)
            }
            return try Self.stageCopy(of: source, with: state, to: destination, protecting: additional,
                                      workspace: workspace, draft: draft,
                                      marks: marks, tool: tool, allowUnencryptedOutput: allowUnencryptedOutput, execution: execution)
        }
    }

    private static func stageCopy(of source: OpenedPDF, with state: ReviewState, to destination: URL,
                                  protecting additional: [PDFSource], workspace: UUID?, draft: Draft,
                                  marks: [PlacedPDFMark], tool: URL?, allowUnencryptedOutput: Bool,
                                  execution: PrintExecution? = nil) throws -> PDFStagedWrite {
        try execution?.checkPreparation()
        let protected = [source.source] + additional
        try PDFSource.check(destination, against: protected)
        let snapshot = try source.editingSnapshot(allowReviewMetadata: true, allowEncrypted: allowUnencryptedOutput,
                                                  requiresAssembly: false, execution: execution)
        let document = snapshot.document
        guard document.allowsCommenting else { throw PDFMarkError.restricted }
        let inserting = !hasMetadata(in: document)
        let review = try ReviewRevisions(document: document, requireVerifiedThreads: true,
                                         newWorkspace: workspace) { try execution?.checkPreparation() }
        if let workspace, review.workspaceID != workspace { throw ReviewError.invalid }
        let removed = review.annotations.filter { draft.edits[$0.id] == .remove }
        let retained = review.annotations.filter { draft.edits[$0.id] != .remove }
        let labels = Dictionary(uniqueKeysWithValues: (review.originalRevisions + draft.revisions).map { ($0.id, $0.label) })
        let additions: [ReviewAssembly.ModelRemark] = try draft.placements.map { placement in
            let remark = placement.remark
            guard let page = document.page(at: remark.page), let label = labels[remark.revision] else {
                throw ReviewError.invalid
            }
            let bounds = review.presentationRectangle(for: placement)
            let quad = remark.kind == .note ? [] : ReviewGeometry(rectangle: bounds, on: page).quad.map(\.pointValue)
            return .init(page: remark.page, remark: .init(
                kind: remark.kind.annotationType, name: "\(review.workspacePrefix)\(remark.id)",
                text: remark.text, subject: label, flags: printFlags(0, visible: state.shows(remark.revision)),
                bounds: bounds, quad: quad))
        }
        let metadata = try review.metadata(with: state, draft: draft, pageCount: document.pageCount, reconcile: true)
        let output: Data
        let identifiers: [Int: Set<String>]
        if let tool {
            var changes: [Int: ReviewAssembly.PageChanges] = [:]
            for item in review.annotations {
                guard let index = item.sourceIndex else { throw ReviewError.outputUnavailable }
                let page = document.index(for: item.page)
                guard changes[page]?.existing[index] == nil else { throw ReviewError.outputUnavailable }
                let flags = (item.annotation.value(forAnnotationKey: flagsKey) as? NSNumber)?.intValue ?? 0
                let text: String?
                if item.isRoot, case .text(let edited) = draft.edits[item.id] { text = edited } else { text = nil }
                changes[page, default: .init()].existing[index] = draft.edits[item.id] == .remove
                    ? .remove : .update(flags: printFlags(flags, visible: state.shows(item.revision)), text: text)
            }
            for item in additions {
                changes[item.page, default: .init()].additions.append(item.remark)
            }
            (output, identifiers) = try assembleExport(snapshot.bytes, document: document, changes: changes,
                                                       metadata: metadata, marks: marks, tool: tool, execution: execution)
        } else {
            try requireNoSavedStamps(in: document)
            remove(removed.map { ($0.page, $0.annotation) })
            for item in retained where item.isRoot {
                if case .text(let text) = draft.edits[item.id] { item.annotation.contents = text }
            }
            identifiers = [:]
            try setPrintVisibility(of: retained, state: state)
            guard let serialized = document.dataRepresentation() else { throw ReviewError.verificationFailed(.document) }
            output = try ReviewCatalog.replacingMetadata(in: serialized, with: metadata, inserting: inserting,
                                                        adding: additions, pageCount: document.pageCount)
        }
        guard let reopened = PDFDocument(data: output), reopened.pageCount == document.pageCount else {
            throw ReviewError.verificationFailed(.document)
        }
        let check = try ReviewRevisions(document: reopened, requireVerifiedThreads: true) { try execution?.checkPreparation() }
        guard check.state == state, check.revisions == review.originalRevisions + draft.revisions else {
            throw ReviewError.verificationFailed(.catalog)
        }
        let expected = try decodeMetadata(metadata).remarks
        let actual = Dictionary(uniqueKeysWithValues: check.locations.map { ($0.id, $0) })
        guard actual.count == expected.count else {
            throw ReviewError.remarkCount(expected: expected.count, actual: actual.count)
        }
        for remark in expected {
            guard let location = actual[remark.id], location.pageNumber == remark.page + 1,
                  location.kind == remark.kind.annotationType, location.revision == remark.revision
            else { throw ReviewError.verificationFailed(.remarkIdentity) }
            guard location.text == remark.text else { throw ReviewError.verificationFailed(.remarkText) }
        }
        let expectedThreads = retained.lazy.filter { !$0.isRoot }.count
        let actualThreads = check.annotations.lazy.filter { !$0.isRoot }.count
        guard actualThreads == expectedThreads else {
            throw ReviewError.threadCount(expected: expectedThreads, actual: actualThreads)
        }
        guard check.annotations.allSatisfy({ item in
            let flags = (item.annotation.value(forAnnotationKey: flagsKey) as? NSNumber)?.intValue ?? 0
            return flags & (2 | 4 | 32) == (state.shows(item.revision) ? 4 : 34)
        }) else { throw ReviewError.verificationFailed(.visibility) }
        try PDFMark.verify(identifiers, in: reopened)
        try execution?.checkPreparation()
        return try PDFSource.stage(output, to: destination, protecting: protected)
    }

    enum ExportMode: String {
        case visible, current, clean
    }

    static func inspect(_ document: PDFDocument) throws -> Data? {
        guard !document.isLocked else { throw PDFError.invalidDocument }
        guard hasMetadata(in: document) else { return nil }
        let review = try ReviewRevisions(document: document, requireVerifiedThreads: true)
        return try review.metadata(with: review.state, draft: Draft(), pageCount: document.pageCount, reconcile: true)
    }

    static func export(_ source: OpenedPDF, recipe: URL, mode: ExportMode, to destination: URL, tool: URL) throws -> Int {
        let handle = try FileHandle(forReadingFrom: recipe)
        defer { try? handle.close() }
        let protected = [source.source, try PDFSource(url: recipe, descriptor: handle.fileDescriptor)]
        try PDFSource.check(destination, against: protected)
        let limit = 1024 * 1024
        guard let bytes = try handle.read(upToCount: limit + 1), bytes.count <= limit else { throw ReviewError.invalid }
        var model = try decodeMetadata(bytes)
        guard let fields = try JSONSerialization.jsonObject(with: bytes) as? [String: Any],
              Set(fields.keys).isSubset(of: ["schema_version", "workspace", "revisions", "current", "visible", "filter", "remarks"]),
              let revisions = fields["revisions"] as? [[String: Any]],
              revisions.allSatisfy({ Set($0.keys).isSubset(of: ["id", "label"]) }),
              let remarks = fields["remarks"] as? [[String: Any]],
              remarks.allSatisfy({
                  guard let bounds = $0["bounds"] as? [String: Any] else { return false }
                  return Set($0.keys).isSubset(of: ["id", "page", "revision", "kind", "bounds", "text"])
                      && Set(bounds.keys).isSubset(of: ["x", "y", "width", "height"])
              }) else { throw ReviewError.invalid }

        let snapshot = try source.editingSnapshot(allowReviewMetadata: true, requiresAssembly: false)
        let document = snapshot.document
        try model.validate(pageCount: document.pageCount)
        if hasMetadata(in: document) {
            guard let catalog = document.documentRef?.catalog else { throw ReviewError.invalid }
            let original = try decodeMetadata(catalogBytes(catalog))
            guard original.workspace == model.workspace else { throw ReviewError.workspaceMismatch }
        }
        if mode == .visible {
            model.visible = true
            model.filter = .all
        }
        let state = ReviewState(current: model.current, visible: model.visible, filter: model.filter)
        let prefix = "dpdf-review:" + model.workspace + ":"
        let labels = Dictionary(uniqueKeysWithValues: model.revisions.map { ($0.id, $0.label) })
        let placements: [ReviewAssembly.ModelRemark] = mode == .clean ? [] : try model.remarks.map { remark in
            guard let page = document.page(at: remark.page), let label = labels[remark.revision] else {
                throw ReviewError.invalidRemark
            }
            let view = CGRect(x: remark.bounds.x, y: 1 - remark.bounds.y - remark.bounds.height,
                              width: remark.bounds.width, height: remark.bounds.height)
            let unit = CGRect(x: 0, y: 0, width: 1, height: 1)
            guard let raw = page.pageRef else { throw ReviewError.invalidRemark }
            let transform = raw.getDrawingTransform(.cropBox, rect: unit, rotate: 0, preserveAspectRatio: false).inverted()
            let rectangle = view.intersection(unit).applying(transform)
            guard !rectangle.isEmpty, !rectangle.isInfinite else { throw ReviewError.invalidRemark }
            return .init(page: remark.page, remark: .init(
                kind: remark.kind.annotationType, name: prefix + String(remark.id), text: remark.text,
                subject: label, flags: printFlags(0, visible: state.shows(remark.revision)), bounds: rectangle,
                quad: ReviewGeometry(rectangle: rectangle, on: page).quad.map(\.pointValue)))
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let metadata = mode == .clean ? nil : try encoder.encode(model)
        guard (metadata?.count ?? 0) <= limit else { throw ReviewError.invalid }
        let updated = try ReviewAssembly.export(snapshot.bytes, pageCount: document.pageCount, changes: [:],
                                                catalog: .replaceReview(metadata),
                                                model: .init(prefix: prefix, remarks: placements), tool: tool).data
        guard let result = PDFDocument(data: updated), result.pageCount == document.pageCount else {
            throw ReviewError.verificationFailed(.document)
        }
        if let metadata {
            guard let catalog = result.documentRef?.catalog, try catalogBytes(catalog) == metadata else {
                throw ReviewError.verificationFailed(.catalog)
            }
            let reopened = try ReviewRevisions(document: result, requireVerifiedThreads: true)
            let expected = Dictionary(uniqueKeysWithValues: model.remarks.map { ($0.id, $0) })
            guard reopened.locations.count == expected.count,
                  reopened.locations.allSatisfy({ location in
                      guard let remark = expected[location.id] else { return false }
                      return location.pageNumber == remark.page + 1 && location.revision == remark.revision
                          && location.kind == remark.kind.annotationType && location.text == remark.text
                  }),
                  reopened.annotations.allSatisfy({ item in
                      let flags = (item.annotation.value(forAnnotationKey: flagsKey) as? NSNumber)?.intValue ?? 0
                      return flags & (2 | 4 | 32) == printFlags(0, visible: state.shows(item.revision))
                  }) else { throw ReviewError.verificationFailed(.remarks) }
        } else {
            guard !hasMetadata(in: result),
                  try ReviewAnnotationGraph.owned(in: result, matching: { $0.hasPrefix(prefix) }).isEmpty else {
                throw ReviewError.verificationFailed(.ownership)
            }
        }
        try PDFSource.write(updated, to: destination, protecting: protected)
        return result.pageCount
    }

    static func writeCleanCopy(of source: OpenedPDF, to destination: URL,
                               protecting additional: [PDFSource], marks: [PlacedPDFMark] = [],
                               allowUnencryptedOutput: Bool = false) throws {
        try stageCleanCopy(of: source, to: destination, protecting: additional,
                           hasSourceReview: hasMetadata(in: source.document), marks: marks,
                           tool: exportTool(for: source, marks: marks),
                           allowUnencryptedOutput: allowUnencryptedOutput).publish(protecting: [])
    }

    private static func stageCleanCopy(of source: OpenedPDF, to destination: URL,
                                      protecting additional: [PDFSource], hasSourceReview: Bool, marks: [PlacedPDFMark],
                                      tool: URL?, allowUnencryptedOutput: Bool,
                                      execution: PrintExecution? = nil) throws -> PDFStagedWrite {
        try execution?.checkPreparation()
        guard hasSourceReview else {
            if marks.isEmpty {
                return try source.stageCopy(to: destination, protecting: additional)
            }
            return try PDFMark.stage(marks, from: source, to: destination, protecting: additional,
                                     allowUnencryptedOutput: allowUnencryptedOutput, preservingStreamsWith: tool, execution: execution)
        }
        let protected = [source.source] + additional
        try PDFSource.check(destination, against: protected)
        let snapshot = try source.editingSnapshot(allowReviewMetadata: true, allowEncrypted: allowUnencryptedOutput,
                                                  requiresAssembly: false, execution: execution)
        let document = snapshot.document
        guard document.allowsCommenting else { throw PDFMarkError.restricted }
        let checkCancellation: () throws -> Void = { try execution?.checkPreparation() }
        let review = try ReviewRevisions(document: document, checkCancellation: checkCancellation)
        let owned = try ReviewAnnotationGraph.owned(in: document, checkCancellation: checkCancellation) {
            $0.hasPrefix(review.workspacePrefix)
        }
        let removed = Set(owned.map { ObjectIdentifier($0.annotation) })
        let expected = (0..<document.pageCount).map { index in
            (document.page(at: index)?.annotations ?? []).filter { !removed.contains(ObjectIdentifier($0)) }
                .map(AnnotationSignature.init)
        }
        let output: Data
        let identifiers: [Int: Set<String>]
        if let tool {
            var changes: [Int: ReviewAssembly.PageChanges] = [:]
            for item in owned {
                changes[document.index(for: item.page), default: .init()].existing[item.index] = .remove
            }
            (output, identifiers) = try assembleExport(snapshot.bytes, document: document, changes: changes,
                                                       metadata: nil, marks: marks, tool: tool, execution: execution)
        } else {
            try requireNoSavedStamps(in: document)
            remove(owned.map { ($0.page, $0.annotation) })
            identifiers = [:]
            guard let serialized = document.dataRepresentation() else { throw ReviewError.outputUnavailable }
            output = try ReviewCatalog.removingMetadata(in: serialized)
        }
        guard let reopened = PDFDocument(data: output), reopened.pageCount == document.pageCount,
              !hasMetadata(in: reopened),
              (0..<reopened.pageCount).map({
                  let names = identifiers[$0] ?? []
                  return annotationSignatures(on: reopened.page(at: $0)).filter { !names.contains($0.name ?? "") }
              }) == expected,
              try ReviewAnnotationGraph.owned(in: reopened, checkCancellation: checkCancellation,
                                              matching: { $0.hasPrefix(review.workspacePrefix) }).isEmpty else {
            throw ReviewError.outputUnavailable
        }
        try PDFMark.verify(identifiers, in: reopened)
        try execution?.checkPreparation()
        return try PDFSource.stage(output, to: destination, protecting: protected)
    }

    private static func exportTool(for source: OpenedPDF, marks: [PlacedPDFMark]) throws -> URL? {
        if let tool = source.assemblyTool, FileManager.default.isExecutableFile(atPath: tool.path) { return tool }
        // PDFKit serialization can rewrite the original page streams.
        guard marks.isEmpty else { throw ReviewError.streamPreservationUnavailable }
        return nil
    }

    private static func requireNoSavedStamps(in document: PDFDocument) throws {
        for index in 0..<document.pageCount {
            if document.page(at: index)?.annotations.contains(where: { $0.type == "Stamp" }) == true {
                throw ReviewError.streamPreservationUnavailable
            }
        }
    }

    private static func assembleExport(_ bytes: Data, document: PDFDocument, changes: [Int: ReviewAssembly.PageChanges],
                                       metadata: Data?, marks: [PlacedPDFMark], tool: URL,
                                       execution: PrintExecution?) throws -> (Data, [Int: Set<String>]) {
        try ReviewAssembly.export(bytes, pageCount: document.pageCount, changes: changes,
                                  catalog: .replaceReview(metadata), marks: .init(marks: marks, document: document),
                                  tool: tool, execution: execution)
    }

    private struct AnnotationSignature: Equatable {
        let name: String?
        let kind: String?
        let content: String?
        let flags: Int

        init(_ annotation: PDFAnnotation) {
            name = ReviewRevisions.name(of: annotation)
            kind = annotation.type
            content = annotation.contents
            flags = (annotation.value(forAnnotationKey: ReviewRevisions.flagsKey) as? NSNumber)?.intValue ?? 0
        }
    }

    func reconciledPageAssembly(from source: PDFDocument, to assembled: PDFDocument, pageOrder: [Int?]) throws -> Data {
        let result = try ReviewRevisions(document: assembled, requireVerifiedThreads: true)
        guard result.workspacePrefix == workspacePrefix, result.revisions == revisions, result.state == state,
              assembled.pageCount == pageOrder.count else { throw ReviewError.outputUnavailable }
        let original = Dictionary(grouping: annotations) { source.index(for: $0.page) }
        let edited = Dictionary(grouping: result.annotations) { assembled.index(for: $0.page) }
        for (index, previous) in pageOrder.enumerated() {
            let expected = previous.flatMap { original[$0] } ?? []
            let actual = edited[index] ?? []
            guard expected.map({ AnnotationSignature($0.annotation) }) == actual.map({ AnnotationSignature($0.annotation) }),
                  expected.map(\.id) == actual.map(\.id) else { throw ReviewError.outputUnavailable }
        }
        return try result.metadata(with: state, draft: Draft(), pageCount: assembled.pageCount, reconcile: true)
    }

    private static func remove(_ items: [(page: PDFPage, annotation: PDFAnnotation)]) {
        // Removing the note first can leave its popup in PDFKit's saved page.
        for item in items where item.annotation.type == "Popup" { item.page.removeAnnotation(item.annotation) }
        for item in items where item.annotation.type != "Popup" { item.page.removeAnnotation(item.annotation) }
    }

    private static func annotationSignatures(on page: PDFPage?) -> [AnnotationSignature] {
        (page?.annotations ?? []).map(AnnotationSignature.init)
    }

    private var workspaceID: UUID? {
        UUID(uuidString: String(workspacePrefix.dropFirst("dpdf-review:".count).dropLast()))
    }

    private func metadata(with state: ReviewState, draft: Draft, pageCount: Int, reconcile: Bool = false) throws -> Data {
        guard var metadata = try JSONSerialization.jsonObject(with: sourceMetadata) as? [String: Any] else {
            throw ReviewError.invalid
        }
        metadata["current"] = state.current
        metadata["visible"] = state.visible
        if reconcile || !draft.edits.isEmpty {
            guard let remarks = metadata["remarks"] as? [[String: Any]] else { throw ReviewError.invalid }
            let native = Dictionary(uniqueKeysWithValues: locations.map { ($0.id, $0) })
            metadata["remarks"] = try remarks.compactMap { remark -> [String: Any]? in
                guard let id = remark["id"] as? Int else { throw ReviewError.invalid }
                if draft.edits[id] == .remove { return nil }
                var edited = remark
                if reconcile {
                    guard let resolved = native[id] else { return nil }
                    guard let rectangle = nativeRectangles[id] else { throw ReviewError.outputUnavailable }
                    let cropped = rectangle.intersection(resolved.page.bounds(for: .cropBox))
                    guard !cropped.isEmpty else { throw ReviewError.invalidRemark }
                    let bounds = ReviewGeometry(rectangle: cropped, on: resolved.page).normalized
                    edited["page"] = resolved.pageNumber - 1
                    edited["text"] = resolved.text
                    edited["bounds"] = ["x": bounds.minX, "y": bounds.minY, "width": bounds.width, "height": bounds.height]
                }
                if case .text(let text) = draft.edits[id] { edited["text"] = text }
                return edited
            }
        }
        if !draft.revisions.isEmpty {
            try Self.append(draft.revisions, to: "revisions", in: &metadata)
        }
        if !draft.placements.isEmpty {
            try Self.append(draft.placements.map(\.remark), to: "remarks", in: &metadata)
        }
        switch state.filter {
        case .all: metadata["filter"] = "all"
        case .current:
            metadata["filter"] = "current"
            metadata["schema_version"] = 2
        case .selected(let revisions): metadata["filter"] = ["selected": revisions]
        }
        let encoded = try JSONSerialization.data(withJSONObject: metadata, options: [.sortedKeys, .withoutEscapingSlashes])
        guard encoded.count <= 1024 * 1024 else { throw ReviewError.metadataTooLarge }
        let validated = try JSONDecoder().decode(Metadata.self, from: encoded)
        try validated.validate(pageCount: 100_000)
        guard draft.placements.allSatisfy({ (0..<pageCount).contains($0.remark.page) }) else {
            throw ReviewError.invalidRemark
        }
        return encoded
    }

    private static func append<T: Encodable>(_ added: [T], to key: String, in metadata: inout [String: Any]) throws {
        guard let original = metadata[key] as? [[String: Any]],
              let additions = try JSONSerialization.jsonObject(with: JSONEncoder().encode(added)) as? [[String: Any]] else {
            throw ReviewError.invalid
        }
        metadata[key] = original + additions
    }
}

enum ReviewError: LocalizedError {
    enum Verification: String {
        case document = "page structure"
        case catalog = "review catalog"
        case remarks = "review remarks"
        case remarkIdentity = "review remark location, revision, or type"
        case remarkText = "review remark text"
        case visibility = "review visibility"
        case ownership = "annotation ownership"
        case pageStreams = "original page streams"
    }

    case invalid
    case metadataTooLarge
    case outputUnavailable
    case verificationFailed(Verification)
    case remarkCount(expected: Int, actual: Int)
    case threadCount(expected: Int, actual: Int)
    case streamPreservationUnavailable
    case invalidRevision
    case invalidRemark
    case workspaceMismatch

    var errorDescription: String? {
        switch self {
        case .invalid: return "This PDF contains invalid or unsupported dPDF review metadata."
        case .metadataTooLarge: return "Review metadata is limited to 1 MiB. Shorten or remove a remark and try again."
        case .outputUnavailable: return "dPDF could not verify the review copy."
        case .verificationFailed(let step): return "dPDF could not verify the \(step.rawValue) in the review copy."
        case .remarkCount(let expected, let actual):
            return "The review copy contains \(actual) remarks. dPDF expected \(expected)."
        case .threadCount(let expected, let actual):
            return "The review copy contains \(actual) replies or popups. dPDF expected \(expected)."
        case .streamPreservationUnavailable:
            return "Install qpdf to export a review copy with signatures or stamps while preserving the original page content."
        case .invalidRevision: return "Choose a unique revision label up to 128 bytes. A review can contain 64 revisions."
        case .invalidRemark: return "Place the remark inside the page. Notes require text, and remarks are limited to 4,096 bytes."
        case .workspaceMismatch: return "Review workspace differs from the saved document. Inspect its saved review first."
        }
    }
}
