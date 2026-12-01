import Foundation

// PDFKit preserves the existing review catalog entry but exposes no catalog setter.
// Update that single object in PDFKit's classic cross-reference output.
enum ReviewCatalog {
    static func replacingMetadata(in data: Data, with metadata: Data) throws -> Data {
        guard let json = String(data: metadata, encoding: .utf8),
              let utf16 = json.data(using: .utf16BigEndian) else { throw ReviewError.outputUnavailable }
        let tail = String(decoding: data.suffix(1024), as: UTF8.self)
        guard let match = groups(#"startxref\s+(\d+)\s+%%EOF\s*$"#, in: tail),
              let xref = Int(match[0]), xref > 0, xref < data.count else { throw ReviewError.outputUnavailable }
        let table = String(decoding: data[xref...], as: UTF8.self)
        let lines = table.split(whereSeparator: \.isNewline)
        guard lines.first == "xref", let trailerLine = lines.firstIndex(where: { $0 == "trailer" }),
              let end = lines.lastIndex(where: { $0 == "startxref" }), end > trailerLine + 1 else {
            throw ReviewError.outputUnavailable
        }
        let trailer = lines[(trailerLine + 1)..<end].joined(separator: "\n").trimmingCharacters(in: .whitespaces)
        guard trailer.hasPrefix("<<"), trailer.hasSuffix(">>"),
              !trailer.contains("/Encrypt"), !trailer.contains("/Prev"), !trailer.contains("/XRefStm"),
              let root = groups(#"/Root\s+(\d+)\s+(\d+)\s+R\b"#, in: trailer),
              let object = Int(root[0]), let generation = Int(root[1]),
              generation >= 0, generation <= 65_535 else { throw ReviewError.outputUnavailable }

        let entries = try entries(in: lines, before: trailerLine)
        guard let entry = entries[object], entry.generation == generation, entry.offset < xref else {
            throw ReviewError.outputUnavailable
        }
        let next = entries.values.map(\.offset).filter { $0 > entry.offset }.min() ?? xref
        guard next <= xref else { throw ReviewError.outputUnavailable }
        // Decode one UTF-16 code unit per byte so the token range indexes the raw PDF.
        let rawObject = data[entry.offset..<next]
        let objectText = String(decoding: rawObject.map(UInt16.init), as: UTF16.self)
        guard objectText.hasPrefix("\(object) \(generation) obj"),
              objectText.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("endobj") else {
            throw ReviewError.outputUnavailable
        }
        let value = try metadataRange(in: objectText)
        let hexDigits = Array("0123456789ABCDEF".utf8)
        var encoded = Data("<FEFF".utf8)
        for byte in utf16 {
            encoded.append(hexDigits[Int(byte >> 4)])
            encoded.append(hexDigits[Int(byte & 15)])
        }
        encoded.append(62)
        var updated = Data(rawObject)
        updated.replaceSubrange(value, with: encoded)
        var result = data
        result.append(10)
        let offset = result.count
        guard offset <= 9_999_999_999 else { throw ReviewError.outputUnavailable }
        result.append(updated)
        result.append(10)
        let newXref = result.count
        let reference = String(format: "%010lld %05d n \n", Int64(offset), generation)
        let previous = String(trailer.dropLast(2)) + " /Prev \(xref) >>"
        result.append(Data("xref\n\(object) 1\n\(reference)trailer\n\(previous)\nstartxref\n\(newXref)\n%%EOF\n".utf8))
        return result
    }

    private struct Entry {
        let offset: Int
        let generation: Int
    }

    private static func entries(in lines: [Substring], before trailer: Int) throws -> [Int: Entry] {
        var parsed: [Int: Entry] = [:]
        var line = 1
        while line < trailer {
            let section = lines[line].split(whereSeparator: \.isWhitespace)
            guard section.count == 2, let first = Int(section[0]), first >= 0,
                  let count = Int(section[1]), count > 0, count < trailer - line,
                  first <= Int.max - count else { throw ReviewError.outputUnavailable }
            line += 1
            for index in 0..<count {
                let fields = lines[line + index].split(whereSeparator: \.isWhitespace)
                guard fields.count == 3, let offset = Int(fields[0]), let generation = Int(fields[1]),
                      fields[2] == "n" || fields[2] == "f" else { throw ReviewError.outputUnavailable }
                if fields[2] == "n" {
                    guard offset > 0, parsed[first + index] == nil else { throw ReviewError.outputUnavailable }
                    parsed[first + index] = Entry(offset: offset, generation: generation)
                }
            }
            line += count
        }
        return parsed
    }

    private static func metadataRange(in object: String) throws -> Range<Int> {
        let expression = try NSRegularExpression(pattern: #"/dPDFReview[\x00\t\n\f\r ]+(?=[<(])"#)
        let matches = expression.matches(in: object, range: NSRange(location: 0, length: object.utf16.count))
        guard matches.count == 1, let match = matches.first else { throw ReviewError.outputUnavailable }
        let raw = Array(object.utf16)
        let start = NSMaxRange(match.range)
        guard start < raw.count else { throw ReviewError.outputUnavailable }
        if raw[start] == 60, let end = raw[(start + 1)...].firstIndex(of: 62),
           raw[(start + 1)..<end].allSatisfy({ (48...57).contains($0) || (65...70).contains($0)
               || (97...102).contains($0) || [9, 10, 12, 13, 32].contains($0) }) {
            return start..<(end + 1)
        }
        guard raw[start] == 40 else { throw ReviewError.outputUnavailable }
        var index = start + 1
        var depth = 1
        while index < raw.count {
            switch raw[index] {
            case 92: index += 1
            case 40: depth += 1
            case 41:
                depth -= 1
                if depth == 0 { return start..<(index + 1) }
            default: break
            }
            index += 1
        }
        throw ReviewError.outputUnavailable
    }

    private static func groups(_ pattern: String, in text: String) -> [String]? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
        return (1..<match.numberOfRanges).compactMap { index in
            Range(match.range(at: index), in: text).map { String(text[$0]) }
        }
    }
}
