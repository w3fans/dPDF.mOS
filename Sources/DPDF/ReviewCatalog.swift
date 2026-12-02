import Foundation

// PDFKit preserves the existing review catalog entry but exposes no catalog setter.
// Update that single object in PDFKit's classic cross-reference output.
enum ReviewCatalog {
    static func replacingMetadata(in data: Data, with metadata: Data, inserting: Bool = false) throws -> Data {
        guard let json = String(data: metadata, encoding: .utf8),
              let utf16 = json.data(using: .utf16BigEndian) else { throw ReviewError.verificationFailed(.catalog) }
        let hexDigits = Array("0123456789ABCDEF".utf8)
        var encoded = Data((inserting ? " /dPDFReview <FEFF" : "/dPDFReview <FEFF").utf8)
        for byte in utf16 {
            encoded.append(hexDigits[Int(byte >> 4)])
            encoded.append(hexDigits[Int(byte & 15)])
        }
        encoded.append(62)
        if inserting { encoded.append(32) }
        return try rewritingMetadata(in: data, with: encoded, inserting: inserting)
    }

    static func removingMetadata(in data: Data) throws -> Data {
        try rewritingMetadata(in: data, with: Data())
    }

    private static func rewritingMetadata(in data: Data, with encoded: Data, inserting: Bool = false) throws -> Data {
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
        let delta = encoded.count - range.count
        var tableLines = lines
        for item in entries.values {
            let offset = item.offset >= next ? item.offset + delta : item.offset
            guard offset > 0, offset <= 9_999_999_999 else { throw ReviewError.verificationFailed(.catalog) }
            tableLines[item.line] = String(format: "%010lld %05d n ", Int64(offset), item.generation)
        }
        for index in tableLines.indices where tableLines[index].hasSuffix(" f") {
            tableLines[index].append(" ")
        }
        var result = Data(data[..<range.lowerBound])
        result.append(encoded)
        result.append(data[range.upperBound..<xref])
        let newXref = result.count
        result.append(Data((tableLines.joined(separator: "\n")
                           + "\ntrailer\n\(trailer)\nstartxref\n\(newXref)\n%%EOF\n").utf8))
        return result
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
