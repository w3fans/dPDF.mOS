import PDFKit

enum PDFSignatures {
    static func hasSignedFields(in document: PDFDocument) -> Bool {
        guard let catalog = document.documentRef?.catalog else { return false }
        var permissions: CGPDFDictionaryRef?
        if CGPDFDictionaryGetDictionary(catalog, "Perms", &permissions), let permissions {
            for key in ["DocMDP", "UR", "UR3"] {
                var signature: CGPDFDictionaryRef?
                if CGPDFDictionaryGetDictionary(permissions, key, &signature), let signature,
                   hasSignatureBytes(signature) { return true }
            }
        }

        var form: CGPDFDictionaryRef?
        var fields: CGPDFArrayRef?
        guard CGPDFDictionaryGetDictionary(catalog, "AcroForm", &form), let form,
              CGPDFDictionaryGetArray(form, "Fields", &fields), let fields else { return false }
        var pending: [CGPDFArrayRef] = [fields]
        var visited = Set<CGPDFDictionaryRef>()
        while let entries = pending.popLast() {
            for index in 0..<CGPDFArrayGetCount(entries) {
                var field: CGPDFDictionaryRef?
                guard CGPDFArrayGetDictionary(entries, index, &field), let field,
                      visited.insert(field).inserted else { continue }
                if visited.count > 10_000 { return true }
                var value: CGPDFDictionaryRef?
                if CGPDFDictionaryGetDictionary(field, "V", &value), let value,
                   hasSignatureBytes(value) { return true }
                var kids: CGPDFArrayRef?
                if CGPDFDictionaryGetArray(field, "Kids", &kids), let kids { pending.append(kids) }
            }
        }
        return false
    }

    private static func hasSignatureBytes(_ dictionary: CGPDFDictionaryRef) -> Bool {
        var range: CGPDFArrayRef?
        var contents: CGPDFStringRef?
        guard CGPDFDictionaryGetArray(dictionary, "ByteRange", &range), let range,
              CGPDFArrayGetCount(range) >= 4, CGPDFArrayGetCount(range).isMultiple(of: 2),
              CGPDFDictionaryGetString(dictionary, "Contents", &contents), let contents,
              let bytes = CGPDFStringGetBytePtr(contents) else { return false }
        for index in 0..<CGPDFArrayGetCount(range) {
            var value: CGPDFInteger = 0
            guard CGPDFArrayGetInteger(range, index, &value), value >= 0 else { return false }
        }
        return UnsafeBufferPointer(start: bytes, count: CGPDFStringGetLength(contents)).contains { $0 != 0 }
    }
}
