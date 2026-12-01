import CoreGraphics

enum MarkImageCleanup {
    static func removeWhite(from image: CGImage) -> CGImage? {
        let width = image.width
        let height = image.height
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let canvas = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                     bytesPerRow: width * 4, space: space,
                                     bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue |
                                         CGBitmapInfo.byteOrder32Big.rawValue),
              let bytes = canvas.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
        canvas.setBlendMode(.copy)
        canvas.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))

        for offset in stride(from: 0, to: width * height * 4, by: 4) {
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
}
