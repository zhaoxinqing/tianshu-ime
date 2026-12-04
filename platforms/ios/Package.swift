// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "MigalaIOS",
    platforms: [
        .iOS(.v16),
        .macOS(.v13),
    ],
    products: [
        .library(name: "MigalaCoreKit", targets: ["MigalaCoreKit"]),
        .library(name: "MigalaJumpFreeVoice", targets: ["MigalaJumpFreeVoice"]),
        .library(name: "MigalaUI", targets: ["MigalaUI"]),
    ],
    targets: [
        .target(
            name: "CMigalaFFI",
            path: "Sources/CMigalaFFI",
            publicHeadersPath: "include"
        ),
        .target(
            name: "MigalaCoreKit",
            dependencies: ["CMigalaFFI"],
            path: "Sources/MigalaCoreKit"
        ),
        .target(
            name: "MigalaJumpFreeVoice",
            path: "Sources/MigalaJumpFreeVoice",
            linkerSettings: [
                .linkedFramework("AVFoundation"),
                .linkedFramework("Speech"),
            ]
        ),
        .target(
            name: "MigalaUI",
            dependencies: ["MigalaCoreKit", "MigalaJumpFreeVoice"],
            path: "Sources/MigalaUI",
            linkerSettings: [
                .linkedFramework("WebKit", .when(platforms: [.iOS])),
            ]
        ),
        .executableTarget(
            name: "MigalaVerify",
            dependencies: ["MigalaCoreKit", "MigalaJumpFreeVoice", "MigalaUI"],
            path: "Tests/MigalaVerifyRunner"
        ),
        .testTarget(
            name: "MigalaCoreKitTests",
            dependencies: ["MigalaCoreKit"],
            path: "Tests/MigalaCoreKitTests"
        ),
        .testTarget(
            name: "MigalaJumpFreeVoiceTests",
            dependencies: ["MigalaCoreKit", "MigalaJumpFreeVoice"],
            path: "Tests/MigalaJumpFreeVoiceTests"
        ),
    ]
)
