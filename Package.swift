// swift-tools-version: 6.4
import PackageDescription

let package = Package(
    name: "Tecc",
    platforms: [.macOS("27.0")],
    targets: [
        .target(name: "TeccCore"),
        .executableTarget(name: "Tecc", dependencies: ["TeccCore"]),
        .testTarget(name: "TeccCoreTests", dependencies: ["TeccCore"]),
    ],
    swiftLanguageModes: [.v6]
)
