import Darwin
import Foundation
import ImageIO
import PDFKit
import UniformTypeIdentifiers

enum PageEditError: LocalizedError {
    case restricted
    case reviewMetadata
    case allPagesRemoved
    case invalidRange(Int)
    case invalidOrder
    case singleSourcePageRequired
    case invalidTarget
    case tooManyPages
    case invalidImage
    case imageDecodeLimit
    case invalidImagePageSize
    case invalidTargetPageUnit
    case outputUnavailable
    case assemblyFailed
    case invalidBookmarkCoordinate
    case inputChanged

    var errorDescription: String? {
        switch self {
        case .restricted: return "This PDF must be unlocked and allow page editing."
        case .reviewMetadata: return "Page editing for reviewed PDFs requires qpdf and valid review metadata."
        case .allPagesRemoved: return "Keep at least one page in the edited PDF."
        case .invalidRange(let count): return "Enter page numbers or ranges within 1–\(count), such as 1–3,7."
        case .invalidOrder: return "Include every page exactly once. Use page numbers or ranges in the intended order."
        case .singleSourcePageRequired: return "Choose exactly one source page for replacement."
        case .invalidTarget: return "Enter a valid target page number."
        case .tooManyPages: return "Select at most 100,000 output pages."
        case .invalidImage: return "Choose a PNG or JPEG up to 64 MiB and 32 megapixels."
        case .imageDecodeLimit: return "Choose a page image up to 16,000 pixels per side and 128 MiB when decoded."
        case .invalidImagePageSize: return "Image pages must be at most 200 inches wide and high at actual size."
        case .invalidTargetPageUnit: return "The replacement target has an invalid PDF UserUnit scale."
        case .outputUnavailable: return "PDFKit could not produce the edited PDF."
        case .assemblyFailed: return "qpdf could not verify the assembled PDF."
        case .invalidBookmarkCoordinate: return "An unsupported bookmark coordinate prevents preserving the page destination."
        case .inputChanged: return "A page input changed while it was being read. Choose it again and retry."
        }
    }
}

enum PageEditMode: String, CaseIterable {
    case extract = "Extract Pages"
    case remove = "Remove Pages"
    case rotate = "Rotate Pages Clockwise"
    case rotateCounterclockwise = "Rotate Pages Counterclockwise"
    case reorder = "Reorder Pages"
    case insert = "Insert from File"
    case replace = "Replace Page"
    case append = "Append Files"

    var usesExternalFile: Bool {
        self == .insert || self == .replace || self == .append
    }

    var rotationDegrees: Int? {
        switch self {
        case .rotate: return 90
        case .rotateCounterclockwise: return -90
        default: return nil
        }
    }
}

struct PageEdit {
    private static let maximumPages = 100_000
    let mode: PageEditMode
    let pages: String
    let sourcePages: String
    let inputs: [PageInput]

    var signedInputNames: [String] {
        inputs.compactMap { input in
            guard case .pdf(let pdf) = input, PDFSignatures.hasSignedFields(in: pdf.document) else { return nil }
            return pdf.url.lastPathComponent
        }
    }

    static func pageOrder(_ text: String, count: Int) throws -> [Int] {
        guard let order = try? selectedPages(text, count: count, limit: count),
              order.count == count, Set(order).count == count else {
            throw PageEditError.invalidOrder
        }
        return order.map { $0 + 1 }
    }

    private static func selectedPages(_ text: String, count: Int, limit: Int) throws -> [Int] {
        guard count > 0 else { throw PageEditError.outputUnavailable }
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty {
            guard count <= limit else { throw PageEditError.tooManyPages }
            return Array(0..<count)
        }
        var pages: [Int] = []
        for group in text.split(separator: ",", omittingEmptySubsequences: false) {
            let rangeText = group.trimmingCharacters(in: .whitespacesAndNewlines)
            let range: IndexSet
            do {
                range = try PDFPageSelection.ranges(rangeText).indices(count: count)
            } catch PrintError.invalidRange {
                throw PageEditError.invalidRange(count)
            }
            guard range.count <= limit - pages.count else { throw PageEditError.tooManyPages }
            pages.append(contentsOf: range)
        }
        return pages
    }

    func write(_ source: OpenedPDF, to destination: URL, protecting additional: [PDFSource],
               allowUnencryptedOutput: Bool = false) throws {
        try stage(source, to: destination, protecting: additional, allowUnencryptedOutput: allowUnencryptedOutput)
            .publish(protecting: [])
    }

    func validateSelection(pageCount: Int) throws {
        _ = try primarySelection(pageCount: pageCount)
    }

    private func primarySelection(pageCount: Int) throws -> [Int] {
        switch mode {
        case .extract, .remove, .rotate, .rotateCounterclockwise:
            let order = try Self.selectedPages(pages, count: pageCount, limit: Self.maximumPages)
            if mode == .remove, Set(order).count == pageCount { throw PageEditError.allPagesRemoved }
            return order
        case .reorder:
            return try Self.pageOrder(pages, count: pageCount).map { $0 - 1 }
        case .insert:
            guard let target = Int(pages.trimmingCharacters(in: .whitespacesAndNewlines)),
                  (1...(pageCount + 1)).contains(target) else { throw PageEditError.invalidTarget }
            return [target - 1]
        case .replace:
            guard let targets = try? Self.selectedPages(pages, count: pageCount, limit: 1), targets.count == 1
            else { throw PageEditError.invalidTarget }
            return targets
        case .append:
            return []
        }
    }

    func stage(_ source: OpenedPDF, to destination: URL, protecting additional: [PDFSource],
               allowUnencryptedOutput: Bool = false, execution: PrintExecution? = nil) throws -> PDFStagedWrite {
        try execution?.checkPreparation()
        let protected = [source.source] + inputs.map(\.source) + additional
        try PDFSource.check(destination, against: protected)
        let snapshot = try source.editingSnapshot(allowReviewMetadata: true, allowEncrypted: allowUnencryptedOutput,
                                                  execution: execution)
        var document = snapshot.document
        let assembler = source.assemblyTool
        let reviewed = ReviewRevisions.hasMetadata(in: document) ? document : nil
        if reviewed != nil, assembler == nil { throw PageEditError.reviewMetadata }
        let count = document.pageCount
        let order = try primarySelection(pageCount: count)

        switch mode {
        case .extract, .remove, .rotate, .rotateCounterclockwise:
            let selected = IndexSet(order)
            let all = IndexSet(integersIn: 0..<count)
            let retained = mode == .extract ? order : Array(mode == .remove ? all.subtracting(selected) : all)
            if let assembler {
                let copiedThreads: Set<Int> = mode == .extract && PageAssembly.hasAnnotationThreads(in: document, pages: selected)
                    ? [0] : []
                return try PageAssembly.stage(sources: [snapshot.bytes], selections: [.init(source: 0, pages: retained)],
                                              rotation: mode.rotationDegrees.map { (pages: selected, degrees: $0) },
                                              preserveCatalog: mode != .extract, reviewedSource: reviewed,
                                              copiedThreads: copiedThreads, tool: assembler,
                                              to: destination, protecting: protected, execution: execution)
            }
            if mode == .extract {
                let extracted = PDFDocument()
                for (offset, index) in retained.enumerated() {
                    guard let page = document.page(at: index)?.copy() as? PDFPage else {
                        throw PageEditError.outputUnavailable
                    }
                    extracted.insert(page, at: offset)
                }
                document = extracted
            } else if let degrees = mode.rotationDegrees {
                for index in selected {
                    guard let page = document.page(at: index) else { throw PageEditError.outputUnavailable }
                    page.rotation = (page.rotation + degrees + 360) % 360
                }
            } else {
                for index in selected.reversed() { document.removePage(at: index) }
            }
        case .reorder:
            if let assembler {
                return try PageAssembly.stage(sources: [snapshot.bytes], selections: [.init(source: 0, pages: order)],
                                              reviewedSource: reviewed, tool: assembler, to: destination, protecting: protected,
                                              execution: execution)
            }
            var originals = Array(0..<count)
            var positions = originals
            for (output, original) in order.enumerated() {
                let current = positions[original]
                if current != output {
                    document.exchangePage(at: current, withPageAt: output)
                    positions[originals[output]] = current
                    positions[original] = output
                    originals.swapAt(current, output)
                }
            }
        case .insert, .replace, .append:
            guard mode == .append ? !inputs.isEmpty : inputs.count == 1 else { throw PageEditError.invalidTarget }
            var insertion = order.first ?? count
            let photoSize: CGSize
            var imageUnit: CGFloat = 1
            if mode == .replace, case .image = inputs[0], let target = document.page(at: insertion) {
                let box = target.bounds(for: .cropBox)
                let rotated = target.rotation % 180 != 0
                guard let unit = PhysicalPDF.declaredUnit(of: target.pageRef) else {
                    throw PageEditError.invalidTargetPageUnit
                }
                // PDFKit-only edits use physical points. qpdf can retain the original coordinate unit.
                let scale = assembler == nil ? unit : 1
                photoSize = CGSize(width: (rotated ? box.height : box.width) * scale,
                                   height: (rotated ? box.width : box.height) * scale)
                if assembler != nil { imageUnit = unit }
            } else {
                photoSize = CGSize(width: 595.28, height: 841.89)
            }
            let insertionStart = insertion
            var inputSnapshots = [snapshot.bytes]
            var reviewedDonors: [Int: PDFDocument] = [:]
            var copiedThreads = Set<Int>()
            var inserted: [PageAssembly.Selection] = []
            var remainingPages = Self.maximumPages - count + (mode == .replace ? 1 : 0)
            let preserveWithQPDF = assembler != nil
            for input in inputs {
                try execution?.checkPreparation()
                let prepared = try input.editingSnapshot(photoSize: photoSize, photoUnit: imageUnit,
                                                         allowReviewMetadata: preserveWithQPDF)
                let other = prepared.document
                let selected = try Self.selectedPages(sourcePages, count: other.pageCount, limit: remainingPages)
                if mode == .replace, selected.count != 1 { throw PageEditError.singleSourcePageRequired }
                remainingPages -= selected.count
                if preserveWithQPDF {
                    let sourceIndex = inputSnapshots.count
                    if ReviewRevisions.hasMetadata(in: other) { reviewedDonors[sourceIndex] = other }
                    if PageAssembly.hasAnnotationThreads(in: other, pages: IndexSet(selected)) { copiedThreads.insert(sourceIndex) }
                    inserted.append(.init(source: sourceIndex, pages: selected))
                    inputSnapshots.append(prepared.bytes)
                    continue
                }
                for index in selected {
                    guard let page = other.page(at: index)?.copy() as? PDFPage else {
                        throw PageEditError.outputUnavailable
                    }
                    document.insert(page, at: insertion)
                    insertion += 1
                }
            }
            if preserveWithQPDF, let assembler {
                let selection = [.init(source: 0, pages: Array(0..<insertionStart))] + inserted
                    + [.init(source: 0, pages: Array((insertionStart + (mode == .replace ? 1 : 0))..<count))]
                let replacement = mode == .replace ? (page: insertionStart, unit: imageUnit) : nil
                return try PageAssembly.stage(sources: inputSnapshots, selections: selection, replacement: replacement,
                                              reviewedSource: reviewed, reviewedDonors: reviewedDonors,
                                              copiedThreads: copiedThreads, tool: assembler,
                                              to: destination, protecting: protected, execution: execution)
            }
            if mode == .replace { document.removePage(at: insertion) }
        }

        try execution?.checkPreparation()
        guard let bytes = document.dataRepresentation(),
              let result = PDFDocument(data: bytes), result.pageCount == document.pageCount else {
            throw PageEditError.outputUnavailable
        }
        return try PDFSource.stage(bytes, to: destination, protecting: protected)
    }
}

enum PageInput {
    case pdf(OpenedPDF)
    case image(ImagePageSource)

    init(url: URL) throws {
        try self.init(url: url, protectedPDFTool: nil)
    }

    init(url: URL, protectedPDFTool: URL?, execution: PrintExecution? = nil) throws {
        try execution?.checkPreparation()
        let descriptor = open(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw PDFError.systemError() }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        let source = try PDFSource(url: url, descriptor: descriptor)
        var attributes = stat()
        guard fstat(descriptor, &attributes) == 0 else { throw PDFError.systemError() }
        let expected = Int(attributes.st_size)
        let png: [UInt8] = [137, 80, 78, 71, 13, 10, 26, 10]
        let jpeg: [UInt8] = [255, 216, 255]
        var bytes = try handle.read(upToCount: 16) ?? Data()
        let isImage = bytes.starts(with: png) || bytes.starts(with: jpeg)
        if isImage, expected > ImagePageSource.byteLimit { throw PageEditError.invalidImage }
        while bytes.count < expected {
            try execution?.checkPreparation()
            guard let chunk = try handle.read(upToCount: min(64 * 1024, expected - bytes.count)),
                  !chunk.isEmpty else { throw PageEditError.inputChanged }
            bytes.append(chunk)
        }
        var finalAttributes = stat()
        guard fstat(descriptor, &finalAttributes) == 0 else { throw PDFError.systemError() }
        guard bytes.count == expected, Int(finalAttributes.st_size) == expected,
              finalAttributes.st_mtimespec.tv_sec == attributes.st_mtimespec.tv_sec,
              finalAttributes.st_mtimespec.tv_nsec == attributes.st_mtimespec.tv_nsec
        else { throw PageEditError.inputChanged }
        try execution?.checkPreparation()
        if isImage {
            self = .image(ImagePageSource(source: source, bytes: bytes))
        } else {
            self = .pdf(try OpenedPDF(url: url, snapshot: bytes, source: source, protectedPDFTool: protectedPDFTool))
        }
    }

    var source: PDFSource {
        switch self {
        case .pdf(let pdf): return pdf.source
        case .image(let image): return image.source
        }
    }

    func editingSnapshot(photoSize: CGSize, photoUnit: CGFloat = 1,
                         allowReviewMetadata: Bool) throws -> (document: PDFDocument, bytes: Data) {
        switch self {
        case .pdf(let pdf): return try pdf.editingSnapshot(allowReviewMetadata: allowReviewMetadata)
        case .image(let image): return try image.editingSnapshot(size: photoSize, unit: photoUnit)
        }
    }
}

struct ImagePageSource {
    static let byteLimit = 64 * 1024 * 1024
    static let sourceSideLimit = 16_000
    static let pixelCountLimit = 32_000_000
    private struct ImageInfo {
        let source: CGImageSource
        let type: String
        let width: Int
        let height: Int
        let orientation: Int
        let decodedByteCount: Int
    }

    let source: PDFSource
    let bytes: Data

    fileprivate init(source: PDFSource, bytes: Data) {
        self.source = source
        self.bytes = bytes
    }

    init(url: URL) throws {
        let input: (FileHandle, PDFSource)
        do {
            input = try PDFSource.openRegularInput(url)
        } catch PDFError.nonregularInput {
            throw PageEditError.invalidImage
        }
        let (handle, source) = input
        defer { try? handle.close() }
        self.source = source
        guard let data = try handle.read(upToCount: Self.byteLimit + 1), data.count <= Self.byteLimit else {
            throw PageEditError.invalidImage
        }
        self.bytes = data
    }

    func editingSnapshot(size: CGSize, unit: CGFloat) throws -> (document: PDFDocument, bytes: Data) {
        let maximumPoints: CGFloat = 14_400
        let physicalWidth = size.width * unit
        let physicalHeight = size.height * unit
        guard size.width > 0, size.height > 0, physicalWidth > 0, physicalHeight > 0,
              physicalWidth <= maximumPoints, physicalHeight <= maximumPoints else {
            throw PageEditError.invalidImagePageSize
        }
        let info = try Self.inspect(bytes, types: [.png, .jpeg])
        guard max(info.width, info.height) <= Self.sourceSideLimit, info.decodedByteCount <= 128 * 1024 * 1024 else {
            throw PageEditError.imageDecodeLimit
        }
        let sideways = (5...8).contains(info.orientation)
        let imageWidth = CGFloat(sideways ? info.height : info.width)
        let imageHeight = CGFloat(sideways ? info.width : info.height)
        let fit = min(size.width / imageWidth, size.height / imageHeight)
        let widthPoints = imageWidth * fit
        let heightPoints = imageHeight * fit
        let longestSide = max(imageWidth, imageHeight)
        let pixelLimit = max(1, Int(min(4096, ceil(longestSide * fit * unit * 300 / 72))))
        let image: CGImage
        if info.type == UTType.jpeg.identifier, info.orientation == 1, longestSide <= CGFloat(pixelLimit),
           let original = Self.jpegImage(bytes as CFData) {
            image = original
        } else {
            let prepared = try Self.thumbnail(of: info.source, maxPixels: pixelLimit)
            if info.type == UTType.jpeg.identifier {
                // Quartz can embed a JPEG provider's DCT bytes directly in the PDF.
                image = try Self.encodeJPEG(prepared)
            } else {
                guard let compatible = MarkImageCleanup.pdfCompatibleImage(prepared) else {
                    throw PageEditError.outputUnavailable
                }
                image = compatible
            }
        }
        var media = CGRect(origin: .zero, size: size)
        let data = NSMutableData()
        guard let consumer = CGDataConsumer(data: data as CFMutableData),
              let context = CGContext(consumer: consumer, mediaBox: &media, nil) else {
            throw PageEditError.outputUnavailable
        }
        context.beginPDFPage(nil)
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(media)
        context.draw(image, in: CGRect(x: (size.width - widthPoints) / 2, y: (size.height - heightPoints) / 2,
                                       width: widthPoints, height: heightPoints))
        context.endPDFPage()
        context.closePDF()
        guard let result = PDFDocument(data: data as Data), result.pageCount == 1 else {
            throw PageEditError.outputUnavailable
        }
        return (result, data as Data)
    }

    private static func jpegImage(_ bytes: CFData) -> CGImage? {
        guard let provider = CGDataProvider(data: bytes) else { return nil }
        return CGImage(jpegDataProviderSource: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    private static func encodeJPEG(_ image: CGImage) throws -> CGImage {
        let bytes = NSMutableData()
        guard let encoder = CGImageDestinationCreateWithData(bytes, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw PageEditError.outputUnavailable
        }
        CGImageDestinationAddImage(encoder, image, [kCGImageDestinationLossyCompressionQuality: 0.92] as CFDictionary)
        guard CGImageDestinationFinalize(encoder), let encoded = jpegImage(bytes as CFData) else {
            throw PageEditError.outputUnavailable
        }
        return encoded
    }

    func decodedImage(maxPixels: Int = 4096) throws -> CGImage {
        try Self.decode(bytes, types: [.png, .jpeg], maxPixels: maxPixels)
    }

    static func decodePastedImage(_ bytes: Data, maxPixels: Int = 4096) throws -> CGImage {
        try decode(bytes, types: [.png, .jpeg, .tiff], maxPixels: maxPixels)
    }

    static func canShareMarkSource(_ bytes: Data, capturedLongestSide: Int?) -> Bool {
        guard let info = try? inspect(bytes, types: [.png, .jpeg]) else { return false }
        let longestSide = max(info.width, info.height)
        return longestSide <= sourceSideLimit && longestSide == capturedLongestSide
    }

    private static func decode(_ bytes: Data, types: [UTType], maxPixels: Int) throws -> CGImage {
        try thumbnail(of: inspect(bytes, types: types).source, maxPixels: maxPixels)
    }

    private static func inspect(_ bytes: Data, types: [UTType]) throws -> ImageInfo {
        guard bytes.count <= byteLimit,
              let source = CGImageSourceCreateWithData(bytes as CFData, nil),
              let type = CGImageSourceGetType(source) as String?,
              types.contains(where: { $0.identifier == type }),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, width <= pixelCountLimit / height else {
            throw PageEditError.invalidImage
        }
        let orientation = properties[kCGImagePropertyOrientation] as? Int ?? 1
        let colorModel = properties[kCGImagePropertyColorModel] as? String
        let components: Int
        if colorModel == (kCGImagePropertyColorModelGray as String) {
            components = 1
        } else if colorModel == (kCGImagePropertyColorModelRGB as String) || colorModel == (kCGImagePropertyColorModelLab as String) {
            components = 3
        } else {
            components = 4
        }
        let alpha = properties[kCGImagePropertyHasAlpha] as? Bool == true ? 1 : 0
        let bytesPerComponent = (properties[kCGImagePropertyDepth] as? Int ?? 8) > 8 ? 2 : 1
        let decodedBytes = width * height * (components + alpha) * bytesPerComponent
        return ImageInfo(source: source, type: type, width: width, height: height, orientation: orientation,
                         decodedByteCount: decodedBytes)
    }

    private static func thumbnail(of source: CGImageSource, maxPixels: Int) throws -> CGImage {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixels
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            throw PageEditError.invalidImage
        }
        return image
    }
}
