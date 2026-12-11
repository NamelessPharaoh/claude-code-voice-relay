// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "VoiceRelay",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "VoiceRelayCore"),
        .executableTarget(name: "VoiceRelayApp", dependencies: ["VoiceRelayCore"]),
        .testTarget(name: "VoiceRelayCoreTests", dependencies: ["VoiceRelayCore"]),
    ]
)
