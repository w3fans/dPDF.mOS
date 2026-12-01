import CoreGraphics

enum MarkImageCleanup {
    static func pdfCompatibleImage(_ image: CGImage) -> CGImage? {
        if image.bitsPerComponent <= 8 { return image }
        return rgbaCanvas(for: image)?.makeImage()
    }

    static func removeWhite(from image: CGImage) -> CGImage? {
        guard let canvas = rgbaCanvas(for: image),
              let bytes = canvas.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
        for offset in stride(from: 0, to: image.width * image.height * 4, by: 4) {
            // Moving the shared white contribution from premultiplied RGB into
            // transparency preserves the original composition on white paper.
            let white = min(bytes[offset], bytes[offset + 1], bytes[offset + 2], bytes[offset + 3])
            bytes[offset] -= white
            bytes[offset + 1] -= white
            bytes[offset + 2] -= white
            bytes[offset + 3] -= white
        }
        return canvas.makeImage()
    }

    private static func rgbaCanvas(for image: CGImage) -> CGContext? {
        let width = image.width
        let height = image.height
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let canvas = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                     bytesPerRow: width * 4, space: space,
                                     bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue |
                                         CGBitmapInfo.byteOrder32Big.rawValue) else { return nil }
        canvas.setBlendMode(.copy)
        canvas.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))

        return canvas
    }
}
