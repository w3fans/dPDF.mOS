import CoreGraphics

struct MarkImageAdjustments: Codable, Equatable {
    // Pixel coordinates measured from the top left of the original.
    var crop: CGRect
    // Older saved crops used a downsampled original and omitted this field.
    var sourceLongestSide: Int?
    var deskew = 0.0
    var removeWhite = false
    var white = 255
    var black = 0

    init(image: CGImage) {
        crop = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        sourceLongestSide = max(image.width, image.height)
    }

    init(crop: CGRect, deskew: Double, removeWhite: Bool, white: Int, black: Int) {
        self.crop = crop
        self.deskew = deskew
        self.removeWhite = removeWhite
        self.white = white
        self.black = black
    }

    func hasSameCleanup(as other: Self) -> Bool {
        crop == other.crop && deskew == other.deskew && removeWhite == other.removeWhite
            && white == other.white && black == other.black
    }

    func render(_ image: CGImage) -> CGImage? {
        let full = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        guard crop.size.width > 0, crop.size.height > 0, crop == crop.integral, full.contains(crop),
              (-15...15).contains(deskew), (1...255).contains(white), (0..<white).contains(black),
              let cropped = crop == full ? image : image.cropping(to: crop) else { return nil }
        let prepared = removeWhite ? MarkImageCleanup.removeWhite(from: cropped, white: white, black: black) : cropped
        guard let prepared else { return nil }
        return abs(deskew) > 0.001 ? MarkImageCleanup.deskew(prepared, degrees: deskew) : prepared
    }
}

enum MarkImageCleanup {
    static func containsInk(_ image: CGImage) -> Bool {
        guard let canvas = rgbaCanvas(for: image),
              let bytes = canvas.data?.assumingMemoryBound(to: UInt8.self) else { return false }
        return stride(from: 3, to: image.width * image.height * 4, by: 4).contains { bytes[$0] != 0 }
    }

    static func pdfCompatibleImage(_ image: CGImage) -> CGImage? {
        if image.bitsPerComponent <= 8 { return image }
        return rgbaCanvas(for: image)?.makeImage()
    }

    static func removeWhite(from image: CGImage, white: Int = 255, black: Int = 0) -> CGImage? {
        guard let canvas = rgbaCanvas(for: image),
              let bytes = canvas.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
        guard white > black else { return nil }
        if white == 255, black == 0 {
            for offset in stride(from: 0, to: image.width * image.height * 4, by: 4) {
                let matte = min(bytes[offset], bytes[offset + 1], bytes[offset + 2], bytes[offset + 3])
                for channel in offset..<(offset + 4) { bytes[channel] -= matte }
            }
            return canvas.makeImage()
        }
        let span = Double(white - black)
        for offset in stride(from: 0, to: image.width * image.height * 4, by: 4) {
            let alpha = Double(bytes[offset + 3])
            if alpha == 0 { continue }
            let darkest = Double(min(bytes[offset], bytes[offset + 1], bytes[offset + 2])) * 255 / alpha
            let ink = min(1, max(0, (Double(white) - darkest) / span))
            let newAlpha = (alpha * ink).rounded()
            let matte = alpha * (1 - ink)
            for channel in offset..<(offset + 3) {
                bytes[channel] = UInt8(min(newAlpha, max(0, (Double(bytes[channel]) - matte).rounded())))
            }
            bytes[offset + 3] = UInt8(newAlpha)
        }
        return canvas.makeImage()
    }

    private static func rgbaCanvas(for image: CGImage) -> CGContext? {
        guard let canvas = rgbaCanvas(width: image.width, height: image.height) else { return nil }
        canvas.setBlendMode(.copy)
        canvas.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return canvas
    }

    static func deskew(_ image: CGImage, degrees: Double) -> CGImage? {
        // The studio's positive angle turns clockwise on the displayed image.
        let angle = -degrees * .pi / 180
        let original = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        let rotated = original.applying(CGAffineTransform(rotationAngle: angle))
        let width = Int(ceil(rotated.width))
        let height = Int(ceil(rotated.height))
        guard width > 0, height > 0, width <= 32_000_000 / height,
              let canvas = rgbaCanvas(width: width, height: height) else { return nil }
        canvas.translateBy(x: CGFloat(width) / 2, y: CGFloat(height) / 2)
        canvas.rotate(by: angle)
        canvas.interpolationQuality = .high
        canvas.draw(image, in: original.offsetBy(dx: -original.midX, dy: -original.midY))
        return canvas.makeImage()
    }

    private static func rgbaCanvas(width: Int, height: Int) -> CGContext? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let canvas = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                     bytesPerRow: width * 4, space: space,
                                     bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue |
                                         CGBitmapInfo.byteOrder32Big.rawValue) else { return nil }
        return canvas
    }
}
