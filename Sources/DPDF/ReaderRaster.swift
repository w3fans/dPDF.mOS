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
        let size = try displayedSize(page)
        let format = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        guard let raster = CGContext(data: nil, width: region.width, height: region.height, bitsPerComponent: 8,
                                     bytesPerRow: region.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                     bitmapInfo: format) else { throw RasterError.allocation }
        raster.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        raster.fill(CGRect(x: 0, y: 0, width: region.width, height: region.height))
        // Device regions start at the canvas's top left. Quartz draws from the bottom left.
        raster.translateBy(x: CGFloat(-region.x), y: CGFloat(region.y + region.height - height))
        switch turn {
        case 1:
            raster.concatenate(CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: CGFloat(height)))
        case 2:
            raster.concatenate(CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: CGFloat(width), ty: CGFloat(height)))
        case 3:
            raster.concatenate(CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: CGFloat(width), ty: 0))
        default: break
        }
        let sideways = turn % 2 != 0
        raster.scaleBy(x: CGFloat(sideways ? height : width) / size.width,
                       y: CGFloat(sideways ? width : height) / size.height)
        page.draw(with: .cropBox, to: raster)
        return raster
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
