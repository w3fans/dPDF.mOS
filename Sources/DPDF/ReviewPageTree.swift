import Foundation

// Only structural objects in PDFKit's classic output are scanned. The parser
// skips compound values so keys inside a string, array, or nested dictionary
// cannot be mistaken for page-tree fields.
struct ReviewPageTree {
    struct Reference: Hashable {
        let object: Int
        let generation: Int

        var encoded: String { "\(object) \(generation) R" }
    }

    struct Page {
        let reference: Reference
        let annotations: Range<Int>?
        let close: Int
    }

    let data: Data
    let objects: [Reference: Range<Int>]

    func pages(root: Reference, count: Int) throws -> [Page] {
        let catalog = try dictionary(root)
        guard let tree = catalog.fields["/Pages"] else { throw ReviewError.verificationFailed(.document) }
        var pending = [try reference(in: tree)]
        var visited = Set<Reference>()
        var pages: [Page] = []
        while let node = pending.popLast() {
            guard visited.insert(node).inserted else { throw ReviewError.verificationFailed(.document) }
            let dictionary = try dictionary(node)
            guard let type = dictionary.fields["/Type"] else { throw ReviewError.verificationFailed(.document) }
            switch text(type) {
            case "/Page":
                pages.append(Page(reference: node, annotations: dictionary.fields["/Annots"], close: dictionary.close))
                guard pages.count <= count else { throw ReviewError.verificationFailed(.document) }
            case "/Pages":
                guard let kids = dictionary.fields["/Kids"] else { throw ReviewError.verificationFailed(.document) }
                var array = Scanner(data: data, range: try arrayValue(kids))
                guard try array.nextText() == "[" else { throw ReviewError.verificationFailed(.document) }
                var references: [Reference] = []
                while let first = try array.nextText(), first != "]" {
                    try references.append(array.readReference(first))
                }
                pending.append(contentsOf: references.reversed())
            default:
                throw ReviewError.verificationFailed(.document)
            }
        }
        guard pages.count == count else { throw ReviewError.verificationFailed(.document) }
        return pages
    }

    func arrayContents(_ field: Range<Int>) throws -> Range<Int> {
        let array = try arrayValue(field)
        guard array.count >= 2, data[array.lowerBound] == 91, data[array.upperBound - 1] == 93 else {
            throw ReviewError.verificationFailed(.document)
        }
        return (array.lowerBound + 1)..<(array.upperBound - 1)
    }

    private func arrayValue(_ field: Range<Int>) throws -> Range<Int> {
        if data[field.lowerBound] == 91 { return field }
        var object = try scanner(for: reference(in: field))
        return try object.value()
    }

    private func reference(in field: Range<Int>) throws -> Reference {
        var scanner = Scanner(data: data, range: field)
        let first = try scanner.nextText()
        let reference = try scanner.readReference(first)
        guard try scanner.next() == nil else { throw ReviewError.verificationFailed(.document) }
        return reference
    }

    private func dictionary(_ reference: Reference) throws -> (fields: [String: Range<Int>], close: Int) {
        var scanner = try scanner(for: reference)
        guard try scanner.nextText() == "<<" else { throw ReviewError.verificationFailed(.document) }
        var fields: [String: Range<Int>] = [:]
        while let key = try scanner.next() {
            let name = text(key)
            if name == ">>" { return (fields, key.lowerBound) }
            guard name.hasPrefix("/"), fields[name] == nil else { throw ReviewError.verificationFailed(.document) }
            fields[name] = try scanner.value()
        }
        throw ReviewError.verificationFailed(.document)
    }

    private func scanner(for reference: Reference) throws -> Scanner {
        guard let range = objects[reference] else { throw ReviewError.verificationFailed(.document) }
        var scanner = Scanner(data: data, range: range)
        guard try scanner.nextText() == String(reference.object), try scanner.nextText() == String(reference.generation),
              try scanner.nextText() == "obj" else { throw ReviewError.verificationFailed(.document) }
        return scanner
    }

    private func text(_ range: Range<Int>) -> String { String(decoding: data[range], as: UTF8.self) }

    private struct Scanner {
        let data: Data
        let end: Int
        var position: Int

        init(data: Data, range: Range<Int>) {
            self.data = data
            position = range.lowerBound
            end = range.upperBound
        }

        mutating func nextText() throws -> String? {
            try next().map { String(decoding: data[$0], as: UTF8.self) }
        }

        mutating func readReference(_ first: String?) throws -> Reference {
            guard let first, let object = Int(first), object > 0,
                  let second = try nextText(), let generation = Int(second), (0...65_535).contains(generation),
                  try nextText() == "R" else { throw ReviewError.verificationFailed(.document) }
            return Reference(object: object, generation: generation)
        }

        mutating func value() throws -> Range<Int> {
            guard let first = try next() else { throw ReviewError.verificationFailed(.document) }
            let token = String(decoding: data[first], as: UTF8.self)
            if token == "<<" || token == "[" {
                var closers = [token == "<<" ? ">>" : "]"]
                while let part = try nextText() {
                    switch part {
                    case "<<": closers.append(">>")
                    case "[": closers.append("]")
                    case ">>", "]":
                        guard closers.popLast() == part else { throw ReviewError.verificationFailed(.document) }
                        if closers.isEmpty { return first.lowerBound..<position }
                    default: break
                    }
                }
                throw ReviewError.verificationFailed(.document)
            }
            if Int(token) != nil {
                let afterFirst = position
                if let generation = try nextText(), Int(generation) != nil, try nextText() == "R" {
                    return first.lowerBound..<position
                }
                position = afterFirst
            }
            return first
        }

        mutating func next() throws -> Range<Int>? {
            while position < end {
                if Self.whitespace(data[position]) {
                    position += 1
                } else if data[position] == 37 {
                    repeat { position += 1 } while position < end && data[position] != 10 && data[position] != 13
                } else {
                    break
                }
            }
            guard position < end else { return nil }
            let start = position
            let first = data[position]
            position += 1
            switch first {
            case 40:
                var depth = 1
                while position < end, depth > 0 {
                    switch data[position] {
                    case 40: depth += 1
                    case 41: depth -= 1
                    case 92: position += 1
                    default: break
                    }
                    position += 1
                }
                guard depth == 0 else { throw ReviewError.verificationFailed(.document) }
            case 60 where position < end && data[position] == 60:
                position += 1
            case 60:
                while position < end, data[position] != 62 { position += 1 }
                guard position < end else { throw ReviewError.verificationFailed(.document) }
                position += 1
            case 62 where position < end && data[position] == 62:
                position += 1
            case 62, 91, 93: break
            default:
                while position < end, !Self.whitespace(data[position]), !Self.delimiter(data[position]) { position += 1 }
            }
            return start..<position
        }

        private static func whitespace(_ byte: UInt8) -> Bool { byte == 0 || (9...13).contains(byte) || byte == 32 }

        private static func delimiter(_ byte: UInt8) -> Bool {
            switch byte {
            case 37, 40, 41, 47, 60, 62, 91, 93, 123, 125: return true
            default: return false
            }
        }
    }
}
