import AppKit
import CoreImage.CIFilterBuiltins

final class AboutPanel: NSObject {
    private static let support = URL(string: "https://idz.si/bs/dpdf-donate.html")!
    private static let destinations = [
        URL(string: "https://github.com/w3fans/dPDF.mOS")!,
        URL(string: "https://github.com/w3fans/dPDF.mOS/issues")!,
        support,
    ]

    private let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 510, height: 490),
                                styleMask: [.titled, .closable], backing: .buffered, defer: false)
    private let content = BackgroundView()
    private let scroll = NSScrollView()
    private let qrBox = NSStackView()
    private let status = NSTextField(wrappingLabelWithString: "")
    private var qrButton: NSButton!

    override init() {
        super.init()
        panel.title = "About dPDF"
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.contentView = content
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 18, left: 22, bottom: 18, right: 22)
        stack.translatesAutoresizingMaskIntoConstraints = false
        let document = NSView()
        document.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(stack)
        scroll.documentView = document
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(scroll)

        let close = NSButton(title: "Close", target: self, action: #selector(closePanel))
        close.keyEquivalent = "\u{1b}"
        close.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(close)
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: content.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: close.topAnchor, constant: -8),
            close.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            close.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -12),
            document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            stack.leadingAnchor.constraint(equalTo: document.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: document.trailingAnchor),
            stack.topAnchor.constraint(equalTo: document.topAnchor),
            stack.bottomAnchor.constraint(equalTo: document.bottomAnchor),
        ])

        func label(_ text: String, size: CGFloat = NSFont.systemFontSize, weight: NSFont.Weight = .regular) {
            let field = NSTextField(wrappingLabelWithString: text)
            field.font = .systemFont(ofSize: size, weight: weight)
            stack.addArrangedSubview(field)
            field.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -44).isActive = true
        }
        func link(_ title: String, index: Int) {
            let button = NSButton(title: title, target: self, action: #selector(openProjectLink(_:)))
            button.tag = index
            stack.addArrangedSubview(button)
        }
        label("dPDF", size: 31, weight: .bold)
        let version = ReaderCommand.installedVersion ?? "Unbundled build"
        label("\(version) · Development preview", weight: .semibold)
        label("Read, print and assemble PDFs, place visual signatures and stamps, and review documents in revision sets.")
        label("Denis Zvegelj and dPDF contributors · 2026")
        label("Project", size: 16, weight: .semibold)
        link("Source on GitHub", index: 0)
        link("Report an Issue", index: 1)
        stack.addArrangedSubview(NSButton(title: "View Local License", target: self, action: #selector(openLicense)))
        label("Support", size: 16, weight: .semibold)
        label("Support further development on idz.si. Donations are optional.")
        link("Open Donation Page", index: 2)
        qrButton = NSButton(title: "Show Support QR Code", target: self, action: #selector(toggleQR))
        stack.addArrangedSubview(qrButton)
        qrBox.orientation = .vertical
        qrBox.alignment = .leading
        qrBox.spacing = 6
        qrBox.isHidden = true
        let image = NSImageView()
        image.image = Self.qrImage()
        image.imageScaling = .scaleProportionallyDown
        image.setAccessibilityLabel("QR code for the dPDF support page")
        image.widthAnchor.constraint(equalToConstant: 168).isActive = true
        image.heightAnchor.constraint(equalToConstant: 168).isActive = true
        qrBox.addArrangedSubview(image)
        qrBox.addArrangedSubview(NSTextField(labelWithString: Self.support.absoluteString))
        stack.addArrangedSubview(qrBox)
        label("License and components", size: 16, weight: .semibold)
        label("dPDF-owned source is licensed under Apache License 2.0. The Mac app uses the system AppKit and PDFKit frameworks. Optional tools such as qpdf retain their own licenses.")
        stack.addArrangedSubview(NSButton(title: "View Local Notices", target: self, action: #selector(openNotices)))
        label("Secure Signature Block baking and digital seals are still in development.")
        status.isHidden = true
        stack.addArrangedSubview(status)
        status.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -44).isActive = true
        panel.center()
    }

    func show(appearance: NSAppearance?) {
        panel.appearance = appearance
        status.isHidden = true
        panel.makeKeyAndOrderFront(nil)
    }

    @objc private func closePanel() { panel.close() }

    @objc private func toggleQR() {
        qrBox.isHidden.toggle()
        qrButton.title = qrBox.isHidden ? "Show Support QR Code" : "Hide Support QR Code"
    }

    @objc private func openProjectLink(_ sender: NSButton) {
        guard Self.destinations.indices.contains(sender.tag) else { return }
        open(Self.destinations[sender.tag])
    }

    @objc private func openLicense() { open(Bundle.main.url(forResource: "LICENSE", withExtension: nil)) }
    @objc private func openNotices() { open(Bundle.main.url(forResource: "NOTICE", withExtension: nil)) }

    private func open(_ url: URL?) {
        status.stringValue = url.map { NSWorkspace.shared.open($0) } == true
            ? "Opened in the default app." : "Could not open this item."
        status.isHidden = false
    }

    private static func qrImage() -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(support.absoluteString.utf8)
        guard let output = filter.outputImage,
              let code = CIContext(options: [.useSoftwareRenderer: true]).createCGImage(output, from: output.extent),
              let raster = CGContext(data: nil, width: (code.width + 8) * 4, height: (code.height + 8) * 4,
                                     bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                     bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        raster.setFillColor(NSColor.white.cgColor)
        raster.fill(CGRect(x: 0, y: 0, width: raster.width, height: raster.height))
        raster.interpolationQuality = .none
        raster.draw(code, in: CGRect(x: 16, y: 16, width: code.width * 4, height: code.height * 4))
        return raster.makeImage().map { NSImage(cgImage: $0, size: NSSize(width: raster.width, height: raster.height)) }
    }

    static func smoke(output: URL, dark: Bool) throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        let about = AboutPanel()
        about.qrButton.performClick(nil)
        about.show(appearance: NSAppearance(named: dark ? .darkAqua : .aqua))
        defer { about.closePanel() }
        let first = try about.snapshot(bottom: false)
        let details = try about.snapshot(bottom: true)
        let detailsURL = output.deletingLastPathComponent().appendingPathComponent(
            output.deletingPathExtension().lastPathComponent + "-details.ppm")
        let mainWrite = try PDFSource.stage(first, to: output, protecting: [])
        let detailsWrite = try PDFSource.stage(details, to: detailsURL, protecting: [])
        try mainWrite.publish(protecting: [])
        try detailsWrite.publish(protecting: [])
        print("about: local version, author, Apache license, support QR and macOS notices rendered; no link opened")
    }

    private func snapshot(bottom: Bool) throws -> Data {
        content.layoutSubtreeIfNeeded()
        guard let document = scroll.documentView else { throw SnapshotError.unavailable }
        let maximum = max(0, document.bounds.height - scroll.contentView.bounds.height)
        let y = bottom == document.isFlipped ? maximum : 0
        scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
        scroll.reflectScrolledClipView(scroll.contentView)
        panel.displayIfNeeded()
        guard let bitmap = content.bitmapImageRepForCachingDisplay(in: content.bounds) else {
            throw SnapshotError.unavailable
        }
        content.cacheDisplay(in: content.bounds, to: bitmap)
        guard let image = bitmap.cgImage,
              let raster = CGContext(data: nil, width: bitmap.pixelsWide, height: bitmap.pixelsHigh,
                                     bitsPerComponent: 8, bytesPerRow: bitmap.pixelsWide * 4,
                                     space: CGColorSpaceCreateDeviceRGB(),
                                     bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue) else {
            throw SnapshotError.unavailable
        }
        raster.draw(image, in: CGRect(x: 0, y: 0, width: bitmap.pixelsWide, height: bitmap.pixelsHigh))
        return try ReaderRaster.ppm(raster)
    }

    private enum SnapshotError: LocalizedError {
        case unavailable
        var errorDescription: String? { "Could not capture the About dPDF window." }
    }

    private final class BackgroundView: NSView {
        override func draw(_ dirtyRect: NSRect) {
            NSColor.windowBackgroundColor.setFill()
            dirtyRect.fill()
        }
    }
}
