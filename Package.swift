// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "SpaceSweep",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "CleanCore", targets: ["CleanCore"]),
        .executable(name: "SpaceSweep", targets: ["SpaceSweep"]),
        // Command-line tool bundled inside the app as Contents/Resources/bin/spacesweep.
        .executable(name: "spacesweep-cli", targets: ["SpaceSweepCLI"]),
    ],
    targets: [
        // Pure-Foundation scanning / cleaning engine. No AppKit, so it can be unit-tested anywhere.
        .target(
            name: "CleanCore",
            path: "Sources/CleanCore"
        ),
        // The SwiftUI macOS app.
        .executableTarget(
            name: "SpaceSweep",
            dependencies: ["CleanCore"],
            path: "Sources/SpaceSweep"
        ),
        // The `spacesweep` command-line tool (same engine), for scripts and AI agents.
        .executableTarget(
            name: "SpaceSweepCLI",
            dependencies: ["CleanCore"],
            path: "Sources/SpaceSweepCLI"
        ),
        .testTarget(
            name: "CleanCoreTests",
            dependencies: ["CleanCore"],
            path: "Tests/CleanCoreTests"
        ),
    ]
)
