// swift-tools-version: 6.2
import PackageDescription

let testingPluginFlags: [SwiftSetting] = [
    .unsafeFlags([
        "-plugin-path",
        "/Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing",
    ])
]

let package = Package(
    name: "TidalType",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .library(name: "LayoutKit", targets: ["LayoutKit"]),
        .library(name: "LangEngine", targets: ["LangEngine"]),
        .library(name: "KeyPipeline", targets: ["KeyPipeline"]),
        .library(name: "VoiceKit", targets: ["VoiceKit"]),
        .executable(name: "TidalTypeApp", targets: ["TidalTypeApp"]),
        .executable(name: "LiveSpikeCLI", targets: ["LiveSpikeCLI"]),
    ],
    targets: [
        .target(
            name: "LayoutKit"
        ),
        .target(
            name: "LangEngine",
            dependencies: ["LayoutKit"]
        ),
        .target(
            name: "KeyPipeline",
            dependencies: ["LayoutKit", "LangEngine"],
            linkerSettings: [
                .linkedFramework("ApplicationServices"),
                .linkedFramework("Carbon"),
                .linkedFramework("AppKit"),
            ]
        ),
        .target(
            name: "VoiceKit",
            dependencies: ["LayoutKit", "LangEngine"],
            linkerSettings: [
                .linkedFramework("AVFoundation"),
                .linkedFramework("Security"),
                .linkedFramework("Network"),
                .linkedFramework("AppKit"),
            ]
        ),
        .target(
            name: "TidalTypeAppCore",
            dependencies: ["LayoutKit", "LangEngine", "KeyPipeline", "VoiceKit"],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("Security"),
                .linkedFramework("ServiceManagement"),
                .linkedFramework("UserNotifications"),
            ]
        ),
        .executableTarget(
            name: "TidalTypeApp",
            dependencies: ["TidalTypeAppCore", "LayoutKit", "LangEngine", "KeyPipeline", "VoiceKit"],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("ServiceManagement"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("Security"),
                .linkedFramework("UserNotifications"),
            ]
        ),
        .executableTarget(
            name: "LiveSpikeCLI",
            dependencies: ["VoiceKit"],
            linkerSettings: [
                .linkedFramework("AVFoundation"),
                .linkedFramework("Security"),
            ]
        ),
        .testTarget(
            name: "LayoutKitTests",
            dependencies: ["LayoutKit"],
            swiftSettings: testingPluginFlags
        ),
        .testTarget(
            name: "LangEngineTests",
            dependencies: ["LangEngine", "LayoutKit"],
            swiftSettings: testingPluginFlags
        ),
        .testTarget(
            name: "KeyPipelineTests",
            dependencies: ["KeyPipeline", "LangEngine", "LayoutKit"],
            swiftSettings: testingPluginFlags
        ),
        .testTarget(
            name: "VoiceKitTests",
            dependencies: ["VoiceKit", "LangEngine", "LayoutKit"],
            swiftSettings: testingPluginFlags
        ),
        .testTarget(
            name: "TidalTypeAppTests",
            dependencies: ["TidalTypeAppCore", "LayoutKit", "LangEngine", "KeyPipeline", "VoiceKit"],
            swiftSettings: testingPluginFlags
        ),
    ]
)
