import PDFKit

// The shared catalog measures from the top left of the source's rotated crop.
// The native annotation rectangle stays in unrotated PDF page coordinates.
struct ReviewGeometry {
    let normalized: CGRect
    let quad: [NSValue]

    init(rectangle: CGRect, on page: PDFPage) {
        let crop = page.bounds(for: .cropBox)
        let sourceRotation = page.pageRef.map { Int($0.rotationAngle) } ?? page.rotation
        let rotation = (sourceRotation % 360 + 360) % 360
        let x = (rectangle.minX - crop.minX) / crop.width
        let y = (rectangle.minY - crop.minY) / crop.height
        let w = rectangle.width / crop.width
        let h = rectangle.height / crop.height
        let upperLeft = CGPoint(x: 0, y: rectangle.height)
        let upperRight = CGPoint(x: rectangle.width, y: rectangle.height)
        let lowerLeft = CGPoint.zero
        let lowerRight = CGPoint(x: rectangle.width, y: 0)
        let points: [CGPoint]
        switch rotation {
        case 90:
            normalized = CGRect(x: y, y: x, width: h, height: w)
            points = [lowerLeft, upperLeft, lowerRight, upperRight]
        case 180:
            normalized = CGRect(x: max(0, 1 - x - w), y: y, width: w, height: h)
            points = [lowerRight, lowerLeft, upperRight, upperLeft]
        case 270:
            normalized = CGRect(x: max(0, 1 - y - h), y: max(0, 1 - x - w), width: h, height: w)
            points = [upperRight, lowerRight, upperLeft, lowerLeft]
        default:
            normalized = CGRect(x: x, y: max(0, 1 - y - h), width: w, height: h)
            points = [upperLeft, upperRight, lowerLeft, lowerRight]
        }
        quad = points.map { NSValue(point: $0) }
    }
}
