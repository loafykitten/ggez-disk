// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "DiskKit",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "DiskKit", targets: ["DiskKit"]),
        .library(name: "FileOps", targets: ["FileOps"]),
        .executable(name: "ggez-scan", targets: ["ggez-scan"]),
    ],
    targets: [
        .target(name: "CBulkScan"),
        .target(name: "DiskKit", dependencies: ["CBulkScan"]),
        .target(name: "FileOps", dependencies: ["DiskKit"]),
        .executableTarget(name: "ggez-scan", dependencies: ["DiskKit"]),
        .testTarget(name: "DiskKitTests", dependencies: ["DiskKit", "CBulkScan"]),
        .testTarget(name: "FileOpsTests", dependencies: ["FileOps", "DiskKit"]),
    ],
    swiftLanguageModes: [.v6],
)
