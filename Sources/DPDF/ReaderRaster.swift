import AppKit
import PDFKit

enum ReaderRaster {
    struct Region {
        let x: Int
        let y: Int
        let width: Int
        let height: Int
    }

    enum RasterError: LocalizedError {
        case geometry, allocation, pixels

        var errorDescription: String? {
            switch self {
            case .geometry: return "Invalid PDF page geometry."
            case .allocation: return "Could not render the PDF page."
            case .pixels: return "Could not read the rendered PDF page."
            }
        }
    }

    static func render(_ page: PDFPage, width requestedWidth: Int) throws -> CGContext {
        let size = try displayedSize(page)
        let width = max(1, Int(min(CGFloat(requestedWidth), 4096 * (size.width / size.height)).rounded()))
        let height = max(1, Int(min(4096, CGFloat(requestedWidth) * (size.height / size.width)).rounded()))
        return try render(page, width: width, height: height, turn: 0,
                          region: Region(x: 0, y: 0, width: width, height: height))
    }

    static func render(_ page: PDFPage, width: Int, height: Int, turn: Int, region: Region) throws -> CGContext {
        let format = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        func context(_ region: Region) throws -> CGContext {
            guard let raster = CGContext(data: nil, width: region.width, height: region.height, bitsPerComponent: 8,
                                         bytesPerRow: region.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                         bitmapInfo: format) else { throw RasterError.allocation }
            return raster
        }
        let sideways = turn % 2 != 0
        let canvasWidth = sideways ? height : width
        let canvasHeight = sideways ? width : height
        // Map the tile into the unturned canvas so every draw samples PDFKit in
        // the same orientation. Rotating the drawing context can change Quartz's
        // interpolation at the same device coordinate between a tile and a page.
        let input: Region
        switch turn {
        case 1: input = Region(x: region.y, y: width - region.x - region.width, width: region.height, height: region.width)
        case 2: input = Region(x: width - region.x - region.width, y: height - region.y - region.height,
                               width: region.width, height: region.height)
        case 3: input = Region(x: height - region.y - region.height, y: region.x, width: region.height, height: region.width)
        default: input = region
        }
        let size = try displayedSize(page)
        let raster = try context(input)
        raster.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        raster.fill(CGRect(x: 0, y: 0, width: input.width, height: input.height))
        raster.translateBy(x: CGFloat(-input.x), y: CGFloat(input.y + input.height - canvasHeight))
        raster.scaleBy(x: CGFloat(canvasWidth) / size.width, y: CGFloat(canvasHeight) / size.height)
        page.draw(with: .cropBox, to: raster)
        guard turn != 0 else { return raster }

        // A quarter turn is a pixel permutation once the page has been sampled.
        let output = try context(region)
        defer { withExtendedLifetime(raster) {} }
        guard let source = raster.data?.assumingMemoryBound(to: UInt32.self),
              let target = output.data?.assumingMemoryBound(to: UInt32.self) else { throw RasterError.pixels }
        for y in 0..<region.height {
            for x in 0..<region.width {
                let position: Int
                switch turn {
                case 1: position = (region.width - 1 - x) * input.width + y
                case 2: position = (region.height - 1 - y) * input.width + region.width - 1 - x
                default: position = x * input.width + region.height - 1 - y
                }
                target[y * region.width + x] = source[position]
            }
        }
        return output
    }

    private static func displayedSize(_ page: PDFPage) throws -> CGSize {
        let crop = page.bounds(for: .cropBox)
        let sideways = page.rotation % 180 != 0
        let size = CGSize(width: sideways ? crop.height : crop.width, height: sideways ? crop.width : crop.height)
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else {
            throw RasterError.geometry
        }
        return size
    }

    static func pixels(in raster: CGContext) throws -> UnsafeRawBufferPointer {
        guard let data = raster.data else { throw RasterError.pixels }
        return UnsafeRawBufferPointer(start: data, count: raster.bytesPerRow * raster.height)
    }

    static func ppm(_ raster: CGContext) throws -> Data {
        defer { withExtendedLifetime(raster) {} }
        let rgba = try pixels(in: raster)
        var output = Data("P6\n\(raster.width) \(raster.height)\n255\n".utf8)
        var rgb = Data(count: raster.width * raster.height * 3)
        rgb.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
            for index in 0..<(raster.width * raster.height) {
                bytes[index * 3] = rgba[index * 4]
                bytes[index * 3 + 1] = rgba[index * 4 + 1]
                bytes[index * 3 + 2] = rgba[index * 4 + 2]
            }
        }
        output.append(rgb)
        return output
    }

    static func ppm(view: NSView) throws -> Data {
        guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { throw RasterError.pixels }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        guard let image = bitmap.cgImage,
              let raster = CGContext(data: nil, width: bitmap.pixelsWide, height: bitmap.pixelsHigh,
                                     bitsPerComponent: 8, bytesPerRow: bitmap.pixelsWide * 4,
                                     space: CGColorSpaceCreateDeviceRGB(),
                                     bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue)
        else { throw RasterError.allocation }
        raster.draw(image, in: CGRect(x: 0, y: 0, width: bitmap.pixelsWide, height: bitmap.pixelsHigh))
        return try ppm(raster)
    }
}
