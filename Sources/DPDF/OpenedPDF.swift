import Darwin
import Foundation
import PDFKit

final class OpenedPDF {
    typealias ReaderPresentation = (document: PDFDocument, units: [CGFloat])
    typealias PasswordCheck = (String, PrintExecution) -> PasswordResult

    enum PasswordResult {
        case unlocked(PDFDocument, ProtectedPDF.ReaderCopy?)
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
        let descriptor = open(url.path, O_RDONLY | O_NONBLOCK)
        guard descriptor >= 0 else { throw PDFError.systemError() }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? file.close() }
        let source = try PDFSource(url: url, descriptor: file.fileDescriptor)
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
        guard case .unlocked(let unlocked, let reader) = result else { return false }
        document = unlocked
        readerCopy = reader
        password = value
        return true
    }

    private static func checkPassword(_ value: String, in document: PDFDocument, snapshot: Data, tool: URL?,
                                      execution: PrintExecution?) -> PasswordResult {
        guard ProtectedPDF.canSendPassword(value) else { return .incorrect }
        if document.unlock(withPassword: value) { return .unlocked(document, nil) }
        guard value.utf8.contains(where: { $0 >= 128 }),
              let provider = CGDataProvider(data: snapshot as CFData),
              let encrypted = CGPDFDocument(provider), encrypted.isEncrypted, !encrypted.isUnlocked,
              value.withCString({ encrypted.unlockWithPassword($0) }) else { return .incorrect }
        guard let tool,
              let reader = try? ProtectedPDF.readerCopy(snapshot, password: value, tool: tool, execution: execution),
              let copy = try? unlockedDocument(from: reader.bytes, password: reader.password),
              copy.isEncrypted, !copy.isLocked, copy.pageCount == document.pageCount, copy.pageCount > 0,
              copy.permissionsStatus == (reader.owner ? .owner : .user) else { return .unsupported }
        return .unlocked(copy, reader)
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

    func installReaderPresentation(_ presentation: ReaderPresentation) {
        document = presentation.document
        presentationUnits = presentation.units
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
        guard info.st_mode & S_IFMT == S_IFREG else { throw PDFError.invalidDocument }
        self.url = url
        self.openedURL = try url.pdfCanonicalURL()
        self.identity = FileIdentity(info)
    }

    static func write(_ bytes: Data, to destination: URL, protecting sources: [PDFSource]) throws {
        try stage(bytes, to: destination, protecting: sources).publish(protecting: [])
    }

    static func stage(_ bytes: Data, to destination: URL, protecting sources: [PDFSource]) throws -> PDFStagedWrite {
        // Fix the parent path before creating the sibling temporary file.
        let parent = try destination.deletingLastPathComponent().pdfCanonicalURL()
        let output = parent.appendingPathComponent(destination.lastPathComponent)
        try PDFSource.check(output, against: sources)

        var name = Array(parent.appendingPathComponent(".dpdf-XXXXXX").path.utf8CString)
        let descriptor = mkstemp(&name)
        guard descriptor >= 0 else { throw PDFError.systemError() }
        let temporary = String(cString: name)
        let staged = PDFStagedWrite(temporary: temporary, output: output, sources: sources)
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        try file.write(contentsOf: bytes)
        try file.synchronize()
        try file.close()

        return staged
    }

    static func check(_ output: URL, against sources: [PDFSource]) throws {
        let resolved = try output.pdfCanonicalURL()
        let outputIdentity = try FileIdentity.at(output, requireRegularFile: true)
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

    fileprivate init(temporary: String, output: URL, sources: [PDFSource]) {
        self.temporary = temporary
        self.output = output
        self.sources = sources
    }

    deinit { discard() }

    func discard() { _ = unlink(temporary) }

    func pageCount() throws -> Int {
        guard let document = PDFDocument(url: URL(fileURLWithPath: temporary)),
              !document.isLocked, document.pageCount > 0 else { throw PDFError.invalidDocument }
        return document.pageCount
    }

    func publish(protecting newlyOpened: [PDFSource]) throws {
        try PDFSource.check(output, against: sources + newlyOpened)
        // Rename replaces the directory entry without editing an existing inode.
        guard rename(temporary, output.path) == 0 else { throw PDFError.systemError() }
    }
}

private struct FileIdentity: Codable, Equatable, Sendable {
    let device: dev_t
    let inode: ino_t

    init(_ info: stat) {
        device = info.st_dev
        inode = info.st_ino
    }

    static func at(_ url: URL, requireRegularFile: Bool = false) throws -> FileIdentity? {
        var info = stat()
        if stat(url.path, &info) == 0 {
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
    case invalidDestination
    case protectedSource

    var errorDescription: String? {
        switch self {
        case .invalidDocument:
            return "The file could not be opened as a PDF with pages."
        case .invalidDestination:
            return "Choose a file destination."
        case .protectedSource:
            return "Choose a separate file. Save As preserves open originals and their file aliases."
        }
    }

    static func systemError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
