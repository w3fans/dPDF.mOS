import CoreGraphics
import Foundation

enum BlockProbe {
    private static let region = CGRect(x: 90, y: 60, width: 190, height: 80)
    private static let dpi = 400

    private enum Failure: LocalizedError {
        case usage, helper, refused(String), output

        var errorDescription: String? {
            switch self {
            case .usage: return "Choose a new directory and a generated case 0–31 or a named block fixture."
            case .helper: return "Install qpdf to run the generated block diagnostic."
            case .refused(let reason): return "REFUSED: " + reason
            case .output: return "Could not verify the generated PDF block output."
            }
        }
    }

    static func run(directory: URL, name: String) throws -> [String: Any] {
        guard let fixture = BlockProbeFixture(name) else { throw Failure.usage }
        guard let tool = ProtectedPDF.installedTool else { throw Failure.helper }
        let files = FileManager.default
        try files.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let source = directory.appendingPathComponent("source.pdf")
        let bytes = fixture.pdf()
        try bytes.write(to: source, options: .withoutOverwriting)

        let scratch = files.temporaryDirectory.appendingPathComponent("dpdf-block-" + UUID().uuidString)
        try files.createDirectory(at: scratch, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: scratch) }

        var report: [String: Any] = [
            "scope": "generated_mac_block_probe_only", "qualified_for_secure_export": false,
            "dPDF_secure_export_enabled": false, "case": name, "status": "INCOMPLETE",
            "binary_version": ReaderCommand.installedVersion ?? "unbundled",
        ]
        let reportURL = directory.appendingPathComponent("report.json")
        try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
            .write(to: reportURL, options: .withoutOverwriting)
        do {
            let inspection = try PageAssembly.DocumentMetadata(from: source, into: scratch.appendingPathComponent("source.json"),
                                                               tool: tool, includeStreams: true)
            let plan = try Plan(inspection)
            guard let provider = CGDataProvider(data: bytes as CFData),
                  let native = CGPDFDocument(provider), native.numberOfPages == 2,
                  let page = native.page(at: 1) else { throw Failure.output }
            let layout = try geometry(page)
            let raster = try rasterize(page)
            let raw = try rewrite(source, name: "raw", plan: plan, image: raster.object, in: scratch, tool: tool)
            let removed = try rewrite(source, name: "removed", plan: plan, image: nil, in: scratch, tool: tool)
            try raw.write(to: directory.appendingPathComponent("raw.pdf"), options: .withoutOverwriting)
            try removed.write(to: directory.appendingPathComponent("removed.pdf"), options: .withoutOverwriting)
            report["status"] = "PROBE_COMPLETED"
            report["geometry"] = layout
            report["block_pixels"] = [raster.width, raster.height]
            report["removed_objects"] = 5
            report["nominal_dpi"] = dpi
        } catch let error as Failure {
            guard case .refused = error else { throw error }
            report["status"] = "REFUSED"
            report["reason"] = error.localizedDescription
        }
        guard try Data(contentsOf: source) == bytes else { throw Failure.output }
        report["source_unchanged"] = true
        try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
            .write(to: reportURL, options: .atomic)
        return report
    }

    private struct Plan {
        let header: [String: Any]
        let pageID: String
        let paintID: String
        let secondPaint: Data
        let page: [String: Any]
        let font: [String: Any]
        let outside: Data
        let imageID: String

        init(_ document: PageAssembly.DocumentMetadata) throws {
            let boxes: Set<String> = ["/MediaBox", "/CropBox", "/Rotate"]
            guard let trailer = document.objects["trailer"] as? [String: Any],
                  let values = trailer["value"] as? [String: Any], let root = values["/Root"] as? String,
                  let catalog = try document.object(root) as? [String: Any],
                  Set(catalog.keys) == ["/Type", "/Pages"],
                  catalog["/Type"] as? String == "/Catalog", let treeID = catalog["/Pages"] as? String else {
                throw Failure.refused("Catalog contains objects outside the generated page graph.")
            }
            guard document.pages.count == 2,
                  let ids = (document.pages.map { $0["object"] }) as? [String],
                  let tree = try document.object(treeID) as? [String: Any],
                  Set(tree.keys).subtracting(boxes) == ["/Type", "/Count", "/Kids"],
                  tree["/Type"] as? String == "/Pages", tree["/Count"] as? Int == 2,
                  tree["/Kids"] as? [String] == ids,
                  let first = try document.object(ids[0]) as? [String: Any],
                  let second = try document.object(ids[1]) as? [String: Any],
                  [first, second].allSatisfy({
                      Set($0.keys).subtracting(boxes) == ["/Type", "/Parent", "/Resources", "/Contents"]
                          && $0["/Parent"] as? String == treeID && $0["/Type"] as? String == "/Page"
                  }),
                  let firstContent = first["/Contents"] as? String, let otherContent = second["/Contents"] as? String,
                  firstContent != otherContent else {
                throw Failure.refused("Page graph contains annotations, shared content or unsupported entries.")
            }
            guard let resourceValue = first["/Resources"], let otherResourceValue = second["/Resources"],
                  let resource = try document.resolveReferences(resourceValue) as? [String: Any],
                  let otherResource = try document.resolveReferences(otherResourceValue) as? [String: Any],
                  Set(resource.keys) == ["/Font", "/XObject"], Set(otherResource.keys) == ["/Font"],
                  let fonts = resource["/Font"] as? [String: String], fonts.count == 1,
                  let fontID = fonts["/F1"], otherResource["/Font"] as? [String: String] == fonts,
                  let face = try document.object(fontID) as? [String: String],
                  face == ["/Type": "/Font", "/Subtype": "/Type1", "/BaseFont": "/Helvetica"],
                  let images = resource["/XObject"] as? [String: String],
                  Set(images.keys) == ["/Sig", "/Stamp"],
                  let sourcePaint = BlockProbe.stream(firstContent, in: document),
                  let secondPaint = BlockProbe.stream(otherContent, in: document),
                  secondPaint == Data(BlockProbeFixture.untouched.utf8),
                  sourcePaint == Data(BlockProbeFixture.painted.utf8),
                  let max = document.header["maxobjectid"] as? Int, (1..<Int(Int32.max)).contains(max) else {
                throw Failure.refused("Paint operators or resources fall outside the generated fixture contract.")
            }
            try Self.validateImages(images, forbidden: [firstContent, otherContent, fontID], document: document)
            header = document.header
            pageID = ids[0]
            paintID = firstContent
            self.secondPaint = secondPaint
            page = first
            font = fonts
            // Retain the first parsed operator sequence verbatim.
            outside = Data(sourcePaint.prefix(BlockProbeFixture.outside.utf8.count))
            imageID = "\(max + 1) 0 R"
        }

        private static func validateImages(_ images: [String: String], forbidden: Set<String>,
                                           document: PageAssembly.DocumentMetadata) throws {
            var visited = forbidden
            for reference in images.values {
                guard visited.insert(reference).inserted,
                      let dictionary = BlockProbe.streamRecord(reference, in: document)?["dict"] as? [String: Any],
                      let maskID = dictionary["/SMask"] as? String, visited.insert(maskID).inserted,
                      let mask = BlockProbe.streamRecord(maskID, in: document)?["dict"] as? [String: Any],
                      [dictionary, mask].allSatisfy({
                          $0["/Type"] as? String == "/XObject" && $0["/Subtype"] as? String == "/Image"
                              && $0["/Width"] as? Int == 32 && $0["/Height"] as? Int == 32
                              && $0["/BitsPerComponent"] as? Int == 8
                      }),
                      dictionary["/ColorSpace"] as? String == "/DeviceRGB",
                      mask["/ColorSpace"] as? String == "/DeviceGray",
                      Set(mask.keys).subtracting(["/Length"]) == ["/Type", "/Subtype", "/Width", "/Height", "/BitsPerComponent", "/ColorSpace"],
                      Set(dictionary.keys).subtracting(["/Length", "/SMask"]) == Set(mask.keys).subtracting(["/Length"]) else {
                    throw Failure.refused("Image or mask aliases cannot be removed independently.")
                }
            }
        }
    }

    private static func rewrite(_ source: URL, name: String, plan: Plan, image: [String: Any]?,
                                in scratch: URL, tool: URL) throws -> Data {
        var resources = ["/Font": plan.font]
        var contents = plan.outside
        var objects: [String: Any] = [:]
        if let image {
            resources["/XObject"] = ["/Baked": plan.imageID]
            contents.append(Data("q 190 0 0 80 90 60 cm /Baked Do Q\n".utf8))
            objects["obj:" + plan.imageID] = image
        }
        var page = plan.page
        page["/Resources"] = resources
        objects["obj:" + plan.pageID] = ["value": page]
        objects["obj:" + plan.paintID] = stream(contents, dictionary: [:])
        let patch = scratch.appendingPathComponent(name + "-patch.json")
        let output = scratch.appendingPathComponent(name + ".pdf")
        try JSONSerialization.data(withJSONObject: ["qpdf": [plan.header, objects]], options: .withoutEscapingSlashes)
            .write(to: patch)
        try PageAssembly.run(tool, arguments: [source.path, "--update-from-json=" + patch.path,
                                               "--stream-data=preserve", output.path])
        try PageAssembly.run(tool, arguments: ["--check", output.path])
        let metadata = try PageAssembly.DocumentMetadata(from: output, into: scratch.appendingPathComponent(name + ".json"),
                                                         tool: tool, includeStreams: true)
        guard metadata.pages.count == 2, let first = metadata.pages.first,
              let firstContents = first["contents"] as? [String], firstContents.count == 1,
              let secondContents = metadata.pages[1]["contents"] as? [String], secondContents.count == 1,
              let images = first["images"] as? [[String: Any]], images.count == (image == nil ? 0 : 1),
              stream(firstContents[0], in: metadata) == contents,
              stream(secondContents[0], in: metadata) == plan.secondPaint,
              !metadata.objects.values.contains(where: {
                  guard let record = $0 as? [String: Any], let stream = record["stream"] as? [String: Any],
                        let dictionary = stream["dict"] as? [String: Any] else { return false }
                  return dictionary["/SMask"] != nil || dictionary["/Subtype"] as? String == "/Form"
              }),
              let size = try output.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              (1...32 * 1024 * 1024).contains(size) else { throw Failure.output }
        return try Data(contentsOf: output)
    }

    private static func rasterize(_ page: CGPDFPage) throws -> (object: [String: Any], width: Int, height: Int) {
        let width = Int(ceil(region.width * CGFloat(dpi) / 72))
        let height = Int(ceil(region.height * CGFloat(dpi) / 72))
        let format = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.noneSkipLast.rawValue
        guard let bitmap = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                     bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                     bitmapInfo: format) else { throw Failure.output }
        bitmap.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        bitmap.fill(CGRect(x: 0, y: 0, width: width, height: height))
        bitmap.scaleBy(x: CGFloat(width) / region.width, y: CGFloat(height) / region.height)
        bitmap.translateBy(x: -region.minX, y: -region.minY)
        bitmap.drawPDFPage(page)
        let ppm = try ReaderRaster.ppm(bitmap)
        let bytes = Data(ppm.suffix(width * height * 3))
        return (stream(bytes, dictionary: ["/Type": "/XObject", "/Subtype": "/Image",
                                           "/Width": width, "/Height": height, "/BitsPerComponent": 8,
                                           "/ColorSpace": "/DeviceRGB"]), width, height)
    }

    private static func geometry(_ page: CGPDFPage) throws -> [String: Any] {
        let visible = page.getBoxRect(.cropBox)
        let rotated = page.rotationAngle % 180 != 0
        let points = rotated ? [visible.height, visible.width] : [visible.width, visible.height]
        let unit = CGRect(x: 0, y: 0, width: 1, height: 1)
        let transformed = region.applying(page.getDrawingTransform(.cropBox, rect: unit, rotate: 0, preserveAspectRatio: false))
        guard unit.insetBy(dx: -0.000001, dy: -0.000001).contains(transformed) else { throw Failure.output }
        return ["normalized": [transformed.minX, 1 - transformed.maxY, transformed.width, transformed.height],
                "bounds": [region.minX, region.minY, region.maxX, region.maxY],
                "image_matrix": [region.width, 0, 0, region.height, region.minX, region.minY],
                "points": points, "block_points": [transformed.width * points[0], transformed.height * points[1]]]
    }

    private static func streamRecord(_ reference: String, in document: PageAssembly.DocumentMetadata) -> [String: Any]? {
        (document.objects["obj:" + reference] as? [String: Any])?["stream"] as? [String: Any]
    }

    private static func stream(_ reference: String, in document: PageAssembly.DocumentMetadata) -> Data? {
        guard let data = streamRecord(reference, in: document)?["data"] as? String else { return nil }
        return Data(base64Encoded: data)
    }

    private static func stream(_ data: Data, dictionary: [String: Any]) -> [String: Any] {
        ["stream": ["dict": dictionary, "data": data.base64EncodedString()]]
    }
}
