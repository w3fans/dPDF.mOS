import Darwin
import Foundation

enum ProtectedPDFError: LocalizedError {
    case toolUnavailable
    case invalidPassword
    case sizeLimit
    case decryptionFailed

    var errorDescription: String? {
        switch self {
        case .toolUnavailable: return "Install qpdf to edit this password-protected PDF."
        case .invalidPassword: return "Enter a single-line password of up to 4,096 UTF-8 bytes."
        case .sizeLimit: return "Editing password-protected PDFs supports files up to 256 MiB."
        case .decryptionFailed: return "qpdf could not prepare an editable copy."
        }
    }
}

enum ProtectedPDF {
    private static let limit = 256 * 1024 * 1024

    static var installedTool: URL? {
        locateTool(environment: ProcessInfo.processInfo.environment, executable: Bundle.main.executableURL)
    }

    static func locateTool(environment: [String: String], executable: URL?) -> URL? {
        let configured = environment["DPDF_QPDF_BINARY"].flatMap { absoluteURL($0) }
        let bundled = executable?.deletingLastPathComponent().appendingPathComponent("qpdf")
        let searchPath = environment["PATH"]?.split(separator: ":").compactMap {
            absoluteURL(String($0))?.appendingPathComponent("qpdf")
        } ?? []
        let standard = ["/opt/homebrew/bin/qpdf", "/usr/local/bin/qpdf"].compactMap(absoluteURL)
        return ([configured, bundled].compactMap { $0 } + searchPath + standard).first { candidate in
            let resolved = candidate.resolvingSymlinksInPath()
            return (try? resolved.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
                && FileManager.default.isExecutableFile(atPath: resolved.path)
        }
    }

    private static func absoluteURL(_ path: String) -> URL? {
        guard path.hasPrefix("/") else { return nil }
        return URL(fileURLWithPath: path)
    }

    static func canSendPassword(_ password: String) -> Bool {
        password.utf8.count <= 4096 && !password.utf8.contains { [0, 10, 13].contains($0) }
    }

    static func decrypt(_ encrypted: Data, password: String, tool: URL?) throws -> Data {
        guard let executable = tool ?? installedTool else { throw ProtectedPDFError.toolUnavailable }
        return try withInput(encrypted) { input in
            let result = try run(executable, arguments: ["--decrypt", "--stream-data=preserve", input.path, "-"],
                                 password: password, outputLimit: limit)
            guard result.starts(with: Data("%PDF-".utf8)) else { throw ProtectedPDFError.decryptionFailed }
            return result
        }
    }

    static func allowsHighQualityPrinting(_ encrypted: Data, password: String, tool: URL,
                                          execution: PrintExecution?) throws -> Bool {
        try withInput(encrypted) { input in
            let raw = try run(tool, arguments: ["--json", "--json-key=encrypt", input.path],
                              password: password, outputLimit: 16 * 1024, timeout: 5, execution: execution)
            let json = try JSONSerialization.jsonObject(with: raw) as? [String: Any]
            let encryption = json?["encrypt"] as? [String: Any]
            let capabilities = encryption?["capabilities"] as? [String: Any]
            return capabilities?["printhigh"] as? Bool == true
        }
    }

    private static func withInput<T>(_ encrypted: Data, action: (URL) throws -> T) throws -> T {
        guard encrypted.count <= limit else { throw ProtectedPDFError.sizeLimit }
        let files = FileManager.default

        let directory = files.temporaryDirectory.appendingPathComponent("dpdf-encrypted-" + UUID().uuidString)
        try files.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: directory) }
        let input = directory.appendingPathComponent("source.pdf")
        guard files.createFile(atPath: input.path, contents: encrypted, attributes: [.posixPermissions: 0o600]) else {
            throw ProtectedPDFError.decryptionFailed
        }

        return try action(input)
    }

    static func run(_ tool: URL, arguments: [String], password: String, outputLimit: Int, timeout: TimeInterval = 30,
                    execution: PrintExecution? = nil) throws -> Data {
        guard canSendPassword(password) else { throw ProtectedPDFError.invalidPassword }
        let command = Process()
        command.executableURL = tool
        command.arguments = ["--password-file=-"] + arguments
        let secret = Pipe()
        let output = Pipe()
        let writer = secret.fileHandleForWriting
        guard fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else {
            throw ProtectedPDFError.decryptionFailed
        }
        command.standardInput = secret
        command.standardOutput = output
        command.standardError = FileHandle.nullDevice
        do {
            if let execution {
                try execution.launch(command, submitting: false)
            } else {
                try command.run()
            }
        } catch {
            throw ProtectedPDFError.toolUnavailable
        }
        let deadline = DispatchWorkItem {
            if command.isRunning { kill(command.processIdentifier, SIGKILL) }
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: deadline)
        defer {
            deadline.cancel()
            try? writer.close()
            try? output.fileHandleForReading.close()
            if command.isRunning { kill(command.processIdentifier, SIGKILL) }
            command.waitUntilExit()
            execution?.finishedPreparing(with: command)
        }

        do {
            var bytes = Data(password.utf8)
            bytes.append(10)
            try writer.write(contentsOf: bytes)
            try writer.close()
        } catch {
            throw ProtectedPDFError.decryptionFailed
        }
        var result = Data()
        let reader = output.fileHandleForReading
        while let block = try reader.read(upToCount: 64 * 1024), !block.isEmpty {
            guard block.count <= outputLimit - result.count else { throw ProtectedPDFError.sizeLimit }
            result.append(block)
        }
        command.waitUntilExit()
        guard command.terminationStatus == 0 else {
            throw ProtectedPDFError.decryptionFailed
        }
        return result
    }
}
