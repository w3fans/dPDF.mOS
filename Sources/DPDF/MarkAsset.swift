import Foundation
import CoreGraphics

struct MarkAssetSettings: Codable {
    struct Crop: Codable {
        let x: UInt32
        let y: UInt32
        let width: UInt32
        let height: UInt32

        var rectangle: CGRect { CGRect(x: Int(x), y: Int(y), width: Int(width), height: Int(height)) }
    }

    var crop: Crop?
    let deskewDegrees: Double
    let removeWhite: Bool
    let whiteLevel: UInt8
    let blackLevel: UInt8

    enum CodingKeys: String, CodingKey {
        case crop
        case deskewDegrees = "deskew_degrees"
        case removeWhite = "remove_white"
        case whiteLevel = "white_level"
        case blackLevel = "black_level"
    }

    static let standard = Self(crop: nil, deskewDegrees: 0, removeWhite: true, whiteLevel: 245, blackLevel: 0)

    func adjustments(fullImage: CGRect) -> MarkImageAdjustments {
        MarkImageAdjustments(crop: crop?.rectangle ?? fullImage, deskew: deskewDegrees,
                             removeWhite: removeWhite, white: Int(whiteLevel), black: Int(blackLevel))
    }

    init(adjustments: MarkImageAdjustments?) {
        guard let adjustments else {
            self = Self(crop: nil, deskewDegrees: 0, removeWhite: false, whiteLevel: 255, blackLevel: 0)
            return
        }
        let rectangle = adjustments.crop
        if let x = UInt32(exactly: rectangle.minX), let y = UInt32(exactly: rectangle.minY),
           let width = UInt32(exactly: rectangle.width), let height = UInt32(exactly: rectangle.height) {
            crop = Crop(x: x, y: y, width: width, height: height)
        }
        deskewDegrees = adjustments.deskew
        removeWhite = adjustments.removeWhite
        whiteLevel = UInt8(clamping: adjustments.white)
        blackLevel = UInt8(clamping: adjustments.black)
    }

    private init(crop: Crop?, deskewDegrees: Double, removeWhite: Bool, whiteLevel: UInt8, blackLevel: UInt8) {
        self.crop = crop
        self.deskewDegrees = deskewDegrees
        self.removeWhite = removeWhite
        self.whiteLevel = whiteLevel
        self.blackLevel = blackLevel
    }
}

struct MarkAsset: Codable {
    var schemaVersion = 1
    let id: String
    let name: String
    let kind: String
    let notes: String
    let sourceFormat: String
    let pixels: [Int]
    var preferredWidthMM: Double
    var preferredHeightMM: Double
    var aspectLocked: Bool
    let cleanup: MarkAssetSettings
    let importedAt: UInt64
    var lastUsedAt: UInt64?

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case id, name, kind, notes
        case sourceFormat = "source_format"
        case pixels
        case preferredWidthMM = "preferred_width_mm"
        case preferredHeightMM = "preferred_height_mm"
        case aspectLocked = "aspect_locked"
        case cleanup
        case importedAt = "imported_at"
        case lastUsedAt = "last_used_at"
    }

    static func isAssetID(_ id: String) -> Bool {
        id.hasPrefix("asset-") && id.utf8.count <= 64 && id.utf8.allSatisfy {
            $0 == 45 || (48...57).contains($0) || (65...90).contains($0)
                || $0 == 95 || (97...122).contains($0)
        }
    }

    var isValid: Bool {
        schemaVersion == 1 && Self.isAssetID(id) && name.utf8.count <= 256 && notes.utf8.count <= 4096
            && SavedMark.kinds.contains(kind.capitalized) && kind == kind.lowercased()
            && pixels.count == 2 && pixels[0] > 0 && pixels[1] > 0 && pixels[0] <= 32_000_000 / pixels[1]
            && (0.1...300).contains(preferredWidthMM) && (0.1...300).contains(preferredHeightMM)
    }

    static func defaultWidthMM(heightPerWidth: Double) -> Double {
        min(45, 100 / heightPerWidth)
    }

    static func supportsSize(width: Double, height: Double) -> Bool {
        (0.1...300).contains(width) && (0.1...300).contains(height)
    }

    mutating func setSize(width: Double, height: Double, locked: Bool) throws {
        guard Self.supportsSize(width: width, height: height) else { throw MarkLibraryError.invalidSize }
        let ratio = Double(pixels[0]) / Double(pixels[1])
        guard !locked || abs(width / height / ratio - 1) <= 0.01 else { throw MarkLibraryError.invalidAspect }
        preferredWidthMM = width
        preferredHeightMM = height
        aspectLocked = locked
    }

    static func timestamp(_ date: Date) -> UInt64 {
        UInt64(clamping: Int64(max(0, min(date.timeIntervalSince1970, 253_402_300_799))))
    }

    func json() throws -> [String: Any] {
        let data = try JSONEncoder().encode(self)
        guard var result = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw MarkLibraryError.unavailable
        }
        if lastUsedAt == nil { result[CodingKeys.lastUsedAt.rawValue] = NSNull() }
        if cleanup.crop == nil, var settings = result[CodingKeys.cleanup.rawValue] as? [String: Any] {
            settings[MarkAssetSettings.CodingKeys.crop.rawValue] = NSNull()
            result[CodingKeys.cleanup.rawValue] = settings
        }
        return result
    }
}
