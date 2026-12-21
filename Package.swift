// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "swift-flac",
    platforms: [
        .macOS(.v15),
    ],
    products: [
        .library(name: "SwiftFLAC", targets: ["SwiftFLAC"]),
        .executable(name: "swift-flac", targets: ["swift-flac"]),
        .executable(name: "SwiftFLACApp", targets: ["SwiftFLACApp"]),
        .executable(name: "swift-flac-proof", targets: ["swift-flac-proof"]),
    ],
    targets: [
        .target(
            name: "SwiftFLAC",
            swiftSettings: [
                .unsafeFlags(["-O"], .when(configuration: .release)),
            ]
        ),
        .executableTarget(
            name: "swift-flac",
            dependencies: ["SwiftFLAC"],
            swiftSettings: [
                .unsafeFlags(["-O"], .when(configuration: .release)),
            ]
        ),
        .executableTarget(
            name: "SwiftFLACApp",
            dependencies: ["SwiftFLAC"],
            swiftSettings: [
                .unsafeFlags(["-O"], .when(configuration: .release)),
            ]
        ),
        .executableTarget(
            name: "swift-flac-proof",
            dependencies: ["SwiftFLAC"],
            swiftSettings: [
                .unsafeFlags(["-O"], .when(configuration: .release)),
            ]
        ),
        .testTarget(
            name: "SwiftFLACTests",
            dependencies: ["SwiftFLAC"]
        ),
    ]
)
