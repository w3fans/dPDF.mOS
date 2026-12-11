import Darwin
import Foundation
import PDFKit

final class OpenedPDF {
    typealias ReaderPresentation = (document: PDFDocument, units: [CGFloat])
    typealias PasswordCheck = (String, PrintExecution) -> PasswordResult

    enum PasswordResult {
        case unlocked(PDFDocument, ProtectedPDF.ReaderCopy?, Result<ReviewRevisions, Error>?)
        case incorrect
        case unsupported
    }

    static let unsupportedNativePasswordMessage =
        "The password is valid, but the macOS PDF reader cannot open this PDF with it."

    struct PrintSnapshot: Sendable {
        let bytes: Data
        let isEncrypted: Bool
        fileprivate let password: String?
        fileprivate let tool: URL?
        fileprivate let readerCopy: ProtectedPDF.ReaderCopy?

        func documentForPrinting() throws -> PDFDocument {
            let document = try OpenedPDF.unlockedDocument(from: readerCopy?.bytes ?? bytes,
                                                          password: readerCopy?.password ?? password)
            guard !document.isLocked, document.allowsPrinting else { throw PrintError.restricted }
            return document
        }

        func allowsHighQualityPrinting(in document: PDFDocument, execution: PrintExecution? = nil) -> Bool {
            if !document.isEncrypted || document.permissionsStatus == .owner { return true }
            // PDFKit and Core Graphics may report high-quality printing for a low-quality-only PDF.
            guard let tool else { return false }
            return (try? ProtectedPDF.allowsHighQualityPrinting(bytes, password: password ?? "", tool: tool,
                                                                execution: execution)) == true
        }
    }

    let url: URL
    private(set) var document: PDFDocument
    var preparedSavedReview: Result<ReviewRevisions, Error>?
    private(set) var presentationUnits: [CGFloat] = []
    private var attemptedPresentation = false
    private lazy var mixedPageUnits = PhysicalPDF.hasMixedUnits(document)
    var needsReaderPresentation: Bool { !document.isLocked && presentationUnits.isEmpty && mixedPageUnits }
    let snapshot: Data
    let source: PDFSource
    private var password: String?
    private var readerCopy: ProtectedPDF.ReaderCopy?
    private let protectedPDFTool: URL?

    convenience init(url: URL, protectedPDFTool: URL? = nil) throws {
        let (file, source) = try PDFSource.openRegularInput(url)
        defer { try? file.close() }
        try self.init(url: url, snapshot: file.readToEnd() ?? Data(), source: source,
                      protectedPDFTool: protectedPDFTool)
    }

    init(url: URL, snapshot bytes: Data, source: PDFSource, protectedPDFTool: URL? = nil) throws {
        guard let document = PDFDocument(data: bytes),
              document.isLocked || document.pageCount > 0 else {
            throw PDFError.invalidDocument
        }
        self.url = url
        self.source = source
        self.document = document
        self.snapshot = bytes
        self.protectedPDFTool = protectedPDFTool
    }

    func unlock(withPassword value: String) -> Bool {
        if !document.isLocked { return true }
        let result = Self.checkPassword(value, in: document, snapshot: snapshot, tool: assemblyTool, execution: nil)
        return acceptPassword(result, value: value)
    }

    func preparePasswordCheck() -> PasswordCheck {
        let bytes = snapshot
        let tool = assemblyTool
        return { value, execution in
            guard !execution.wasCancelled, let document = PDFDocument(data: bytes) else { return .incorrect }
            return Self.checkPassword(value, in: document, snapshot: bytes, tool: tool, execution: execution)
        }
    }

    @discardableResult
    func acceptPassword(_ result: PasswordResult, value: String) -> Bool {
        guard case .unlocked(let unlocked, let reader, let review) = result else { return false }
        document = unlocked
        preparedSavedReview = review
        readerCopy = reader
        password = value
        return true
    }

    private static func checkPassword(_ value: String, in document: PDFDocument, snapshot: Data, tool: URL?,
                                      execution: PrintExecution?) -> PasswordResult {
        guard ProtectedPDF.canSendPassword(value) else { return .incorrect }
        if document.unlock(withPassword: value) {
            let review = execution.flatMap { ReviewRevisions.prepareSaved(in: document, execution: $0) }
            return .unlocked(document, nil, review)
        }
        guard value.utf8.contains(where: { $0 >= 128 }),
              let provider = CGDataProvider(data: snapshot as CFData),
              let encrypted = CGPDFDocument(provider), encrypted.isEncrypted, !encrypted.isUnlocked,
              value.withCString({ encrypted.unlockWithPassword($0) }) else { return .incorrect }
        guard let tool,
              let reader = try? ProtectedPDF.readerCopy(snapshot, password: value, tool: tool, execution: execution),
              let copy = try? unlockedDocument(from: reader.bytes, password: reader.password),
              copy.isEncrypted, !copy.isLocked, copy.pageCount == document.pageCount, copy.pageCount > 0,
              copy.permissionsStatus == (reader.owner ? .owner : .user) else { return .unsupported }
        let review = execution.flatMap { ReviewRevisions.prepareSaved(in: copy, execution: $0) }
        return .unlocked(copy, reader, review)
    }

    func prepareReaderPresentation() {
        guard !attemptedPresentation, !document.isLocked else { return }
        attemptedPresentation = true
        guard let tool = assemblyTool,
              let prepared = try? PhysicalPDF.prepare(readerCopy?.bytes ?? snapshot, document: document, tool: tool,
                                                      password: readerCopy?.password ?? password) else {
            return
        }
        installReaderPresentation(prepared)
    }

    func readerPresentationWork(execution: PrintExecution, retry: Bool = false) -> (() -> ReaderPresentation?)? {
        guard !attemptedPresentation || retry, needsReaderPresentation, let tool = assemblyTool else { return nil }
        attemptedPresentation = true
        let bytes = readerCopy?.bytes ?? snapshot
        let secret = readerCopy?.password ?? password
        return {
            guard (try? execution.checkPreparation()) != nil,
                  let source = try? Self.unlockedDocument(from: bytes, password: secret) else { return nil }
            return try? PhysicalPDF.prepare(bytes, document: source, tool: tool, password: secret, execution: execution)
        }
    }

    func installReaderPresentation(_ presentation: ReaderPresentation, review: Result<ReviewRevisions, Error>? = nil) {
        document = presentation.document
        presentationUnits = presentation.units
        preparedSavedReview = review
    }

    private func unlockedSnapshot() throws -> PDFDocument {
        try Self.unlockedDocument(from: readerCopy?.bytes ?? snapshot, password: readerCopy?.password ?? password)
    }

    private static func unlockedDocument(from snapshot: Data, password: String?) throws -> PDFDocument {
        guard let copy = PDFDocument(data: snapshot) else { throw PDFError.invalidDocument }
        if copy.isLocked, let password {
            _ = copy.unlock(withPassword: password)
        }
        return copy
    }

    func documentForPrinting() throws -> PDFDocument {
        try printSnapshot().documentForPrinting()
    }

    func printSnapshot() throws -> PrintSnapshot {
        guard !document.isLocked, document.allowsPrinting else { throw PrintError.restricted }
        return PrintSnapshot(bytes: snapshot, isEncrypted: document.isEncrypted, password: password,
                             tool: assemblyTool, readerCopy: readerCopy)
    }

    func documentForAnnotationPreview() throws -> PDFDocument {
        let copy = try unlockedSnapshot()
        guard !copy.isLocked, copy.allowsCommenting else { throw PDFMarkError.restricted }
        return copy
    }

    func documentForEditing(allowReviewMetadata: Bool = false, allowEncrypted: Bool = false,
                            requiresAssembly: Bool = true) throws -> PDFDocument {
        try editingSnapshot(allowReviewMetadata: allowReviewMetadata, allowEncrypted: allowEncrypted,
                            requiresAssembly: requiresAssembly).document
    }

    var assemblyTool: URL? { protectedPDFTool ?? ProtectedPDF.installedTool }

    func editingSnapshot(allowReviewMetadata: Bool = false, allowEncrypted: Bool = false,
                         requiresAssembly: Bool = true, execution: PrintExecution? = nil) throws -> (document: PDFDocument, bytes: Data) {
        let copy = try requiresAssembly ? unlockedSnapshot() : documentForAnnotationPreview()
        guard !copy.isLocked, !copy.isEncrypted || allowEncrypted,
              !requiresAssembly || copy.allowsDocumentAssembly else { throw PageEditError.restricted }
        var review: CGPDFObjectRef?
        if !allowReviewMetadata, let catalog = copy.documentRef?.catalog,
           CGPDFDictionaryGetObject(catalog, "dPDFReview", &review) {
            throw PageEditError.reviewMetadata
        }
        if !copy.isEncrypted { return (copy, snapshot) }
        let bytes = try ProtectedPDF.decrypt(snapshot, password: password ?? "", tool: protectedPDFTool, execution: execution)
        guard let unencrypted = PDFDocument(data: bytes), !unencrypted.isEncrypted,
              unencrypted.pageCount == copy.pageCount, copy.pageCount > 0 else {
            throw ProtectedPDFError.decryptionFailed
        }
        return (unencrypted, bytes)
    }

    func saveAs(_ destination: URL, protecting otherSources: [PDFSource] = []) throws {
        try PDFSource.write(snapshot, to: destination, protecting: [source] + otherSources)
    }

    func stageCopy(to destination: URL, protecting otherSources: [PDFSource]) throws -> PDFStagedWrite {
        try PDFSource.stage(snapshot, to: destination, protecting: [source] + otherSources)
    }
}

struct PDFSource: Codable, Sendable {
    private let url: URL
    let openedURL: URL
    private let identity: FileIdentity

    static func openRegularInput(_ url: URL, followSymlinks: Bool = true) throws -> (FileHandle, PDFSource) {
        let flags = O_RDONLY | O_NONBLOCK | O_CLOEXEC | (followSymlinks ? 0 : O_NOFOLLOW)
        let descriptor = open(url.path, flags)
        guard descriptor >= 0 else { throw PDFError.systemError() }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        return (handle, try PDFSource(url: url, descriptor: descriptor))
    }

    init(url: URL, descriptor: Int32) throws {
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw PDFError.systemError() }
        try self.init(url: url, info: info)
    }

    init(reserving url: URL) throws {
        var info = stat()
        guard stat(url.path, &info) == 0 else { throw PDFError.systemError() }
        try self.init(url: url, info: info)
    }

    private init(url: URL, info: stat) throws {
        guard info.st_mode & S_IFMT == S_IFREG else { throw PDFError.nonregularInput }
        self.url = url
        self.openedURL = try url.pdfCanonicalURL()
        self.identity = FileIdentity(info)
    }

    static func write(_ bytes: Data, to destination: URL, protecting sources: [PDFSource]) throws {
        try stage(bytes, to: destination, protecting: sources).publish(protecting: [])
    }

    static func stage(_ bytes: Data, to destination: URL, protecting sources: [PDFSource],
                      requiringDirectory expectedDirectory: FileIdentity? = nil) throws -> PDFStagedWrite {
        let parent = destination.deletingLastPathComponent()
        let canonical = try parent.pdfCanonicalURL()
        // A drop folder can allow creating files without allowing directory listing.
        var directoryDescriptor = open(canonical.path, O_SEARCH | O_NOFOLLOW | O_CLOEXEC)
        if directoryDescriptor < 0, errno == EINVAL || errno == ENOTSUP {
            directoryDescriptor = open(canonical.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        }
        guard directoryDescriptor >= 0 else { throw PDFError.systemError() }
        let directory = FileHandle(fileDescriptor: directoryDescriptor, closeOnDealloc: true)
        let directoryIdentity = try FileIdentity(descriptor: directoryDescriptor)
        guard try FileIdentity.at(parent) == directoryIdentity,
              expectedDirectory == nil || expectedDirectory == directoryIdentity else {
            throw PDFError.destinationDirectoryChanged
        }
        try PDFSource.check(destination, against: sources)

        let name = ".dpdf-" + UUID().uuidString
        let descriptor = openat(directoryDescriptor, name, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw PDFError.systemError() }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        let stagedIdentity: FileIdentity
        do {
            stagedIdentity = try FileIdentity(descriptor: descriptor)
        } catch {
            _ = unlinkat(directoryDescriptor, name, 0)
            throw error
        }
        let staged = PDFStagedWrite(temporary: name, output: destination, directory: directory,
                                    directoryIdentity: directoryIdentity, temporaryIdentity: stagedIdentity, sources: sources)
        try file.write(contentsOf: bytes)
        try file.synchronize()
        try file.close()

        return staged
    }

    static func check(_ output: URL, against sources: [PDFSource]) throws {
        let outputIdentity = try FileIdentity.at(output, requireRegularFile: true)
        try check(output, against: sources, outputIdentity: outputIdentity)
    }

    fileprivate static func check(_ output: URL, against sources: [PDFSource], outputIdentity: FileIdentity?) throws {
        let resolved = try output.pdfCanonicalURL()
        for source in sources {
            let currentURL = try source.url.pdfCanonicalURL()
            if resolved.path == currentURL.path || resolved.path == source.openedURL.path {
                throw PDFError.protectedSource
            }
            if let outputIdentity {
                let currentIdentity = try FileIdentity.at(source.url)
                if outputIdentity == source.identity || outputIdentity == currentIdentity {
                    throw PDFError.protectedSource
                }
            }
        }
    }
}

enum PDFExportError: LocalizedError {
    case cancelled

    var errorDescription: String? { "The PDF export was cancelled." }
}

final class PDFStagedWrite: Sendable {
    private let temporary: String
    private let output: URL
    private let sources: [PDFSource]
    private let directory: FileHandle
    private let directoryIdentity: FileIdentity
    private let temporaryIdentity: FileIdentity

    fileprivate init(temporary: String, output: URL, directory: FileHandle, directoryIdentity: FileIdentity,
                     temporaryIdentity: FileIdentity, sources: [PDFSource]) {
        self.temporary = temporary
        self.output = output
        self.directory = directory
        self.directoryIdentity = directoryIdentity
        self.temporaryIdentity = temporaryIdentity
        self.sources = sources
    }

    deinit { discard() }

    func discard() {
        let descriptor = directory.fileDescriptor
        if (try? FileIdentity.at(temporary, in: descriptor, flags: AT_SYMLINK_NOFOLLOW)) == temporaryIdentity {
            _ = unlinkat(descriptor, temporary, 0)
        }
    }

    func pageCount() throws -> Int {
        let descriptor = openat(directory.fileDescriptor, temporary, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw PDFError.systemError() }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? file.close() }
        guard try FileIdentity(descriptor: descriptor) == temporaryIdentity, let bytes = try file.readToEnd(),
              let document = PDFDocument(data: bytes),
              !document.isLocked, document.pageCount > 0 else { throw PDFError.invalidDocument }
        return document.pageCount
    }

    func publish(protecting newlyOpened: [PDFSource]) throws {
        let descriptor = directory.fileDescriptor
        guard try FileIdentity.at(output.deletingLastPathComponent()) == directoryIdentity else {
            throw PDFError.destinationDirectoryChanged
        }
        guard try FileIdentity.at(temporary, in: descriptor, flags: AT_SYMLINK_NOFOLLOW) == temporaryIdentity else {
            throw PDFError.invalidDestination
        }
        let name = output.lastPathComponent
        let target = try FileIdentity.at(name, in: descriptor, requireRegularFile: true)
        try PDFSource.check(output, against: sources + newlyOpened, outputIdentity: target)
        // Keep the rename in the same directory even if its pathname changes concurrently.
        guard renameat(descriptor, temporary, descriptor, name) == 0 else { throw PDFError.systemError() }
    }
}

struct FileIdentity: Codable, Equatable, Sendable {
    let device: dev_t
    let inode: ino_t

    init(_ info: stat) {
        device = info.st_dev
        inode = info.st_ino
    }

    init(descriptor: Int32) throws {
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw PDFError.systemError() }
        self.init(info)
    }

    static func at(_ url: URL, requireRegularFile: Bool = false) throws -> FileIdentity? {
        try at(url.path, in: AT_FDCWD, requireRegularFile: requireRegularFile)
    }

    static func at(_ name: String, in directory: Int32, flags: Int32 = 0,
                   requireRegularFile: Bool = false) throws -> FileIdentity? {
        var info = stat()
        if fstatat(directory, name, &info, flags) == 0 {
            if requireRegularFile, info.st_mode & S_IFMT != S_IFREG {
                throw PDFError.invalidDestination
            }
            return FileIdentity(info)
        }
        if errno == ENOENT { return nil }
        throw PDFError.systemError()
    }
}

extension URL {
    func pdfCanonicalURL() throws -> URL {
        if let resolved = realpath(path, nil) {
            defer { free(resolved) }
            return URL(fileURLWithPath: String(cString: resolved))
        }
        guard errno == ENOENT else { throw PDFError.systemError() }
        let parent = deletingLastPathComponent()
        guard parent.path != path else { throw PDFError.systemError() }
        return try parent.pdfCanonicalURL().appendingPathComponent(lastPathComponent)
    }
}

enum PDFError: LocalizedError {
    case invalidDocument
    case nonregularInput
    case invalidDestination
    case destinationDirectoryChanged
    case protectedSource

    var errorDescription: String? {
        switch self {
        case .invalidDocument:
            return "The file could not be opened as a PDF with pages."
        case .nonregularInput:
            return "PDF input must be a regular file."
        case .invalidDestination:
            return "Choose a file destination."
        case .destinationDirectoryChanged:
            return "The destination folder changed during export. Choose the destination again."
        case .protectedSource:
            return "Choose a separate file. Save As preserves open originals and their file aliases."
        }
    }

    static func systemError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
