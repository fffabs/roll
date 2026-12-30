// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Roll",
    platforms: [.macOS(.v15)],
    targets: [
        // Pure geometry, physics and rules. No AppKit, so it can be tested on its own.
        .target(name: "RollKit"),
        // The app: window, Metal renderer, text, sound, menu.
        .executableTarget(name: "Roll", dependencies: ["RollKit"], exclude: ["Shaders.metal"]),
        .testTarget(name: "RollKitTests", dependencies: ["RollKit"]),
    ],
    swiftLanguageModes: [.v5]
)
