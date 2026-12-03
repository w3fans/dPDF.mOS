import Foundation
import CoreGraphics

// PDFKit preserves the existing review catalog entry but exposes no catalog setter.
// Update the catalog and attach authored annotations in PDFKit's classic output.
enum ReviewCatalog {
    static func replacingMetadata(in data: Data, with metadata: Data, inserting: Bool = false,
                                  adding additions: [ReviewAssembly.ModelRemark] = [], pageCount: Int = 0) throws -> Data {
        guard let json = String(data: metadata, encoding: .utf8) else { throw ReviewError.verificationFailed(.catalog) }
        let encoded = Data(((inserting ? " /dPDFReview " : "/dPDFReview ") + pdfString(json) + (inserting ? " " : "")).utf8)
        return try rewritingMetadata(in: data, with: encoded, inserting: inserting, adding: additions, pageCount: pageCount)
    }

    private static func pdfString(_ value: String) -> String {
        let utf16 = value.utf16.flatMap { [UInt8($0 >> 8), UInt8($0 & 255)] }
        let hexDigits = Array("0123456789ABCDEF".utf8)
        var encoded = Array("<FEFF".utf8)
        for byte in utf16 {
            encoded.append(hexDigits[Int(byte >> 4)])
            encoded.append(hexDigits[Int(byte & 15)])
        }
        encoded.append(62)
        return String(decoding: encoded, as: UTF8.self)
    }

    static func removingMetadata(in data: Data) throws -> Data {
        try rewritingMetadata(in: data, with: Data())
    }

    private static func rewritingMetadata(in data: Data, with encoded: Data, inserting: Bool = false,
                                          adding additions: [ReviewAssembly.ModelRemark] = [], pageCount: Int = 0) throws -> Data {
        let tail = String(decoding: data.suffix(1024), as: UTF8.self)
        guard let match = groups(#"startxref\s+(\d+)\s+%%EOF\s*$"#, in: tail),
              let xref = Int(match[0]), xref > 0, xref < data.count else { throw ReviewError.verificationFailed(.catalog) }
        let table = String(decoding: data[xref...], as: UTF8.self)
        guard let fields = groups(#"(?s)^xref\s+(.*?)\s+trailer\s*(<<.*?>>)\s*startxref\s+\d+\s+%%EOF\s*$"#,
                                  in: table) else {
            throw ReviewError.verificationFailed(.catalog)
        }
        let lines = ["xref"] + fields[0].split(whereSeparator: \.isNewline).map {
            String($0.trimmingCharacters(in: .whitespaces))
        }
        let trailerLine = lines.count
        let trailer = fields[1]
        guard trailer.hasPrefix("<<"), trailer.hasSuffix(">>"),
              !trailer.contains("/Encrypt"), !trailer.contains("/Prev"), !trailer.contains("/XRefStm"),
              let root = groups(#"/Root\s+(\d+)\s+(\d+)\s+R\b"#, in: trailer),
              let object = Int(root[0]), let generation = Int(root[1]),
              generation >= 0, generation <= 65_535 else { throw ReviewError.verificationFailed(.catalog) }

        let entries = try entries(in: lines, before: trailerLine)
        guard let entry = entries[object], entry.generation == generation, entry.offset < xref else {
            throw ReviewError.verificationFailed(.catalog)
        }
        let next = entries.values.map(\.offset).filter { $0 > entry.offset }.min() ?? xref
        guard next <= xref else { throw ReviewError.verificationFailed(.catalog) }
        // Decode one UTF-16 code unit per byte so the token range indexes the raw PDF.
        let rawObject = data[entry.offset..<next]
        let objectText = String(decoding: rawObject.map(UInt16.init), as: UTF16.self)
        guard objectText.hasPrefix("\(object) \(generation) obj"),
              objectText.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("endobj") else {
            throw ReviewError.verificationFailed(.catalog)
        }
        let field: Range<Int>
        if inserting {
            guard !objectText.contains("/dPDFReview"),
                  let open = objectText.range(of: "<<"),
                  objectText[..<open.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines) == "\(object) \(generation) obj" else {
                throw ReviewError.verificationFailed(.catalog)
            }
            let position = open.upperBound.utf16Offset(in: objectText)
            field = position..<position
        } else {
            field = try metadataRange(in: objectText)
        }
        let range = (entry.offset + field.lowerBound)..<(entry.offset + field.upperBound)
        let sortedEntries = entries.sorted { $0.value.offset < $1.value.offset }
        var trailerOutput = trailer
        var annotationObjects: [Data] = []
        var firstNewObject = 0
        var edits: [Replacement] = []
        if !additions.isEmpty {
            // PDFKit may save as PDF 1.3. Authored markup uses the same
            // appearance contract as the qpdf path, which requires PDF 1.4.
            if additions.contains(where: { $0.remark.kind != "Text" }),
               data.starts(with: "%PDF-1.".utf8), data.count >= 8, (48...51).contains(data[7]) {
                edits.append(Replacement(range: 7..<8, bytes: Data("4".utf8)))
            }
            let trailerRange = NSRange(location: 0, length: trailer.utf16.count)
            let sizeField = try NSRegularExpression(pattern: #"/Size\s+(\d+)\b"#).matches(in: trailer, range: trailerRange)
            guard sizeField.count == 1, let sizeRange = Range(sizeField[0].range(at: 1), in: trailer),
                  let size = Int(trailer[sizeRange]), size > (entries.keys.max() ?? 0),
                  size < Int32.max - 20_000, additions.count <= 10_000 else {
                throw ReviewError.verificationFailed(.document)
            }
            firstNewObject = size
            var objects: [ReviewPageTree.Reference: Range<Int>] = [:]
            for (index, current) in sortedEntries.enumerated() {
                let next = index + 1 < sortedEntries.count ? sortedEntries[index + 1].value.offset : xref
                guard current.value.offset < next, next <= xref else { throw ReviewError.verificationFailed(.document) }
                let reference = ReviewPageTree.Reference(object: current.key, generation: current.value.generation)
                objects[reference] = current.value.offset..<next
            }
            let tree = ReviewPageTree(data: data, objects: objects)
            let pages = try tree.pages(root: .init(object: object, generation: generation), count: pageCount)
            let grouped = Dictionary(grouping: additions, by: \.page)
            for index in grouped.keys.sorted() {
                guard pages.indices.contains(index), let items = grouped[index] else {
                    throw ReviewError.verificationFailed(.document)
                }
                let page = pages[index]
                var references = ""
                for item in items {
                    references += try append(item.remark, on: page.reference, from: firstNewObject, to: &annotationObjects)
                }
                if let field = page.annotations {
                    let contents = try tree.arrayContents(field)
                    var replacement = Data("[".utf8)
                    replacement.append(data[contents])
                    replacement.append(contentsOf: ("\n" + references + "]").utf8)
                    edits.append(Replacement(range: field, bytes: replacement))
                } else {
                    edits.append(Replacement(range: page.close..<page.close, bytes: Data((" /Annots [" + references + "] ").utf8)))
                }
            }
            trailerOutput.replaceSubrange(sizeRange, with: String(size + annotationObjects.count))
        }
        edits.append(Replacement(range: range, bytes: encoded))
        edits.sort { $0.range.lowerBound < $1.range.lowerBound }
        var tableLines = lines
        var delta = 0
        var editIndex = 0
        for (_, item) in sortedEntries {
            while editIndex < edits.count, edits[editIndex].range.upperBound <= item.offset {
                delta += edits[editIndex].bytes.count - edits[editIndex].range.count
                editIndex += 1
            }
            let offset = item.offset + delta
            guard offset > 0, offset <= 9_999_999_999 else { throw ReviewError.verificationFailed(.catalog) }
            tableLines[item.line] = String(format: "%010lld %05d n ", Int64(offset), item.generation)
        }
        for index in tableLines.indices where tableLines[index].hasSuffix(" f") {
            tableLines[index].append(" ")
        }
        var result = Data(capacity: data.count)
        var position = 0
        for edit in edits {
            guard position <= edit.range.lowerBound else { throw ReviewError.verificationFailed(.catalog) }
            result.append(data[position..<edit.range.lowerBound])
            result.append(edit.bytes)
            position = edit.range.upperBound
        }
        result.append(data[position..<xref])
        if !annotationObjects.isEmpty {
            result.append(10)
            tableLines.append("\(firstNewObject) \(annotationObjects.count)")
            for (index, object) in annotationObjects.enumerated() {
                guard result.count <= 9_999_999_999 else { throw ReviewError.verificationFailed(.catalog) }
                tableLines.append(String(format: "%010lld 00000 n ", Int64(result.count)))
                result.append(contentsOf: "\(firstNewObject + index) 0 obj\n".utf8)
                result.append(object)
                result.append(contentsOf: "\nendobj\n".utf8)
            }
        }
        let newXref = result.count
        result.append(Data((tableLines.joined(separator: "\n")
                           + "\ntrailer\n\(trailerOutput)\nstartxref\n\(newXref)\n%%EOF\n").utf8))
        return result
    }

    private struct Replacement {
        let range: Range<Int>
        let bytes: Data
    }

    private static func append(_ remark: ReviewAssembly.Remark, on page: ReviewPageTree.Reference,
                               from first: Int, to objects: inout [Data]) throws -> String {
        guard ["Text", "Highlight", "Underline"].contains(remark.kind) else { throw ReviewError.verificationFailed(.remarkIdentity) }
        let bounds = remark.bounds
        func array(_ values: [CGFloat]) -> String {
            "[" + values.map { String(format: "%.6f", locale: Locale(identifier: "en_US_POSIX"), $0) }
                .joined(separator: " ") + "]"
        }
        let rectangle = array([bounds.minX, bounds.minY, bounds.maxX, bounds.maxY])
        let color = array(remark.color.map { CGFloat($0) })
        let appearance: String
        if remark.kind == "Text" {
            appearance = "/Name /Note"
        } else {
            let operators = try remark.markupOperators()
            let resources = remark.kind == "Highlight" ? "<< /ExtGState << /Highlight << /ca 0.35 /BM /Multiply >> >> >>" : "<< >>"
            let box = array([0, 0, bounds.width, bounds.height])
            let form = first + objects.count
            let stream = "<< /Type /XObject /Subtype /Form /BBox \(box) /Resources \(resources) /Length \(operators.utf8.count) >>"
            objects.append(Data((stream + "\nstream\n" + operators + "endstream").utf8))
            appearance = "/QuadPoints \(array(remark.pageQuad)) /AP << /N \(form) 0 R >>"
        }
        let reference = first + objects.count
        let dictionary = """
            << /Type /Annot /Subtype /\(remark.kind) /P \(page.encoded) /NM \(pdfString(remark.name))
            /Contents \(pdfString(remark.text)) /Subj \(pdfString(remark.subject)) /F \(remark.flags)
            /Rect \(rectangle) /C \(color) \(appearance) >>
            """
        objects.append(Data(dictionary.utf8))
        return " \(reference) 0 R"
    }

    private struct Entry {
        let offset: Int
        let generation: Int
        let line: Int
    }

    private static func entries(in lines: [String], before trailer: Int) throws -> [Int: Entry] {
        var parsed: [Int: Entry] = [:]
        var line = 1
        while line < trailer {
            let section = lines[line].split(whereSeparator: \.isWhitespace)
            guard section.count == 2, let first = Int(section[0]), first >= 0,
                  let count = Int(section[1]), count > 0, count < trailer - line,
                  first <= Int.max - count else { throw ReviewError.verificationFailed(.catalog) }
            line += 1
            for index in 0..<count {
                let fields = lines[line + index].split(whereSeparator: \.isWhitespace)
                guard fields.count == 3, let offset = Int(fields[0]), let generation = Int(fields[1]),
                      fields[2] == "n" || fields[2] == "f" else { throw ReviewError.verificationFailed(.catalog) }
                if fields[2] == "n" {
                    guard offset > 0, parsed[first + index] == nil else { throw ReviewError.verificationFailed(.catalog) }
                    guard (0...65_535).contains(generation) else { throw ReviewError.verificationFailed(.catalog) }
                    parsed[first + index] = Entry(offset: offset, generation: generation, line: line + index)
                }
            }
            line += count
        }
        return parsed
    }

    private static func metadataRange(in object: String) throws -> Range<Int> {
        let expression = try NSRegularExpression(pattern: #"/dPDFReview[\x00\t\n\f\r ]+(?=[<(])"#)
        let matches = expression.matches(in: object, range: NSRange(location: 0, length: object.utf16.count))
        guard matches.count == 1, let match = matches.first else { throw ReviewError.verificationFailed(.catalog) }
        let raw = Array(object.utf16)
        let start = NSMaxRange(match.range)
        guard start < raw.count else { throw ReviewError.verificationFailed(.catalog) }
        if raw[start] == 60, let end = raw[(start + 1)...].firstIndex(of: 62),
           raw[(start + 1)..<end].allSatisfy({ (48...57).contains($0) || (65...70).contains($0)
               || (97...102).contains($0) || [9, 10, 12, 13, 32].contains($0) }) {
            return match.range.location..<(end + 1)
        }
        guard raw[start] == 40 else { throw ReviewError.verificationFailed(.catalog) }
        var index = start + 1
        var depth = 1
        while index < raw.count {
            switch raw[index] {
            case 92: index += 1
            case 40: depth += 1
            case 41:
                depth -= 1
                if depth == 0 { return match.range.location..<(index + 1) }
            default: break
            }
            index += 1
        }
        throw ReviewError.verificationFailed(.catalog)
    }

    private static func groups(_ pattern: String, in text: String) -> [String]? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
        return (1..<match.numberOfRanges).compactMap { index in
            Range(match.range(at: index), in: text).map { String(text[$0]) }
        }
    }
}
