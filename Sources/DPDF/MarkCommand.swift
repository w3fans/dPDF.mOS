import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

enum MarkCommand {
    static let usage = "--marks list [LIBRARY] | import IMAGE NAME TYPE [LIBRARY] [SETTINGS.json]"
        + " | size ID WIDTH_MM HEIGHT_MM [LIBRARY] [locked|free] | clean IMAGE OUTPUT.png [SETTINGS.json]"

    private struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    static func run(_ arguments: [String]) throws {
        let result: Any
        switch (arguments[0], arguments.count) {
        case ("list", 1...2):
            let library = try library(arguments, pathIndex: 1)
            let entries = try library.entries(strict: true).map { try library.asset(for: $0) }
            result = try entries.sorted { ($0.name.lowercased(), $0.id) < ($1.name.lowercased(), $1.id) }.map { try $0.json() }
        case ("size", 4...6):
            guard MarkAsset.isAssetID(arguments[1]), let width = Double(arguments[2]), let height = Double(arguments[3])
            else { throw Failure(message: "Enter an asset ID and dimensions between 0.1 and 300 mm.") }
            let aspect = arguments.count == 6 ? arguments[5] : "locked"
            guard aspect == "locked" || aspect == "free" else { throw Failure(message: "Aspect option must be locked or free.") }
            let library = try library(arguments, pathIndex: 4)
            result = try library.setAssetSize(id: arguments[1], width: width, height: height, locked: aspect == "locked").json()
        case ("clean", 3...4):
            let source = try ImagePageSource(url: URL(fileURLWithPath: arguments[1]))
            let destination = URL(fileURLWithPath: arguments[2])
            let (settings, protected) = try readSettings(arguments, index: 3)
            let sources = [source.source] + protected
            try PDFSource.check(destination, against: sources)
            let cleaned = try prepare(source, settings: settings)
            try PDFSource.write(try png(cleaned), to: destination, protecting: sources)
            result = ["cleaned": arguments[2]]
        case ("import", 4...6):
            let name = arguments[2].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, arguments[2].utf8.count <= 256 else {
                throw Failure(message: "Enter a mark name from 1 to 256 bytes.")
            }
            let kind = arguments[3]
            guard SavedMark.kinds.map({ $0.lowercased() }).contains(kind) else {
                throw Failure(message: "Mark type must be signature, stamp, initials or other.")
            }
            let library = try library(arguments, pathIndex: 4)
            let source = try ImagePageSource(url: URL(fileURLWithPath: arguments[1]))
            let (settings, _) = try readSettings(arguments, index: 5)
            let cleaned = try prepare(source, settings: settings)
            let ratio = Double(cleaned.width) / Double(cleaned.height)
            let width = min(45, 100 * ratio)
            let id = "asset-" + UUID().uuidString.lowercased()
            let asset = MarkAsset(id: id, name: name, kind: kind, notes: "", sourceFormat: MarkLibrary.imageFormat(source.bytes),
                                  pixels: [cleaned.width, cleaned.height], preferredWidthMM: width,
                                  preferredHeightMM: width / ratio, aspectLocked: true, cleanup: settings,
                                  importedAt: MarkAsset.timestamp(Date()))
            try library.publish(asset, original: source.bytes, cleaned: try png(cleaned), thumbnail: try thumbnail(cleaned))
            result = try asset.json()
        default:
            throw Failure(message: "Usage: dPDF " + usage)
        }
        let bytes = try JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys])
        FileHandle.standardOutput.write(bytes + Data("\n".utf8))
    }

    private static func library(_ arguments: [String], pathIndex: Int) throws -> MarkLibrary {
        if arguments.indices.contains(pathIndex) {
            return MarkLibrary(root: URL(fileURLWithPath: arguments[pathIndex], isDirectory: true),
                               requirePrivateRoot: false)
        }
        return try MarkLibrary.local()
    }

    private static func readSettings(_ arguments: [String], index: Int) throws -> (MarkAssetSettings, [PDFSource]) {
        guard arguments.indices.contains(index) else { return (.standard, []) }
        let url = URL(fileURLWithPath: arguments[index])
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let source = try PDFSource(url: url, descriptor: handle.fileDescriptor)
        guard let data = try handle.read(upToCount: 65_537), data.count <= 65_536 else {
            throw Failure(message: "Cleanup settings are empty or too large.")
        }
        return (try JSONDecoder().decode(MarkAssetSettings.self, from: data), [source])
    }

    private static func prepare(_ source: ImagePageSource, settings: MarkAssetSettings) throws -> CGImage {
        let image = try source.decodedImage(maxPixels: 32_000_000)
        let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        guard max(image.width, image.height) <= 16_000,
              let cleaned = settings.adjustments(fullImage: bounds).render(image) else {
            throw Failure(message: "Use a crop inside the image, deskew from −15 to 15 degrees, and a white level above black.")
        }
        guard MarkImageCleanup.containsInk(cleaned) else {
            throw Failure(message: "Cleanup removed all ink. Adjust crop or white level.")
        }
        return cleaned
    }

    private static func png(_ image: CGImage) throws -> Data {
        let data = NSMutableData()
        guard let encoder = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
            throw MarkLibraryError.unavailable
        }
        CGImageDestinationAddImage(encoder, image, nil)
        guard CGImageDestinationFinalize(encoder) else { throw MarkLibraryError.unavailable }
        return data as Data
    }

    private static func thumbnail(_ image: CGImage) throws -> Data {
        let factor = min(1, 160 / Double(image.width), 100 / Double(image.height))
        let width = max(1, Int((Double(image.width) * factor).rounded()))
        let height = max(1, Int((Double(image.height) * factor).rounded()))
        guard let canvas = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                     space: CGColorSpaceCreateDeviceRGB(),
                                     bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            throw MarkLibraryError.unavailable
        }
        canvas.interpolationQuality = .high
        canvas.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let output = canvas.makeImage() else { throw MarkLibraryError.unavailable }
        return try png(output)
    }
}
