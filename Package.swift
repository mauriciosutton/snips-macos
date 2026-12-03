// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Snips",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "Snips", targets: ["Snips"]),
    ],
    targets: [
        // Pure logic: snippet storage, trigger matching, command parsing. No AppKit.
        .target(name: "SnipsCore"),
        // The app itself: keyboard event tap, text injection, menu, HUD.
        .target(
            name: "SnipsApp",
            dependencies: ["SnipsCore"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        // The shipped executable.
        .executableTarget(
            name: "Snips",
            dependencies: ["SnipsApp"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        // End-to-end test: drives real keystrokes into SnipsTestTarget. Not shipped.
        .executableTarget(
            name: "SnipsSelfTest",
            dependencies: ["SnipsApp", "SnipsCore"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        // A window full of text fields (native and web) for the self-test to type into. Not shipped.
        .executableTarget(
            name: "SnipsTestTarget",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(name: "SnipsCoreTests", dependencies: ["SnipsCore"]),
    ]
)
