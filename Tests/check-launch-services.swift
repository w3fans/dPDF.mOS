import AppKit
import ApplicationServices
import CryptoKit

struct CheckFailure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

func check(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    guard condition() else { throw CheckFailure(message: message) }
}

func wait<T>(for description: String, _ evaluate: () -> T?) throws -> T {
    let deadline = ProcessInfo.processInfo.systemUptime + 12
    repeat {
        if let result = evaluate() { return result }
        RunLoop.main.run(until: Date().addingTimeInterval(0.10))
    } while ProcessInfo.processInfo.systemUptime < deadline
    throw CheckFailure(message: "Timed out waiting for \(description).")
}

func attribute<T>(_ key: String, of element: AXUIElement) -> T? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, key as CFString, &value) == .success else { return nil }
    return value as? T
}

func tabNames(in element: AXUIElement, matching names: Set<String>) -> [String] {
    if attribute(kAXRoleAttribute, of: element) as String? == kAXButtonRole,
       let title: String = attribute(kAXTitleAttribute, of: element), names.contains(title) {
        return [title]
    }
    let children: [AXUIElement] = attribute(kAXChildrenAttribute, of: element) ?? []
    return children.flatMap { tabNames(in: $0, matching: names) }
}

func open(_ urls: [URL], with bundle: URL, home: URL, newInstance: Bool) throws -> NSRunningApplication {
    let settings = NSWorkspace.OpenConfiguration()
    settings.createsNewApplicationInstance = newInstance
    settings.allowsRunningApplicationSubstitution = false
    settings.addsToRecentItems = false
    settings.activates = false
    settings.environment = ["CFFIXED_USER_HOME": home.path]
    var result: Result<NSRunningApplication, Error>?
    NSWorkspace.shared.open(urls, withApplicationAt: bundle, configuration: settings) { app, error in
        if let app {
            result = .success(app)
        } else {
            result = .failure(error ?? CheckFailure(message: "Launch Services did not return an application."))
        }
    }
    return try wait(for: "Launch Services to complete the open request") { result }.get()
}

func waitForDocument(_ expected: URL, tabs: [URL], recognizing names: Set<String>, in app: AXUIElement) throws {
    let expectedTabs = tabs.map(\.lastPathComponent)
    let _: Bool = try wait(for: "the reader to represent \(expected.lastPathComponent) with tabs \(expectedTabs)") {
        let windows: [AXUIElement] = attribute(kAXWindowsAttribute, of: app) ?? []
        for window in windows {
            guard let title: String = attribute(kAXTitleAttribute, of: window),
                  title == expected.lastPathComponent,
                  let represented: String = attribute(kAXDocumentAttribute, of: window),
                  let url = URL(string: represented), url.isFileURL,
                  url.resolvingSymlinksInPath().path == expected.resolvingSymlinksInPath().path
            else { continue }
            if tabNames(in: window, matching: names) == expectedTabs { return true }
        }
        return nil
    }
}

func main(_ arguments: [String]) throws {
    try check(arguments.count == 4, "Usage: swift Tests/check-launch-services.swift DPDF.app FIRST.pdf SECOND.pdf THIRD.pdf")
    try check(AXIsProcessTrusted(), "The Launch Services check requires an Accessibility-enabled desktop test host.")
    let bundle = URL(fileURLWithPath: arguments[0]).resolvingSymlinksInPath()
    guard let appBundle = Bundle(url: bundle), let binary = appBundle.executableURL,
          let identifier = appBundle.bundleIdentifier else { throw CheckFailure(message: "Expected the dPDF app bundle.") }
    try check(identifier == "si.idz.dpdf.macos", "Expected the registered dPDF for macOS bundle identifier.")
    try check(NSRunningApplication.runningApplications(withBundleIdentifier: identifier).isEmpty,
              "Close running dPDF instances before testing an isolated Launch Services launch.")

    let sources = arguments.dropFirst().map { URL(fileURLWithPath: $0).resolvingSymlinksInPath() }
    let names = sources.map(\.lastPathComponent)
    try check(Set(names).count == 3, "Use three independently named PDF fixtures.")
    let original = try sources.map { try Data(contentsOf: $0) }
    let executable = try Data(contentsOf: binary)
    let first = sources[0], second = sources[1], third = sources[2]
    let files = FileManager.default
    let home = files.temporaryDirectory.appendingPathComponent("dpdf-launch-services-" + UUID().uuidString)
    try files.createDirectory(at: home, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer { try? files.removeItem(at: home) }
    let alias = home.appendingPathComponent("First document alias.pdf")
    try files.createSymbolicLink(at: alias, withDestinationURL: first)
    let knownNames = Set(names + [alias.lastPathComponent])

    let running = try open([first, second], with: bundle, home: home, newInstance: true)
    defer {
        running.terminate()
        if (try? wait(for: "the fixture app to quit", { running.isTerminated ? true : nil })) == nil {
            running.forceTerminate()
        }
    }
    try check(running.bundleURL?.resolvingSymlinksInPath() == bundle, "Launch Services selected a different bundle.")
    let application = AXUIElementCreateApplication(running.processIdentifier)
    AXUIElementSetMessagingTimeout(application, 1)
    try waitForDocument(second, tabs: [first, second], recognizing: knownNames, in: application)

    for (request, expected, tabs) in [(alias, first, [first, second]), (third, third, sources)] {
        let reused = try open([request], with: bundle, home: home, newInstance: false)
        try check(reused.processIdentifier == running.processIdentifier, "Launch Services did not reuse the fixture app.")
        try waitForDocument(expected, tabs: tabs, recognizing: knownNames, in: application)
    }

    let final = try sources.map { try Data(contentsOf: $0) }
    try check(final == original, "A document-open request changed an input file.")
    let finalExecutable = try Data(contentsOf: binary)
    try check(finalExecutable == executable, "The executable changed during the test.")
    let digest = SHA256.hash(data: executable).map { String(format: "%02x", $0) }.joined()
    let receipt: [String: Any] = [
        "binary_sha256": digest,
        "bundle_identifier": identifier,
        "native_version": appBundle.infoDictionary?["CFBundleShortVersionString"] as? String ?? "",
        "native_build": appBundle.infoDictionary?["CFBundleVersion"] as? String ?? "",
        "executable_architecture": running.executableArchitecture,
        "macos": ProcessInfo.processInfo.operatingSystemVersionString,
        "cold_tabs": Array(names.prefix(2)),
        "warm_tabs": names,
        "warm_alias_reused_original_tab": true,
        "represented_document_verified": true,
        "input_bytes_unchanged": true,
    ]
    let output = try JSONSerialization.data(withJSONObject: receipt, options: [.prettyPrinted, .sortedKeys])
    print(String(decoding: output, as: UTF8.self))
}

do {
    try main(Array(CommandLine.arguments.dropFirst()))
} catch {
    FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
    exit(1)
}
