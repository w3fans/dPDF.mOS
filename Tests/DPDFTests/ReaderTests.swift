import AppKit
import CoreText
import PDFKit
import XCTest
@testable import DPDF

final class ReaderTests: XCTestCase {
    func testNativeExecutionArchitecture() {
        #if arch(arm64)
        let architecture = "arm64"
        #elseif arch(x86_64)
        let architecture = "x86_64"
        #else
        let architecture = "unknown"
        #endif
        XCTAssertNotEqual(architecture, "unknown")
        if let expected = ProcessInfo.processInfo.environment["DPDF_EXPECTED_ARCH"] {
            XCTAssertEqual(architecture, expected)
        }
        print("DPDF_XCTEST_ARCH=\(architecture)")
    }

    func testInvalidDocument() throws {
        let directory = try TestDirectory()
        let source = directory.file("invalid.pdf")
        try Data("invalid fixture".utf8).write(to: source)
        XCTAssertThrowsError(try OpenedPDF(url: source))
        XCTAssertThrowsError(try OpenedPDF(url: directory.file("missing.pdf")))
    }

    func testSaveAsKeepsOpenedBytesAfterSourceChangesAndViewRotation() throws {
        let directory = try TestDirectory()
        let source = directory.file("original.pdf")
        let output = directory.file("copy.pdf")
        let original = fixture()
        let replacement = fixture(pages: 2)
        try original.write(to: source)
        try replacement.write(to: output)
        let opened = try OpenedPDF(url: source)
        opened.document.page(at: 0)?.rotation = 90
        try replacement.write(to: source, options: .atomic)

        try opened.saveAs(output)
        XCTAssertEqual(try Data(contentsOf: output), original)
        XCTAssertEqual(try Data(contentsOf: source), replacement)
        try FileManager.default.removeItem(at: source)
        try opened.saveAs(output)
        XCTAssertEqual(try Data(contentsOf: output), original)
        XCTAssertThrowsError(try opened.saveAs(source))
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
    }

    func testSaveAsProtectsAliasesAndOtherOpenSources() throws {
        let directory = try TestDirectory()
        let source = directory.file("original.pdf")
        let hardLink = directory.file("hard-link.pdf")
        let symLink = directory.file("symlink.pdf")
        let otherSource = directory.file("other.pdf")
        let directoryLink = directory.file("elsewhere")
        let original = fixture()
        let other = fixture(pages: 2)
        try original.write(to: source)
        try other.write(to: otherSource)
        let files = FileManager.default
        try files.linkItem(at: source, to: hardLink)
        try files.createSymbolicLink(at: symLink, withDestinationURL: source)
        try files.createSymbolicLink(at: directoryLink, withDestinationURL: directory.url)
        let opened = try OpenedPDF(url: symLink)
        let openedOther = try OpenedPDF(url: otherSource)

        for path in [source, symLink, hardLink, directoryLink.appendingPathComponent("original.pdf")] {
            XCTAssertThrowsError(try opened.saveAs(path))
        }
        XCTAssertThrowsError(try opened.saveAs(otherSource, protecting: [openedOther.source]))
        XCTAssertEqual(try Data(contentsOf: otherSource), other)
        XCTAssertEqual(try Data(contentsOf: source), original)
        XCTAssertEqual(try Data(contentsOf: symLink), original)
        XCTAssertEqual(try Data(contentsOf: hardLink), original)
        XCTAssertThrowsError(try opened.saveAs(directory.file("nonexistent/output.pdf")))
        XCTAssertThrowsError(try opened.saveAs(directoryLink))
    }

    func testStagedSaveRefusesAChangedDestinationFolderAndRemovesItsTemporaryPDF() throws {
        let directory = try TestDirectory()
        let files = FileManager.default
        let source = directory.file("source.pdf")
        let chosen = directory.file("exports")
        let moved = directory.file("moved exports")
        let alternate = directory.file("alternate")
        let alias = directory.file("selected folder")
        let name = "copy.pdf"
        let original = fixture(pages: 3)
        let prior = fixture(pages: 2)
        let unrelated = fixture(pages: 1)
        try original.write(to: source)
        try files.createDirectory(at: chosen, withIntermediateDirectories: false)
        try files.createDirectory(at: alternate, withIntermediateDirectories: false)
        try prior.write(to: chosen.appendingPathComponent(name))
        try unrelated.write(to: alternate.appendingPathComponent(name))
        let opened = try OpenedPDF(url: source)

        func refuse(_ staged: PDFStagedWrite) {
            XCTAssertThrowsError(try staged.publish(protecting: [])) {
                guard case PDFError.destinationDirectoryChanged = $0 else { return XCTFail("Unexpected result: \($0)") }
            }
            staged.discard()
        }

        let pending = try opened.stageCopy(to: chosen.appendingPathComponent(name), protecting: [])
        try files.moveItem(at: chosen, to: moved)
        try files.createDirectory(at: chosen, withIntermediateDirectories: false)
        try unrelated.write(to: chosen.appendingPathComponent(name))
        XCTAssertEqual(try pending.pageCount(), 3)
        refuse(pending)
        XCTAssertEqual(try files.contentsOfDirectory(atPath: moved.path), [name])
        XCTAssertEqual(try Data(contentsOf: moved.appendingPathComponent(name)), prior)
        XCTAssertEqual(try Data(contentsOf: chosen.appendingPathComponent(name)), unrelated)

        try files.createSymbolicLink(at: alias, withDestinationURL: moved)
        let pendingThroughAlias = try opened.stageCopy(to: alias.appendingPathComponent(name), protecting: [])
        try files.removeItem(at: alias)
        try files.createSymbolicLink(at: alias, withDestinationURL: alternate)
        refuse(pendingThroughAlias)
        XCTAssertEqual(try files.contentsOfDirectory(atPath: moved.path), [name])
        XCTAssertEqual(try Data(contentsOf: moved.appendingPathComponent(name)), prior)
        XCTAssertEqual(try Data(contentsOf: alternate.appendingPathComponent(name)), unrelated)
        XCTAssertEqual(try Data(contentsOf: source), original)

        let dropFolder = directory.file("write-only drop folder")
        try files.createDirectory(at: dropFolder, withIntermediateDirectories: false)
        try files.setAttributes([.posixPermissions: 0o300], ofItemAtPath: dropFolder.path)
        defer { try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dropFolder.path) }
        let dropCopy = dropFolder.appendingPathComponent(name)
        try opened.saveAs(dropCopy)
        XCTAssertEqual(try Data(contentsOf: dropCopy), original)
    }

    func testEncryptedSaveAsCopiesCiphertext() throws {
        let directory = try TestDirectory()
        let source = directory.file("locked.pdf")
        let copy = directory.file("copy.pdf")
        let document = try XCTUnwrap(PDFDocument(data: fixture()))
        let encrypted = try XCTUnwrap(document.dataRepresentation(options: [
            PDFDocumentWriteOption.ownerPasswordOption: "owner fixture password",
            PDFDocumentWriteOption.userPasswordOption: "reader fixture password"
        ]))
        try encrypted.write(to: source)
        let opened = try OpenedPDF(url: source)
        XCTAssertTrue(opened.document.isLocked)
        XCTAssertFalse(opened.document.unlock(withPassword: "other password"))
        XCTAssertTrue(opened.document.unlock(withPassword: "reader fixture password"))
        try opened.saveAs(copy)
        XCTAssertEqual(try Data(contentsOf: copy), encrypted)
        XCTAssertTrue(try OpenedPDF(url: copy).document.isLocked)
    }

    func testEditedCopyWarnsForExistingSignatureAndSkipsBlankFields() throws {
        _ = NSApplication.shared
        let directory = try TestDirectory()
        let source = directory.file("signed.pdf")
        let validShape = "<< /Type /Sig /Filter /Adobe.PPKLite /SubFilter /adbe.pkcs7.detached /ByteRange [0 40 56 50] /Contents <30010203> >>"
        let widget = "<< /Type /Annot /Subtype /Widget /Parent 9 0 R /Rect [45 355 260 380] /P 4 0 R >>"
        let signatureField = "<< /FT /Sig /T (Signed Field) /Kids [8 0 R] /V 10 0 R >>"
        let signed = fixture(pages: 1, pageAnnotations: [[widget]], catalogEntries: " /AcroForm << /Fields [9 0 R] >>",
                             extraObjects: [signatureField, validShape])
        try signed.write(to: source)
        let opened = try OpenedPDF(url: source)
        XCTAssertTrue(PDFSignatures.hasSignedFields(in: opened.document))
        let blank = fixture(pages: 1, pageAnnotations: [[widget]], catalogEntries: " /AcroForm << /Fields [9 0 R] >>",
                            extraObjects: ["<< /FT /Sig /T (Blank Field) /Kids [8 0 R] >>"])
        XCTAssertFalse(PDFSignatures.hasSignedFields(in: try XCTUnwrap(PDFDocument(data: blank))))
        let certified = fixture(pages: 1, catalogEntries: " /Perms << /DocMDP 8 0 R >>", extraObjects: [validShape])
        XCTAssertTrue(PDFSignatures.hasSignedFields(in: try XCTUnwrap(PDFDocument(data: certified))))

        let workspace = Workspace()
        defer { workspace.window.orderOut(nil) }
        func views(in view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views(in:)) }
        let timer = Timer(timeInterval: 0.2, repeats: false) { _ in
            guard let window = NSApp.modalWindow, let content = window.contentView else {
                XCTFail("Expected the existing signature warning")
                NSApp.stopModal(withCode: .alertSecondButtonReturn)
                return
            }
            let controls = views(in: content)
            XCTAssertTrue(controls.compactMap { $0 as? NSTextField }.contains {
                $0.stringValue == "Existing digital signatures"
            })
            if let cancel = controls.compactMap({ $0 as? NSButton }).first(where: { $0.title == "Cancel" }) {
                cancel.performClick(nil)
            } else {
                XCTFail("Expected Cancel in the signature warning")
                NSApp.stopModal(withCode: .alertSecondButtonReturn)
            }
        }
        RunLoop.main.add(timer, forMode: .modalPanel)
        defer { timer.invalidate() }
        XCTAssertFalse(workspace.confirmEditedCopy(of: opened))
        XCTAssertEqual(try Data(contentsOf: source), signed)
        let copy = directory.file("unchanged-copy.pdf")
        try opened.saveAs(copy)
        XCTAssertEqual(try Data(contentsOf: copy), signed)
    }

    func testPageExportWarnsBeforePublishingPagesFromASignedDonor() throws {
        _ = NSApplication.shared
        let directory = try TestDirectory()
        let tool = try qpdfTool()
        let source = directory.file("contract.pdf")
        let donor = directory.file("signed attachment.pdf")
        let output = directory.file("existing-output.pdf")
        let original = fixture(pages: 2)
        let signed = fixture(pages: 1, repeats: 4, catalogEntries: " /Perms << /DocMDP 8 0 R >>", extraObjects: [
            "<< /Type /Sig /Filter /Adobe.PPKLite /SubFilter /adbe.pkcs7.detached /ByteRange [0 40 56 50] /Contents <30010203> >>",
        ])
        let prior = fixture(pages: 4)
        try original.write(to: source)
        try signed.write(to: donor)
        try prior.write(to: output)
        XCTAssertTrue(PDFSignatures.hasSignedFields(in: try XCTUnwrap(PDFDocument(url: donor))))
        let workspace = Workspace()
        defer { workspace.window.orderOut(nil) }
        let tab = try workspace.addTab(OpenedPDF(url: source, protectedPDFTool: tool))
        let cancelExport = NSMenuItem(title: "Cancel Page Export", action: #selector(Workspace.cancelPageExport), keyEquivalent: "")

        func export(responding response: String) throws {
            try ReaderPasswordSmoke.drive([
                ("Edit Pages", { dialog in
                    guard let operation = dialog.views.compactMap({ $0 as? NSPopUpButton })
                        .first(where: { $0.item(withTitle: PageEditMode.append.rawValue) != nil }) else { return false }
                    operation.selectItem(withTitle: PageEditMode.append.rawValue)
                    return dialog.click("Continue")
                }),
                ("Existing digital signatures in page inputs", { dialog in
                    XCTAssertTrue(dialog.views.compactMap { $0 as? NSTextField }
                        .contains { $0.stringValue.contains(donor.lastPathComponent) })
                    XCTAssertEqual(try Data(contentsOf: output), prior)
                    XCTAssertNil(tab.savedCopy)
                    XCTAssertTrue(workspace.validateMenuItem(cancelExport))
                    return dialog.click(response)
                }),
            ]) {
                workspace.runPageEditor(choosingInputs: { mode in
                    XCTAssertEqual(mode, .append)
                    return [donor]
                }) { _ in output }
                try ReaderUISmoke.wait("the signed page export decision") { !workspace.validateMenuItem(cancelExport) }
            }
        }

        try export(responding: "Cancel")
        XCTAssertEqual(try Data(contentsOf: output), prior)
        XCTAssertTrue(workspace.active === tab)
        XCTAssertNil(tab.savedCopy)
        XCTAssertEqual(tab.pendingPageEditorSettings?.mode, .append)
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: directory.url.path)
            .contains { $0.hasPrefix(".dpdf-") })

        try export(responding: "Continue")
        XCTAssertEqual(tab.savedCopy, output)
        XCTAssertNil(tab.pendingPageEditorSettings)
        XCTAssertEqual(workspace.active?.opened.url, output)
        XCTAssertEqual(workspace.active?.opened.document.pageCount, 3)
        let expected = try rawStreams(at: source, in: directory, tool: tool) + rawStreams(at: donor, in: directory, tool: tool)
        XCTAssertEqual(try rawStreams(at: output, in: directory, tool: tool), expected)
        XCTAssertEqual(try Data(contentsOf: source), original)
        XCTAssertEqual(try Data(contentsOf: donor), signed)
    }

    func testProtectedPageEditingUsesUnlockedSnapshotAndChecksPermissions() throws {
        let directory = try TestDirectory()
        let tool = try qpdfTool()
        func protectedFile(_ name: String, permissions: PDFAccessPermissions? = nil) throws -> (OpenedPDF, Data) {
            let fixture = try XCTUnwrap(PDFDocument(data: fixture(pages: 2, pageAnnotations: [[],
                ["<< /Type /Annot /Subtype /Text /Rect [45 430 69 454] /F 4 /Contents (Keep this remark) >>"]
            ])))
            var options: [PDFDocumentWriteOption: Any] = [
                .ownerPasswordOption: "fixture owner password", .userPasswordOption: "  fixture reader  ",
            ]
            if let permissions { options[.accessPermissionsOption] = NSNumber(value: permissions.rawValue) }
            let encrypted = try XCTUnwrap(fixture.dataRepresentation(options: options))
            let path = directory.file(name + ".pdf")
            try encrypted.write(to: path)
            return (try OpenedPDF(url: path, protectedPDFTool: tool), encrypted)
        }
        let (source, encrypted) = try protectedFile("protected")
        let output = directory.file("edited.pdf")
        let rotate = PageEdit(mode: .rotate, pages: "2", sourcePages: "", inputs: [])
        XCTAssertThrowsError(try rotate.write(source, to: output, protecting: [], allowUnencryptedOutput: true))
        XCTAssertFalse(source.unlock(withPassword: "wrong"))
        XCTAssertTrue(source.unlock(withPassword: "  fixture reader  "))
        XCTAssertThrowsError(try rotate.write(source, to: output, protecting: []))
        XCTAssertThrowsError(try rotate.write(source, to: source.url, protecting: [], allowUnencryptedOutput: true))
        try rotate.write(source, to: output, protecting: [], allowUnencryptedOutput: true)
        let edited = try OpenedPDF(url: output)
        XCTAssertFalse(edited.document.isEncrypted)
        XCTAssertEqual(edited.document.pageCount, 2)
        XCTAssertEqual(edited.document.page(at: 0)?.rotation, 0)
        XCTAssertEqual(edited.document.page(at: 1)?.rotation, 90)
        XCTAssertEqual(edited.document.page(at: 1)?.annotations.first?.contents, "Keep this remark")
        XCTAssertEqual(edited.document.outlineRoot?.child(at: 0)?.label, "Last clause")
        XCTAssertEqual(edited.document.string, source.document.string)
        XCTAssertEqual(try Data(contentsOf: source.url), encrypted)

        let (restricted, original) = try protectedFile("restricted", permissions: .allowsHighQualityPrinting)
        XCTAssertTrue(restricted.unlock(withPassword: "  fixture reader  "))
        XCTAssertFalse(restricted.document.allowsDocumentAssembly)
        let beforeRejection = try Data(contentsOf: output)
        XCTAssertThrowsError(try rotate.write(restricted, to: output, protecting: [], allowUnencryptedOutput: true))
        XCTAssertEqual(try Data(contentsOf: output), beforeRejection)
        XCTAssertEqual(try Data(contentsOf: restricted.url), original)

        let plain = directory.file("unicode-input.pdf")
        try fixture(pages: 2, rotations: true).write(to: plain)
        let unicode = directory.file("unicode-locked.pdf")
        let reader = "  Žig čšž reader  "
        let owner = "  Žig čšž owner  "
        let job = directory.file("unicode-encryption.json")
        let settings: [String: Any] = [
            "inputFile": plain.path, "outputFile": unicode.path,
            "encrypt": ["userPassword": reader, "ownerPassword": owner,
                        "256bit": ["print": "low", "extract": "n", "modify": "none"]],
        ]
        XCTAssertTrue(FileManager.default.createFile(atPath: job.path, contents: try JSONSerialization.data(withJSONObject: settings),
                                                     attributes: [.posixPermissions: 0o600]))
        try PageAssembly.run(tool, arguments: ["--job-json-file=" + job.path])
        try FileManager.default.removeItem(at: job)
        let originalUnicode = try Data(contentsOf: unicode)
        let readOnly = try OpenedPDF(url: unicode, protectedPDFTool: tool)
        XCTAssertFalse(readOnly.unlock(withPassword: "  Žig čšž wrong  "))
        XCTAssertTrue(readOnly.document.isLocked)
        XCTAssertTrue(readOnly.unlock(withPassword: reader))
        XCTAssertEqual(readOnly.document.permissionsStatus, .user)
        XCTAssertFalse(readOnly.document.allowsCopying)
        XCTAssertFalse(readOnly.document.allowsCommenting)
        XCTAssertFalse(readOnly.document.allowsDocumentAssembly)
        let print = try readOnly.printSnapshot()
        let printable = try print.documentForPrinting()
        XCTAssertFalse(print.allowsHighQualityPrinting(in: printable))
        XCTAssertEqual(printable.pageCount, 2)
        XCTAssertThrowsError(try readOnly.documentForAnnotationPreview())
        XCTAssertThrowsError(try rotate.write(readOnly, to: output, protecting: [], allowUnencryptedOutput: true))
        let savedUnicode = directory.file("unicode-copy.pdf")
        try readOnly.saveAs(savedUnicode)
        XCTAssertEqual(try Data(contentsOf: savedUnicode), originalUnicode)
        let asOwner = try OpenedPDF(url: unicode, protectedPDFTool: tool)
        XCTAssertTrue(asOwner.unlock(withPassword: owner))
        XCTAssertEqual(asOwner.document.permissionsStatus, .owner)
        try rotate.write(asOwner, to: output, protecting: [], allowUnencryptedOutput: true)
        XCTAssertEqual(try Data(contentsOf: unicode), originalUnicode)
    }

    func testPasswordPromptRemainsCancellableWhileAuthenticating() throws {
        _ = NSApplication.shared
        let directory = try TestDirectory()
        let source = directory.file("protected.pdf")
        let password = "fixture reader"
        let input = try XCTUnwrap(PDFDocument(data: fixture(pages: 2)))
        let encrypted = try XCTUnwrap(input.dataRepresentation(options: [
            PDFDocumentWriteOption.ownerPasswordOption: "fixture owner",
            PDFDocumentWriteOption.userPasswordOption: password,
        ]))
        try encrypted.write(to: source)
        let opened = try OpenedPDF(url: source)
        let check = opened.preparePasswordCheck()
        let started = DispatchSemaphore(value: 0)
        let unpark = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)
        defer { unpark.signal() }
        let title = "Unlock protected.pdf"
        let prompt = PDFPasswordPrompt(opened) { value, execution in
            XCTAssertFalse(Thread.isMainThread)
            started.signal()
            defer { finished.signal() }
            guard unpark.wait(timeout: .now() + 10) == .success else { return .incorrect }
            XCTAssertTrue(execution.wasCancelled)
            return check(value, PrintExecution())
        }
        try ReaderPasswordSmoke.drive([
            (title, { dialog in
                guard let field = dialog.password else { return false }
                dialog.enter(String(repeating: "ž", count: 2049), into: field)
                return dialog.click("Unlock")
            }),
            (title, { dialog in
                guard dialog.hasText(ProtectedPDFError.invalidPassword.localizedDescription),
                      let field = dialog.password else { return false }
                XCTAssertEqual(dialog.entered(in: field), "")
                XCTAssertEqual(started.wait(timeout: .now()), .timedOut)
                dialog.enter(password, into: field)
                return dialog.click("Unlock")
            }),
            (title, { dialog in
                guard dialog.hasText("Unlocking PDF…"), started.wait(timeout: .now()) == .success else { return false }
                try dialog.escape()
                return true
            }),
        ]) {
            XCTAssertFalse(prompt.run())
        }
        unpark.signal()
        XCTAssertEqual(finished.wait(timeout: .now() + 3), .success)
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertTrue(opened.document.isLocked)

        try ReaderPasswordSmoke.drive([(title, { dialog in
            guard let field = dialog.password else { return false }
            dialog.enter(password, into: field)
            return dialog.click("Unlock")
        })]) {
            XCTAssertTrue(PDFPasswordPrompt(opened).run())
        }
        XCTAssertEqual(opened.document.pageCount, 2)
        XCTAssertEqual(opened.document.permissionsStatus, .user)
        XCTAssertEqual(try Data(contentsOf: source), encrypted)
    }

    func testProtectedReviewAndMarkDraftRecoveryRequiresPasswordAndPreservesCiphertext() throws {
        _ = NSApplication.shared
        let directory = try TestDirectory()
        let source = directory.file("protected.pdf")
        let storage = directory.file("Recovery")
        let tool = try qpdfTool()
        let password = "  fixture reader  "
        let document = try XCTUnwrap(PDFDocument(data: fixture(pages: 2)))
        let encrypted = try XCTUnwrap(document.dataRepresentation(options: [
            PDFDocumentWriteOption.ownerPasswordOption: "fixture owner",
            PDFDocumentWriteOption.userPasswordOption: password,
            PDFDocumentWriteOption.accessPermissionsOption: NSNumber(value: PDFAccessPermissions.allowsCommenting.rawValue),
        ]))
        try encrypted.write(to: source)

        let id: UUID
        do {
            let opened = try OpenedPDF(url: source, protectedPDFTool: tool)
            XCTAssertTrue(opened.unlock(withPassword: password))
            XCTAssertTrue(opened.document.allowsCommenting)
            XCTAssertFalse(opened.document.allowsDocumentAssembly)
            let preview = try opened.documentForAnnotationPreview()
            let page = try XCTUnwrap(preview.page(at: 1))
            let workspace = Workspace()
            let recovery = try DraftRecovery(root: storage, protectedPDFTool: tool)
            workspace.draftRecovery = recovery
            defer { workspace.window.orderOut(nil) }
            let tab = try workspace.addTab(opened)
            id = tab.recoveryID
            let canvas = try XCTUnwrap(CGContext(data: nil, width: 40, height: 20, bitsPerComponent: 8,
                                                 bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                                 bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            canvas.setFillColor(NSColor.systemRed.cgColor)
            canvas.fill(CGRect(x: 0, y: 0, width: 40, height: 20))
            let signature = PDFMark(image: try XCTUnwrap(canvas.makeImage()), label: "Signature", widthMM: 29,
                                    heightMM: 22, opacity: 1, center: CGPoint(x: 0.6, y: 0.4))
            try tab.addMark(signature, pageIndex: 1, sourcePage: page, protecting: [])
            let marked = directory.file("protected-signature.pdf")
            try PDFMark.write(tab.marks.map(\.placement), from: opened, to: marked, protecting: [],
                              allowUnencryptedOutput: true)
            let signed = try OpenedPDF(url: marked)
            XCTAssertFalse(signed.document.isEncrypted)
            XCTAssertEqual(signed.document.page(at: 1)?.annotations.map(\.type), ["Stamp"])
            let review = try tab.review.get()
            try review.addRevision(label: "Pending", to: tab.view)
            try review.addRemark(kind: .note, text: "Recovered note", rectangle: CGRect(x: 125, y: 430, width: 24, height: 24),
                                 on: try XCTUnwrap(opened.document.page(at: 1)), to: tab.view)
            let deadline = Date().addingTimeInterval(6)
            while Date() < deadline {
                if let (_, marks, checkpoint) = try? recovery.load(id), marks.count == 1, checkpoint != nil { break }
                RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            }
            let archive = try Data(contentsOf: storage.appendingPathComponent(id.uuidString + ".draft"))
            XCTAssertNotNil(archive.range(of: encrypted))
            XCTAssertNil(archive.range(of: Data(password.utf8)))
            XCTAssertEqual(try Data(contentsOf: source), encrypted)
            workspace.draftRecovery = nil
        }

        let recovery = try DraftRecovery(root: storage, protectedPDFTool: tool)
        let workspace = Workspace()
        workspace.draftRecovery = recovery
        defer { workspace.window.orderOut(nil) }
        XCTAssertThrowsError(try workspace.restoreDraft(id, from: recovery, unlockWith: { $0.unlock(withPassword: "wrong") }))
        XCTAssertTrue(workspace.tabs.isEmpty)
        XCTAssertEqual(try recovery.entries().map(\.id), [id])
        let restored = try workspace.restoreDraft(id, from: recovery, unlockWith: { $0.unlock(withPassword: password) })
        let review = try restored.review.get()
        XCTAssertEqual(review.visibleRemarks.map(\.text), ["Recovered note"])
        XCTAssertEqual(restored.marks.count, 1)
        let output = directory.file("approved.pdf")
        XCTAssertThrowsError(try waitForReviewCopy(in: workspace, of: restored, review: review, state: review.state, to: output))
        XCTAssertThrowsError(try waitForReviewCopy(in: workspace, of: restored, review: review, state: review.state,
                                                            to: source, allowUnencryptedOutput: true))
        try waitForReviewCopy(in: workspace, of: restored, review: review, state: review.state, to: output,
                                      allowUnencryptedOutput: true)
        let result = try OpenedPDF(url: output)
        XCTAssertFalse(result.document.isEncrypted)
        XCTAssertEqual(result.document.page(at: 1)?.annotations.map(\.type), ["Text", "Stamp"])
        XCTAssertEqual(try ReviewRevisions(document: result.document).visibleRemarks.map(\.text), ["Recovered note"])
        XCTAssertEqual(try Data(contentsOf: source), encrypted)
        XCTAssertTrue(try recovery.entries().isEmpty)
    }

    private func qpdfTool() throws -> URL {
        var environment = ProcessInfo.processInfo.environment
        if let configured = environment["DPDF_TEST_QPDF"] { environment["DPDF_QPDF_BINARY"] = configured }
        guard let executable = ProtectedPDF.locateTool(environment: environment, executable: Bundle.main.executableURL) else {
            throw XCTSkip("Protected PDF editing tests require qpdf")
        }
        return executable
    }

    func testQPDFDiscoveryHonorsConfiguredBundledAndPathInstallations() throws {
        let directory = try TestDirectory()
        let files = FileManager.default
        let binary = directory.file("Custom qpdf")
        let app = directory.file("Application")
        let path = directory.file("Tools")
        try files.createDirectory(at: app, withIntermediateDirectories: false)
        try files.createDirectory(at: path, withIntermediateDirectories: false)
        let bundled = app.appendingPathComponent("qpdf")
        let onPath = path.appendingPathComponent("qpdf")
        for executable in [binary, bundled, onPath] {
            try files.createSymbolicLink(at: executable, withDestinationURL: URL(fileURLWithPath: "/usr/bin/true"))
        }
        let reader = app.appendingPathComponent("dPDF")
        var environment = ["DPDF_QPDF_BINARY": binary.path, "PATH": ":relative:" + path.path]
        XCTAssertEqual(ProtectedPDF.locateTool(environment: environment, executable: reader)?.path, binary.path)
        environment["DPDF_QPDF_BINARY"] = app.path
        XCTAssertEqual(ProtectedPDF.locateTool(environment: environment, executable: reader)?.path, bundled.path)
        XCTAssertEqual(ProtectedPDF.locateTool(environment: environment, executable: nil)?.path, onPath.path)
    }

    func testSearchOccurrencesGeometryWrappingAndReplacement() throws {
        let document = try XCTUnwrap(PDFDocument(data: fixture(pages: 50, rotations: true)))
        let search = DocumentSearch(document: document)
        search.submit(" PAYMENT ")
        try finish(search)
        XCTAssertEqual(search.matches.count, 100)
        XCTAssertEqual(search.status, "1 / 100 matches")
        for (index, match) in search.matches.enumerated() {
            let page = try XCTUnwrap(match.pages.first)
            XCTAssertEqual(document.index(for: page), index / 2)
            let bounds = match.bounds(for: page)
            XCTAssertFalse(bounds.isEmpty)
            XCTAssertTrue(page.bounds(for: .cropBox).intersects(bounds))
        }
        search.step(-1)
        XCTAssertEqual(search.index, 99)
        search.submit("PAYMENT")
        XCTAssertEqual(search.index, 0)

        search.submit("clause")
        search.submit("clause 37")
        try finish(search)
        XCTAssertEqual(search.matches.count, 1)
        XCTAssertEqual(document.index(for: try XCTUnwrap(search.matches.first?.pages.first)), 36)
        search.submit("not present")
        try finish(search)
        XCTAssertEqual(search.status, "No matches")
        search.submit("   ")
        XCTAssertFalse(search.searching)
        XCTAssertTrue(search.matches.isEmpty)
        XCTAssertEqual(search.status, "")
    }

    func testSearchLimitAndInFlightCancellation() throws {
        let exactDocument = try XCTUnwrap(PDFDocument(data: fixture(pages: 200, repeats: 50)))
        let exactSearch = DocumentSearch(document: exactDocument)
        exactSearch.submit("payment")
        try finish(exactSearch)
        XCTAssertEqual(exactSearch.status, "1 / 10000 matches")
        XCTAssertFalse(exactSearch.truncated)

        let document = try XCTUnwrap(PDFDocument(data: fixture(pages: 240, repeats: 48)))
        let search = DocumentSearch(document: document)
        search.submit("payment")
        RunLoop.main.run(until: Date().addingTimeInterval(0.002))
        search.submit("clause 239")
        try finish(search)
        XCTAssertEqual(search.matches.count, 1)
        search.submit("payment")
        try finish(search)
        XCTAssertEqual(search.matches.count, 10_000)
        XCTAssertTrue(search.truncated)
        search.submit("clause 1 payment")
        try finish(search)
        XCTAssertEqual(search.matches.count, 1)
    }

    func testPDFKitRendersCroppedPortraitAndRotatedPage() throws {
        let document = try XCTUnwrap(PDFDocument(data: fixture(rotations: true)))
        for index in 0..<3 {
            let page = try XCTUnwrap(document.page(at: index))
            let thumbnail = page.thumbnail(of: NSSize(width: 288, height: 288), for: .cropBox)
            XCTAssertEqual(thumbnail.size.width > thumbnail.size.height, index == 1)
            let data = try XCTUnwrap(thumbnail.tiffRepresentation)
            let bitmap = try XCTUnwrap(NSBitmapImageRep(data: data))
            let hasText = (0..<bitmap.pixelsHigh).contains { y in
                (0..<bitmap.pixelsWide).contains { x in
                    guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else {
                        return false
                    }
                    return color.alphaComponent > 0.9 && color.redComponent < 0.6
                }
            }
            XCTAssertTrue(hasText)
        }
    }

    func testWorkspaceTabsNavigationZoomAndTemporaryHighlights() throws {
        _ = NSApplication.shared
        let directory = try TestDirectory()
        let first = directory.file("first.pdf")
        let second = directory.file("second.pdf")
        try fixture(pages: 5).write(to: first)
        try fixture(pages: 2).write(to: second)
        let workspace = Workspace()
        openAndWait([first, second], in: workspace)
        defer { workspace.window.orderOut(nil) }
        XCTAssertEqual(workspace.tabs.count, 2)
        XCTAssertEqual(workspace.active?.opened.url, second)

        workspace.cycleTabs(-1)
        let tab = try XCTUnwrap(workspace.active)
        XCTAssertEqual(tab.opened.url, first)
        XCTAssertGreaterThan(tab.view.bounds.width, 100)
        XCTAssertGreaterThan(tab.view.bounds.height, 100)
        workspace.pageField.stringValue = "4"
        workspace.jumpToPage()
        XCTAssertEqual(tab.pageNumber, 4)
        workspace.nextPage()
        XCTAssertEqual(tab.pageNumber, 5)
        workspace.nextPage()
        XCTAssertEqual(tab.pageNumber, 5)
        tab.setLayout(.twoUp)
        tab.go(to: 1)
        workspace.nextPage()
        XCTAssertEqual(tab.pageNumber, 3)
        workspace.nextPage()
        XCTAssertEqual(tab.pageNumber, 5)
        tab.setLayout(.singlePage)
        workspace.zoomField.stringValue = "128%"
        workspace.enterZoom()
        XCTAssertEqual(tab.view.scaleFactor, 1.28, accuracy: 0.001)

        workspace.cycleTabs(1)
        XCTAssertEqual(workspace.active?.pageNumber, 1)
        workspace.cycleTabs(-1)
        XCTAssertEqual(tab.pageNumber, 5)
        XCTAssertEqual(tab.view.scaleFactor, 1.28, accuracy: 0.001)
        workspace.showFind()
        workspace.searchField.stringValue = "payment"
        workspace.submitFind()
        try finish(tab.search)
        XCTAssertEqual(tab.view.highlightedSelections?.count, 2)
        XCTAssertEqual(tab.view.currentPage, tab.opened.document.page(at: 0))
        workspace.previousMatch()
        XCTAssertEqual(tab.view.currentPage, tab.opened.document.page(at: 4))
        workspace.rotate()
        XCTAssertEqual(tab.opened.document.page(at: 0)?.rotation, 90)
        workspace.fitPage()
        let fitted = tab.view.scaleFactor
        workspace.fitWidth()
        XCTAssertGreaterThan(tab.view.scaleFactor, fitted)
        let rotatedPage = try XCTUnwrap(tab.view.currentPage)
        let displayWidth = tab.view.convert(rotatedPage.bounds(for: .cropBox), from: rotatedPage).width
        XCTAssertEqual(displayWidth, tab.view.readingViewport.width - 24, accuracy: 0.5)

        workspace.close(workspace.tabs[1])
        XCTAssertTrue(workspace.active === tab)
        workspace.closeDocument()
        XCTAssertTrue(workspace.tabs.isEmpty)
        XCTAssertNil(workspace.active)
    }

    func testTabStripRevealsActiveTabWhenOverflowing() throws {
        _ = NSApplication.shared
        let directory = try TestDirectory()
        let source = directory.file("A long generated name for a contract.pdf")
        try fixture().write(to: source)
        let tabs = try (0..<12).map { _ in ReaderTab(try OpenedPDF(url: source)) }
        let strip = TabStrip()
        strip.frame = NSRect(x: 0, y: 0, width: 420, height: 39)
        strip.update(tabs, active: tabs.last, select: { _ in }, close: { _ in })
        let documentView = try XCTUnwrap(strip.documentView)
        XCTAssertGreaterThan(documentView.bounds.width, strip.bounds.width)
        let last = try XCTUnwrap(documentView.subviews.last)
        XCTAssertTrue(strip.documentVisibleRect.contains(last.frame))

        strip.update(tabs, active: tabs.first, select: { _ in }, close: { _ in })
        let first = try XCTUnwrap(documentView.subviews.first)
        XCTAssertTrue(strip.documentVisibleRect.contains(first.frame))
    }

    func testSharedCroppedCorpusPreservesSearchAndSaveAs() throws {
        let directory = try TestDirectory()
        let original = try makeSharedPDF(in: directory, pages: 50, arguments: ["--rotate", "90", "--crop"])
        let bytes = try Data(contentsOf: original)
        let opened = try OpenedPDF(url: original)
        XCTAssertEqual(opened.document.pageCount, 50)
        let page = try XCTUnwrap(opened.document.page(at: 0))
        XCTAssertEqual(page.rotation, 90)
        XCTAssertNotEqual(page.bounds(for: .cropBox), page.bounds(for: .mediaBox))
        let search = DocumentSearch(document: opened.document)
        search.submit("PAYMENT")
        try finish(search)
        XCTAssertEqual(search.matches.count, 100)
        XCTAssertEqual(search.matches.last?.pages.first, opened.document.page(at: 49))

        page.rotation = 180
        let copy = directory.file("copy.pdf")
        try opened.saveAs(copy)
        XCTAssertEqual(try Data(contentsOf: copy), bytes)
        XCTAssertEqual(try Data(contentsOf: original), bytes)
    }

    func testNativeTabShortcutAndPageSelectionUseTheActiveTab() throws {
        _ = NSApplication.shared
        let directory = try TestDirectory()
        let original = try makeSharedPDF(in: directory, pages: 3)
        let other = directory.file("other.pdf")
        try fixture().write(to: other)
        let workspace = Workspace()
        openAndWait([original, other], in: workspace)
        defer { workspace.window.orderOut(nil) }
        let key = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.control], timestamp: 0,
            windowNumber: workspace.window.windowNumber, context: nil, characters: "\t",
            charactersIgnoringModifiers: "\t", isARepeat: false, keyCode: 48
        ))
        XCTAssertTrue(workspace.window.performKeyEquivalent(with: key))
        let tab = try XCTUnwrap(workspace.active)
        XCTAssertEqual(tab.opened.url, original)
        XCTAssertEqual(workspace.pageField.accessibilityLabel(), "Page number")
        XCTAssertEqual(workspace.searchField.accessibilityLabel(), "Find text in this document")

        tab.go(to: 2)
        let menu = AppDelegate().makeMenu(for: workspace)
        let editMenu = try XCTUnwrap(menu.item(withTitle: "Edit")?.submenu)
        let selectAll = try XCTUnwrap(editMenu.item(withTitle: "Select All"))
        let selectAction = try XCTUnwrap(selectAll.action)
        XCTAssertEqual(selectAll.keyEquivalent, "a")
        XCTAssertEqual(selectAll.keyEquivalentModifierMask, .command)
        XCTAssertNil(selectAll.target)
        func selectAllInFocusedView() throws {
            let responder = try XCTUnwrap(workspace.window.firstResponder)
            XCTAssertTrue(responder.tryToPerform(selectAction, with: selectAll))
        }
        func selectPageText() throws {
            tab.view.clearSelection()
            try selectAllInFocusedView()
            let selection = try XCTUnwrap(tab.view.currentSelection)
            XCTAssertEqual(selection.pages, [try XCTUnwrap(tab.opened.document.page(at: 1))])
            let selectedText = try XCTUnwrap(selection.string)
            XCTAssertTrue(selectedText.contains("Review clause 2:"))
            XCTAssertFalse(selectedText.contains("Review clause 1:"))
            XCTAssertFalse(selectedText.contains("Review clause 3:"))
        }

        XCTAssertTrue(workspace.window.makeFirstResponder(tab.view))
        try selectPageText()
        let canvas = try XCTUnwrap(CGContext(data: nil, width: 40, height: 20, bitsPerComponent: 8,
                                             bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let stamp = PDFMark(image: try XCTUnwrap(canvas.makeImage()), label: "Stamp", widthMM: 29,
                            opacity: 1, center: CGPoint(x: 0.5, y: 0.5))
        try workspace.armMarkPlacement(stamp, in: tab, protecting: [])
        try selectPageText()
        XCTAssertTrue(tab.view.hasPendingMarkPlacement)
        XCTAssertTrue(tab.marks.isEmpty)

        let scroll = try XCTUnwrap(tab.view.documentView?.enclosingScrollView)
        scroll.scrollerStyle = .legacy
        scroll.tile()
        tab.setZoom(3)
        tab.go(to: 2)
        let scroller = try XCTUnwrap(scroll.verticalScroller)
        XCTAssertFalse(scroller.isHiddenOrHasHiddenAncestor)
        let point = scroller.convert(CGPoint(x: scroller.bounds.midX, y: scroller.bounds.midY), to: nil)
        XCTAssertFalse(tab.view.readingViewport.contains(tab.view.convert(point, from: nil)))
        let scrollbarClick = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [],
                                                              timestamp: 0, windowNumber: workspace.window.windowNumber,
                                                              context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        XCTAssertFalse(tab.view.handlePageGesture(scrollbarClick))
        XCTAssertTrue(tab.view.hasPendingMarkPlacement)

        let review = try tab.review.get()
        try workspace.armReviewPlacement(.note, contents: "Pending note", tab: tab, review: review)
        try selectPageText()
        XCTAssertFalse(tab.view.handlePageGesture(scrollbarClick))
        XCTAssertTrue(tab.view.hasPendingReviewPlacement)
        XCTAssertTrue(review.visibleRemarks.isEmpty)
        tab.view.clearSelection()
        workspace.showFind()
        let editor = try XCTUnwrap(workspace.searchField.currentEditor())
        editor.string = "find this text"
        editor.selectedRange = NSRange(location: 0, length: 0)
        try selectAllInFocusedView()
        XCTAssertEqual(editor.selectedRange, NSRange(location: 0, length: editor.string.utf16.count))
        XCTAssertNil(tab.view.currentSelection)
        XCTAssertTrue(tab.view.hasPendingReviewPlacement)
        XCTAssertTrue(workspace.cancelPageGesture())
        XCTAssertEqual(try Data(contentsOf: original), tab.opened.snapshot)
    }

    func testNativeFileDropsOpenUnicodePDFsAndReuseTabs() throws {
        _ = NSApplication.shared
        let directory = try TestDirectory()
        let first = directory.file("Pogodba ŽČŠ 100% #one.PDF")
        let second = directory.file("second contract.pdf")
        let alias = directory.file("first alias.pdf")
        let firstBytes = fixture(pages: 3)
        let secondBytes = fixture(pages: 2)
        try firstBytes.write(to: first)
        try secondBytes.write(to: second)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: first)

        let workspace = Workspace()
        defer { workspace.window.orderOut(nil) }
        func views(in view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views(in:)) }
        let empty = try XCTUnwrap(views(in: try XCTUnwrap(workspace.window.contentView)).first {
            $0.registeredDraggedTypes.contains(.fileURL)
        })
        let drag = TestDragInfo()
        drag.draggingSourceOperationMask = .copy
        defer { drag.draggingPasteboard.releaseGlobally() }
        func putOnPasteboard(_ urls: [URL]) {
            drag.draggingPasteboard.clearContents()
            XCTAssertTrue(drag.draggingPasteboard.writeObjects(urls.map { $0 as NSURL }))
        }

        putOnPasteboard([first, second])
        XCTAssertEqual(empty.draggingEntered(drag), .copy)
        empty.draggingExited(drag)
        XCTAssertTrue(workspace.tabs.isEmpty)

        putOnPasteboard([first, alias, first, second])
        XCTAssertTrue(empty.performDragOperation(drag))
        waitForReaderOpens(in: workspace)
        XCTAssertEqual(workspace.tabs.map { $0.opened.url.path }, [first.path, second.path])
        XCTAssertEqual(workspace.active?.opened.url.path, second.path)
        XCTAssertEqual(workspace.window.representedURL, second)
        XCTAssertEqual(workspace.window.title, second.lastPathComponent)

        let key = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.control], timestamp: 0,
            windowNumber: workspace.window.windowNumber, context: nil, characters: "\t",
            charactersIgnoringModifiers: "\t", isARepeat: false, keyCode: 48
        ))
        XCTAssertTrue(workspace.window.performKeyEquivalent(with: key))
        let originalTab = try XCTUnwrap(workspace.active)
        XCTAssertEqual(originalTab.opened.url.path, first.path)
        originalTab.go(to: 2)
        XCTAssertTrue(workspace.window.performKeyEquivalent(with: key))
        let reader = try XCTUnwrap(workspace.active?.view)
        putOnPasteboard([alias])
        XCTAssertEqual(reader.draggingEntered(drag), .copy)
        XCTAssertTrue(reader.performDragOperation(drag))
        XCTAssertTrue(workspace.active === originalTab)
        XCTAssertEqual(originalTab.pageNumber, 2)
        XCTAssertEqual(workspace.tabs.count, 2)

        // The picker and system opens share the workspace queue with drag and drop.
        originalTab.setZoom(1.37)
        openAndWait([second, alias, first], in: workspace)
        XCTAssertTrue(workspace.active === originalTab)
        XCTAssertEqual(originalTab.pageNumber, 2)
        XCTAssertEqual(originalTab.zoomFactor, 1.37, accuracy: 0.001)
        XCTAssertEqual(workspace.tabs.count, 2)
        XCTAssertEqual(try Data(contentsOf: first), firstBytes)
        XCTAssertEqual(try Data(contentsOf: second), secondBytes)
        XCTAssertEqual(workspace.window.representedURL, first)
        XCTAssertEqual(workspace.window.title, first.lastPathComponent)
        for tab in workspace.tabs { workspace.close(tab) }
        XCTAssertNil(workspace.window.representedURL)
        XCTAssertEqual(workspace.window.title, "dPDF")
    }

    func testNativeLargeFileDropPreservesTabOrderAndExistingControls() throws {
        _ = NSApplication.shared
        let directory = try TestDirectory()
        let bytes = fixture(pages: 1)
        let urls = try (0..<180).map { index in
            let url = directory.file(String(format: "Batch %03d.pdf", index))
            try bytes.write(to: url)
            return url
        }
        let workspace = Workspace()
        defer { workspace.window.orderOut(nil) }
        openAndWait([urls[0]], in: workspace)
        let reader = try XCTUnwrap(workspace.active?.view)
        let strip = try XCTUnwrap(workspace.tabStrip.documentView)
        let first = try XCTUnwrap(strip.subviews.first)
        let drag = TestDragInfo()
        drag.draggingSourceOperationMask = .copy
        defer { drag.draggingPasteboard.releaseGlobally() }
        XCTAssertTrue(drag.draggingPasteboard.writeObjects(urls.map { $0 as NSURL }))
        XCTAssertEqual(reader.draggingEntered(drag), .copy)
        XCTAssertTrue(reader.performDragOperation(drag))
        let deadline = ProcessInfo.processInfo.systemUptime + 12
        while workspace.openingFiles, ProcessInfo.processInfo.systemUptime < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertFalse(workspace.openingFiles, "The 180-PDF drop did not finish within the Fedora fixture deadline.")
        guard workspace.tabs.count == urls.count else {
            return XCTFail("Opened \(workspace.tabs.count) of the \(urls.count) dropped PDFs.")
        }
        XCTAssertEqual(workspace.tabs.map { $0.opened.url }, urls)
        XCTAssertEqual(workspace.active?.opened.url, urls.last)
        XCTAssertTrue(strip.subviews.first === first)
        let key = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.control], timestamp: 0,
            windowNumber: workspace.window.windowNumber, context: nil, characters: "\t",
            charactersIgnoringModifiers: "\t", isARepeat: false, keyCode: 48
        ))
        let groups = strip.subviews
        guard groups.count == urls.count else {
            return XCTFail("Expected a tab control for every dropped PDF.")
        }
        for (index, url) in urls.enumerated() {
            XCTAssertTrue(workspace.window.performKeyEquivalent(with: key))
            XCTAssertEqual(workspace.window.representedURL, url)
            XCTAssertTrue(workspace.tabStrip.documentVisibleRect.contains(groups[index].frame))
            XCTAssertEqual(try Data(contentsOf: url), bytes)
        }
        XCTAssertEqual(strip.subviews.map(ObjectIdentifier.init), groups.map(ObjectIdentifier.init))
        let close = try XCTUnwrap(groups[0].subviews.compactMap { $0 as? NSButton }.first { $0.title == "×" })
        close.performClick(nil)
        XCTAssertEqual(workspace.tabs.map { $0.opened.url }, Array(urls.dropFirst()))
        XCTAssertNil(first.superview)
        XCTAssertTrue(strip.subviews.first === groups[1])
    }

    func testNativeFileDropContinuesPastANamedPipe() throws {
        _ = NSApplication.shared
        let directory = try TestDirectory()
        let pipe = directory.file("No writer.pdf")
        let first = directory.file("Pogodba ŽČŠ.pdf")
        let second = directory.file("Regular PDF after pipe.pdf")
        let bytes = fixture(pages: 2)
        XCTAssertEqual(mkfifo(pipe.path, 0o600), 0)
        try bytes.write(to: first)
        try bytes.write(to: second)

        let workspace = Workspace()
        defer { workspace.window.orderOut(nil) }
        func views(in view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views(in:)) }
        let root = try XCTUnwrap(workspace.window.contentView)
        let empty = try XCTUnwrap(views(in: root).first { $0.registeredDraggedTypes.contains(.fileURL) })
        let message = try XCTUnwrap(views(in: root).compactMap { $0 as? NSTextField }.first {
            $0.accessibilityLabel() == "Reader message"
        })
        let drag = TestDragInfo()
        drag.draggingSourceOperationMask = .copy
        defer { drag.draggingPasteboard.releaseGlobally() }

        // Dismiss a modal if the old behavior returns, so this test fails without blocking the suite.
        let watchdog = Timer(timeInterval: 0.05, repeats: true) { _ in
            guard NSApp.modalWindow != nil else { return }
            XCTFail("A failed file should not pause the open queue.")
            NSApp.stopModal()
        }
        RunLoop.main.add(watchdog, forMode: .modalPanel)
        defer { watchdog.invalidate() }

        func drop(_ urls: [URL], on target: NSView) {
            drag.draggingPasteboard.clearContents()
            XCTAssertTrue(drag.draggingPasteboard.writeObjects(urls.map { $0 as NSURL }))
            XCTAssertEqual(target.draggingEntered(drag), .copy)
            XCTAssertTrue(target.performDragOperation(drag))
            waitForReaderOpens(in: workspace)
        }
        func checkFailureFeedback() {
            XCTAssertFalse(message.isHiddenOrHasHiddenAncestor)
            XCTAssertTrue(message.stringValue.contains(pipe.lastPathComponent))
            XCTAssertTrue(message.stringValue.contains("regular file"))
        }

        drop([pipe], on: empty)
        XCTAssertTrue(workspace.tabs.isEmpty)
        checkFailureFeedback()
        drop([first], on: empty)
        XCTAssertTrue(message.isHidden)
        let reader = try XCTUnwrap(workspace.active?.view)
        drop([pipe, second], on: reader)
        XCTAssertEqual(workspace.tabs.map { $0.opened.url }, [first, second])
        XCTAssertEqual(workspace.active?.opened.url, second)
        checkFailureFeedback()
        XCTAssertEqual(try Data(contentsOf: first), bytes)
        XCTAssertEqual(try Data(contentsOf: second), bytes)
        var attributes = stat()
        XCTAssertEqual(lstat(pipe.path, &attributes), 0)
        XCTAssertEqual(attributes.st_mode & mode_t(S_IFMT), mode_t(S_IFIFO))
    }

    func testBackgroundPDFOpenKeepsReaderResponsiveAndProtectsQueuedSources() throws {
        _ = NSApplication.shared
        let directory = try TestDirectory()
        let first = directory.file("displayed.pdf")
        let incoming = directory.file("large.pdf")
        let sameFile = directory.file("hard-link.pdf")
        let queued = directory.file("queued.pdf")
        let original = fixture(pages: 320)
        let next = fixture(pages: 4)
        try fixture(pages: 8).write(to: first)
        try original.write(to: incoming)
        try next.write(to: queued)
        try FileManager.default.linkItem(at: incoming, to: sameFile)

        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let workspace = Workspace(preferences: nil, readPDF: { url in
            XCTAssertFalse(Thread.isMainThread)
            if url == incoming {
                started.signal()
                guard release.wait(timeout: .now() + 10) == .success else { throw PDFError.invalidDocument }
            }
            return try OpenedPDF(url: url)
        })
        defer { workspace.window.orderOut(nil) }
        defer { release.signal() }
        let displayed = try workspace.addTab(OpenedPDF(url: first))
        workspace.openFiles([incoming, queued, incoming])
        XCTAssertEqual(started.wait(timeout: .now() + 2), .success)
        XCTAssertTrue(workspace.openingFiles)
        XCTAssertTrue(workspace.active === displayed)
        workspace.nextPage()
        XCTAssertEqual(displayed.pageNumber, 2)

        for destination in [sameFile, queued] {
            XCTAssertThrowsError(try waitForExport { done in
                workspace.writeCopy(of: displayed, to: destination, completion: done)
            }) { error in
                guard case PDFError.protectedSource = error else { return XCTFail("Unexpected export result: \(error)") }
            }
        }
        release.signal()
        waitForReaderOpens(in: workspace)
        XCTAssertEqual(workspace.tabs.map { $0.opened.url }, [first, incoming, queued])
        XCTAssertEqual(workspace.tabs.map { $0.opened.document.pageCount }, [8, 320, 4])
        XCTAssertEqual(displayed.pageNumber, 2)
        XCTAssertEqual(try Data(contentsOf: incoming), original)
        XCTAssertEqual(try Data(contentsOf: sameFile), original)
        XCTAssertEqual(try Data(contentsOf: queued), next)
    }

    func testReaderStatusTracksPagesZoomLayoutAndSavedReview() throws {
        let directory = try TestDirectory()
        let reviewed = directory.file("review.pdf")
        let plain = directory.file("plain.pdf")
        let label = String(repeating: "W", count: 128)
        let metadata = """
            {"schema_version":2,"workspace":"d790ba9d-5414-4a2e-a004-55c338baabf1","current":1,
             "visible":false,"filter":"current","revisions":[{"id":1,"label":"\(label)"}],"remarks":[]}
            """
        let bytes = fixture(pages: 3, reviewMetadata: metadata)
        try bytes.write(to: reviewed)
        try fixture(pages: 1).write(to: plain)
        let workspace = Workspace()
        openAndWait([plain, reviewed], in: workspace)
        defer { workspace.window.orderOut(nil) }
        workspace.window.setContentSize(workspace.window.contentMinSize)
        let tab = try XCTUnwrap(workspace.active)
        let root = try XCTUnwrap(workspace.window.contentView)
        func views(in view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views(in:)) }
        func status(_ label: String) throws -> NSTextField {
            try XCTUnwrap(views(in: root).compactMap { $0 as? NSTextField }.first { $0.accessibilityLabel() == label })
        }
        let reader = try status("Reader status")
        let review = try status("Review status")
        let message = try status("Reader message")
        XCTAssertFalse(tab.reviewWasOpened)
        XCTAssertEqual(review.stringValue, "Remarks off · \(label)")
        XCTAssertEqual(review.toolTip, review.stringValue)
        workspace.setReadingLayout(.singlePage)
        tab.go(to: 2)
        tab.setZoom(1.25)
        root.layoutSubtreeIfNeeded()
        XCTAssertEqual(reader.stringValue, "Page 2 of 3 · Single page · 125%")
        XCTAssertTrue(root.bounds.contains(root.convert(reader.bounds, from: reader)))
        XCTAssertTrue(root.bounds.contains(root.convert(review.bounds, from: review)))
        XCTAssertLessThanOrEqual(review.frame.width, root.bounds.width * 0.45)

        for value in ["0", "page", "-3", ""] {
            workspace.pageField.stringValue = value
            workspace.jumpToPage()
            XCTAssertEqual(tab.pageNumber, 2)
            XCTAssertEqual(workspace.pageField.stringValue, "2")
            XCTAssertEqual(message.stringValue, "Enter a page number starting at 1.")
            XCTAssertFalse(message.isHidden)
        }
        workspace.zoomField.stringValue = "125%%"
        workspace.enterZoom()
        root.layoutSubtreeIfNeeded()
        XCTAssertEqual(tab.zoomFactor, 1.25, accuracy: 0.001)
        XCTAssertEqual(message.stringValue, "Enter a whole zoom percentage from 10% to 600%.")
        XCTAssertTrue(root.bounds.contains(root.convert(message.bounds, from: message)))
        XCTAssertGreaterThanOrEqual(message.frame.width, message.intrinsicContentSize.width - 1)
        XCTAssertEqual(review.toolTip, "Remarks off · \(label)")
        workspace.pageField.stringValue = " 999999 "
        workspace.jumpToPage()
        XCTAssertEqual(tab.pageNumber, 3)
        XCTAssertTrue(message.isHidden)
        workspace.pageField.stringValue = "2"
        workspace.jumpToPage()
        XCTAssertEqual(tab.pageNumber, 2)

        let model = try tab.review.get()
        try model.addRevision(label: "Second revision", to: tab.view)
        var state = model.state
        state.visible = true
        model.apply(state, to: tab.view)
        XCTAssertEqual(review.stringValue, "Remarks on · Second revision")
        workspace.cycleTabs(1)
        XCTAssertTrue(review.isHiddenOrHasHiddenAncestor)
        XCTAssertTrue(reader.stringValue.hasPrefix("Page 1 of 1 ·"))
        workspace.cycleTabs(1)
        XCTAssertEqual(reader.stringValue, "Page 2 of 3 · Single page · 125%")
        XCTAssertEqual(review.stringValue, "Remarks on · Second revision")
        XCTAssertEqual(try Data(contentsOf: reviewed), bytes)
    }

    func testEscapeDismissesFindAndDiscardsUnfinishedReaderEdits() throws {
        let directory = try TestDirectory()
        let original = try makeSharedPDF(in: directory, pages: 3)
        let bytes = try Data(contentsOf: original)
        let workspace = Workspace()
        let find = NSMenuItem(title: "Find…", action: #selector(Workspace.showFind), keyEquivalent: "f")
        let findNext = NSMenuItem(title: "Find Next", action: #selector(Workspace.nextMatch), keyEquivalent: "g")
        XCTAssertFalse(workspace.validateMenuItem(find))
        XCTAssertFalse(workspace.validateMenuItem(findNext))
        workspace.showFind()
        workspace.nextMatch()
        workspace.previousMatch()
        XCTAssertTrue(workspace.searchField.isHiddenOrHasHiddenAncestor)
        openAndWait([original], in: workspace)
        defer { workspace.window.orderOut(nil) }
        let tab = try XCTUnwrap(workspace.active)
        XCTAssertTrue(workspace.searchField.isHiddenOrHasHiddenAncestor)
        workspace.showFind()
        workspace.searchField.stringValue = "payment"
        workspace.submitFind()
        try finish(tab.search)
        XCTAssertFalse(tab.search.matches.isEmpty)
        tab.go(to: 2)
        tab.setZoom(1.25)
        tab.view.selectAll(nil)
        XCTAssertNotNil(tab.view.currentSelection)
        XCTAssertTrue(workspace.window.makeFirstResponder(workspace.searchField))
        try XCTUnwrap(workspace.searchField.currentEditor()).string = "unfinished query"

        let escape = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: workspace.window.windowNumber, context: nil,
            characters: "\u{1B}", charactersIgnoringModifiers: "\u{1B}", isARepeat: false, keyCode: 53))
        workspace.window.sendEvent(escape)
        XCTAssertTrue(workspace.searchField.isHiddenOrHasHiddenAncestor)
        XCTAssertNil(workspace.searchField.currentEditor())
        XCTAssertNil(tab.view.currentSelection)
        XCTAssertTrue(workspace.window.firstResponder === tab.view)
        XCTAssertEqual(tab.search.query, "payment")
        XCTAssertFalse(tab.search.matches.isEmpty)
        workspace.showFind()
        XCTAssertEqual(workspace.searchField.stringValue, "payment")
        workspace.hideFind()

        XCTAssertTrue(workspace.window.makeFirstResponder(workspace.pageField))
        try XCTUnwrap(workspace.pageField.currentEditor()).string = "3"
        workspace.window.sendEvent(escape)
        XCTAssertNil(workspace.pageField.currentEditor())
        XCTAssertEqual(workspace.pageField.stringValue, "2")
        XCTAssertEqual(tab.pageNumber, 2)

        XCTAssertTrue(workspace.window.makeFirstResponder(workspace.zoomField))
        try XCTUnwrap(workspace.zoomField.currentEditor()).string = "300%"
        workspace.window.sendEvent(escape)
        XCTAssertNil(workspace.zoomField.currentEditor())
        XCTAssertEqual(workspace.zoomField.stringValue, "125%")
        XCTAssertEqual(tab.zoomFactor, 1.25, accuracy: 0.001)
        XCTAssertEqual(try Data(contentsOf: original), bytes)
    }

    func testFindFunctionKeysRevealSearchAndStepWithoutReplacingInput() throws {
        _ = NSApplication.shared
        let directory = try TestDirectory()
        let url = directory.file("find-shortcut.pdf")
        let bytes = fixture(pages: 3, repeats: 1)
        try bytes.write(to: url)
        let workspace = Workspace()
        defer { workspace.window.orderOut(nil) }
        let menu = AppDelegate().makeMenu(for: workspace)
        let edit = try XCTUnwrap(menu.item(withTitle: "Edit")?.submenu)
        func key(_ characters: String, code: UInt16, modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
                timestamp: 0, windowNumber: workspace.window.windowNumber, context: nil,
                characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
        }
        let f3 = try key("\u{F706}", code: 99)
        let reverse = try key("\u{F706}", code: 99, modifiers: .shift)
        let commandG = try key("g", code: 5, modifiers: .command)
        workspace.window.sendEvent(f3)
        XCTAssertTrue(workspace.searchField.isHiddenOrHasHiddenAncestor)

        openAndWait([url], in: workspace)
        let tab = try XCTUnwrap(workspace.active)
        tab.setLayout(.singlePage)
        XCTAssertTrue(workspace.window.makeFirstResponder(tab.view))
        workspace.window.sendEvent(f3)
        XCTAssertFalse(workspace.searchField.isHiddenOrHasHiddenAncestor)
        XCTAssertTrue(workspace.window.firstResponder === tab.view)
        XCTAssertEqual(tab.search.query, "")
        XCTAssertEqual(tab.pageNumber, 1)

        workspace.showFind()
        workspace.searchField.stringValue = "payment"
        workspace.submitFind()
        try finish(tab.search)
        XCTAssertEqual(tab.search.matches.count, 3)
        workspace.hideFind()
        XCTAssertTrue(edit.performKeyEquivalent(with: commandG))
        XCTAssertTrue(workspace.searchField.isHiddenOrHasHiddenAncestor)
        XCTAssertEqual(tab.search.index, 1)
        workspace.window.sendEvent(reverse)
        XCTAssertFalse(workspace.searchField.isHiddenOrHasHiddenAncestor)
        XCTAssertEqual(tab.search.index, 0)
        XCTAssertEqual(tab.pageNumber, 1)

        workspace.showFind()
        let editor = try XCTUnwrap(workspace.searchField.currentEditor())
        editor.string = "unsubmitted search"
        workspace.window.sendEvent(reverse)
        XCTAssertEqual(tab.search.query, "payment")
        XCTAssertEqual(tab.search.index, 2)
        XCTAssertEqual(tab.pageNumber, 3)
        XCTAssertTrue(workspace.window.firstResponder === editor)
        XCTAssertEqual(editor.string, "unsubmitted search")
        XCTAssertEqual(try Data(contentsOf: url), bytes)
    }

    func testClosingFindCancelsPendingNavigationAndCanReopenTheSameQuery() throws {
        let directory = try TestDirectory()
        let input = directory.file("find.pdf")
        try fixture(pages: 30, repeats: 12).write(to: input)
        let workspace = Workspace()
        openAndWait([input], in: workspace)
        defer { workspace.window.orderOut(nil) }
        let tab = try XCTUnwrap(workspace.active)
        tab.setLayout(.singlePage)
        tab.go(to: 19)
        workspace.showFind()
        workspace.searchField.stringValue = "payment"
        workspace.submitFind()
        XCTAssertTrue(tab.search.searching)

        let escape = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: workspace.window.windowNumber, context: nil,
            characters: "\u{1B}", charactersIgnoringModifiers: "\u{1B}", isARepeat: false, keyCode: 53))
        workspace.window.sendEvent(escape)
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertTrue(workspace.searchField.isHiddenOrHasHiddenAncestor)
        XCTAssertEqual(tab.pageNumber, 19)
        XCTAssertFalse(tab.search.searching)
        XCTAssertTrue(tab.search.status.isEmpty)
        XCTAssertTrue(tab.search.matches.isEmpty)
        XCTAssertNil(tab.view.highlightedSelections)

        workspace.showFind()
        XCTAssertEqual(workspace.searchField.stringValue, "payment")
        workspace.submitFind()
        try finish(tab.search)
        XCTAssertEqual(tab.search.matches.count, 360)
        XCTAssertEqual(tab.pageNumber, 1)
        workspace.hideFind()
        XCTAssertEqual(tab.search.matches.count, 360)
    }

    func testFindButtonRestartsAndTabSwitchCancelsOnlyPendingResults() throws {
        _ = NSApplication.shared
        let directory = try TestDirectory()
        let first = directory.file("find.pdf")
        let second = directory.file("other.pdf")
        try fixture(pages: 24, repeats: 8).write(to: first)
        try fixture(pages: 3).write(to: second)
        let workspace = Workspace()
        openAndWait([first, second], in: workspace)
        defer { workspace.window.orderOut(nil) }
        let firstTab = try XCTUnwrap(workspace.tabs.first)
        let secondTab = try XCTUnwrap(workspace.active)
        workspace.showFind()
        workspace.searchField.stringValue = "clause 2"
        workspace.submitFind()
        try finish(secondTab.search)
        XCTAssertEqual(secondTab.search.matches.count, 1)

        workspace.select(firstTab)
        firstTab.setLayout(.singlePage)
        firstTab.go(to: 19)
        workspace.showFind()
        let editor = try XCTUnwrap(workspace.searchField.currentEditor())
        editor.string = "payment"
        func views(in view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views(in:)) }
        let content = try XCTUnwrap(workspace.window.contentView)
        let search = try XCTUnwrap(views(in: content).compactMap { $0 as? NSButton }.first { $0.title == "Search" })
        search.performClick(nil)
        XCTAssertTrue(firstTab.search.searching)
        XCTAssertEqual(firstTab.search.query, "payment")

        workspace.select(secondTab)
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertFalse(firstTab.search.searching)
        XCTAssertTrue(firstTab.search.matches.isEmpty)
        XCTAssertEqual(firstTab.pageNumber, 19)
        XCTAssertEqual(secondTab.search.matches.count, 1)
        XCTAssertEqual(workspace.searchField.stringValue, "clause 2")

        workspace.select(firstTab)
        XCTAssertEqual(workspace.searchField.stringValue, "payment")
        search.performClick(nil)
        try finish(firstTab.search)
        XCTAssertEqual(firstTab.search.matches.count, 192)
        workspace.nextMatch()
        workspace.nextMatch()
        XCTAssertEqual(firstTab.search.index, 2)
        search.performClick(nil)
        try finish(firstTab.search)
        XCTAssertEqual(firstTab.search.index, 0)
        XCTAssertEqual(firstTab.pageNumber, 1)
        workspace.submitFind()
        XCTAssertEqual(firstTab.search.index, 1)
    }

    func testFindKeepsAllMatchesNavigableButOnlyHighlightsVisiblePages() throws {
        _ = NSApplication.shared
        let directory = try TestDirectory()
        let input = directory.file("long-find.pdf")
        try fixture(pages: 240, repeats: 48).write(to: input)
        let workspace = Workspace()
        openAndWait([input], in: workspace)
        defer { workspace.window.orderOut(nil) }
        let tab = try XCTUnwrap(workspace.active)
        tab.setLayout(.singlePage)
        workspace.showFind()
        workspace.searchField.stringValue = "payment"
        workspace.submitFind()
        try finish(tab.search)
        XCTAssertEqual(tab.search.matches.count, 10_000)
        XCTAssertTrue(tab.search.truncated)

        let activeColor = NSColor.systemOrange.withAlphaComponent(0.75)
        func waitForHighlights(on page: PDFPage) {
            let deadline = Date().addingTimeInterval(2)
            while tab.view.highlightedSelections?.contains(where: { $0.pages.contains(page) }) != true, Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            }
        }
        func checkHighlights(on page: Int, active: Bool, file: StaticString = #filePath, line: UInt = #line) throws {
            waitForHighlights(on: try XCTUnwrap(tab.opened.document.page(at: page - 1), file: file, line: line))
            let visible = try XCTUnwrap(tab.view.highlightedSelections, file: file, line: line)
            XCTAssertFalse(visible.isEmpty, file: file, line: line)
            XCTAssertLessThanOrEqual(visible.count, 48, file: file, line: line)
            let pages = Set(visible.flatMap(\.pages).map { tab.opened.document.index(for: $0) + 1 })
            XCTAssertEqual(pages, [page], file: file, line: line)
            XCTAssertEqual(visible.filter { $0.color == activeColor }.count, active ? 1 : 0, file: file, line: line)
        }
        try checkHighlights(on: 1, active: true)
        tab.go(to: 100)
        try checkHighlights(on: 100, active: false)
        XCTAssertEqual(tab.search.index, 0)
        workspace.previousMatch()
        XCTAssertEqual(tab.search.index, 9_999)
        let last = try XCTUnwrap(tab.search.matches.last?.pages.last)
        try checkHighlights(on: tab.opened.document.index(for: last) + 1, active: true)
        workspace.nextMatch()
        XCTAssertEqual(tab.search.index, 0)
        try checkHighlights(on: 1, active: true)

        tab.setLayout(.singlePageContinuous)
        tab.fit(.page)
        let middle = try XCTUnwrap(tab.opened.document.page(at: 99))
        let box = middle.bounds(for: .cropBox)
        let view = tab.view
        view.placeViewport(on: middle, anchor: CGPoint(x: box.midX, y: box.midY),
                           at: CGPoint(x: view.bounds.midX, y: view.bounds.midY))
        waitForHighlights(on: middle)
        let visible = try XCTUnwrap(view.highlightedSelections)
        let highlightedPages = Set(visible.flatMap(\.pages))
        XCTAssertTrue(highlightedPages.contains(middle), "Highlights: \(highlightedPages); visible: \(view.visiblePages)")
        XCTAssertTrue(highlightedPages.allSatisfy {
            view.convert($0.bounds(for: view.displayBox), from: $0).standardized.intersects(view.bounds)
        })
        XCTAssertLessThan(visible.count, 200)
        XCTAssertEqual(tab.search.index, 0)
        workspace.searchField.stringValue = ""
        workspace.submitFind()
        XCTAssertNil(view.highlightedSelections)
    }

    func testSwitchingTabsDiscardsUncommittedPageAndZoomEdits() throws {
        _ = NSApplication.shared
        let directory = try TestDirectory()
        let first = try makeSharedPDF(in: directory, pages: 4)
        let second = directory.file("other.pdf")
        try fixture(pages: 4).write(to: second)
        let workspace = Workspace()
        openAndWait([first, second], in: workspace)
        defer { workspace.window.orderOut(nil) }
        let firstTab = try XCTUnwrap(workspace.tabs.first)
        let secondTab = try XCTUnwrap(workspace.active)
        firstTab.go(to: 3)
        firstTab.setZoom(1.25)
        secondTab.go(to: 2)
        secondTab.setZoom(0.75)
        workspace.showFind()

        func switchTab(backward: Bool = false) throws {
            let key = try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: backward ? [.control, .shift] : [.control],
                timestamp: 0, windowNumber: workspace.window.windowNumber, context: nil,
                characters: "\t", charactersIgnoringModifiers: "\t", isARepeat: false, keyCode: 48
            ))
            XCTAssertTrue(workspace.window.performKeyEquivalent(with: key))
        }

        XCTAssertTrue(workspace.window.makeFirstResponder(workspace.pageField))
        let pageEditor = try XCTUnwrap(workspace.pageField.currentEditor())
        pageEditor.string = "4"
        try switchTab()
        XCTAssertTrue(workspace.active === firstTab)
        XCTAssertNil(workspace.pageField.currentEditor())
        XCTAssertEqual(workspace.pageField.stringValue, "3")
        XCTAssertEqual(secondTab.pageNumber, 2)
        XCTAssertTrue(workspace.window.firstResponder === firstTab.view)

        XCTAssertTrue(workspace.window.makeFirstResponder(workspace.zoomField))
        let zoomEditor = try XCTUnwrap(workspace.zoomField.currentEditor())
        zoomEditor.string = "300%"
        try switchTab(backward: true)
        XCTAssertTrue(workspace.active === secondTab)
        XCTAssertNil(workspace.zoomField.currentEditor())
        XCTAssertEqual(workspace.zoomField.stringValue, "75%")
        XCTAssertEqual(firstTab.view.scaleFactor, 1.25, accuracy: 0.001)
        XCTAssertTrue(workspace.window.firstResponder === secondTab.view)
    }

    func testShareSavedCopyStaysWithSourceTabAndLateOpenedPDFIsProtected() throws {
        _ = NSApplication.shared
        let directory = try TestDirectory()
        let original = try makeSharedPDF(in: directory, pages: 2)
        let neighbor = directory.file("other.pdf")
        let neighborBytes = fixture(pages: 1)
        try neighborBytes.write(to: neighbor)
        let workspace = Workspace()
        openAndWait([original], in: workspace)
        defer { workspace.window.orderOut(nil) }
        workspace.window.setContentSize(workspace.window.contentMinSize)
        workspace.window.contentView?.layoutSubtreeIfNeeded()
        XCTAssertFalse(workspace.pageField.visibleRect.isEmpty)
        XCTAssertFalse(workspace.zoomField.visibleRect.isEmpty)
        let source = try XCTUnwrap(workspace.active)
        let copy = directory.file("saved-copy.pdf")
        workspace.writeCopy(of: source, to: copy)
        let deadline = Date().addingTimeInterval(8)
        while source.savedCopy == nil, Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        XCTAssertEqual(source.savedCopy, copy)
        XCTAssertEqual(try Data(contentsOf: original), try Data(contentsOf: copy))

        var offered: URL?
        workspace.offerShare = { offered = $0 }
        func views(in view: NSView) -> [NSView] {
            [view] + view.subviews.flatMap(views(in:))
        }
        let timer = Timer(timeInterval: 0.3, repeats: false) { _ in
            guard let root = NSApp.modalWindow?.contentView,
                  let choice = views(in: root).compactMap({ $0 as? NSButton })
                    .first(where: { $0.title == "Share Saved Copy" }) else {
                XCTFail("Expected saved-copy sharing choice")
                NSApp.stopModal(withCode: .alertThirdButtonReturn)
                return
            }
            choice.performClick(nil)
        }
        RunLoop.main.add(timer, forMode: .modalPanel)
        defer { timer.invalidate() }
        workspace.sharePDF()
        XCTAssertEqual(offered, try copy.pdfCanonicalURL())

        XCTAssertThrowsError(try waitForExport { done in
            workspace.writeCopy(of: source, to: neighbor, completion: done)
            workspace.openFiles([neighbor])
        }) { error in
            guard case PDFError.protectedSource = error else { return XCTFail("Unexpected export result: \(error)") }
        }
        waitForReaderOpens(in: workspace)
        XCTAssertEqual(try Data(contentsOf: neighbor), neighborBytes)
        XCTAssertEqual(source.savedCopy, copy)
        XCTAssertNil(workspace.active?.savedCopy)
    }

    func testShareRequiresSavingPendingAndPlacedEdits() throws {
        let directory = try TestDirectory()
        let path = directory.file("original.pdf")
        let bytes = fixture(pages: 1)
        try bytes.write(to: path)
        let workspace = Workspace()
        openAndWait([path], in: workspace)
        defer { workspace.window.orderOut(nil) }
        let tab = try XCTUnwrap(workspace.active)
        var offers: [URL] = []
        workspace.offerShare = { offers.append($0) }
        let canvas = try XCTUnwrap(CGContext(data: nil, width: 30, height: 20, bitsPerComponent: 8,
                                             bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let mark = PDFMark(image: try XCTUnwrap(canvas.makeImage()), label: "Stamp", widthMM: 29, opacity: 1,
                           center: CGPoint(x: 0.6, y: 0.4))

        func views(in view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views(in:)) }
        func assertRefusal() {
            let timer = Timer(timeInterval: 0.2, repeats: false) { _ in
                defer { NSApp.stopModal(withCode: .alertFirstButtonReturn) }
                guard let content = NSApp.modalWindow?.contentView else { return XCTFail("Expected a save prompt") }
                XCTAssertTrue(views(in: content).compactMap { $0 as? NSTextField }
                    .contains { $0.stringValue == "Save a Copy Before Sharing" })
            }
            RunLoop.main.add(timer, forMode: .modalPanel)
            defer { timer.invalidate() }
            workspace.sharePDF()
            XCTAssertFalse(timer.isValid)
            XCTAssertTrue(offers.isEmpty)
        }

        try workspace.armMarkPlacement(mark, in: tab, protecting: [])
        assertRefusal()
        XCTAssertTrue(tab.view.hasPendingMarkPlacement)
        XCTAssertTrue(workspace.cancelPageGesture())
        let page = try XCTUnwrap(tab.opened.document.page(at: 0))
        try tab.addMark(mark, pageIndex: 0, sourcePage: page, protecting: [])
        assertRefusal()
        XCTAssertEqual(tab.marks.count, 1)
        tab.clearMarks()
        let review = try tab.review.get()
        try review.addRemark(kind: .note, text: "Draft note", rectangle: CGRect(x: 120, y: 430, width: 40, height: 20),
                             on: page, to: tab.view)
        assertRefusal()
        XCTAssertEqual(review.visibleRemarks.map(\.text), ["Draft note"])
        workspace.undoReviewEdit()
        workspace.sharePDF()
        XCTAssertEqual(offers, [try path.pdfCanonicalURL()])
        XCTAssertEqual(try Data(contentsOf: path), bytes)
    }

    func testNativePrintSummaryOmitsLongPageLists() throws {
        let pages = IndexSet(integersIn: 0..<100_000)
        let detailed = PrintCommand.receipt(for: .completed(printer: "Office"), pages: pages, detailed: true)
        XCTAssertEqual(detailed["pages_drawn"] as? [Int], Array(pages))
        XCTAssertGreaterThan(try JSONSerialization.data(withJSONObject: detailed).count, 64 * 1024)
        let summary = PrintCommand.receipt(for: .completed(printer: "Office"), pages: pages, detailed: false)
        XCTAssertEqual(summary as? [String: String], ["status": "submitted", "remember_printer": "Office"])
        let cancellation = PrintCommand.receipt(for: .cancelled, pages: pages, detailed: false)
        XCTAssertEqual(cancellation["status"] as? String, "cancelled")
        XCTAssertTrue(cancellation["remember_printer"] is NSNull)
        XCTAssertNil(cancellation["pages_drawn"])
    }

    func testNativePrintEngineWritesSelectedPageToPDF() throws {
        _ = NSApplication.shared
        let directory = try TestDirectory()
        let original = try makeSharedPDF(in: directory, pages: 3)
        let bytes = try Data(contentsOf: original)
        let document = try XCTUnwrap(PDFDocument(url: original))
        let output = directory.file("page-two.pdf")
        let info = NSPrintInfo(dictionary: [
            .allPages: false, .firstPage: 2, .lastPage: 2, .jobSavingURL: output
        ])
        info.jobDisposition = .save
        info.paperSize = NSSize(width: 612, height: 792)
        let operation = try XCTUnwrap(document.printOperation(
            for: info, scalingMode: .pageScaleToFit, autoRotate: true
        ))
        operation.showsPrintPanel = false
        operation.showsProgressPanel = false
        guard operation.printInfo.jobDisposition == .save,
              operation.printInfo.dictionary()[NSPrintInfo.AttributeKey.jobSavingURL] as? URL == output else {
            XCTFail("The AppKit operation did not retain the isolated PDF output")
            return
        }
        XCTAssertTrue(operation.run())
        let printed = try XCTUnwrap(PDFDocument(url: output))
        XCTAssertEqual(printed.pageCount, 1)
        let text = try XCTUnwrap(printed.page(at: 0)?.string)
        XCTAssertTrue(text.contains("Review clause 2:"))
        XCTAssertFalse(text.contains("Review clause 1:"))
        XCTAssertEqual(try Data(contentsOf: original), bytes)
    }

    func testNativePrintRangesAndProtectedOutput() throws {
        _ = NSApplication.shared
        let directory = try TestDirectory()
        let input = try makeSharedPDF(in: directory, pages: 4)
        let bytes = try Data(contentsOf: input)
        let opened = try OpenedPDF(url: input)
        opened.document.page(at: 0)?.rotation = 90

        XCTAssertEqual(try PDFPageSelection.ranges("4, 1–2,2").indices(count: 4), IndexSet([0, 1, 3]))
        for invalid in ["", "0", "2–1", "1,,2", "1-5", "1-2-3"] {
            XCTAssertThrowsError(try PDFPageSelection.ranges(invalid).indices(count: 4))
        }
        let info = NSPrintInfo(dictionary: [:])
        info.jobDisposition = .save
        let alias = directory.file("alias.pdf")
        try FileManager.default.linkItem(at: input, to: alias)
        let refused = try NativePrint(opened: opened, pages: .current(2), fit: true, info: info)
        XCTAssertThrowsError(try refused.run(protecting: [opened.source]) { alias })

        let suite = "dPDF-PrintTests-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let recent = RecentPrinter(defaults: defaults)
        let queues = [PrintQueue(id: "xerox_test", displayName: "Xerox test queue"),
                      PrintQueue(id: "second_test", displayName: "Second test queue")]
        XCTAssertNil(recent.queue(among: queues))
        defaults.set(642, forKey: "LastSuccessfulPrinter")
        defaults.set(642, forKey: "LastQuickPrintFallback")
        XCTAssertNil(recent.queue(among: [PrintQueue(id: "642", displayName: "Numeric ID")]))
        XCTAssertNil(recent.quickPrintFallback)
        XCTAssertEqual(defaults.object(forKey: "LastSuccessfulPrinter") as? Int, 642)
        XCTAssertEqual(defaults.object(forKey: "LastQuickPrintFallback") as? Int, 642)
        defaults.set(queues[0].displayName, forKey: "LastSuccessfulPrinter")
        XCTAssertEqual(recent.queue(among: queues), queues[0])
        XCTAssertNil(recent.queue(among: queues + [PrintQueue(id: "duplicate", displayName: queues[0].displayName)]))
        try recent.submit(to: queues[0].id, among: queues) {}
        XCTAssertEqual(defaults.string(forKey: "LastSuccessfulPrinter"), queues[0].id)
        XCTAssertEqual(recent.queue(among: queues), queues[0])
        XCTAssertNil(recent.queue(among: [queues[1]]))
        XCTAssertThrowsError(try recent.submit(to: queues[1].id, among: queues) { throw PrintError.failed })
        XCTAssertEqual(recent.queue(among: queues), queues[0])

        let job = try NativePrint(opened: opened, pages: .ranges("4,1"), fit: true, info: info, recentPrinter: recent)
        let output = directory.file("printed.pdf")
        try job.run(protecting: [opened.source]) { output }
        let result = try XCTUnwrap(PDFDocument(url: output))
        XCTAssertEqual(result.pageCount, 2)
        XCTAssertTrue(result.page(at: 0)?.string?.contains("Review clause 1:") == true)
        XCTAssertTrue(result.page(at: 1)?.string?.contains("Review clause 4:") == true)
        XCTAssertEqual(try Data(contentsOf: alias), bytes)
        XCTAssertEqual(try Data(contentsOf: input), bytes)
        XCTAssertEqual(opened.document.page(at: 0)?.rotation, 90)
        XCTAssertEqual(recent.queue(among: queues), queues[0])
        try recent.submit(to: queues[1].id, among: queues) {}
        let renamed = PrintQueue(id: queues[1].id, displayName: "Renamed printer")
        XCTAssertEqual(RecentPrinter(defaults: defaults).queue(among: [renamed]), renamed)
    }

    func testNativePrintUsesRasterOutputWhenProtectedPDFLimitsQualityOrCopying() throws {
        _ = NSApplication.shared
        let directory = try TestDirectory()
        let tool = try qpdfTool()
        let source = directory.file("permission-fixture.pdf")
        try fixture(pages: 3, rotations: true, sizeDivisor: 3).write(to: source)
        let info = NSPrintInfo(dictionary: [:])
        info.jobDisposition = .save
        info.paperSize = NSSize(width: 612, height: 792)

        func protected(_ name: String, printQuality: String, copying: Bool) throws -> (OpenedPDF, Data) {
            let input = directory.file(name + ".pdf")
            try PageAssembly.run(tool, arguments: ["--encrypt", "fixture reader", "fixture owner", "256",
                                                  "--print=" + printQuality, "--extract=" + (copying ? "y" : "n"),
                                                  "--modify=none", "--", source.path, input.path])
            return (try OpenedPDF(url: input, protectedPDFTool: tool), try Data(contentsOf: input))
        }

        func imageWidths(in dictionary: CGPDFDictionaryRef, depth: Int = 0) -> [Int] {
            guard depth < 8 else { return [] }
            var resources: CGPDFDictionaryRef?
            var objects: CGPDFDictionaryRef?
            guard CGPDFDictionaryGetDictionary(dictionary, "Resources", &resources), let resources,
                  CGPDFDictionaryGetDictionary(resources, "XObject", &objects), let objects else { return [] }
            var widths: [Int] = []
            CGPDFDictionaryApplyBlock(objects, { _, value, _ in
                var stream: CGPDFStreamRef?
                guard CGPDFObjectGetValue(value, .stream, &stream), let stream,
                      let item = CGPDFStreamGetDictionary(stream) else { return true }
                var subtype: UnsafePointer<CChar>?
                if CGPDFDictionaryGetName(item, "Subtype", &subtype), let subtype, String(cString: subtype) == "Image" {
                    var width: CGPDFInteger = 0
                    if CGPDFDictionaryGetInteger(item, "Width", &width) { widths.append(width) }
                } else {
                    widths += imageWidths(in: item, depth: depth + 1)
                }
                return true
            }, nil)
            return widths
        }

        let cases: [(String, String, Bool, Bool, CGFloat?)] = [
            ("low-quality", "low", true, true, 150),
            ("copy-denied", "full", false, false, 300),
            ("print-and-copy", "full", true, true, nil),
        ]
        for (name, quality, copying, fit, dpi) in cases {
            let (opened, bytes) = try protected(name, printQuality: quality, copying: copying)
            XCTAssertThrowsError(try NativePrint(opened: opened, pages: .all, fit: fit, info: info))
            XCTAssertTrue(opened.unlock(withPassword: "fixture reader"))
            XCTAssertTrue(opened.document.allowsPrinting)
            XCTAssertEqual(opened.document.allowsCopying, copying)
            let job = try NativePrint(opened: opened, pages: .current(2), fit: fit, info: info)
            let output = directory.file(name + "-printed.pdf")
            try job.run(protecting: [opened.source]) { output }
            let written = try XCTUnwrap(PDFDocument(url: output))
            XCTAssertEqual(written.pageCount, 1)
            XCTAssertTrue(written.findString("clause 1").isEmpty)
            XCTAssertTrue(written.findString("clause 3").isEmpty)
            if let dpi {
                XCTAssertTrue(written.findString("clause 2").isEmpty)
                let page = try XCTUnwrap(written.page(at: 0))
                let dictionary = try XCTUnwrap(page.pageRef?.dictionary)
                let expected = try XCTUnwrap(opened.document.page(at: 1)).bounds(for: .cropBox).height * dpi / 72
                let widths = imageWidths(in: dictionary)
                XCTAssertTrue(widths.contains(Int(expected.rounded(.down))), "Unexpected \(name) image widths: \(widths)")
            } else {
                XCTAssertEqual(written.findString("clause 2").count, 1)
            }
            XCTAssertEqual(try Data(contentsOf: opened.url), bytes)
        }
        let fallbackInput = directory.file("print-and-copy.pdf")
        let fallback = try OpenedPDF(url: fallbackInput, protectedPDFTool: directory.file("missing-qpdf"))
        XCTAssertTrue(fallback.unlock(withPassword: "fixture reader"))
        let fallbackJob = try NativePrint(opened: fallback, pages: .current(2), fit: true, info: info)
        let fallbackOutput = directory.file("fallback-printed.pdf")
        try fallbackJob.run(protecting: [fallback.source]) { fallbackOutput }
        let safeCopy = try XCTUnwrap(PDFDocument(url: fallbackOutput))
        XCTAssertEqual(safeCopy.pageCount, 1)
        XCTAssertTrue(safeCopy.findString("clause 2").isEmpty)
        let (denied, bytes) = try protected("print-denied", printQuality: "none", copying: false)
        XCTAssertTrue(denied.unlock(withPassword: "fixture reader"))
        XCTAssertThrowsError(try NativePrint(opened: denied, pages: .all, fit: true, info: info)) { error in
            guard case PrintError.restricted = error else { return XCTFail("Expected print refusal") }
        }
        XCTAssertEqual(try Data(contentsOf: denied.url), bytes)
    }

    func testNativePrintPreparationKeepsReaderAvailableAndProtectsClosedSource() throws {
        _ = NSApplication.shared
        let directory = try TestDirectory()
        let plain = directory.file("source.pdf")
        let protected = directory.file("protected.pdf")
        let bytes = fixture(pages: 3)
        try bytes.write(to: plain)
        let document = try XCTUnwrap(PDFDocument(data: bytes))
        let options: [PDFDocumentWriteOption: Any] = [
            .ownerPasswordOption: "fixture owner",
            .userPasswordOption: "fixture reader",
            .accessPermissionsOption: NSNumber(value: PDFAccessPermissions.allowsLowQualityPrinting.rawValue),
        ]
        let encrypted = try XCTUnwrap(document.dataRepresentation(options: options))
        try encrypted.write(to: protected)
        let helper = directory.file("hold-qpdf")
        let ready = directory.file("hold-qpdf.ready")
        let script = """
            #!/bin/sh
            printf '%s' "$$" > "$0.ready"
            exec /bin/sleep 30
            """
        try Data(script.utf8).write(to: helper)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
        let opened = try OpenedPDF(url: protected, protectedPDFTool: helper)
        XCTAssertTrue(opened.unlock(withPassword: "fixture reader"))
        let workspace = Workspace()
        workspace.show()
        defer { workspace.window.orderOut(nil) }
        let tab = try workspace.addTab(opened)
        let pending = try NativePrint.Preparation(opened: opened, pages: .current(2), fit: true)
        workspace.submitNativePrint(pending) { _, _ in
            XCTFail("Cancelled preparation must not open the print dialog")
        }
        func wait(_ mode: RunLoop.Mode = .default, until condition: () -> Bool) {
            let deadline = Date().addingTimeInterval(6)
            while !condition(), Date() < deadline {
                RunLoop.main.run(mode: mode, before: Date().addingTimeInterval(0.03))
            }
            XCTAssertTrue(condition())
        }
        wait { (try? String(contentsOf: ready, encoding: .utf8)).flatMap(Int32.init) != nil }
        let pid = try XCTUnwrap(Int32(String(contentsOf: ready, encoding: .utf8)))
        tab.go(to: 3)
        XCTAssertEqual(tab.pageNumber, 3)
        var quit: Bool?
        XCTAssertEqual(workspace.requestQuit { quit = $0 }, .terminateLater)
        wait(.modalPanel) { quit != nil }
        XCTAssertEqual(quit, true)
        let processLookup = kill(pid, 0)
        let lookupError = errno
        XCTAssertEqual(processLookup, -1)
        XCTAssertEqual(lookupError, ESRCH)
        XCTAssertEqual(try Data(contentsOf: protected), encrypted)

        let original = try OpenedPDF(url: plain)
        let originalTab = try workspace.addTab(original)
        let readyToPrint = try NativePrint.Preparation(opened: original, pages: .current(2), fit: true)
        let alias = directory.file("alias.pdf")
        try FileManager.default.linkItem(at: plain, to: alias)
        let output = directory.file("printed.pdf")
        let info = NSPrintInfo(dictionary: [:])
        info.jobDisposition = .save
        var presented = false
        workspace.submitNativePrint(readyToPrint, info: info) { job, sources in
            XCTAssertTrue(Thread.isMainThread)
            XCTAssertFalse(workspace.tabs.contains { $0 === originalTab })
            XCTAssertThrowsError(try job.run(protecting: sources) { alias })
            try job.run(protecting: sources) { output }
            presented = true
        }
        workspace.close(originalTab)
        wait { presented }
        let written = try XCTUnwrap(PDFDocument(url: output))
        XCTAssertEqual(written.pageCount, 1)
        XCTAssertEqual(written.findString("clause 2").count, 1)
        XCTAssertEqual(try Data(contentsOf: plain), bytes)
        XCTAssertEqual(try Data(contentsOf: alias), bytes)
    }

    func testNativePrintPreparesCompactVectorRangesWithTheActiveReviewFilter() throws {
        _ = NSApplication.shared
        let directory = try TestDirectory()
        let tool = try qpdfTool()
        let input = directory.file("original.pdf")
        let openedPath = directory.file("opened.pdf")
        let uncompressed = directory.file("uncompressed.pdf")
        let id = "f1cb8170-5440-4c21-a231-9f934506be75"
        let reviewMetadata = """
            {"schema_version":2,"workspace":"\(id)","current":1,"visible":true,"filter":"all",
             "revisions":[{"id":1,"label":"Revision 1"}],"remarks":[{"id":1,"page":1,"revision":1,"kind":"note",
             "bounds":{"x":0.1,"y":0.2,"width":0.2,"height":0.1},"text":"Review note"}]}
            """
        try fixture(pages: 18, rotations: true, reviewMetadata: reviewMetadata, pageAnnotations: [[], [
            "<< /Type /Annot /Subtype /Text /Rect [45 500 65 520] /F 4 /Contents (Foreign note) >>",
            "<< /Type /Annot /Subtype /Text /Rect [95 500 115 520] /F 4 /NM (dpdf-review:\(id):1) /Contents (Review note) >>",
        ]], catalogEntries: " /Lang (en-GB)").write(to: uncompressed)
        try PageAssembly.run(tool, arguments: [uncompressed.path, "--stream-data=compress", input.path])
        let bytes = try Data(contentsOf: input)
        try bytes.write(to: openedPath)
        let command = tool.path.replacingOccurrences(of: "'", with: "'\\''")
        let helper = directory.file("capture-qpdf")
        let script = """
            #!/bin/sh
            set -eu
            '\(command)' "$@"
            case "$1" in
                --job-json-file=*)
                    output=$(/usr/bin/plutil -extract outputFile raw -o - "${1#*=}")
                    /bin/cp "$output" "$0.compact.pdf"
                    ;;
            esac
            """
        try Data(script.utf8).write(to: helper)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
        let opened = try OpenedPDF(url: openedPath, protectedPDFTool: helper)
        let replacement = fixture(pages: 1)
        try replacement.write(to: openedPath, options: .atomic)

        let info = NSPrintInfo(dictionary: [:])
        info.jobDisposition = .save
        let state = ReviewState(current: 1, visible: false, filter: .all)
        let job = try NativePrint(opened: opened, pages: .ranges("17,2,9"), fit: true, info: info, reviewState: state)
        let selected = directory.file("capture-qpdf.compact.pdf")
        let inputStreams = try rawStreams(at: input, in: directory, tool: tool)
        XCTAssertEqual(try rawStreams(at: selected, in: directory, tool: tool),
                       [inputStreams[1], inputStreams[8], inputStreams[16]])
        let compact = try XCTUnwrap(PDFDocument(url: selected))
        let original = try XCTUnwrap(PDFDocument(url: input))
        let notePage = try XCTUnwrap(compact.page(at: 0))
        XCTAssertEqual(notePage.annotations.map(\.shouldPrint), [true, false])
        XCTAssertEqual(notePage.rotation, original.page(at: 1)?.rotation)
        XCTAssertEqual(notePage.bounds(for: .cropBox), original.page(at: 1)?.bounds(for: .cropBox))
        var catalogLanguage: CGPDFStringRef?
        XCTAssertTrue(CGPDFDictionaryGetString(try XCTUnwrap(compact.documentRef?.catalog), "Lang", &catalogLanguage))
        let output = directory.file("printed.pdf")
        try job.run(protecting: [opened.source]) { output }
        let printed = try XCTUnwrap(PDFDocument(url: output))
        XCTAssertEqual(printed.pageCount, 3)
        for (index, number) in [2, 9, 17].enumerated() {
            XCTAssertTrue(printed.page(at: index)?.string?.contains("clause \(number)") == true)
        }
        let fallbackSource = try OpenedPDF(url: input, protectedPDFTool: directory.file("missing-qpdf"))
        let fallback = try NativePrint(opened: fallbackSource, pages: .current(9), fit: true, info: info)
        let fallbackOutput = directory.file("fallback.pdf")
        try fallback.run(protecting: [fallbackSource.source]) { fallbackOutput }
        XCTAssertTrue(PDFDocument(url: fallbackOutput)?.page(at: 0)?.string?.contains("clause 9") == true)
        XCTAssertEqual(try Data(contentsOf: input), bytes)
        XCTAssertEqual(try Data(contentsOf: openedPath), replacement)
    }

    func testNativePrintProtectsPDFsOpenedWhileChoosingAndRenderingOutput() throws {
        _ = NSApplication.shared
        let directory = try TestDirectory()
        let input = directory.file("source.pdf")
        let neighbor = directory.file("neighbor.pdf")
        let bytes = fixture(pages: 2)
        let neighborBytes = fixture(pages: 3)
        try bytes.write(to: input)
        try neighborBytes.write(to: neighbor)
        let alias = directory.file("alias.pdf")
        try FileManager.default.linkItem(at: neighbor, to: alias)
        let opened = try OpenedPDF(url: input)
        let info = NSPrintInfo(dictionary: [:])
        info.jobDisposition = .save
        let workspace = Workspace()
        defer { workspace.window.orderOut(nil) }

        let choosing = try NativePrint(opened: opened, pages: .current(2), fit: true, info: info)
        XCTAssertThrowsError(try choosing.run(protecting: [opened.source], checkingNewSources: {
            workspace.tabs.map { $0.opened.source }
        }) {
            openAndWait([neighbor], in: workspace)
            return alias
        })
        let render = try NativePrint(opened: opened, pages: .current(2), fit: true, info: info)
        var sourceChecks = 0
        XCTAssertThrowsError(try render.run(protecting: [opened.source], checkingNewSources: {
            sourceChecks += 1
            return sourceChecks == 1 ? [] : workspace.tabs.map { $0.opened.source }
        }) { neighbor })
        XCTAssertEqual(sourceChecks, 2)
        XCTAssertEqual(try Data(contentsOf: input), bytes)
        XCTAssertEqual(try Data(contentsOf: neighbor), neighborBytes)
        XCTAssertEqual(try Data(contentsOf: alias), neighborBytes)
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: input.deletingLastPathComponent().path)
            .contains { $0.hasPrefix(".dpdf-") })
    }

    func testNativePrintActualSizeUsesCustomUnitsOnRotatedCroppedPages() throws {
        _ = NSApplication.shared
        let directory = try TestDirectory()
        let path = directory.file("custom-unit.pdf")
        let bytes = fixture(pages: 2, rotations: true, userUnit: 2, sizeDivisor: 3)
        try bytes.write(to: path)
        let opened = try OpenedPDF(url: path)
        let info = NSPrintInfo(dictionary: [:])
        info.jobDisposition = .save
        info.paperSize = NSSize(width: 612, height: 792)
        let job = try NativePrint(opened: opened, pages: .current(2), fit: false, info: info)
        let destination = directory.file("printed.pdf")
        try job.run(protecting: [opened.source]) { destination }
        let printed = try XCTUnwrap(PDFDocument(url: destination))
        XCTAssertEqual(printed.pageCount, 1)
        XCTAssertTrue(printed.findString("clause 1").isEmpty)

        func extent(_ document: PDFDocument) throws -> CGFloat {
            let selection = try XCTUnwrap(document.findString("clause 2").first)
            let page = try XCTUnwrap(selection.pages.first)
            let box = selection.bounds(for: page)
            return max(box.width, box.height)
        }
        XCTAssertEqual(try extent(printed), try extent(opened.document) * 2, accuracy: 0.6)
        XCTAssertEqual(try Data(contentsOf: path), bytes)
        XCTAssertEqual(opened.document.page(at: 1)?.rotation, 90)
    }

    func testNativePrintUsesReviewFilterAndPreservesSourceAndForeignAnnotations() throws {
        _ = NSApplication.shared
        let directory = try TestDirectory()
        let path = directory.file("review.pdf")
        let workspaceID = "f1cb8170-5440-4c21-a231-9f934506be75"
        let metadata = """
            {"schema_version":2,"workspace":"\(workspaceID)","current":1,"visible":true,"filter":"all",
             "revisions":[{"id":1,"label":"Revision 1"}],
             "remarks":[{"id":1,"page":0,"revision":1,"kind":"highlight",
             "bounds":{"x":0.1,"y":0.2,"width":0.2,"height":0.1},"text":"Review highlight"}]}
            """
        let bytes = fixture(pages: 1, reviewMetadata: metadata, pageAnnotations: [[
            "<< /Type /Annot /Subtype /Highlight /Rect [65 580 205 640] /QuadPoints [65 640 205 640 65 580 205 580] /C [1 0 0] /F 4 /NM (dpdf-review:\(workspaceID):1) /Contents (Review highlight) >>",
            "<< /Type /Annot /Subtype /Highlight /Rect [250 580 390 640] /QuadPoints [250 640 390 640 250 580 390 580] /C [0 0 1] /F 4 /NM (foreign) /Contents (Foreign highlight) >>",
        ]])
        try bytes.write(to: path)
        let opened = try OpenedPDF(url: path)
        let info = NSPrintInfo(dictionary: [:])
        info.jobDisposition = .save
        func printColors(visible: Bool) throws -> (red: Int, blue: Int) {
            let state = ReviewState(current: 1, visible: visible, filter: .all)
            let job = try NativePrint(opened: opened, pages: .all, fit: true, info: info, reviewState: state)
            let destination = directory.file(visible ? "shown.pdf" : "hidden.pdf")
            try job.run(protecting: [opened.source]) { destination }
            let printed = try XCTUnwrap(PDFDocument(url: destination))
            let page = try XCTUnwrap(printed.page(at: 0))
            XCTAssertTrue(page.string?.contains("clause 1") == true)
            let rendered = page.thumbnail(of: CGSize(width: 260, height: 330), for: .mediaBox)
            let bitmap = try XCTUnwrap(NSBitmapImageRep(data: try XCTUnwrap(rendered.tiffRepresentation)))
            var red = 0
            var blue = 0
            for y in 0..<bitmap.pixelsHigh {
                for x in 0..<bitmap.pixelsWide {
                    if let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) {
                        if color.redComponent > color.blueComponent + 0.1 { red += 1 }
                        if color.blueComponent > color.redComponent + 0.1 { blue += 1 }
                    }
                }
            }
            return (red, blue)
        }
        let shown = try printColors(visible: true)
        let hidden = try printColors(visible: false)
        XCTAssertGreaterThan(shown.red, 50)
        XCTAssertEqual(hidden.red, 0)
        XCTAssertGreaterThan(shown.blue, 50)
        XCTAssertEqual(hidden.blue, shown.blue)
        XCTAssertEqual(try Data(contentsOf: path), bytes)
        XCTAssertTrue(try XCTUnwrap(opened.document.page(at: 0)?.annotations).allSatisfy(\.shouldPrint))
    }

    func testNativePrintDialogCancelsWithoutDelivering() throws {
        _ = NSApplication.shared
        let directory = try TestDirectory()
        let input = try makeSharedPDF(in: directory, pages: 2)
        let bytes = try Data(contentsOf: input)
        let opened = try OpenedPDF(url: input)
        let job = try NativePrint(opened: opened, pages: .current(2), fit: true)
        let timer = Timer(timeInterval: 0.5, repeats: false) { _ in
            XCTAssertNotNil(NSApp.modalWindow)
            NSApp.stopModal(withCode: .cancel)
        }
        RunLoop.main.add(timer, forMode: .modalPanel)
        defer { timer.invalidate() }

        XCTAssertFalse(job.chooseDestination())
        XCTAssertFalse(timer.isValid)
        XCTAssertEqual(try Data(contentsOf: input), bytes)
    }

    func testQuickPrintUsesTheOpenedPDFSnapshotAndCanonicalPageRanges() throws {
        let directory = try TestDirectory()
        let input = try makeSharedPDF(in: directory, pages: 6)
        let source = try Data(contentsOf: input)
        let opened = try OpenedPDF(url: input, protectedPDFTool: directory.file("missing-qpdf"))
        let replacement = fixture(pages: 1)
        try replacement.write(to: input, options: .atomic)
        let job = try QuickPrint(opened: opened, pages: .ranges("6,2–3,2"), fit: true, queue: "Test_Queue")
            .preparedForSubmission()
        XCTAssertEqual(job.data, source)
        XCTAssertEqual(job.arguments, [
            "-d", "Test_Queue", "-t", "shared", "-n", "1", "-o", "document-format=application/pdf",
            "-o", "print-scaling=fit", "-o", "number-up=1", "-o", "job-sheets=none", "-P", "2-3,6", "-",
        ])
        let full = try QuickPrint(opened: opened, pages: .all, fit: false, queue: "Test_Queue")
            .preparedForSubmission()
        XCTAssertTrue(full.arguments.contains("print-scaling=none"))
        XCTAssertFalse(full.arguments.contains("-P"))
        XCTAssertThrowsError(try QuickPrint(opened: opened, pages: .current(7), fit: true, queue: "Test_Queue"))
        XCTAssertEqual(try Data(contentsOf: input), replacement)
    }

    func testQuickPrintActualSizeRejectsInvalidSelectedUnitsBeforeSubmitting() throws {
        let directory = try TestDirectory()
        let input = directory.file("custom-unit.pdf")
        let original = fixture(pages: 3, rotations: true, physicalUnits: [2, 0, 1])
        try original.write(to: input)
        let opened = try OpenedPDF(url: input, protectedPDFTool: directory.file("missing-qpdf"))
        let replacement = fixture(pages: 3, physicalUnits: [1, 1, 1])
        try replacement.write(to: input, options: .atomic)

        let spooler = directory.file("lp")
        try Data("""
            #!/bin/sh
            /usr/bin/touch "$0.sent"
            printf 'request id is Test_Queue-7 (1 file(s))\n'
            """.utf8).write(to: spooler)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: spooler.path)
        let selected = PDFPageSelection.ranges("1-2")
        let unsafeJob = try QuickPrint(opened: opened, pages: selected, fit: false, queue: "Test_Queue")
        XCTAssertThrowsError(try unsafeJob.submit(spooler: spooler)) { error in
            guard case PrintError.invalidPageSize = error else {
                return XCTFail("Expected invalid physical page size, got \(error)")
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: spooler.path + ".sent"))
        XCTAssertThrowsError(try NativePrint.Preparation(opened: opened, pages: selected, fit: false).prepare()) {
            guard case PrintError.invalidPageSize = $0 else { return XCTFail("Expected the same AppKit refusal") }
        }
        let valid = try QuickPrint(opened: opened, pages: .current(1), fit: false, queue: "Test_Queue")
            .preparedForSubmission()
        XCTAssertEqual(valid.data, original)
        XCTAssertTrue(valid.arguments.contains("print-scaling=none"))
        XCTAssertEqual(Array(valid.arguments.suffix(3)), ["-P", "1", "-"])
        let fit = try QuickPrint(opened: opened, pages: selected, fit: true, queue: "Test_Queue")
            .preparedForSubmission()
        XCTAssertEqual(fit.data, original)
        XCTAssertTrue(fit.arguments.contains("print-scaling=fit"))
        XCTAssertEqual(Array(fit.arguments.suffix(3)), ["-P", "1-2", "-"])
        XCTAssertEqual(try Data(contentsOf: input), replacement)
    }

    func testQuickPrintCanUseSystemDefaultOrAnUndiscoveredCUPSQueue() throws {
        _ = NSApplication.shared
        let directory = try TestDirectory()
        let input = directory.file("fallback-print.pdf")
        let bytes = fixture(pages: 3)
        try bytes.write(to: input)
        let spooler = directory.file("lp")
        try Data("""
            #!/bin/sh
            printf '%s\n' "$@" > "$0.args"
            /bin/cat > "$0.pdf"
            printf 'request id is Lab-Color-314 (1 file(s))\n'
            """.utf8).write(to: spooler)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: spooler.path)
        let suite = "dPDF-QuickPrintFallback-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let workspace = Workspace(preferences: defaults)
        defer { workspace.window.orderOut(nil) }
        openAndWait([input], in: workspace)
        let recent = RecentPrinter(defaults: defaults)
        let discovery = PrintQueueDiscovery(queues: [], defaultID: nil)

        func printerPicker(in alert: NSAlert) -> NSPopUpButton? {
            (alert.accessoryView as? NSStackView)?.arrangedSubviews.compactMap { $0 as? NSPopUpButton }
                .first { $0.accessibilityLabel() == "Printer" }
        }
        func checkSubmission(_ destination: QuickPrint.Destination) throws -> [String] {
            try ReaderUISmoke.wait("the confirmed CUPS submission") { recent.quickPrintFallback == destination }
            if let sheet = workspace.window.attachedSheet {
                workspace.window.endSheet(sheet)
                waitForFileDialogToClose(workspace)
            }
            XCTAssertEqual(try Data(contentsOf: spooler.appendingPathExtension("pdf")), bytes)
            return try String(contentsOf: spooler.appendingPathExtension("args"), encoding: .utf8)
                .split(separator: "\n").map(String.init)
        }

        var afterDiscoveryError = false
        workspace.discoverQuickPrintPrinters(executable: directory.file("unavailable-discovery")) { alert in
            afterDiscoveryError = printerPicker(in: alert)?.itemTitles == ["System Default", "Other Printer…"]
            return .alertSecondButtonReturn
        }
        try ReaderUISmoke.wait("the Quick Print fallback picker") { afterDiscoveryError }

        workspace.choosePrintSettings(discovery: discovery, presentSettings: { alert in
            XCTAssertEqual(printerPicker(in: alert)?.titleOfSelectedItem, "System Default")
            return .alertFirstButtonReturn
        }, quickPrintSpooler: spooler)
        let systemArguments = try checkSubmission(.systemDefault)
        XCTAssertFalse(systemArguments.contains("-d"))
        XCTAssertEqual(systemArguments.last, "-")

        var namePrompts = 0
        let queue = "Lab-Color/duplex"
        workspace.choosePrintSettings(discovery: discovery, presentSettings: { alert in
            if let picker = printerPicker(in: alert) {
                picker.selectItem(withTitle: "Other Printer…")
            } else if let field = alert.accessoryView as? NSTextField {
                namePrompts += 1
                if namePrompts == 1 { field.stringValue = "   " }
                else {
                    XCTAssertTrue(alert.informativeText.contains("nonempty"))
                    field.stringValue = " \(queue) "
                }
            } else {
                XCTFail("Missing the CUPS queue name field.")
                return .alertSecondButtonReturn
            }
            return .alertFirstButtonReturn
        }, quickPrintSpooler: spooler)
        let manualArguments = try checkSubmission(.manual(queue))
        XCTAssertEqual(namePrompts, 2)
        XCTAssertEqual(Array(manualArguments.prefix(2)), ["-d", queue])
        XCTAssertEqual(manualArguments.last, "-")
        XCTAssertEqual(try Data(contentsOf: input), bytes)

        workspace.choosePrintSettings(discovery: discovery, presentSettings: { alert in
            if let picker = printerPicker(in: alert) {
                XCTAssertEqual(picker.titleOfSelectedItem, "Other Printer…")
                return .alertFirstButtonReturn
            }
            XCTAssertEqual((alert.accessoryView as? NSTextField)?.stringValue, queue)
            return .alertSecondButtonReturn
        }, quickPrintSpooler: spooler)
        XCTAssertEqual(recent.quickPrintFallback, .manual(queue))
    }

    func testQuickPrintSpoolsOnlyDisjointPagesWithTheirOriginalVectorStreams() throws {
        let directory = try TestDirectory()
        let input = directory.file("selected.pdf")
        let tool = try qpdfTool()
        let workspaceID = "f1cb8170-5440-4c21-a231-9f934506be75"
        let metadata = """
            {"schema_version":2,"workspace":"\(workspaceID)","current":1,"visible":false,"filter":"all",
             "revisions":[{"id":1,"label":"Revision 1"}],"remarks":[{"id":1,"page":1,"revision":1,"kind":"note",
             "bounds":{"x":0.1,"y":0.2,"width":0.2,"height":0.1},"text":"Review note"}]}
            """
        let uncompressed = directory.file("uncompressed.pdf")
        try fixture(pages: 6, rotations: true, repeats: 20, reviewMetadata: metadata, pageAnnotations: [[], [
            "<< /Type /Annot /Subtype /Text /Rect [45 500 65 520] /F 4 /Contents (Print this note) >>",
            "<< /Type /Annot /Subtype /Text /Rect [95 500 115 520] /F 4 /NM (dpdf-review:\(workspaceID):1) /Contents (Review note) >>",
        ]], physicalUnits: [1, 2, 0.5, 1, 1, 3]).write(to: uncompressed)
        try PageAssembly.run(tool, arguments: [uncompressed.path, "--stream-data=compress", input.path])
        let source = try Data(contentsOf: input)
        let originalStreams = try rawStreams(at: input, in: directory, tool: tool)
        let opened = try OpenedPDF(url: input, protectedPDFTool: tool)
        let replacement = fixture(pages: 1)
        try replacement.write(to: input, options: .atomic)

        let job = try QuickPrint(opened: opened, pages: .ranges("6,2–3,2"), fit: false, queue: "Test_Queue")
        let spool = try job.preparedForSubmission()
        XCTAssertFalse(spool.arguments.contains("-P"))
        XCTAssertTrue(spool.arguments.contains("print-scaling=none"))
        XCTAssertEqual(spool.arguments.last, "-")
        XCTAssertLessThan(spool.data.count, source.count)
        let document = try XCTUnwrap(PDFDocument(data: spool.data))
        let original = try XCTUnwrap(PDFDocument(data: source))
        XCTAssertEqual(document.pageCount, 3)
        for (index, sourceIndex) in [1, 2, 5].enumerated() {
            let page = try XCTUnwrap(document.page(at: index))
            let expected = try XCTUnwrap(original.page(at: sourceIndex))
            XCTAssertEqual(page.string, expected.string)
            XCTAssertEqual(page.rotation, expected.rotation)
            XCTAssertEqual(page.bounds(for: .cropBox), expected.bounds(for: .cropBox))
            XCTAssertEqual(PhysicalPDF.unit(of: page.pageRef), PhysicalPDF.unit(of: expected.pageRef))
            func contents(of page: PDFPage) throws -> Data {
                var content: CGPDFStreamRef?
                XCTAssertTrue(CGPDFDictionaryGetStream(try XCTUnwrap(page.pageRef?.dictionary), "Contents", &content))
                var format = CGPDFDataFormat.raw
                return try XCTUnwrap(CGPDFStreamCopyData(try XCTUnwrap(content), &format)) as Data
            }
            XCTAssertEqual(try contents(of: page), try contents(of: expected))
        }
        XCTAssertEqual(document.page(at: 0)?.annotations.first?.contents, "Print this note")
        XCTAssertEqual(document.page(at: 0)?.annotations.first?.shouldPrint, true)
        let filtered = try QuickPrint(opened: opened, pages: .ranges("2–3,6"), fit: true, queue: "Test_Queue",
                                      useSavedReviewState: true)
            .preparedForSubmission()
        XCTAssertFalse(filtered.arguments.contains("-P"))
        let filteredPDF = try XCTUnwrap(PDFDocument(data: filtered.data))
        let notes = try XCTUnwrap(filteredPDF.page(at: 0)?.annotations)
        XCTAssertEqual(notes.first(where: { $0.contents == "Print this note" })?.shouldPrint, true)
        XCTAssertEqual(notes.first(where: { $0.contents == "Review note" })?.shouldPrint, false)
        let filteredPath = directory.file("filtered-spool.pdf")
        try filtered.data.write(to: filteredPath)
        XCTAssertEqual(try rawStreams(at: filteredPath, in: directory, tool: tool),
                       [originalStreams[1], originalStreams[2], originalStreams[5]])
        let shown = try QuickPrint(opened: opened, pages: .all, fit: true, queue: "Test_Queue",
                                   reviewState: ReviewState(current: 1, visible: true, filter: .all))
            .preparedForSubmission()
        XCTAssertEqual(shown.data, source)
        let filteredAll = try QuickPrint(opened: opened, pages: .all, fit: true, queue: "Test_Queue",
                                         useSavedReviewState: true).preparedForSubmission()
        let filteredAllPath = directory.file("filtered-complete-spool.pdf")
        try filteredAll.data.write(to: filteredAllPath)
        XCTAssertEqual(try rawStreams(at: filteredAllPath, in: directory, tool: tool), originalStreams)
        let completePDF = try XCTUnwrap(PDFDocument(data: filteredAll.data))
        XCTAssertTrue(ReviewRevisions.hasMetadata(in: completePDF))
        XCTAssertEqual(completePDF.page(at: 1)?.annotations.map(\.shouldPrint), [true, false])
        let fallbackSource = try OpenedPDF(url: uncompressed, protectedPDFTool: directory.file("missing-qpdf"))
        let fallback = try QuickPrint(opened: fallbackSource, pages: .current(2), fit: true, queue: "Test_Queue",
                                      useSavedReviewState: true).preparedForSubmission()
        let fallbackPDF = try XCTUnwrap(PDFDocument(data: fallback.data))
        XCTAssertEqual(fallbackPDF.page(at: 1)?.annotations.map(\.shouldPrint), [true, false])
        XCTAssertEqual(Array(fallback.arguments.suffix(3)), ["-P", "2", "-"])
        let contiguous = try QuickPrint(opened: opened, pages: .ranges("2–3"), fit: true, queue: "Test_Queue")
            .preparedForSubmission()
        XCTAssertEqual(contiguous.data, source)
        XCTAssertEqual(Array(contiguous.arguments.suffix(3)), ["-P", "2-3", "-"])
        XCTAssertEqual(try Data(contentsOf: input), replacement)
    }

    func testQuickPrintHonorsProtectedPDFPrintAndCopyPermissions() throws {
        let directory = try TestDirectory()
        let qualityTool = try? qpdfTool()
        let fixtureDocument = try XCTUnwrap(PDFDocument(data: fixture(pages: 2, rotations: true, userUnit: 2, sizeDivisor: 3)))
        func openProtected(_ name: String, permissions: PDFAccessPermissions? = nil) throws -> (OpenedPDF, Data) {
            var options: [PDFDocumentWriteOption: Any] = [
                .ownerPasswordOption: "fixture owner", .userPasswordOption: "fixture reader",
            ]
            if let permissions { options[.accessPermissionsOption] = NSNumber(value: permissions.rawValue) }
            let encrypted = try XCTUnwrap(fixtureDocument.dataRepresentation(options: options))
            let path = directory.file(name + ".pdf")
            try encrypted.write(to: path)
            return (try OpenedPDF(url: path, protectedPDFTool: qualityTool), encrypted)
        }
        func prepare(_ source: OpenedPDF) throws -> QuickPrint.Spool {
            try QuickPrint(opened: source, pages: .current(2), fit: true, queue: "Test_Queue")
                .preparedForSubmission()
        }

        let (source, encrypted) = try openProtected("protected")
        XCTAssertThrowsError(try prepare(source))
        XCTAssertTrue(source.unlock(withPassword: "fixture reader"))
        let job = try prepare(source)
        XCTAssertFalse(job.arguments.contains("-P"))
        let printed = try XCTUnwrap(PDFDocument(data: job.data))
        XCTAssertFalse(printed.isEncrypted)
        XCTAssertEqual(printed.pageCount, 1)
        XCTAssertTrue(printed.findString("clause 1").isEmpty)
        XCTAssertEqual(printed.findString("clause 2").count, qualityTool == nil ? 0 : 1)
        XCTAssertEqual(try Data(contentsOf: source.url), encrypted)

        let (limited, limitedBytes) = try openProtected("restricted", permissions: .allowsLowQualityPrinting)
        XCTAssertTrue(limited.unlock(withPassword: "fixture reader"))
        XCTAssertTrue(limited.document.allowsPrinting)
        XCTAssertFalse(limited.document.allowsCopying)
        let rasterJob = try prepare(limited)
        let raster = try XCTUnwrap(PDFDocument(data: rasterJob.data))
        XCTAssertEqual(raster.pageCount, 1)
        XCTAssertTrue(raster.findString("clause 2").isEmpty)
        let page = try XCTUnwrap(raster.page(at: 0))
        let dictionary = try XCTUnwrap(page.pageRef?.dictionary)
        var resources: CGPDFDictionaryRef?
        XCTAssertTrue(CGPDFDictionaryGetDictionary(dictionary, "Resources", &resources))
        var images: CGPDFDictionaryRef?
        XCTAssertTrue(CGPDFDictionaryGetDictionary(try XCTUnwrap(resources), "XObject", &images))
        XCTAssertEqual(CGPDFDictionaryGetCount(try XCTUnwrap(images)), 1)
        XCTAssertEqual(try Data(contentsOf: limited.url), limitedBytes)
        let render = try limited.documentForPrinting()
        var checks = 0
        XCTAssertThrowsError(try NativePrint.printablePDF(render, selecting: IndexSet(integersIn: 0..<2), highQuality: false) {
            checks += 1
            if checks == 2 { throw PrintError.cancelled }
        }) { error in
            guard case PrintError.cancelled = error else { return XCTFail("Expected cancellation between pages") }
        }
        XCTAssertEqual(checks, 2)

        let (denied, _) = try openProtected("print-denied", permissions: .allowsContentAccessibility)
        XCTAssertTrue(denied.unlock(withPassword: "fixture reader"))
        XCTAssertFalse(denied.document.allowsPrinting)
        XCTAssertThrowsError(try prepare(denied))
    }

    func testQuickPrintRendersAnImmutableProtectedSnapshotWhileTheReaderNavigates() throws {
        _ = NSApplication.shared
        let directory = try TestDirectory()
        let input = directory.file("protected.pdf")
        let fixtureDocument = try XCTUnwrap(PDFDocument(data: fixture(pages: 6, rotations: true, sizeDivisor: 3)))
        let fourth = try XCTUnwrap(fixtureDocument.page(at: 3))
        fourth.setBounds(CGRect(x: 12, y: 20, width: 140, height: 190), for: .cropBox)
        let permissions: [PDFDocumentWriteOption: Any] = [
            .ownerPasswordOption: "fixture owner", .userPasswordOption: "fixture reader",
            .accessPermissionsOption: NSNumber(value: PDFAccessPermissions.allowsLowQualityPrinting.rawValue),
        ]
        let encrypted = try XCTUnwrap(fixtureDocument.dataRepresentation(options: permissions))
        try encrypted.write(to: input)
        let opened = try OpenedPDF(url: input)
        XCTAssertTrue(opened.unlock(withPassword: "fixture reader"))
        let workspace = Workspace()
        workspace.show()
        defer { workspace.window.orderOut(nil) }
        let tab = try workspace.addTab(opened)
        let job = try QuickPrint(opened: opened, pages: .ranges("4,2"), fit: false, queue: "PrintFixture")
        let replacement = fixture(pages: 1)
        try replacement.write(to: input, options: .atomic)

        let spooler = directory.file("capture-lp")
        let spoolFile = directory.file("capture-lp.pdf")
        let release = directory.file("capture-lp.release")
        defer { try? Data().write(to: release) }
        let script = """
            #!/bin/sh
            /bin/cat > "$0.tmp" || exit 1
            /bin/mv "$0.tmp" "$0.pdf" || exit 1
            while [ ! -e "$0.release" ]; do /bin/sleep 0.05; done
            printf 'request id is PrintFixture-42 (1 file(s))\n'
            """
        try Data(script.utf8).write(to: spooler)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: spooler.path)
        workspace.submitQuickPrint(job, to: .installed("PrintFixture"), among: [], spooler: spooler)
        tab.go(to: 6)
        XCTAssertEqual(tab.pageNumber, 6)
        let deadline = Date().addingTimeInterval(8)
        while !FileManager.default.fileExists(atPath: spoolFile.path), Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.03))
        }
        let spool = try XCTUnwrap(PDFDocument(url: spoolFile))
        XCTAssertEqual(spool.pageCount, 2)
        XCTAssertFalse(spool.isEncrypted)
        XCTAssertNotEqual(spool.page(at: 0)?.bounds(for: .mediaBox), spool.page(at: 1)?.bounds(for: .mediaBox))
        for (index, selected) in [1, 3].enumerated() {
            let page = try XCTUnwrap(spool.page(at: index))
            let source = try XCTUnwrap(opened.document.page(at: selected))
            XCTAssertTrue(page.string?.isEmpty ?? true)
            let size = source.bounds(for: .cropBox).size
            XCTAssertEqual(page.bounds(for: .mediaBox).width, size.height, accuracy: 0.01)
            XCTAssertEqual(page.bounds(for: .mediaBox).height, size.width, accuracy: 0.01)
        }
        XCTAssertTrue(opened.document.isEncrypted)
        XCTAssertFalse(opened.document.allowsCopying)
        XCTAssertEqual(try Data(contentsOf: input), replacement)
        var quit: Bool?
        XCTAssertEqual(workspace.requestQuit { quit = $0 }, .terminateLater)
        try Data().write(to: release)
        let replyDeadline = Date().addingTimeInterval(6)
        while quit == nil, Date() < replyDeadline {
            RunLoop.main.run(mode: .modalPanel, before: Date().addingTimeInterval(0.03))
        }
        XCTAssertEqual(quit, true)
    }

    func testQuickPrintQuitReapsPreparationAndWaitsForAnInFlightSubmission() throws {
        _ = NSApplication.shared
        let directory = try TestDirectory()
        let input = directory.file("quit-print.pdf")
        let original = fixture(pages: 3)
        try original.write(to: input)
        let workspace = Workspace()
        defer { workspace.window.orderOut(nil) }

        func helper(_ name: String, _ body: String) throws -> URL {
            let url = directory.file(name)
            try Data(("#!/bin/sh\n" + body).utf8).write(to: url)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
            return url
        }
        func wait(_ mode: RunLoop.Mode = .default, until condition: () -> Bool) {
            let deadline = Date().addingTimeInterval(6)
            while !condition(), Date() < deadline {
                RunLoop.main.run(mode: mode, before: Date().addingTimeInterval(0.03))
            }
            XCTAssertTrue(condition())
        }
        let qpdf = try helper("qpdf", """
            printf '%s' "$$" > "$0.ready"
            exec /bin/sleep 30
            """)
        let lp = try helper("lp", """
            printf 'launch\n' >> "$0.ready"
            while [ ! -e "$0.release" ]; do /bin/sleep 0.05; done
            printf 'request id is DPDFLifecycle-42 (1 file(s))\n'
            """)
        let helperReady = directory.file("qpdf.ready")
        let spoolerReady = directory.file("lp.ready")
        let release = directory.file("lp.release")
        defer { try? Data().write(to: release) }
        let opened = try OpenedPDF(url: input, protectedPDFTool: qpdf)
        let reviewedPath = directory.file("review-quit-print.pdf")
        let id = "f1cb8170-5440-4c21-a231-9f934506be75"
        let reviewMetadata = """
            {"schema_version":2,"workspace":"\(id)","current":1,"visible":false,"filter":"all",
             "revisions":[{"id":1,"label":"Revision 1"}],"remarks":[{"id":1,"page":0,"revision":1,"kind":"note",
             "bounds":{"x":0.1,"y":0.2,"width":0.2,"height":0.1},"text":"Review note"}]}
            """
        let reviewBytes = fixture(pages: 1, reviewMetadata: reviewMetadata, pageAnnotations: [[
            "<< /Type /Annot /Subtype /Text /Rect [45 500 65 520] /F 4 /NM (dpdf-review:\(id):1) /Contents (Review note) >>",
        ]])
        try reviewBytes.write(to: reviewedPath)
        let reviewed = try OpenedPDF(url: reviewedPath, protectedPDFTool: qpdf)
        var reply: Bool?
        for preparing in [
            try QuickPrint(opened: opened, pages: .ranges("1,3"), fit: true, queue: "DPDFLifecycle"),
            try QuickPrint(opened: reviewed, pages: .all, fit: true, queue: "DPDFLifecycle", useSavedReviewState: true),
        ] {
            reply = nil
            workspace.submitQuickPrint(preparing, to: .installed("DPDFLifecycle"), among: [], spooler: lp)
            wait { (try? String(contentsOf: helperReady, encoding: .utf8)).flatMap(Int32.init) != nil }
            let pid = try XCTUnwrap(Int32(String(contentsOf: helperReady, encoding: .utf8)))
            XCTAssertEqual(workspace.requestQuit { reply = $0 }, .terminateLater)
            wait(.modalPanel) { reply != nil }
            XCTAssertEqual(reply, true)
            let processLookup = kill(pid, 0)
            let lookupError = errno
            XCTAssertEqual(processLookup, -1)
            XCTAssertEqual(lookupError, ESRCH)
            XCTAssertFalse(FileManager.default.fileExists(atPath: spoolerReady.path))
            try FileManager.default.removeItem(at: helperReady)
        }

        reply = nil
        let submitting = try QuickPrint(opened: opened, pages: .all, fit: true, queue: "DPDFLifecycle")
        workspace.submitQuickPrint(submitting, to: .installed("DPDFLifecycle"), among: [], spooler: lp)
        wait { FileManager.default.fileExists(atPath: spoolerReady.path) }
        XCTAssertEqual(workspace.requestQuit { reply = $0 }, .terminateLater)
        XCTAssertNil(reply)
        try Data().write(to: release)
        wait(.modalPanel) { reply != nil }
        XCTAssertEqual(reply, true)
        XCTAssertEqual(try String(contentsOf: spoolerReady, encoding: .utf8), "launch\n")

        let silent = try helper("unconfirmed-lp", """
            printf 'launch\n' >> "$0.count"
            exit 0
            """)
        XCTAssertThrowsError(try submitting.submit(spooler: silent)) { error in
            guard case PrintError.unconfirmed = error else { return XCTFail("Expected unconfirmed submission") }
        }
        XCTAssertEqual(try String(contentsOf: directory.file("unconfirmed-lp.count"), encoding: .utf8), "launch\n")
        XCTAssertEqual(try Data(contentsOf: input), original)
        XCTAssertEqual(try Data(contentsOf: reviewedPath), reviewBytes)
    }

    func testQuickPrintBoundsReceiptAndDeadlineWithoutRetrying() throws {
        let directory = try TestDirectory()
        let input = directory.file("print-receipt.pdf")
        let bytes = fixture(pages: 2)
        try bytes.write(to: input)
        let opened = try OpenedPDF(url: input)
        let job = try QuickPrint(opened: opened, pages: .current(2), fit: true, queue: "Test_Queue")
        func spooler(_ name: String, _ body: String) throws -> URL {
            let url = directory.file(name)
            let script = "#!/bin/sh\nprintf 'launch\\n' >> \"$0.count\"\n" + body
            try Data(script.utf8).write(to: url)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
            return url
        }

        let largeResponse = try spooler("large-lp", """
            /bin/dd if=/dev/zero bs=1024 count=512 2>/dev/null
            printf '\nrequest id '
            printf 'is Test_Queue-7 (1 file(s))'
            """)
        XCTAssertEqual(try job.submit(spooler: largeResponse), "Test_Queue-7")

        let failed = try spooler("failed-lp", """
            printf 'Fixture diagnostic\n' >&2
            /bin/dd if=/dev/zero bs=1024 count=512 2>/dev/null
            printf '\nrequest id is Test_Queue-8 (1 file(s))\n'
            exit 1
            """)
        XCTAssertThrowsError(try job.submit(spooler: failed)) { error in
            guard case PrintError.unconfirmed(let diagnostic) = error else {
                return XCTFail("Expected unconfirmed submission, got \(error)")
            }
            XCTAssertTrue(diagnostic.hasPrefix("Fixture diagnostic"))
            XCTAssertLessThanOrEqual(diagnostic.count, 1000)
        }

        let inheritedPipe = try spooler("inherited-pipe-lp", """
            (i=0
             while [ ! -e "$0.release" ] && [ "$i" -lt 100 ]; do
                 i=$((i + 1))
                 /bin/sleep 0.05
             done
             /usr/bin/touch "$0.closed") &
            printf 'The response pipe is still open\n'
            exit 0
            """)
        let release = URL(fileURLWithPath: inheritedPipe.path + ".release")
        defer {
            try? Data().write(to: release)
            let deadline = Date().addingTimeInterval(1)
            while !FileManager.default.fileExists(atPath: inheritedPipe.path + ".closed"), Date() < deadline {
                Thread.sleep(forTimeInterval: 0.01)
            }
        }
        let start = ProcessInfo.processInfo.systemUptime
        XCTAssertThrowsError(try job.submit(spooler: inheritedPipe, responseTimeout: .milliseconds(350))) { error in
            guard case PrintError.unconfirmed(let diagnostic) = error else {
                return XCTFail("Expected unconfirmed submission, got \(error)")
            }
            XCTAssertEqual(diagnostic, "The response pipe is still open")
        }
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - start, 3)
        for helper in [largeResponse, failed, inheritedPipe] {
            let counter = URL(fileURLWithPath: helper.path + ".count")
            XCTAssertEqual(try String(contentsOf: counter, encoding: .utf8), "launch\n")
        }
        XCTAssertEqual(try Data(contentsOf: input), bytes)
    }

    func testPhysicalQuickPrintOnePage() throws {
        guard let queueID = ProcessInfo.processInfo.environment["DPDF_TEST_QUICK_PRINTER"], !queueID.isEmpty else {
            throw XCTSkip("Quick Print hardware verification requires an explicitly selected queue")
        }
        let queue = try XCTUnwrap(PrintQueue.installed().first { $0.id == queueID })
        let nativeSelection = NSPrintInfo(dictionary: [:])
        queue.select(in: nativeSelection)
        XCTAssertEqual(PrintQueue.selected(in: nativeSelection), queue)
        let directory = try TestDirectory()
        let fixture = try makeSharedPDF(in: directory, pages: 3)
        let input = directory.file("dPDF Quick Print test page two.pdf")
        try FileManager.default.moveItem(at: fixture, to: input)
        let bytes = try Data(contentsOf: input)
        let opened = try OpenedPDF(url: input)
        let job = try QuickPrint(opened: opened, pages: .current(2), fit: true, queue: queue.id)
        let started = Date()
        let id = try job.submit()
        print("DPDF_QUICK_PRINT_JOB=\(id) DPDF_QUICK_PRINT_SUBMISSION_SECONDS=\(Date().timeIntervalSince(started))")
        XCTAssertTrue(id.hasPrefix(queue.id + "-"))
        XCTAssertEqual(try Data(contentsOf: input), bytes)
    }

    func testPhysicalNativePrintOnePage() throws {
        guard let queue = ProcessInfo.processInfo.environment["DPDF_TEST_PRINTER"], !queue.isEmpty else {
            throw XCTSkip("Physical printing requires an explicitly selected queue")
        }
        _ = NSApplication.shared
        let directory = try TestDirectory()
        let fixture = try makeSharedPDF(in: directory, pages: 3)
        let input = directory.file("dPDF native test page two.pdf")
        try FileManager.default.moveItem(at: fixture, to: input)
        let bytes = try Data(contentsOf: input)
        let opened = try OpenedPDF(url: input)
        let info = NSPrintInfo(dictionary: [.copies: 1])
        info.printer = try XCTUnwrap(NSPrinter(name: queue))
        info.jobDisposition = .spool
        info.paperSize = NSSize(width: 595.28, height: 841.89)
        let job = try NativePrint(opened: opened, pages: .current(2), fit: true, info: info)
        try job.run(protecting: [opened.source]) { XCTFail("Expected printer output"); return nil }
        XCTAssertEqual(try Data(contentsOf: input), bytes)
    }

    func testReaderPreferencesReopenWithLayoutSidebarAppearanceAndPrintScaling() throws {
        _ = NSApplication.shared
        let suite = "dPDF-ReaderPreferences-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let directory = try TestDirectory()
        let input = directory.file("source.pdf")
        try fixture(pages: 2).write(to: input)
        let workspace = Workspace(preferences: defaults)
        openAndWait([input], in: workspace)
        defer { workspace.window.orderOut(nil) }
        let first = try XCTUnwrap(workspace.tabs.first)
        let newTab = NSMenuItem(title: "Open PDF in New Tab", action: #selector(Workspace.openInNewTab), keyEquivalent: "")
        XCTAssertTrue(workspace.validateMenuItem(newTab))
        workspace.openInNewTab()
        waitForReaderOpens(in: workspace)
        let current = try XCTUnwrap(workspace.active)
        XCTAssertEqual(workspace.tabs.count, 2)
        XCTAssertFalse(current === first)
        XCTAssertEqual(current.opened.url, first.opened.url)
        workspace.setReadingLayout(.twoUp)
        XCTAssertEqual(first.view.displayMode, .singlePageContinuous)
        XCTAssertEqual(current.view.displayMode, .twoUp)
        workspace.toggleSidebar()
        workspace.rememberPrintScaling(fit: false)
        let recoveryPreference = "AutomaticallyBackUpDraftMarks"
        let backup = NSMenuItem(title: "Back Up Drafts", action: #selector(Workspace.toggleDraftRecovery), keyEquivalent: "")
        workspace.toggleDraftRecovery()
        let dark = NSMenuItem(title: "Dark", action: #selector(Workspace.changeAppearance(_:)), keyEquivalent: "")
        dark.representedObject = ReaderAppearance.dark.rawValue
        workspace.changeAppearance(dark)

        let reopenedDefaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let relaunched = Workspace(preferences: reopenedDefaults)
        openAndWait([input], in: relaunched)
        defer { relaunched.window.orderOut(nil) }
        XCTAssertEqual(relaunched.active?.view.displayMode, .twoUp)
        XCTAssertFalse(relaunched.preferredPrintFit)
        XCTAssertEqual(relaunched.window.appearance?.name, .darkAqua)
        XCTAssertTrue(relaunched.validateMenuItem(dark))
        XCTAssertEqual(dark.state, .on)
        let sidebar = NSMenuItem(title: "Sidebar", action: #selector(Workspace.toggleSidebar), keyEquivalent: "")
        XCTAssertTrue(relaunched.validateMenuItem(sidebar))
        XCTAssertEqual(sidebar.state, .off)
        XCTAssertTrue(relaunched.validateMenuItem(backup))
        XCTAssertEqual(backup.state, .off)
        XCTAssertEqual(Set(defaults.persistentDomain(forName: suite)?.keys.map { $0 } ?? []),
                       ["ReaderLayout", "ReaderSidebarVisible", "ReaderAppearance", "PrintFitsPaper", recoveryPreference])
        defaults.set(999, forKey: "ReaderLayout")
        defaults.set("Future setting", forKey: "ReaderAppearance")
        let future = Workspace(preferences: defaults)
        openAndWait([input], in: future)
        defer { future.window.orderOut(nil) }
        XCTAssertEqual(future.active?.view.displayMode, .singlePageContinuous)
        XCTAssertNil(future.window.appearance)
        XCTAssertEqual(defaults.integer(forKey: "ReaderLayout"), 999)
        XCTAssertEqual(defaults.string(forKey: "ReaderAppearance"), "Future setting")

        let invalidSuite = suite + "-invalid"
        let invalidDefaults = try XCTUnwrap(UserDefaults(suiteName: invalidSuite))
        defer { invalidDefaults.removePersistentDomain(forName: invalidSuite) }
        invalidDefaults.set(0, forKey: "ReaderSidebarVisible")
        invalidDefaults.set(0, forKey: "PrintFitsPaper")
        invalidDefaults.set(0, forKey: recoveryPreference)
        invalidDefaults.set(["appearance": "Light"], forKey: "ReaderAppearance")
        for invalidLayout in [NSNumber(value: false), NSNumber(value: Double(PDFDisplayMode.twoUp.rawValue) + 0.5)] {
            invalidDefaults.set(invalidLayout, forKey: "ReaderLayout")
            let beforeStartup = try XCTUnwrap(invalidDefaults.persistentDomain(forName: invalidSuite)) as NSDictionary
            let startup = Workspace(preferences: try XCTUnwrap(UserDefaults(suiteName: invalidSuite)))
            defer { startup.window.orderOut(nil) }
            openAndWait([input], in: startup)
            XCTAssertEqual(startup.active?.view.displayMode, .singlePageContinuous)
            XCTAssertNil(startup.window.appearance)
            XCTAssertTrue(startup.preferredPrintFit)
            XCTAssertTrue(startup.validateMenuItem(sidebar))
            XCTAssertEqual(sidebar.state, .on)
            XCTAssertTrue(startup.validateMenuItem(backup))
            XCTAssertEqual(backup.state, .on)
            let afterStartup = try XCTUnwrap(invalidDefaults.persistentDomain(forName: invalidSuite)) as NSDictionary
            XCTAssertEqual(afterStartup, beforeStartup)
        }
    }

    func testNativeFileDialogsCanCancelWithoutChangingOpenDocument() throws {
        _ = NSApplication.shared
        let directory = try TestDirectory()
        let original = try makeSharedPDF(in: directory, pages: 2)
        let bytes = try Data(contentsOf: original)
        let cached = directory.file("already-open.pdf")
        let incoming = directory.file("incoming.pdf")
        let later = directory.file("later.pdf")
        try fixture(pages: 3).write(to: cached)
        let incomingBytes = fixture(pages: 320)
        try incomingBytes.write(to: incoming)
        let laterBytes = fixture(pages: 4)
        try laterBytes.write(to: later)
        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let read = DispatchSemaphore(value: 0)
        let workspace = Workspace(preferences: nil, readPDF: { url in
            if url != incoming { return try OpenedPDF(url: url) }
            started.signal()
            guard release.wait(timeout: .now() + 10) == .success else { throw PDFError.invalidDocument }
            defer { read.signal() }
            return try OpenedPDF(url: url)
        })
        workspace.openFiles([])
        XCTAssertTrue(workspace.window.isVisible)
        openAndWait([original], in: workspace)
        defer {
            release.signal()
            workspace.window.attachedSheet?.close()
            workspace.window.orderOut(nil)
        }
        workspace.openPanel()
        let open = try XCTUnwrap(workspace.window.attachedSheet as? NSOpenPanel)
        XCTAssertEqual(open.allowedContentTypes.map(\.identifier), ["com.adobe.pdf"])
        XCTAssertTrue(open.allowsMultipleSelection)
        open.cancel(nil)
        waitForFileDialogToClose(workspace)

        workspace.savePanel()
        let save = try XCTUnwrap(workspace.window.attachedSheet as? NSSavePanel)
        XCTAssertEqual(save.allowedContentTypes.map(\.identifier), ["com.adobe.pdf"])
        XCTAssertEqual(save.nameFieldStringValue, "shared copy.pdf")
        save.cancel(nil)
        waitForFileDialogToClose(workspace)
        XCTAssertEqual(workspace.tabs.count, 1)
        XCTAssertEqual(workspace.active?.opened.url, original)
        XCTAssertEqual(try Data(contentsOf: original), bytes)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.file("shared copy.pdf").path))

        let first = try XCTUnwrap(workspace.active)
        let other = try workspace.addTab(OpenedPDF(url: cached))
        workspace.select(first)
        workspace.openPanel()
        let busyOpen = try XCTUnwrap(workspace.window.attachedSheet as? NSOpenPanel)
        workspace.openFiles([cached, incoming])
        XCTAssertTrue(workspace.active === first)
        XCTAssertTrue(workspace.openingFiles)
        busyOpen.cancel(nil)
        waitForFileDialogToClose(workspace)
        try ReaderUISmoke.wait("queued PDF read to start") { started.wait(timeout: .now()) == .success }
        XCTAssertTrue(workspace.active === other)

        workspace.select(first)
        workspace.savePanel()
        let busySave = try XCTUnwrap(workspace.window.attachedSheet as? NSSavePanel)
        workspace.openFiles([incoming, later])
        release.signal()
        try ReaderUISmoke.wait("queued PDF read to finish") { read.wait(timeout: .now()) == .success }
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        XCTAssertTrue(workspace.window.attachedSheet === busySave)
        XCTAssertTrue(workspace.active === first)
        XCTAssertEqual(workspace.tabs.map { $0.opened.url }, [original, cached])
        busySave.cancel(nil)
        waitForFileDialogToClose(workspace)
        waitForReaderOpens(in: workspace)
        XCTAssertEqual(workspace.tabs.map { $0.opened.url }, [original, cached, incoming, later])
        XCTAssertEqual(workspace.tabs.map { $0.opened.document.pageCount }, [2, 3, 320, 4])
        XCTAssertEqual(workspace.active?.opened.url, later)
        XCTAssertEqual(try Data(contentsOf: original), bytes)
        XCTAssertEqual(try Data(contentsOf: incoming), incomingBytes)
        XCTAssertEqual(try Data(contentsOf: later), laterBytes)
    }

    func testNativeSaveSheetExportsReviewDraftUsingCurrentFilter() throws {
        let directory = try TestDirectory()
        let input = directory.file("source.pdf")
        let bytes = fixture(pages: 2)
        try bytes.write(to: input)
        let workspace = Workspace()
        let tab = try workspace.addTab(OpenedPDF(url: input, protectedPDFTool: try? qpdfTool()))
        workspace.show()
        defer {
            workspace.window.attachedSheet?.close()
            workspace.window.orderOut(nil)
        }
        let page = try XCTUnwrap(tab.opened.document.page(at: 0))
        let review = try tab.review.get()
        try review.addRemark(kind: .note, text: "First revision", rectangle: CGRect(x: 120, y: 400, width: 24, height: 24),
                             on: page, to: tab.view)
        try review.addRevision(label: "Second revision", to: tab.view)
        try review.addRemark(kind: .note, text: "Second revision", rectangle: CGRect(x: 170, y: 400, width: 24, height: 24),
                             on: page, to: tab.view)
        let current = ReviewState(current: 2, visible: true, filter: .current)
        review.apply(current, to: tab.view)

        workspace.savePanel()
        let save = try XCTUnwrap(workspace.window.attachedSheet as? NSSavePanel)
        XCTAssertEqual(save.nameFieldStringValue, "source review.pdf")
        save.cancel(nil)
        waitForFileDialogToClose(workspace)
        XCTAssertTrue(tab.hasReviewDraft)
        let output = directory.file("saved-review.pdf")
        workspace.saveCopy { panel, selected in
            XCTAssertEqual(panel.nameFieldStringValue, "source review.pdf")
            selected(output)
        }
        let deadline = Date().addingTimeInterval(10)
        while tab.savedCopy == nil, Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertEqual(tab.savedCopy, output)
        XCTAssertFalse(tab.hasReviewDraft)
        let document = try XCTUnwrap(PDFDocument(url: output))
        let exported = try ReviewRevisions(document: document, requireVerifiedThreads: true)
        XCTAssertEqual(exported.state, current)
        XCTAssertEqual(exported.visibleRemarks.map(\.text), ["Second revision"])
        XCTAssertEqual(document.page(at: 0)?.annotations.map(\.shouldPrint), [false, true])
        XCTAssertEqual(try Data(contentsOf: input), bytes)
    }

    func testReaderActualSizeTracksPhysicalUnitsAcrossSinglePagesAndUniformSpreads() throws {
        _ = NSApplication.shared
        let directory = try TestDirectory()
        let path = directory.file("mixed-units.pdf")
        let bytes = fixture(pages: 3, rotations: true, physicalUnits: [0.5, 1, 2])
        try bytes.write(to: path)
        let workspace = Workspace()
        openAndWait([path], in: workspace)
        defer { workspace.window.orderOut(nil) }
        let tab = try XCTUnwrap(workspace.active)
        tab.setLayout(.singlePage)
        workspace.actualSize()
        for (index, unit) in [0.5, 1.0, 2.0].enumerated() {
            tab.go(to: index + 1)
            let page = try XCTUnwrap(tab.view.currentPage)
            let box = tab.view.convert(page.bounds(for: .cropBox), from: page)
            XCTAssertEqual(tab.zoomFactor, 1, accuracy: 0.001)
            XCTAssertEqual(box.width, (page.rotation == 90 ? 748 : 576) * unit, accuracy: 0.1)
            XCTAssertEqual(box.height, (page.rotation == 90 ? 576 : 748) * unit, accuracy: 0.1)
        }
        workspace.zoomField.stringValue = "150%"
        workspace.enterZoom()
        XCTAssertEqual(tab.zoomFactor, 1.5, accuracy: 0.001)
        tab.go(to: 1)
        XCTAssertEqual(workspace.zoomField.stringValue, "150%")
        XCTAssertEqual(tab.zoomFactor, 1.5, accuracy: 0.001)
        XCTAssertEqual(try Data(contentsOf: path), bytes)

        let uniform = directory.file("uniform-units.pdf")
        try fixture(pages: 2, physicalUnits: [2, 2]).write(to: uniform)
        openAndWait([uniform], in: workspace)
        let spread = try XCTUnwrap(workspace.active)
        spread.setLayout(.twoUp)
        workspace.actualSize()
        XCTAssertEqual(spread.view.scaleFactor, 2, accuracy: 0.001)
        XCTAssertEqual(spread.zoomFactor, 1, accuracy: 0.001)
        for index in 0..<2 {
            let page = try XCTUnwrap(spread.opened.document.page(at: index))
            XCTAssertEqual(spread.view.convert(page.bounds(for: .cropBox), from: page).width, 1152, accuracy: 0.1)
        }
        spread.setLayout(.singlePageContinuous)
        XCTAssertEqual(spread.view.scaleFactor, 2, accuracy: 0.001)
    }

    func testEncryptedMixedPhysicalPDFPreservesPasswordsPermissionsAndSavedBytes() throws {
        let directory = try TestDirectory()
        let tool = try qpdfTool()
        let input = directory.file("mixed.pdf")
        let encrypted = directory.file("protected-mixed.pdf")
        try fixture(pages: 3, rotations: true, physicalUnits: [0.5, 1, 2]).write(to: input)
        try PageAssembly.run(tool, arguments: ["--encrypt", "fixture-reader", "fixture-owner", "256",
                                              "--print=none", "--modify=none", "--extract=n", "--",
                                              input.path, encrypted.path])
        let bytes = try Data(contentsOf: encrypted)
        for password in ["fixture-reader", "fixture-owner"] {
            let opened = try OpenedPDF(url: encrypted, protectedPDFTool: tool)
            XCTAssertTrue(opened.document.isLocked)
            opened.prepareReaderPresentation()
            XCTAssertTrue(opened.presentationUnits.isEmpty)
            XCTAssertFalse(opened.unlock(withPassword: "wrong"))
            XCTAssertTrue(opened.unlock(withPassword: password))
            let expected = opened.document
            let permissions = expected.accessPermissions
            let status = expected.permissionsStatus
            if password == "fixture-reader" {
                XCTAssertFalse(expected.allowsPrinting)
                XCTAssertFalse(expected.allowsCopying)
                XCTAssertFalse(expected.allowsCommenting)
            }
            opened.prepareReaderPresentation()
            XCTAssertFalse(opened.document === expected)
            XCTAssertEqual(opened.presentationUnits, [0.5, 1, 2])
            XCTAssertTrue(opened.document.isEncrypted)
            XCTAssertFalse(opened.document.isLocked)
            XCTAssertEqual(opened.document.permissionsStatus, status)
            XCTAssertEqual(opened.document.accessPermissions, permissions)
            XCTAssertEqual(try XCTUnwrap(opened.document.page(at: 0)).bounds(for: .cropBox).width,
                           288, accuracy: 0.1)
            XCTAssertEqual(opened.document.findString("clause 3").count, 1)
            if password == "fixture-reader" {
                XCTAssertThrowsError(try opened.documentForPrinting())
                XCTAssertThrowsError(try opened.documentForAnnotationPreview())
            }
            let copy = directory.file(password + ".pdf")
            try opened.saveAs(copy)
            XCTAssertEqual(try Data(contentsOf: copy), bytes)
            XCTAssertTrue(try XCTUnwrap(PDFDocument(url: copy)).isLocked)
        }
        XCTAssertEqual(try Data(contentsOf: encrypted), bytes)
    }

    func testMixedPhysicalPDFKeepsNativeLayoutTextLinksAndOriginalEditCoordinates() throws {
        _ = NSApplication.shared
        let directory = try TestDirectory()
        let path = directory.file("mixed-physical.pdf")
        let bytes = fixture(pages: 3, rotations: true, pageAnnotations: [[
            "<< /Type /Annot /Subtype /Link /Rect [45 500 115 525] /Dest [8 0 R /XYZ 72 600 null] >>",
        ]], physicalUnits: [0.5, 1, 2])
        try bytes.write(to: path)
        let opened = try OpenedPDF(url: path, protectedPDFTool: qpdfTool())
        let workspace = Workspace()
        defer { workspace.window.orderOut(nil) }
        workspace.show()
        let tab = try workspace.addTab(opened)
        XCTAssertEqual(opened.presentationUnits, [0.5, 1, 2])
        for layout: PDFDisplayMode in [.singlePageContinuous, .twoUp] {
            tab.setLayout(layout)
            workspace.actualSize()
            XCTAssertEqual(tab.view.scaleFactor, 1, accuracy: 0.001)
            for (index, unit) in [0.5, 1.0, 2.0].enumerated() {
                let page = try XCTUnwrap(opened.document.page(at: index))
                let box = tab.view.convert(page.bounds(for: .cropBox), from: page)
                XCTAssertEqual(box.width, (page.rotation == 90 ? 748 : 576) * unit, accuracy: 0.1)
                XCTAssertEqual(box.height, (page.rotation == 90 ? 576 : 748) * unit, accuracy: 0.1)
            }
        }
        let original = try XCTUnwrap(PDFDocument(data: bytes))
        func textWidth(_ document: PDFDocument, page: Int) throws -> CGFloat {
            let selection = try XCTUnwrap(document.findString("clause \(page + 1)").first)
            let bounds = selection.bounds(for: try XCTUnwrap(document.page(at: page)))
            return max(bounds.width, bounds.height)
        }
        XCTAssertEqual(try textWidth(opened.document, page: 0), try textWidth(original, page: 0) * 0.5, accuracy: 0.1)
        XCTAssertEqual(try textWidth(opened.document, page: 2), try textWidth(original, page: 2) * 2, accuracy: 0.1)
        let link = try XCTUnwrap(opened.document.page(at: 0)?.annotations.first)
        let target = try XCTUnwrap(link.destination)
        XCTAssertEqual(target.page, opened.document.page(at: 2))
        XCTAssertEqual(target.point, CGPoint(x: 144, y: 1200))
        XCTAssertEqual(link.bounds.minX, 22.5, accuracy: 0.01)

        let rawPage = try XCTUnwrap(original.page(at: 2))
        let displayPage = try XCTUnwrap(opened.document.page(at: 2))
        let review = try tab.review.get()
        let rectangle = CGRect(x: 200, y: 750, width: 140, height: 24)
        try review.addRemark(kind: .highlight, text: "Mixed units", rectangle: rectangle, on: displayPage, to: tab.view)
        XCTAssertEqual(displayPage.annotations.first?.bounds, rectangle)
        let canvas = try XCTUnwrap(CGContext(data: nil, width: 40, height: 20, bitsPerComponent: 8,
                                             bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let mark = PDFMark(image: try XCTUnwrap(canvas.makeImage()), label: "Stamp", widthMM: 29, heightMM: 20,
                           opacity: 1, center: CGPoint(x: 0.6, y: 0.4))
        try tab.addMark(mark, pageIndex: 2, sourcePage: rawPage, protecting: [])
        let rawMark = try mark.pageGeometry(on: rawPage).bounds
        let displayMark = try XCTUnwrap(tab.marks.first)
        XCTAssertEqual(displayMark.bounds.width, rawMark.width * 2, accuracy: 0.01)
        let copy = directory.file("edited.pdf")
        try waitForReviewCopy(in: workspace, of: tab, review: review, state: review.state, to: copy)
        let result = try XCTUnwrap(PDFDocument(url: copy))
        let exported = try XCTUnwrap(result.page(at: 2))
        XCTAssertEqual(exported.annotations.first?.bounds, rectangle.applying(.init(scaleX: 0.5, y: 0.5)))
        XCTAssertEqual(try XCTUnwrap(exported.annotations.last).bounds.width, rawMark.width, accuracy: 0.1)
        var sourceUnit: CGPDFReal = 0
        XCTAssertTrue(CGPDFDictionaryGetNumber(try XCTUnwrap(exported.pageRef?.dictionary), "UserUnit", &sourceUnit))
        XCTAssertEqual(sourceUnit, 2)
        let saved = directory.file("ordinary-copy.pdf")
        try opened.saveAs(saved)
        XCTAssertEqual(try Data(contentsOf: path), bytes)
        XCTAssertEqual(try Data(contentsOf: saved), bytes)
    }

    func testNativeReaderKeepsThePointerAndReadingAnchorAcrossZoomLayoutAndRotation() throws {
        _ = NSApplication.shared
        let directory = try TestDirectory()
        let input = directory.file("anchored.pdf")
        let bytes = fixture(pages: 3)
        try bytes.write(to: input)
        let workspace = Workspace()
        openAndWait([input], in: workspace)
        defer { workspace.window.orderOut(nil) }
        let tab = try XCTUnwrap(workspace.active)
        tab.setLayout(.singlePage)
        tab.go(to: 2)
        tab.setZoom(2.5)
        workspace.window.displayIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        let view = tab.view
        let page = try XCTUnwrap(view.currentPage)
        let scroll = try XCTUnwrap(view.documentView?.enclosingScrollView)
        let clip = scroll.contentView
        func visibleCenter() throws -> CGPoint {
            let currentClip = try XCTUnwrap(view.documentView?.enclosingScrollView?.contentView)
            let visible = view.convert(currentClip.bounds, from: currentClip).intersection(view.bounds)
            return CGPoint(x: visible.midX, y: visible.midY)
        }
        let center = try visibleCenter()
        let focal = CGPoint(x: 310, y: 390)
        let difference = clip.convert(view.convert(focal, from: page), from: view)
        let original = clip.convert(center, from: view)
        var viewport = clip.bounds
        viewport.origin.x += difference.x - original.x
        viewport.origin.y += difference.y - original.y
        clip.scroll(to: clip.constrainBoundsRect(viewport).origin)
        scroll.reflectScrolledClipView(clip)
        let pointer = CGPoint(x: center.x + 64, y: center.y - 47)
        let pointerAnchor = view.convert(pointer, to: page)
        tab.setZoom(3, at: pointer)
        func assertAnchor(_ expected: CGPoint, at location: CGPoint, file: StaticString = #filePath, line: UInt = #line) {
            let actual = view.convert(location, to: page)
            XCTAssertEqual(actual.x, expected.x, accuracy: 1.5, file: file, line: line)
            XCTAssertEqual(actual.y, expected.y, accuracy: 1.5, file: file, line: line)
        }
        assertAnchor(pointerAnchor, at: pointer)
        var displaced = clip.bounds
        displaced.origin.x += 8
        clip.scroll(to: clip.constrainBoundsRect(displaced).origin)
        scroll.reflectScrolledClipView(clip)
        XCTAssertGreaterThan(abs(view.convert(pointer, to: page).x - pointerAnchor.x), 1.5)
        RunLoop.main.run(until: Date().addingTimeInterval(0.06))
        assertAnchor(pointerAnchor, at: pointer)
        let readingAnchor = view.convert(try visibleCenter(), to: page)
        tab.setLayout(.singlePageContinuous)
        assertAnchor(readingAnchor, at: try visibleCenter())
        XCTAssertEqual(tab.pageNumber, 2)
        tab.rotate()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        assertAnchor(readingAnchor, at: try visibleCenter())
        XCTAssertEqual(tab.pageNumber, 2)
        XCTAssertEqual(page.rotation, 90)
        tab.setZoom(2.8)
        tab.go(to: 3)
        RunLoop.main.run(until: Date().addingTimeInterval(0.06))
        XCTAssertEqual(tab.pageNumber, 3)
        XCTAssertEqual(try Data(contentsOf: input), bytes)
    }

    func testCommandWheelZoomUsesNearestPageInMarginsAndGaps() throws {
        _ = NSApplication.shared
        let directory = try TestDirectory()
        let input = directory.file("wheel.pdf")
        try fixture(pages: 12).write(to: input)
        let workspace = Workspace()
        openAndWait([input], in: workspace)
        defer { workspace.window.orderOut(nil) }
        workspace.show()
        let tab = try XCTUnwrap(workspace.active)
        let view = tab.view
        tab.setLayout(.singlePageContinuous)
        tab.go(to: 6)
        workspace.window.displayIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))

        let page = try XCTUnwrap(tab.opened.document.page(at: 5))
        let crop = page.bounds(for: .cropBox)
        let center = CGPoint(x: view.bounds.midX, y: view.bounds.midY)
        func wheel(at point: CGPoint, delta: Int32) throws {
            let event = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel,
                                              wheelCount: 1, wheel1: delta, wheel2: 0, wheel3: 0))
            let screen = workspace.window.convertPoint(toScreen: view.convert(point, to: nil))
            event.location = CGPoint(x: screen.x, y: CGDisplayBounds(CGMainDisplayID()).height - screen.y)
            event.flags = .maskCommand
            workspace.window.sendEvent(try XCTUnwrap(NSEvent(cgEvent: event)))
        }

        tab.setZoom(0.55)
        view.placeViewport(on: page, anchor: CGPoint(x: crop.midX, y: crop.midY), at: center)
        let frame = view.convert(crop, from: page).standardized
        let side = CGPoint(x: frame.maxX + 16, y: frame.midY + 45)
        XCTAssertTrue(view.bounds.contains(side))
        XCTAssertNil(view.page(for: side, nearest: false))
        let edge = view.convert(CGPoint(x: frame.maxX, y: side.y), to: page)
        try wheel(at: side, delta: 20)
        XCTAssertGreaterThan(tab.zoomFactor, 0.55)
        XCTAssertEqual(view.convert(edge, from: page).y, side.y, accuracy: 2)

        tab.setZoom(0.7)
        var pageFrame = view.convert(crop, from: page).standardized
        let next = try XCTUnwrap(tab.opened.document.page(at: 6))
        let nextFrame = view.convert(next.bounds(for: .cropBox), from: next).standardized
        let lowerEdge = pageFrame.midY < nextFrame.midY ? pageFrame.maxY : pageFrame.minY
        let direction: CGFloat = pageFrame.midY < nextFrame.midY ? 1 : -1
        let boundary = view.convert(CGPoint(x: pageFrame.midX, y: lowerEdge), to: page)
        view.placeViewport(on: page, anchor: boundary, at: center)
        pageFrame = view.convert(crop, from: page).standardized
        let edgeLocation = view.convert(boundary, from: page)
        let gap = CGPoint(x: pageFrame.midX, y: edgeLocation.y + direction * 2)
        XCTAssertTrue(view.bounds.contains(gap))
        XCTAssertNil(view.page(for: gap, nearest: false))
        try wheel(at: gap, delta: 24)
        XCTAssertGreaterThan(tab.zoomFactor, 0.7)
        XCTAssertEqual(view.convert(boundary, from: page).y, edgeLocation.y, accuracy: 2)
    }

    func testContinuousReaderPreservesItsAnchorWhileResizingALongPDF() throws {
        _ = NSApplication.shared
        let directory = try TestDirectory()
        let input = directory.file("long.pdf")
        let original = fixture(pages: 640, rotations: true)
        try original.write(to: input)
        let workspace = Workspace()
        workspace.show()
        defer { workspace.window.orderOut(nil) }
        openAndWait([input], in: workspace)
        let tab = try XCTUnwrap(workspace.active)
        let view = tab.view
        tab.setLayout(.singlePageContinuous)
        tab.go(to: 550)
        let scroll = try XCTUnwrap(view.documentView?.enclosingScrollView)
        scroll.scrollerStyle = .legacy
        scroll.tile()
        tab.setZoom(2.5)
        func center() -> CGPoint {
            let clip = scroll.contentView
            let visible = view.convert(clip.bounds, from: clip).intersection(view.bounds)
            return CGPoint(x: visible.midX, y: visible.midY)
        }
        func resize(width: CGFloat, height: CGFloat) {
            workspace.window.setContentSize(NSSize(width: width, height: height))
            workspace.window.contentView?.layoutSubtreeIfNeeded()
            workspace.window.displayIfNeeded()
        }
        func drainResize() {
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        }
        drainResize()
        let page = try XCTUnwrap(tab.opened.document.page(at: 549))
        let box = page.bounds(for: .cropBox)
        // On this rotated page, the page's x axis runs along the scroll direction.
        let anchor = CGPoint(x: box.midX + 40, y: box.midY)
        func assertAnchor(file: StaticString = #filePath, line: UInt = #line) {
            let actual = view.convert(center(), to: page)
            XCTAssertEqual(actual.x, anchor.x, accuracy: 2, file: file, line: line)
            XCTAssertEqual(actual.y, anchor.y, accuracy: 2, file: file, line: line)
            XCTAssertTrue(view.visiblePages.contains(page), file: file, line: line)
            XCTAssertLessThan(view.visiblePages.count, 10, file: file, line: line)
        }
        view.placeViewport(on: page, anchor: anchor, at: center())
        assertAnchor()
        resize(width: 940, height: 610)
        resize(width: 1010, height: 680)
        drainResize()
        assertAnchor()
        XCTAssertEqual(tab.zoomFactor, 2.5, accuracy: 0.01)

        tab.fit(.width)
        assertAnchor()
        tab.fit(.page)
        assertAnchor()
        tab.setZoom(1)
        assertAnchor()
        tab.fit(.width)
        assertAnchor()
        let oldFit = tab.zoomFactor
        resize(width: 890, height: 620)
        drainResize()
        assertAnchor()
        XCTAssertLessThan(tab.zoomFactor, oldFit)

        resize(width: 960, height: 690)
        tab.go(to: 610)
        drainResize()
        XCTAssertTrue(view.visiblePages.contains(try XCTUnwrap(tab.opened.document.page(at: 609))))
        XCTAssertFalse(view.visiblePages.contains(page))
        XCTAssertEqual(try Data(contentsOf: input), original)
    }

    func testFacingPageJumpRevealsTheRequestedSideWhenZoomed() throws {
        _ = NSApplication.shared
        let directory = try TestDirectory()
        let input = directory.file("facing.pdf")
        let original = fixture(pages: 4, rotations: true)
        try original.write(to: input)
        let workspace = Workspace()
        workspace.show()
        defer { workspace.window.orderOut(nil) }
        openAndWait([input], in: workspace)
        let tab = try XCTUnwrap(workspace.active)
        tab.setLayout(.twoUp)
        tab.fit(.page)
        workspace.window.displayIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        let view = tab.view
        func visibleWidth(of number: Int) throws -> CGFloat {
            let page = try XCTUnwrap(tab.opened.document.page(at: number - 1))
            let frame = view.convert(page.bounds(for: view.displayBox), from: page).standardized
            return frame.intersection(view.bounds).width
        }
        tab.go(to: 2)
        XCTAssertGreaterThan(try visibleWidth(of: 1), view.bounds.width / 4)
        XCTAssertGreaterThan(try visibleWidth(of: 2), view.bounds.width / 4)
        tab.setZoom(2.5)
        for target in [1, 2, 1, 4, 3] {
            tab.go(to: target)
            XCTAssertGreaterThan(try visibleWidth(of: target), view.bounds.width * 0.8, "Page \(target)")
            XCTAssertEqual(tab.zoomFactor, 2.5, accuracy: 0.01)
        }
        tab.go(to: 2)
        workspace.nextPage()
        XCTAssertGreaterThan(try visibleWidth(of: 4), view.bounds.width * 0.8)
        workspace.previousPage()
        XCTAssertGreaterThan(try visibleWidth(of: 2), view.bounds.width * 0.8)
        workspace.previousPage()
        XCTAssertGreaterThan(try visibleWidth(of: 1), view.bounds.width * 0.8)
        XCTAssertEqual(try Data(contentsOf: input), original)
    }

    func testNativeReviewMarksAndRemarksReturnWhenRevisitingThePage() throws {
        let directory = try TestDirectory()
        let input = directory.file("continuous-review.pdf")
        let original = fixture(pages: 6)
        try original.write(to: input)
        let workspace = Workspace()
        workspace.show()
        defer { workspace.window.orderOut(nil) }
        openAndWait([input], in: workspace)
        let tab = try XCTUnwrap(workspace.active)
        let page = try XCTUnwrap(tab.opened.document.page(at: 0))
        let last = try XCTUnwrap(tab.opened.document.page(at: 5))
        tab.setLayout(.singlePageContinuous)
        tab.fit(.page)
        let review = try tab.review.get()
        let notes = ["First note", "Second note", "Third note"]
        for (index, note) in notes.enumerated() {
            try review.addRemark(kind: .note, text: note,
                                 rectangle: CGRect(x: 125 + 65 * index, y: 430, width: 24, height: 24),
                                 on: page, to: tab.view)
        }
        let canvas = try XCTUnwrap(CGContext(data: nil, width: 40, height: 20, bitsPerComponent: 8,
                                             bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        canvas.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
        canvas.fill(CGRect(x: 0, y: 0, width: 40, height: 20))
        let mark = PDFMark(image: try XCTUnwrap(canvas.makeImage()), label: "Stamp", widthMM: 29, opacity: 1,
                           center: CGPoint(x: 0.6, y: 0.4))
        try tab.addMark(mark, pageIndex: 0, sourcePage: page, protecting: [])
        let draft = try XCTUnwrap(tab.marks.first)
        func checkVisibleDraft() throws {
            workspace.window.displayIfNeeded()
            try ReaderUISmoke.wait("the visible first page") { tab.view.visiblePages.contains(page) }
            let overlay = try XCTUnwrap(tab.view.pdfView(tab.view, overlayViewFor: page))
            XCTAssertNotNil(overlay.superview)
            let center = tab.view.convert(CGPoint(x: draft.bounds.midX, y: draft.bounds.midY), from: page)
            XCTAssertTrue(tab.view.bounds.contains(center))
            let bounds = overlay.bounds
            let local = overlay.convert(center, from: tab.view)
            let pixels = try XCTUnwrap(overlay.bitmapImageRepForCachingDisplay(in: bounds))
            overlay.cacheDisplay(in: bounds, to: pixels)
            let x = Int((local.x - bounds.minX) / bounds.width * Double(pixels.pixelsWide))
            let y = Int((bounds.maxY - local.y) / bounds.height * Double(pixels.pixelsHigh))
            let ink = try XCTUnwrap(pixels.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB))
            XCTAssertGreaterThan(ink.blueComponent - max(ink.redComponent, ink.greenComponent), 0.65)
            let visible = page.annotations.filter { annotation in
                annotation.shouldDisplay && tab.view.bounds.contains(tab.view.convert(annotation.bounds, from: page))
            }
            XCTAssertEqual(visible.compactMap(\.contents), notes)
        }

        tab.go(to: 1)
        try checkVisibleDraft()
        tab.go(to: 6)
        workspace.window.displayIfNeeded()
        try ReaderUISmoke.wait("navigation away from the reviewed page") {
            tab.view.visiblePages.contains(last) && !tab.view.visiblePages.contains(page)
        }
        XCTAssertTrue(tab.view.visiblePages.allSatisfy { $0.annotations.isEmpty })
        XCTAssertFalse(tab.view.bounds.intersects(tab.view.convert(draft.bounds, from: page)))
        tab.go(to: 1)
        try checkVisibleDraft()
        XCTAssertEqual(try Data(contentsOf: input), original)
    }

    func testNativeRectangularSelectionStaysInColumnThroughZoomAndRotation() throws {
        _ = NSApplication.shared
        let directory = try TestDirectory()
        let input = directory.file("columns.pdf")
        var media = CGRect(x: 0, y: 0, width: 612, height: 792)
        let context = try XCTUnwrap(CGContext(input as CFURL, mediaBox: &media, nil))
        context.beginPDFPage(nil)
        for (text, x, y) in [("Left first", 48, 650), ("Right first", 300, 650),
                             ("Left second", 48, 615), ("Right second", 300, 615)] {
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [
                .font: NSFont.systemFont(ofSize: 16),
                .foregroundColor: NSColor.black,
            ]))
            context.textPosition = CGPoint(x: x, y: y)
            CTLineDraw(line, context)
        }
        context.endPDFPage()
        context.closePDF()
        let original = try Data(contentsOf: input)
        let workspace = Workspace()
        openAndWait([input], in: workspace)
        defer { workspace.window.orderOut(nil) }
        let tab = try XCTUnwrap(workspace.active)
        let page = try XCTUnwrap(tab.opened.document.page(at: 0))
        tab.fit(.page)
        workspace.window.displayIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))

        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        func drag(from start: CGPoint, to end: CGPoint, modifiers: NSEvent.ModifierFlags) throws {
            func dispatch(_ type: NSEvent.EventType, at point: CGPoint) throws {
                let windowPoint = tab.view.convert(tab.view.convert(point, from: page), to: nil)
                let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: windowPoint, modifierFlags: modifiers,
                                                             timestamp: 0, windowNumber: workspace.window.windowNumber,
                                                             context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
                workspace.window.sendEvent(event)
            }
            try dispatch(.leftMouseDown, at: start)
            try dispatch(.leftMouseDragged, at: end)
            try dispatch(.leftMouseUp, at: end)
        }
        func select(modifiers: NSEvent.ModifierFlags) throws -> String {
            try drag(from: CGPoint(x: 41, y: 672), to: CGPoint(x: 165, y: 600), modifiers: modifiers)
            XCTAssertTrue(tab.view.copyRectangularSelection(to: pasteboard))
            return try XCTUnwrap(pasteboard.string(forType: .string))
        }

        workspace.selectTextArea()
        XCTAssertEqual(try select(modifiers: []), "Left first\nLeft second")
        tab.setZoom(tab.view.scaleFactor * 1.1)
        tab.rotate()
        XCTAssertTrue(tab.view.currentSelection?.string?.contains("Left first") == true)
        tab.fit(.page)
        workspace.window.displayIfNeeded()
        // PDFKit queues a relayout on rotation. Keep the document view alive until it has run.
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertTrue(tab.view.copyRectangularSelection(to: pasteboard))
        XCTAssertEqual(pasteboard.string(forType: .string), "Left first\nLeft second")
        XCTAssertEqual(try select(modifiers: .option), "Left first\nLeft second")
        try drag(from: CGPoint(x: 41, y: 430), to: CGPoint(x: 165, y: 390), modifiers: .option)
        XCTAssertTrue(tab.view.currentSelection?.string?.isEmpty ?? true)
        XCTAssertFalse(tab.view.copyRectangularSelection(to: pasteboard))
        XCTAssertEqual(try select(modifiers: .option), "Left first\nLeft second")
        let escape = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                                    windowNumber: workspace.window.windowNumber, context: nil,
                                                    characters: "\u{1B}", charactersIgnoringModifiers: "\u{1B}",
                                                    isARepeat: false, keyCode: 53))
        workspace.window.sendEvent(escape)
        XCTAssertNil(tab.view.currentSelection)
        XCTAssertFalse(tab.view.copyRectangularSelection(to: pasteboard))
        tab.view.selectAll(nil)
        XCTAssertFalse(tab.view.copyRectangularSelection(to: pasteboard))
        XCTAssertEqual(try Data(contentsOf: input), original)
    }

    func testNativeClipboardRoundTripOnIsolatedHost() throws {
        guard ProcessInfo.processInfo.environment["DPDF_ISOLATED_CLIPBOARD"] == "1" else {
            throw XCTSkip("Native copy uses the general pasteboard and requires an isolated test host")
        }
        _ = NSApplication.shared
        let directory = try TestDirectory()
        let original = try makeSharedPDF(in: directory, pages: 3)
        let workspace = Workspace()
        openAndWait([original], in: workspace)
        defer { workspace.window.orderOut(nil) }
        let tab = try XCTUnwrap(workspace.active)
        tab.go(to: 2)
        XCTAssertTrue(tab.view.tryToPerform(#selector(NSText.selectAll(_:)), with: nil))

        let clipboard = NSPasteboard.general
        clipboard.clearContents()
        defer { clipboard.clearContents() }
        XCTAssertTrue(tab.view.tryToPerform(#selector(NSText.copy(_:)), with: nil))
        let text = try XCTUnwrap(clipboard.string(forType: .string))
        XCTAssertTrue(text.contains("Review clause 2:"))
        XCTAssertFalse(text.contains("Review clause 1:"))
        XCTAssertFalse(text.contains("Review clause 3:"))
    }

    private func waitForFileDialogToClose(_ workspace: Workspace) {
        let deadline = Date().addingTimeInterval(3)
        while workspace.window.attachedSheet != nil, Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertNil(workspace.window.attachedSheet)
    }

    func testPagesSidebarOpensEditingForCurrentPage() throws {
        _ = NSApplication.shared
        let directory = try TestDirectory()
        let source = try makeSharedPDF(in: directory, pages: 3)
        let bytes = try Data(contentsOf: source)
        let workspace = Workspace()
        defer { workspace.window.orderOut(nil) }
        openAndWait([source], in: workspace)
        workspace.window.setContentSize(workspace.window.contentMinSize)
        workspace.active?.go(to: 2)
        let content = try XCTUnwrap(workspace.window.contentView)
        content.layoutSubtreeIfNeeded()

        func views(in view: NSView) -> [NSView] {
            [view] + view.subviews.flatMap(views(in:))
        }
        let button = try XCTUnwrap(views(in: content).compactMap { $0 as? NSButton }
            .first { $0.title == "Edit Pages…" })
        let selector = try XCTUnwrap(views(in: content).compactMap { $0 as? NSSegmentedControl }
            .first { $0.label(forSegment: 0) == "Pages" })
        let actions = try XCTUnwrap(button.superview)
        XCTAssertFalse(button.isHiddenOrHasHiddenAncestor)
        XCTAssertTrue(actions.bounds.contains(button.frame), "Page actions \(actions.bounds), button \(button.frame)")
        XCTAssertTrue(button.isEnabled)

        let timer = Timer(timeInterval: 0.3, repeats: false) { _ in
            defer { NSApp.stopModal(withCode: .alertSecondButtonReturn) }
            guard let dialog = NSApp.modalWindow?.contentView else { return XCTFail("Expected Edit Pages dialog") }
            let fields = views(in: dialog).compactMap { $0 as? NSTextField }
            let pageField = fields.first { $0.accessibilityLabel() == "Page numbers or order" }
            XCTAssertEqual(pageField?.stringValue, "2")
            let picker = views(in: dialog).compactMap { $0 as? NSPopUpButton }
                .first { $0.itemTitles.contains(PageEditMode.rotateCounterclockwise.rawValue) }
            guard let picker, let action = picker.action else { return XCTFail("Expected page operation picker") }
            let source = fields.first { $0.accessibilityLabel() == "Source page numbers" }
            XCTAssertFalse(source?.isEnabled ?? true)
            picker.selectItem(withTitle: PageEditMode.replace.rawValue)
            XCTAssertTrue(NSApp.sendAction(action, to: picker.target, from: picker))
            XCTAssertEqual(source?.stringValue, "1")
            picker.selectItem(withTitle: PageEditMode.append.rawValue)
            XCTAssertTrue(NSApp.sendAction(action, to: picker.target, from: picker))
            XCTAssertEqual(source?.stringValue, "")
            XCTAssertTrue(source?.isEnabled == true)
        }
        RunLoop.main.add(timer, forMode: .modalPanel)
        defer { timer.invalidate() }
        button.performClick(nil)
        XCTAssertFalse(timer.isValid)

        selector.selectedSegment = 1
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(selector.action), to: selector.target, from: selector))
        XCTAssertTrue(button.isHiddenOrHasHiddenAncestor)
        XCTAssertEqual(try Data(contentsOf: source), bytes)
    }

    func testPageEditPreparesAwayFromReaderAndProtectsLateOpenedDestination() throws {
        _ = NSApplication.shared
        let directory = try TestDirectory()
        let input = directory.file("source.pdf")
        let neighbor = directory.file("neighbor.pdf")
        let source = fixture(pages: 3)
        let neighborBytes = fixture(pages: 4)
        try source.write(to: input)
        try neighborBytes.write(to: neighbor)
        let opened = try OpenedPDF(url: input, protectedPDFTool: qpdfTool())
        let edit = PageEdit(mode: .extract, pages: "2", sourcePages: "", inputs: [])
        let workspace = Workspace()
        defer { workspace.window.orderOut(nil) }
        let tab = try workspace.addTab(opened)
        let staged = try edit.stage(opened, to: neighbor, protecting: [])
        openAndWait([neighbor], in: workspace)
        XCTAssertThrowsError(try staged.publish(protecting: workspace.tabs.map { $0.opened.source }))
        XCTAssertEqual(try Data(contentsOf: neighbor), neighborBytes)
        XCTAssertNil(tab.savedCopy)

        let output = directory.file("edited.pdf")
        workspace.writeEditedCopy(of: tab, edit: edit, to: output)
        XCTAssertNil(tab.savedCopy)
        let deadline = Date().addingTimeInterval(6)
        while tab.savedCopy == nil, Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        XCTAssertEqual(tab.savedCopy, output)
        XCTAssertEqual(workspace.active?.opened.url, output)
        XCTAssertEqual(workspace.active?.opened.document.pageCount, 1)
        XCTAssertTrue(workspace.active?.opened.document.string?.contains("clause 2") == true)
        XCTAssertEqual(try Data(contentsOf: input), source)
    }

    func testQPDFPageAssemblyPreservesRawStreamsAndCatalogAcrossPageOperations() throws {
        let directory = try TestDirectory()
        let path = directory.file("source.pdf")
        let donor = directory.file("donor.pdf")
        let bytes = fixture(pages: 3, rotations: true, pageAnnotations: [[], [
            "<< /Type /Annot /Subtype /Text /Rect [45 500 65 520] /Contents (Keep this note) >>",
        ]], catalogEntries: " /Lang (en-GB) /PageLayout /TwoPageLeft")
        let donorBytes = fixture(pages: 2, repeats: 4)
        try bytes.write(to: path)
        try donorBytes.write(to: donor)
        let opened = try OpenedPDF(url: path, protectedPDFTool: qpdfTool())
        func contents(_ document: PDFDocument, _ index: Int) throws -> Data {
            let dictionary = try XCTUnwrap(document.page(at: index)?.pageRef?.dictionary)
            var stream: CGPDFStreamRef?
            XCTAssertTrue(CGPDFDictionaryGetStream(dictionary, "Contents", &stream))
            let content = try XCTUnwrap(stream)
            var filter: CGPDFObjectRef?
            XCTAssertFalse(CGPDFDictionaryGetObject(try XCTUnwrap(CGPDFStreamGetDictionary(content)), "Filter", &filter))
            var format = CGPDFDataFormat.raw
            return try XCTUnwrap(CGPDFStreamCopyData(content, &format)) as Data
        }
        func edit(_ mode: PageEditMode, _ pages: String, _ inputs: [PageInput] = []) throws -> PDFDocument {
            let output = directory.file(mode.rawValue + ".pdf")
            try PageEdit(mode: mode, pages: pages, sourcePages: mode == .append ? "" : "2", inputs: inputs)
                .write(opened, to: output, protecting: [])
            return try XCTUnwrap(PDFDocument(url: output))
        }
        let rotated = try edit(.rotate, "2")
        XCTAssertEqual(rotated.page(at: 1)?.rotation, 180)
        XCTAssertEqual(try contents(rotated, 1), try contents(opened.document, 1))
        let counterclockwise = try edit(.rotateCounterclockwise, "1–2")
        XCTAssertEqual((0..<3).compactMap { counterclockwise.page(at: $0)?.rotation }, [270, 0, 180])
        for index in 0..<3 {
            XCTAssertEqual(try contents(counterclockwise, index), try contents(opened.document, index))
        }
        let reordered = try edit(.reorder, "3,1,2")
        XCTAssertEqual(reordered.outlineRoot?.child(at: 0)?.label, "Last clause")
        let target = try XCTUnwrap(reordered.outlineRoot?.child(at: 0)?.destination?.page)
        XCTAssertEqual(reordered.index(for: target), 0)
        for (index, original) in [2, 0, 1].enumerated() {
            XCTAssertEqual(try contents(reordered, index), try contents(opened.document, original))
        }
        let extracted = try edit(.extract, "2–3")
        XCTAssertEqual(extracted.pageCount, 2)
        for (index, original) in [1, 2].enumerated() {
            let page = try XCTUnwrap(extracted.page(at: index))
            let sourcePage = try XCTUnwrap(opened.document.page(at: original))
            XCTAssertEqual(try contents(extracted, index), try contents(opened.document, original))
            XCTAssertEqual(page.bounds(for: .cropBox), sourcePage.bounds(for: .cropBox))
            XCTAssertEqual(page.rotation, sourcePage.rotation)
        }
        XCTAssertEqual(extracted.page(at: 0)?.annotations.first?.contents, "Keep this note")
        let extractedCatalog = try XCTUnwrap(extracted.documentRef?.catalog)
        let reorderedCatalog = try XCTUnwrap(reordered.documentRef?.catalog)
        for key in ["Lang", "PageLayout", "Outlines"] {
            var value: CGPDFObjectRef?
            XCTAssertFalse(CGPDFDictionaryGetObject(extractedCatalog, key, &value))
            XCTAssertTrue(CGPDFDictionaryGetObject(reorderedCatalog, key, &value))
        }
        let removed = try edit(.remove, "1")
        XCTAssertEqual(try contents(removed, 0), try contents(opened.document, 1))
        let incoming = [try PageInput(url: donor)]
        let inserted = try edit(.insert, "2", incoming)
        let donorDocument = try XCTUnwrap(PDFDocument(data: donorBytes))
        XCTAssertEqual(try contents(inserted, 1), try contents(donorDocument, 1))
        XCTAssertEqual(try contents(inserted, 2), try contents(opened.document, 1))
        let appended = try edit(.append, "", incoming)
        XCTAssertEqual(appended.pageCount, 5)
        XCTAssertEqual(try contents(appended, 3), try contents(donorDocument, 0))
        let replaced = try edit(.replace, "3", incoming)
        XCTAssertEqual(replaced.pageCount, 3)
        XCTAssertEqual(try contents(replaced, 0), try contents(opened.document, 0))
        XCTAssertEqual(try contents(replaced, 1), try contents(opened.document, 1))
        XCTAssertEqual(try contents(replaced, 2), try contents(donorDocument, 1))
        let replacementBookmark = try XCTUnwrap(replaced.outlineRoot?.child(at: 0))
        XCTAssertEqual(replacementBookmark.label, "Last clause")
        let replacementPage = try XCTUnwrap(replacementBookmark.destination?.page)
        XCTAssertEqual(replaced.index(for: replacementPage), 2)
        XCTAssertTrue(replacementPage.string?.contains("clause 2") == true)
        XCTAssertEqual(try Data(contentsOf: path), bytes)
        XCTAssertEqual(try Data(contentsOf: donor), donorBytes)
    }

    func testQPDFReplacementRetargetsInternalLinksAndPreservesInteractiveField() throws {
        let directory = try TestDirectory()
        let source = directory.file("source.pdf")
        let donor = directory.file("donor.pdf")
        let bytes = fixture(pages: 3, pageAnnotations: [[
            "<< /Type /Annot /Subtype /Widget /FT /Tx /Rect [45 355 260 380] /P 4 0 R /T (Account) /V (Retained field) /DA (/F1 12 Tf 0 g) >>",
            "<< /Type /Annot /Subtype /Link /Rect [45 400 160 425] /Dest [8 0 R /Fit] >>",
            "<< /Type /Annot /Subtype /Link /Rect [45 450 160 475] /A << /S /GoTo /D [8 0 R /XYZ 72 600 null] >> >>",
            "<< /Type /Annot /Subtype /Link /Rect [45 500 160 525] /A << /S /URI /URI (https://example.com/) >> >>",
            "<< /Type /Annot /Subtype /Link /Rect [45 550 160 575] /Dest /legacy >>",
            "<< /Type /Annot /Subtype /Link /Rect [45 600 160 625] /A << /S /GoTo /D (tree) >> >>",
        ]], inlinePageAnnotations: [[
            "<< /Type /Annot /Subtype /Link /Rect [45 645 160 670] /Dest [8 0 R /Fit] >>",
            "<< /Type /Annot /Subtype /Link /Rect [45 680 160 705] /A << /S /GoTo /D [8 0 R /XYZ 84 640 null] >> >>",
            "<< /Type /Annot /Subtype /Link /Rect [45 715 160 740] /Dest [6 0 R /Fit] >>",
        ]], catalogEntries: """
             /AcroForm << /Fields [12 0 R] /DR << /Font << /F1 3 0 R >> >> /DA (/F1 12 Tf 0 g) >>
             /Dests << /legacy [8 0 R /Fit] >> /Names << /Dests << /Kids [18 0 R] >> >>
            """, extraObjects: [
                "<< /Limits [(stay) (tree)] /Names [(stay) [4 0 R /Fit] (tree) << /D [8 0 R /XYZ 35 590 null] >>] >>",
            ])
        let donorBytes = fixture(pages: 2)
        try bytes.write(to: source)
        try donorBytes.write(to: donor)
        let opened = try OpenedPDF(url: source, protectedPDFTool: qpdfTool())
        let output = directory.file("edited.pdf")
        try PageEdit(mode: .replace, pages: "3", sourcePages: "2", inputs: [try PageInput(url: donor)])
            .write(opened, to: output, protecting: [])
        let document = try XCTUnwrap(PDFDocument(url: output))
        let annotations = try XCTUnwrap(document.page(at: 0)).annotations
        let widget = try XCTUnwrap(annotations.first { $0.type == "Widget" })
        XCTAssertEqual(widget.fieldName, "Account")
        XCTAssertEqual(widget.widgetStringValue, "Retained field")
        let catalog = try XCTUnwrap(document.documentRef?.catalog)
        var form: CGPDFDictionaryRef?
        XCTAssertTrue(CGPDFDictionaryGetDictionary(catalog, "AcroForm", &form))
        var fields: CGPDFArrayRef?
        XCTAssertTrue(CGPDFDictionaryGetArray(try XCTUnwrap(form), "Fields", &fields))
        XCTAssertEqual(CGPDFArrayGetCount(try XCTUnwrap(fields)), 1)

        let links = annotations.filter { $0.type == "Link" }
        XCTAssertEqual(links.count, 8)
        let direct = try XCTUnwrap(links[0].destination)
        XCTAssertEqual(direct.page, document.page(at: 2))
        let action = try XCTUnwrap(links[1].action as? PDFActionGoTo)
        XCTAssertEqual(action.destination.page, document.page(at: 2))
        XCTAssertEqual(action.destination.point, CGPoint(x: 72, y: 600))
        XCTAssertEqual((links[2].action as? PDFActionURL)?.url?.absoluteString, "https://example.com/")
        XCTAssertEqual(links[5].destination?.page, document.page(at: 2))
        let inlineAction = try XCTUnwrap(links[6].action as? PDFActionGoTo)
        XCTAssertEqual(inlineAction.destination.page, document.page(at: 2))
        XCTAssertEqual(inlineAction.destination.point, CGPoint(x: 84, y: 640))
        XCTAssertEqual(links[7].destination?.page, document.page(at: 1))
        func firstPage(of destination: CGPDFArrayRef) throws -> CGPDFDictionaryRef {
            var value: CGPDFDictionaryRef?
            XCTAssertTrue(CGPDFArrayGetDictionary(destination, 0, &value))
            return try XCTUnwrap(value)
        }
        let replacementPage = try XCTUnwrap(document.page(at: 2)?.pageRef?.dictionary)
        var legacy: CGPDFDictionaryRef?
        var legacyTarget: CGPDFArrayRef?
        XCTAssertTrue(CGPDFDictionaryGetDictionary(catalog, "Dests", &legacy))
        XCTAssertTrue(CGPDFDictionaryGetArray(try XCTUnwrap(legacy), "legacy", &legacyTarget))
        XCTAssertEqual(try firstPage(of: XCTUnwrap(legacyTarget)), replacementPage)
        var namespaces: CGPDFDictionaryRef?
        var tree: CGPDFDictionaryRef?
        var kids: CGPDFArrayRef?
        var leaf: CGPDFDictionaryRef?
        var pairs: CGPDFArrayRef?
        XCTAssertTrue(CGPDFDictionaryGetDictionary(catalog, "Names", &namespaces))
        XCTAssertTrue(CGPDFDictionaryGetDictionary(try XCTUnwrap(namespaces), "Dests", &tree))
        XCTAssertTrue(CGPDFDictionaryGetArray(try XCTUnwrap(tree), "Kids", &kids))
        XCTAssertTrue(CGPDFArrayGetDictionary(try XCTUnwrap(kids), 0, &leaf))
        XCTAssertTrue(CGPDFDictionaryGetArray(try XCTUnwrap(leaf), "Names", &pairs))
        var kept: CGPDFArrayRef?
        var entry: CGPDFDictionaryRef?
        var destination: CGPDFArrayRef?
        XCTAssertTrue(CGPDFArrayGetArray(try XCTUnwrap(pairs), 1, &kept))
        XCTAssertEqual(try firstPage(of: XCTUnwrap(kept)), document.page(at: 0)?.pageRef?.dictionary)
        XCTAssertTrue(CGPDFArrayGetDictionary(try XCTUnwrap(pairs), 3, &entry))
        XCTAssertTrue(CGPDFDictionaryGetArray(try XCTUnwrap(entry), "D", &destination))
        XCTAssertEqual(try firstPage(of: XCTUnwrap(destination)), replacementPage)
        var y: CGPDFReal = 0
        XCTAssertTrue(CGPDFArrayGetNumber(try XCTUnwrap(destination), 3, &y))
        XCTAssertEqual(y, 590)
        XCTAssertEqual(try Data(contentsOf: source), bytes)
        XCTAssertEqual(try Data(contentsOf: donor), donorBytes)
    }

    func testQPDFReplacementRejectsBooleanBookmarkCoordinateBeforePublishing() throws {
        let directory = try TestDirectory()
        let source = directory.file("malformed-bookmark.pdf")
        let donor = directory.file("donor.pdf")
        let output = directory.file("existing.pdf")
        let original = fixture(pages: 2, finalOutlineDestination: "/XYZ true null 1.25")
        let donorBytes = fixture(pages: 1)
        let previousCopy = Data("existing destination".utf8)
        try original.write(to: source)
        try donorBytes.write(to: donor)
        try previousCopy.write(to: output)
        let opened = try OpenedPDF(url: source, protectedPDFTool: qpdfTool())
        let edit = PageEdit(mode: .replace, pages: "2", sourcePages: "1", inputs: [try PageInput(url: donor)])
        XCTAssertThrowsError(try edit.write(opened, to: output, protecting: [])) {
            guard case PageEditError.invalidBookmarkCoordinate = $0 else { return XCTFail("Unexpected failure: \($0)") }
        }
        XCTAssertEqual(try Data(contentsOf: output), previousCopy)
        XCTAssertEqual(try Data(contentsOf: source), original)
        XCTAssertEqual(try Data(contentsOf: donor), donorBytes)
    }

    func testPageThumbnailsWaitForTheActiveReaderAndDetachWhenHidden() throws {
        _ = NSApplication.shared
        let directory = try TestDirectory()
        let first = directory.file("long.pdf")
        let second = directory.file("other.pdf")
        try fixture(pages: 120, rotations: true).write(to: first)
        try fixture(pages: 2).write(to: second)
        let workspace = Workspace()
        defer { workspace.window.orderOut(nil) }
        openAndWait([first], in: workspace)
        let long = try XCTUnwrap(workspace.active)
        let content = try XCTUnwrap(workspace.window.contentView)
        func views(in view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views(in:)) }
        let thumbnails = try XCTUnwrap(views(in: content).compactMap { $0 as? PDFThumbnailView }.first)
        let selector = try XCTUnwrap(views(in: content).compactMap { $0 as? NSSegmentedControl }
            .first { $0.accessibilityLabel() == "Reader sidebar section" })
        let action = try XCTUnwrap(selector.action)
        func waitFor(_ predicate: () -> Bool) {
            let deadline = Date().addingTimeInterval(2)
            while !predicate(), Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            }
        }

        XCTAssertNil(thumbnails.pdfView)
        long.go(to: 92)
        openAndWait([second], in: workspace)
        let other = try XCTUnwrap(workspace.active)
        XCTAssertNil(thumbnails.pdfView)
        waitFor { thumbnails.pdfView === other.view }
        XCTAssertTrue(thumbnails.pdfView === other.view)
        XCTAssertEqual(other.pageNumber, 1)

        workspace.toggleSidebar()
        XCTAssertNil(thumbnails.pdfView)
        workspace.select(long)
        workspace.toggleSidebar()
        selector.selectedSegment = 1
        XCTAssertTrue(NSApp.sendAction(action, to: selector.target, from: selector))
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertNil(thumbnails.pdfView)
        selector.selectedSegment = 0
        XCTAssertTrue(NSApp.sendAction(action, to: selector.target, from: selector))
        XCTAssertNil(thumbnails.pdfView)
        waitFor { thumbnails.pdfView === long.view }
        XCTAssertTrue(thumbnails.pdfView === long.view)
        XCTAssertEqual(long.pageNumber, 92)
        workspace.close(long)
        workspace.close(other)
        XCTAssertNil(thumbnails.pdfView)
    }

    func testNativePageReorderPanelExportsPreviewedOrderAndKeepsSource() throws {
        _ = NSApplication.shared
        let directory = try TestDirectory()
        let source = directory.file("source.pdf")
        let bytes = fixture(pages: 4, rotations: true)
        try bytes.write(to: source)
        let opened = try OpenedPDF(url: source)
        let panel = PageReorderPanel(document: opened.document)
        XCTAssertFalse(panel.applyTypedOrder("4,1,1,3"))
        XCTAssertEqual(panel.order, [1, 2, 3, 4])
        XCTAssertFalse(panel.applyTypedOrder("1–3,3–4"))
        XCTAssertEqual(panel.order, [1, 2, 3, 4])
        XCTAssertTrue(panel.applyTypedOrder("3–4, 1–2"))
        XCTAssertEqual(panel.order, [3, 4, 1, 2])
        XCTAssertTrue(panel.applyTypedOrder("4, 1, 3, 2"))
        XCTAssertTrue(panel.movePage(4, before: 4))
        XCTAssertEqual(panel.order, [1, 3, 2, 4])
        XCTAssertTrue(panel.movePage(3, before: 0))
        XCTAssertEqual(panel.order, [3, 1, 2, 4])
        XCTAssertFalse(panel.movePage(3, before: -1))
        XCTAssertFalse(panel.movePage(3, before: 5))

        func views(in view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views(in:)) }
        let accept = Timer(timeInterval: 0.3, repeats: false) { _ in
            guard let content = NSApp.modalWindow?.contentView else {
                XCTFail("Expected the native page reorder panel")
                NSApp.stopModal(withCode: .alertSecondButtonReturn)
                return
            }
            let controls = views(in: content)
            let buttons = controls.compactMap { $0 as? NSButton }
            guard let table = controls.compactMap({ $0 as? NSTableView }).first,
                  let reset = buttons.first(where: { $0.title == "Reset Order" }),
                  let move = buttons.first(where: { $0.title == "Move Up" }),
                  let next = buttons.first(where: { $0.title == "Continue" }) else {
                XCTFail("Expected reorder controls")
                NSApp.stopModal(withCode: .alertSecondButtonReturn)
                return
            }
            XCTAssertEqual(table.numberOfRows, 4)
            reset.performClick(nil)
            XCTAssertEqual(panel.order, [1, 2, 3, 4])
            table.selectRowIndexes(IndexSet(integer: 2), byExtendingSelection: false)
            move.performClick(nil)
            XCTAssertEqual(panel.order, [1, 3, 2, 4])
            next.performClick(nil)
        }
        RunLoop.main.add(accept, forMode: .modalPanel)
        defer { accept.invalidate() }
        let order = try XCTUnwrap(panel.run(currentPage: 3, typedOrder: nil))
        let output = directory.file("reordered.pdf")
        try PageEdit(mode: .reorder, pages: order, sourcePages: "", inputs: [])
            .write(opened, to: output, protecting: [])
        let result = try OpenedPDF(url: output)
        for (index, original) in [1, 3, 2, 4].enumerated() {
            let page = try XCTUnwrap(result.document.page(at: index))
            XCTAssertTrue(page.string?.contains("clause \(original)") == true)
            XCTAssertEqual(page.rotation, (original - 1) * 90)
        }
        XCTAssertEqual(try Data(contentsOf: source), bytes)
    }

    func testReorderDragScrollsAndResolvesDropAgainstVisibleRows() throws {
        _ = NSApplication.shared
        let directory = try TestDirectory()
        let source = directory.file("long.pdf")
        let bytes = fixture(pages: 18)
        try bytes.write(to: source)
        let opened = try OpenedPDF(url: source)
        let panel = PageReorderPanel(document: opened.document)
        let info = TestDragInfo()
        defer { info.draggingPasteboard.releaseGlobally() }
        var target = 0

        func views(in view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views(in:)) }
        let timer = Timer(timeInterval: 0.3, repeats: false) { _ in
            guard let content = NSApp.modalWindow?.contentView,
                  let table = views(in: content).compactMap({ $0 as? PageReorderTable }).first,
                  let next = views(in: content).compactMap({ $0 as? NSButton }).first(where: { $0.title == "Continue" }),
                  let item = panel.tableView(table, pasteboardWriterForRow: 0) else {
                XCTFail("Expected the native reorder table and drag payload")
                NSApp.stopModal(withCode: .alertSecondButtonReturn)
                return
            }
            info.draggingSource = table
            info.draggingPasteboard.clearContents()
            XCTAssertTrue(info.draggingPasteboard.writeObjects([item]))
            XCTAssertTrue(table.wantsPeriodicDraggingUpdates())
            let firstViewport = table.visibleRect
            let top = table.convert(CGPoint(x: firstViewport.midX, y: firstViewport.minY + 4), to: nil)
            let bottom = table.convert(CGPoint(x: firstViewport.midX, y: firstViewport.maxY - 4), to: nil)
            let middle = table.convert(CGPoint(x: firstViewport.midX, y: firstViewport.midY), to: nil)
            table.scrollForDrag(from: table, at: top)
            table.scrollForDrag(from: NSTableView(), at: bottom)
            XCTAssertEqual(table.visibleRect.minY, firstViewport.minY)

            for _ in 0..<42 { table.scrollForDrag(from: table, at: bottom) }
            let offset = table.visibleRect.minY
            XCTAssertGreaterThan(offset, firstViewport.height)
            table.scrollForDrag(from: table, at: middle)
            XCTAssertEqual(table.visibleRect.minY, offset)
            XCTAssertEqual(panel.order, Array(1...18))

            for _ in 0..<55 { table.scrollForDrag(from: table, at: top) }
            XCTAssertEqual(table.visibleRect.minY, firstViewport.minY)
            for _ in 0..<42 { table.scrollForDrag(from: table, at: bottom) }
            let visible = table.visibleRect
            let outside = table.convert(CGPoint(x: visible.minX - 4, y: visible.midY), to: nil)
            info.draggingLocation = outside
            XCTAssertEqual(panel.tableView(table, validateDrop: info, proposedRow: 0, proposedDropOperation: .above), [])
            XCTAssertFalse(panel.tableView(table, acceptDrop: info, row: 0, dropOperation: .above))
            table.scrollForDrag(from: table, at: outside)
            XCTAssertEqual(table.visibleRect, visible)
            XCTAssertEqual(panel.order, Array(1...18))

            let row = table.row(at: CGPoint(x: visible.midX, y: visible.midY))
            XCTAssertGreaterThan(row, 3)
            let rect = table.rect(ofRow: row)
            info.draggingLocation = table.convert(CGPoint(x: visible.midX, y: rect.midY - 8), to: nil)
            XCTAssertEqual(panel.tableView(table, validateDrop: info, proposedRow: 0, proposedDropOperation: .on), .move)
            XCTAssertTrue(panel.tableView(table, acceptDrop: info, row: 0, dropOperation: .above))
            target = row - 1
            XCTAssertEqual(panel.order.firstIndex(of: 1), target)
            next.performClick(nil)
        }
        RunLoop.main.add(timer, forMode: .modalPanel)
        defer { timer.invalidate() }
        let order = try XCTUnwrap(panel.run(currentPage: 1, typedOrder: nil))
        let output = directory.file("edge-reordered.pdf")
        try PageEdit(mode: .reorder, pages: order, sourcePages: "", inputs: [])
            .write(opened, to: output, protecting: [])
        let result = try OpenedPDF(url: output)
        XCTAssertEqual(result.document.pageCount, 18)
        XCTAssertEqual(result.document.page(at: target)?.string, opened.document.page(at: 0)?.string)
        XCTAssertEqual(result.document.page(at: target + 1)?.string, opened.document.page(at: target + 1)?.string)
        XCTAssertEqual(try Data(contentsOf: source), bytes)
    }

    func testNativePageEditsPreserveOriginalsAndUntouchedContent() throws {
        let directory = try TestDirectory()
        let input = try makeSharedPDF(in: directory, pages: 10, arguments: ["--crop"])
        let initial = try XCTUnwrap(PDFDocument(url: input))
        let untouched = try XCTUnwrap(initial.page(at: 0))
        let note = PDFAnnotation(bounds: CGRect(x: 45, y: 80, width: 20, height: 20),
                                 forType: .text, withProperties: nil)
        note.contents = "Keep this annotation"
        untouched.addAnnotation(note)
        let bytes = try XCTUnwrap(initial.dataRepresentation())
        try bytes.write(to: input)
        let source = try OpenedPDF(url: input)
        source.document.page(at: 0)?.rotation = 90

        let donorURL = directory.file("donor.pdf")
        let donorBytes = fixture(pages: 2)
        try donorBytes.write(to: donorURL)
        let donor = try OpenedPDF(url: donorURL)
        func edited(_ mode: PageEditMode, _ pages: String, _ incoming: [PageInput] = []) throws -> PDFDocument {
            let output = directory.file(mode.rawValue + ".pdf")
            try PageEdit(mode: mode, pages: pages, sourcePages: mode == .append ? "" : "2", inputs: incoming)
                .write(source, to: output, protecting: [])
            return try XCTUnwrap(PDFDocument(url: output))
        }

        let replaced = try edited(.replace, "10", [.pdf(donor)])
        XCTAssertEqual(replaced.pageCount, 10)
        XCTAssertTrue(replaced.page(at: 9)?.string?.contains("clause 2") == true)
        for index in 0..<9 {
            XCTAssertEqual(replaced.page(at: index)?.string, initial.page(at: index)?.string)
            XCTAssertEqual(replaced.page(at: index)?.bounds(for: .cropBox), initial.page(at: index)?.bounds(for: .cropBox))
        }
        XCTAssertEqual(replaced.page(at: 0)?.rotation, 0)
        XCTAssertTrue(replaced.page(at: 0)?.annotations.contains { $0.contents == note.contents } == true)

        let extracted = try edited(.extract, "1,3–4")
        XCTAssertEqual(extracted.pageCount, 3)
        XCTAssertTrue(extracted.page(at: 1)?.string?.contains("Review clause 3:") == true)
        XCTAssertEqual(extracted.page(at: 0)?.annotations.first?.contents, note.contents)
        let repeated = try edited(.extract, "4,1–2,1")
        for (index, original) in [4, 1, 2, 1].enumerated() {
            XCTAssertTrue(repeated.page(at: index)?.string?.contains("Review clause \(original):") == true)
        }
        let removed = try edited(.remove, "1–9")
        XCTAssertEqual(removed.pageCount, 1)
        XCTAssertTrue(removed.page(at: 0)?.string?.contains("Review clause 10:") == true)
        let rotated = try edited(.rotate, "2,7")
        XCTAssertEqual(rotated.page(at: 0)?.rotation, 0)
        XCTAssertEqual(rotated.page(at: 1)?.rotation, 90)
        XCTAssertEqual(rotated.page(at: 6)?.rotation, 90)
        let counterclockwise = try edited(.rotateCounterclockwise, "2,7")
        XCTAssertEqual(counterclockwise.page(at: 0)?.rotation, 0)
        XCTAssertEqual(counterclockwise.page(at: 1)?.rotation, 270)
        XCTAssertEqual(counterclockwise.page(at: 6)?.rotation, 270)
        let allRotated = try edited(.rotate, "")
        XCTAssertEqual((0..<10).compactMap { allRotated.page(at: $0)?.rotation }, Array(repeating: 90, count: 10))
        let existing = directory.file("preserve-existing.pdf")
        try donorBytes.write(to: existing)
        XCTAssertThrowsError(try PageEdit(mode: .remove, pages: " ", sourcePages: "", inputs: [])
            .write(source, to: existing, protecting: [])) {
            guard case PageEditError.allPagesRemoved = $0 else { return XCTFail("Expected refusal to remove all pages") }
        }
        XCTAssertEqual(try Data(contentsOf: existing), donorBytes)
        let reordered = try edited(.reorder, "10,9,8,7,6,5,4,3,2,1")
        XCTAssertTrue(reordered.page(at: 0)?.string?.contains("Review clause 10:") == true)
        XCTAssertTrue(reordered.page(at: 9)?.annotations.contains { $0.contents == note.contents } == true)
        let inserted = try edited(.insert, "3", [.pdf(donor)])
        XCTAssertEqual(inserted.pageCount, 11)
        XCTAssertTrue(inserted.page(at: 3)?.string?.contains("Review clause 3:") == true)
        let appended = try edited(.append, "", [.pdf(donor), .pdf(donor)])
        XCTAssertEqual(appended.pageCount, 14)
        XCTAssertTrue(appended.page(at: 13)?.string?.contains("clause 2") == true)
        XCTAssertEqual(try Data(contentsOf: input), bytes)
        XCTAssertEqual(try Data(contentsOf: donorURL), donorBytes)

        let alias = directory.file("donor alias.pdf")
        try FileManager.default.linkItem(at: donorURL, to: alias)
        let edit = PageEdit(mode: .replace, pages: "10", sourcePages: "1", inputs: [.pdf(donor)])
        XCTAssertThrowsError(try edit.write(source, to: alias, protecting: []))
        let prior = directory.file("existing.pdf")
        try bytes.write(to: prior)
        let invalid = PageEdit(mode: .remove, pages: "1–10", sourcePages: "", inputs: [])
        XCTAssertThrowsError(try invalid.write(source, to: prior, protecting: []))
        XCTAssertEqual(try Data(contentsOf: prior), bytes)
    }

    func testQPDFScanReplacementRetainsEligibleJPEGAndResamplesForFittedWidth() throws {
        let directory = try TestDirectory()
        let tool = try qpdfTool()
        let original = directory.file("source.pdf")
        try fixture(pages: 3).write(to: original)
        let opened = try OpenedPDF(url: original, protectedPDFTool: tool)

        func jpeg(width: Int, height: Int, name: String, orientation: Int = 1) throws -> (URL, Data) {
            let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                                  bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            context.setFillColor(red: 0.8, green: 0.2, blue: 0.15, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            context.setFillColor(red: 0.12, green: 0.2, blue: 0.85, alpha: 1)
            context.fill(CGRect(x: width / 2, y: 0, width: width / 2, height: height))
            let encoded = NSMutableData()
            let encoder = try XCTUnwrap(CGImageDestinationCreateWithData(encoded, "public.jpeg" as CFString, 1, nil))
            CGImageDestinationAddImage(encoder, try XCTUnwrap(context.makeImage()),
                                       [kCGImageDestinationLossyCompressionQuality: 0.31,
                                        kCGImagePropertyOrientation: orientation] as CFDictionary)
            XCTAssertTrue(CGImageDestinationFinalize(encoder))
            let path = directory.file(name + ".jpg")
            try (encoded as Data).write(to: path)
            return (path, encoded as Data)
        }

        func imageOnPage(_ page: PDFPage) throws -> (data: Data, image: CGImage) {
            let dictionary = try XCTUnwrap(page.pageRef?.dictionary)
            var resources: CGPDFDictionaryRef?
            var images: CGPDFDictionaryRef?
            XCTAssertTrue(CGPDFDictionaryGetDictionary(dictionary, "Resources", &resources))
            XCTAssertTrue(CGPDFDictionaryGetDictionary(try XCTUnwrap(resources), "XObject", &images))
            var jpeg: Data?
            CGPDFDictionaryApplyBlock(try XCTUnwrap(images), { _, value, _ in
                var stream: CGPDFStreamRef?
                guard CGPDFObjectGetValue(value, .stream, &stream), let stream,
                      let dictionary = CGPDFStreamGetDictionary(stream) else { return true }
                var filter: UnsafePointer<CChar>?
                guard CGPDFDictionaryGetName(dictionary, "Filter", &filter), let filter,
                      String(cString: filter) == "DCTDecode" else { return true }
                var format = CGPDFDataFormat.raw
                if let bytes = CGPDFStreamCopyData(stream, &format) { jpeg = bytes as Data }
                return true
            }, nil)
            let data = try XCTUnwrap(jpeg, "Expected a DCT-compressed PDF image")
            let provider = try XCTUnwrap(CGDataProvider(data: data as CFData))
            let image = try XCTUnwrap(CGImage(jpegDataProviderSource: provider, decode: nil, shouldInterpolate: true,
                                              intent: .defaultIntent))
            return (data, image)
        }

        let (small, smallBytes) = try jpeg(width: 80, height: 50, name: "eligible")
        let output = directory.file("replacement.pdf")
        try PageEdit(mode: .replace, pages: "3", sourcePages: "1", inputs: [try PageInput(url: small)])
            .write(opened, to: output, protecting: [])
        XCTAssertNotNil(try Data(contentsOf: output).range(of: smallBytes))
        let replaced = try XCTUnwrap(PDFDocument(url: output))
        XCTAssertEqual(replaced.pageCount, 3)
        XCTAssertEqual(replaced.outlineRoot?.child(at: 0)?.destination?.page, replaced.page(at: 2))
        XCTAssertEqual(try Data(contentsOf: small), smallBytes)

        let (large, largeBytes) = try jpeg(width: 4096, height: 48, name: "wide")
        let appended = directory.file("append.pdf")
        try PageEdit(mode: .append, pages: "", sourcePages: "", inputs: [try PageInput(url: large)])
            .write(opened, to: appended, protecting: [])
        XCTAssertNil(try Data(contentsOf: appended).range(of: largeBytes))
        let result = try XCTUnwrap(PDFDocument(url: appended))
        let downsized = try imageOnPage(try XCTUnwrap(result.page(at: 3)))
        XCTAssertEqual(Double(downsized.image.width), ceil(595.28 * 300 / 72), accuracy: 1)
        XCTAssertLessThan(downsized.data.count, downsized.image.width * downsized.image.height)
        XCTAssertEqual(try Data(contentsOf: large), largeBytes)

        let (phone, phoneBytes) = try jpeg(width: 80, height: 50, name: "phone", orientation: 6)
        let phoneOutput = directory.file("phone.pdf")
        try PageEdit(mode: .replace, pages: "3", sourcePages: "1", inputs: [try PageInput(url: phone)])
            .write(opened, to: phoneOutput, protecting: [])
        let phonePDF = try XCTUnwrap(PDFDocument(url: phoneOutput))
        let upright = try imageOnPage(try XCTUnwrap(phonePDF.page(at: 2)))
        XCTAssertEqual(upright.image.width, 50)
        XCTAssertEqual(upright.image.height, 80)
        XCTAssertNotEqual(upright.data, phoneBytes)
        let pixels = NSBitmapImageRep(cgImage: upright.image)
        let top = try XCTUnwrap(pixels.colorAt(x: 25, y: 16)?.usingColorSpace(.deviceRGB))
        let bottom = try XCTUnwrap(pixels.colorAt(x: 25, y: 64)?.usingColorSpace(.deviceRGB))
        XCTAssertGreaterThan(top.redComponent - top.blueComponent, 0.4)
        XCTAssertGreaterThan(bottom.blueComponent - bottom.redComponent, 0.4)
        XCTAssertEqual(try Data(contentsOf: phone), phoneBytes)

        let plans = directory.file("custom-unit-plans.pdf")
        let planBytes = fixture(pages: 3, rotations: true, pageAnnotations: [[
            "<< /Type /Annot /Subtype /Link /Rect [45 640 100 655] /Dest [8 0 R /XYZ 120 400 null] >>",
        ]], physicalUnits: [1, 0.5, 2])
        try planBytes.write(to: plans)
        let plan = try OpenedPDF(url: plans, protectedPDFTool: tool)
        let streams = try rawStreams(at: plans, in: directory, tool: tool)
        for (pageNumber, unit) in [(2, 0.5), (3, 2.0)] {
            let copy = directory.file("plan-page-\(pageNumber).pdf")
            try PageEdit(mode: .replace, pages: String(pageNumber), sourcePages: "1", inputs: [try PageInput(url: large)])
                .write(plan, to: copy, protecting: [])
            let replacedPlan = try XCTUnwrap(PDFDocument(url: copy))
            let page = try XCTUnwrap(replacedPlan.page(at: pageNumber - 1))
            XCTAssertEqual(PhysicalPDF.unit(of: page.pageRef), unit)
            let expected = try XCTUnwrap(plan.document.page(at: pageNumber - 1)?.pageRef).getBoxRect(.cropBox)
            let actual = try XCTUnwrap(page.pageRef).getBoxRect(.mediaBox)
            XCTAssertEqual(actual.width, pageNumber == 2 ? expected.height : expected.width, accuracy: 0.01)
            XCTAssertEqual(actual.height, pageNumber == 2 ? expected.width : expected.height, accuracy: 0.01)
            let raster = try imageOnPage(page)
            XCTAssertEqual(Double(raster.image.width), min(4096, ceil(actual.width * unit * 300 / 72)), accuracy: 1)
            if unit == 2 { XCTAssertEqual(raster.data, largeBytes) }
            let resultStreams = try rawStreams(at: copy, in: directory, tool: tool)
            for index in streams.indices where index != pageNumber - 1 {
                XCTAssertEqual(resultStreams[index], streams[index])
            }
            XCTAssertEqual(replacedPlan.outlineRoot?.child(at: 0)?.destination?.page, replacedPlan.page(at: 2))
            let link = try XCTUnwrap(replacedPlan.page(at: 0)?.annotations.first?.destination)
            XCTAssertEqual(link.page, replacedPlan.page(at: 2))
            XCTAssertEqual(link.point, CGPoint(x: 120, y: 400))
        }
        XCTAssertEqual(try Data(contentsOf: plans), planBytes)

        let giant = directory.file("oversized.pdf")
        let giantBytes = fixture(pages: 1, userUnit: 100)
        try giantBytes.write(to: giant)
        let giantPDF = try OpenedPDF(url: giant, protectedPDFTool: tool)
        let previousCopy = try Data(contentsOf: output)
        XCTAssertThrowsError(try PageEdit(mode: .replace, pages: "1", sourcePages: "1", inputs: [try PageInput(url: phone)])
            .write(giantPDF, to: output, protecting: [])) {
            guard case PageEditError.invalidImagePageSize = $0 else { return XCTFail("Expected physical size limit") }
        }
        XCTAssertEqual(try Data(contentsOf: output), previousCopy)
        XCTAssertEqual(try Data(contentsOf: giant), giantBytes)
    }

    func testNativeScanReplacementFitsCroppedPageAndProtectsImage() throws {
        let directory = try TestDirectory()
        let input = try makeSharedPDF(in: directory, pages: 2, arguments: ["--crop", "--rotate", "90"])
        let originalBytes = try Data(contentsOf: input)
        let original = try OpenedPDF(url: input)
        let colorSpace = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try XCTUnwrap(CGContext(data: nil, width: 12, height: 8, bitsPerComponent: 8,
                                              bytesPerRow: 0, space: colorSpace,
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 12, height: 8))
        let image = try XCTUnwrap(context.makeImage())
        let png = try XCTUnwrap(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
        let scan = directory.file("scan.png")
        try png.write(to: scan)
        let edit = PageEdit(mode: .replace, pages: "2", sourcePages: "1", inputs: [try PageInput(url: scan)])
        XCTAssertThrowsError(try edit.write(original, to: scan, protecting: []))
        let copy = directory.file("edited.pdf")
        try edit.write(original, to: copy, protecting: [])
        let edited = try XCTUnwrap(PDFDocument(url: copy))
        XCTAssertEqual(edited.pageCount, 2)
        XCTAssertEqual(edited.page(at: 0)?.string, original.document.page(at: 0)?.string)
        let scanPage = try XCTUnwrap(edited.page(at: 1))
        let originalCrop = try XCTUnwrap(original.document.page(at: 1)?.bounds(for: .cropBox))
        XCTAssertEqual(scanPage.bounds(for: .mediaBox).width, originalCrop.height, accuracy: 0.01)
        XCTAssertEqual(scanPage.bounds(for: .mediaBox).height, originalCrop.width, accuracy: 0.01)
        let thumb = scanPage.thumbnail(of: CGSize(width: 350, height: 350), for: .mediaBox)
        let pixels = try XCTUnwrap(NSBitmapImageRep(data: try XCTUnwrap(thumb.tiffRepresentation)))
        let center = try XCTUnwrap(pixels.colorAt(x: pixels.pixelsWide / 2, y: pixels.pixelsHigh / 2)?
            .usingColorSpace(.deviceRGB))
        let margin = try XCTUnwrap(pixels.colorAt(x: pixels.pixelsWide / 2, y: 5)?
            .usingColorSpace(.deviceRGB))
        XCTAssertGreaterThan(center.blueComponent, 0.8)
        XCTAssertLessThan(center.redComponent, 0.2)
        XCTAssertGreaterThan(margin.redComponent, 0.8)
        XCTAssertTrue(scanPage.string?.isEmpty ?? true)
        XCTAssertEqual(try Data(contentsOf: scan), png)
        XCTAssertEqual(try Data(contentsOf: input), originalBytes)
    }

    func testSignatureAndStampExportOnCroppedAndRotatedPDF() throws {
        try checkSignatureAndStampExportOnCroppedAndRotatedPDF(tool: nil)
    }

    func testSignatureAndStampExportPreservesOriginalPDFStreams() throws {
        try checkSignatureAndStampExportOnCroppedAndRotatedPDF(tool: qpdfTool())
    }

    private func checkSignatureAndStampExportOnCroppedAndRotatedPDF(tool: URL?) throws {
        let directory = try TestDirectory()
        let input = directory.file("original.pdf")
        let bytes = fixture(pages: 4, rotations: true)
        try bytes.write(to: input)
        let source = try OpenedPDF(url: input, protectedPDFTool: tool)
        let png = directory.file("mark.png")
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let canvas = try XCTUnwrap(CGContext(data: nil, width: 120, height: 60, bitsPerComponent: 8,
                                             bytesPerRow: 0, space: space,
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        canvas.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        canvas.fill(CGRect(x: 0, y: 0, width: 60, height: 60))
        let image = try XCTUnwrap(canvas.makeImage())
        let pngBytes = try XCTUnwrap(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
        try pngBytes.write(to: png)
        let asset = try ImagePageSource(url: png)
        let markImage = try asset.decodedImage()
        let tiff = try XCTUnwrap(NSBitmapImageRep(cgImage: image).representation(using: .tiff, properties: [:]))
        let clipboardImage = try ImagePageSource.decodePastedImage(tiff)
        XCTAssertEqual(clipboardImage.width, markImage.width)
        XCTAssertEqual(clipboardImage.height, markImage.height)
        XCTAssertThrowsError(try ImagePageSource.decodePastedImage(bytes))
        let center = CGPoint(x: 0.6, y: 0.35)
        var current = source

        for index in 0..<4 {
            let label = index.isMultiple(of: 2) ? "Signature" : "Stamp"
            let mark = PDFMark(image: index.isMultiple(of: 2) ? markImage : clipboardImage,
                               label: label, widthMM: 80, opacity: 0.6, center: center)
            let output = directory.file("marked-\(index).pdf")
            XCTAssertThrowsError(try mark.write(current, page: index, to: input, protecting: [source.source]))
            XCTAssertThrowsError(try mark.write(current, page: index, to: png, protecting: [asset.source]))
            try mark.write(current, page: index, to: output, protecting: [asset.source])
            current = try OpenedPDF(url: output, protectedPDFTool: tool)

            let page = try XCTUnwrap(current.document.page(at: index))
            let stamp = try XCTUnwrap(page.annotations.first)
            XCTAssertEqual(stamp.type, "Stamp")
            XCTAssertEqual(stamp.contents, label)
            XCTAssertTrue(stamp.hasAppearanceStream)
            XCTAssertTrue(stamp.shouldPrint)
            XCTAssertEqual(index.isMultiple(of: 2) ? stamp.bounds.width : stamp.bounds.height,
                           80 * 72 / 25.4, accuracy: 0.01)
        }

        for index in 0..<4 {
            let page = try XCTUnwrap(current.document.page(at: index))
            let original = try XCTUnwrap(source.document.page(at: index))
            XCTAssertEqual(page.string, original.string)
            XCTAssertEqual(page.rotation, original.rotation)
            XCTAssertEqual(page.bounds(for: .cropBox), original.bounds(for: .cropBox))
            let thumb = page.thumbnail(of: CGSize(width: 350, height: 350), for: .cropBox)
            let bitmap = try XCTUnwrap(NSBitmapImageRep(data: try XCTUnwrap(thumb.tiffRepresentation)))
            let x = Double(bitmap.pixelsWide)
            let y = Double(bitmap.pixelsHigh)
            let ink = try XCTUnwrap(bitmap.colorAt(x: Int(0.52 * x), y: Int(0.65 * y))?.usingColorSpace(.deviceRGB))
            let clear = try XCTUnwrap(bitmap.colorAt(x: Int(0.68 * x), y: Int(0.65 * y))?.usingColorSpace(.deviceRGB))
            XCTAssertGreaterThan(ink.redComponent, 0.85, "Page \(index + 1)")
            XCTAssertGreaterThan(ink.greenComponent, 0.2, "Page \(index + 1)")
            XCTAssertLessThan(ink.greenComponent, 0.7, "Page \(index + 1)")
            XCTAssertGreaterThan(clear.greenComponent, 0.9, "Page \(index + 1)")
        }
        XCTAssertEqual(current.document.pageCount, 4)
        XCTAssertEqual(current.document.outlineRoot?.child(at: 0)?.label, "Last clause")
        if let tool {
            XCTAssertEqual(try rawStreams(at: current.url, in: directory, tool: tool),
                           try rawStreams(at: input, in: directory, tool: tool))
            let transparent = PDFMark(image: markImage, label: "Žig – 0%", widthMM: 29, opacity: 0, center: center)
            let transparentOutput = directory.file("transparent.pdf")
            try transparent.write(current, page: 0, to: transparentOutput, protecting: [asset.source])
            let reopened = try XCTUnwrap(PDFDocument(url: transparentOutput))
            let invisible = try XCTUnwrap(reopened.page(at: 0)?.annotations.last)
            XCTAssertEqual(invisible.contents, transparent.label)
            XCTAssertTrue(invisible.hasAppearanceStream)
            XCTAssertTrue(invisible.shouldPrint)
        }
        XCTAssertEqual(try Data(contentsOf: input), bytes)
        XCTAssertEqual(try Data(contentsOf: png), pngBytes)
    }

    func testRemovingWhitePaperPreservesInkAndUnderlyingPDF() throws {
        let directory = try TestDirectory()
        let input = directory.file("original.pdf")
        try fixture(pages: 1).write(to: input)
        let original = try OpenedPDF(url: input)
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let canvas = try XCTUnwrap(CGContext(data: nil, width: 120, height: 40, bitsPerComponent: 8,
                                             bytesPerRow: 0, space: space,
                                             bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        canvas.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        canvas.fill(CGRect(x: 0, y: 0, width: 120, height: 40))
        canvas.setFillColor(red: 0.9, green: 0, blue: 0, alpha: 1)
        canvas.fill(CGRect(x: 48, y: 10, width: 20, height: 20))
        canvas.setFillColor(red: 0, green: 0, blue: 0.9, alpha: 1)
        canvas.fill(CGRect(x: 88, y: 10, width: 20, height: 20))
        let jpeg = directory.file("paper-mark.jpg")
        let scan = NSBitmapImageRep(cgImage: try XCTUnwrap(canvas.makeImage()))
        try XCTUnwrap(scan.representation(using: .jpeg, properties: [.compressionFactor: 0.95])).write(to: jpeg)
        let image = try ImagePageSource(url: jpeg)
        let cleaned = try XCTUnwrap(MarkImageCleanup.removeWhite(from: image.decodedImage()))
        let mark = PDFMark(image: cleaned, label: "Stamp", widthMM: 63.5, opacity: 1,
                           center: CGPoint(x: 0.24, y: 0.165))
        let output = directory.file("cleaned-mark.pdf")
        try mark.write(original, page: 0, to: output, protecting: [image.source])
        let exported = try OpenedPDF(url: output)
        let page = try XCTUnwrap(exported.document.page(at: 0))
        let thumbnail = page.thumbnail(of: CGSize(width: 350, height: 350), for: .cropBox)
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: try XCTUnwrap(thumbnail.tiffRepresentation)))
        func pixel(_ x: Double) throws -> NSColor {
            try XCTUnwrap(bitmap.colorAt(x: Int(x * Double(bitmap.pixelsWide)),
                                         y: Int(0.835 * Double(bitmap.pixelsHigh)))?.usingColorSpace(.deviceRGB))
        }
        XCTAssertLessThan(try pixel(0.12).redComponent, 0.15)
        let red = try pixel(0.235)
        let blue = try pixel(0.34)
        XCTAssertGreaterThan(red.redComponent - max(red.greenComponent, red.blueComponent), 0.55)
        XCTAssertGreaterThan(blue.blueComponent - max(blue.redComponent, blue.greenComponent), 0.55)
    }

    func testSavedMarkReopensAtItsPreferredSizeAndExportsARealPDF() throws {
        _ = NSApplication.shared
        let directory = try TestDirectory()
        let storage = directory.file("Marks")
        let library = MarkLibrary(root: storage)
        XCTAssertTrue(try library.entries().isEmpty)
        let input = try makeSharedPDF(in: directory, pages: 2, arguments: ["--crop", "--rotate", "90"])
        let original = try OpenedPDF(url: input)
        let bytes = try Data(contentsOf: input)
        let bitmap = try XCTUnwrap(CGContext(data: nil, width: 40, height: 20, bitsPerComponent: 8,
                                             bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        bitmap.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
        bitmap.fill(CGRect(x: 0, y: 0, width: 40, height: 20))
        let mark = PDFMark(image: try XCTUnwrap(bitmap.makeImage()), label: "Stamp", widthMM: 37.5,
                           opacity: 0.65, center: CGPoint(x: 0.5, y: 0.5))
        let saved = try library.save(mark, name: "  QA stamp  ")
        XCTAssertEqual(saved.name, "QA stamp")
        let attributes = try FileManager.default.attributesOfItem(atPath: storage.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o700)

        let reopened = MarkLibrary(root: storage)
        let entry = try XCTUnwrap(reopened.entries().first)
        XCTAssertEqual(entry.id, saved.id)
        XCTAssertNil(try reopened.original(for: entry))
        let storedImage = try reopened.image(for: entry)
        let page = try XCTUnwrap(original.document.page(at: 1))
        let panel = MarkPlacementPanel(image: try storedImage.decodedImage(), page: page, saved: entry)
        func views(in view: NSView) -> [NSView] {
            [view] + view.subviews.flatMap(views(in:))
        }
        let workspace = Workspace()
        workspace.markLibrary = reopened
        openAndWait([input], in: workspace)
        defer { workspace.window.orderOut(nil) }
        let content = try XCTUnwrap(workspace.window.contentView)
        let toolbar = try XCTUnwrap(views(in: content).compactMap { $0 as? NSButton }
            .first { $0.title == "Saved Marks…" })
        let escapeTimeout = Timer(timeInterval: 3, repeats: false) { _ in
            XCTFail("Escape did not dismiss the saved marks picker")
            NSApp.stopModal(withCode: .alertSecondButtonReturn)
        }
        let pickerTimer = Timer(timeInterval: 0.3, repeats: false) { _ in
            guard let window = NSApp.modalWindow, let root = window.contentView else {
                return XCTFail("Expected saved marks picker")
            }
            let controls = views(in: root)
            XCTAssertFalse(controls.contains { $0 is NSPopUpButton })
            XCTAssertTrue(controls.compactMap { $0 as? NSTextField }.contains { $0.stringValue.contains("QA stamp") })
            XCTAssertTrue(controls.compactMap { $0 as? NSButton }.contains { $0.title == "Place on PDF…" && $0.isEnabled })
            guard let escape = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: 0, windowNumber: window.windowNumber, context: nil,
                characters: "\u{1B}", charactersIgnoringModifiers: "\u{1B}", isARepeat: false, keyCode: 53) else {
                return XCTFail("Could not create an Escape event")
            }
            window.sendEvent(escape)
        }
        RunLoop.main.add(pickerTimer, forMode: .modalPanel)
        RunLoop.main.add(escapeTimeout, forMode: .modalPanel)
        defer { pickerTimer.invalidate(); escapeTimeout.invalidate() }
        toolbar.performClick(nil)
        XCTAssertFalse(pickerTimer.isValid)
        XCTAssertTrue(escapeTimeout.isValid)
        escapeTimeout.invalidate()
        XCTAssertFalse(workspace.active?.view.hasPendingMarkPlacement ?? true)
        XCTAssertTrue(workspace.active?.marks.isEmpty == true)

        let tab = try XCTUnwrap(workspace.active)
        var pickerAccepted = false
        let placementTimeout = Timer(timeInterval: 3, repeats: false) { _ in
            XCTFail("The direct Place button did not open mark placement")
            NSApp.stopModal(withCode: .alertSecondButtonReturn)
        }
        let placementTimer = Timer(timeInterval: 0.06, repeats: true) { timer in
            guard let root = NSApp.modalWindow?.contentView else { return }
            let buttons = views(in: root).compactMap { $0 as? NSButton }
            if !pickerAccepted, let place = buttons.first(where: { $0.title == "Place on PDF…" }) {
                pickerAccepted = true
                place.performClick(nil)
            } else if let add = buttons.first(where: { $0.title == "Add to Draft" }) {
                timer.invalidate()
                add.performClick(nil)
            }
        }
        RunLoop.main.add(placementTimer, forMode: .modalPanel)
        RunLoop.main.add(placementTimeout, forMode: .modalPanel)
        toolbar.performClick(nil)
        placementTimer.invalidate()
        placementTimeout.invalidate()
        let draft = try XCTUnwrap(tab.marks.first?.placement.mark)
        XCTAssertEqual(draft.label, "Stamp")
        XCTAssertEqual(draft.widthMM, 37.5)
        XCTAssertEqual(draft.opacity, 0.65, accuracy: 0.0001)

        let timer = Timer(timeInterval: 0.3, repeats: false) { _ in
            guard let root = NSApp.modalWindow?.contentView,
                  let button = views(in: root).compactMap({ $0 as? NSButton })
                    .first(where: { $0.title == "Save Marked Copy…" }) else {
                XCTFail("Expected the mark placement dialog")
                NSApp.stopModal(withCode: .alertSecondButtonReturn)
                return
            }
            button.performClick(nil)
        }
        RunLoop.main.add(timer, forMode: .modalPanel)
        defer { timer.invalidate() }
        let loaded = try XCTUnwrap(panel.run(pageNumber: 2))
        XCTAssertEqual(loaded.widthMM, 37.5)
        XCTAssertEqual(loaded.opacity, 0.65, accuracy: 0.0001)
        XCTAssertEqual(loaded.label, "Stamp")
        let output = directory.file("placed.pdf")
        try loaded.write(original, page: 1, to: output, protecting: [storedImage.source])
        let result = try OpenedPDF(url: output)
        XCTAssertTrue(result.document.page(at: 0)?.annotations.isEmpty == true)
        let annotation = try XCTUnwrap(result.document.page(at: 1)?.annotations.first)
        XCTAssertTrue(annotation.hasAppearanceStream)
        XCTAssertEqual(annotation.bounds.height, 37.5 * 72 / 25.4, accuracy: 0.01)
        XCTAssertEqual(try Data(contentsOf: input), bytes)
    }

    func testMarksStudioSavesBeforeOpeningPDFAndPlacesReopenedAsset() throws {
        _ = NSApplication.shared
        let directory = try TestDirectory()
        let library = MarkLibrary(root: directory.file("marks"))
        let workspace = Workspace()
        workspace.markLibrary = library
        workspace.show()
        defer { workspace.window.orderOut(nil) }
        let command = NSMenuItem(title: "Marks…", action: #selector(Workspace.marksStudio), keyEquivalent: "")
        XCTAssertTrue(workspace.validateMenuItem(command))
        XCTAssertNil(workspace.active)

        let canvas = try XCTUnwrap(CGContext(data: nil, width: 60, height: 40, bitsPerComponent: 8,
                                             bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        canvas.setFillColor(NSColor.systemRed.cgColor)
        canvas.fill(CGRect(x: 0, y: 0, width: 60, height: 40))
        let image = try XCTUnwrap(canvas.makeImage())
        let png = try XCTUnwrap(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        pasteboard.clearContents()
        XCTAssertTrue(pasteboard.setData(png, forType: .png))

        func views(in view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views(in:)) }
        func button(_ title: String, _ views: [NSView]) -> NSButton? {
            views.compactMap { $0 as? NSButton }.first { $0.title == title && $0.isEnabled }
        }
        func field(_ label: String, _ views: [NSView]) -> NSTextField? {
            views.compactMap { $0 as? NSTextField }.first { $0.accessibilityLabel() == label }
        }
        func drive(_ steps: [([NSView]) -> Bool]) {
            let deadline = Date().addingTimeInterval(10)
            var step = 0
            let timer = Timer(timeInterval: 0.06, repeats: true) { timer in
                if Date() > deadline {
                    XCTFail("Marks Studio stalled at action \(step + 1)")
                    timer.invalidate()
                    NSApp.stopModal(withCode: .alertSecondButtonReturn)
                    return
                }
                guard step < steps.count, let root = NSApp.modalWindow?.contentView else { return }
                if steps[step](views(in: root)) { step += 1 }
            }
            RunLoop.main.add(timer, forMode: .modalPanel)
            defer { timer.invalidate() }
            workspace.openMarksStudio(pasteboard: pasteboard)
            XCTAssertEqual(step, steps.count)
        }
        drive([
            { controls in
                guard let paste = button("Paste Image", controls) else { return false }
                paste.performClick(nil)
                return true
            },
            { controls in
                guard let name = field("Mark name", controls), let crop = field("Crop Height", controls),
                      let kind = controls.compactMap({ $0 as? NSPopUpButton })
                        .first(where: { $0.accessibilityLabel() == "Mark type" }) else { return false }
                XCTAssertNil(button("Place on PDF…", controls))
                name.stringValue = "Lab stamp"
                kind.selectItem(withTitle: "Stamp")
                field("Mark notes", controls)?.stringValue = "Crop was saved"
                field("Width (mm)", controls)?.stringValue = "32"
                field("Opacity (%)", controls)?.stringValue = "70"
                crop.stringValue = "20"
                crop.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: crop))
                return true
            },
            { controls in
                guard let save = button("Save New Asset", controls), let width = field("Width (mm)", controls),
                      let height = field("Height (mm)", controls) else { return false }
                XCTAssertTrue(height.isEnabled, "Height is editable with the aspect ratio locked.")
                height.stringValue = "301"
                height.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: height))
                XCTAssertEqual(width.doubleValue, 32, accuracy: 0.001)
                save.performClick(nil)
                return true
            },
            { controls in
                guard let save = button("Save New Asset", controls), let width = field("Width (mm)", controls),
                      let height = field("Height (mm)", controls) else { return false }
                XCTAssertTrue((try? library.entries().isEmpty) == true, "An out-of-range height must not save an asset.")
                height.stringValue = "12"
                height.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: height))
                XCTAssertEqual(width.doubleValue, 36, accuracy: 0.001)
                save.performClick(nil)
                return true
            },
            { controls in
                guard button("Save Default Size", controls) != nil, let close = button("Cancel", controls) else { return false }
                close.performClick(nil)
                return true
            },
        ])
        XCTAssertNil(workspace.active)
        let saved = try XCTUnwrap(library.entries().first)
        XCTAssertEqual(saved.name, "Lab stamp")
        XCTAssertEqual(saved.notes, "Crop was saved")
        XCTAssertEqual(saved.widthMM, 36)
        XCTAssertNil(saved.heightMM)
        XCTAssertEqual(saved.kind, "Stamp")
        XCTAssertEqual(saved.cleanup?.crop.height, 20)
        XCTAssertEqual(try library.image(for: saved).decodedImage().height, 20)
        XCTAssertEqual(try library.original(for: saved)?.bytes, png)
        XCTAssertNil(saved.lastUsed)

        let path = directory.file("source.pdf")
        let source = fixture(pages: 2, rotations: true, userUnit: 2)
        try source.write(to: path)
        openAndWait([path], in: workspace)
        let tab = try XCTUnwrap(workspace.active)
        let locked = PDFMark(image: try library.image(for: saved).decodedImage(), label: saved.kind,
                             widthMM: saved.widthMM, heightMM: saved.heightMM, opacity: saved.opacity,
                             center: CGPoint(x: 0.5, y: 0.5))
        let lockedOutput = directory.file("locked-height.pdf")
        try locked.write(tab.opened, page: 0, to: lockedOutput, protecting: [])
        let lockedPDF = try OpenedPDF(url: lockedOutput)
        let lockedStamp = try XCTUnwrap(lockedPDF.document.page(at: 0)?.annotations.first)
        XCTAssertEqual(lockedStamp.bounds.width * 2 * 25.4 / 72, 36, accuracy: 0.01)
        XCTAssertEqual(lockedStamp.bounds.height * 2 * 25.4 / 72, 12, accuracy: 0.01)
        XCTAssertTrue(lockedStamp.hasAppearanceStream)
        try workspace.armMarkPlacement(locked, in: tab, protecting: [], saved: saved)
        let escape = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                                    timestamp: 0, windowNumber: workspace.window.windowNumber, context: nil,
                                                    characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
                                                    isARepeat: false, keyCode: 53))
        workspace.window.sendEvent(escape)
        XCTAssertFalse(tab.view.cancelPageGesture())
        XCTAssertTrue(tab.marks.isEmpty)
        XCTAssertNil(try library.entries().first?.lastUsed)
        drive([
            { controls in
                guard let open = button("Edit Saved Mark…", controls),
                      let picker = controls.compactMap({ $0 as? NSPopUpButton })
                        .first(where: { $0.accessibilityLabel() == "Saved mark" }) else { return false }
                XCTAssertEqual(picker.titleOfSelectedItem, "Choose a saved mark")
                picker.selectItem(at: 1)
                open.performClick(nil)
                return true
            },
            { controls in
                guard button("Save New Asset", controls) != nil,
                      let saveSize = button("Save Default Size", controls) else { return false }
                XCTAssertEqual(field("Crop Height", controls)?.integerValue, 20)
                XCTAssertEqual(field("Width (mm)", controls)?.doubleValue, 36)
                field("Width (mm)", controls)?.stringValue = "45"
                button("Lock Aspect Ratio", controls)?.performClick(nil)
                field("Height (mm)", controls)?.stringValue = "18"
                saveSize.performClick(nil)
                return true
            },
            { controls in
                guard let place = button("Place on PDF…", controls) else { return false }
                XCTAssertNil((try? library.entries().first)?.lastUsed)
                place.performClick(nil)
                return true
            },
        ])
        XCTAssertTrue(tab.marks.isEmpty)
        XCTAssertNil(try library.entries().first?.lastUsed)
        tab.setLayout(.singlePage)
        tab.go(to: 2)
        tab.rotate()
        tab.fit(.page)
        workspace.window.displayIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        let displayed = try XCTUnwrap(tab.opened.document.page(at: 1))
        XCTAssertEqual(displayed.rotation, 180)
        let clicked = CGPoint(x: 214, y: 519)
        let location = tab.view.convert(tab.view.convert(clicked, from: displayed), to: nil)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
                                                        timestamp: 0, windowNumber: workspace.window.windowNumber,
                                                        context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            workspace.window.sendEvent(event)
        }
        let updated = try XCTUnwrap(library.entries().first)
        XCTAssertEqual(updated.id, saved.id)
        XCTAssertEqual(updated.widthMM, 45)
        XCTAssertEqual(updated.heightMM, 18)
        XCTAssertEqual(updated.cleanup, saved.cleanup)
        XCTAssertNotNil(updated.lastUsed)
        XCTAssertEqual(tab.marks.count, 1)
        let draft = try XCTUnwrap(tab.marks.first)
        XCTAssertEqual(tab.view.selectedDraft, draft.id)
        XCTAssertEqual(draft.placement.pageIndex, 1)
        XCTAssertEqual(draft.bounds.midX, clicked.x, accuracy: 0.1)
        XCTAssertEqual(draft.bounds.midY, clicked.y, accuracy: 0.1)
        workspace.undoMark()
        XCTAssertTrue(tab.marks.isEmpty)
        workspace.redoMark()
        XCTAssertEqual(tab.marks.first?.id, draft.id)
        let output = directory.file("stamped.pdf")
        try waitForMarkedCopy(in: workspace, of: tab, to: output)
        let marked = try OpenedPDF(url: output)
        XCTAssertTrue(marked.document.page(at: 0)?.annotations.isEmpty == true)
        let annotation = try XCTUnwrap(marked.document.page(at: 1)?.annotations.first)
        XCTAssertEqual(annotation.bounds.width, 18 * 72 / 25.4 / 2, accuracy: 0.01)
        XCTAssertEqual(annotation.bounds.height, 45 * 72 / 25.4 / 2, accuracy: 0.01)
        XCTAssertEqual(annotation.bounds.midX, clicked.x, accuracy: 0.1)
        XCTAssertEqual(annotation.bounds.midY, clicked.y, accuracy: 0.1)
        XCTAssertTrue(annotation.hasAppearanceStream)
        XCTAssertEqual(try Data(contentsOf: path), source)
    }

    func testSavedMarkKeepsOriginalBytesAndReopensCleanupSettings() throws {
        let directory = try TestDirectory()
        let url = directory.file("original.jpg")
        let context = try XCTUnwrap(CGContext(data: nil, width: 60, height: 40, bitsPerComponent: 8,
                                              bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 60, height: 40))
        let bitmap = NSBitmapImageRep(cgImage: try XCTUnwrap(context.makeImage()))
        let jpeg = try XCTUnwrap(bitmap.representation(using: .jpeg, properties: [.compressionFactor: 0.9]))
        try jpeg.write(to: url)
        let imported = try ImagePageSource(url: url)
        let image = try imported.decodedImage()
        var adjustments = MarkImageAdjustments(image: image)
        adjustments.crop = CGRect(x: 10, y: 5, width: 25, height: 20)
        adjustments.deskew = -4
        adjustments.removeWhite = true
        adjustments.white = 230
        adjustments.black = 18
        let mark = PDFMark(image: try XCTUnwrap(adjustments.render(image)), label: "Initials", widthMM: 29,
                           opacity: 0.75, center: CGPoint(x: 0.5, y: 0.5))
        let storage = directory.file("Library")
        let library = MarkLibrary(root: storage)
        let saved = try library.save(mark, name: "Synthetic initials", notes: "Fixture notes",
                                     original: (imported.bytes, adjustments))
        // A saved mark must be independent of the import path.
        try Data().write(to: url)
        let reopened = MarkLibrary(root: storage)
        let entry = try XCTUnwrap(reopened.entries().first)
        XCTAssertEqual(entry.id, saved.id)
        XCTAssertEqual(entry.kind, "Initials")
        XCTAssertEqual(entry.notes, "Fixture notes")
        XCTAssertEqual(entry.cleanup, adjustments)
        let archived = try XCTUnwrap(reopened.original(for: entry))
        XCTAssertEqual(archived.bytes, jpeg)
        let source = try ImagePageSource.decodePastedImage(archived.bytes)
        let regenerated = try XCTUnwrap(entry.cleanup?.render(source))
        let prepared = try reopened.image(for: entry).decodedImage()
        XCTAssertEqual(regenerated.width, prepared.width)
        XCTAssertEqual(regenerated.height, prepared.height)
        XCTAssertGreaterThan(source.width, prepared.width)

        let tiff = try XCTUnwrap(bitmap.representation(using: .tiff, properties: [:]))
        let tiffEntry = try library.saveStudioAsset(mark, name: "Original TIFF", notes: "",
                                                   original: (tiff, adjustments))
        XCTAssertFalse(MarkAsset.isAssetID(tiffEntry.id))
        XCTAssertEqual(try library.original(for: tiffEntry)?.bytes, tiff)
        XCTAssertEqual(tiffEntry.cleanup, adjustments)
        XCTAssertEqual(tiffEntry.opacity, 0.75)
    }

    func testUpdatingSavedMarkWidthAndUsePreservesOtherMetadata() throws {
        _ = NSApplication.shared
        let directory = try TestDirectory()
        let file = try makeSharedPDF(in: directory, pages: 1)
        let pdf = try OpenedPDF(url: file)
        let page = try XCTUnwrap(pdf.document.page(at: 0))
        let canvas = try XCTUnwrap(CGContext(data: nil, width: 20, height: 10, bitsPerComponent: 8,
                                             bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let image = try XCTUnwrap(canvas.makeImage())
        let original = PDFMark(image: image, label: "Stamp", widthMM: 29, opacity: 0.75,
                               center: CGPoint(x: 0.5, y: 0.5))
        let library = MarkLibrary(root: directory.file("Library"))
        let entry = try library.save(original, name: "Synthetic stamp", notes: "Keep these notes")
        XCTAssertNil(entry.lastUsed)

        let panel = MarkPlacementPanel(image: image, page: page, saved: entry)
        func views(in view: NSView) -> [NSView] {
            [view] + view.subviews.flatMap(views(in:))
        }
        let timer = Timer(timeInterval: 0.3, repeats: false) { _ in
            defer { NSApp.stopModal(withCode: .alertSecondButtonReturn) }
            guard let root = NSApp.modalWindow?.contentView else { return XCTFail("Expected saved mark placement") }
            let controls = views(in: root)
            let field = controls.compactMap { $0 as? NSTextField }.first { $0.accessibilityLabel() == "Width (mm)" }
            XCTAssertNotNil(field)
            field?.stringValue = "48"
            controls.compactMap { $0 as? NSButton }.first { $0.title == "Lock Aspect Ratio" }?.performClick(nil)
            let height = controls.compactMap { $0 as? NSTextField }.first { $0.accessibilityLabel() == "Height (mm)" }
            height?.stringValue = "26"
            let button = controls.compactMap { $0 as? NSButton }.first { $0.title == "Save Default Size" }
            XCTAssertNotNil(button)
            button?.performClick(nil)
        }
        RunLoop.main.add(timer, forMode: .modalPanel)
        defer { timer.invalidate() }
        XCTAssertNil(panel.run(pageNumber: 1, saveDefaultSize: {
            try library.setDefaultSize(width: $0, height: $1, for: entry)
        }))
        let updated = try XCTUnwrap(library.entries().first)
        XCTAssertEqual(updated.widthMM, 48)
        XCTAssertEqual(updated.heightMM, 26)
        XCTAssertNil(updated.lastUsed)

        let placed = Date(timeIntervalSince1970: 20)
        try library.recordUse(of: entry, at: placed)
        try library.recordUse(of: entry, at: placed.addingTimeInterval(-10))
        XCTAssertThrowsError(try library.setDefaultSize(width: .infinity, height: 26, for: entry))
        let refreshed = try XCTUnwrap(library.entries().first)
        XCTAssertEqual(refreshed.widthMM, 48)
        XCTAssertEqual(refreshed.heightMM, 26)
        XCTAssertEqual(refreshed.opacity, 0.75)
        XCTAssertEqual(refreshed.notes, "Keep these notes")
        XCTAssertEqual(refreshed.lastUsed, placed)

        let png = try XCTUnwrap(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
        let portable = MarkAsset(id: "asset-fedora-sample", name: "Portable stamp", kind: "stamp", notes: "Fedora notes",
                                 sourceFormat: "Png", pixels: [20, 10], preferredWidthMM: 40, preferredHeightMM: 20,
                                 aspectLocked: true, cleanup: .standard, importedAt: 5)
        try library.publish(portable, original: png, cleaned: png, thumbnail: png)
        let portableFolder = library.root.appendingPathComponent(portable.id)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: portableFolder.path)
        let portableEntry = try XCTUnwrap(library.entries().first { $0.id == portable.id })
        XCTAssertEqual(portableEntry.widthMM, 40)
        XCTAssertNil(portableEntry.heightMM)
        XCTAssertEqual(portableEntry.notes, portable.notes)
        XCTAssertEqual(portableEntry.assetSettings?.whiteLevel, 245)
        XCTAssertEqual(try library.image(for: portableEntry).bytes, png)
        XCTAssertEqual(try library.original(for: portableEntry)?.bytes, png)
        try library.setDefaultSize(width: 50, height: 23, for: portableEntry)
        try library.recordUse(of: portableEntry, at: placed)
        let listed = try library.asset(for: portableEntry)
        XCTAssertEqual(listed.preferredWidthMM, 50)
        XCTAssertEqual(listed.preferredHeightMM, 23)
        XCTAssertFalse(listed.aspectLocked)
        XCTAssertEqual(listed.lastUsedAt, 20)
        XCTAssertEqual(try library.entries().count, 2)

        try FileManager.default.setAttributes([.posixPermissions: 0o775], ofItemAtPath: portableFolder.path)
        XCTAssertThrowsError(try library.entries(strict: true))
        XCTAssertThrowsError(try library.setDefaultSize(width: 55, height: 23, for: portableEntry))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: portableFolder.path)
        XCTAssertEqual(try library.asset(for: portableEntry).preferredWidthMM, 50)
    }

    func testMarkPlacementRetainsPhysicalSizeAtRotatedPageCorners() throws {
        let document = try XCTUnwrap(PDFDocument(data: fixture(pages: 1, userUnit: 2)))
        let page = try XCTUnwrap(document.page(at: 0))
        let crop = page.bounds(for: .cropBox)
        let millimetres = 25.4 * 2 / 72
        let context = try XCTUnwrap(CGContext(data: nil, width: 40, height: 20, bitsPerComponent: 8,
                                              bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let image = try XCTUnwrap(context.makeImage())
        for width in [0.1, 300.0] {
            for rotation in [0, 90, 180, 270] {
                for corner in [CGPoint.zero, CGPoint(x: 0, y: 1), CGPoint(x: 1, y: 0), CGPoint(x: 1, y: 1)] {
                    let mark = PDFMark(image: image, label: "Stamp", widthMM: width, heightMM: 20,
                                       opacity: 1, center: corner)
                    let bounds = try mark.pageGeometry(on: page, rotation: rotation).bounds
                    let sideways = rotation % 180 != 0
                    XCTAssertEqual((sideways ? bounds.height : bounds.width) * millimetres, width, accuracy: 1e-8)
                    XCTAssertEqual((sideways ? bounds.width : bounds.height) * millimetres, 20, accuracy: 1e-8)
                    XCTAssertTrue(crop.insetBy(dx: -1e-8, dy: -1e-8).contains(bounds))
                    let normalized = try mark.placement(on: page, rotation: rotation)
                    XCTAssertEqual(corner.x == 0 ? normalized.minX : normalized.maxX, corner.x, accuracy: 1e-8)
                    XCTAssertEqual(corner.y == 0 ? normalized.minY : normalized.maxY, corner.y, accuracy: 1e-8)
                }
            }
        }
    }

    func testPlacementDragsAndResizesAnUnlockedMarkOnARotatedCustomUnitPage() throws {
        _ = NSApplication.shared
        let directory = try TestDirectory()
        let input = directory.file("rotated.pdf")
        try fixture(pages: 2, rotations: true, userUnit: 2).write(to: input)
        let original = try OpenedPDF(url: input)
        let page = try XCTUnwrap(original.document.page(at: 1))
        let context = try XCTUnwrap(CGContext(data: nil, width: 40, height: 20, bitsPerComponent: 8,
                                              bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let image = try XCTUnwrap(context.makeImage())
        let panel = MarkPlacementPanel(image: image, page: page)
        let area = PDFMark.pageSizeMM(on: page)
        func views(in view: NSView) -> [NSView] {
            [view] + view.subviews.flatMap(views(in:))
        }
        let timer = Timer(timeInterval: 0.3, repeats: false) { _ in
            guard let window = NSApp.modalWindow, let root = window.contentView else {
                XCTFail("Expected placement panel")
                NSApp.stopModal(withCode: .alertSecondButtonReturn)
                return
            }
            let controls = views(in: root)
            func button(_ title: String) -> NSButton? {
                controls.compactMap { $0 as? NSButton }.first { $0.title == title }
            }
            func field(_ label: String) -> NSTextField? {
                controls.compactMap { $0 as? NSTextField }.first { $0.accessibilityLabel() == label }
            }
            guard let preview = controls.first(where: { $0.accessibilityLabel() == "Page preview" }),
                  let height = field("Height (mm)"),
                  let width = field("Width (mm)"),
                  let save = button("Save Marked Copy…") else {
                XCTFail("Expected native sizing and placement controls")
                NSApp.stopModal(withCode: .alertSecondButtonReturn)
                return
            }
            height.stringValue = "30"
            panel.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: height))
            XCTAssertEqual(width.doubleValue, 60)
            button("Reset Size")?.performClick(nil)
            XCTAssertEqual(width.doubleValue, 40)
            XCTAssertEqual(height.doubleValue, 20)
            button("Lock Aspect Ratio")?.performClick(nil)
            func mouse(_ type: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat) -> NSEvent? {
                let point = preview.convert(CGPoint(x: x * preview.bounds.width, y: y * preview.bounds.height), to: nil)
                return NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0,
                                          windowNumber: window.windowNumber, context: nil,
                                          eventNumber: 0, clickCount: 1, pressure: 1)
            }
            let x = 0.66
            let y = 0.54
            guard let down = mouse(.leftMouseDown, 0.5, 0.5), let move = mouse(.leftMouseDragged, x, y),
                  let up = mouse(.leftMouseUp, x, y),
                  let corner = mouse(.leftMouseDown, x + 20 / area.width, y + 10 / area.height),
                  let resize = mouse(.leftMouseDragged, x + 30 / area.width, y + 31 / area.height) else {
                XCTFail("Could not construct AppKit drag events")
                NSApp.stopModal(withCode: .alertSecondButtonReturn)
                return
            }
            preview.mouseDown(with: down)
            preview.mouseDragged(with: move)
            preview.mouseUp(with: up)
            preview.mouseDown(with: corner)
            preview.mouseDragged(with: resize)
            preview.mouseUp(with: up)
            save.performClick(nil)
        }
        RunLoop.main.add(timer, forMode: .modalPanel)
        defer { timer.invalidate() }
        let mark = try XCTUnwrap(panel.run(pageNumber: 2))
        XCTAssertEqual(mark.widthMM, 50, accuracy: 0.02)
        XCTAssertEqual(try XCTUnwrap(mark.heightMM), 41, accuracy: 0.02)
        XCTAssertEqual(mark.center.x, 0.66 + 5 / area.width, accuracy: 0.001)
        XCTAssertEqual(mark.center.y, 0.54 + 10.5 / area.height, accuracy: 0.001)
        let output = directory.file("sized-copy.pdf")
        try mark.write(original, page: 1, to: output, protecting: [])
        let exported = try OpenedPDF(url: output)
        let stamp = try XCTUnwrap(exported.document.page(at: 1)?.annotations.first)
        XCTAssertEqual(stamp.bounds.height * 2 * 25.4 / 72, 50, accuracy: 0.02)
        XCTAssertEqual(stamp.bounds.width * 2 * 25.4 / 72, 41, accuracy: 0.02)
    }

    func testMarkedCopyRestoresCapturedReadingPositionWhenItsTabIsSelected() throws {
        let directory = try TestDirectory()
        let input = directory.file("source.pdf")
        let other = directory.file("other.pdf")
        let output = directory.file("marked.pdf")
        let bytes = fixture(pages: 3, rotations: true)
        try bytes.write(to: input)
        try fixture(pages: 1).write(to: other)
        let workspace = Workspace()
        _ = try workspace.addTab(OpenedPDF(url: input, protectedPDFTool: try? qpdfTool()))
        openAndWait([other], in: workspace)
        defer { workspace.window.orderOut(nil) }
        workspace.cycleTabs(-1)
        let tab = try XCTUnwrap(workspace.active)
        XCTAssertEqual(tab.opened.url, input)
        tab.setLayout(.singlePage)
        tab.go(to: 2)
        tab.setZoom(3)
        tab.rotate()
        workspace.window.displayIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        let page = try XCTUnwrap(tab.view.currentPage)
        let center = CGPoint(x: tab.view.bounds.midX, y: tab.view.bounds.midY)
        tab.view.placeViewport(on: page, anchor: CGPoint(x: 350, y: 450), at: center)
        let anchor = tab.view.convert(center, to: page)
        XCTAssertEqual(anchor.x, 350, accuracy: 1.5)
        XCTAssertEqual(anchor.y, 450, accuracy: 1.5)
        let canvas = try XCTUnwrap(CGContext(data: nil, width: 40, height: 20, bitsPerComponent: 8,
                                             bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        canvas.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
        canvas.fill(CGRect(x: 0, y: 0, width: 40, height: 20))
        let mark = PDFMark(image: try XCTUnwrap(canvas.makeImage()), label: "Signature", widthMM: 29,
                           opacity: 1, center: CGPoint(x: 0.6, y: 0.4))
        let sourcePage = try XCTUnwrap(tab.opened.documentForAnnotationPreview().page(at: 1))
        try tab.addMark(mark, pageIndex: 1, sourcePage: sourcePage, protecting: [])
        try waitForExport { done in
            try workspace.writeMarkedCopy(of: tab, to: output, completion: done)
            tab.setLayout(.singlePageContinuous)
            tab.fit(.page)
            tab.go(to: 1)
            workspace.cycleTabs(1)
        }
        XCTAssertEqual(workspace.active?.opened.url, other)
        workspace.cycleTabs(1)
        let saved = try XCTUnwrap(workspace.active)
        XCTAssertEqual(saved.opened.url, output)
        XCTAssertEqual(saved.view.displayMode, .singlePage)
        XCTAssertEqual(saved.zoomMode, .fixed)
        XCTAssertEqual(saved.zoomFactor, 3, accuracy: 0.01)
        XCTAssertEqual(saved.pageNumber, 2)
        let savedPage = try XCTUnwrap(saved.view.currentPage)
        XCTAssertEqual(savedPage.rotation, 180)
        let savedCenter = CGPoint(x: saved.view.bounds.midX, y: saved.view.bounds.midY)
        let savedAnchor = saved.view.convert(savedCenter, to: savedPage)
        XCTAssertEqual(savedAnchor.x, anchor.x, accuracy: 1.5)
        XCTAssertEqual(savedAnchor.y, anchor.y, accuracy: 1.5)
        let savedDocument = try XCTUnwrap(PDFDocument(url: output))
        XCTAssertEqual(savedDocument.page(at: 1)?.rotation, 90)
        XCTAssertEqual(savedDocument.page(at: 1)?.annotations.map(\.type), ["Stamp"])
        XCTAssertEqual(try Data(contentsOf: input), bytes)
    }

    func testDraftExportKeepsNewEditsAndProtectsPDFsOpenedDuringSave() throws {
        let directory = try TestDirectory()
        let tool = try qpdfTool()
        let input = directory.file("draft.pdf")
        let other = directory.file("other.pdf")
        let protected = directory.file("protected.pdf")
        let original = fixture(pages: 2)
        let existing = fixture(pages: 1, repeats: 7)
        try original.write(to: input)
        try existing.write(to: other)
        try existing.write(to: protected)
        let workspace = Workspace()
        _ = try workspace.addTab(OpenedPDF(url: input, protectedPDFTool: tool))
        defer { workspace.window.orderOut(nil) }
        let tab = try XCTUnwrap(workspace.active)
        let page = try XCTUnwrap(tab.opened.document.page(at: 0))
        let canvas = try XCTUnwrap(CGContext(data: nil, width: 40, height: 20, bitsPerComponent: 8,
                                             bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        canvas.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
        canvas.fill(CGRect(x: 0, y: 0, width: 40, height: 20))
        let mark = PDFMark(image: try XCTUnwrap(canvas.makeImage()), label: "Signature", widthMM: 29,
                           opacity: 1, center: CGPoint(x: 0.6, y: 0.4))
        try tab.addMark(mark, pageIndex: 0, sourcePage: page, protecting: [])
        let marked = directory.file("marked.pdf")
        try waitForExport { done in
            try workspace.writeMarkedCopy(of: tab, to: marked, completion: done)
            XCTAssertFalse(FileManager.default.fileExists(atPath: marked.path))
            try tab.replaceMark(at: 0, with: mark.positioned(at: CGPoint(x: 0.5, y: 0.4), width: 44), sourcePage: page)
            openAndWait([other], in: workspace)
        }
        XCTAssertEqual(workspace.active?.opened.url, other)
        XCTAssertEqual(tab.savedCopy, marked)
        XCTAssertEqual(tab.marks.first?.placement.mark.widthMM, 44)
        XCTAssertTrue(tab.canUndoMark)
        let markedDocument = try XCTUnwrap(PDFDocument(url: marked))
        let stamp = try XCTUnwrap(markedDocument.page(at: 0)?.annotations.first)
        XCTAssertEqual(stamp.bounds.width * 25.4 / 72, 29, accuracy: 0.01)

        workspace.select(tab)
        let review = try tab.review.get()
        try review.addRemark(kind: .note, text: "First note", rectangle: CGRect(x: 120, y: 400, width: 24, height: 24),
                             on: page, to: tab.view)
        XCTAssertThrowsError(try waitForExport { done in
            try workspace.writeMarkedCopy(of: tab, to: protected, completion: done)
            openAndWait([protected], in: workspace)
        })
        XCTAssertEqual(try Data(contentsOf: protected), existing)
        XCTAssertEqual(tab.savedCopy, marked)
        XCTAssertEqual(review.visibleRemarks.map(\.text), ["First note"])
        XCTAssertEqual(tab.marks.first?.placement.mark.widthMM, 44)

        workspace.select(tab)
        let mixed = directory.file("mixed.pdf")
        try waitForExport { done in
            try workspace.writeMarkedCopy(of: tab, to: mixed, completion: done)
            let remark = try XCTUnwrap(review.visibleRemarks.first)
            try review.editRemark(remark, replacingText: "Newer note", in: tab.view)
        }
        let mixedDocument = try XCTUnwrap(PDFDocument(url: mixed))
        let writtenReview = try ReviewRevisions(document: mixedDocument, requireVerifiedThreads: true)
        XCTAssertEqual(writtenReview.visibleRemarks.map(\.text), ["First note"])
        XCTAssertEqual(review.visibleRemarks.map(\.text), ["Newer note"])
        XCTAssertEqual(tab.marks.first?.placement.mark.widthMM, 44)
        XCTAssertTrue(tab.hasReviewDraft)
        XCTAssertEqual(try Data(contentsOf: input), original)
    }

    func testDraftMarksStayWithTheirTabAndExportTogether() throws {
        _ = NSApplication.shared
        let directory = try TestDirectory()
        let input = directory.file("source.pdf")
        let other = directory.file("other.pdf")
        let bytes = fixture(pages: 2, rotations: true)
        try bytes.write(to: input)
        try bytes.write(to: other)
        let workspace = Workspace()
        openAndWait([input, other], in: workspace)
        defer { workspace.window.orderOut(nil) }
        let tab = try XCTUnwrap(workspace.tabs.first)
        let otherTab = try XCTUnwrap(workspace.active)
        workspace.select(tab)
        let source = try tab.opened.documentForEditing()
        let canvas = try XCTUnwrap(CGContext(data: nil, width: 40, height: 20, bitsPerComponent: 8,
                                             bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        canvas.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
        canvas.fill(CGRect(x: 0, y: 0, width: 40, height: 20))
        let image = try XCTUnwrap(canvas.makeImage())
        let page = try XCTUnwrap(source.page(at: 0))
        let panel = MarkPlacementPanel(image: image, page: page)
        func views(in view: NSView) -> [NSView] {
            [view] + view.subviews.flatMap(views(in:))
        }
        let timer = Timer(timeInterval: 0.3, repeats: false) { _ in
            guard let root = NSApp.modalWindow?.contentView,
                  let button = views(in: root).compactMap({ $0 as? NSButton })
                    .first(where: { $0.title == "Add to Draft" }) else {
                XCTFail("Expected Add to Draft in native placement panel")
                NSApp.stopModal(withCode: .alertSecondButtonReturn)
                return
            }
            button.performClick(nil)
        }
        RunLoop.main.add(timer, forMode: .modalPanel)
        defer { timer.invalidate() }
        XCTAssertNil(panel.run(pageNumber: 1, addToDraft: {
            try tab.addMark($0, pageIndex: 0, sourcePage: page, protecting: [])
        }))
        let mark = PDFMark(image: image, label: "Stamp", widthMM: 29, opacity: 1,
                           center: CGPoint(x: 0.6, y: 0.4))
        try tab.addMark(mark, pageIndex: 1, sourcePage: try XCTUnwrap(source.page(at: 1)), protecting: [])
        try tab.addMark(mark, pageIndex: 0, sourcePage: page, protecting: [])
        XCTAssertEqual(tab.marks.count, 3)
        XCTAssertTrue(tab.opened.document.page(at: 0)?.annotations.isEmpty == true)
        let livePage = try XCTUnwrap(tab.opened.document.page(at: 1))
        tab.go(to: 2)
        workspace.window.displayIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        let overlay = try XCTUnwrap(tab.view.pdfView(tab.view, overlayViewFor: livePage))
        XCTAssertNotNil(overlay.superview)
        let frame = overlay.bounds
        let pixels = try XCTUnwrap(overlay.bitmapImageRepForCachingDisplay(in: frame))
        overlay.cacheDisplay(in: frame, to: pixels)
        let draft = tab.marks[1]
        let center = tab.view.convert(CGPoint(x: draft.bounds.midX, y: draft.bounds.midY), from: livePage)
        let local = overlay.convert(center, from: tab.view)
        let x = Int((local.x - frame.minX) / frame.width * Double(pixels.pixelsWide))
        let y = Int((frame.maxY - local.y) / frame.height * Double(pixels.pixelsHigh))
        let ink = try XCTUnwrap(pixels.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB))
        XCTAssertGreaterThan(ink.blueComponent - max(ink.redComponent, ink.greenComponent), 0.65)

        workspace.select(otherTab)
        workspace.undoMark()
        XCTAssertEqual(tab.marks.count, 3)
        XCTAssertTrue(otherTab.marks.isEmpty)
        workspace.select(tab)
        workspace.removeLastMark()
        XCTAssertEqual(tab.marks.count, 2)
        workspace.undoMark()
        XCTAssertEqual(tab.marks.count, 3)
        workspace.redoMark()
        XCTAssertEqual(tab.marks.count, 2)
        workspace.undoMark()
        XCTAssertEqual(tab.marks.count, 3)

        let deadline = Date().addingTimeInterval(10)
        let editTimer = Timer(timeInterval: 0.05, repeats: true) { timer in
            if Date() > deadline {
                XCTFail("Expected draft selector and editing panel")
                timer.invalidate()
                NSApp.stopModal(withCode: .alertSecondButtonReturn)
                return
            }
            guard let root = NSApp.modalWindow?.contentView else { return }
            let controls = views(in: root)
            let buttons = controls.compactMap { $0 as? NSButton }
            if let choose = buttons.first(where: { $0.title == "Edit Mark…" }),
               let picker = controls.compactMap({ $0 as? NSPopUpButton })
                .first(where: { $0.accessibilityLabel() == "Draft mark" }) {
                picker.selectItem(at: 1)
                choose.performClick(nil)
            } else if let apply = buttons.first(where: { $0.title == "Apply Changes" }) {
                let fields = controls.compactMap { $0 as? NSTextField }
                fields.first { $0.accessibilityLabel() == "Width (mm)" }?.stringValue = "44"
                fields.first { $0.accessibilityLabel() == "Center from left (%)" }?.stringValue = "75"
                fields.first { $0.accessibilityLabel() == "Opacity (%)" }?.stringValue = "63"
                timer.invalidate()
                apply.performClick(nil)
            }
        }
        RunLoop.main.add(editTimer, forMode: .modalPanel)
        defer { editTimer.invalidate() }
        workspace.editDraftMarks()
        XCTAssertEqual(tab.marks[1].placement.mark.widthMM, 44)
        XCTAssertEqual(tab.marks[1].placement.mark.center.x, 0.75)
        XCTAssertEqual(tab.marks[1].placement.mark.opacity, 0.63)
        XCTAssertEqual(tab.marks[2].placement.mark.widthMM, 29)
        workspace.undoMark()
        XCTAssertEqual(tab.marks[1].placement.mark.widthMM, 29)
        workspace.redoMark()
        XCTAssertEqual(tab.marks[1].placement.mark.widthMM, 44)

        XCTAssertThrowsError(try waitForMarkedCopy(in: workspace, of: tab, to: input))
        XCTAssertEqual(tab.marks.count, 3)
        let output = directory.file("marked.pdf")
        try waitForMarkedCopy(in: workspace, of: tab, to: output)
        XCTAssertTrue(tab.marks.isEmpty)
        XCTAssertFalse(tab.canUndoMark)
        XCTAssertTrue(tab.opened.document.page(at: 0)?.annotations.isEmpty == true)
        let exported = try OpenedPDF(url: output)
        for index in 0..<2 {
            let exportedPage = try XCTUnwrap(exported.document.page(at: index))
            XCTAssertEqual(exportedPage.annotations.count, index == 0 ? 2 : 1)
            XCTAssertTrue(exportedPage.annotations.allSatisfy { $0.hasAppearanceStream && $0.shouldPrint })
            XCTAssertEqual(exportedPage.string, source.page(at: index)?.string)
        }
        let updatedStamp = try XCTUnwrap(exported.document.page(at: 1)?.annotations.first)
        XCTAssertEqual(updatedStamp.bounds.height * 25.4 / 72, 44, accuracy: 0.01)
        XCTAssertEqual(try Data(contentsOf: input), bytes)
        XCTAssertEqual(try Data(contentsOf: other), bytes)
    }

    func testReaderDragsAndResizesDraftMarkAndGroupsEachGestureForUndo() throws {
        _ = NSApplication.shared
        let directory = try TestDirectory()
        let input = directory.file("source.pdf")
        try fixture(pages: 2, rotations: true, userUnit: 2).write(to: input)
        let workspace = Workspace()
        openAndWait([input], in: workspace)
        defer { workspace.window.orderOut(nil) }
        let tab = try XCTUnwrap(workspace.active)
        tab.fit(.page)
        tab.go(to: 2)
        let source = try tab.opened.documentForEditing()
        let page = try XCTUnwrap(source.page(at: 1))
        let live = try XCTUnwrap(tab.opened.document.page(at: 1))
        let context = try XCTUnwrap(CGContext(data: nil, width: 40, height: 20, bitsPerComponent: 8,
                                              bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let stamp = PDFMark(image: try XCTUnwrap(context.makeImage()), label: "Stamp", widthMM: 29,
                            heightMM: 22, opacity: 1, center: CGPoint(x: 0.6, y: 0.4))
        try tab.addMark(stamp, pageIndex: 1, sourcePage: page, protecting: [])
        tab.rotate()
        workspace.window.displayIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        let overlay = try XCTUnwrap(tab.view.pdfView(tab.view, overlayViewFor: live))
        XCTAssertNotNil(overlay.superview)
        let content = try XCTUnwrap(workspace.window.contentView)

        func mouse(_ type: NSEvent.EventType, at point: CGPoint) throws -> NSEvent {
            let location = tab.view.convert(tab.view.convert(point, from: live), to: nil)
            return try XCTUnwrap(NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
                                                    timestamp: 0, windowNumber: workspace.window.windowNumber,
                                                    context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }
        func drag(from start: CGPoint, to end: CGPoint) throws {
            let down = try mouse(.leftMouseDown, at: start)
            let point = content.superview?.convert(down.locationInWindow, from: nil) ?? down.locationInWindow
            XCTAssertTrue(content.hitTest(point) === overlay)
            workspace.window.sendEvent(down)
            try workspace.window.sendEvent(mouse(.leftMouseDragged, at: end))
            try workspace.window.sendEvent(mouse(.leftMouseUp, at: end))
        }
        let original = tab.marks[0]
        let crop = page.bounds(for: .cropBox)
        let start = CGPoint(x: original.bounds.midX, y: original.bounds.midY)
        try drag(from: start, to: CGPoint(x: start.x - crop.width * 0.06, y: start.y + crop.height * 0.08))
        let moved = tab.marks[0]
        XCTAssertEqual(tab.view.selectedDraft, moved.id)
        XCTAssertEqual(moved.placement.mark.center.x, 0.68, accuracy: 0.002)
        XCTAssertEqual(moved.placement.mark.center.y, 0.46, accuracy: 0.002)
        XCTAssertEqual(moved.placement.mark.widthMM, 29)

        let handle = CGPoint(x: moved.bounds.minX, y: moved.bounds.maxY)
        let pointsPerMillimetre = 72 / (2 * 25.4)
        try drag(from: handle, to: CGPoint(x: handle.x - 8 * pointsPerMillimetre,
                                         y: handle.y + 10 * pointsPerMillimetre))
        XCTAssertEqual(tab.marks[0].placement.mark.widthMM, 39, accuracy: 0.1)
        XCTAssertEqual(try XCTUnwrap(tab.marks[0].placement.mark.heightMM), 30, accuracy: 0.1)
        workspace.undoMark()
        XCTAssertEqual(try XCTUnwrap(tab.marks.first).bounds, moved.bounds)
        workspace.undoMark()
        XCTAssertEqual(try XCTUnwrap(tab.marks.first).bounds, original.bounds)
        workspace.redoMark()
        workspace.redoMark()
        let resized = try XCTUnwrap(tab.marks.first)
        XCTAssertEqual(resized.placement.mark.widthMM, 39, accuracy: 0.1)
        func key(_ character: String, _ code: UInt16) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                           timestamp: 0, windowNumber: workspace.window.windowNumber,
                                           context: nil, characters: character, charactersIgnoringModifiers: character,
                                           isARepeat: false, keyCode: code))
        }
        let selected = CGPoint(x: resized.bounds.midX, y: resized.bounds.midY)
        let displaced = CGPoint(x: selected.x - 20, y: selected.y + 20)
        try workspace.window.sendEvent(mouse(.leftMouseDown, at: selected))
        try workspace.window.sendEvent(mouse(.leftMouseDragged, at: displaced))
        try workspace.window.sendEvent(key("\u{001b}", 53))
        try workspace.window.sendEvent(mouse(.leftMouseUp, at: displaced))
        XCTAssertEqual(tab.marks.first?.bounds, resized.bounds)
        XCTAssertEqual(tab.view.selectedDraft, resized.id)
        try drag(from: selected, to: selected)
        try tab.view.keyDown(with: key("\u{007f}", 51))
        XCTAssertTrue(tab.marks.isEmpty)
        workspace.undoMark()
        XCTAssertEqual(tab.marks.first?.bounds, resized.bounds)
        let output = directory.file("moved.pdf")
        try waitForMarkedCopy(in: workspace, of: tab, to: output)
        let reopened = try OpenedPDF(url: output)
        let annotation = try XCTUnwrap(reopened.document.page(at: 1)?.annotations.first)
        XCTAssertEqual(annotation.bounds.height * 2 * 25.4 / 72, 39, accuracy: 0.1)
        XCTAssertEqual(annotation.bounds.width * 2 * 25.4 / 72, 30, accuracy: 0.1)
    }

    func testInlineMarkControlsApplyUndoResetAndRecoverCustomAspectRatio() throws {
        _ = NSApplication.shared
        let directory = try TestDirectory()
        let path = directory.file("source.pdf")
        let other = directory.file("other.pdf")
        let bytes = fixture(pages: 2, rotations: true, userUnit: 2)
        try bytes.write(to: path)
        try fixture(pages: 1).write(to: other)

        let recovery = try DraftRecovery(root: directory.file("recovery"))
        let workspace = Workspace()
        workspace.draftRecovery = recovery
        openAndWait([path, other], in: workspace)
        defer { workspace.window.orderOut(nil) }
        workspace.window.setContentSize(workspace.window.contentMinSize)
        let tab = try XCTUnwrap(workspace.tabs.first)
        let otherTab = try XCTUnwrap(workspace.tabs.last)
        workspace.select(tab)
        let document = try tab.opened.documentForAnnotationPreview()
        let sourcePage = try XCTUnwrap(document.page(at: 1))
        let canvas = try XCTUnwrap(CGContext(data: nil, width: 40, height: 20, bitsPerComponent: 8,
                                             bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let stamp = PDFMark(image: try XCTUnwrap(canvas.makeImage()), label: "Stamp", widthMM: 30,
                            heightMM: 20, opacity: 1, center: CGPoint(x: 0.6, y: 0.4))
        try tab.addMark(stamp, pageIndex: 1, sourcePage: sourcePage, protecting: [])
        let id = try XCTUnwrap(tab.marks.first?.id)
        tab.view.selectDraft(id)

        func views(in view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views(in:)) }
        let root = try XCTUnwrap(workspace.window.contentView)
        root.layoutSubtreeIfNeeded()
        let bar = try XCTUnwrap(views(in: root).compactMap { $0 as? MarkEditBar }.first)
        func field(_ label: String) throws -> NSTextField {
            try XCTUnwrap(views(in: bar).compactMap { $0 as? NSTextField }.first { $0.accessibilityLabel() == label })
        }
        func button(_ title: String) throws -> NSButton {
            try XCTUnwrap(views(in: bar).compactMap { $0 as? NSButton }.first { $0.title == title })
        }
        let width = try field("Draft mark width in millimetres")
        let height = try field("Draft mark height in millimetres")
        let opacity = try field("Draft mark opacity percentage")
        let apply = try button("Apply")
        let undo = try button("Undo")
        let redo = try button("Redo")
        XCTAssertFalse(bar.isHidden)
        let redoFrame = bar.convert(redo.bounds, from: redo)
        XCTAssertTrue(bar.bounds.contains(redoFrame), "Mark controls \(bar.bounds), Redo \(redoFrame)")

        width.stringValue = "48"
        height.stringValue = "12"
        opacity.stringValue = "0"
        apply.performClick(nil)
        XCTAssertEqual(tab.marks.first?.placement.mark.sizeMM, CGSize(width: 48, height: 12))
        XCTAssertEqual(tab.marks.first?.placement.mark.opacity, 0)
        undo.performClick(nil)
        XCTAssertEqual(tab.marks.first?.placement.mark.sizeMM, stamp.sizeMM)
        redo.performClick(nil)
        XCTAssertEqual(tab.marks.first?.placement.mark.sizeMM, CGSize(width: 48, height: 12))

        try button("Lock Ratio").performClick(nil)
        height.stringValue = "16"
        height.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: height))
        XCTAssertEqual(width.doubleValue, 64)
        XCTAssertTrue(workspace.window.makeFirstResponder(opacity))
        let fieldEditor = try XCTUnwrap(opacity.currentEditor())
        fieldEditor.string = "60"
        let enter = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: workspace.window.windowNumber, context: nil,
            characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
        workspace.window.sendEvent(enter)
        XCTAssertEqual(tab.marks.first?.placement.mark.opacity, 0.6)
        XCTAssertEqual(tab.marks.first?.placement.mark.sizeMM, CGSize(width: 64, height: 16))
        XCTAssertTrue(tab.marks.first?.placement.mark.isAspectLocked == true)
        try button("Reset Size").performClick(nil)
        XCTAssertEqual(tab.marks.first?.placement.mark.sizeMM, stamp.sizeMM)
        XCTAssertEqual(tab.marks.first?.placement.mark.opacity, 0.6)
        undo.performClick(nil)
        XCTAssertEqual(tab.marks.first?.placement.mark.sizeMM, CGSize(width: 64, height: 16))

        width.stringValue = "9999"
        apply.performClick(nil)
        XCTAssertEqual(tab.marks.first?.placement.mark.sizeMM, CGSize(width: 64, height: 16))
        width.stringValue = "48"
        height.stringValue = "301"
        apply.performClick(nil)
        XCTAssertEqual(tab.marks.first?.placement.mark.sizeMM, CGSize(width: 64, height: 16))
        workspace.select(otherTab)
        XCTAssertTrue(bar.isHidden)
        workspace.select(tab)
        XCTAssertEqual(width.doubleValue, 64)
        try button("Remove").performClick(nil)
        XCTAssertTrue(tab.marks.isEmpty)
        undo.performClick(nil)
        XCTAssertEqual(tab.marks.first?.id, id)
        let deadline = Date().addingTimeInterval(6)
        while try recovery.entries().isEmpty, Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        let recovered = try XCTUnwrap(recovery.load(tab.recoveryID).1.first?.0.mark)
        XCTAssertEqual(recovered.defaultSizeMM, stamp.sizeMM)
        XCTAssertEqual(recovered.sizeMM, CGSize(width: 64, height: 16))
        XCTAssertTrue(recovered.isAspectLocked)

        let output = directory.file("resized.pdf")
        try waitForMarkedCopy(in: workspace, of: tab, to: output)
        let exported = try OpenedPDF(url: output)
        let annotation = try XCTUnwrap(exported.document.page(at: 1)?.annotations.first)
        XCTAssertEqual(annotation.bounds.width, 16 * 72 / 25.4 / 2, accuracy: 0.01)
        XCTAssertEqual(annotation.bounds.height, 64 * 72 / 25.4 / 2, accuracy: 0.01)
        XCTAssertEqual(try Data(contentsOf: path), bytes)
    }

    func testDraftRecoveryReportsPerTabAndRetriesAfterStorageReturns() throws {
        _ = NSApplication.shared
        let directory = try TestDirectory()
        let storage = directory.file("recovery")
        let moved = directory.file("temporarily-away")
        let recovery = try DraftRecovery(root: storage)
        let first = directory.file("mark.pdf")
        let second = directory.file("review.pdf")
        let bytes = fixture(pages: 1)
        try bytes.write(to: first)
        try bytes.write(to: second)
        let workspace = Workspace()
        workspace.draftRecovery = recovery
        openAndWait([first, second], in: workspace)
        defer { workspace.window.orderOut(nil) }
        let markTab = try XCTUnwrap(workspace.tabs.first)
        let reviewTab = try XCTUnwrap(workspace.tabs.last)
        workspace.select(markTab)
        let defaults = UserDefaults.standard
        let preference = "AutomaticallyBackUpDraftMarks"
        let previous = defaults.object(forKey: preference)
        defer { defaults.set(previous, forKey: preference) }

        func views(in view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views(in:)) }
        func waitForStatus(_ status: NSTextField, _ expected: String, timeout: TimeInterval = 9) {
            let deadline = Date().addingTimeInterval(timeout)
            while status.stringValue != expected, Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            }
            XCTAssertEqual(status.stringValue, expected)
        }

        let canvas = try XCTUnwrap(CGContext(data: nil, width: 40, height: 20, bitsPerComponent: 8,
                                             bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let stamp = PDFMark(image: try XCTUnwrap(canvas.makeImage()), label: "Stamp", widthMM: 29,
                            opacity: 1, center: CGPoint(x: 0.6, y: 0.4))
        let source = try markTab.opened.documentForAnnotationPreview()
        let sourcePage = try XCTUnwrap(source.page(at: 0))
        let files = FileManager.default
        try files.moveItem(at: storage, to: moved)
        let replacementStore = directory.file("replacement-store")
        try files.createDirectory(at: replacementStore, withIntermediateDirectories: false)
        try files.createSymbolicLink(at: storage, withDestinationURL: replacementStore)
        try markTab.addMark(stamp, pageIndex: 0, sourcePage: sourcePage, protecting: [])
        let content = try XCTUnwrap(workspace.window.contentView)
        let status = try XCTUnwrap(views(in: content).compactMap { $0 as? NSTextField }
            .first { $0.accessibilityLabel() == "Draft recovery status" })
        XCTAssertEqual(status.stringValue, "Recovery pending")
        waitForStatus(status, "Recovery retrying")
        XCTAssertNotNil(status.toolTip)
        XCTAssertTrue(try files.contentsOfDirectory(atPath: replacementStore.path).isEmpty)
        try files.removeItem(at: storage)
        try files.moveItem(at: moved, to: storage)

        workspace.select(reviewTab)
        XCTAssertTrue(status.isHiddenOrHasHiddenAncestor)
        let review = try reviewTab.review.get()
        let page = try XCTUnwrap(reviewTab.opened.document.page(at: 0))
        try review.addRemark(kind: .note, text: "Other tab", rectangle: CGRect(x: 65, y: 350, width: 24, height: 24),
                             on: page, to: reviewTab.view)
        XCTAssertEqual(status.stringValue, "Recovery pending")
        waitForStatus(status, "Recovery saved", timeout: 4)
        XCTAssertNil(status.toolTip)
        XCTAssertNotNil(try recovery.load(reviewTab.recoveryID).2)

        workspace.select(markTab)
        XCTAssertEqual(status.stringValue, "Recovery retrying")
        waitForStatus(status, "Recovery saved")
        XCTAssertEqual(try recovery.load(markTab.recoveryID).1.count, 1)
        XCTAssertNil(status.toolTip)
        workspace.toggleDraftRecovery()
        XCTAssertEqual(status.stringValue, "Recovery off")
        let recover = NSMenuItem(title: "Recover Draft…", action: #selector(Workspace.recoverDraft), keyEquivalent: "")
        XCTAssertFalse(workspace.validateMenuItem(recover))
        try markTab.addMark(stamp, pageIndex: 0, sourcePage: sourcePage, protecting: [])
        XCTAssertEqual(status.stringValue, "Recovery off")
        XCTAssertEqual(try recovery.load(markTab.recoveryID).1.count, 1)
        workspace.toggleDraftRecovery()
        XCTAssertTrue(workspace.validateMenuItem(recover))
        XCTAssertEqual(status.stringValue, "Recovery pending")
        waitForStatus(status, "Recovery saved", timeout: 4)
        XCTAssertEqual(try recovery.load(markTab.recoveryID).1.count, 2)
        XCTAssertEqual(try Data(contentsOf: first), bytes)
        XCTAssertEqual(try Data(contentsOf: second), bytes)
    }

    func testDraftRecoveryReopensCapturedPDFWhenOriginalChanges() throws {
        _ = NSApplication.shared
        let directory = try TestDirectory()
        let storage = directory.file("Recovery")
        let original = directory.file("original.pdf")
        let bytes = fixture(pages: 2, rotations: true)
        try bytes.write(to: original)
        let id: UUID
        do {
            let recovery = try DraftRecovery(root: storage)
            XCTAssertThrowsError(try DraftRecovery(root: storage))
            let workspace = Workspace()
            workspace.draftRecovery = recovery
            openAndWait([original], in: workspace)
            defer { workspace.window.orderOut(nil) }
            let tab = try XCTUnwrap(workspace.active)
            id = tab.recoveryID
            let source = try tab.opened.documentForEditing()
            let canvas = try XCTUnwrap(CGContext(data: nil, width: 40, height: 20, bitsPerComponent: 8,
                                                 bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                                 bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            canvas.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
            canvas.fill(CGRect(x: 0, y: 0, width: 40, height: 20))
            let mark = PDFMark(image: try XCTUnwrap(canvas.makeImage()), label: "Stamp", widthMM: 29,
                               heightMM: 24, opacity: 0.7, center: CGPoint(x: 0.65, y: 0.4))
            try tab.addMark(mark, pageIndex: 1, sourcePage: try XCTUnwrap(source.page(at: 1)), protecting: [])
            let deadline = Date().addingTimeInterval(8)
            while try recovery.entries().isEmpty, Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            }
            XCTAssertEqual(try recovery.entries().map(\.id), [id])
            XCTAssertEqual(try recovery.entries().first?.name, "original.pdf")
            workspace.draftRecovery = nil
        }
        let replacement = fixture(pages: 1)
        try replacement.write(to: original, options: .atomic)

        let workspace = Workspace()
        let recovery = try DraftRecovery(root: storage)
        workspace.draftRecovery = recovery
        workspace.show()
        defer { workspace.window.orderOut(nil) }
        func views(in view: NSView) -> [NSView] {
            [view] + view.subviews.flatMap(views(in:))
        }
        let timer = Timer(timeInterval: 0.3, repeats: false) { _ in
            guard let root = NSApp.modalWindow?.contentView,
                  let button = views(in: root).compactMap({ $0 as? NSButton })
                    .first(where: { $0.title == "Recover" }) else {
                XCTFail("Expected the recovery picker")
                NSApp.stopModal(withCode: .alertSecondButtonReturn)
                return
            }
            button.performClick(nil)
        }
        RunLoop.main.add(timer, forMode: .modalPanel)
        defer { timer.invalidate() }
        workspace.recoverDraft()
        try ReaderUISmoke.wait("saved PDF draft") { !workspace.recoveryWorkInProgress }
        let tab = try XCTUnwrap(workspace.active)
        XCTAssertEqual(tab.recoveryID, id)
        XCTAssertEqual(tab.opened.snapshot, bytes)
        XCTAssertEqual(tab.opened.document.pageCount, 2)
        XCTAssertFalse(tab.canUndoMark)
        let mark = try XCTUnwrap(tab.marks.first?.placement.mark)
        XCTAssertEqual(mark.heightMM, 24)
        XCTAssertEqual(mark.center.x, 0.65)
        try ReaderPasswordSmoke.driveRecovery([("Recover PDF Draft", { dialog in
            XCTAssertTrue(dialog.hasText("There are no saved drafts to reopen."))
            XCTAssertFalse(dialog.views.compactMap { $0 as? NSPopUpButton }
                .contains { $0.accessibilityLabel() == "Saved PDF draft" })
            return dialog.click("OK")
        })], in: workspace, run: workspace.recoverDraft)
        XCTAssertTrue(workspace.active === tab)
        XCTAssertThrowsError(try waitForMarkedCopy(in: workspace, of: tab, to: original))
        XCTAssertEqual(try recovery.entries().map(\.id), [id])
        let output = directory.file("recovered-export.pdf")
        try waitForMarkedCopy(in: workspace, of: tab, to: output)
        XCTAssertTrue(try recovery.entries().isEmpty)
        XCTAssertEqual(try Data(contentsOf: original), replacement)
        let exported = try OpenedPDF(url: output)
        XCTAssertEqual(exported.document.pageCount, 2)
        XCTAssertTrue(exported.document.page(at: 1)?.annotations.first?.hasAppearanceStream == true)
    }

    func testClosingTabDoesNotWaitForRecoveryWorker() throws {
        let directory = try TestDirectory()
        let source = directory.file("closing.pdf")
        let otherSource = directory.file("reader.pdf")
        let bytes = fixture(pages: 3)
        try bytes.write(to: source)
        try bytes.write(to: otherSource)
        let workspace = Workspace()
        openAndWait([source, otherSource], in: workspace)
        defer { workspace.window.orderOut(nil) }
        let closing = try XCTUnwrap(workspace.tabs.first)
        let reader = try XCTUnwrap(workspace.active)
        let page = try XCTUnwrap(closing.opened.document.page(at: 0))
        let review = try closing.review.get()
        try review.addRemark(kind: .note, text: "Queued recovery cleanup",
                             rectangle: CGRect(x: 80, y: 80, width: 20, height: 20), on: page, to: closing.view)
        let checkpoint = try XCTUnwrap(review.checkpoint())
        try review.retireDraft(in: closing.view)
        let queue = DispatchQueue(label: "dpdf-recovery-test")
        let storage = directory.file("Recovery")
        let recovery = try DraftRecovery(root: storage, worker: queue)
        try recovery.write(id: closing.recoveryID, url: source, snapshot: bytes,
                           source: closing.opened.source, marks: [], review: checkpoint)
        let archive = storage.appendingPathComponent(closing.recoveryID.uuidString + ".draft")
        workspace.draftRecovery = recovery

        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let workerFinished = DispatchSemaphore(value: 0)
        queue.async {
            entered.signal()
            _ = release.wait(timeout: .now() + 3)
            workerFinished.signal()
        }
        defer { release.signal() }
        XCTAssertEqual(entered.wait(timeout: .now() + 1), .success)
        workspace.close(closing)
        XCTAssertEqual(workerFinished.wait(timeout: .now()), .timedOut, "Closing waited for recovery storage.")
        XCTAssertTrue(FileManager.default.fileExists(atPath: archive.path))
        XCTAssertEqual(workspace.tabs.count, 1)
        XCTAssertTrue(workspace.active === reader)
        workspace.nextPage()
        XCTAssertEqual(reader.pageNumber, 2)
        release.signal()
        XCTAssertTrue(try recovery.entries().isEmpty)
        XCTAssertEqual(try Data(contentsOf: source), bytes)
        XCTAssertEqual(try Data(contentsOf: otherSource), bytes)
    }

    func testRecoveryActionsKeepReaderAvailableWhileStorageIsBusy() throws {
        let directory = try TestDirectory()
        let source = directory.file("saved draft.pdf")
        let displayed = directory.file("active reader.pdf")
        let bytes = fixture(pages: 3)
        try bytes.write(to: source)
        try bytes.write(to: displayed)
        let queue = DispatchQueue(label: "dpdf-recovery-actions-test")
        let storage = directory.file("Recovery")
        let recovery = try DraftRecovery(root: storage, worker: queue)
        let workspace = Workspace()
        workspace.draftRecovery = recovery
        let saved = try workspace.addTab(OpenedPDF(url: source))
        let page = try XCTUnwrap(saved.opened.document.page(at: 0))
        let review = try saved.review.get()
        try review.addRemark(kind: .note, text: "Restore from the saved copy",
                             rectangle: CGRect(x: 80, y: 80, width: 20, height: 20), on: page, to: saved.view)
        let checkpoint = try XCTUnwrap(review.checkpoint())
        try review.retireDraft(in: saved.view)
        workspace.close(saved)
        recovery.finishQueuedOperations()
        try recovery.write(id: saved.recoveryID, url: source, snapshot: bytes,
                           source: saved.opened.source, marks: [], review: checkpoint)
        let archive = storage.appendingPathComponent(saved.recoveryID.uuidString + ".draft")
        let reader = try workspace.addTab(OpenedPDF(url: displayed))
        workspace.show()
        defer { workspace.window.orderOut(nil) }

        let restore = NSMenuItem(title: "Recover Draft…", action: #selector(Workspace.recoverDraft), keyEquivalent: "")
        let cancel = NSMenuItem(title: "Cancel Draft Recovery", action: #selector(Workspace.cancelDraftRecovery), keyEquivalent: "")
        let delete = NSMenuItem(title: "Delete Recovery Drafts…", action: #selector(Workspace.deleteRecoveryDrafts),
                                 keyEquivalent: "")
        func whileWorkerIsBusy(_ action: () throws -> Void) throws {
            let entered = DispatchSemaphore(value: 0)
            let release = DispatchSemaphore(value: 0)
            let finished = DispatchSemaphore(value: 0)
            queue.async {
                entered.signal()
                _ = release.wait(timeout: .now() + 3)
                finished.signal()
            }
            defer { release.signal() }
            XCTAssertEqual(entered.wait(timeout: .now() + 1), .success)
            try action()
            XCTAssertEqual(finished.wait(timeout: .now()), .timedOut, "The command waited for recovery storage.")
            XCTAssertTrue(workspace.recoveryWorkInProgress)
            XCTAssertFalse(workspace.validateMenuItem(restore))
            XCTAssertFalse(workspace.validateMenuItem(delete))
            XCTAssertTrue(FileManager.default.fileExists(atPath: archive.path))
        }

        try whileWorkerIsBusy {
            workspace.recoverDraft()
            guard workspace.recoveryWorkInProgress else { return }
            XCTAssertTrue(workspace.validateMenuItem(cancel))
            workspace.nextPage()
            XCTAssertEqual(reader.pageNumber, 2)
            workspace.cancelDraftRecovery()
            XCTAssertFalse(workspace.validateMenuItem(cancel))
        }
        try ReaderUISmoke.wait("cancelled draft lookup") { !workspace.recoveryWorkInProgress }
        XCTAssertTrue(workspace.active === reader)
        XCTAssertEqual(try recovery.entries().map(\.id), [saved.recoveryID])
        try ReaderPasswordSmoke.driveRecovery([("Recover PDF Draft", { $0.click("Recover") })], in: workspace) {
            try whileWorkerIsBusy { workspace.recoverDraft() }
        }
        let restored = try XCTUnwrap(workspace.active)
        XCTAssertEqual(restored.recoveryID, saved.recoveryID)
        XCTAssertEqual(try restored.review.get().visibleRemarks.map(\.text), ["Restore from the saved copy"])

        try ReaderPasswordSmoke.driveRecovery([("Delete all recovery drafts?", { $0.click("Delete Recovery Drafts") })],
                                               in: workspace) {
            try whileWorkerIsBusy {
                workspace.deleteRecoveryDrafts()
                guard workspace.recoveryWorkInProgress else { return }
                XCTAssertFalse(workspace.validateMenuItem(cancel))
                workspace.select(reader)
                workspace.nextPage()
                XCTAssertEqual(reader.pageNumber, 3)
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: archive.path))
        XCTAssertTrue(workspace.active === reader)
        XCTAssertEqual(try restored.review.get().visibleRemarks.map(\.text), ["Restore from the saved copy"])
        XCTAssertEqual(try Data(contentsOf: source), bytes)
        XCTAssertEqual(try Data(contentsOf: displayed), bytes)
    }

    func testRecoveryPrivacyDeletesCheckpointsAndKeepsOpenDraft() throws {
        _ = NSApplication.shared
        let directory = try TestDirectory()
        let storage = directory.file("Recovery")
        try FileManager.default.createDirectory(at: storage, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let partial = storage.appendingPathComponent(".dpdf-ABC123")
        try Data("interrupted write".utf8).write(to: partial)
        let staged = storage.appendingPathComponent(".dpdf-" + UUID().uuidString)
        try Data("interrupted atomic write".utf8).write(to: staged)
        let recovery = try DraftRecovery(root: storage)
        XCTAssertFalse(FileManager.default.fileExists(atPath: partial.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: staged.path))
        let corrupt = storage.appendingPathComponent(UUID().uuidString).appendingPathExtension("draft")
        try Data("incomplete checkpoint".utf8).write(to: corrupt)
        let unrelated = storage.appendingPathComponent("keep.txt")
        try Data("unrelated".utf8).write(to: unrelated)

        let input = try makeSharedPDF(in: directory, pages: 1)
        let bytes = try Data(contentsOf: input)
        let workspace = Workspace()
        workspace.draftRecovery = recovery
        openAndWait([input], in: workspace)
        defer { workspace.window.orderOut(nil) }
        let tab = try XCTUnwrap(workspace.active)
        let source = try tab.opened.documentForEditing()
        let page = try XCTUnwrap(source.page(at: 0))
        let context = try XCTUnwrap(CGContext(data: nil, width: 40, height: 20, bitsPerComponent: 8,
                                              bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let mark = PDFMark(image: try XCTUnwrap(context.makeImage()), label: "Stamp", widthMM: 29,
                           opacity: 1, center: CGPoint(x: 0.5, y: 0.5))
        try tab.addMark(mark, pageIndex: 0, sourcePage: page, protecting: [])
        let deadline = Date().addingTimeInterval(8)
        while try recovery.entries().isEmpty, Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        XCTAssertEqual(try recovery.entries().map(\.id), [tab.recoveryID])
        try tab.addMark(mark, pageIndex: 0, sourcePage: page, protecting: [])
        let files = FileManager.default
        let movedStore = directory.file("Original Recovery")
        let replacement = directory.file("Replacement Recovery")
        try files.createDirectory(at: replacement, withIntermediateDirectories: false)
        let checkpointName = tab.recoveryID.uuidString + ".draft"
        let unrelatedBytes = Data("Do not remove from the replacement directory".utf8)
        let replacementFile = replacement.appendingPathComponent(checkpointName)
        try unrelatedBytes.write(to: replacementFile)
        let originalCheckpoint = try Data(contentsOf: storage.appendingPathComponent(checkpointName))
        try files.moveItem(at: storage, to: movedStore)

        for redirected in [false, true] {
            if redirected {
                try files.createSymbolicLink(at: storage, withDestinationURL: replacement)
            } else {
                try unrelatedBytes.write(to: storage)
            }
            try ReaderPasswordSmoke.driveRecovery([
                ("Delete all recovery drafts?", { $0.click("Delete Recovery Drafts") }),
                ("Could not delete recovery drafts", { dialog in
                    XCTAssertTrue(dialog.hasText(DraftRecoveryError.unavailable.localizedDescription))
                    return dialog.click("OK")
                }),
            ], in: workspace, run: workspace.deleteRecoveryDrafts)
            XCTAssertEqual(recovery.status(), DraftRecoveryError.unavailable.localizedDescription)
            XCTAssertThrowsError(try recovery.entries())
            XCTAssertThrowsError(try recovery.load(tab.recoveryID))
            XCTAssertEqual(try Data(contentsOf: replacementFile), unrelatedBytes)
            XCTAssertEqual(try Data(contentsOf: movedStore.appendingPathComponent(checkpointName)), originalCheckpoint)
            XCTAssertEqual(tab.marks.count, 2)
            try files.removeItem(at: storage)
        }
        try files.moveItem(at: movedStore, to: storage)
        try ReaderPasswordSmoke.driveRecovery([("Delete all recovery drafts?", { $0.click("Delete Recovery Drafts") })],
                                      in: workspace, run: workspace.deleteRecoveryDrafts)
        RunLoop.main.run(until: Date().addingTimeInterval(1))
        XCTAssertNil(recovery.status())
        XCTAssertTrue(try recovery.entries().isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: corrupt.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: unrelated.path))
        XCTAssertEqual(tab.marks.count, 2)
        XCTAssertEqual(try Data(contentsOf: input), bytes)
    }

    func testHighBitDepthMarkExportsACompletePDFImageStream() throws {
        let directory = try TestDirectory()
        let input = try makeSharedPDF(in: directory, pages: 1, arguments: ["--crop", "--rotate", "90"])
        let original = try OpenedPDF(url: input)
        let canvas = try XCTUnwrap(CGContext(data: nil, width: 40, height: 20, bitsPerComponent: 16,
                                             bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue |
                                                 CGBitmapInfo.byteOrder16Little.rawValue))
        canvas.setFillColor(red: 0, green: 0, blue: 1, alpha: 0.8)
        canvas.fill(CGRect(x: 0, y: 0, width: 40, height: 20))
        let image = try XCTUnwrap(canvas.makeImage())
        XCTAssertEqual(image.bitsPerComponent, 16)
        let mark = PDFMark(image: image, label: "Stamp", widthMM: 37.5, opacity: 0.65,
                           center: CGPoint(x: 0.5, y: 0.5))
        let output = directory.file("high-depth-stamp.pdf")
        try mark.write(original, page: 0, to: output, protecting: [])
        let exported = try OpenedPDF(url: output)
        let page = try XCTUnwrap(exported.document.page(at: 0)?.pageRef?.dictionary)
        var annotations: CGPDFArrayRef?
        XCTAssertTrue(CGPDFDictionaryGetArray(page, "Annots", &annotations))
        var annotation: CGPDFDictionaryRef?
        XCTAssertTrue(CGPDFArrayGetDictionary(try XCTUnwrap(annotations), 0, &annotation))
        var appearance: CGPDFDictionaryRef?
        XCTAssertTrue(CGPDFDictionaryGetDictionary(try XCTUnwrap(annotation), "AP", &appearance))
        var form: CGPDFStreamRef?
        XCTAssertTrue(CGPDFDictionaryGetStream(try XCTUnwrap(appearance), "N", &form))
        var resources: CGPDFDictionaryRef?
        let formDictionary = try XCTUnwrap(CGPDFStreamGetDictionary(try XCTUnwrap(form)))
        XCTAssertTrue(CGPDFDictionaryGetDictionary(formDictionary, "Resources", &resources))
        var graphics: CGPDFDictionaryRef?
        XCTAssertTrue(CGPDFDictionaryGetDictionary(try XCTUnwrap(resources), "XObject", &graphics))
        var embedded: CGPDFStreamRef?
        let objects = try XCTUnwrap(graphics)
        CGPDFDictionaryApplyBlock(objects, { _, value, info in
            let result = info!.assumingMemoryBound(to: CGPDFStreamRef?.self)
            CGPDFObjectGetValue(value, .stream, result)
            return result.pointee == nil
        }, &embedded)
        let stream = try XCTUnwrap(embedded)
        var bits = 0
        let streamDictionary = try XCTUnwrap(CGPDFStreamGetDictionary(stream))
        XCTAssertTrue(CGPDFDictionaryGetInteger(streamDictionary, "BitsPerComponent", &bits))
        XCTAssertEqual(bits, 8)
        var format = CGPDFDataFormat.raw
        let bytes = try XCTUnwrap(CGPDFStreamCopyData(stream, &format))
        XCTAssertEqual(CFDataGetLength(bytes), 40 * 20 * 3)
    }

    func testMarkStudioCropsFromTopLeftAndExportsDeskewedInk() throws {
        _ = NSApplication.shared
        let directory = try TestDirectory()
        let input = try makeSharedPDF(in: directory, pages: 1, arguments: ["--crop", "--rotate", "90"])
        let original = try OpenedPDF(url: input)
        let canvas = try XCTUnwrap(CGContext(data: nil, width: 40, height: 40, bitsPerComponent: 8,
                                             bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        canvas.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
        canvas.fill(CGRect(x: 0, y: 0, width: 40, height: 20))
        canvas.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        canvas.fill(CGRect(x: 0, y: 20, width: 40, height: 20))
        let image = try XCTUnwrap(canvas.makeImage())
        let studio = MarkStudioPanel(image: image, settings: MarkImageAdjustments(image: image))
        func views(in view: NSView) -> [NSView] {
            [view] + view.subviews.flatMap(views(in:))
        }
        let deadline = Date().addingTimeInterval(10)
        var entered = false
        let timer = Timer(timeInterval: 0.05, repeats: true) { timer in
            if Date() > deadline {
                XCTFail("The studio did not render the adjusted source")
                timer.invalidate()
                NSApp.stopModal(withCode: .alertSecondButtonReturn)
                return
            }
            guard let root = NSApp.modalWindow?.contentView else { return }
            let controls = views(in: root)
            if !entered {
                let fields = controls.compactMap { $0 as? NSTextField }
                guard let height = fields.first(where: { $0.accessibilityLabel() == "Crop Height" }),
                      let angle = fields.first(where: { $0.accessibilityLabel() == "Deskew (°)" }) else { return }
                height.stringValue = "20"
                angle.stringValue = "10"
                studio.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: angle))
                entered = true
            } else if let apply = controls.compactMap({ $0 as? NSButton })
                .first(where: { $0.title == "Apply" && $0.isEnabled }) {
                timer.invalidate()
                apply.performClick(nil)
            }
        }
        RunLoop.main.add(timer, forMode: .modalPanel)
        defer { timer.invalidate() }
        let (settings, result) = try XCTUnwrap(studio.run())
        XCTAssertEqual(settings.crop, CGRect(x: 0, y: 0, width: 40, height: 20))
        XCTAssertEqual(settings.deskew, 10)
        XCTAssertEqual(result.width, 43)
        XCTAssertEqual(result.height, 27)
        let mark = PDFMark(image: result, label: "Stamp", widthMM: 37.5, opacity: 1,
                           center: CGPoint(x: 0.6, y: 0.4))
        let output = directory.file("adjusted.pdf")
        try mark.write(original, page: 0, to: output, protecting: [])
        let saved = try OpenedPDF(url: output)
        let page = try XCTUnwrap(saved.document.page(at: 0))
        XCTAssertEqual(page.string, original.document.page(at: 0)?.string)
        let thumbnail = page.thumbnail(of: CGSize(width: 350, height: 350), for: .cropBox)
        let pixels = try XCTUnwrap(NSBitmapImageRep(data: try XCTUnwrap(thumbnail.tiffRepresentation)))
        let ink = try XCTUnwrap(pixels.colorAt(x: Int(0.6 * Double(pixels.pixelsWide)),
                                               y: Int(0.6 * Double(pixels.pixelsHigh)))?.usingColorSpace(.deviceRGB))
        XCTAssertGreaterThan(ink.redComponent - max(ink.blueComponent, ink.greenComponent), 0.65)
    }

    func testMarkStudioLevelsPreserveInkHueAndExistingTransparency() throws {
        let canvas = try XCTUnwrap(CGContext(data: nil, width: 18, height: 6, bitsPerComponent: 8,
                                             bytesPerRow: 0, space: try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB)),
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        canvas.setFillColor(red: 0.88, green: 0.88, blue: 0.88, alpha: 1)
        canvas.fill(CGRect(x: 0, y: 0, width: 6, height: 6))
        canvas.setFillColor(red: 0.85, green: 0.02, blue: 0.02, alpha: 0.5)
        canvas.fill(CGRect(x: 6, y: 0, width: 6, height: 6))
        canvas.setFillColor(red: 0.20, green: 0.20, blue: 0.20, alpha: 1)
        canvas.fill(CGRect(x: 12, y: 0, width: 6, height: 6))
        let source = try XCTUnwrap(canvas.makeImage())
        var settings = MarkImageAdjustments(image: source)
        settings.removeWhite = true
        settings.white = 210
        settings.black = 55
        let image = try XCTUnwrap(settings.render(source))
        let bitmap = NSBitmapImageRep(cgImage: image)
        let paper = try XCTUnwrap(bitmap.colorAt(x: 3, y: 3))
        let red = try XCTUnwrap(bitmap.colorAt(x: 9, y: 3)?.usingColorSpace(.deviceRGB))
        let dark = try XCTUnwrap(bitmap.colorAt(x: 15, y: 3))
        XCTAssertEqual(paper.alphaComponent, 0, accuracy: 0.01)
        XCTAssertEqual(red.alphaComponent, 0.5, accuracy: 0.02)
        XCTAssertGreaterThan(red.redComponent - red.greenComponent, 0.6)
        XCTAssertEqual(dark.alphaComponent, 1, accuracy: 0.01)
    }

    func testNativeMarkPanelCompletesCleanupBeforeAccepting() throws {
        _ = NSApplication.shared
        let document = try XCTUnwrap(PDFDocument(data: fixture(pages: 1)))
        let page = try XCTUnwrap(document.page(at: 0))
        let bitmap = try XCTUnwrap(CGContext(data: nil, width: 20, height: 10, bitsPerComponent: 8,
                                             bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        bitmap.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        bitmap.fill(CGRect(x: 0, y: 0, width: 20, height: 10))
        let image = try XCTUnwrap(bitmap.makeImage())
        let panel = MarkPlacementPanel(image: image, page: page)
        func button(_ title: String, in view: NSView) -> NSButton? {
            if let candidate = view as? NSButton, candidate.title == title { return candidate }
            return view.subviews.lazy.compactMap { button(title, in: $0) }.first
        }
        let deadline = Date().addingTimeInterval(5)
        let timer = Timer(timeInterval: 0.05, repeats: true) { timer in
            if Date() > deadline {
                XCTFail("The native Marks preview did not finish updating")
                timer.invalidate()
                NSApp.stopModal(withCode: .alertSecondButtonReturn)
                return
            }
            guard let root = NSApp.modalWindow?.contentView,
                  let toggle = button("Remove White Background", in: root),
                  let save = button("Save Marked Copy…", in: root),
                  toggle.isEnabled else { return }
            if toggle.state == .off {
                toggle.performClick(nil)
            } else {
                timer.invalidate()
                save.performClick(nil)
            }
        }
        RunLoop.main.add(timer, forMode: .modalPanel)
        defer { timer.invalidate() }
        let mark = try XCTUnwrap(panel.run(pageNumber: 1))
        XCTAssertEqual(mark.image.alphaInfo, .premultipliedLast)
    }

    func testMarkWidthUsesPDFUserUnit() throws {
        let directory = try TestDirectory()
        let input = directory.file("custom-unit.pdf")
        try fixture(pages: 1, userUnit: 2).write(to: input)
        let source = try OpenedPDF(url: input)
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let canvas = try XCTUnwrap(CGContext(data: nil, width: 10, height: 6, bitsPerComponent: 8,
                                             bytesPerRow: 0, space: space,
                                             bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let mark = PDFMark(image: try XCTUnwrap(canvas.makeImage()), label: "Stamp", widthMM: 25.4,
                           opacity: 1, center: CGPoint(x: 0, y: 1))
        let output = directory.file("marked.pdf")
        try mark.write(source, page: 0, to: output, protecting: [])
        let result = try OpenedPDF(url: output)
        let page = try XCTUnwrap(result.document.page(at: 0))
        let crop = page.bounds(for: .cropBox)
        let stamp = try XCTUnwrap(page.annotations.first)
        var unit: CGPDFReal = 0
        let dictionary = try XCTUnwrap(page.pageRef?.dictionary)
        XCTAssertTrue(CGPDFDictionaryGetNumber(dictionary, "UserUnit", &unit))
        XCTAssertEqual(unit, 2)
        XCTAssertEqual(stamp.bounds.width * unit, 72, accuracy: 0.01)
        XCTAssertEqual(stamp.bounds.minX, crop.minX, accuracy: 0.01)
        XCTAssertEqual(stamp.bounds.maxY, crop.maxY, accuracy: 0.01)
    }

    func testLongRevisionLabelKeepsNativeReviewPanelsWithinReaderWidth() throws {
        _ = NSApplication.shared
        let workspace = Workspace()
        defer { workspace.window.orderOut(nil) }
        let originalWidth = workspace.window.frame.width
        let label = String(repeating: "W", count: 128)
        let model = """
            {"schema_version":2,"workspace":"d790ba9d-5414-4a2e-a004-55c338baabf1","current":1,
             "visible":true,"filter":"current","revisions":[{"id":1,"label":"\(label)"}],"remarks":[]}
            """
        let document = try XCTUnwrap(PDFDocument(data: fixture(pages: 1, reviewMetadata: model)))
        let review = try ReviewRevisions(document: document)
        func views(in view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views(in:)) }
        func checkDialog(_ check: @escaping ([NSView]) -> Void, action: () -> Void) {
            let timer = Timer(timeInterval: 0.2, repeats: false) { _ in
                guard let window = NSApp.modalWindow, let contents = window.contentView else {
                    XCTFail("Expected the native review dialog")
                    NSApp.stopModal(withCode: .alertSecondButtonReturn)
                    return
                }
                XCTAssertLessThan(window.frame.width, 580)
                check(views(in: contents))
                NSApp.stopModal(withCode: .alertSecondButtonReturn)
            }
            RunLoop.main.add(timer, forMode: .modalPanel)
            defer { timer.invalidate() }
            action()
        }
        checkDialog({ controls in
            let picker = controls.compactMap { $0 as? NSPopUpButton }
                .first { $0.accessibilityLabel() == "Active review revision" }
            XCTAssertEqual(picker?.titleOfSelectedItem, label)
            XCTAssertLessThanOrEqual(picker?.frame.width ?? 999, 360)
        }) { _ = ReviewPanel.run(review) }
        checkDialog({ controls in
            XCTAssertTrue(controls.compactMap { $0 as? NSTextField }.contains { $0.toolTip == label })
        }) { _ = ReviewPanel.newRemark(revision: label) }
        XCTAssertEqual(workspace.window.frame.width, originalWidth)
    }

    func testOpeningReviewedPDFRestoresCatalogVisibilityBeforeAttachingThumbnails() throws {
        let directory = try TestDirectory()
        let input = directory.file("edited-elsewhere.pdf")
        let other = directory.file("already-open.pdf")
        let workspaceID = "d790ba9d-5414-4a2e-a004-55c338baabf1"
        let metadata = """
            {"schema_version":2,"workspace":"\(workspaceID)","current":2,"visible":true,"filter":"current",
             "revisions":[{"id":1,"label":"First pass"},{"id":2,"label":"Current"}],
             "remarks":[
                {"id":1,"page":0,"revision":1,"kind":"note","bounds":{"x":0.1,"y":0.2,"width":0.1,"height":0.1},"text":"Old"},
                {"id":2,"page":0,"revision":2,"kind":"note","bounds":{"x":0.2,"y":0.2,"width":0.1,"height":0.1},"text":"Current"}
             ]}
            """
        let bytes = fixture(pages: 2, reviewMetadata: metadata, pageAnnotations: [[
            "<< /Type /Annot /Subtype /Text /Rect [70 500 95 525] /F 4 /NM (dpdf-review:\(workspaceID):1) /Contents (Old) >>",
            "<< /Type /Annot /Subtype /Text /Rect [140 500 165 525] /F 38 /NM (dpdf-review:\(workspaceID):2) /Contents (Current) >>",
            "<< /Type /Annot /Subtype /Text /Rect [210 500 235 525] /F 4 /NM (outside-review) /Contents (Foreign) >>",
        ], [
            "<< /Type /Annot /Subtype /Text /Rect [70 500 95 525] /F 4 /IRT 10 0 R /RT /R /Contents (Reply to Old) >>",
        ]])
        try bytes.write(to: input)
        try fixture(pages: 4).write(to: other)
        let inspecting = DispatchSemaphore(value: 0)
        let releaseReview = DispatchSemaphore(value: 0)
        let preparedLock = NSLock()
        var preparedReview: ReviewRevisions?
        let workspace = Workspace(preferences: nil, prepareSavedReview: { document, execution in
            XCTAssertFalse(Thread.isMainThread)
            inspecting.signal()
            guard releaseReview.wait(timeout: .now() + 10) == .success else { return .failure(ReviewError.invalid) }
            let result = ReviewRevisions.prepareSaved(in: document, execution: execution)
            preparedLock.withLock { preparedReview = try? result?.get() }
            return result
        })
        defer { workspace.window.orderOut(nil) }
        defer { releaseReview.signal() }
        let previous = try workspace.addTab(OpenedPDF(url: other))
        workspace.openFiles([input])
        XCTAssertEqual(inspecting.wait(timeout: .now() + 2), .success)
        XCTAssertTrue(workspace.active === previous)
        workspace.nextPage()
        XCTAssertEqual(previous.pageNumber, 2)
        releaseReview.signal()
        waitForReaderOpens(in: workspace)
        let tab = try XCTUnwrap(workspace.active)
        let document = tab.opened.document
        let first = try XCTUnwrap(document.page(at: 0))
        let second = try XCTUnwrap(document.page(at: 1))
        let flags = PDFAnnotationKey(rawValue: "/F")
        func annotationFlags(_ page: PDFPage) -> [Int] {
            page.annotations.map { ($0.value(forAnnotationKey: flags) as? NSNumber)?.intValue ?? 0 }
        }
        XCTAssertEqual(annotationFlags(first), [4, 38, 4])
        XCTAssertEqual(annotationFlags(second), [4])

        func findThumbnails(in view: NSView) -> PDFThumbnailView? {
            (view as? PDFThumbnailView) ?? view.subviews.lazy.compactMap { findThumbnails(in: $0) }.first
        }
        let content = try XCTUnwrap(workspace.window.contentView)
        let thumbnails = try XCTUnwrap(findThumbnails(in: content))
        let deadline = Date().addingTimeInterval(2)
        while thumbnails.pdfView == nil, Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertTrue(thumbnails.pdfView === tab.view)
        XCTAssertTrue(tab.reviewWasOpened)
        XCTAssertEqual(annotationFlags(first), [38, 4, 4])
        XCTAssertEqual(annotationFlags(second), [38])
        let review = try tab.review.get()
        XCTAssertTrue(review === preparedLock.withLock { preparedReview })
        XCTAssertEqual(review.visibleRemarks.map(\.text), ["Current"])
        XCTAssertFalse(tab.hasReviewDraft)

        let pristine = directory.file("byte-copy.pdf")
        try tab.opened.saveAs(pristine)
        XCTAssertEqual(try Data(contentsOf: input), bytes)
        XCTAssertEqual(try Data(contentsOf: pristine), bytes)
    }

    func testOpeningEncryptedReviewKeepsSavedRemarksAfterMixedPagePreparation() throws {
        let directory = try TestDirectory()
        let tool = try qpdfTool()
        let raw = directory.file("review-mixed.pdf")
        let input = directory.file("protected-review.pdf")
        let password = "fixture reader"
        let workspaceID = "58a7f023-3805-486d-bdb3-fcfd80e9c2ca"
        let metadata = """
            {"schema_version":2,"workspace":"\(workspaceID)","current":1,"visible":true,"filter":"current",
             "revisions":[{"id":1,"label":"Current"}],
             "remarks":[{"id":1,"page":1,"revision":1,"kind":"note",
                         "bounds":{"x":0.1,"y":0.2,"width":0.1,"height":0.1},"text":"Saved review"}]}
            """
        let note = "<< /Type /Annot /Subtype /Text /Rect [70 500 95 525] /F 38 " +
            "/NM (dpdf-review:\(workspaceID):1) /Contents (Saved review) >>"
        try fixture(pages: 2, reviewMetadata: metadata, pageAnnotations: [[], [note]], physicalUnits: [1, 2]).write(to: raw)
        try PageAssembly.run(tool, arguments: ["--encrypt", password, "fixture-owner", "256", "--", raw.path, input.path])
        let ciphertext = try Data(contentsOf: input)
        let workspace = Workspace(preferences: nil, readPDF: { try OpenedPDF(url: $0, protectedPDFTool: tool) })
        defer { workspace.window.orderOut(nil) }
        try ReaderPasswordSmoke.drive([("Unlock " + input.lastPathComponent, { dialog in
            guard let field = dialog.password else { return false }
            dialog.enter(password, into: field)
            return dialog.click("Unlock")
        })]) {
            workspace.openFiles([input])
            waitForReaderOpens(in: workspace)
        }
        let tab = try XCTUnwrap(workspace.active)
        try ReaderUISmoke.wait("protected review page-size preparation") { tab.presentationExecution == nil }
        XCTAssertEqual(tab.opened.presentationUnits, [1, 2])
        XCTAssertTrue(tab.opened.document.isEncrypted)
        XCTAssertFalse(tab.opened.document.isLocked)
        let location = try XCTUnwrap(tab.review.get().visibleRemarks.first)
        XCTAssertTrue(location.page === tab.opened.document.page(at: 1))
        XCTAssertEqual(location.text, "Saved review")
        XCTAssertEqual(location.page.annotations.first?.shouldPrint, true)
        XCTAssertFalse(tab.hasReviewDraft)
        XCTAssertEqual(try Data(contentsOf: input), ciphertext)
    }

    func testFedoraReviewRevisionsFilterOnlyOwnedRemarksAndPreserveSourceBytes() throws {
        _ = NSApplication.shared
        let directory = try TestDirectory()
        let path = directory.file("review.pdf")
        let workspaceID = "58a7f023-3805-486d-bdb3-fcfd80e9c2ca"
        let metadata = """
        {"schema_version":2,"workspace":"\(workspaceID)","current":1,"visible":true,"filter":"current",
         "revisions":[{"id":1,"label":"First pass"},{"id":2,"label":"Révision 2"}],
         "remarks":[
           {"id":1,"page":0,"revision":1,"kind":"note","bounds":{"x":0.1,"y":0.2,"width":0.1,"height":0.1},"text":"First"},
           {"id":2,"page":0,"revision":2,"kind":"highlight","bounds":{"x":0.1,"y":0.3,"width":0.3,"height":0.05},"text":"Second"},
           {"id":3,"page":0,"revision":2,"kind":"note","bounds":{"x":0.2,"y":0.2,"width":0.1,"height":0.1},"text":"Deleted elsewhere"}]}
        """
        let bytes = fixture(pages: 2, reviewMetadata: metadata, pageAnnotations: [
            [
                "<< /Type /Annot /Subtype /Text /Rect [60 500 85 525] /F 4 /NM (dpdf-review:\(workspaceID):1) /Contents (First) >>",
                "<< /Type /Annot /Subtype /Text /Rect [90 500 115 525] /F 4 /NM (external-note) /Contents (Foreign) >>",
            ],
            [
                "<< /Type /Annot /Subtype /Highlight /Rect [50 665 130 685] /QuadPoints [50 685 130 685 50 665 130 665] /F 34 /NM (dpdf-review:\(workspaceID):2) /Contents (Updated on PDF) /C [1 0.8 0] >>"
            ],
        ])
        try bytes.write(to: path)
        let workspace = Workspace()
        openAndWait([path], in: workspace)
        defer { workspace.window.orderOut(nil) }
        let tab = try XCTUnwrap(workspace.active)
        let review = try tab.review.get()
        XCTAssertEqual(review.revisions.map(\.label), ["First pass", "Révision 2"])
        XCTAssertEqual(review.count, 2)
        let first = try XCTUnwrap(tab.opened.document.page(at: 0)?.annotations.first)
        let foreign = try XCTUnwrap(tab.opened.document.page(at: 0)?.annotations.last)
        let second = try XCTUnwrap(tab.opened.document.page(at: 1)?.annotations.first)
        let flags = PDFAnnotationKey(rawValue: "/F")
        let foreignFlags = foreign.value(forAnnotationKey: flags) as? NSNumber

        func views(in view: NSView) -> [NSView] {
            [view] + view.subviews.flatMap(views(in:))
        }
        let timer = Timer(timeInterval: 0.3, repeats: false) { _ in
            guard let root = NSApp.modalWindow?.contentView else {
                XCTFail("Expected review revision controls")
                NSApp.stopModal(withCode: .alertSecondButtonReturn)
                return
            }
            let controls = views(in: root)
            let active = controls.compactMap { $0 as? NSPopUpButton }
                .first { $0.accessibilityLabel() == "Active review revision" }
            XCTAssertEqual(active?.titleOfSelectedItem, "First pass")
            active?.selectItem(at: 1)
            let button = controls.compactMap { $0 as? NSButton }.first { $0.title == "Apply" }
            if let button { button.performClick(nil) } else { NSApp.stopModal(withCode: .alertSecondButtonReturn) }
        }
        RunLoop.main.add(timer, forMode: .modalPanel)
        defer { timer.invalidate() }
        workspace.reviewRevisions()
        XCTAssertEqual(review.state, ReviewState(current: 2, visible: true, filter: .current))
        XCTAssertEqual((first.value(forAnnotationKey: flags) as? NSNumber)?.intValue, 38)
        XCTAssertEqual((second.value(forAnnotationKey: flags) as? NSNumber)?.intValue, 0)
        XCTAssertFalse(first.shouldDisplay)
        XCTAssertTrue(second.shouldDisplay)
        XCTAssertEqual(foreign.value(forAnnotationKey: flags) as? NSNumber, foreignFlags)

        XCTAssertEqual(review.visibleRemarks.map(\.pageNumber), [2])
        XCTAssertEqual(review.visibleRemarks.first?.text, "Updated on PDF")
        let navigate = Timer(timeInterval: 0.3, repeats: false) { _ in
            guard let root = NSApp.modalWindow?.contentView else {
                XCTFail("Expected review remark navigation")
                NSApp.stopModal(withCode: .alertSecondButtonReturn)
                return
            }
            let controls = views(in: root)
            let picker = controls.compactMap { $0 as? NSPopUpButton }
                .first { $0.accessibilityLabel() == "Visible review remarks" }
            XCTAssertEqual(picker?.numberOfItems, 1)
            XCTAssertTrue(picker?.titleOfSelectedItem?.contains("Updated on PDF") == true)
            let button = controls.compactMap { $0 as? NSButton }.first { $0.title == "Go to Remark" }
            if let button { button.performClick(nil) } else { NSApp.stopModal(withCode: .alertSecondButtonReturn) }
        }
        RunLoop.main.add(navigate, forMode: .modalPanel)
        defer { navigate.invalidate() }
        workspace.goToReviewRemark()
        XCTAssertEqual(tab.pageNumber, 2)

        review.apply(ReviewState(current: 2, visible: false, filter: .all), to: tab.view)
        XCTAssertEqual((second.value(forAnnotationKey: flags) as? NSNumber)?.intValue, 34)
        XCTAssertTrue(review.visibleRemarks.isEmpty)
        review.apply(ReviewState(current: 2, visible: true, filter: .selected([1])), to: tab.view)
        XCTAssertEqual((first.value(forAnnotationKey: flags) as? NSNumber)?.intValue, 4)
        XCTAssertEqual((second.value(forAnnotationKey: flags) as? NSNumber)?.intValue, 34)
        let copy = directory.file("copy.pdf")
        try tab.opened.saveAs(copy)
        XCTAssertEqual(try Data(contentsOf: path), bytes)
        XCTAssertEqual(try Data(contentsOf: copy), bytes)

        let selection = ReviewState(current: 2, visible: true, filter: .selected([2]))
        XCTAssertThrowsError(try ReviewRevisions.writeCopy(of: tab.opened, with: selection,
                                                           to: path, protecting: []))
        let filtered = directory.file("filtered-review.pdf")
        try ReviewRevisions.writeCopy(of: tab.opened, with: selection, to: filtered, protecting: [])
        let reopened = try OpenedPDF(url: filtered)
        let filteredReview = try ReviewRevisions(document: reopened.document)
        XCTAssertEqual(filteredReview.state, selection)
        XCTAssertEqual(filteredReview.revisions.map(\.label), ["First pass", "Révision 2"])
        let filteredFirst = try XCTUnwrap(reopened.document.page(at: 0)?.annotations.first)
        let filteredForeign = try XCTUnwrap(reopened.document.page(at: 0)?.annotations.last)
        let filteredSecond = try XCTUnwrap(reopened.document.page(at: 1)?.annotations.first)
        XCTAssertFalse(filteredFirst.shouldDisplay)
        XCTAssertFalse(filteredFirst.shouldPrint)
        XCTAssertTrue(filteredSecond.shouldDisplay)
        XCTAssertTrue(filteredSecond.shouldPrint)
        XCTAssertEqual(filteredForeign.contents, "Foreign")
        XCTAssertEqual(filteredForeign.value(forAnnotationKey: flags) as? NSNumber, foreignFlags)
        XCTAssertEqual(reopened.document.string, tab.opened.document.string)
        XCTAssertEqual(reopened.document.outlineRoot?.child(at: 0)?.label, "Last clause")
        XCTAssertEqual(filteredReview.visibleRemarks.first?.text, "Updated on PDF")
        let catalog = try XCTUnwrap(reopened.document.documentRef?.catalog)
        var stored: CGPDFStringRef?
        XCTAssertTrue(CGPDFDictionaryGetString(catalog, "dPDFReview", &stored))
        let encoded = try XCTUnwrap(CGPDFStringCopyTextString(try XCTUnwrap(stored))) as String
        let model = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(encoded.utf8)) as? [String: Any])
        let remarks = try XCTUnwrap(model["remarks"] as? [[String: Any]])
        XCTAssertEqual(remarks.compactMap { $0["id"] as? Int }, [1, 2])
        XCTAssertEqual(remarks.last?["page"] as? Int, 1)
        XCTAssertEqual(remarks.last?["text"] as? String, "Updated on PDF")
        let updatedBounds = try XCTUnwrap(remarks.last?["bounds"] as? [String: Double])
        XCTAssertEqual(try XCTUnwrap(updatedBounds["x"]), (50 - 18) / 576, accuracy: 0.0001)
        XCTAssertEqual(try XCTUnwrap(updatedBounds["y"]), (770 - 685) / 748, accuracy: 0.0001)

        // A copy exported from an already exported PDF must remain writable.
        let all = directory.file("all-remarks.pdf")
        let allState = ReviewState(current: 2, visible: true, filter: .all)
        try ReviewRevisions.writeCopy(of: reopened, with: allState, to: all, protecting: [tab.opened.source])
        let openedAll = try OpenedPDF(url: all)
        XCTAssertEqual(try ReviewRevisions(document: openedAll.document).state, allState)
        XCTAssertTrue(openedAll.document.page(at: 0)?.annotations.first?.shouldDisplay == true)
        XCTAssertEqual(try Data(contentsOf: path), bytes)
    }

    func testLargeReviewRecoveryReopensMarksAndAllRemarks() throws {
        let directory = try TestDirectory()
        let input = directory.file("large-reviewed.pdf")
        let storage = directory.file("Recovery")
        let bytes = fixture(pages: 2, rotations: true)
        try bytes.write(to: input)
        let id = UUID()
        let count = 240
        let text = String(repeating: "a", count: 4096)
        do {
            let opened = try OpenedPDF(url: input)
            let tab = ReaderTab(opened, recoveryID: id)
            let review = try tab.review.get()
            let page = try XCTUnwrap(opened.document.page(at: 1))
            try review.addRemark(kind: .note, text: "Seed", rectangle: CGRect(x: 120, y: 430, width: 24, height: 24),
                                 on: page, to: tab.view)
            let seed = try XCTUnwrap(review.checkpoint())
            var checkpoint = try XCTUnwrap(JSONSerialization.jsonObject(with: seed) as? [String: Any])
            var draft = try XCTUnwrap(checkpoint["draft"] as? [String: Any])
            let placements = try XCTUnwrap(draft["placements"] as? [[String: Any]])
            let placement = try XCTUnwrap(placements.first)
            let remark = try XCTUnwrap(placement["remark"] as? [String: Any])
            draft["placements"] = (1...count).map { id in
                var placed = placement
                var note = remark
                note["id"] = id
                note["text"] = text
                placed["remark"] = note
                return placed
            }
            checkpoint["draft"] = draft
            let encoded = try JSONSerialization.data(withJSONObject: checkpoint)
            XCTAssertGreaterThan(encoded.count, 256 * 1024)
            let canvas = try XCTUnwrap(CGContext(data: nil, width: 40, height: 20, bitsPerComponent: 8,
                                                bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            canvas.setFillColor(NSColor.systemRed.cgColor)
            canvas.fill(CGRect(x: 0, y: 0, width: 40, height: 20))
            let mark = PDFMark(image: try XCTUnwrap(canvas.makeImage()), label: "Stamp", widthMM: 29,
                               heightMM: 22, opacity: 0.8, center: CGPoint(x: 0.6, y: 0.4))
            try tab.addMark(mark, pageIndex: 1, sourcePage: page, protecting: [])
            let recovery = try DraftRecovery(root: storage)
            try recovery.write(id: id, url: input, snapshot: bytes, source: opened.source,
                               marks: tab.marks, review: encoded)
        }

        let replacement = fixture(pages: 1)
        try replacement.write(to: input, options: .atomic)
        let recovery = try DraftRecovery(root: storage)
        let workspace = Workspace()
        workspace.draftRecovery = recovery
        defer { workspace.window.orderOut(nil) }
        let restored = try workspace.restoreDraft(id, from: recovery)
        let marks = restored.marks
        let remarks = try restored.review.get().visibleRemarks
        XCTAssertEqual(restored.opened.snapshot, bytes)
        XCTAssertEqual(marks.map(\.placement.pageIndex), [1])
        XCTAssertEqual(marks.first?.placement.mark.sizeMM, CGSize(width: 29, height: 22))
        XCTAssertEqual(marks.first?.placement.mark.opacity, 0.8)
        XCTAssertEqual(remarks.map(\.id), Array(1...count))
        XCTAssertTrue(remarks.allSatisfy { $0.pageNumber == 2 && $0.text == text })
        XCTAssertEqual(try recovery.entries().map(\.id), [id])
        XCTAssertEqual(try Data(contentsOf: input), replacement)
    }

    func testReviewRecoveryRestoresReviewOnlyAndMixedDraftsAgainstCapturedSource() throws {
        _ = NSApplication.shared
        let directory = try TestDirectory()
        let tool = try qpdfTool()
        let storage = directory.file("Recovery")
        let input = directory.file("source.pdf")
        let source = fixture(pages: 2, rotations: true)
        try source.write(to: input)
        let id: UUID
        do {
            let recovery = try DraftRecovery(root: storage)
            let workspace = Workspace()
            workspace.draftRecovery = recovery
            openAndWait([input], in: workspace)
            defer { workspace.window.orderOut(nil) }
            let tab = try XCTUnwrap(workspace.active)
            id = tab.recoveryID
            let review = try tab.review.get()
            let page = try XCTUnwrap(tab.opened.document.page(at: 1))
            try review.addRevision(label: "Pending", to: tab.view)
            try review.addRemark(kind: .note, text: "Recovered note", rectangle: CGRect(x: 125, y: 430, width: 24, height: 24),
                                 on: page, to: tab.view)
            review.apply(ReviewState(current: 2, visible: true, filter: .selected([2])), to: tab.view)
            func wait(forMarkCount count: Int) throws {
                let deadline = Date().addingTimeInterval(6)
                while Date() < deadline {
                    if let (_, marks, review) = try? recovery.load(id), marks.count == count, review != nil { return }
                    RunLoop.main.run(until: Date().addingTimeInterval(0.05))
                }
                XCTFail(recovery.status() ?? "The PDF draft never reached the private checkpoint")
            }
            try wait(forMarkCount: 0)
            let canvas = try XCTUnwrap(CGContext(data: nil, width: 40, height: 20, bitsPerComponent: 8,
                                                 bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                                 bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            canvas.setFillColor(NSColor.systemRed.cgColor)
            canvas.fill(CGRect(x: 0, y: 0, width: 40, height: 20))
            let stamp = PDFMark(image: try XCTUnwrap(canvas.makeImage()), label: "Stamp", widthMM: 29,
                                heightMM: 22, opacity: 1, center: CGPoint(x: 0.6, y: 0.4))
            try tab.addMark(stamp, pageIndex: 1, sourcePage: page, protecting: [])
            try wait(forMarkCount: 1)
            tab.undoMark()
            try wait(forMarkCount: 0)
            tab.redoMark()
            try wait(forMarkCount: 1)
            workspace.draftRecovery = nil
        }

        let replacement = fixture(pages: 1)
        try replacement.write(to: input, options: .atomic)
        let recovery = try DraftRecovery(root: storage, protectedPDFTool: tool)
        let workspace = Workspace()
        workspace.draftRecovery = recovery
        workspace.show()
        defer { workspace.window.orderOut(nil) }
        let restored = try workspace.restoreDraft(id, from: recovery)
        let review = try restored.review.get()
        XCTAssertEqual(restored.opened.snapshot, source)
        XCTAssertEqual(restored.marks.count, 1)
        XCTAssertEqual(review.revisions.map(\.label), ["Revision 1", "Pending"])
        XCTAssertEqual(review.visibleRemarks.map(\.text), ["Recovered note"])
        XCTAssertEqual(review.state.filter, .selected([2]))
        XCTAssertFalse(review.canUndo)
        XCTAssertThrowsError(try waitForReviewCopy(in: workspace, of: restored, review: review, state: review.state, to: input))
        XCTAssertEqual(try recovery.entries().map(\.id), [id])
        let output = directory.file("recovered.pdf")
        try waitForReviewCopy(in: workspace, of: restored, review: review, state: review.state, to: output)
        XCTAssertTrue(try recovery.entries().isEmpty)
        let opened = try OpenedPDF(url: output)
        XCTAssertEqual(opened.document.page(at: 1)?.annotations.map(\.type), ["Text", "Stamp"])
        XCTAssertEqual(try ReviewRevisions(document: opened.document).visibleRemarks.map(\.text), ["Recovered note"])
        XCTAssertEqual(try Data(contentsOf: input), replacement)
    }

    func testDraftHistoryShortcutsKeepReviewMarksAndTextSeparate() throws {
        let directory = try TestDirectory()
        let path = directory.file("review.pdf")
        try fixture(pages: 1).write(to: path)
        let workspace = Workspace()
        openAndWait([path], in: workspace)
        defer { workspace.window.orderOut(nil) }
        let tab = try XCTUnwrap(workspace.active)
        let page = try XCTUnwrap(tab.opened.document.page(at: 0))
        let review = try tab.review.get()
        try review.addRemark(kind: .note, text: "Draft note", rectangle: CGRect(x: 120, y: 430, width: 40, height: 20),
                             on: page, to: tab.view)
        let canvas = try XCTUnwrap(CGContext(data: nil, width: 30, height: 20, bitsPerComponent: 8,
                                             bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let mark = PDFMark(image: try XCTUnwrap(canvas.makeImage()), label: "Stamp", widthMM: 29, opacity: 1,
                           center: CGPoint(x: 0.6, y: 0.4))
        try tab.addMark(mark, pageIndex: 0, sourcePage: page, protecting: [])
        func views(in view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views(in:)) }
        let content = try XCTUnwrap(workspace.window.contentView)
        let selector = try XCTUnwrap(views(in: content).compactMap { $0 as? NSSegmentedControl }
            .first { $0.accessibilityLabel() == "Reader sidebar section" })
        let sidebar = try XCTUnwrap(views(in: content).compactMap { $0 as? ReviewSidebar }.first)
        let undo = try XCTUnwrap(views(in: sidebar).compactMap { $0 as? NSButton }.first { $0.title == "Undo" })
        let redo = try XCTUnwrap(views(in: sidebar).compactMap { $0 as? NSButton }.first { $0.title == "Redo" })
        func step(redoing: Bool = false) throws {
            let key = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero,
                modifierFlags: redoing ? [.command, .shift] : [.command], timestamp: 0,
                windowNumber: workspace.window.windowNumber, context: nil,
                characters: redoing ? "Z" : "z", charactersIgnoringModifiers: "z", isARepeat: false, keyCode: 6))
            XCTAssertTrue(workspace.window.performKeyEquivalent(with: key))
        }

        selector.selectedSegment = 2
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(selector.action), to: selector.target, from: selector))
        XCTAssertTrue(undo.isEnabled)
        XCTAssertFalse(redo.isEnabled)
        XCTAssertTrue(workspace.window.makeFirstResponder(tab.view))
        try step()
        XCTAssertFalse(tab.hasReviewDraft)
        XCTAssertFalse(undo.isEnabled)
        XCTAssertTrue(redo.isEnabled)
        try step()
        XCTAssertEqual(tab.marks.count, 1)
        redo.performClick(nil)
        XCTAssertEqual(review.visibleRemarks.map(\.text), ["Draft note"])

        let list = try XCTUnwrap(views(in: sidebar).compactMap { $0 as? NSTableView }.first)
        let editor = try XCTUnwrap(views(in: sidebar).compactMap { $0 as? NSTextView }.first)
        list.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        XCTAssertTrue(workspace.window.makeFirstResponder(editor))
        editor.insertText("!", replacementRange: NSRange(location: editor.string.utf16.count, length: 0))
        editor.breakUndoCoalescing()
        XCTAssertEqual(editor.string, "Draft note!")
        try step()
        XCTAssertEqual(editor.string, "Draft note")
        try step(redoing: true)
        XCTAssertEqual(editor.string, "Draft note!")
        XCTAssertEqual(review.visibleRemarks.map(\.text), ["Draft note"])
        XCTAssertEqual(tab.marks.count, 1)

        selector.selectedSegment = 0
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(selector.action), to: selector.target, from: selector))
        XCTAssertTrue(workspace.window.makeFirstResponder(tab.view))
        try step()
        XCTAssertTrue(tab.marks.isEmpty)
        try step(redoing: true)
        XCTAssertEqual(tab.marks.count, 1)
        XCTAssertEqual(review.visibleRemarks.map(\.text), ["Draft note"])
    }

    func testReviewSidebarNavigatesEditsAndFiltersRemarksInItsOwnTab() throws {
        _ = NSApplication.shared
        let directory = try TestDirectory()
        let source = directory.file("review.pdf")
        let other = directory.file("other.pdf")
        let bytes = fixture(pages: 3, rotations: true)
        try bytes.write(to: source)
        try fixture(pages: 1).write(to: other)

        let workspace = Workspace()
        defer { workspace.window.orderOut(nil) }
        openAndWait([source, other], in: workspace)
        let tab = try XCTUnwrap(workspace.tabs.first)
        let otherTab = try XCTUnwrap(workspace.tabs.last)
        workspace.select(tab)
        tab.setLayout(.singlePage)
        let review = try tab.review.get()
        let bounds = CGRect(x: 125, y: 430, width: 40, height: 20)
        let second = try XCTUnwrap(tab.opened.document.page(at: 1))
        let third = try XCTUnwrap(tab.opened.document.page(at: 2))
        try review.addRemark(kind: .note, text: "First note", rectangle: bounds, on: second, to: tab.view)
        try review.addRevision(label: "Follow-up", to: tab.view)
        try review.addRemark(kind: .highlight, text: "Follow-up text", rectangle: bounds, on: third, to: tab.view)
        tab.go(to: 1)

        func views(in view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views(in:)) }
        let content = try XCTUnwrap(workspace.window.contentView)
        let selector = try XCTUnwrap(views(in: content).compactMap { $0 as? NSSegmentedControl }
            .first { $0.accessibilityLabel() == "Reader sidebar section" })
        XCTAssertEqual(selector.label(forSegment: 2), "Review")
        selector.selectedSegment = 2
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(selector.action), to: selector.target, from: selector))
        workspace.window.setContentSize(workspace.window.contentMinSize)
        content.layoutSubtreeIfNeeded()
        let sidebar = try XCTUnwrap(views(in: content).compactMap { $0 as? ReviewSidebar }.first)
        let list = try XCTUnwrap(views(in: sidebar).compactMap { $0 as? NSTableView }.first)
        let editor = try XCTUnwrap(views(in: sidebar).compactMap { $0 as? NSTextView }.first)
        func button(_ title: String) throws -> NSButton {
            try XCTUnwrap(views(in: sidebar).compactMap { $0 as? NSButton }.first { $0.title == title })
        }
        let update = try button("Update Text")
        let remove = try button("Remove")
        let visibility = try button("Show Remarks")
        XCTAssertFalse(sidebar.isHidden)
        XCTAssertGreaterThan(list.enclosingScrollView?.frame.height ?? 0, 60)
        XCTAssertEqual(list.numberOfRows, 2)
        XCTAssertFalse(update.isEnabled)

        list.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
        XCTAssertEqual(tab.pageNumber, 3)
        XCTAssertEqual(editor.string, "Follow-up text")
        editor.string = "Unsubmitted edit"
        try ReaderPasswordSmoke.drive([("Add Review Remark", { $0.click("Cancel") })], run: workspace.addReviewRemark)
        XCTAssertEqual(list.selectedRow, 1)
        XCTAssertEqual(editor.string, "Unsubmitted edit")
        XCTAssertFalse(tab.view.hasPendingReviewPlacement)

        func armNewNote(_ text: String) throws {
            try ReaderPasswordSmoke.drive([("Add Review Remark", { dialog in
                let field = try XCTUnwrap(dialog.views.compactMap { $0 as? NSTextField }
                    .first { $0.accessibilityLabel() == "Remark text" })
                XCTAssertEqual(field.stringValue, "")
                field.stringValue = text
                field.currentEditor()?.string = text
                return dialog.click("Place on Page")
            })], run: workspace.addReviewRemark)
        }

        try armNewNote("Cancelled placement")
        XCTAssertEqual(list.selectedRow, -1)
        XCTAssertTrue(editor.string.isEmpty)
        XCTAssertFalse(update.isEnabled)
        XCTAssertTrue(tab.view.hasPendingReviewPlacement)
        list.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
        XCTAssertFalse(tab.view.hasPendingReviewPlacement)
        XCTAssertEqual(editor.string, "Follow-up text")

        try armNewNote("New placement text")
        try ReaderPasswordSmoke.drive([("Review Revisions", { dialog in
            let filter = try XCTUnwrap(dialog.views.compactMap { $0 as? NSPopUpButton }
                .first { $0.accessibilityLabel() == "Review revision filter" })
            filter.selectItem(withTitle: "Active Revision")
            return dialog.click("Apply")
        })], run: workspace.reviewRevisions)
        XCTAssertEqual(review.state.filter, .current)
        visibility.performClick(nil)
        XCTAssertFalse(review.state.visible)
        XCTAssertTrue(tab.view.hasPendingReviewPlacement)
        visibility.performClick(nil)
        XCTAssertEqual(review.state.filter, .current)
        XCTAssertTrue(tab.view.hasPendingReviewPlacement)
        tab.fit(.page)
        tab.go(to: 3)
        workspace.window.displayIfNeeded()
        let crop = third.bounds(for: .cropBox)
        let center = CGPoint(x: crop.midX, y: crop.midY)
        try ReaderUISmoke.wait("rotated page ready for remark placement") {
            let point = tab.view.convert(center, from: third)
            return tab.view.bounds.contains(point) && tab.view.page(for: point, nearest: false) === third
        }
        let point = tab.view.convert(tab.view.convert(center, from: third), to: nil)
        let click = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [],
                                                    timestamp: 0, windowNumber: workspace.window.windowNumber,
                                                    context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        workspace.window.sendEvent(click)
        guard !tab.view.hasPendingReviewPlacement else { return XCTFail("The page click did not place the pending note.") }
        XCTAssertEqual(review.visibleRemarks.map(\.text), ["Follow-up text", "New placement text"])
        workspace.undoReviewEdit()
        var all = review.state
        all.filter = .all
        review.apply(all, to: tab.view)
        XCTAssertEqual(review.visibleRemarks.map(\.text), ["First note", "Follow-up text"])
        list.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
        editor.string = "New follow-up\nSecond line"
        update.performClick(nil)
        XCTAssertEqual(review.visibleRemarks.last?.text, editor.string)
        XCTAssertEqual(list.selectedRow, 1)
        remove.performClick(nil)
        XCTAssertEqual(list.numberOfRows, 1)
        XCTAssertTrue(editor.string.isEmpty)
        workspace.undoReviewEdit()
        XCTAssertEqual(list.numberOfRows, 2)

        visibility.performClick(nil)
        XCTAssertEqual(list.numberOfRows, 0)
        XCTAssertFalse(review.state.visible)
        visibility.performClick(nil)
        XCTAssertEqual(list.numberOfRows, 2)
        var state = review.state
        state.filter = .current
        review.apply(state, to: tab.view)
        XCTAssertEqual(list.numberOfRows, 1)
        list.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        XCTAssertEqual(editor.string, "New follow-up\nSecond line")

        workspace.select(otherTab)
        XCTAssertEqual(list.numberOfRows, 0)
        XCTAssertTrue(editor.string.isEmpty)
        XCTAssertFalse(update.isEnabled)
        workspace.select(tab)
        XCTAssertEqual(list.numberOfRows, 1)
        XCTAssertEqual(list.selectedRow, -1)
        let output = directory.file("edited-review.pdf")
        try waitForReviewCopy(in: workspace, of: tab, review: review, state: state, to: output)
        let saved = try XCTUnwrap(PDFDocument(url: output))
        let exported = try ReviewRevisions(document: saved, requireVerifiedThreads: true)
        XCTAssertEqual(exported.visibleRemarks.map(\.text), ["New follow-up\nSecond line"])
        XCTAssertEqual(try Data(contentsOf: source), bytes)
    }

    func testReviewCatalogUpdatesClassicTrailerWithInlineDictionary() throws {
        let original = fixture(pages: 2, pageAnnotations: [
            [],
            ["<< /Type /Annot /Subtype /Text /Rect [65 80 87 102] /T (External author (/Annots [99 0 R])) /Contents (Other note) >>"],
        ])
        let raw = Data("trailer\n<<".utf8)
        let trailer = try XCTUnwrap(original.range(of: raw))
        var source = original
        source.replaceSubrange(0..<8, with: "%PDF-1.3".utf8)
        source.replaceSubrange(trailer, with: Data("trailer <<".utf8))
        let metadata = Data("""
            {"schema_version":2,"workspace":"d790ba9d-5414-4a2e-a004-55c338baabf1","current":1,
             "visible":true,"filter":"current","revisions":[{"id":1,"label":"Contrôle"}],"remarks":[]}
            """.utf8)
        let namePrefix = "dpdf-review:d790ba9d-5414-4a2e-a004-55c338baabf1:"
        let note = ReviewAssembly.Remark(kind: "Text", name: namePrefix + "1", text: "Contrôle §1", subject: "Review",
                                         flags: 4, bounds: CGRect(x: 125, y: 430, width: 22, height: 22), quad: [])
        let highlight = ReviewAssembly.Remark(kind: "Highlight", name: namePrefix + "2", text: "Inspect §2", subject: "Review",
                                              flags: 4, bounds: CGRect(x: 200, y: 400, width: 65, height: 20), quad: [
                                                CGPoint(x: 0, y: 20), CGPoint(x: 65, y: 20), .zero, CGPoint(x: 65, y: 0),
                                              ])
        let additions: [ReviewAssembly.ModelRemark] = [.init(page: 0, remark: note), .init(page: 1, remark: highlight)]
        let annotated = try ReviewCatalog.replacingMetadata(in: source, with: metadata, inserting: true,
                                                            adding: additions, pageCount: 2)
        XCTAssertTrue(annotated.starts(with: "%PDF-1.4".utf8))
        var current = source
        current.replaceSubrange(0..<8, with: "%PDF-1.7".utf8)
        let newer = try ReviewCatalog.replacingMetadata(in: current, with: metadata, inserting: true,
                                                         adding: additions, pageCount: 2)
        XCTAssertTrue(newer.starts(with: "%PDF-1.7".utf8))
        let notesOnly = try ReviewCatalog.replacingMetadata(in: source, with: metadata, inserting: true,
                                                             adding: [.init(page: 0, remark: note)], pageCount: 2)
        XCTAssertTrue(notesOnly.starts(with: "%PDF-1.3".utf8))
        XCTAssertThrowsError(try ReviewCatalog.replacingMetadata(in: source, with: metadata, inserting: true,
                                                                  adding: additions, pageCount: 1))
        let document = try XCTUnwrap(PDFDocument(data: annotated))
        let nameKey = PDFAnnotationKey(rawValue: "/NM")
        for (index, expected) in [(0, note), (1, highlight)] {
            let item = try XCTUnwrap(document.page(at: index)?.annotations.last)
            XCTAssertEqual(item.value(forAnnotationKey: nameKey) as? String, expected.name)
            XCTAssertEqual(item.type, expected.kind)
            XCTAssertEqual(item.contents, expected.text)
            XCTAssertTrue(item.shouldPrint)
        }
        let markup = try XCTUnwrap(document.page(at: 1)?.annotations.last)
        XCTAssertEqual(markup.quadrilateralPoints?.count, 4)
        XCTAssertTrue(markup.hasAppearanceStream)
        XCTAssertEqual(document.page(at: 1)?.annotations.first?.userName, "External author (/Annots [99 0 R])")
        let review = try ReviewRevisions(document: document)
        XCTAssertEqual(review.revisions.map(\.label), ["Contrôle"])
        XCTAssertEqual(review.state.filter, .current)
        XCTAssertEqual(document.pageCount, 2)
        XCTAssertEqual(document.outlineRoot?.child(at: 0)?.label, "Last clause")
        let clean = try XCTUnwrap(PDFDocument(data: ReviewCatalog.removingMetadata(in: annotated)))
        XCTAssertFalse(ReviewRevisions.hasMetadata(in: clean))
        XCTAssertEqual(clean.string, document.string)
        XCTAssertEqual(clean.outlineRoot?.child(at: 0)?.label, "Last clause")
    }

    func testNativeReviewAuthoringExportsRemarksAndRevisionsWithoutChangingSources() throws {
        try checkReviewAuthoringAndMixedExports(tool: nil)
    }

    func testAutomaticReviewRevisionNamesSkipExistingLabels() throws {
        let view = PDFView()
        let document = try XCTUnwrap(PDFDocument(data: fixture(pages: 1)))
        view.document = document
        let review = try ReviewRevisions(document: document, newWorkspace: UUID())
        try review.addRevision(label: "Revision 4", to: view)
        try review.addRevision(label: "Revision 5", to: view)
        try review.addRevision(label: "  ", to: view)
        XCTAssertEqual(review.revisions.map(\.label), ["Revision 1", "Revision 4", "Revision 5", "Revision 6"])
        XCTAssertEqual(review.state.current, 4)
    }

    func testReviewMetadataLimitPreservesDraftAndAllowsRetry() throws {
        let workspace = UUID().uuidString.lowercased()
        let bounds = ["x": 0.1, "y": 0.1, "width": 0.1, "height": 0.1]
        var remarks: [[String: Any]] = (1...300).map { id in
            ["id": id, "page": 0, "revision": 1, "kind": "note", "bounds": bounds, "text": ""]
        }
        var model: [String: Any] = ["schema_version": 2, "workspace": workspace, "current": 1,
                                    "visible": true, "filter": "all", "revisions": [["id": 1, "label": "Revision 1"]],
                                    "remarks": remarks]
        let limit = 1024 * 1024
        var remaining = limit - (try JSONSerialization.data(withJSONObject: model)).count
        for index in remarks.indices {
            let count = min(remaining, 4096)
            remarks[index]["text"] = String(repeating: "a", count: count)
            remaining -= count
        }
        model["remarks"] = remarks
        let encoded = try JSONSerialization.data(withJSONObject: model)
        XCTAssertEqual(encoded.count, limit)
        let json = String(decoding: encoded, as: UTF8.self)
        let text = try XCTUnwrap(remarks[0]["text"] as? String)
        let data = fixture(pages: 1, pageAnnotations: [[
            "<< /Type /Annot /Subtype /Text /Rect [80 80 100 100] /NM (dpdf-review:\(workspace):1) /Contents (\(text)) >>",
            "<< /Type /Annot /Subtype /Text /Rect [120 80 140 100] /NM (dpdf-review:\(workspace):300) /Contents () >>",
        ]], catalogEntries: " /dPDFReview (\(json))")
        let view = PDFView()
        let document = try XCTUnwrap(PDFDocument(data: data))
        view.document = document
        let review = try ReviewRevisions(document: document)
        let previousState = review.state
        let last = try XCTUnwrap(review.visibleRemarks.first { $0.id == 300 })
        func checkSizeError(_ error: Error) {
            guard case ReviewError.metadataTooLarge = error else { return XCTFail("Unexpected error: \(error)") }
        }
        XCTAssertThrowsError(try review.addRevision(label: "Too large", to: view)) { checkSizeError($0) }
        XCTAssertThrowsError(try review.editRemark(last, replacingText: "New text", in: view)) { checkSizeError($0) }
        XCTAssertEqual(review.state, previousState)
        XCTAssertEqual(review.revisions.count, 1)
        XCTAssertEqual(review.visibleRemarks.first { $0.id == last.id }?.text, "")
        XCTAssertFalse(review.canUndo)
        XCTAssertNil(try review.checkpoint())

        let first = try XCTUnwrap(review.visibleRemarks.first { $0.id == 1 })
        try review.editRemark(first, replacingText: "Shorter text", in: view)
        try review.editRemark(last, replacingText: "New text", in: view)
        try review.addRevision(label: "Fits now", to: view)
        XCTAssertEqual(review.visibleRemarks.first { $0.id == last.id }?.text, "New text")
        XCTAssertEqual(review.revisions.map(\.label), ["Revision 1", "Fits now"])
    }

    func testMixedReviewAndStampExportPreservesOriginalPDFStreams() throws {
        try checkReviewAuthoringAndMixedExports(tool: qpdfTool())
    }

    func testMixedReviewExportPreservesScannedPageAndJPEGWithSignatureAndStamp() throws {
        let directory = try TestDirectory()
        let tool = try qpdfTool()
        let canvas = try XCTUnwrap(CGContext(data: nil, width: 120, height: 80, bitsPerComponent: 8,
                                             bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        canvas.setFillColor(red: 0.9, green: 0.87, blue: 0.8, alpha: 1)
        canvas.fill(CGRect(x: 0, y: 0, width: 120, height: 80))
        canvas.setFillColor(red: 0.16, green: 0.14, blue: 0.1, alpha: 1)
        canvas.fill(CGRect(x: 14, y: 60, width: 90, height: 3))
        canvas.fill(CGRect(x: 14, y: 47, width: 74, height: 3))
        let image = try XCTUnwrap(canvas.makeImage())
        let encoded = NSMutableData()
        let encoder = try XCTUnwrap(CGImageDestinationCreateWithData(encoded, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(encoder, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(encoder))
        let jpeg = encoded as Data
        let scan = directory.file("scan.jpg")
        try jpeg.write(to: scan)
        let captured = directory.file("captured.pdf")
        let flat = directory.file("flat.pdf")
        let input = directory.file("scanned.pdf")
        let snapshot = try PageInput(url: scan).editingSnapshot(photoSize: CGSize(width: 612, height: 792),
                                                               allowReviewMetadata: false)
        try snapshot.bytes.write(to: captured)
        try PageAssembly.run(tool, arguments: [captured.path, "--stream-data=uncompress", flat.path])
        let structure = try PageAssembly.DocumentMetadata(from: flat, into: directory.file("flat.json"),
                                                          tool: tool, includeStreams: true)
        let pageInfo = try XCTUnwrap(structure.pages.first)
        let pageReference = try XCTUnwrap(pageInfo["object"] as? String)
        var pageDictionary = try XCTUnwrap(try structure.object(pageReference) as? [String: Any])
        let originalResources = try XCTUnwrap(pageDictionary["/Resources"])
        let parentReference = try XCTUnwrap(pageDictionary["/Parent"] as? String)
        var parent = try XCTUnwrap(try structure.object(parentReference) as? [String: Any])
        let operators = try XCTUnwrap(try rawStreams(at: flat, in: directory, tool: tool).first)
        var inner = Data("% OriginalScanForm\n".utf8)
        for encodedStream in operators {
            inner.append(try XCTUnwrap(Data(base64Encoded: encodedStream)))
            inner.append(0x0a)
        }
        let highest = try XCTUnwrap(structure.header["maxobjectid"] as? Int)
        let innerReference = "\(highest + 1) 0 R"
        let outerReference = "\(highest + 2) 0 R"
        let contentReference = "\(highest + 3) 0 R"
        let maskReference = "\(highest + 4) 0 R"
        let patternReference = "\(highest + 5) 0 R"
        let profileReference = "\(highest + 6) 0 R"
        let thumbnailReference = "\(highest + 7) 0 R"
        let metadataReference = "\(highest + 8) 0 R"
        let tileContentReference = "\(highest + 9) 0 R"
        let pieceReference = "\(highest + 10) 0 R"
        let outputProfileReference = "\(highest + 11) 0 R"
        let pieceData = Data("OriginalPieceData".utf8)
        let colorSpace = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        var profile = try XCTUnwrap(colorSpace.copyICCData()) as Data
        XCTAssertGreaterThanOrEqual(profile.count, 128)
        // ICC bytes 48 through 51 hold the device manufacturer signature.
        // Give the fixture a unique signature that the fault injector can replace in place.
        profile.replaceSubrange(48..<52, with: Data("dP55".utf8))
        var outputProfile = profile
        outputProfile.replaceSubrange(48..<52, with: Data("dP65".utf8))
        let pattern = Data("% OriginalTileInk\n0 0 0 rg 0 0 4 4 re f\n".utf8)
        let thumbnail = Data("PageThumbRGB".utf8)
        let pageMetadata = Data("""
            <x:xmpmeta xmlns:x="adobe:ns:meta/">
              <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
                <rdf:Description rdf:about="" xmlns:dc="http://purl.org/dc/elements/1.1/" dc:description="OriginalPageXMP"/>
              </rdf:RDF>
            </x:xmpmeta>
            """.utf8)
        let scanReference = try XCTUnwrap((pageInfo["images"] as? [[String: Any]])?.first?["object"] as? String)
        let scanKey = "obj:" + scanReference
        var scanRecord = try XCTUnwrap(structure.objects[scanKey] as? [String: Any])
        var scanStream = try XCTUnwrap(scanRecord["stream"] as? [String: Any])
        var scanDictionary = try XCTUnwrap(scanStream["dict"] as? [String: Any])
        XCTAssertEqual(scanDictionary["/Width"] as? Int, 120)
        XCTAssertEqual(scanDictionary["/Height"] as? Int, 80)
        scanDictionary["/SMask"] = maskReference
        scanStream["dict"] = scanDictionary
        scanRecord["stream"] = scanStream
        var mask = Data("OriginalScanMask".utf8)
        mask.append(Data(repeating: 255, count: 120 * 80 - mask.count))
        func stream(_ data: Data, dictionary: [String: Any]) -> [String: Any] {
            ["stream": ["dict": dictionary, "data": data.base64EncodedString()]]
        }
        func form(_ data: Data, resources: Any) -> [String: Any] {
            stream(data, dictionary: ["/Type": "/XObject", "/Subtype": "/Form",
                                      "/BBox": [0, 0, 612, 792], "/Resources": resources])
        }
        pageDictionary.removeValue(forKey: "/Resources")
        pageDictionary["/Contents"] = [contentReference, tileContentReference]
        pageDictionary["/Group"] = ["/S": "/Transparency", "/CS": ["/ICCBased", profileReference]]
        pageDictionary["/Thumb"] = thumbnailReference
        pageDictionary["/Metadata"] = metadataReference
        pageDictionary["/PieceInfo"] = ["/ReviewFixture": ["/LastModified": "u:D:20260101000000Z", "/Private": pieceReference]]
        pageDictionary["/LastModified"] = "u:D:20260101000000Z"
        parent["/Resources"] = ["/XObject": ["/Outer": outerReference], "/Pattern": ["/Tile": patternReference]]
        let trailer = try XCTUnwrap(structure.objects["trailer"] as? [String: Any])
        let trailerValue = try XCTUnwrap(trailer["value"] as? [String: Any])
        let catalogReference = try XCTUnwrap(trailerValue["/Root"] as? String)
        var catalog = try XCTUnwrap(try structure.object(catalogReference) as? [String: Any])
        catalog["/OutputIntents"] = [[
            "/Type": "/OutputIntent", "/S": "/GTS_PDFX", "/OutputConditionIdentifier": "u:Fixture sRGB",
            "/DestOutputProfile": outputProfileReference,
        ]]
        let objects: [String: Any] = [
            "obj:" + catalogReference: ["value": catalog],
            "obj:" + pageReference: ["value": pageDictionary],
            "obj:" + parentReference: ["value": parent],
            "obj:" + innerReference: form(inner, resources: originalResources),
            "obj:" + outerReference: form(Data("/Inner Do\n".utf8), resources: ["/XObject": ["/Inner": innerReference]]),
            "obj:" + contentReference: stream(Data("/Outer Do\n".utf8), dictionary: [:]),
            "obj:" + tileContentReference: stream(Data("q /Pattern cs /Tile scn 10 10 16 16 re f Q\n".utf8), dictionary: [:]),
            scanKey: scanRecord,
            "obj:" + maskReference: stream(mask, dictionary: [
                "/Type": "/XObject", "/Subtype": "/Image", "/Width": 120, "/Height": 80,
                "/ColorSpace": "/DeviceGray", "/BitsPerComponent": 8,
            ]),
            "obj:" + patternReference: stream(pattern, dictionary: [
                "/Type": "/Pattern", "/PatternType": 1, "/PaintType": 1, "/TilingType": 1,
                "/BBox": [0, 0, 8, 8], "/XStep": 8, "/YStep": 8, "/Resources": [:],
            ]),
            "obj:" + profileReference: stream(profile, dictionary: ["/N": 3, "/Alternate": "/DeviceRGB"]),
            "obj:" + outputProfileReference: stream(outputProfile, dictionary: ["/N": 3]),
            "obj:" + thumbnailReference: stream(thumbnail, dictionary: [
                "/Type": "/XObject", "/Subtype": "/Image", "/Width": 4, "/Height": 1,
                "/ColorSpace": "/DeviceRGB", "/BitsPerComponent": 8,
            ]),
            "obj:" + metadataReference: stream(pageMetadata, dictionary: ["/Type": "/Metadata", "/Subtype": "/XML"]),
            "obj:" + pieceReference: stream(pieceData, dictionary: [:]),
        ]
        let patch = directory.file("nested-scan.json")
        try JSONSerialization.data(withJSONObject: ["qpdf": [structure.header, objects]],
                                   options: .withoutEscapingSlashes).write(to: patch)
        try PageAssembly.run(tool, arguments: [flat.path, "--update-from-json=" + patch.path,
                                               "--stream-data=preserve", input.path])
        let sourceBytes = try Data(contentsOf: input)
        XCTAssertNotNil(sourceBytes.range(of: jpeg))
        XCTAssertNotNil(sourceBytes.range(of: inner))
        XCTAssertNotNil(sourceBytes.range(of: outputProfile))
        let inputStreams = try rawStreams(at: input, in: directory, tool: tool)
        XCTAssertEqual(inputStreams.map(\.count), [2])
        func checkEmbeddedPageStreams(in pdf: URL) throws {
            let metadata = try PageAssembly.DocumentMetadata(from: pdf, into: directory.file(pdf.lastPathComponent + ".json"),
                                                             tool: tool, includeStreams: true)
            let page = try XCTUnwrap(metadata.pages.first?["object"] as? String)
            let dictionary = try XCTUnwrap(try metadata.object(page) as? [String: Any])
            let pieceInfo = try XCTUnwrap(dictionary["/PieceInfo"] as? [String: [String: Any]])
            let streams = [("/Thumb", dictionary["/Thumb"], thumbnail),
                           ("/Metadata", dictionary["/Metadata"], pageMetadata),
                           ("/PieceInfo", pieceInfo["/ReviewFixture"]?["/Private"], pieceData)]
            for (key, value, original) in streams {
                let reference = try XCTUnwrap(value as? String)
                let record = try XCTUnwrap(metadata.objects["obj:" + reference] as? [String: Any])
                let stream = try XCTUnwrap(record["stream"] as? [String: Any])
                XCTAssertEqual(stream["data"] as? String, original.base64EncodedString(), "\(pdf.lastPathComponent) \(key)")
            }
        }
        try checkEmbeddedPageStreams(in: input)

        let rewriteLog = directory.file("rewrites.log")
        let recompress = directory.file("recompress")
        let changeForm = directory.file("change-form")
        let changeMask = directory.file("change-mask")
        let changePattern = directory.file("change-pattern")
        let changeProfile = directory.file("change-profile")
        let changeThumbnail = directory.file("change-thumbnail")
        let changeMetadata = directory.file("change-metadata")
        let changePieceData = directory.file("change-piece-data")
        let changeOutputProfile = directory.file("change-output-profile")
        let loggingTool = directory.file("qpdf")
        let script = """
            #!/bin/sh
            updated=
            for arg in "$@"; do
                case "$arg" in --update-from-json=*) updated=1; echo updated >> "\(rewriteLog.path)";; esac
                output="$arg"
            done
            if [ -n "$updated" ] && [ -f "\(recompress.path)" ]; then
                "\(tool.path)" "$@" || exit $?
                "\(tool.path)" "$output" --stream-data=compress "$output.recompressed" || exit $?
                exec mv "$output.recompressed" "$output"
            fi
            if [ -n "$updated" ] && [ -f "\(changeForm.path)" ]; then
                "\(tool.path)" "$@" || exit $?
                exec /usr/bin/perl -pi -e 's/OriginalScanForm/ModifiedScanForm/' "$output"
            fi
            if [ -n "$updated" ] && [ -f "\(changeMask.path)" ]; then
                "\(tool.path)" "$@" || exit $?
                exec /usr/bin/perl -pi -e 's/OriginalScanMask/ModifiedScanMask/' "$output"
            fi
            if [ -n "$updated" ] && [ -f "\(changePattern.path)" ]; then
                "\(tool.path)" "$@" || exit $?
                exec /usr/bin/perl -pi -e 's/OriginalTileInk/ModifiedTileInk/' "$output"
            fi
            if [ -n "$updated" ] && [ -f "\(changeProfile.path)" ]; then
                "\(tool.path)" "$@" || exit $?
                exec /usr/bin/perl -pi -e 's/dP55/dP56/' "$output"
            fi
            if [ -n "$updated" ] && [ -f "\(changeThumbnail.path)" ]; then
                "\(tool.path)" "$@" || exit $?
                exec /usr/bin/perl -pi -e 's/PageThumbRGB/FakeThumbRGB/' "$output"
            fi
            if [ -n "$updated" ] && [ -f "\(changeMetadata.path)" ]; then
                "\(tool.path)" "$@" || exit $?
                exec /usr/bin/perl -pi -e 's/OriginalPageXMP/ModifiedPageXMP/' "$output"
            fi
            if [ -n "$updated" ] && [ -f "\(changePieceData.path)" ]; then
                "\(tool.path)" "$@" || exit $?
                exec /usr/bin/perl -pi -e 's/OriginalPieceData/ModifiedPieceData/' "$output"
            fi
            if [ -n "$updated" ] && [ -f "\(changeOutputProfile.path)" ]; then
                "\(tool.path)" "$@" || exit $?
                exec /usr/bin/perl -pi -e 's/dP65/dP66/' "$output"
            fi
            exec "\(tool.path)" "$@"
            """
        try Data(script.utf8).write(to: loggingTool)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: loggingTool.path)
        let source = try OpenedPDF(url: input, protectedPDFTool: loggingTool)
        let workspace = Workspace()
        let tab = try workspace.addTab(source)
        defer { workspace.window.orderOut(nil) }
        let page = try XCTUnwrap(source.document.page(at: 0))
        XCTAssertTrue(page.string?.isEmpty ?? true)
        let review = try tab.review.get()
        try review.addRemark(kind: .note, text: "Scanned original", rectangle: CGRect(x: 48, y: 480, width: 24, height: 24),
                             on: page, to: tab.view)
        let labels = ["Signature", "Stamp"]
        for (index, label) in labels.enumerated() {
            let mark = PDFMark(image: image, label: label, widthMM: 29, opacity: 0.8,
                               center: CGPoint(x: 0.25 + 0.5 * Double(index), y: 0.4))
            try tab.addMark(mark, pageIndex: 0, sourcePage: page, protecting: [])
        }
        let output = directory.file("review-and-marks.pdf")
        let previousCopy = Data("existing destination".utf8)
        try previousCopy.write(to: output)
        try Data().write(to: changeForm)
        XCTAssertThrowsError(try waitForReviewCopy(in: workspace, of: tab, review: review, state: review.state, to: output)) {
            guard case ReviewError.verificationFailed(.pageStreams) = $0 else {
                return XCTFail("Expected verification to reject a changed nested form stream, got \($0)")
            }
        }
        XCTAssertEqual(try Data(contentsOf: output), previousCopy)
        try FileManager.default.removeItem(at: changeForm)
        try Data().write(to: changeMask)
        do {
            try waitForReviewCopy(in: workspace, of: tab, review: review, state: review.state, to: output)
            XCTFail("Published a copy with a changed scan mask")
            return
        } catch ReviewError.verificationFailed(.pageStreams) {
            XCTAssertEqual(try Data(contentsOf: output), previousCopy)
        }
        XCTAssertEqual(tab.marks.count, 2)
        XCTAssertEqual(review.visibleRemarks.map(\.text), ["Scanned original"])
        try FileManager.default.removeItem(at: changeMask)
        try Data().write(to: changePattern)
        do {
            try waitForReviewCopy(in: workspace, of: tab, review: review, state: review.state, to: output)
            XCTFail("Published a copy with a changed page tiling pattern")
            return
        } catch ReviewError.verificationFailed(.pageStreams) {
            XCTAssertEqual(try Data(contentsOf: output), previousCopy)
            XCTAssertEqual(tab.marks.count, 2)
            XCTAssertEqual(review.visibleRemarks.map(\.text), ["Scanned original"])
        }
        try FileManager.default.removeItem(at: changePattern)
        try Data().write(to: changeProfile)
        XCTAssertThrowsError(try waitForReviewCopy(in: workspace, of: tab, review: review, state: review.state, to: output)) {
            guard case ReviewError.verificationFailed(.pageStreams) = $0 else {
                return XCTFail("Expected verification to reject a changed page transparency group profile, got \($0)")
            }
        }
        XCTAssertEqual(try Data(contentsOf: output), previousCopy)
        XCTAssertEqual(tab.marks.count, 2)
        XCTAssertEqual(review.visibleRemarks.map(\.text), ["Scanned original"])
        try FileManager.default.removeItem(at: changeProfile)
        for (marker, stream) in [(changeThumbnail, "page thumbnail"), (changeMetadata, "page metadata"),
                                 (changePieceData, "page piece data"), (changeOutputProfile, "document output profile")] {
            try Data().write(to: marker)
            XCTAssertThrowsError(try waitForReviewCopy(in: workspace, of: tab, review: review, state: review.state, to: output)) {
                guard case ReviewError.verificationFailed(.pageStreams) = $0 else {
                    return XCTFail("Expected verification to reject changed \(stream), got \($0)")
                }
            }
            XCTAssertEqual(try Data(contentsOf: output), previousCopy)
            XCTAssertEqual(tab.marks.count, 2)
            XCTAssertEqual(review.visibleRemarks.map(\.text), ["Scanned original"])
            try FileManager.default.removeItem(at: marker)
        }
        try Data().write(to: recompress)
        XCTAssertThrowsError(try waitForReviewCopy(in: workspace, of: tab, review: review, state: review.state, to: output)) {
            guard case ReviewError.verificationFailed(.pageStreams) = $0 else {
                return XCTFail("Expected verification to reject rewritten page streams, got \($0)")
            }
        }
        XCTAssertEqual(try Data(contentsOf: output), previousCopy)
        XCTAssertEqual(try Data(contentsOf: input), sourceBytes)
        try FileManager.default.removeItem(at: recompress)
        try FileManager.default.removeItem(at: rewriteLog)
        try waitForReviewCopy(in: workspace, of: tab, review: review, state: review.state, to: output)
        XCTAssertEqual(try String(contentsOf: rewriteLog, encoding: .utf8), "updated\n")
        let result = try OpenedPDF(url: output, protectedPDFTool: tool)
        XCTAssertEqual(try ReviewRevisions(document: result.document).visibleRemarks.map(\.text), ["Scanned original"])
        let annotations = try XCTUnwrap(result.document.page(at: 0)?.annotations)
        let stamps = annotations.filter { $0.type == "Stamp" }
        XCTAssertEqual(stamps.compactMap(\.contents), labels)
        XCTAssertTrue(stamps.allSatisfy { $0.hasAppearanceStream && $0.shouldPrint })
        let rendered = try XCTUnwrap(result.document.page(at: 0)?.thumbnail(
            of: CGSize(width: 306, height: 396), for: .cropBox))
        XCTAssertFalse(rendered.representations.isEmpty)

        let clean = directory.file("clean-with-marks.pdf")
        let filtered = directory.file("filtered-with-marks.pdf")
        let savedReview = try ReviewRevisions(document: result.document)
        let wrappedResult = try OpenedPDF(url: output, protectedPDFTool: loggingTool)
        try Data().write(to: recompress)
        let withoutQPDF = try OpenedPDF(url: output, protectedPDFTool: directory.file("missing-qpdf"))
        for (destination, isClean) in [(clean, true), (filtered, false)] {
            try previousCopy.write(to: destination)
            for input in [wrappedResult, withoutQPDF] {
                XCTAssertThrowsError(try {
                    if isClean {
                        try ReviewRevisions.writeCleanCopy(of: input, to: destination, protecting: [source.source])
                    } else {
                        try ReviewRevisions.writeCopy(of: input, with: savedReview.state, to: destination,
                                                      protecting: [source.source])
                    }
                }()) { error in
                    if input === wrappedResult, case ReviewError.verificationFailed(.pageStreams) = error { return }
                    if input === withoutQPDF, case ReviewError.streamPreservationUnavailable = error { return }
                    XCTFail("Unexpected re-export error: \(error)")
                }
                XCTAssertEqual(try Data(contentsOf: destination), previousCopy)
            }
        }
        try FileManager.default.removeItem(at: recompress)
        try ReviewRevisions.writeCleanCopy(of: result, to: clean, protecting: [source.source])
        try ReviewRevisions.writeCopy(of: result, with: savedReview.state, to: filtered, protecting: [source.source])
        let cleanPDF = try XCTUnwrap(PDFDocument(url: clean))
        XCTAssertFalse(ReviewRevisions.hasMetadata(in: cleanPDF))
        XCTAssertEqual(cleanPDF.page(at: 0)?.annotations.compactMap(\.contents), labels)
        let filteredPDF = try XCTUnwrap(PDFDocument(url: filtered))
        XCTAssertEqual(try ReviewRevisions(document: filteredPDF).visibleRemarks.map(\.text), ["Scanned original"])
        for copy in [output, clean, filtered] {
            XCTAssertEqual(try rawStreams(at: copy, in: directory, tool: tool), inputStreams)
            let bytes = try Data(contentsOf: copy)
            XCTAssertNotNil(bytes.range(of: jpeg))
            XCTAssertNotNil(bytes.range(of: inner))
            XCTAssertNotNil(bytes.range(of: mask))
            XCTAssertNotNil(bytes.range(of: pattern))
            XCTAssertNotNil(bytes.range(of: profile))
            XCTAssertNotNil(bytes.range(of: outputProfile))
            try checkEmbeddedPageStreams(in: copy)
        }
        XCTAssertEqual(try Data(contentsOf: input), sourceBytes)
        XCTAssertEqual(try Data(contentsOf: scan), jpeg)
    }

    private func checkReviewAuthoringAndMixedExports(tool: URL?) throws {
        _ = NSApplication.shared
        let directory = try TestDirectory()
        let input = directory.file("source.pdf")
        let other = directory.file("open.pdf")
        let fixtureBytes = fixture(pages: 2, rotations: true)
        if let tool {
            let raw = directory.file("uncompressed.pdf")
            try fixtureBytes.write(to: raw)
            try PageAssembly.run(tool, arguments: [raw.path, "--stream-data=compress", input.path])
        } else {
            try fixtureBytes.write(to: input)
        }
        let bytes = try Data(contentsOf: input)
        try fixture(pages: 1).write(to: other)
        let otherBytes = try Data(contentsOf: other)
        let workspace = Workspace()
        let exporter = tool ?? directory.file("missing-qpdf")
        _ = try workspace.addTab(OpenedPDF(url: input, protectedPDFTool: exporter))
        openAndWait([other], in: workspace)
        defer { workspace.window.orderOut(nil) }
        let tab = try XCTUnwrap(workspace.tabs.first)
        let otherTab = try XCTUnwrap(workspace.tabs.last)
        workspace.select(tab)
        tab.fit(.page)
        tab.go(to: 2)
        workspace.window.displayIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        let page = try XCTUnwrap(tab.opened.document.page(at: 1))
        let review = try tab.review.get()
        try review.addRevision(label: "Révision de contrôle", to: tab.view)
        XCTAssertEqual(review.state.current, 2)
        XCTAssertThrowsError(try review.addRevision(label: "Révision de contrôle", to: tab.view))

        func mouse(_ type: NSEvent.EventType, at point: CGPoint) throws -> NSEvent {
            let location = tab.view.convert(tab.view.convert(point, from: page), to: nil)
            return try XCTUnwrap(NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
                                                    timestamp: 0, windowNumber: workspace.window.windowNumber,
                                                    context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }
        func drag(_ kind: ReviewRevisions.Kind, _ text: String, from start: CGPoint, to end: CGPoint) throws {
            try workspace.armReviewPlacement(kind, contents: text, tab: tab, review: review)
            try workspace.window.sendEvent(mouse(.leftMouseDown, at: start))
            try workspace.window.sendEvent(mouse(.leftMouseDragged, at: end))
            try workspace.window.sendEvent(mouse(.leftMouseUp, at: end))
        }

        try workspace.armReviewPlacement(.note, contents: "Cancelled", tab: tab, review: review)
        workspace.select(otherTab)
        workspace.select(tab)
        XCTAssertFalse(tab.view.cancelPageGesture())
        XCTAssertTrue(review.visibleRemarks.isEmpty)
        try workspace.armReviewPlacement(.note, contents: "Checked §2", tab: tab, review: review)
        try workspace.window.sendEvent(mouse(.leftMouseDown, at: CGPoint(x: 125, y: 430)))
        try drag(.highlight, "Read", from: CGPoint(x: 200, y: 400), to: CGPoint(x: 265, y: 420))
        try drag(.underline, "Verify", from: CGPoint(x: 300, y: 405), to: CGPoint(x: 360, y: 430))
        XCTAssertEqual(review.visibleRemarks.map(\.text), ["Checked §2", "Read", "Verify"])
        workspace.undoReviewEdit()
        XCTAssertEqual(review.visibleRemarks.map(\.text), ["Checked §2", "Read"])
        workspace.redoReviewEdit()
        XCTAssertEqual(review.visibleRemarks.map(\.text), ["Checked §2", "Read", "Verify"])

        let canvas = try XCTUnwrap(CGContext(data: nil, width: 40, height: 20, bitsPerComponent: 8,
                                             bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        canvas.setFillColor(NSColor.systemBlue.cgColor)
        canvas.fill(CGRect(x: 0, y: 0, width: 40, height: 20))
        let signature = PDFMark(image: try XCTUnwrap(canvas.makeImage()), label: "Signature", widthMM: 29,
                                heightMM: 22, opacity: 1, center: CGPoint(x: 0.6, y: 0.4))
        try tab.addMark(signature, pageIndex: 1, sourcePage: page, protecting: [otherTab.opened.source])
        let clean = directory.file("clean-marked.pdf")
        let output = directory.file("reviewed.pdf")
        XCTAssertThrowsError(try waitForReviewCopy(in: workspace, of: tab, review: review, state: review.state, to: other))
        XCTAssertTrue(tab.hasReviewDraft)
        XCTAssertEqual(tab.marks.count, 1)
        if tool == nil {
            try otherBytes.write(to: clean)
            for (destination, removeReview) in [(output, false), (clean, true)] {
                XCTAssertThrowsError(try waitForReviewCopy(in: workspace, of: tab, review: review,
                                                           state: review.state, clean: removeReview, to: destination)) {
                    guard case ReviewError.streamPreservationUnavailable = $0 else {
                        return XCTFail("Expected stream-preserving export to require qpdf, got \($0)")
                    }
                }
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
            XCTAssertEqual(try Data(contentsOf: clean), otherBytes)
            XCTAssertTrue(tab.hasReviewDraft)
            XCTAssertEqual(tab.marks.count, 1)
            tab.clearMarks()
        } else {
            try waitForReviewCopy(in: workspace, of: tab, review: review, state: review.state, clean: true, to: clean)
            XCTAssertTrue(tab.hasReviewDraft)
            XCTAssertEqual(tab.marks.count, 1)
            let cleanCopy = try OpenedPDF(url: clean)
            XCTAssertFalse(ReviewRevisions.hasMetadata(in: cleanCopy.document))
            XCTAssertEqual(cleanCopy.document.page(at: 1)?.annotations.map(\.type), ["Stamp"])
            workspace.select(tab)
        }
        try waitForReviewCopy(in: workspace, of: tab, review: review, state: review.state, to: output)
        XCTAssertFalse(tab.hasReviewDraft)
        XCTAssertTrue(tab.marks.isEmpty)
        XCTAssertFalse(review.canUndo)
        XCTAssertEqual(tab.savedCopy, output)
        XCTAssertEqual(workspace.active?.pageNumber, 2)
        let saved = try OpenedPDF(url: output)
        let loaded = try ReviewRevisions(document: saved.document, requireVerifiedThreads: true)
        XCTAssertEqual(loaded.revisions.map(\.label), ["Revision 1", "Révision de contrôle"])
        XCTAssertEqual(loaded.state.current, 2)
        XCTAssertEqual(loaded.visibleRemarks.map(\.text), ["Checked §2", "Read", "Verify"])
        XCTAssertEqual(loaded.visibleRemarks.map(\.pageNumber), [2, 2, 2])
        let savedPage = try XCTUnwrap(saved.document.page(at: 1))
        let marks = savedPage.annotations
        XCTAssertEqual(marks.map(\.type), ["Text", "Highlight", "Underline"] + (tool == nil ? [] : ["Stamp"]))
        XCTAssertTrue(marks.allSatisfy(\.shouldPrint))
        XCTAssertEqual(marks[1].quadrilateralPoints?.count, 4)
        XCTAssertEqual(marks[2].quadrilateralPoints?.count, 4)
        if tool != nil {
            XCTAssertTrue(marks[3].hasAppearanceStream)
        }
        XCTAssertTrue(try Data(contentsOf: output).starts(with: "%PDF-1.4".utf8))
        try checkRenderedReviewMarkup(on: savedPage, annotations: marks[1...2])
        XCTAssertEqual(marks[1].bounds.minX, 200, accuracy: 0.1)
        XCTAssertEqual(marks[1].bounds.maxY, 420, accuracy: 0.1)
        let catalog = try XCTUnwrap(saved.document.documentRef?.catalog)
        var metadata: CGPDFStringRef?
        XCTAssertTrue(CGPDFDictionaryGetString(catalog, "dPDFReview", &metadata))
        let metadataString = try XCTUnwrap(CGPDFStringCopyTextString(try XCTUnwrap(metadata))) as String
        let model = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(metadataString.utf8)) as? [String: Any])
        let entries = try XCTUnwrap(model["remarks"] as? [[String: Any]])
        let area = try XCTUnwrap(entries[1]["bounds"] as? [String: Double])
        XCTAssertEqual(try XCTUnwrap(area["x"]), (400 - 22) / 748, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(area["y"]), (200 - 18) / 576, accuracy: 0.001)
        if let tool {
            let markedAgain = directory.file("reviewed-with-stamp.pdf")
            let reviewedTab = try workspace.addTab(OpenedPDF(url: output, protectedPDFTool: tool))
            try waitForMarkedCopy(in: workspace, of: reviewedTab, appending: PlacedPDFMark(mark: signature, pageIndex: 1),
                                  to: markedAgain)
            let secondCopy = try OpenedPDF(url: markedAgain)
            XCTAssertEqual(try ReviewRevisions(document: secondCopy.document).visibleRemarks.count, 3)
            XCTAssertEqual(secondCopy.document.page(at: 1)?.annotations.filter { $0.type == "Stamp" }.count, 2)
            let originalStreams = try rawStreams(at: input, in: directory, tool: tool)
            for copy in [clean, output, markedAgain] {
                XCTAssertEqual(try rawStreams(at: copy, in: directory, tool: tool), originalStreams)
            }
        }
        XCTAssertEqual(try Data(contentsOf: input), bytes)
        XCTAssertEqual(try Data(contentsOf: other), otherBytes)
    }

    private func checkRenderedReviewMarkup(on page: PDFPage, annotations: ArraySlice<PDFAnnotation>) throws {
        let pageRef = try XCTUnwrap(page.pageRef)
        var entries: CGPDFArrayRef?
        XCTAssertTrue(CGPDFDictionaryGetArray(try XCTUnwrap(pageRef.dictionary), "Annots", &entries))
        let array = try XCTUnwrap(entries)
        let raster = try ReaderRaster.render(page, width: 1000)
        defer { withExtendedLifetime(raster) {} }
        let pixels = try ReaderRaster.pixels(in: raster)
        let frame = CGRect(x: 0, y: 0, width: raster.width, height: raster.height)
        let crop = page.bounds(for: .cropBox)
        let sideways = page.rotation % 180 != 0
        let displayed = CGRect(x: 0, y: 0, width: sideways ? crop.height : crop.width,
                              height: sideways ? crop.width : crop.height)
        let scale = CGAffineTransform(scaleX: frame.width / displayed.width, y: frame.height / displayed.height)
        let transform = pageRef.getDrawingTransform(.cropBox, rect: displayed, rotate: 0, preserveAspectRatio: false)
            .concatenating(scale)
        for index in annotations.indices {
            let annotation = annotations[index]
            var raw: CGPDFDictionaryRef?
            var appearance: CGPDFDictionaryRef?
            var stream: CGPDFStreamRef?
            XCTAssertTrue(CGPDFArrayGetDictionary(array, index, &raw))
            XCTAssertTrue(CGPDFDictionaryGetDictionary(try XCTUnwrap(raw), "AP", &appearance))
            XCTAssertTrue(CGPDFDictionaryGetStream(try XCTUnwrap(appearance), "N", &stream))
            let normal = try XCTUnwrap(stream)
            var format = CGPDFDataFormat.raw
            let operators = try XCTUnwrap(CGPDFStreamCopyData(normal, &format)) as Data
            let isHighlight = annotation.type == "Highlight"
            XCTAssertTrue(String(decoding: operators, as: UTF8.self).contains(isHighlight ? "/Highlight gs" : "RG 1 w"))
            let bounds = annotation.bounds.applying(transform).integral.intersection(frame)
            XCTAssertFalse(bounds.isEmpty)
            guard !bounds.isEmpty else { continue }
            var colored = 0
            for y in (raster.height - Int(bounds.maxY))..<(raster.height - Int(bounds.minY)) {
                for x in Int(bounds.minX)..<Int(bounds.maxX) {
                    let offset = y * raster.bytesPerRow + x * 4
                    let red = Int(pixels[offset])
                    let green = Int(pixels[offset + 1])
                    let blue = Int(pixels[offset + 2])
                    if isHighlight ? red > 150 && green > 120 && red - blue > 28 : blue - red > 25 {
                        colored += 1
                    }
                }
            }
            XCTAssertGreaterThan(colored, 20, "\(annotation.type ?? "Markup") should draw within its bounds")
        }
    }

    func testReviewCopiesFilterOrRemoveOwnedThreadsAndKeepForeignAnnotations() throws {
        try checkReviewCopiesAndThreads(tool: nil)
    }

    func testQPDFReviewCopiesKeepThreadLinksAndOriginalPDFStreams() throws {
        try checkReviewCopiesAndThreads(tool: qpdfTool())
    }

    private func checkReviewCopiesAndThreads(tool: URL?) throws {
        let directory = try TestDirectory()
        let path = directory.file("review.pdf")
        let id = "58a7f023-3805-486d-bdb3-fcfd80e9c2ca"
        let metadata = """
        {"schema_version":2,"workspace":"\(id)","current":1,"visible":true,"filter":"all",
         "revisions":[{"id":1,"label":"Confidential review"}],
         "remarks":[{"id":1,"page":0,"revision":1,"kind":"note",
          "bounds":{"x":0.1,"y":0.2,"width":0.1,"height":0.1},"text":"Private root"}]}
        """
        let bytes = fixture(pages: 1, reviewMetadata: metadata, pageAnnotations: [[
            "<< /Type /Annot /Subtype /Text /Rect [45 430 70 455] /F 4 /NM (dpdf-review:\(id):1) /Popup 9 0 R /Contents (Private root) >>",
            "<< /Type /Annot /Subtype /Popup /Rect [72 430 200 550] /F 4 /Parent 8 0 R >>",
            "<< /Type /Annot /Subtype /Text /Rect [75 430 100 455] /F 4 /IRT 8 0 R /RT /R /Contents (Private reply) >>",
            "<< /Type /Annot /Subtype /Text /Rect [105 430 130 455] /F 4 /IRT 10 0 R /RT /R /Contents (Private nested reply) >>",
            "<< /Type /Annot /Subtype /Text /Rect [135 430 160 455] /F 4 /NM (dpdf-review:\(id):999) /Contents (Private orphan) >>",
            "<< /Type /Annot /Subtype /Text /Rect [165 430 190 455] /F 4 /NM (foreign) /Contents (Foreign root) >>",
            "<< /Type /Annot /Subtype /Text /Rect [195 430 220 455] /F 4 /IRT 13 0 R /RT /R /Contents (Foreign reply) >>",
        ]])
        try bytes.write(to: path)
        let source = try OpenedPDF(url: path, protectedPDFTool: tool)
        let hidden = ReviewState(current: 1, visible: false, filter: .all)
        let review = try ReviewRevisions(document: source.document)
        let view = PDFView()
        view.document = source.document
        review.apply(hidden, to: view)
        let annotations = try XCTUnwrap(source.document.page(at: 0)?.annotations)
        XCTAssertEqual(annotations.map(\.shouldDisplay), [false, false, false, false, true, true, true])
        review.apply(ReviewState(current: 1, visible: true, filter: .all), to: view)
        XCTAssertTrue(annotations.allSatisfy(\.shouldDisplay))

        let filteredPath = directory.file("filtered.pdf")
        try ReviewRevisions.writeCopy(of: source, with: hidden, to: filteredPath, protecting: [])
        let filtered = try OpenedPDF(url: filteredPath)
        let exported = try XCTUnwrap(filtered.document.page(at: 0)?.annotations)
        XCTAssertEqual(exported.map(\.shouldDisplay), [false, false, false, false, true, true, true])
        XCTAssertEqual(exported.map(\.shouldPrint), [false, false, false, false, true, true, true])
        XCTAssertEqual(try ReviewRevisions(document: filtered.document).count, 4)

        let remark = try XCTUnwrap(review.visibleRemarks.first)
        try review.editRemark(remark, replacingText: "Updated\nreview note", in: view)
        XCTAssertEqual(review.visibleRemarks.first?.text, "Updated\nreview note")
        XCTAssertEqual(annotations.first?.contents, "Updated\nreview note")
        let updatedPath = directory.file("updated.pdf")
        try ReviewRevisions.writeCopy(of: source, with: review.state, to: updatedPath, protecting: [], including: review)
        let updated = try OpenedPDF(url: updatedPath)
        let updatedReview = try ReviewRevisions(document: updated.document, requireVerifiedThreads: true)
        XCTAssertEqual(updatedReview.visibleRemarks.first?.text, "Updated\nreview note")
        XCTAssertEqual(updatedReview.count, 4)
        XCTAssertEqual(updated.document.page(at: 0)?.annotations[3].contents, "Private nested reply")

        try review.stepDraft(undoing: true, in: view)
        XCTAssertEqual(review.visibleRemarks.first?.text, "Private root")
        try review.editRemark(try XCTUnwrap(review.visibleRemarks.first), replacingText: nil, in: view)
        XCTAssertTrue(review.visibleRemarks.isEmpty)
        XCTAssertEqual(annotations.map(\.shouldDisplay), [false, false, false, false, true, true, true])
        let removedPath = directory.file("removed.pdf")
        try ReviewRevisions.writeCopy(of: source, with: review.state, to: removedPath, protecting: [], including: review)
        let removed = try OpenedPDF(url: removedPath)
        let removedReview = try ReviewRevisions(document: removed.document, requireVerifiedThreads: true)
        XCTAssertTrue(removedReview.visibleRemarks.isEmpty)
        XCTAssertEqual(removed.document.page(at: 0)?.annotations.compactMap(\.contents),
                       ["Private orphan", "Foreign root", "Foreign reply"])
        XCTAssertNil(try Data(contentsOf: removedPath).range(of: Data("Private reply".utf8)))
        try review.stepDraft(undoing: true, in: view)
        XCTAssertEqual(review.visibleRemarks.first?.text, "Private root")
        XCTAssertTrue(annotations.allSatisfy(\.shouldDisplay))

        let output = directory.file("clean.pdf")
        XCTAssertThrowsError(try ReviewRevisions.writeCleanCopy(of: source, to: path, protecting: []))
        try ReviewRevisions.writeCleanCopy(of: source, to: output, protecting: [])
        let clean = try OpenedPDF(url: output)
        XCTAssertFalse(ReviewRevisions.hasMetadata(in: clean.document))
        XCTAssertEqual(clean.document.page(at: 0)?.annotations.compactMap(\.contents), ["Foreign root", "Foreign reply"])
        let cleanPage = try XCTUnwrap(clean.document.page(at: 0)?.pageRef?.dictionary)
        var foreign: CGPDFArrayRef?
        XCTAssertTrue(CGPDFDictionaryGetArray(cleanPage, "Annots", &foreign))
        let foreignAnnotations = try XCTUnwrap(foreign)
        var root: CGPDFDictionaryRef?
        var reply: CGPDFDictionaryRef?
        var linkedRoot: CGPDFDictionaryRef?
        XCTAssertTrue(CGPDFArrayGetDictionary(foreignAnnotations, 0, &root))
        XCTAssertTrue(CGPDFArrayGetDictionary(foreignAnnotations, 1, &reply))
        XCTAssertTrue(CGPDFDictionaryGetDictionary(try XCTUnwrap(reply), "IRT", &linkedRoot))
        XCTAssertEqual(try XCTUnwrap(linkedRoot), try XCTUnwrap(root))
        XCTAssertEqual(clean.document.string, source.document.string)
        XCTAssertEqual(clean.document.outlineRoot?.child(at: 0)?.label, "Last clause")
        let cleanedBytes = try Data(contentsOf: output)
        XCTAssertNil(cleanedBytes.range(of: Data("/dPDFReview".utf8)))
        XCTAssertNil(cleanedBytes.range(of: Data("Private reply".utf8)))
        if let tool {
            let originalStreams = try rawStreams(at: path, in: directory, tool: tool)
            for copy in [filteredPath, updatedPath, removedPath, output] {
                XCTAssertEqual(try rawStreams(at: copy, in: directory, tool: tool), originalStreams)
            }
        }
        XCTAssertEqual(try Data(contentsOf: path), bytes)
    }

    func testPageAssemblyKeepsReviewOwnershipAlignedAfterPageEdits() throws {
        let directory = try TestDirectory()
        let tool = try qpdfTool()
        let workspace = "f1cb8170-5440-4c21-a231-9f934506be75"
        let prefix = "dpdf-review:\(workspace):"
        let metadata = """
            {"schema_version":2,"workspace":"\(workspace)","current":1,"visible":true,"filter":"current",
             "revisions":[{"id":1,"label":"Révision 1"},{"id":2,"label":"Follow-up"}],
             "remarks":[
               {"id":1,"page":0,"revision":1,"kind":"note","bounds":{"x":0.1,"y":0.2,"width":0.1,"height":0.1},"text":"First note"},
               {"id":2,"page":2,"revision":2,"kind":"highlight","bounds":{"x":0.1,"y":0.2,"width":0.1,"height":0.1},"text":"Other revision"}]}
            """
        let bytes = fixture(pages: 3, reviewMetadata: metadata, pageAnnotations: [[
            "<< /Type /Annot /Subtype /Text /Rect [45 500 65 520] /F 4 /NM (\(prefix)1) /Popup 13 0 R /Contents (First note) >>",
            "<< /Type /Annot /Subtype /Popup /Rect [65 500 200 580] /Parent 12 0 R /F 4 >>",
            "<< /Type /Annot /Subtype /Text /Rect [45 440 65 460] /IRT 12 0 R /RT /R /F 4 /Contents (Review reply) >>",
        ], [
            "<< /Type /Annot /Subtype /Text /Rect [53 580 73 600] /F 4 /NM (foreign) /Contents (Foreign note) >>",
        ], [
            "<< /Type /Annot /Subtype /Highlight /Rect [90 550 150 570] /F 34 /NM (\(prefix)2) /Contents (Other revision) /QuadPoints [90 570 150 570 90 550 150 550] >>",
        ]])
        let input = directory.file("reviewed.pdf")
        try bytes.write(to: input)
        let opened = try OpenedPDF(url: input, protectedPDFTool: tool)
        let donor = directory.file("donor.pdf")
        let donorBytes = fixture(pages: 1, repeats: 8)
        try donorBytes.write(to: donor)
        let incoming = [try PageInput(url: donor)]

        func edit(_ mode: PageEditMode, _ pages: String, _ inputs: [PageInput] = []) throws -> PDFDocument {
            let result = directory.file(mode.rawValue + ".pdf")
            try PageEdit(mode: mode, pages: pages, sourcePages: "1", inputs: inputs).write(opened, to: result, protecting: [])
            return try XCTUnwrap(PDFDocument(url: result))
        }
        func storedRemarks(_ document: PDFDocument, _ expected: [Int: Int]) throws -> [[String: Any]] {
            let review = try ReviewRevisions(document: document, requireVerifiedThreads: true)
            XCTAssertEqual(review.state, ReviewState(current: 1, visible: true, filter: .current))
            XCTAssertEqual(review.revisions.map(\.label), ["Révision 1", "Follow-up"])
            XCTAssertEqual(review.visibleRemarks.map(\.pageNumber), expected[1].map { [$0 + 1] } ?? [])
            let catalog = try XCTUnwrap(document.documentRef?.catalog)
            var raw: CGPDFStringRef?
            XCTAssertTrue(CGPDFDictionaryGetString(catalog, "dPDFReview", &raw))
            let text = try XCTUnwrap(CGPDFStringCopyTextString(try XCTUnwrap(raw))) as String
            let model = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
            let remarks = try XCTUnwrap(model["remarks"] as? [[String: Any]])
            let pageMap = try remarks.map { (try XCTUnwrap($0["id"] as? Int), try XCTUnwrap($0["page"] as? Int)) }
            XCTAssertEqual(Dictionary(uniqueKeysWithValues: pageMap), expected)
            return remarks
        }

        let reordered = try edit(.reorder, "3,1,2")
        let moved = try storedRemarks(reordered, [1: 1, 2: 0])
        XCTAssertEqual(reordered.page(at: 0)?.annotations.first?.shouldPrint, false)
        XCTAssertTrue(reordered.page(at: 1)?.annotations.contains { $0.contents == "Review reply" } == true)
        XCTAssertTrue(reordered.page(at: 2)?.annotations.contains { $0.contents == "Foreign note" } == true)
        func contents(_ page: PDFPage?) throws -> Data {
            var stream: CGPDFStreamRef?
            XCTAssertTrue(CGPDFDictionaryGetStream(try XCTUnwrap(page?.pageRef?.dictionary), "Contents", &stream))
            var format = CGPDFDataFormat.raw
            return try XCTUnwrap(CGPDFStreamCopyData(try XCTUnwrap(stream), &format)) as Data
        }
        XCTAssertEqual(try contents(reordered.page(at: 1)), try contents(opened.document.page(at: 0)))

        let rotated = try edit(.rotate, "1")
        let coordinates = try storedRemarks(rotated, [1: 0, 2: 2])
        XCTAssertEqual(rotated.page(at: 0)?.rotation, 90)
        XCTAssertNotEqual(coordinates[0]["bounds"] as? [String: Double], moved[0]["bounds"] as? [String: Double])
        _ = try storedRemarks(edit(.remove, "1"), [2: 1])
        _ = try storedRemarks(edit(.insert, "2", incoming), [1: 0, 2: 3])
        _ = try storedRemarks(edit(.append, "", incoming), [1: 0, 2: 2])
        let replaced = try edit(.replace, "3", incoming)
        _ = try storedRemarks(replaced, [1: 0])
        let donorDocument = try XCTUnwrap(PDFDocument(url: donor))
        try withExtendedLifetime(donorDocument) {
            XCTAssertEqual(replaced.page(at: 2)?.string, donorDocument.page(at: 0)?.string)
            XCTAssertEqual(try contents(replaced.page(at: 2)), try contents(donorDocument.page(at: 0)))
        }
        let extracted = try edit(.extract, "1,3")
        XCTAssertFalse(ReviewRevisions.hasMetadata(in: extracted))
        let extractedThread = try ReviewAnnotationGraph.owned(in: extracted) { $0 == prefix + "1" }
        XCTAssertEqual(extractedThread.map { extracted.index(for: $0.page) }, [0, 0, 0])
        XCTAssertEqual(Set(extractedThread.compactMap { $0.annotation.contents }), ["First note", "Review reply"])
        XCTAssertEqual(extracted.page(at: 1)?.annotations.first?.contents, "Other revision")
        XCTAssertEqual(try Data(contentsOf: input), bytes)
        XCTAssertEqual(try Data(contentsOf: donor), donorBytes)
    }

    func testPageAssemblyKeepsReviewedDonorThreadsIndependent() throws {
        let directory = try TestDirectory()
        let tool = try qpdfTool()
        let workspace = "f1cb8170-5440-4c21-a231-9f934506be75"
        let originalName = "dpdf-review:\(workspace):1"
        func reviewedPDF(note: String, reply: String) -> Data {
            let metadata = """
                {"schema_version":2,"workspace":"\(workspace)","current":1,"visible":true,"filter":"current",
                 "revisions":[{"id":1,"label":"Revision 1"}],
                 "remarks":[{"id":1,"page":0,"revision":1,"kind":"note",
                             "bounds":{"x":0.1,"y":0.2,"width":0.1,"height":0.1},"text":"\(note)"}]}
                """
            return fixture(pages: 2, reviewMetadata: metadata, pageAnnotations: [[
                "<< /Type /Annot /Subtype /Text /Rect [45 500 65 520] /F 4 /NM (\(originalName)) /Popup 11 0 R /Contents (\(note)) >>",
                "<< /Type /Annot /Subtype /Popup /Rect [65 500 200 580] /Parent 10 0 R /F 4 >>",
                "<< /Type /Annot /Subtype /Text /Rect [45 440 65 460] /IRT 10 0 R /RT /R /F 4 /Contents (\(reply)) >>",
            ]])
        }
        let primary = directory.file("primary.pdf")
        let donor = directory.file("donor.pdf")
        let primaryBytes = reviewedPDF(note: "Primary note", reply: "Primary reply")
        let donorBytes = reviewedPDF(note: "Donor note", reply: "Donor reply")
        try primaryBytes.write(to: primary)
        try donorBytes.write(to: donor)
        let opened = try OpenedPDF(url: primary, protectedPDFTool: tool)
        let incoming = [try PageInput(url: donor)]
        for (mode, donorIndex) in [(PageEditMode.insert, 1), (.replace, 1), (.append, 2)] {
            let output = directory.file(mode.rawValue + ".pdf")
            try PageEdit(mode: mode, pages: "2", sourcePages: "1", inputs: incoming)
                .write(opened, to: output, protecting: [])
            let result = try XCTUnwrap(PDFDocument(url: output))
            let review = try ReviewRevisions(document: result, requireVerifiedThreads: true)
            XCTAssertEqual(review.visibleRemarks.map(\.text), ["Primary note"])
            let imported = try ReviewAnnotationGraph.owned(in: result) { $0.hasPrefix("dpdf-review:") && $0 != originalName }
            XCTAssertEqual(imported.map { result.index(for: $0.page) }, Array(repeating: donorIndex, count: 3))
            XCTAssertEqual(Set(imported.compactMap { $0.annotation.contents }), ["Donor note", "Donor reply"])
            XCTAssertEqual(Set(imported.map(\.owner)).count, 1)
            let clean = directory.file("clean-" + mode.rawValue + ".pdf")
            try ReviewRevisions.writeCleanCopy(of: OpenedPDF(url: output), to: clean, protecting: [])
            let cleanPDF = try XCTUnwrap(PDFDocument(url: clean))
            XCTAssertFalse(ReviewRevisions.hasMetadata(in: cleanPDF))
            XCTAssertEqual(Set(cleanPDF.page(at: donorIndex)?.annotations.compactMap(\.contents) ?? []), ["Donor note", "Donor reply"])
            XCTAssertTrue(cleanPDF.page(at: 0)?.annotations.isEmpty == true)
        }
        let plain = directory.file("plain.pdf")
        try fixture(pages: 1).write(to: plain)
        let output = directory.file("plain-with-donor.pdf")
        try PageEdit(mode: .append, pages: "", sourcePages: "", inputs: incoming)
            .write(OpenedPDF(url: plain, protectedPDFTool: tool), to: output, protecting: [])
        let result = try XCTUnwrap(PDFDocument(url: output))
        XCTAssertFalse(ReviewRevisions.hasMetadata(in: result))
        XCTAssertEqual(try ReviewAnnotationGraph.owned(in: result) { $0 == originalName }.count, 3)
        XCTAssertEqual(try Data(contentsOf: primary), primaryBytes)
        XCTAssertEqual(try Data(contentsOf: donor), donorBytes)
    }

    func testPageAssemblyKeepsOrdinaryPDFReplyLinksAcrossPages() throws {
        let directory = try TestDirectory()
        let tool = try qpdfTool()
        let source = directory.file("threaded.pdf")
        let bytes = fixture(pages: 3, pageAnnotations: [[
            "<< /Type /Annot /Subtype /Text /Rect [45 500 65 520] /F 4 /NM (ordinary-note) /Popup 13 0 R /Contents (Ordinary note) >>",
            "<< /Type /Annot /Subtype /Popup /Rect [65 500 200 580] /Parent 12 0 R /F 4 >>",
        ], [], [
            "<< /Type /Annot /Subtype /Text /Rect [45 440 65 460] /IRT 12 0 R /RT /R /F 4 /Contents (Cross-page reply) >>",
        ]])
        try bytes.write(to: source)
        let opened = try OpenedPDF(url: source, protectedPDFTool: tool)

        func checkThread(at url: URL, on expectedPages: [Int]) throws {
            let result = try XCTUnwrap(PDFDocument(url: url))
            XCTAssertFalse(ReviewRevisions.hasMetadata(in: result))
            let thread = try ReviewAnnotationGraph.owned(in: result) { $0 == "ordinary-note" }
            XCTAssertEqual(thread.map { result.index(for: $0.page) }, expectedPages)
            XCTAssertEqual(Set(thread.compactMap { $0.annotation.contents }), ["Ordinary note", "Cross-page reply"])
        }

        let extracted = directory.file("extracted.pdf")
        try PageEdit(mode: .extract, pages: "1,3", sourcePages: "", inputs: [])
            .write(opened, to: extracted, protecting: [])
        try checkThread(at: extracted, on: [0, 0, 1])
        XCTAssertEqual(PDFDocument(url: extracted)?.pageCount, 2)

        let repeated = directory.file("repeated.pdf")
        try PageEdit(mode: .extract, pages: "3,1,3,1", sourcePages: "", inputs: [])
            .write(opened, to: repeated, protecting: [])
        let originalStreams = try rawStreams(at: source, in: directory, tool: tool)
        XCTAssertEqual(try rawStreams(at: repeated, in: directory, tool: tool),
                       [originalStreams[2], originalStreams[0], originalStreams[2], originalStreams[0]])
        let structure = try PageAssembly.DocumentMetadata(from: repeated, into: directory.file("repeated-links.json"), tool: tool)
        for index in [0, 2] {
            let replyRef = try XCTUnwrap(try structure.annotationEntries(on: index).first as? String)
            let noteRef = try XCTUnwrap(try structure.annotationEntries(on: index + 1).first as? String)
            let reply = try XCTUnwrap(try structure.object(replyRef) as? [String: Any])
            XCTAssertEqual(reply["/IRT"] as? String, noteRef)
        }

        let primary = directory.file("primary.pdf")
        let primaryBytes = fixture(pages: 2)
        try primaryBytes.write(to: primary)
        let inserted = directory.file("inserted.pdf")
        try PageEdit(mode: .insert, pages: "2", sourcePages: "1,3", inputs: [PageInput(url: source)])
            .write(OpenedPDF(url: primary, protectedPDFTool: tool), to: inserted, protecting: [])
        try checkThread(at: inserted, on: [1, 1, 2])
        XCTAssertEqual(PDFDocument(url: inserted)?.pageCount, 4)
        XCTAssertEqual(try Data(contentsOf: source), bytes)
        XCTAssertEqual(try Data(contentsOf: primary), primaryBytes)
    }

    func testAppendingSelectedPagesPreservesOrderStreamsAndRepeatedAnnotationThreads() throws {
        let directory = try TestDirectory()
        let tool = try qpdfTool()
        let main = directory.file("main.pdf")
        let first = directory.file("first.pdf")
        let second = directory.file("second.pdf")
        let original = fixture(pages: 1)
        let threaded = fixture(pages: 3, repeats: 8, pageAnnotations: [[
            "<< /Type /Annot /Subtype /Text /Rect [45 500 65 520] /Popup 13 0 R /Contents (Note) >>",
            "<< /Type /Annot /Subtype /Popup /Rect [65 500 200 580] /Parent 12 0 R >>",
        ]])
        let other = fixture(pages: 3, repeats: 13)
        for (url, bytes) in [(main, original), (first, threaded), (second, other)] {
            try bytes.write(to: url)
        }
        let source = try OpenedPDF(url: main, protectedPDFTool: tool)
        let donors = try [first, second].map(PageInput.init(url:))
        let output = directory.file("appended.pdf")
        try PageEdit(mode: .append, pages: "", sourcePages: "3,1,1", inputs: donors)
            .write(source, to: output, protecting: [])
        var expected = try rawStreams(at: main, in: directory, tool: tool)
        for input in [first, second] {
            let raw = try rawStreams(at: input, in: directory, tool: tool)
            expected += [raw[2], raw[0], raw[0]]
        }
        XCTAssertEqual(try rawStreams(at: output, in: directory, tool: tool), expected)
        let structure = try PageAssembly.DocumentMetadata(from: output, into: directory.file("links.json"), tool: tool)
        var notes: [String] = []
        for page in [2, 3] {
            let entries = try XCTUnwrap(try structure.annotationEntries(on: page) as? [String])
            XCTAssertEqual(entries.count, 2)
            let note = try XCTUnwrap(try structure.object(entries[0]) as? [String: Any])
            let popup = try XCTUnwrap(try structure.object(entries[1]) as? [String: Any])
            XCTAssertEqual(note["/Popup"] as? String, entries[1])
            XCTAssertEqual(popup["/Parent"] as? String, entries[0])
            notes.append(entries[0])
        }
        XCTAssertEqual(Set(notes).count, 2)
        let saved = try Data(contentsOf: output)
        XCTAssertThrowsError(try PageEdit(mode: .append, pages: "", sourcePages: "4", inputs: donors)
            .write(source, to: output, protecting: []))
        XCTAssertEqual(try Data(contentsOf: output), saved)
        for (url, bytes) in [(main, original), (first, threaded), (second, other)] {
            XCTAssertEqual(try Data(contentsOf: url), bytes)
        }
    }

    func testPageEditingRefusesReviewCatalogWithoutWritingOutput() throws {
        let directory = try TestDirectory()
        let input = directory.file("review.pdf")
        let bytes = fixture(review: true)
        try bytes.write(to: input)
        let opened = try OpenedPDF(url: input, protectedPDFTool: try? qpdfTool())
        let output = directory.file("existing.pdf")
        let existing = fixture(pages: 1)
        try existing.write(to: output)

        let edit = PageEdit(mode: .remove, pages: "1", sourcePages: "", inputs: [])
        XCTAssertThrowsError(try edit.write(opened, to: output, protecting: [])) { error in
            guard case PageEditError.reviewMetadata = error else {
                return XCTFail("Expected review metadata refusal, got \(error)")
            }
        }
        XCTAssertEqual(try Data(contentsOf: input), bytes)
        XCTAssertEqual(try Data(contentsOf: output), existing)
    }

    private func rawStreams(at pdf: URL, in directory: TestDirectory, tool: URL) throws -> [[String]] {
        let structure = try PageAssembly.DocumentMetadata(from: pdf, into: directory.file(pdf.lastPathComponent + ".json"),
                                                          tool: tool, includeStreams: true)
        return try structure.pages.map { page in
            let contents = try XCTUnwrap(page["contents"] as? [String])
            XCTAssertFalse(contents.isEmpty)
            return try contents.map { reference in
                let record = try XCTUnwrap(structure.objects["obj:" + reference] as? [String: Any])
                let stream = try XCTUnwrap(record["stream"] as? [String: Any])
                return try XCTUnwrap(stream["data"] as? String)
            }
        }
    }

    private func openAndWait(_ urls: [URL], in workspace: Workspace, file: StaticString = #filePath, line: UInt = #line) {
        workspace.openFiles(urls)
        waitForReaderOpens(in: workspace, file: file, line: line)
    }

    private func waitForReaderOpens(in workspace: Workspace, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertNoThrow(try ReaderUISmoke.wait("queued PDF opens") { !workspace.openingFiles }, file: file, line: line)
    }

    private func waitForExport(file: StaticString = #filePath, line: UInt = #line,
                               _ start: (@escaping (Result<Void, Error>) -> Void) throws -> Void) throws {
        var result: Result<Void, Error>?
        try start { result = $0 }
        let deadline = Date().addingTimeInterval(10)
        while result == nil, Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        try XCTUnwrap(result, "Expected export completion", file: file, line: line).get()
    }

    private func waitForMarkedCopy(in workspace: Workspace, of tab: ReaderTab, appending mark: PlacedPDFMark? = nil,
                                   to destination: URL, allowUnencryptedOutput: Bool = false) throws {
        try waitForExport { completion in
            try workspace.writeMarkedCopy(of: tab, appending: mark, to: destination,
                                          allowUnencryptedOutput: allowUnencryptedOutput, completion: completion)
        }
    }

    private func waitForReviewCopy(in workspace: Workspace, of tab: ReaderTab, review: ReviewRevisions, state: ReviewState,
                                   clean: Bool = false, to destination: URL, allowUnencryptedOutput: Bool = false) throws {
        try waitForExport { completion in
            try workspace.writeReviewCopy(of: tab, review: review, state: state, clean: clean, to: destination,
                                           allowUnencryptedOutput: allowUnencryptedOutput, completion: completion)
        }
    }

    private func makeSharedPDF(in directory: TestDirectory, pages: Int, arguments: [String] = []) throws -> URL {
        let generator = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Fixtures/make-sample.py")
        let output = directory.file("shared.pdf")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["python3", generator.path, output.path, "--pages", String(pages)] + arguments
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw NSError(domain: "dPDF fixture generator", code: Int(process.terminationStatus))
        }
        return output
    }

    private func finish(_ search: DocumentSearch) throws {
        let deadline = Date().addingTimeInterval(10)
        while search.searching, Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertFalse(search.searching)
    }
}

private final class TestDragInfo: NSObject, NSDraggingInfo {
    var draggingSource: Any?
    var draggingLocation = NSPoint.zero
    let draggingPasteboard = NSPasteboard.withUniqueName()
    var draggingDestinationWindow: NSWindow? { (draggingSource as? NSView)?.window }
    var draggingSourceOperationMask: NSDragOperation = .move
    var draggedImageLocation: NSPoint { draggingLocation }
    let draggedImage: NSImage? = nil
    let draggingSequenceNumber = 1
    var draggingFormation: NSDraggingFormation = .none
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 1
    let springLoadingHighlight: NSSpringLoadingHighlight = .none

    func slideDraggedImage(to screenPoint: NSPoint) {}
    func enumerateDraggingItems(options: NSDraggingItemEnumerationOptions, for view: NSView?,
                                classes: [AnyClass], searchOptions: [NSPasteboard.ReadingOptionKey: Any],
                                using block: @escaping (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
    func resetSpringLoading() {}
}

private final class TestDirectory {
    let url = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
        .appendingPathComponent(".reader-test-" + UUID().uuidString, isDirectory: true)

    init() throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
    }

    func file(_ name: String) -> URL { url.appendingPathComponent(name) }

    deinit { try? FileManager.default.removeItem(at: url) }
}

// Small uncompressed, original fixtures. Object 3 is the shared font;
// each page then adds a page dictionary and its content stream.
private func fixture(pages: Int = 3, rotations: Bool = false, repeats: Int = 2, review: Bool = false,
                     userUnit: Int = 1, reviewMetadata: String? = nil, pageAnnotations: [[String]] = [],
                     inlinePageAnnotations: [[String]] = [],
                     sizeDivisor: Int = 1, physicalUnits: [Double]? = nil, catalogEntries: String = "",
                     extraObjects: [String] = [], finalOutlineDestination: String = "/Fit") -> Data {
    let outline = 4 + pages * 2
    let pageRefs = (0..<pages).map { "\(4 + $0 * 2) 0 R" }.joined(separator: " ")
    let reviewEntry: String
    if let reviewMetadata {
        let hex = reviewMetadata.data(using: .utf16BigEndian)!.map { String(format: "%02X", $0) }.joined()
        reviewEntry = " /dPDFReview <FEFF\(hex)>"
    } else {
        reviewEntry = review ? " /dPDFReview ({})" : ""
    }
    var objects = [
        "<< /Type /Catalog /Pages 2 0 R /Outlines \(outline) 0 R\(reviewEntry)\(catalogEntries) >>",
        "<< /Type /Pages /Count \(pages) /Kids [\(pageRefs)] >>",
        "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>"
    ]
    var nextAnnotation = outline + 2
    for index in 0..<pages {
        let rotation = rotations ? (index % 4) * 90 : 0
        let content = 5 + index * 2
        let annotations = pageAnnotations.indices.contains(index) ? pageAnnotations[index] : []
        let refs = (nextAnnotation..<(nextAnnotation + annotations.count)).map { "\($0) 0 R" }
        nextAnnotation += annotations.count
        let inline = inlinePageAnnotations.indices.contains(index) ? inlinePageAnnotations[index] : []
        let annotationEntries = refs + inline
        let entry = annotationEntries.isEmpty ? "" : " /Annots [\(annotationEntries.joined(separator: " "))]"
        let unit = physicalUnits.map { String($0[index]) } ?? String(userUnit)
        objects.append("""
            << /Type /Page /Parent 2 0 R /MediaBox [0 0 \(612 / sizeDivisor) \(792 / sizeDivisor)]
            /CropBox [\(18 / sizeDivisor) \(22 / sizeDivisor) \(594 / sizeDivisor) \(770 / sizeDivisor)]
            /Rotate \(rotation) /UserUnit \(unit) /Contents \(content) 0 R /Resources << /Font << /F1 3 0 R >> >>\(entry) >>
            """)
        var line = "BT /F1 14 Tf 52 680 Td 18 TL "
        for start in stride(from: 0, to: repeats, by: 7) {
            let words = String(repeating: "payment ", count: min(7, repeats - start))
            let text = start == 0 ? "clause \(index + 1) " + words : words
            line += "(\(text)) Tj T* "
        }
        line += "ET 0 g 70 130 30 28 re f\n"
        if sizeDivisor != 1 {
            let scale = 1.0 / Double(sizeDivisor)
            line = "q \(scale) 0 0 \(scale) 0 0 cm " + line + "Q\n"
        }
        objects.append("<< /Length \(line.utf8.count) >>\nstream\n" + line + "endstream")
    }
    objects.append("<< /Type /Outlines /Count 1 /First \(outline + 1) 0 R /Last \(outline + 1) 0 R >>")
    objects.append("<< /Title (Last clause) /Parent \(outline) 0 R /Dest [\(2 + pages * 2) 0 R \(finalOutlineDestination)] >>")
    objects.append(contentsOf: pageAnnotations.prefix(pages).flatMap { $0 })
    objects.append(contentsOf: extraObjects)

    var result = Data("%PDF-1.4\n% dPDF reader fixture\n".utf8)
    var offsets = [0]
    for (index, object) in objects.enumerated() {
        offsets.append(result.count)
        result.append(Data("\(index + 1) 0 obj\n\(object)\nendobj\n".utf8))
    }
    let start = result.count
    let entries = offsets.dropFirst().map { String(format: "%010d 00000 n \n", $0) }.joined()
    result.append(Data("""
        xref
        0 \(offsets.count)
        0000000000 65535 f \n\(entries)trailer
        << /Size \(offsets.count) /Root 1 0 R >>
        startxref
        \(start)
        %%EOF

        """.utf8))
    return result
}
