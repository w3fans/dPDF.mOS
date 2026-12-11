import Foundation
import PDFKit
import zlib

enum OverlayAssembly {
    private struct Spec: Decodable {
        let page: Int
        let image: String
        let geometry: Geometry
        let opacity: Double?
    }

    private struct Geometry: Decodable {
        let x_mm: Double
        let y_mm: Double
        let width_mm: Double
        let height_mm: Double
        let quarter_turns: Int?

        var turns: Int { quarter_turns ?? 0 }

        func matrix(on page: PDFPage) throws -> String {
            guard let rawPage = page.pageRef, PhysicalPDF.declaredUnit(of: rawPage) != nil else {
                throw PDFMarkError.invalidPageUnit
            }
            let size = PDFMark.pageSizeMM(on: page)
            let sideways = !turns.isMultiple(of: 2)
            let width = sideways ? height_mm : width_mm
            let height = sideways ? width_mm : height_mm
            guard (0...3).contains(turns), (0.1...300).contains(width_mm), (0.1...300).contains(height_mm),
                  x_mm >= 0, y_mm >= 0, size.width.isFinite, size.height.isFinite,
                  size.width > 0, size.height > 0, x_mm + width <= size.width + 0.001,
                  y_mm + height <= size.height + 0.001 else {
                throw PDFMarkError.invalidPlacement
            }
            // The shared overlay format qualifies placement against a one-million-step page grid.
            func fitsGrid(_ offset: Double, within extent: Double) -> Bool {
                let step = extent / 1_000_000
                return abs((offset / step).rounded() * step - offset) <= 0.005
            }
            guard fitsGrid(x_mm, within: size.width), fitsGrid(x_mm + width, within: size.width),
                  fitsGrid(y_mm, within: size.height), fitsGrid(y_mm + height, within: size.height)
            else { throw PDFMarkError.coordinatePrecision }
            let unit = CGRect(x: 0, y: 0, width: 1, height: 1)
            let transform = rawPage.getDrawingTransform(.cropBox, rect: unit, rotate: 0, preserveAspectRatio: false).inverted()
            func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
                let turned: CGPoint
                switch turns {
                case 1: turned = CGPoint(x: 1 - y, y: x)
                case 2: turned = CGPoint(x: 1 - x, y: 1 - y)
                case 3: turned = CGPoint(x: y, y: 1 - x)
                default: turned = CGPoint(x: x, y: y)
                }
                return CGPoint(x: (x_mm + turned.x * width) / size.width,
                               y: 1 - (y_mm + turned.y * height) / size.height).applying(transform)
            }
            let origin = point(0, 1)
            let right = point(1, 1)
            let top = point(0, 0)
            let matrix = [right.x - origin.x, right.y - origin.y, top.x - origin.x, top.y - origin.y, origin.x, origin.y]
            guard matrix.allSatisfy(\.isFinite) else { throw PDFMarkError.invalidPlacement }
            return matrix.map { String(format: "%.8f", locale: Locale(identifier: "en_US_POSIX"), $0) }
                .joined(separator: " ")
        }

        var pixelBounds: CGSize {
            CGSize(width: min(4096, ceil(width_mm * 400 / 25.4)), height: min(4096, ceil(height_mm * 400 / 25.4)))
        }
    }

    private struct RecipeError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    static func write(_ source: OpenedPDF, recipe path: URL, to destination: URL, tool: URL) throws -> Int {
        let input: FileHandle
        let recipeSource: PDFSource
        do {
            (input, recipeSource) = try PDFSource.openRegularInput(path)
        } catch PDFError.nonregularInput {
            throw RecipeError(message: "Placement JSON must be a regular file.")
        }
        defer { try? input.close() }
        let recipe = recipeSource.openedURL
        var protected = [source.source, recipeSource]
        try PDFSource.check(destination, against: protected)
        let limit = 256 * 1024
        guard let data = try input.read(upToCount: limit + 1), data.count <= limit else {
            throw RecipeError(message: "Placement JSON exceeds 256 KiB.")
        }
        let specs = try JSONDecoder().decode([Spec].self, from: data)
        let rows = try JSONSerialization.jsonObject(with: data) as? [[String: Any]]
        guard let rows, rows.allSatisfy({ row in
            guard let geometry = row["geometry"] as? [String: Any] else { return false }
            return Set(row.keys).isSubset(of: ["page", "image", "geometry", "opacity"])
                && Set(geometry.keys).isSubset(of: ["x_mm", "y_mm", "width_mm", "height_mm", "quarter_turns"])
                && !(row["opacity"] is NSNull) && !(geometry["quarter_turns"] is NSNull)
        }), (1...256).contains(specs.count) else {
            throw RecipeError(message: "Use 1 to 256 marks with the documented placement fields.")
        }

        let snapshot = try source.editingSnapshot(allowReviewMetadata: true, requiresAssembly: false)
        guard snapshot.document.allowsCommenting else { throw PDFMarkError.restricted }
        var images: [URL: ImagePageSource] = [:]
        var imageBytes = 0
        var byPage: [Int: [Placement]] = [:]
        for spec in specs {
            let opacity = spec.opacity ?? 1
            guard (1...snapshot.document.pageCount).contains(spec.page), (0...1).contains(opacity),
                  let page = snapshot.document.page(at: spec.page - 1), !spec.image.isEmpty else {
                throw PDFMarkError.invalidPlacement
            }
            let matrix = try spec.geometry.matrix(on: page)
            let folder = recipe.deletingLastPathComponent()
            let image = try URL(fileURLWithPath: spec.image, relativeTo: folder).pdfCanonicalURL()
            if images[image] == nil {
                let asset = try ImagePageSource(url: image)
                imageBytes += asset.bytes.count
                guard imageBytes <= 64 * 1024 * 1024 else { throw PDFMarkError.draftsTooLarge }
                protected.append(asset.source)
                images[image] = asset
            }
            let bounds = spec.geometry.pixelBounds
            let raster = RasterKey(url: image, maxWidth: Int(bounds.width), maxHeight: Int(bounds.height), opacity: opacity)
            byPage[spec.page - 1, default: []].append(Placement(matrix: matrix, raster: raster))
        }
        try PDFSource.check(destination, against: protected)
        let bytes = try assemble(snapshot.bytes, byPage: byPage, images: images, tool: tool)
        guard let result = PDFDocument(data: bytes), result.pageCount == snapshot.document.pageCount else {
            throw PDFMarkError.outputUnavailable
        }
        try PDFSource.write(bytes, to: destination, protecting: protected)
        return result.pageCount
    }

    private struct RasterKey: Hashable {
        let url: URL
        let maxWidth: Int
        let maxHeight: Int
        let opacity: Double
    }

    private struct Placement {
        let matrix: String
        let raster: RasterKey
    }

    private static func assemble(_ bytes: Data, byPage: [Int: [Placement]], images: [URL: ImagePageSource],
                                 tool: URL) throws -> Data {
        let files = FileManager.default
        let directory = files.temporaryDirectory.appendingPathComponent("dpdf-overlay-" + UUID().uuidString)
        try files.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: directory) }
        let input = directory.appendingPathComponent("source.pdf")
        let patch = directory.appendingPathComponent("update.json")
        let output = directory.appendingPathComponent("overlay.pdf")
        guard files.createFile(atPath: input.path, contents: bytes, attributes: [.posixPermissions: 0o600]) else {
            throw PDFMarkError.outputUnavailable
        }
        let source = try PageAssembly.DocumentMetadata(from: input,
            into: directory.appendingPathComponent("source.json"), tool: tool)
        guard let highestID = source.header["maxobjectid"] as? Int, highestID >= 0 else {
            throw PDFMarkError.outputUnavailable
        }
        var update = Objects(highestID: highestID, directory: directory)
        var rasters: [RasterKey: String] = [:]
        for index in byPage.keys.sorted() {
            guard source.pages.indices.contains(index), let placements = byPage[index],
                  let reference = source.pages[index]["object"] as? String,
                  var page = try source.object(reference) as? [String: Any],
                  let contents = source.pages[index]["contents"] as? [String] else {
                throw PDFMarkError.outputUnavailable
            }
            var resources = try pageResources(page, in: source)
            var xobjects: [String: Any] = [:]
            if let value = resources["/XObject"] {
                guard let dictionary = try source.resolveReferences(value) as? [String: Any] else {
                    throw PDFMarkError.outputUnavailable
                }
                xobjects = dictionary
            }
            // Isolate the original graphics state without touching its streams.
            var streams: [String] = []
            if !contents.isEmpty {
                streams = [try update.addOperators("q\n")] + contents
            }
            var operators = contents.isEmpty ? "" : "Q\n"
            var suffix = 0
            for placement in placements {
                let key = placement.raster
                if rasters[key] == nil, let image = images[key.url] {
                    rasters[key] = try update.addImage(image, key: key)
                }
                guard let image = rasters[key] else { throw PDFMarkError.outputUnavailable }
                var name: String
                repeat {
                    name = "/dPDFImage\(suffix)"
                    suffix += 1
                } while xobjects[name] != nil
                xobjects[name] = image
                operators += "q\n\(placement.matrix) cm\n\(name) Do\nQ\n"
            }
            resources["/XObject"] = xobjects
            page["/Resources"] = resources
            page["/Contents"] = streams + [try update.addOperators(operators)]
            update.values["obj:" + reference] = ["value": page]
        }
        let json = try JSONSerialization.data(withJSONObject: ["qpdf": [source.header, update.values]],
                                              options: .withoutEscapingSlashes)
        try json.write(to: patch)
        try PageAssembly.run(tool, arguments: [input.path, "--update-from-json=" + patch.path, "--stream-data=preserve",
                                                "--object-streams=preserve", "--min-version=1.4", output.path])
        try PageAssembly.run(tool, arguments: ["--check", output.path])
        return try Data(contentsOf: output, options: .mappedIfSafe)
    }

    private static func pageResources(_ page: [String: Any], in source: PageAssembly.DocumentMetadata) throws -> [String: Any] {
        var node = page
        for _ in 0..<64 {
            if let value = node["/Resources"] {
                if let resources = try source.resolveReferences(value) as? [String: Any] { return resources }
                throw PDFMarkError.outputUnavailable
            }
            guard let parent = node["/Parent"] else { return [:] }
            guard let inherited = try source.resolveReferences(parent) as? [String: Any] else {
                throw PDFMarkError.outputUnavailable
            }
            node = inherited
        }
        throw PDFMarkError.outputUnavailable
    }

    private struct Objects {
        var highestID: Int
        let directory: URL
        var values: [String: Any] = [:]

        mutating func addOperators(_ program: String) throws -> String {
            try addStream(["dict": [:] as [String: Any], "data": Data(program.utf8).base64EncodedString()])
        }

        mutating func addImage(_ source: ImagePageSource, key: RasterKey) throws -> String {
            let image = try source.decodedImage()
            let scale = min(1, Double(key.maxWidth) / Double(image.width), Double(key.maxHeight) / Double(image.height))
            let width = max(1, Int((Double(image.width) * scale).rounded(.down)))
            let height = max(1, Int((Double(image.height) * scale).rounded(.down)))
            let format = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
            guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: format), let data = context.data else {
                throw PDFMarkError.outputUnavailable
            }
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            let count = width * height
            let rgba = data.bindMemory(to: UInt8.self, capacity: count * 4)
            var rgb = Data(count: count * 3)
            var alpha = Data(count: count)
            withExtendedLifetime(context) {
                rgb.withUnsafeMutableBytes { (colors: UnsafeMutableRawBufferPointer) in
                    alpha.withUnsafeMutableBytes { (mask: UnsafeMutableRawBufferPointer) in
                        for pixel in 0..<count {
                            let amount = Int(rgba[pixel * 4 + 3])
                            mask[pixel] = UInt8((Double(amount) * key.opacity).rounded())
                            if amount == 0 { continue }
                            for channel in 0..<3 {
                                let premultiplied = Int(rgba[pixel * 4 + channel])
                                colors[pixel * 3 + channel] = UInt8(min(255, (premultiplied * 255 + amount / 2) / amount))
                            }
                        }
                    }
                }
            }

            var dictionary: [String: Any] = [
                "/Type": "/XObject", "/Subtype": "/Image", "/Width": width, "/Height": height,
                "/BitsPerComponent": 8, "/Filter": "/FlateDecode", "/ColorSpace": "/DeviceGray",
            ]
            if alpha.contains(where: { $0 != 255 }) {
                dictionary["/SMask"] = try addImageStream(alpha, dictionary: dictionary)
            }
            dictionary["/ColorSpace"] = "/DeviceRGB"
            return try addImageStream(rgb, dictionary: dictionary)
        }

        private mutating func addImageStream(_ data: Data, dictionary: [String: Any]) throws -> String {
            var size = compressBound(uLong(data.count))
            var compressed = Data(count: Int(size))
            let status = compressed.withUnsafeMutableBytes { (destination: UnsafeMutableRawBufferPointer) in
                data.withUnsafeBytes { (source: UnsafeRawBufferPointer) in
                    compress2(destination.bindMemory(to: Bytef.self).baseAddress, &size,
                              source.bindMemory(to: Bytef.self).baseAddress, uLong(data.count), Z_DEFAULT_COMPRESSION)
                }
            }
            guard status == Z_OK else { throw PDFMarkError.outputUnavailable }
            compressed.count = Int(size)
            let file = directory.appendingPathComponent("stream-\(highestID + 1)")
            try compressed.write(to: file)
            return try addStream(["dict": dictionary, "datafile": file.path])
        }

        private mutating func addStream(_ stream: [String: Any]) throws -> String {
            guard highestID < Int32.max else { throw PDFMarkError.outputUnavailable }
            highestID += 1
            let reference = "\(highestID) 0 R"
            values["obj:" + reference] = ["stream": stream]
            return reference
        }
    }
}
