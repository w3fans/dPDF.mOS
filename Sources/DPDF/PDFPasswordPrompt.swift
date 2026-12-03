import AppKit

final class PDFPasswordPrompt: NSObject {
    private let opened: OpenedPDF
    private let checkPassword: OpenedPDF.PasswordCheck
    private let alert = NSAlert()
    private let password = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 242, height: 24))
    private var execution: PrintExecution?

    init(_ opened: OpenedPDF, checkPassword: OpenedPDF.PasswordCheck? = nil) {
        self.opened = opened
        self.checkPassword = checkPassword ?? opened.preparePasswordCheck()
        super.init()
        alert.messageText = "Unlock \(opened.url.lastPathComponent)"
        alert.informativeText = "Enter the PDF password."
        password.placeholderString = "Password"
        password.setAccessibilityLabel("PDF password")
        alert.accessoryView = password
        let unlock = alert.addButton(withTitle: "Unlock")
        unlock.target = self
        unlock.action = #selector(submit)
        let cancel = alert.addButton(withTitle: "Cancel")
        cancel.keyEquivalent = "\u{1b}"
        cancel.target = self
        cancel.action = #selector(cancelPrompt)
        alert.window.initialFirstResponder = password
    }

    func run() -> Bool {
        defer { execution?.cancelPreparation() }
        return alert.runModal() == .alertFirstButtonReturn && !opened.document.isLocked
    }

    @objc private func submit() {
        guard execution == nil else { return }
        let value = password.currentEditor()?.string ?? password.stringValue
        password.currentEditor()?.string = ""
        password.stringValue = ""
        guard ProtectedPDF.canSendPassword(value) else {
            show(ProtectedPDFError.invalidPassword.localizedDescription)
            return
        }
        let execution = PrintExecution()
        self.execution = execution
        show("Unlocking PDF…")
        password.isEnabled = false
        alert.buttons[0].isEnabled = false
        DispatchQueue.global(qos: .userInitiated).async { [checkPassword, weak self] in
            let result = checkPassword(value, execution)
            let runLoop = CFRunLoopGetMain()
            let modes = [RunLoop.Mode.default.rawValue, RunLoop.Mode.modalPanel.rawValue] as CFArray
            CFRunLoopPerformBlock(runLoop, modes) { [weak self] in
                guard let self, self.execution === execution, !execution.wasCancelled else { return }
                self.finish(result, password: value)
            }
            CFRunLoopWakeUp(runLoop)
        }
    }

    @objc private func cancelPrompt() {
        execution?.cancelPreparation()
        execution = nil
        NSApp.stopModal(withCode: .alertSecondButtonReturn)
    }

    private func finish(_ result: OpenedPDF.PasswordResult, password value: String) {
        execution = nil
        if opened.acceptPassword(result, value: value) {
            NSApp.stopModal(withCode: .alertFirstButtonReturn)
            return
        }
        switch result {
        case .unsupported: show(OpenedPDF.unsupportedNativePasswordMessage)
        default: show("The password did not match. Try again.")
        }
        password.isEnabled = true
        alert.buttons[0].isEnabled = true
        alert.window.makeFirstResponder(password)
    }

    private func show(_ message: String) {
        alert.informativeText = message
        alert.layout()
    }
}
