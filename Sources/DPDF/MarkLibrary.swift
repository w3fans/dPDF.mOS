import AppKit
import ImageIO
import UniformTypeIdentifiers

struct SavedMark: Codable {
    let id: UUID
    let name: String
    let kind: String
    let widthMM: Double
    let opacity: Double

    var isValid: Bool {
        !name.isEmpty && name.count <= 80 && ["Signature", "Stamp"].contains(kind)
            && widthMM.isFinite && widthMM > 0 && (0.01...1).contains(opacity)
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
    func save(_ mark: PDFMark, name: String) throws -> SavedMark {
        let entry = SavedMark(id: UUID(), name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                              kind: mark.label, widthMM: mark.widthMM, opacity: mark.opacity)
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
        let metadata = try PropertyListEncoder().encode(entry)
        try metadata.write(to: staging.appendingPathComponent("mark.plist"))
        try files.moveItem(at: staging, to: directory(for: entry))
        return entry
    }

    func image(for mark: SavedMark) throws -> ImagePageSource {
        try checkPrivateDirectory(root)
        let folder = directory(for: mark)
        try checkPrivateDirectory(folder)
        let url = folder.appendingPathComponent("image.png")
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
              let size = attributes[.size] as? NSNumber, size.intValue <= 4096 else {
            throw MarkLibraryError.unavailable
        }
        return try Data(contentsOf: url)
    }
}

enum MarkLibraryError: LocalizedError {
    case invalidName
    case unavailable

    var errorDescription: String? {
        switch self {
        case .invalidName: return "Enter a name from 1 to 80 characters."
        case .unavailable: return "The private marks library is unavailable."
        }
    }
}
