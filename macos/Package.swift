// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "VoiceRelay",
    platforms: [.macOS(.v14)],
    dependencies: [
        .package(url: "https://github.com/hummingbird-project/hummingbird.git", from: "2.29.0"),
        .package(url: "https://github.com/swift-server/swift-service-lifecycle.git", from: "2.13.0"),
    ],
    targets: [
        .target(
            name: "VoiceRelayCore",
            dependencies: [
                .product(name: "Hummingbird", package: "hummingbird"),
                .product(name: "ServiceLifecycle", package: "swift-service-lifecycle"),
            ]
        ),
        .executableTarget(name: "VoiceRelayApp", dependencies: ["VoiceRelayCore"]),
        .testTarget(name: "VoiceRelayCoreTests", dependencies: ["VoiceRelayCore"]),
    ]
)
