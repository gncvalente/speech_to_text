// swift-tools-version: 6.2
// The swift-tools-version declares the minimum version of Swift required to build this package.

import PackageDescription

let package = Package(
    name: "SpeechToText",
    platforms: [.macOS(.v26)],
    products: [
        .executable(name: "SpeechToText", targets: ["SpeechToText"]),
        .library(name: "DictationKit", targets: ["DictationKit"]),
        .library(name: "DictationAdapters", targets: ["DictationAdapters"])
    ],
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift.git", from: "7.0.0")
    ],
    targets: [
        // Core domain. No target dependencies: Foundation only.
        .target(
            name: "DictationKit",
            dependencies: [],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        // Adapters. Depends on core and GRDB.
        .target(
            name: "DictationAdapters",
            dependencies: [
                "DictationKit",
                .product(name: "GRDB", package: "GRDB.swift")
            ],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        // Application shell. Depends on core and adapters.
        .executableTarget(
            name: "SpeechToText",
            dependencies: ["DictationKit", "DictationAdapters"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        // Tests for core and adapters.
        .testTarget(
            name: "DictationKitTests",
            dependencies: [
                "DictationKit",
                "DictationAdapters",
                "SpeechToText",
                .product(name: "GRDB", package: "GRDB.swift")
            ],
            swiftSettings: [.swiftLanguageMode(.v6)]
        )
    ]
)

