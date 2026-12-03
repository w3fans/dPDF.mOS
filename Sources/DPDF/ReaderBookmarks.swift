import PDFKit

final class ReaderBookmark: NSObject {
    let label: String
    let destination: PDFDestination?
    let pageNumber: Int?
    let children: [ReaderBookmark]
    let destinationCount: Int

    private init(label: String, destination: PDFDestination?, pageNumber: Int?, children: [ReaderBookmark]) {
        self.label = label
        self.destination = destination
        self.pageNumber = pageNumber
        self.children = children
        destinationCount = children.reduce(pageNumber == nil ? 0 : 1) { $0 + $1.destinationCount }
    }

    static func roots(in document: PDFDocument) -> [ReaderBookmark] {
        guard let root = document.outlineRoot else { return [] }
        var pending: [(PDFOutline, Bool)] = [(root, false)]
        var descendants: [ObjectIdentifier: [PDFOutline]] = [:]
        var bookmarks: [ObjectIdentifier: ReaderBookmark] = [:]
        while let (outline, visited) = pending.popLast() {
            let id = ObjectIdentifier(outline)
            if !visited {
                guard descendants[id] == nil else { continue }
                let children = (0..<outline.numberOfChildren).compactMap(outline.child(at:))
                descendants[id] = children
                pending.append((outline, true))
                pending.append(contentsOf: children.reversed().map { ($0, false) })
                continue
            }
            let children = (descendants[id] ?? []).compactMap { bookmarks[ObjectIdentifier($0)] }
            if outline === root { return children }
            let candidate = outline.destination ?? (outline.action as? PDFActionGoTo)?.destination
            let pageNumber = candidate?.page.flatMap { page -> Int? in
                guard page.document === document else { return nil }
                let index = document.index(for: page)
                return (0..<document.pageCount).contains(index) ? index + 1 : nil
            }
            // Keep a heading with navigable descendants even when it has no destination of its own.
            guard pageNumber != nil || !children.isEmpty else { continue }
            bookmarks[id] = ReaderBookmark(label: outline.label ?? "",
                                           destination: pageNumber == nil ? nil : candidate,
                                           pageNumber: pageNumber, children: children)
        }
        return []
    }
}
