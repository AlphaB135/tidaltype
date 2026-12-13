// swift-tools-version: 6.2
import PackageDescription

let testingPluginFlags: [SwiftSetting] = [
    .unsafeFlags([
        "-plugin-path",
        "/Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing",
    ])
]

let package = Package(
    name: "TidalTypeE2E",
    platforms: [
        .macOS(.v15)
    ],
    dependencies: [
        .package(name: "TidalType", path: "..")
    ],
    targets: [
        .testTarget(
            name: "E2ETests",
            dependencies: [
                .product(name: "LayoutKit", package: "TidalType"),
                .product(name: "LangEngine", package: "TidalType"),
                .product(name: "KeyPipeline", package: "TidalType"),
                .product(name: "VoiceKit", package: "TidalType"),
            ],
            path: "Tests/E2ETests",
            swiftSettings: testingPluginFlags,
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("Security"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("Network"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("Carbon"),
                .linkedFramework("CryptoKit"),
            ]
        )
    ]
)
