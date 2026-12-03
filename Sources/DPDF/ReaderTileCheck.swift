import Darwin
import PDFKit

enum ReaderTileCheck {
    // Keep a sampling margin for Quartz's image interpolation.
    private static let overlap = 64

    enum Failure: LocalizedError {
        case budget, mismatch

        var errorDescription: String? {
            switch self {
            case .budget: return "Tile oracle dimensions/rotation exceed the diagnostic budget."
            case .mismatch: return "Detail tiles differ from the native full-page reference."
            }
        }
    }

    private struct Comparison {
        var changed = 0
        var maxDelta = 0
        var changedAlpha = 0
        var largerDelta = 0
        var nonEdge = 0
        var unexplained = 0

        mutating func record(full: CGContext, raster: CGContext, region: ReaderRaster.Region,
                             core: ReaderRaster.Region) throws {
            defer { withExtendedLifetime((full, raster)) {} }
            let width = full.width
            let height = full.height
            let reference = try ReaderRaster.pixels(in: full).bindMemory(to: UInt32.self)
            let actual = try ReaderRaster.pixels(in: raster).bindMemory(to: UInt32.self)
            guard let ref = reference.baseAddress, let pixels = actual.baseAddress else { throw ReaderRaster.RasterError.pixels }
            for y in core.y..<(core.y + core.height) {
                let row = y * width
                let tileRow = (y - region.y) * raster.width - region.x
                if memcmp(ref + (row + core.x), pixels + (tileRow + core.x), core.width * 4) == 0 { continue }
                for x in core.x..<(core.x + core.width) {
                    let storedReference = ref[row + x]
                    let storedActual = pixels[tileRow + x]
                    guard storedReference != storedActual else { continue }
                    let a = UInt32(bigEndian: storedReference)
                    let b = UInt32(bigEndian: storedActual)
                    let alpha = abs(Int(a & 255) - Int(b & 255))
                    let delta = max(alpha, Self.rgbDelta(a, b))
                    changed += 1
                    maxDelta = max(maxDelta, delta)
                    if alpha != 0 { changedAlpha += 1 }
                    if delta > 1 { largerDelta += 1 }

                    var edge = false
                    var explained = delta <= 2
                    for ny in max(0, y - 1)...min(height - 1, y + 1) {
                        for nx in max(0, x - 1)...min(width - 1, x + 1) {
                            let neighbor = UInt32(bigEndian: ref[ny * width + nx])
                            edge = edge || Self.rgbDelta(a, neighbor) >= 8
                            explained = explained || (Self.rgbDelta(b, neighbor) <= 2
                                && abs(Int(b & 255) - Int(neighbor & 255)) <= 2)
                        }
                    }
                    if !edge { nonEdge += 1 }
                    if !explained { unexplained += 1 }
                }
            }
        }

        private static func rgbDelta(_ a: UInt32, _ b: UInt32) -> Int {
            max(abs(Int(a >> 24) - Int(b >> 24)),
                abs(Int((a >> 16) & 255) - Int((b >> 16) & 255)),
                abs(Int((a >> 8) & 255) - Int((b >> 8) & 255)))
        }

        var fields: [String: Any] {
            ["changed_pixels": changed, "max_channel_delta": maxDelta, "alpha_changed_pixels": changedAlpha,
             "larger_delta_pixels": largerDelta, "non_edge_changed_pixels": nonEdge, "unexplained_pixels": unexplained]
        }
    }

    static func validate(width: Int, height: Int, turn: Int) throws {
        guard (1...8192).contains(width), (1...8192).contains(height), width * height <= 16_777_216,
              (0...3).contains(turn) else { throw Failure.budget }
    }

    static func measure(_ page: PDFPage, width: Int, height: Int, turn: Int, output: URL?,
                        protecting sources: [PDFSource]) throws -> (report: [String: Any], exact: Bool) {
        try validate(width: width, height: height, turn: turn)
        if let output { try PDFSource.check(output, against: sources) }
        let canvas = ReaderRaster.Region(x: 0, y: 0, width: width, height: height)
        let full = try ReaderRaster.render(page, width: width, height: height, turn: turn, region: canvas)
        // A turned tile briefly holds the sampled raster and its rotated copy.
        // Both must fit within the existing 512 × 512 RGBA tile budget.
        let buffers = turn == 0 ? 1 : 2
        let tileSide = turn == 0 ? 512 : 360
        let edge = tileSide - 2 * overlap
        var tiles = 0
        var peakBytes = 0
        var comparison = Comparison()
        for y in stride(from: 0, to: height, by: edge) {
            for x in stride(from: 0, to: width, by: edge) {
                let core = ReaderRaster.Region(x: x, y: y, width: min(edge, width - x), height: min(edge, height - y))
                let left = max(0, x - overlap)
                let top = max(0, y - overlap)
                let tile = ReaderRaster.Region(x: left, y: top, width: min(width, x + core.width + overlap) - left,
                                               height: min(height, y + core.height + overlap) - top)
                let raster = try ReaderRaster.render(page, width: width, height: height, turn: turn, region: tile)
                try comparison.record(full: full, raster: raster, region: tile, core: core)
                tiles += 1
                peakBytes = max(peakBytes, raster.bytesPerRow * raster.height * buffers)
            }
        }
        var controls: [[String: Any]] = []
        if comparison.changed != 0 {
            for offset in [1, 127, 509] where width > offset && height > offset {
                let region = ReaderRaster.Region(x: offset, y: offset, width: width - offset, height: height - offset)
                let raster = try ReaderRaster.render(page, width: width, height: height, turn: turn, region: region)
                var control = Comparison()
                try control.record(full: full, raster: raster, region: region, core: region)
                var fields = control.fields
                fields["offset"] = offset
                fields["width"] = region.width
                fields["height"] = region.height
                controls.append(fields)
            }
        }
        if let output { try PDFSource.write(ReaderRaster.ppm(full), to: output, protecting: sources) }

        let edgeLimit = width * height / 10_000
        let rasterLimit = width * height / 500
        var report = comparison.fields
        report.merge([
            "schema": 1, "scope": "bounded_native_tile_stitch_oracle", "engine": "pdfkit",
            "width": width, "height": height, "rotation": turn, "tiles": tiles,
            "peak_tile_bytes": peakBytes, "forms_enabled": true,
            "native_edge_quantization_limit_pixels": edgeLimit,
            "within_native_edge_quantization": comparison.changed <= edgeLimit && comparison.changedAlpha == 0
                && comparison.largerDelta == 0 && comparison.nonEdge == 0,
            "native_raster_limit_pixels": rasterLimit,
            "within_native_raster_tolerance": comparison.changed <= rasterLimit && comparison.changedAlpha == 0
                && comparison.nonEdge == 0 && comparison.unexplained == 0,
            "native_origin_controls": controls,
        ]) { _, diagnostic in diagnostic }
        return (report, comparison.changed == 0)
    }
}
