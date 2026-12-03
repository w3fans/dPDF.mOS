import Foundation
import PDFKit

enum MarkAssembly {
    struct Request {
        let marks: [PlacedPDFMark]
        let document: PDFDocument
    }

    struct Appearances {
        let template: PageAssembly.DocumentMetadata
        let stampsByPage: [Int: [DrawnStamp]]
    }

    struct DrawnStamp {
        let templateIndex: Int
        let pageIndex: Int
        let bounds: CGRect
        let label: String
    }

    static func prepare(_ request: Request, in directory: URL, tool: URL, execution: PrintExecution?) throws -> Appearances? {
        guard !request.marks.isEmpty else { return nil }
        let appearances = directory.appendingPathComponent("appearances.pdf")
        let (bytes, stamps) = try drawAppearances(request.marks, on: request.document, execution: execution)
        guard FileManager.default.createFile(atPath: appearances.path, contents: bytes,
                                             attributes: [.posixPermissions: 0o600]) else {
            throw PDFMarkError.outputUnavailable
        }
        let template = try PageAssembly.DocumentMetadata(from: appearances,
            into: directory.appendingPathComponent("appearances.json"), tool: tool, includeStreams: true, execution: execution)
        guard template.pages.count == stamps.count else { throw PDFMarkError.outputUnavailable }
        return Appearances(template: template, stampsByPage: Dictionary(grouping: stamps, by: \.pageIndex))
    }

    private static func drawAppearances(_ marks: [PlacedPDFMark], on document: PDFDocument,
                                        execution: PrintExecution?) throws -> (Data, [DrawnStamp]) {
        let bytes = NSMutableData()
        guard let consumer = CGDataConsumer(data: bytes), let context = CGContext(consumer: consumer, mediaBox: nil, nil)
        else { throw PDFMarkError.outputUnavailable }
        let drawn = try marks.enumerated().map { index, placement in
            try execution?.checkPreparation()
            guard let page = document.page(at: placement.pageIndex) else { throw PDFMarkError.invalidPlacement }
            let mark = placement.mark
            let (bounds, rotation) = try mark.pageGeometry(on: page)
            let image = try mark.appearanceImage()
            let box = CGRect(origin: .zero, size: bounds.size)
            let mediaBox = withUnsafeBytes(of: box) { Data($0) }
            context.beginPDFPage([kCGPDFContextMediaBox as String: mediaBox] as CFDictionary)
            PDFMark.drawAppearance(image, opacity: mark.opacity, bounds: box, rotation: rotation, in: context)
            context.endPDFPage()
            return DrawnStamp(templateIndex: index, pageIndex: placement.pageIndex, bounds: bounds, label: mark.label)
        }
        context.closePDF()
        return (bytes as Data, drawn)
    }
}
