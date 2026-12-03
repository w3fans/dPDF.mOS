import Foundation
import PDFKit

enum ReaderBenchmark {
    private static let cacheBudget = 64 * 1024 * 1024

    private struct FrameKey: Hashable {
        let page: Int
        let width: Int
    }

    private struct FrameCache {
        private var rasters: [FrameKey: CGContext] = [:]
        private var order: [FrameKey] = []
        private(set) var bytesUsed = 0

        mutating func access(_ key: FrameKey, on document: PDFDocument,
                             render: (PDFPage, Int) throws -> CGContext) throws -> (CGContext, Bool) {
            if let raster = rasters[key], let index = order.firstIndex(of: key) {
                order.remove(at: index)
                order.append(key)
                return (raster, true)
            }
            guard let page = document.page(at: key.page) else { throw PDFError.invalidDocument }
            let raster = try render(page, key.width)
            let size = ReaderBenchmark.byteCount(raster)
            if size <= ReaderBenchmark.cacheBudget {
                while bytesUsed > ReaderBenchmark.cacheBudget - size, let oldest = order.first {
                    order.removeFirst()
                    if let removed = rasters.removeValue(forKey: oldest) {
                        bytesUsed -= ReaderBenchmark.byteCount(removed)
                    }
                }
                rasters[key] = raster
                order.append(key)
                bytesUsed += size
            }
            return (raster, false)
        }
    }

    private struct PageGeometry {
        let box: CGRect
        let rotation: Int
        let unit: CGFloat

        init(box: CGRect, rotation: Int, unit: CGFloat) throws {
            guard [box.minX, box.minY, box.width, box.height].allSatisfy(\.isFinite),
                  box.width > 0, box.height > 0 else { throw PDFError.invalidDocument }
            self.box = box
            self.rotation = (rotation % 360 + 360) % 360
            self.unit = unit
        }

        var values: [CGFloat] {
            let sideways = rotation % 180 != 0
            return [box.minX * unit, box.minY * unit, (sideways ? box.height : box.width) * unit,
                    (sideways ? box.width : box.height) * unit, CGFloat(rotation), unit]
        }
    }

    static func measure(_ file: URL, compareEager: Bool,
                        render: (PDFPage, Int) throws -> CGContext) throws -> [String: Any] {
        let start = DispatchTime.now()
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        let source = try PDFSource(url: file, descriptor: handle.fileDescriptor)
        let bytes = try handle.readToEnd() ?? Data()
        let read = DispatchTime.now()
        let opened = try OpenedPDF(url: file, snapshot: bytes, source: source)
        let document = opened.document
        guard !document.isLocked, document.pageCount > 0, let quartz = document.documentRef else {
            throw PDFError.invalidDocument
        }
        let loaded = DispatchTime.now()
        let geometry = try quartzGeometry(quartz)
        guard geometry.count == document.pageCount else { throw PDFError.invalidDocument }
        let bookmarks = bookmarkCount(document.outlineRoot)
        let described = DispatchTime.now()
        var cache = FrameCache()
        let first = FrameKey(page: 0, width: 1000)
        let firstBytes = byteCount(try cache.access(first, on: document, render: render).0)
        let ready = DispatchTime.now()
        let cases = [
            ("page_7", FrameKey(page: min(6, geometry.count - 1), width: 1000)),
            ("last_page", FrameKey(page: geometry.count - 1, width: 1000)),
            ("zoom", FrameKey(page: 0, width: 2400)),
            ("thumbnail", FrameKey(page: 0, width: 148)),
            ("revisit", first),
        ]
        let samples: [[String: Any]] = try cases.map { name, key in
            let started = DispatchTime.now()
            let (raster, hit) = try cache.access(key, on: document, render: render)
            return ["name": name, "page": key.page + 1, "render_ms": milliseconds(since: started),
                    "width": raster.width, "height": raster.height, "frame_bytes": byteCount(raster), "cache_hit": hit]
        }
        let comparison: Any = compareEager ? try compareGeometry(bytes) as Any : NSNull()
        return ["schema_version": 1, "scope": "headless_reader_engine", "engine": "pdfkit",
                "input_bytes": bytes.count, "pages": geometry.count, "bookmarks": bookmarks,
                "bind_ms": 0, "read_ms": milliseconds(since: start, until: read),
                "load_ms": milliseconds(since: read, until: loaded),
                "metadata_ms": milliseconds(since: loaded, until: described),
                "first_render_ms": milliseconds(since: described, until: ready),
                "first_page_ready_ms": milliseconds(since: start, until: ready), "first_frame_bytes": firstBytes,
                "cache_bytes": cache.bytesUsed, "cache_budget_bytes": cacheBudget, "samples": samples,
                "comparison": comparison]
    }

    private static func byteCount(_ raster: CGContext) -> Int { raster.bytesPerRow * raster.height }

    private static func milliseconds(since start: DispatchTime, until end: DispatchTime = .now()) -> Double {
        Double(end.uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000
    }

    private static func quartzGeometry(_ document: CGPDFDocument) throws -> [PageGeometry] {
        try (0..<document.numberOfPages).map { index in
            guard let page = document.page(at: index + 1) else { throw PDFError.invalidDocument }
            return try PageGeometry(box: page.getBoxRect(.cropBox), rotation: Int(page.rotationAngle),
                                    unit: PhysicalPDF.unit(of: page))
        }
    }

    private static func compareGeometry(_ bytes: Data) throws -> [String: Any] {
        guard let provider = CGDataProvider(data: bytes as CFData), let quartz = CGPDFDocument(provider),
              let pdfKit = PDFDocument(data: bytes), !pdfKit.isLocked else { throw PDFError.invalidDocument }
        let lazyStart = DispatchTime.now()
        let lazySizes = try quartzGeometry(quartz)
        let lazyTime = milliseconds(since: lazyStart)
        let eagerStart = DispatchTime.now()
        let eagerSizes = try (0..<pdfKit.pageCount).map { index in
            guard let page = pdfKit.page(at: index) else { throw PDFError.invalidDocument }
            return try PageGeometry(box: page.bounds(for: .cropBox), rotation: page.rotation,
                                    unit: PhysicalPDF.unit(of: page.pageRef))
        }
        let eagerTime = milliseconds(since: eagerStart)
        let mismatches: [[String: Any]] = zip(lazySizes, eagerSizes).enumerated().compactMap { index, pair in
            let metadata = pair.0.values
            let loaded = pair.1.values
            guard zip(metadata, loaded).contains(where: { abs($0 - $1) > 0.01 }) else { return nil }
            return ["page": index + 1, "metadata": metadata, "loaded": loaded]
        }
        return ["lazy_page_sizes_ms": lazyTime, "eager_page_sizes_ms": eagerTime,
                "geometry_matches_loaded": mismatches.isEmpty && lazySizes.count == eagerSizes.count,
                "mismatches": mismatches]
    }

    private static func bookmarkCount(_ root: PDFOutline?) -> Int {
        guard let root else { return 0 }
        var pending = [root]
        var visited: [ObjectIdentifier: PDFOutline] = [:]
        while let outline = pending.popLast() {
            if visited.updateValue(outline, forKey: ObjectIdentifier(outline)) == nil {
                pending.append(contentsOf: (0..<outline.numberOfChildren).compactMap(outline.child(at:)))
            }
        }
        return max(0, visited.count - 1)
    }
}
