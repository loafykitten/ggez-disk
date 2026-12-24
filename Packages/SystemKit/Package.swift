// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "SystemKit",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "ProcessKit", targets: ["ProcessKit"]),
        .library(name: "HelperKit", targets: ["HelperKit"]),
        .library(name: "HelperServer", targets: ["HelperServer"]),
        .library(name: "SystemKit", targets: ["SystemKit"]),
        .library(name: "SystemActions", targets: ["SystemActions"]),
    ],
    targets: [
        .target(name: "ProcessKit"),
        .target(name: "HelperKit", dependencies: ["ProcessKit"]),
        .target(name: "HelperServer", dependencies: ["ProcessKit", "HelperKit"]),
        .target(name: "SystemKit", dependencies: ["ProcessKit"], linkerSettings: [.linkedLibrary("sqlite3")]),
        .target(name: "SystemActions", dependencies: ["ProcessKit", "SystemKit", "HelperKit"]),
        .testTarget(
            name: "SystemKitTests", dependencies: [
                "ProcessKit",
                "HelperKit",
                "HelperServer",
                "SystemKit",
                "SystemActions",
            ]
        ),
    ],
    swiftLanguageModes: [.v6]
)
