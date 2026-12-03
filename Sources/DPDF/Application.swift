import AppKit

@main
enum DPDFApplication {
    static func main() {
        if Array(CommandLine.arguments.dropFirst()) == [PrintQueueDiscovery.command] {
            do {
                try PrintQueueDiscovery.report()
                exit(0)
            } catch {
                exit(1)
            }
        }
        if let status = ReaderCommand.runIfRequested(Array(CommandLine.arguments.dropFirst())) { exit(status) }
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let delegate = AppDelegate()
        app.delegate = delegate
        app.run()
        withExtendedLifetime(delegate) {}
    }
}

private final class AppDelegate: NSObject, NSApplicationDelegate {
    private var workspace: Workspace?
    private lazy var aboutPanel = AboutPanel()

    private func prepareWorkspace() -> Workspace {
        if let workspace { return workspace }
        let workspace = Workspace(preferences: .standard)
        workspace.configureDraftRecovery()
        self.workspace = workspace
        NSApp.mainMenu = makeMenu(for: workspace)
        return workspace
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let workspace = prepareWorkspace()
        let urls = CommandLine.arguments.dropFirst()
            .filter { !$0.hasPrefix("-psn_") }
            .map { URL(fileURLWithPath: $0) }
        workspace.openFiles(urls)
        NSApp.activate(ignoringOtherApps: true)
    }

    func application(_ sender: NSApplication, openFiles filenames: [String]) {
        prepareWorkspace().openFiles(filenames.map { URL(fileURLWithPath: $0) })
        sender.reply(toOpenOrPrint: .success)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        prepareWorkspace().show()
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        workspace?.requestQuit { sender.reply(toApplicationShouldTerminate: $0) } ?? .terminateNow
    }

    @objc private func showAbout() {
        aboutPanel.show(appearance: workspace?.window.appearance)
    }

    private func makeMenu(for workspace: Workspace) -> NSMenu {
        let menu = NSMenu()
        let app = submenu("dPDF", in: menu)
        add("About dPDF", to: app, action: #selector(showAbout), target: self)
        app.addItem(.separator())
        add("Hide dPDF", to: app, action: #selector(NSApplication.hide(_:)), key: "h", target: NSApp)
        add("Quit dPDF", to: app, action: #selector(NSApplication.terminate(_:)), key: "q", target: NSApp)

        let file = submenu("File", in: menu)
        add("Open…", to: file, action: #selector(Workspace.openPanel), key: "o", target: workspace)
        add("Open PDF in New Tab", to: file, action: #selector(Workspace.openInNewTab), target: workspace)
        add("Recover Draft…", to: file, action: #selector(Workspace.recoverDraft), target: workspace)
        add("Cancel Draft Recovery", to: file, action: #selector(Workspace.cancelDraftRecovery), target: workspace)
        add("Export Review Copy…", to: file, action: #selector(Workspace.exportReviewCopy), target: workspace)
        add("Cancel Review or Mark Export", to: file, action: #selector(Workspace.cancelDraftExports), target: workspace)
        add("Share PDF…", to: file, action: #selector(Workspace.sharePDF), target: workspace)
        add("Automatically Back Up PDF Drafts", to: file, action: #selector(Workspace.toggleDraftRecovery), target: workspace)
        add("Delete All Recovery Drafts…", to: file, action: #selector(Workspace.deleteRecoveryDrafts), target: workspace)
        add("Save As…", to: file, action: #selector(Workspace.savePanel), key: "s", target: workspace)
        add("Save As…", to: file, action: #selector(Workspace.savePanel), key: "s",
            modifiers: [.command, .shift], target: workspace).isAlternate = true
        add("Print…", to: file, action: #selector(Workspace.printDocument), key: "p", target: workspace)
        add("Quick Print…", to: file, action: #selector(Workspace.quickPrintDocument), target: workspace)
        add("Edit Pages…", to: file, action: #selector(Workspace.editPages), target: workspace)
        add("Cancel Page Export", to: file, action: #selector(Workspace.cancelPageExport), target: workspace)
        add("Marks…", to: file, action: #selector(Workspace.marksStudio), target: workspace)
        add("Import Mark to PDF…", to: file, action: #selector(Workspace.placeMark), target: workspace)
        add("Saved Marks…", to: file, action: #selector(Workspace.placeSavedMark), target: workspace)
        add("Show in Finder", to: file, action: #selector(Workspace.revealSavedFile), target: workspace)
        add("Copy File Path", to: file, action: #selector(Workspace.copySavedFilePath), target: workspace)
        file.addItem(.separator())
        add("Close Tab", to: file, action: #selector(Workspace.closeDocument), key: "w", target: workspace)

        let edit = submenu("Edit", in: menu)
        add("Undo Draft Mark", to: edit, action: #selector(Workspace.undoMark), target: workspace)
        add("Redo Draft Mark", to: edit, action: #selector(Workspace.redoMark), target: workspace)
        add("Edit Draft Marks…", to: edit, action: #selector(Workspace.editDraftMarks), target: workspace)
        add("Remove Last Draft Mark", to: edit, action: #selector(Workspace.removeLastMark), target: workspace)
        edit.addItem(.separator())
        add("Cut", to: edit, action: #selector(NSText.cut(_:)), key: "x")
        add("Copy", to: edit, action: #selector(NSText.copy(_:)), key: "c")
        add("Paste", to: edit, action: #selector(NSText.paste(_:)), key: "v")
        add("Paste Signature or Stamp…", to: edit, action: #selector(Workspace.pasteMark), target: workspace)
        add("Select All", to: edit, action: #selector(NSText.selectAll(_:)), key: "a")
        add("Select Text in Area…", to: edit, action: #selector(Workspace.selectTextArea), target: workspace)
        edit.addItem(.separator())
        add("Find…", to: edit, action: #selector(Workspace.showFind), key: "f", target: workspace)
        add("Find Next", to: edit, action: #selector(Workspace.nextMatch), key: "g", target: workspace)
        add("Find Previous", to: edit, action: #selector(Workspace.previousMatch), key: "g",
            modifiers: [.command, .shift], target: workspace)
        add("Find Next", to: edit, action: #selector(Workspace.nextMatch), key: "\u{F706}",
            modifiers: [], target: workspace).isHidden = true
        add("Find Previous", to: edit, action: #selector(Workspace.previousMatch), key: "\u{F706}",
            modifiers: [.shift], target: workspace).isHidden = true
        edit.items.suffix(2).forEach { $0.allowsKeyEquivalentWhenHidden = true }

        let view = submenu("View", in: menu)
        add("New Review Revision…", to: view, action: #selector(Workspace.newReviewRevision), target: workspace)
        add("Add Review Remark…", to: view, action: #selector(Workspace.addReviewRemark), target: workspace)
        add("Edit Review Remark…", to: view, action: #selector(Workspace.editReviewRemark), target: workspace)
        add("Review Revisions…", to: view, action: #selector(Workspace.reviewRevisions), target: workspace)
        add("Go to Review Remark…", to: view, action: #selector(Workspace.goToReviewRemark), target: workspace)
        add("Undo Review Edit", to: view, action: #selector(Workspace.undoReviewEdit), target: workspace)
        add("Redo Review Edit", to: view, action: #selector(Workspace.redoReviewEdit), target: workspace)
        add("Toggle Sidebar", to: view, action: #selector(Workspace.toggleSidebar), key: "\u{F70C}",
            modifiers: [], target: workspace)
        let appearance = submenu("Appearance", in: view)
        for choice in ReaderAppearance.allCases {
            let item = add(choice.rawValue, to: appearance, action: #selector(Workspace.changeAppearance(_:)), target: workspace)
            item.representedObject = choice.rawValue
        }
        add("Fit Width", to: view, action: #selector(Workspace.fitWidth), key: "0", target: workspace)
        add("Fit Page", to: view, action: #selector(Workspace.fitPage), target: workspace)
        add("Retry Page Size Preparation", to: view, action: #selector(Workspace.retryPageSizes), target: workspace)
        add("Actual Size", to: view, action: #selector(Workspace.actualSize), key: "1", target: workspace)
        add("Zoom In", to: view, action: #selector(Workspace.zoomIn), key: "=", target: workspace)
        add("Zoom Out", to: view, action: #selector(Workspace.zoomOut), key: "-", target: workspace)
        add("Rotate View Clockwise", to: view, action: #selector(Workspace.rotate), target: workspace)
        return menu
    }

    private func submenu(_ title: String, in menu: NSMenu) -> NSMenu {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let submenu = NSMenu(title: title)
        item.submenu = submenu
        menu.addItem(item)
        return submenu
    }

    @discardableResult
    private func add(_ title: String, to menu: NSMenu, action: Selector, key: String = "",
                     modifiers: NSEvent.ModifierFlags = .command, target: AnyObject? = nil) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.keyEquivalentModifierMask = modifiers
        item.target = target
        menu.addItem(item)
        return item
    }
}
