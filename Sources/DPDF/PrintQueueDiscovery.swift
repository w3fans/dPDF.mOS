import AppKit
import Darwin

struct PrintQueueDiscovery: Codable, Sendable {
    static let command = "--printer-discovery"
    let queues: [PrintQueue]
    let defaultID: String?

    static func report() throws {
        let queues = PrintQueue.installed()
        let defaultID = queues.isEmpty ? nil : PrintQueue.selected(in: NSPrintInfo(dictionary: [:]))?.id
        try FileHandle.standardOutput.write(contentsOf: JSONEncoder().encode(Self(queues: queues, defaultID: defaultID)))
    }

    static func load(using executable: URL, execution: PrintExecution) throws -> Self {
        var path = Array(FileManager.default.temporaryDirectory.appendingPathComponent("dpdf-printers-XXXXXX").path.utf8CString)
        let descriptor = mkstemp(&path)
        guard descriptor >= 0 else { throw PDFError.systemError() }
        let output = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? output.close() }
        guard unlink(path) == 0 else { throw PDFError.systemError() }

        let process = Process()
        process.executableURL = executable
        process.arguments = [command]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try execution.launch(process, submitting: false)
        let deadline = DispatchWorkItem {
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 10, execute: deadline)
        defer {
            deadline.cancel()
            execution.finishedPreparing(with: process)
        }
        process.waitUntilExit()
        try execution.checkPreparation()
        guard process.terminationStatus == 0, try output.offset() <= 1024 * 1024 else { throw PrintError.unavailable }
        try output.seek(toOffset: 0)
        guard let data = try output.readToEnd() else { throw PrintError.unavailable }
        return try JSONDecoder().decode(Self.self, from: data)
    }
}
