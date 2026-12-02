import AppKit
import Darwin
import ImageIO
import UniformTypeIdentifiers

struct SavedMark: Codable {
    let id: String
    let name: String
    let kind: String
    var widthMM: Double
    var heightMM: Double?
    let opacity: Double
    let notes: String?
    var cleanup: MarkImageAdjustments?
    var lastUsed: Date?
    var assetSettings: MarkAssetSettings?

    static let kinds = ["Signature", "Stamp", "Initials", "Other"]

    var isValid: Bool {
        !name.isEmpty && name.count <= 80 && Self.kinds.contains(kind)
            && widthMM.isFinite && widthMM > 0
            && (heightMM.map { $0.isFinite && $0 > 0 } ?? true)
            && (0...1).contains(opacity)
    }
}

struct MarkLibrary {
    let root: URL
    private let files = FileManager.default
    var requirePrivateRoot = true

    static func local() throws -> Self {
        if let location = ProcessInfo.processInfo.environment["DPDF_DATA_DIR"] {
            return Self(root: URL(fileURLWithPath: location, isDirectory: true).appendingPathComponent("marks"),
                        requirePrivateRoot: false)
        }
        let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                  appropriateFor: nil, create: false)
        return Self(root: support.appendingPathComponent("si.idz.dpdf.macos/Marks", isDirectory: true))
    }

    func entries(strict: Bool = false) throws -> [SavedMark] {
        try directories().compactMap { directory in
            let id = directory.lastPathComponent
            do {
                if MarkAsset.isAssetID(id) {
                    let asset = try readAsset(at: directory)
                    return SavedMark(id: id, name: asset.name, kind: asset.kind.capitalized,
                                     widthMM: asset.preferredWidthMM,
                                     heightMM: asset.aspectLocked ? nil : asset.preferredHeightMM,
                                     opacity: 1, notes: asset.notes, cleanup: nil,
                                     lastUsed: asset.lastUsedAt.map { Date(timeIntervalSince1970: Double($0)) },
                                     assetSettings: asset.cleanup)
                }
                guard UUID(uuidString: id) != nil else { return nil }
                return try nativeEntry(at: directory)
            } catch {
                if strict { throw error }
                return nil
            }
        }.sorted { ($0.name.localizedStandardCompare($1.name) == .orderedAscending) }
    }

    @discardableResult
    func save(_ mark: PDFMark, name: String, notes: String? = nil,
              original: (Data, MarkImageAdjustments)? = nil) throws -> SavedMark {
        let entry = SavedMark(id: UUID().uuidString, name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                              kind: mark.label, widthMM: mark.widthMM, heightMM: mark.heightMM, opacity: mark.opacity,
                              notes: notes, cleanup: original?.1, lastUsed: nil)
        guard entry.isValid else { throw MarkLibraryError.invalidName }
        try files.createDirectory(at: root, withIntermediateDirectories: true,
                                  attributes: [.posixPermissions: 0o700])
        try checkRoot()
        let staging = root.appendingPathComponent(".new-" + entry.id, isDirectory: true)
        try files.createDirectory(at: staging, withIntermediateDirectories: false,
                                  attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: staging) }

        let image = staging.appendingPathComponent("image.png")
        guard let output = CGImageDestinationCreateWithURL(image as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw MarkLibraryError.unavailable
        }
        CGImageDestinationAddImage(output, mark.image, nil)
        guard CGImageDestinationFinalize(output) else { throw MarkLibraryError.unavailable }
        _ = try ImagePageSource(url: image)
        if let (bytes, _) = original {
            try bytes.write(to: staging.appendingPathComponent("original.image"))
        }
        try writeMetadata(entry, at: staging)
        try files.moveItem(at: staging, to: directory(for: entry))
        return entry
    }

    func setDefaultSize(width: Double, height: Double?, for mark: SavedMark) throws {
        guard width.isFinite, width > 0, height.map({ $0.isFinite && $0 > 0 }) ?? true else {
            throw MarkLibraryError.invalidSize
        }
        if MarkAsset.isAssetID(mark.id) {
            _ = try updateAsset(id: mark.id) { asset in
                let derivedHeight = width * Double(asset.pixels[1]) / Double(asset.pixels[0])
                try asset.setSize(width: width, height: height ?? derivedHeight, locked: height == nil)
            }
            return
        }
        try updateNativeEntry(for: mark) {
            $0.widthMM = width
            $0.heightMM = height
        }
    }

    func recordUse(of mark: SavedMark, at date: Date = Date()) throws {
        if MarkAsset.isAssetID(mark.id) {
            _ = try updateAsset(id: mark.id) { asset in
                asset.lastUsedAt = max(asset.lastUsedAt ?? 0, MarkAsset.timestamp(date))
            }
            return
        }
        try updateNativeEntry(for: mark) { current in
            current.lastUsed = max(current.lastUsed ?? .distantPast, date)
        }
    }

    private func withMetadataLock<T>(at folder: URL, name: String, _ operation: () throws -> T) throws -> T {
        try checkRoot()
        try checkPrivateDirectory(folder)
        // The lock file stays put across atomic metadata replacements.
        let lock = folder.appendingPathComponent(name)
        let descriptor = open(lock.path, O_RDWR | O_CREAT | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw MarkLibraryError.unavailable }
        defer { close(descriptor) }
        while flock(descriptor, LOCK_EX) != 0 {
            if errno != EINTR { throw MarkLibraryError.unavailable }
        }
        return try operation()
    }

    private func nativeEntry(at folder: URL) throws -> SavedMark {
        let data = try readMetadata("mark.plist", at: folder)
        let entry = try PropertyListDecoder().decode(SavedMark.self, from: data)
        guard UUID(uuidString: entry.id) == UUID(uuidString: folder.lastPathComponent), entry.isValid
        else { throw MarkLibraryError.unavailable }
        return entry
    }

    private func updateNativeEntry(for mark: SavedMark, change: (inout SavedMark) -> Void) throws {
        let folder = directory(for: mark)
        try withMetadataLock(at: folder, name: ".metadata-lock") {
            var current = try nativeEntry(at: folder)
            change(&current)
            try writeMetadata(current, at: folder)
        }
    }

    private func decodeAsset(_ data: Data, id: String) throws -> MarkAsset {
        let asset = try JSONDecoder().decode(MarkAsset.self, from: data)
        guard asset.id == id, asset.isValid else { throw MarkLibraryError.unsupportedAsset }
        return asset
    }

    private func readAsset(at folder: URL) throws -> MarkAsset {
        try decodeAsset(readMetadata("metadata.json", at: folder), id: folder.lastPathComponent)
    }

    private func updateAsset(id: String, _ change: (inout MarkAsset) throws -> Void) throws -> MarkAsset {
        let folder = root.appendingPathComponent(id, isDirectory: true)
        return try withMetadataLock(at: folder, name: "metadata.lock") {
            let data = try readMetadata("metadata.json", at: folder)
            var asset = try decodeAsset(data, id: id)
            try change(&asset)
            guard var metadata = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { throw MarkLibraryError.unsupportedAsset }
            metadata[MarkAsset.CodingKeys.preferredWidthMM.rawValue] = asset.preferredWidthMM
            metadata[MarkAsset.CodingKeys.preferredHeightMM.rawValue] = asset.preferredHeightMM
            metadata[MarkAsset.CodingKeys.aspectLocked.rawValue] = asset.aspectLocked
            metadata[MarkAsset.CodingKeys.lastUsedAt.rawValue] = asset.lastUsedAt.map { $0 as Any } ?? NSNull()
            try writeAssetMetadata(metadata, at: folder)
            return asset
        }
    }

    func publish(_ asset: MarkAsset, original: Data, cleaned: Data, thumbnail: Data) throws {
        guard asset.isValid else { throw MarkLibraryError.unsupportedAsset }
        try files.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try checkRoot()
        let staging = root.appendingPathComponent(".import-" + asset.id, isDirectory: true)
        try files.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: staging) }
        try original.write(to: staging.appendingPathComponent("original"))
        try cleaned.write(to: staging.appendingPathComponent("cleaned.png"))
        try thumbnail.write(to: staging.appendingPathComponent("thumbnail.png"))
        try writeAsset(asset, at: staging)
        try files.moveItem(at: staging, to: root.appendingPathComponent(asset.id, isDirectory: true))
    }

    func asset(for mark: SavedMark) throws -> MarkAsset {
        if MarkAsset.isAssetID(mark.id) { return try readAsset(at: directory(for: mark)) }
        let prepared = try image(for: mark)
        let pixels = try prepared.decodedImage(maxPixels: 32_000_000)
        let archive = try original(for: mark)
        let source = archive ?? prepared
        let created = try directory(for: mark).resourceValues(forKeys: [.creationDateKey]).creationDate
        return MarkAsset(id: "asset-" + mark.id, name: mark.name, kind: mark.kind.lowercased(),
                         notes: mark.notes ?? "", sourceFormat: Self.imageFormat(source.bytes),
                         pixels: [pixels.width, pixels.height], preferredWidthMM: mark.widthMM,
                         preferredHeightMM: mark.heightMM ?? mark.widthMM * Double(pixels.height) / Double(pixels.width),
                         aspectLocked: mark.heightMM == nil, cleanup: MarkAssetSettings(adjustments: mark.cleanup),
                         importedAt: created.map(MarkAsset.timestamp) ?? 0, lastUsedAt: mark.lastUsed.map(MarkAsset.timestamp))
    }

    func setAssetSize(id: String, width: Double, height: Double, locked: Bool) throws -> MarkAsset {
        guard MarkAsset.isAssetID(id) else { throw MarkLibraryError.unavailable }
        let portable = root.appendingPathComponent(id, isDirectory: true)
        let legacyID = String(id.dropFirst("asset-".count))
        if files.fileExists(atPath: portable.path) || UUID(uuidString: legacyID) == nil {
            return try updateAsset(id: id) { try $0.setSize(width: width, height: height, locked: locked) }
        }
        try checkRoot()
        let mark = try nativeEntry(at: root.appendingPathComponent(legacyID, isDirectory: true))
        var asset = try asset(for: mark)
        try asset.setSize(width: width, height: height, locked: locked)
        try setDefaultSize(width: width, height: locked ? nil : height, for: mark)
        if locked { asset.preferredHeightMM = width * Double(asset.pixels[1]) / Double(asset.pixels[0]) }
        return asset
    }

    static func imageFormat(_ bytes: Data) -> String {
        let source = CGImageSourceCreateWithData(bytes as CFData, nil)
        let type = source.flatMap { CGImageSourceGetType($0) as String? }
        switch type {
        case UTType.png.identifier: return "Png"
        case UTType.jpeg.identifier: return "Jpeg"
        default: return "Tiff"
        }
    }

    func image(for mark: SavedMark) throws -> ImagePageSource {
        try imageSource(named: MarkAsset.isAssetID(mark.id) ? "cleaned.png" : "image.png", for: mark)
    }

    func original(for mark: SavedMark) throws -> ImagePageSource? {
        if MarkAsset.isAssetID(mark.id) { return try imageSource(named: "original", for: mark) }
        guard mark.cleanup != nil else { return nil }
        return try imageSource(named: "original.image", for: mark)
    }

    private func imageSource(named name: String, for mark: SavedMark) throws -> ImagePageSource {
        try checkRoot()
        let folder = directory(for: mark)
        try checkPrivateDirectory(folder)
        let url = folder.appendingPathComponent(name)
        guard try files.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType == .typeRegular else {
            throw MarkLibraryError.unavailable
        }
        return try ImagePageSource(url: url)
    }

    private func directories() throws -> [URL] {
        guard files.fileExists(atPath: root.path) else { return [] }
        try checkRoot()
        return try files.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                                             options: [.skipsHiddenFiles]).filter { url in
            let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            return values.isDirectory == true && values.isSymbolicLink == false
        }
    }

    private func checkRoot() throws {
        try checkPrivateDirectory(root, forbiddenPermissions: requirePrivateRoot ? 0o077 : 0o022)
    }

    private func checkPrivateDirectory(_ url: URL, forbiddenPermissions: Int = 0o077) throws {
        let attributes = try files.attributesOfItem(atPath: url.path)
        guard attributes[.type] as? FileAttributeType == .typeDirectory,
              let permissions = attributes[.posixPermissions] as? NSNumber,
              permissions.intValue & forbiddenPermissions == 0 else {
            throw MarkLibraryError.unavailable
        }
    }

    private func directory(for mark: SavedMark) -> URL {
        root.appendingPathComponent(mark.id, isDirectory: true)
    }

    private func readMetadata(_ name: String, at directory: URL) throws -> Data {
        try checkPrivateDirectory(directory)
        let url = directory.appendingPathComponent(name)
        let attributes = try files.attributesOfItem(atPath: url.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              let size = attributes[.size] as? NSNumber, size.intValue <= Self.metadataLimit else {
            throw MarkLibraryError.unavailable
        }
        return try Data(contentsOf: url)
    }

    private static let metadataLimit = 64 * 1024

    private func writeAsset(_ asset: MarkAsset, at directory: URL) throws {
        try writeAssetMetadata(asset.json(), at: directory)
    }

    private func writeAssetMetadata(_ metadata: [String: Any], at directory: URL) throws {
        let data = try JSONSerialization.data(withJSONObject: metadata, options: [.prettyPrinted, .sortedKeys])
        guard data.count <= Self.metadataLimit else { throw MarkLibraryError.longNotes }
        try data.write(to: directory.appendingPathComponent("metadata.json"), options: .atomic)
    }

    private func writeMetadata(_ mark: SavedMark, at directory: URL) throws {
        let data = try PropertyListEncoder().encode(mark)
        guard data.count <= Self.metadataLimit else { throw MarkLibraryError.longNotes }
        try data.write(to: directory.appendingPathComponent("mark.plist"), options: .atomic)
    }
}

enum MarkLibraryError: LocalizedError {
    case invalidName
    case unavailable
    case longNotes
    case invalidSize
    case invalidAspect
    case unsupportedAsset

    var errorDescription: String? {
        switch self {
        case .invalidName: return "Enter a name from 1 to 80 characters."
        case .unavailable: return "The private marks library is unavailable."
        case .longNotes: return "Shorten the notes and try saving the mark again."
        case .invalidSize: return "Enter positive dimensions in millimetres."
        case .invalidAspect: return "Locked dimensions must preserve the image aspect ratio."
        case .unsupportedAsset: return "The library contains unsupported or invalid mark metadata."
        }
    }
}
