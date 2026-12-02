import PDFKit

// PDFKit exposes popup annotations but does not expose every /IRT link.
// Resolve ownership from Core Graphics' native PDF dictionaries before editing.
enum ReviewAnnotationGraph {
    struct Owned {
        let page: PDFPage
        let annotation: PDFAnnotation
        let owner: String
        let rectangle: CGRect
        let index: Int
    }

    private struct PageNodes {
        let page: PDFPage
        let nodes: [CGPDFDictionaryRef]
    }

    static func owned(in document: PDFDocument, checkCancellation: () throws -> Void = {},
                      matching isOwner: (String) -> Bool) throws -> [Owned] {
        var roots: [(CGPDFDictionaryRef, String)] = []
        var children: [CGPDFDictionaryRef: [CGPDFDictionaryRef]] = [:]
        var pages: [PageNodes] = []
        var names = Set<String>()
        for index in 0..<document.pageCount {
            try checkCancellation()
            guard let page = document.page(at: index), let dictionary = page.pageRef?.dictionary else {
                throw ReviewError.verificationFailed(.ownership)
            }
            var entries: CGPDFArrayRef?
            guard CGPDFDictionaryGetArray(dictionary, "Annots", &entries), let entries else { continue }
            var nodes: [CGPDFDictionaryRef] = []
            for item in 0..<CGPDFArrayGetCount(entries) {
                var node: CGPDFDictionaryRef?
                guard CGPDFArrayGetDictionary(entries, item, &node), let node else {
                    throw ReviewError.verificationFailed(.ownership)
                }
                nodes.append(node)
                if let name = string(in: node, key: "NM"), isOwner(name) {
                    guard names.insert(name).inserted else { throw ReviewError.invalid }
                    roots.append((node, name))
                }
                for key in ["Parent", "IRT"] {
                    var parent: CGPDFDictionaryRef?
                    if CGPDFDictionaryGetDictionary(node, key, &parent), let parent {
                        children[parent, default: []].append(node)
                    }
                }
                var popup: CGPDFDictionaryRef?
                if CGPDFDictionaryGetDictionary(node, "Popup", &popup), let popup {
                    children[node, default: []].append(popup)
                }
            }
            pages.append(PageNodes(page: page, nodes: nodes))
        }

        var owned: [CGPDFDictionaryRef: String] = [:]
        var queue = roots
        while let (node, owner) = queue.popLast() {
            try checkCancellation()
            if let prior = owned[node] {
                guard prior == owner else { throw ReviewError.invalid }
                continue
            }
            owned[node] = owner
            guard owned.count <= 10_000 else { throw ReviewError.verificationFailed(.ownership) }
            queue.append(contentsOf: (children[node] ?? []).map { ($0, owner) })
        }
        let nameKey = PDFAnnotationKey(rawValue: "/NM")
        var result: [Owned] = []
        for record in pages where record.nodes.contains(where: { owned[$0] != nil }) {
            try checkCancellation()
            let native = record.page.annotations
            guard native.count == record.nodes.count else { throw ReviewError.verificationFailed(.ownership) }
            for (index, pair) in zip(record.nodes, native).enumerated() {
                let (node, annotation) = pair
                var subtype: UnsafePointer<CChar>?
                guard CGPDFDictionaryGetName(node, "Subtype", &subtype), let subtype,
                      annotation.type == String(cString: subtype),
                      (annotation.value(forAnnotationKey: nameKey) as? String) == string(in: node, key: "NM"),
                      let rectangle = rectangle(in: node),
                      matchesBounds(annotation, in: rectangle, contents: string(in: node, key: "Contents"))
                else { throw ReviewError.verificationFailed(.ownership) }
                if let owner = owned[node] {
                    result.append(Owned(page: record.page, annotation: annotation, owner: owner, rectangle: rectangle, index: index))
                }
            }
        }
        return result
    }

    private static func string(in dictionary: CGPDFDictionaryRef, key: String) -> String? {
        var value: CGPDFStringRef?
        guard CGPDFDictionaryGetString(dictionary, key, &value), let value else { return nil }
        return CGPDFStringCopyTextString(value) as String?
    }

    private static func rectangle(in node: CGPDFDictionaryRef) -> CGRect? {
        var rect: CGPDFArrayRef?
        guard CGPDFDictionaryGetArray(node, "Rect", &rect), let rect, CGPDFArrayGetCount(rect) == 4 else {
            return nil
        }
        var values = [CGPDFReal](repeating: 0, count: 4)
        for index in values.indices {
            if !CGPDFArrayGetNumber(rect, index, &values[index]) || !values[index].isFinite { return nil }
        }
        return CGRect(x: values[0], y: values[1], width: values[2] - values[0], height: values[3] - values[1]).standardized
    }

    private static func matchesBounds(_ annotation: PDFAnnotation, in rect: CGRect, contents: String?) -> Bool {
        let bounds = annotation.bounds
        if annotation.type == "Text" {
            // PDFKit draws note icons at its own size, anchored at the upper left.
            return abs(rect.minX - bounds.minX) < 0.01 && abs(rect.maxY - bounds.maxY) < 0.01
                && annotation.contents == contents
        }
        let expected = [rect.minX, rect.minY, rect.maxX, rect.maxY]
        return zip(expected, [bounds.minX, bounds.minY, bounds.maxX, bounds.maxY]).allSatisfy {
            abs($0.0 - $0.1) < 0.01
        }
    }
}
