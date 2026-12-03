import Foundation

// The fixture is generated inside the diagnostic. No production PDF or image enters this path.
struct BlockProbeFixture {
    static let outside = "BT /F1 16 Tf 30 240 Td (OUTSIDE searchable text) Tj ET\n"
    static let untouched = "BT /F1 16 Tf 30 240 Td (UNTOUCHED second page) Tj ET"
    static let painted = outside + """
        BT /F1 10 Tf 100 105 Td (BAKE_LABEL Authorized person:) Tj ET
        100 90 m 270 90 l S
        BT /F1 10 Tf 100 70 Td (BAKE_DATE 2026) Tj ET
        q 70 0 0 20 125 95 cm /Sig Do Q
        q 40 0 0 50 205 75 cm /Stamp Do Q

        """

    enum Variant: String {
        case indirect = "indirect-resources"
        case crossingPath = "crossing-path"
        case crossingText = "crossing-text"
        case marked
        case textClip = "text-clip"
        case pathClip = "path-clip"
        case annotation, form, empty
        case catalogStream = "catalog-stream"
        case attachment = "catalog-attachment"
        case pageTreeStream = "page-tree-stream"
        case pagePieceInfo = "untouched-page-pieceinfo"
        case pageResources = "untouched-page-resources"
        case shared = "shared-contents"
    }

    let geometry: Int
    let variant: Variant?

    init?(_ name: String) {
        if let index = Int(name), (0..<32).contains(index), String(index) == name {
            geometry = index
            variant = nil
        } else if let variant = Variant(rawValue: name) {
            geometry = 0
            self.variant = variant
        } else {
            return nil
        }
    }

    private var contents: String {
        switch variant {
        case .crossingPath: return "20 90 m 380 90 l S"
        case .crossingText: return "BT /F1 10 Tf 20 100 Td (OUTSIDE BEFORE LABEL AFTER OUTSIDE) Tj ET"
        case .marked: return "/Span << /ActualText (OUTSIDE BAKE_LABEL) >> BDC " + Self.painted + " EMC"
        case .textClip: return "q BT /F1 20 Tf 100 100 Td 7 Tr (HIDDEN_CLIP) Tj ET 30 240 10 10 re f Q"
        case .pathClip: return "q 90 60 190 80 re W n 0 0 400 300 re f Q"
        case .form: return "q 1 0 0 1 100 80 cm /Fm Do Q"
        case .empty: return Self.outside
        default: return Self.painted
        }
    }

    func pdf() -> Data {
        let shifted = geometry & 16 != 0
        let media = shifted ? "[-30 -20 370 280]" : "[0 0 400 300]"
        let crop = geometry & 8 == 0 ? "" : (shifted ? "/CropBox [-10 0 350 260]" : "/CropBox [20 20 380 280]")
        let boxes = "/MediaBox \(media) \(crop) /Rotate \((geometry % 4) * 90)"
        let inherited = geometry & 4 != 0
        let font = "/Font << /F1 4 0 R >>"
        let resources = "<< \(font) /XObject << /Sig 8 0 R /Stamp 10 0 R \(variant == .form ? "/Fm 12 0 R" : "") >> >>"
        let secondResources = variant == .shared ? resources :
            "<< \(font) \(variant == .pageResources ? "/DPDFProbeRetainedContent 5 0 R" : "") >>"
        var catalogExtra = ""
        if variant == .catalogStream { catalogExtra = "/DPDFProbeRetainedContent 5 0 R" }
        if variant == .attachment { catalogExtra = "/Names << /EmbeddedFiles << /Names [(backup) 14 0 R] >> >>" }
        let treeExtra = variant == .pageTreeStream ? "/DPDFProbeRetainedContent 5 0 R" : ""
        let firstAnnots = variant == .annotation ? "/Annots [13 0 R]" : ""
        let secondExtra = variant == .pagePieceInfo ? "/PieceInfo << /Probe << /Private 5 0 R >> >>" : ""
        var objects = [
            Self.bytes("<< /Type /Catalog /Pages 2 0 R \(catalogExtra) >>"),
            Self.bytes("<< /Type /Pages /Count 2 /Kids [3 0 R 6 0 R] \(inherited ? boxes : "") \(treeExtra) >>"),
            Self.bytes("<< /Type /Page /Parent 2 0 R \(inherited ? "" : boxes) /Resources \(variant == .indirect ? "14 0 R" : resources) /Contents 5 0 R \(firstAnnots) >>"),
            Self.bytes("<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>"),
            Self.stream(Self.bytes(contents)),
            Self.bytes("<< /Type /Page /Parent 2 0 R /MediaBox [0 0 400 300] /CropBox [0 0 400 300] /Rotate 0 /Resources \(secondResources) /Contents \(variant == .shared ? 5 : 7) 0 R \(secondExtra) >>"),
            Self.stream(Self.bytes(Self.untouched)),
        ]
        for (stamp, color) in [(false, [UInt8(20), 70, 160]), (true, [170, 25, 35])] {
            var mask = Data()
            for y in 0..<32 {
                for x in 0..<32 {
                    let distance = (x - 16) * (x - 16) + (y - 16) * (y - 16)
                    let ink = stamp ? (140..<200).contains(distance) :
                        abs(y - x / 2 - 5) < 2 || abs(y + x / 2 - 24) < 2
                    mask.append(ink ? 170 : 0)
                }
            }
            let image = "/Type /XObject /Subtype /Image /Width 32 /Height 32 /BitsPerComponent 8"
            objects.append(Self.stream(Data(Array(repeating: color, count: 32 * 32).joined()),
                                       extra: "\(image) /ColorSpace /DeviceRGB /SMask \(objects.count + 2) 0 R"))
            objects.append(Self.stream(mask, extra: "\(image) /ColorSpace /DeviceGray"))
        }
        objects.append(Self.stream(Self.bytes("BT /F1 10 Tf 0 0 Td (BAKE_LABEL) Tj ET"),
                                   extra: "/Type /XObject /Subtype /Form /BBox [0 -20 100 20] /Resources << \(font) >>"))
        objects.append(Self.bytes("<< /Type /Annot /Subtype /Text /Rect [100 80 120 100] /Contents (Independent review) >>"))
        if variant == .indirect { objects.append(Self.bytes(resources)) }
        if variant == .attachment {
            objects.append(Self.bytes("<< /Type /Filespec /F (block-backup.txt) /EF << /F 15 0 R >> >>"))
            objects.append(Self.stream(Self.bytes(contents), extra: "/Type /EmbeddedFile"))
        }

        var pdf = Self.bytes("%PDF-1.7\n%generated dPDF fixture\n")
        var offsets: [Int] = []
        for (index, object) in objects.enumerated() {
            offsets.append(pdf.count)
            pdf.append(Self.bytes("\(index + 1) 0 obj\n"))
            pdf.append(object)
            pdf.append(Self.bytes("\nendobj\n"))
        }
        let xref = pdf.count
        pdf.append(Self.bytes("xref\n0 \(objects.count + 1)\n0000000000 65535 f \n"))
        for offset in offsets { pdf.append(Self.bytes(String(format: "%010d 00000 n \n", offset))) }
        pdf.append(Self.bytes("trailer\n<< /Size \(objects.count + 1) /Root 1 0 R >>\nstartxref\n\(xref)\n%%EOF\n"))
        return pdf
    }

    private static func bytes(_ text: String) -> Data { Data(text.utf8) }

    private static func stream(_ data: Data, extra: String = "") -> Data {
        bytes("<< /Length \(data.count) \(extra) >>\nstream\n") + data + bytes("\nendstream")
    }
}
