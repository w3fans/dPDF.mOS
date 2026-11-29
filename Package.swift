// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "dPDF",
    platforms: [.macOS(.v13)],
    products: [.executable(name: "dPDF", targets: ["DPDF"])],
    targets: [
        .executableTarget(name: "DPDF"),
        .testTarget(name: "DPDFTests", dependencies: ["DPDF"])
    ]
)
