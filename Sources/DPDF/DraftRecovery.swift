import AppKit
import Darwin
import ImageIO
import UniformTypeIdentifiers

struct DraftRecoveryEntry {
    let id: UUID
    let name: String
}

private struct DraftArchiveHeader: Codable {
    let version: Int
    let url: URL
    let source: PDFSource
    let pdfLength: Int
    let marks: [Mark]
    let reviewLength: Int?

    struct Mark: Codable {
        let pageIndex: Int
        let label: String
        let widthMM: Double
        let heightMM: Double?
        let aspectLocked: Bool?
        let defaultSizeMM: CGSize?
        let opacity: Double
        let center: CGPoint
        let sources: [PDFSource]
        let imageLength: Int
    }
}

final class DraftRecovery {
    enum CheckpointState {
        case pending
        case saved
        case retrying(String)
        case failed(String)
    }

    private struct Checkpoint {
        let generation = UUID()
        let url: URL
        let snapshot: Data
        let source: PDFSource
        let marks: [DraftMark]
        let review: Data?
        let didChange: (CheckpointState) -> Void
    }

    private static let pdfLimit = 128 * 1024 * 1024
    private static let imageLimit = 64 * 1024 * 1024
    private static let decodedImageLimit = 128 * 1024 * 1024
    private static let headerLimit = 256 * 1024
    private static let reviewLimit = 2 * 1024 * 1024
    private static let storeLimit = 512 * 1024 * 1024

    private let root: URL
    private let directory: FileHandle
    private let directoryIdentity: FileIdentity
    private let protectedPDFTool: URL?
    private let lock: Int32
    private let worker: DispatchQueue
    private let workerKey = DispatchSpecificKey<Void>()
    private var pending: [UUID: Checkpoint] = [:]
    private var failure: String?

    static func local() throws -> DraftRecovery {
        let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                  appropriateFor: nil, create: false)
        return try DraftRecovery(root: support.appendingPathComponent("si.idz.dpdf.macos/Draft Recovery", isDirectory: true))
    }

    init(root: URL, protectedPDFTool: URL? = nil,
         worker: DispatchQueue = DispatchQueue(label: "si.idz.dpdf.macos.draft-recovery", qos: .utility)) throws {
        self.root = root
        self.protectedPDFTool = protectedPDFTool
        self.worker = worker
        let files = FileManager.default
        try files.createDirectory(at: root, withIntermediateDirectories: true,
                                  attributes: [.posixPermissions: 0o700])
        let directoryDescriptor = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directoryDescriptor >= 0 else { throw DraftRecoveryError.unavailable }
        let directory = FileHandle(fileDescriptor: directoryDescriptor, closeOnDealloc: true)
        var attributes = stat()
        guard fstat(directoryDescriptor, &attributes) == 0, attributes.st_mode & 0o077 == 0 else {
            throw DraftRecoveryError.unavailable
        }
        self.directory = directory
        directoryIdentity = FileIdentity(attributes)
        let descriptor = openat(directoryDescriptor, ".session-lock", O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw DraftRecoveryError.unavailable }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            close(descriptor)
            throw DraftRecoveryError.unavailable
        }
        lock = descriptor
        worker.setSpecific(key: workerKey, value: ())
        // A crash during atomic replacement can leave an incomplete staging file.
        // Recoverable checkpoints always use the UUID.draft name.
        for file in (try? recoveryFiles().filter(Self.isStagingFile)) ?? [] {
            try? removeRecoveryFile(file)
        }
    }

    deinit { close(lock) }

    func checkpoint(id: UUID, url: URL, snapshot: Data, source: PDFSource, marks: [DraftMark], review: Data?,
                    didChange: @escaping (CheckpointState) -> Void) {
        if marks.isEmpty, review == nil { discard(id); return }
        let checkpoint = Checkpoint(url: url, snapshot: snapshot, source: source, marks: marks, review: review,
                                    didChange: didChange)
        worker.async { [weak self] in
            guard let self else { return }
            pending[id] = checkpoint
            schedule(id: id, generation: checkpoint.generation, delay: 0.8)
        }
    }

    private func schedule(id: UUID, generation: UUID, delay: TimeInterval) {
        worker.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, let checkpoint = pending[id], checkpoint.generation == generation else { return }
            let state: CheckpointState
            do {
                try write(id: id, url: checkpoint.url, snapshot: checkpoint.snapshot, source: checkpoint.source,
                          marks: checkpoint.marks, review: checkpoint.review)
                pending.removeValue(forKey: id)
                failure = nil
                state = .saved
            } catch {
                let message = error.localizedDescription
                failure = message
                if let recoveryError = error as? DraftRecoveryError,
                   recoveryError != .storeFull && recoveryError != .unavailable {
                    pending.removeValue(forKey: id)
                    state = .failed(message)
                } else {
                    state = .retrying(message)
                    schedule(id: id, generation: generation, delay: 5)
                }
            }
            let didChange = checkpoint.didChange
            DispatchQueue.main.async { didChange(state) }
        }
    }

    func enqueue(_ operation: @escaping () -> Void) {
        worker.async { operation() }
    }

    private func onWorker<T>(_ operation: () throws -> T) rethrows -> T {
        if DispatchQueue.getSpecific(key: workerKey) != nil { return try operation() }
        return try worker.sync(execute: operation)
    }

    func status() -> String? { onWorker { failure } }

    func reportFailure(_ error: Error) {
        let message = error.localizedDescription
        worker.async { [weak self] in self?.failure = message }
    }

    func suspendWrites() { worker.async { [weak self] in self?.pending.removeAll() } }

    func discardAll() throws {
        try onWorker {
            pending.removeAll()
            let files: [URL]
            do {
                files = try recoveryFiles().filter {
                    Self.isStagingFile($0) || ($0.pathExtension == "draft" &&
                        UUID(uuidString: $0.deletingPathExtension().lastPathComponent) != nil)
                }
            } catch {
                self.failure = error.localizedDescription
                throw error
            }
            var failure: Error?
            for file in files {
                do {
                    try removeRecoveryFile(file)
                } catch {
                    if failure == nil { failure = error }
                }
            }
            self.failure = failure?.localizedDescription
            if let failure { throw failure }
        }
    }

    func discard(_ id: UUID) {
        try? discardChecked(id)
    }

    func discardChecked(_ id: UUID) throws {
        try onWorker {
            pending.removeValue(forKey: id)
            do {
                try removeRecoveryFile(file(id))
            } catch {
                failure = error.localizedDescription
                throw error
            }
        }
    }

    func discardLater(_ id: UUID, completion: @escaping (String?) -> Void) {
        worker.async { [self] in
            do {
                try discardChecked(id)
                DispatchQueue.main.async { completion(nil) }
            } catch {
                let message = error.localizedDescription
                DispatchQueue.main.async { completion(message) }
            }
        }
    }

    func finishQueuedOperations() { worker.sync {} }

    func entries() throws -> [DraftRecoveryEntry] {
        try onWorker {
            try archives().compactMap { url in
                guard let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent),
                      let header = try? readArchive(url, body: { _, header in header }) else { return nil }
                return DraftRecoveryEntry(id: id, name: header.url.lastPathComponent)
            }
        }
    }

    func load(_ id: UUID) throws -> (OpenedPDF, [(PlacedPDFMark, [PDFSource])], Data?) {
        try onWorker {
            try readArchive(file(id)) { handle, header in
                let pdf = try OpenedPDF(url: header.url, snapshot: read(handle, count: header.pdfLength),
                                        source: header.source, protectedPDFTool: protectedPDFTool)
                var decodedBytes = 0
                let marks = try header.marks.map { info in
                    guard info.pageIndex >= 0, SavedMark.kinds.contains(info.label) else {
                        throw DraftRecoveryError.invalid
                    }
                    let data = try read(handle, count: info.imageLength)
                    let image = try ImagePageSource.decodePastedImage(data, maxPixels: ImagePageSource.pixelCountLimit)
                    let cost = image.bytesPerRow * image.height
                    guard cost <= Self.decodedImageLimit - decodedBytes else { throw DraftRecoveryError.tooLarge }
                    decodedBytes += cost
                    let defaultSize = info.defaultSizeMM.flatMap { size in
                        size.width.isFinite && size.width > 0 && size.height.isFinite && size.height > 0 ? size : nil
                    }
                    let mark = PDFMark(image: image, label: info.label, widthMM: info.widthMM,
                                       heightMM: info.heightMM, opacity: info.opacity, center: info.center,
                                       aspectLocked: info.aspectLocked, defaultSizeMM: defaultSize)
                    return (PlacedPDFMark(mark: mark, pageIndex: info.pageIndex), info.sources)
                }
                let review = try header.reviewLength.map { try read(handle, count: $0) }
                return (pdf, marks, review)
            }
        }
    }

    // Synchronous entry point for writing a captured snapshot on the recovery worker.
    func write(id: UUID, url: URL, snapshot: Data, source: PDFSource, marks: [DraftMark], review: Data?) throws {
        let reviewBytes = review?.count ?? 0
        guard !snapshot.isEmpty, snapshot.count <= Self.pdfLimit, reviewBytes <= Self.reviewLimit,
              !marks.isEmpty || reviewBytes > 0 else { throw DraftRecoveryError.tooLarge }
        var images = Data()
        var decodedBytes = 0
        var records: [DraftArchiveHeader.Mark] = []
        for draft in marks {
            let item = draft.placement
            let mark = item.mark
            guard let image = MarkImageCleanup.pdfCompatibleImage(mark.image) else { throw DraftRecoveryError.invalid }
            let cost = image.bytesPerRow * image.height
            guard cost <= Self.decodedImageLimit - decodedBytes else { throw DraftRecoveryError.tooLarge }
            decodedBytes += cost
            let data = NSMutableData()
            guard let encoder = CGImageDestinationCreateWithData(data as CFMutableData,
                                                                 UTType.png.identifier as CFString, 1, nil) else {
                throw DraftRecoveryError.invalid
            }
            CGImageDestinationAddImage(encoder, image, nil)
            guard CGImageDestinationFinalize(encoder) else { throw DraftRecoveryError.invalid }
            guard data.length > 0, data.length <= Self.imageLimit - images.count else { throw DraftRecoveryError.tooLarge }
            images.append(data as Data)
            records.append(.init(pageIndex: item.pageIndex, label: mark.label, widthMM: mark.widthMM,
                                 heightMM: mark.heightMM, aspectLocked: mark.aspectLocked, defaultSizeMM: mark.defaultSizeMM,
                                 opacity: mark.opacity, center: mark.center,
                                 sources: draft.sources, imageLength: data.length))
        }
        let header = DraftArchiveHeader(version: review == nil ? 1 : 2, url: url, source: source,
                                        pdfLength: snapshot.count, marks: records, reviewLength: review?.count)
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let metadata = try encoder.encode(header)
        guard metadata.count <= Self.headerLimit else { throw DraftRecoveryError.tooLarge }
        let target = file(id)
        let used = try archives().filter { $0 != target }.reduce(0) { total, file in
            total + (try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
        }
        let size = 4 + metadata.count + snapshot.count + images.count + reviewBytes
        guard size <= Self.storeLimit - used else { throw DraftRecoveryError.storeFull }
        var length = UInt32(metadata.count).bigEndian
        var archive = Data(capacity: size)
        withUnsafeBytes(of: &length) { archive.append(contentsOf: $0) }
        archive.append(metadata)
        archive.append(snapshot)
        archive.append(images)
        if let review { archive.append(review) }
        try PDFSource.stage(archive, to: target, protecting: [source] + marks.flatMap(\.sources),
                            requiringDirectory: directoryIdentity).publish(protecting: [])
    }

    private func readArchive<T>(_ url: URL, body: (FileHandle, DraftArchiveHeader) throws -> T) throws -> T {
        try requireCurrentDirectory()
        let descriptor = openat(directory.fileDescriptor, url.lastPathComponent,
                                O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard descriptor >= 0 else { throw DraftRecoveryError.invalid }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw DraftRecoveryError.invalid }
        let length = try read(handle, count: 4).reduce(0) { $0 * 256 + Int($1) }
        guard (1...Self.headerLimit).contains(length) else { throw DraftRecoveryError.invalid }
        let header = try PropertyListDecoder().decode(DraftArchiveHeader.self, from: read(handle, count: length))
        let versionValid = (header.version == 1 && header.reviewLength == nil && !header.marks.isEmpty)
            || (header.version == 2 && (1...Self.reviewLimit).contains(header.reviewLength ?? 0))
        guard versionValid, header.url.isFileURL, (1...Self.pdfLimit).contains(header.pdfLength) else {
            throw DraftRecoveryError.invalid
        }
        var imageBytes = 0
        for mark in header.marks {
            guard mark.imageLength > 0, mark.imageLength <= Self.imageLimit - imageBytes else { throw DraftRecoveryError.invalid }
            imageBytes += mark.imageLength
        }
        guard info.st_size == 4 + length + header.pdfLength + imageBytes + (header.reviewLength ?? 0) else {
            throw DraftRecoveryError.invalid
        }
        return try body(handle, header)
    }

    private func read(_ handle: FileHandle, count: Int) throws -> Data {
        guard let data = try handle.read(upToCount: count), data.count == count else { throw DraftRecoveryError.invalid }
        return data
    }

    private func file(_ id: UUID) -> URL {
        root.appendingPathComponent(id.uuidString).appendingPathExtension("draft")
    }

    private func archives() throws -> [URL] {
        try requireCurrentDirectory()
        let files = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isRegularFileKey],
                                                    options: [.skipsHiddenFiles]).filter {
            $0.pathExtension == "draft" && (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
        }
        try requireCurrentDirectory()
        return files
    }

    private func recoveryFiles() throws -> [URL] {
        try requireCurrentDirectory()
        let files = try FileManager.default.contentsOfDirectory(at: root,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey]).filter { url in
            let attributes = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            return attributes.isRegularFile == true || attributes.isSymbolicLink == true
        }
        try requireCurrentDirectory()
        return files
    }

    private func requireCurrentDirectory() throws {
        guard try FileIdentity.at(root.path, in: AT_FDCWD, flags: AT_SYMLINK_NOFOLLOW) == directoryIdentity else {
            throw DraftRecoveryError.unavailable
        }
    }

    private func removeRecoveryFile(_ url: URL) throws {
        try requireCurrentDirectory()
        if unlinkat(directory.fileDescriptor, url.lastPathComponent, 0) != 0, errno != ENOENT {
            throw PDFError.systemError()
        }
    }

    private static func isStagingFile(_ url: URL) -> Bool {
        let name = url.lastPathComponent
        guard name.hasPrefix(".dpdf-") else { return false }
        let suffix = name.dropFirst(".dpdf-".count)
        return suffix.utf8.count == 6 || UUID(uuidString: String(suffix)) != nil
    }
}

enum DraftRecoveryError: LocalizedError, Equatable {
    case unavailable
    case invalid
    case tooLarge
    case storeFull
    case cancelled

    var errorDescription: String? {
        switch self {
        case .unavailable: return "The private draft recovery library is unavailable."
        case .invalid: return "The saved draft is incomplete or invalid."
        case .tooLarge: return "This draft exceeds the local recovery storage limits."
        case .storeFull: return "The local draft recovery store is full."
        case .cancelled: return "Draft recovery was cancelled."
        }
    }
}
