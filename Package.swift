// swift-tools-version: 6.0
import PackageDescription

// Targets current macOS on Apple Silicon only; no older OS versions or Intel.
let package = Package(
    name: "Fil",
    defaultLocalization: "en",
    platforms: [.macOS("27.0")],
    products: [
        .library(name: "ScanCore", targets: ["ScanCore"]),
        .executable(name: "fil", targets: ["fil"]),
        .library(name: "CleanCore", targets: ["CleanCore"]),
        .library(name: "MapCore", targets: ["MapCore"]),
        .executable(name: "FilApp", targets: ["FilApp"]),
    ],
    dependencies: [
        .package(url: "https://github.com/swiftlang/swift-subprocess.git", exact: "1.0.3")
    ],
    targets: [
        .target(name: "ScanCore"),
        .target(
            name: "CleanCore",
            dependencies: [
                "ScanCore",
                .product(name: "Subprocess", package: "swift-subprocess"),
            ],
            // Rule packs (`rules/packs/*.json`) compiled into the library; nothing is read from disk at run time.
            plugins: ["RulePacksPlugin"]),
        // Build tool of RulePacksPlugin: writes the bundled packs as a Swift file (docs/design/11-rule-packs.md §5.2).
        .executableTarget(name: "RulePackEmbed"),
        .plugin(name: "RulePacksPlugin", capability: .buildTool(), dependencies: ["RulePackEmbed"]),
        .executableTarget(name: "fil", dependencies: ["CleanCore", "ScanCore"]),
        // Disk Map geometry: squarified treemap and the two-level layout. No UI.
        .target(name: "MapCore", dependencies: ["CleanCore"]),
        // The app's logic without a window: scan session, tree view, view model. Imports no UI framework.
        .target(name: "AppCore", dependencies: ["ScanCore", "CleanCore", "MapCore"]),
        // The SwiftUI app: views, menus and AppKit calls only (docs/design/09-app.md).
        .executableTarget(
            name: "FilApp", dependencies: ["AppCore", "ScanCore", "CleanCore", "MapCore"],
            resources: [.process("Resources")]),
        // Fixture helpers shared by the test targets: temporary trees, never the home folder or the real Trash.
        .target(name: "TestSupport", path: "Tests/TestSupport"),
        .testTarget(name: "ScanCoreTests", dependencies: ["ScanCore", "TestSupport"]),
        .testTarget(name: "CleanCoreTests", dependencies: ["CleanCore", "ScanCore", "TestSupport"]),
        .testTarget(name: "FilTests", dependencies: ["fil", "CleanCore"]),
        .testTarget(
            name: "AppCoreTests", dependencies: ["AppCore", "ScanCore", "CleanCore", "MapCore", "TestSupport"]),
        .testTarget(name: "MapCoreTests", dependencies: ["MapCore", "CleanCore"]),
    ]
)
