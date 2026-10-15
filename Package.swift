// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "AudioMixer",
    defaultLocalization: "en",
    platforms: [.macOS(.v15)],
    products: [
        .executable(name: "AudioMixer", targets: ["AudioMixerLauncher"]),
        .library(name: "AudioMixerUI", targets: ["AudioMixer"]),
    ],
    targets: [
        .target(
            name: "AudioMixer",
            path: "Sources",
            resources: [.process("Resources")],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .executableTarget(
            name: "AudioMixerLauncher",
            dependencies: ["AudioMixer"],
            path: "Launcher",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
