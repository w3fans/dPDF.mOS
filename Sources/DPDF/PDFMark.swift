import AppKit
import PDFKit

enum PDFMarkError: LocalizedError {
    case restricted
    case invalidClipboard
    case invalidPlacement
    case invalidPageUnit
    case coordinatePrecision
    case preparingPageUnits
    case outputUnavailable
    case draftsRequireExport
    case draftsTooLarge

    var errorDescription: String? {
        switch self {
        case .restricted: return "This PDF does not allow annotations."
        case .invalidClipboard: return "Copy a PNG, JPEG or TIFF image up to 64 MiB and 32 megapixels."
        case .invalidPlacement: return "Choose positive dimensions that fit on the page and opacity from 0 to 100 percent."
        case .invalidPageUnit: return "This page has an invalid PDF UserUnit scale. dPDF cannot place a mark at a physical size."
        case .coordinatePrecision: return "Physical mark placement exceeds supported coordinate precision."
        case .preparingPageUnits: return "Wait for dPDF to finish preparing the page sizes before placing a mark."
        case .outputUnavailable: return "The marked PDF could not be saved with a printable image appearance."
        case .draftsRequireExport: return "Export the PDF drafts before printing or editing pages."
        case .draftsTooLarge: return "The draft image limit is 64 MiB per document. Export the current draft or use a smaller image."
        }
    }
}

struct PDFMark {
    let image: CGImage
    let label: String
    let widthMM: CGFloat
    // A missing height keeps the image's aspect ratio.
    var heightMM: Double? = nil
    let opacity: CGFloat
    // Position in the displayed crop box, measured from its lower left.
    let center: CGPoint
    var aspectLocked: Bool? = nil
    var defaultSizeMM: CGSize? = nil

    var sizeMM: CGSize {
        CGSize(width: widthMM, height: heightMM ?? widthMM * Double(image.height) / Double(image.width))
    }

    var isAspectLocked: Bool { aspectLocked ?? (heightMM == nil) }

    static func pageSizeMM(on page: PDFPage, rotation: Int? = nil) -> CGSize {
        guard let unit = PhysicalPDF.declaredUnit(of: page.pageRef) else { return .zero }
        let crop = page.bounds(for: .cropBox)
        let sideways = (rotation ?? page.rotation) % 180 != 0
        let area = sideways ? CGSize(width: crop.height, height: crop.width) : crop.size
        let millimetres = 25.4 * unit / 72
        return CGSize(width: area.width * millimetres, height: area.height * millimetres)
    }

    func placement(on page: PDFPage, rotation: Int? = nil) throws -> CGRect {
        let area = Self.pageSizeMM(on: page, rotation: rotation)
        guard area.width > 0, area.height > 0 else { throw PDFMarkError.invalidPageUnit }
        let size = sizeMM
        let width = size.width
        let height = size.height
        guard width.isFinite, height.isFinite, width > 0, height > 0,
              area.width.isFinite, area.height.isFinite, width <= area.width, height <= area.height,
              (0...1).contains(opacity), (0...1).contains(center.x), (0...1).contains(center.y) else {
            throw PDFMarkError.invalidPlacement
        }
        let x = min(max(center.x * area.width - width / 2, 0), area.width - width)
        let y = min(max(center.y * area.height - height / 2, 0), area.height - height)
        return CGRect(x: x / area.width, y: y / area.height,
                      width: width / area.width, height: height / area.height)
    }

    func write(_ source: OpenedPDF, page index: Int, to destination: URL,
               protecting additional: [PDFSource]) throws {
        try Self.write([PlacedPDFMark(mark: self, pageIndex: index)], from: source, to: destination,
                       protecting: additional)
    }

    static func write(_ marks: [PlacedPDFMark], from source: OpenedPDF, to destination: URL,
                      protecting additional: [PDFSource], allowUnencryptedOutput: Bool = false) throws {
        try stage(marks, from: source, to: destination, protecting: additional,
                  allowUnencryptedOutput: allowUnencryptedOutput).publish(protecting: [])
    }

    static func stage(_ marks: [PlacedPDFMark], from source: OpenedPDF, to destination: URL,
                      protecting additional: [PDFSource], allowUnencryptedOutput: Bool = false,
                      preservingStreamsWith tool: URL? = nil, execution: PrintExecution? = nil) throws -> PDFStagedWrite {
        try execution?.checkPreparation()
        let protected = [source.source] + additional
        try PDFSource.check(destination, against: protected)
        let snapshot = try source.editingSnapshot(allowEncrypted: allowUnencryptedOutput, requiresAssembly: false,
                                                  execution: execution)
        let document = snapshot.document
        guard document.allowsCommenting else { throw PDFMarkError.restricted }
        let bytes: Data
        let identifiers: [Int: Set<String>]
        if marks.isEmpty {
            bytes = snapshot.bytes
            identifiers = [:]
        } else if let tool = tool ?? source.assemblyTool {
            (bytes, identifiers) = try ReviewAssembly.export(snapshot.bytes, pageCount: document.pageCount, changes: [:],
                                                             catalog: .keep, marks: .init(marks: marks, document: document),
                                                             tool: tool, execution: execution)
        } else {
            identifiers = try add(marks, to: document, execution: execution)
            guard let serialized = document.dataRepresentation() else { throw PDFMarkError.outputUnavailable }
            bytes = serialized
        }
        guard let result = PDFDocument(data: bytes), result.pageCount == document.pageCount else {
            throw PDFMarkError.outputUnavailable
        }
        try verify(identifiers, in: result)
        try execution?.checkPreparation()
        return try PDFSource.stage(bytes, to: destination, protecting: protected)
    }

    static func add(_ marks: [PlacedPDFMark], to document: PDFDocument,
                    execution: PrintExecution? = nil) throws -> [Int: Set<String>] {
        var identifiers: [Int: Set<String>] = [:]
        for placement in marks {
            try execution?.checkPreparation()
            let index = placement.pageIndex
            guard (0..<document.pageCount).contains(index), let page = document.page(at: index) else {
                throw PDFMarkError.invalidPlacement
            }
            let identifier = UUID().uuidString
            page.addAnnotation(try placement.mark.annotation(on: page, identifier: identifier))
            identifiers[index, default: []].insert(identifier)
        }
        return identifiers
    }

    static func verify(_ identifiers: [Int: Set<String>], in result: PDFDocument) throws {
        for (index, required) in identifiers {
            let saved = result.page(at: index)?.annotations.compactMap { annotation -> String? in
                guard annotation.hasAppearanceStream, annotation.shouldDisplay, annotation.shouldPrint else { return nil }
                return annotation.value(forAnnotationKey: PDFAnnotationKey(rawValue: "/NM")) as? String
            } ?? []
            guard required.isSubset(of: saved) else { throw PDFMarkError.outputUnavailable }
        }
    }

    func pageGeometry(on page: PDFPage, rotation sourceRotation: Int? = nil) throws -> (bounds: CGRect, rotation: Int) {
        let crop = page.bounds(for: .cropBox)
        let rotation = ((sourceRotation ?? page.rotation) % 360 + 360) % 360
        let normalized = try placement(on: page, rotation: rotation)
        let origin: CGPoint
        switch rotation {
        case 90: origin = CGPoint(x: 1 - normalized.maxY, y: normalized.minX)
        case 180: origin = CGPoint(x: 1 - normalized.maxX, y: 1 - normalized.maxY)
        case 270: origin = CGPoint(x: normalized.minY, y: 1 - normalized.maxX)
        default: origin = normalized.origin
        }
        let sideways = rotation % 180 != 0
        let width = sideways ? normalized.height : normalized.width
        let height = sideways ? normalized.width : normalized.height
        let x = min(max(0, origin.x), 1 - width)
        let y = min(max(0, origin.y), 1 - height)
        let bounds = CGRect(x: crop.minX + x * crop.width, y: crop.minY + y * crop.height,
                            width: width * crop.width, height: height * crop.height)
        return (bounds, rotation)
    }

    func positioned(at point: CGPoint, width: CGFloat? = nil, height: Double? = nil) -> PDFMark {
        PDFMark(image: image, label: label, widthMM: width ?? widthMM, heightMM: height ?? heightMM,
                opacity: opacity, center: point, aspectLocked: aspectLocked, defaultSizeMM: defaultSizeMM)
    }

    static func normalizedPoint(_ point: CGPoint, in crop: CGRect, rotation: Int) -> CGPoint {
        let x = (point.x - crop.minX) / crop.width
        let y = (point.y - crop.minY) / crop.height
        switch ((rotation % 360) + 360) % 360 {
        case 90: return CGPoint(x: y, y: 1 - x)
        case 180: return CGPoint(x: 1 - x, y: 1 - y)
        case 270: return CGPoint(x: 1 - y, y: x)
        default: return CGPoint(x: x, y: y)
        }
    }

    static func resized(from rect: CGRect, to pointer: CGPoint, area: CGSize, ratio: Double?) -> CGSize {
        let maximumWidth = (1 - rect.minX) * area.width
        let maximumHeight = (1 - rect.minY) * area.height
        let requestedWidth = (pointer.x - rect.minX) * area.width
        let requestedHeight = (pointer.y - rect.minY) * area.height
        if let ratio {
            let projected = (requestedWidth + ratio * requestedHeight) / (1 + ratio * ratio)
            let width = min(max(0.1, projected), min(maximumWidth, maximumHeight / ratio))
            return CGSize(width: width, height: width * ratio)
        }
        return CGSize(width: min(max(0.1, requestedWidth), maximumWidth),
                      height: min(max(0.1, requestedHeight), maximumHeight))
    }

    func annotation(on page: PDFPage, identifier: String) throws -> PDFAnnotation {
        let (bounds, rotation) = try pageGeometry(on: page)
        let annotation = ImageStamp(image: try appearanceImage(), mark: self, bounds: bounds, rotation: rotation)
        guard annotation.setValue(identifier, forAnnotationKey: PDFAnnotationKey(rawValue: "/NM")) else {
            throw PDFMarkError.outputUnavailable
        }
        return annotation
    }

    func appearanceImage() throws -> CGImage {
        // Quartz can emit an incorrectly sized sample stream for 16-bit stamp images.
        guard let appearance = MarkImageCleanup.pdfCompatibleImage(image) else {
            throw PDFMarkError.outputUnavailable
        }
        return appearance
    }

    static func drawAppearance(_ image: CGImage, opacity: CGFloat, bounds: CGRect, rotation: Int, in context: CGContext) {
        let sideways = rotation % 180 != 0
        let width = sideways ? bounds.height : bounds.width
        let height = sideways ? bounds.width : bounds.height
        context.saveGState()
        context.translateBy(x: bounds.midX, y: bounds.midY)
        context.rotate(by: CGFloat(rotation) * .pi / 180)
        context.setAlpha(opacity)
        context.draw(image, in: CGRect(x: -width / 2, y: -height / 2, width: width, height: height))
        context.restoreGState()
    }
}

struct PlacedPDFMark {
    let mark: PDFMark
    let pageIndex: Int
}

private final class ImageStamp: PDFAnnotation {
    private let image: CGImage
    private let opacity: CGFloat
    private let rotation: Int

    init(image: CGImage, mark: PDFMark, bounds: CGRect, rotation: Int) {
        self.image = image
        self.opacity = mark.opacity
        self.rotation = rotation
        super.init(bounds: bounds, forType: .stamp, withProperties: nil)
        contents = mark.label
        shouldDisplay = true
        shouldPrint = true
    }

    required init?(coder: NSCoder) { nil }

    override func draw(with box: PDFDisplayBox, in context: CGContext) {
        // PDFKit records this drawing in the stamp's portable appearance stream.
        PDFMark.drawAppearance(image, opacity: opacity, bounds: bounds, rotation: rotation, in: context)
    }
}
