import AppKit
import Darwin
import ImageIO
import UniformTypeIdentifiers

struct SavedMark: Codable {
    let id: UUID
    let name: String
    let kind: String
    var widthMM: Double
    var heightMM: Double?
    let opacity: Double
    let notes: String?
    let cleanup: MarkImageAdjustments?
    var lastUsed: Date?

    static let kinds = ["Signature", "Stamp", "Initials", "Other"]

    var isValid: Bool {
        !name.isEmpty && name.count <= 80 && Self.kinds.contains(kind)
            && widthMM.isFinite && widthMM > 0
            && (heightMM.map { $0.isFinite && $0 > 0 } ?? true)
            && (0.01...1).contains(opacity)
    }
}

struct MarkLibrary {
    let root: URL
    private let files = FileManager.default

    static func local() throws -> Self {
        let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                  appropriateFor: nil, create: false)
        return Self(root: support.appendingPathComponent("si.idz.dpdf.macos/Marks", isDirectory: true))
    }

    func entries() throws -> [SavedMark] {
        try directories().compactMap { directory in
            guard let id = UUID(uuidString: directory.lastPathComponent),
                  let data = try? readMetadata(at: directory),
                  let entry = try? PropertyListDecoder().decode(SavedMark.self, from: data),
                  entry.id == id, entry.isValid else { return nil }
            return entry
        }.sorted { ($0.name.localizedStandardCompare($1.name) == .orderedAscending) }
    }

    @discardableResult
    func save(_ mark: PDFMark, name: String, notes: String? = nil,
              original: (Data, MarkImageAdjustments)? = nil) throws -> SavedMark {
        let entry = SavedMark(id: UUID(), name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                              kind: mark.label, widthMM: mark.widthMM, heightMM: mark.heightMM, opacity: mark.opacity,
                              notes: notes, cleanup: original?.1, lastUsed: nil)
        guard entry.isValid else { throw MarkLibraryError.invalidName }
        try files.createDirectory(at: root, withIntermediateDirectories: true,
                                  attributes: [.posixPermissions: 0o700])
        try checkPrivateDirectory(root)
        let staging = root.appendingPathComponent(".new-" + entry.id.uuidString, isDirectory: true)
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
        try updateMetadata(for: mark) {
            $0.widthMM = width
            $0.heightMM = height
        }
    }

    func recordUse(of mark: SavedMark, at date: Date = Date()) throws {
        try updateMetadata(for: mark) { current in
            current.lastUsed = max(current.lastUsed ?? .distantPast, date)
        }
    }

    private func updateMetadata(for mark: SavedMark, change: (inout SavedMark) -> Void) throws {
        try checkPrivateDirectory(root)
        let folder = directory(for: mark)
        try checkPrivateDirectory(folder)
        // The lock file stays put across atomic metadata replacements.
        let lock = folder.appendingPathComponent(".metadata-lock")
        let descriptor = open(lock.path, O_RDWR | O_CREAT | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw MarkLibraryError.unavailable }
        defer { close(descriptor) }
        while flock(descriptor, LOCK_EX) != 0 {
            if errno != EINTR { throw MarkLibraryError.unavailable }
        }
        var current = try PropertyListDecoder().decode(SavedMark.self, from: readMetadata(at: folder))
        guard current.id == mark.id, current.isValid else { throw MarkLibraryError.unavailable }
        change(&current)
        try writeMetadata(current, at: folder)
    }

    func image(for mark: SavedMark) throws -> ImagePageSource {
        try imageSource(named: "image.png", for: mark)
    }

    func original(for mark: SavedMark) throws -> ImagePageSource? {
        guard mark.cleanup != nil else { return nil }
        return try imageSource(named: "original.image", for: mark)
    }

    private func imageSource(named name: String, for mark: SavedMark) throws -> ImagePageSource {
        try checkPrivateDirectory(root)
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
        try checkPrivateDirectory(root)
        return try files.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                                             options: [.skipsHiddenFiles]).filter { url in
            let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            return values.isDirectory == true && values.isSymbolicLink == false
        }
    }

    private func checkPrivateDirectory(_ url: URL) throws {
        let attributes = try files.attributesOfItem(atPath: url.path)
        guard attributes[.type] as? FileAttributeType == .typeDirectory,
              let permissions = attributes[.posixPermissions] as? NSNumber, permissions.intValue & 0o077 == 0 else {
            throw MarkLibraryError.unavailable
        }
    }

    private func directory(for mark: SavedMark) -> URL {
        root.appendingPathComponent(mark.id.uuidString, isDirectory: true)
    }

    private func readMetadata(at directory: URL) throws -> Data {
        try checkPrivateDirectory(directory)
        let url = directory.appendingPathComponent("mark.plist")
        let attributes = try files.attributesOfItem(atPath: url.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              let size = attributes[.size] as? NSNumber, size.intValue <= Self.metadataLimit else {
            throw MarkLibraryError.unavailable
        }
        return try Data(contentsOf: url)
    }

    private static let metadataLimit = 64 * 1024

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

    var errorDescription: String? {
        switch self {
        case .invalidName: return "Enter a name from 1 to 80 characters."
        case .unavailable: return "The private marks library is unavailable."
        case .longNotes: return "Shorten the notes and try saving the mark again."
        case .invalidSize: return "Enter positive dimensions in millimetres."
        }
    }
}
