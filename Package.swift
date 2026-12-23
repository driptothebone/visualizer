// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "ClaudeVisualizer",
    defaultLocalization: "en",
    platforms: [
        .macOS(.v14)  // macOS 14+ for @Observable macro
    ],
    products: [
        // Exposed so the Xcode app + widget targets can link the shared core.
        .library(name: "ClaudeVisualizerCore", targets: ["ClaudeVisualizerCore"]),
        // The shared suite look (Retro CRT default, Standard opt-in),
        // vendored from the suite kit; the Xcode app target links it too.
        .library(name: "TicToolsTheme", targets: ["TicToolsTheme"]),
        .executable(name: "visualizer-api", targets: ["VisualizerUsageCLI"])
    ],
    targets: [
        .testTarget(
            name: "HermesIncrementalReadTests",
            dependencies: ["ClaudeVisualizerCore", "VisualizerTestSupport"],
            path: "Tests/HermesIncrementalReadTests"
        ),
        .target(
            name: "VisualizerSearch",
            path: "Sources/VisualizerSearch"
        ),
        .target(
            name: "ClaudeVisualizerCore",
            dependencies: ["VisualizerSearch"],
            path: "Sources/ClaudeVisualizerCore",
            resources: [.process("Localizations")],
            // System libsqlite3 only: OpenCode's store is read directly with
            // `import SQLite3`, matching the app target's CodexGoalReader.
            linkerSettings: [.linkedLibrary("sqlite3")]
        ),
        // Shared theme authority: voice-hub `VoiceHub/Sources/TicToolsTheme`.
        // This vendored Visualizer variant/version stays unchanged here. Theme
        // updates require separate reviewed integration; never edit this copy
        // incidentally during release housekeeping.
        .target(
            name: "TicToolsTheme",
            dependencies: ["VisualizerSearch"],
            path: "Sources/TicToolsTheme",
            resources: [
                .copy("Resources/PressStart2P-Regular.ttf"),
                .copy("Resources/PressStart2P-OFL.txt")
            ]
        ),
        // Kept as a FAST HEADLESS COMPILE CHECK of the app sources, NOT the
        // shipping build. The real build is the Xcode project
        // (visualizer/visualizer.xcodeproj) which produces the Team-signed
        // unified menu-bar app + desktop widget — see install.sh. `swift build`
        // here just confirms the app sources compile (and feeds the regression
        // runner) without invoking Xcode or signing. Canonical app sources live
        // under the Xcode project so both build systems compile the same files.
        .executableTarget(
            name: "ClaudeVisualizer",
            dependencies: ["ClaudeVisualizerCore", "TicToolsTheme"],
            path: "visualizer/visualizer/ClaudeVisualizer",
            resources: [.process("Localizations")]
        ),
        .executableTarget(
            name: "PollingBenchmarks",
            dependencies: ["ClaudeVisualizerCore", "VisualizerTestSupport"],
            path: "Tests/PollingBenchmarks"
        ),
        .executableTarget(
            name: "AdapterHardeningTests",
            dependencies: ["ClaudeVisualizerCore"],
            path: "Tests/AdapterHardeningTests"
        ),
        // #93 — the one place the tests open a UserDefaults suite: each suite
        // lives in its own temporary folder (never ~/Library/Preferences) and
        // is deleted after the test. Test-only; the app never links it.
        .target(
            name: "VisualizerTestSupport",
            path: "Tests/TestSupport"
        ),
        .testTarget(
            name: "PeerSessionViewTests",
            dependencies: ["ClaudeVisualizer", "ClaudeVisualizerCore", "TicToolsTheme", "VisualizerTestSupport"],
            path: "Tests/PeerSessionViewTests"
        ),
        .executableTarget(
            name: "PeerDetailsRegression",
            dependencies: ["ClaudeVisualizerCore"],
            path: "Tests/PeerDetailsRegression"
        ),
        .executableTarget(
            name: "RegressionTests",
            dependencies: ["ClaudeVisualizerCore", "TicToolsTheme", "VisualizerTestSupport"],
            path: "Tests/RegressionTests",
            exclude: ["Fixtures"]
        ),
        // The `visualizer` command-line tool (docs/CLI.md). The product keeps
        // the name `visualizer-api`, the file the app bundles; the read-only
        // HTTP API that name once served is retired (#192).
        .executableTarget(
            name: "VisualizerUsageCLI",
            dependencies: ["ClaudeVisualizerCore"],
            path: "Sources/VisualizerUsageCLI"
        ),
        // #192 — the `visualizer` link in ~/.local/bin, the --yes rule for
        // secrets and access, and the retired agent API's leftovers. Core
        // only, so it runs on the Mac and on Linux.
        .testTarget(
            name: "AgentCLICoreTests",
            dependencies: ["ClaudeVisualizerCore", "VisualizerTestSupport"],
            path: "Tests/AgentCLICoreTests"
        ),
        // agent-cli — the isolated control host. Test-only: it runs the real key list, web dashboard and Other Mac
        // listeners and the control socket against one explicit data folder,
        // so scripts/test_agent_cli.sh can drive the real `visualizer` CLI
        // without the installed app. Never part of the app bundle.
        .executableTarget(
            name: "VisualizerControlHost",
            dependencies: ["ClaudeVisualizerCore"],
            path: "Sources/VisualizerControlHost"
        )
    ]
)

#if os(Linux)
// MARK: - Linux (the headless collector, docs/LINUX-COLLECTOR-PLAN.md P1)
//
// Evaluated only when the manifest runs on a Linux host. On a Mac this block
// does not exist: the package graph above is exactly the shipping one, no
// dependency is resolved and no Linux target is seen.

// These stay on the Mac by design: SwiftUI/AppKit/CoreText targets, and
// AdapterHardeningTests, which compiles the app's own quota scan services
// (symlinked from the app sources).
let macOnlyTargets: Set<String> = [
    "ClaudeVisualizer", "TicToolsTheme", "RegressionTests", "PeerSessionViewTests", "AdapterHardeningTests"
]
package.targets.removeAll { macOnlyTargets.contains($0.name) }
package.products.removeAll { $0.name == "TicToolsTheme" }

// SHA256/HMAC: swift-crypto is CryptoKit's API on Linux (a dependency, not a
// vendored copy). Pinned exactly. No Package.resolved is committed: a Mac
// resolves no dependencies and would delete it. swift-crypto's own swift-asn1
// requirement floats within the range swift-crypto declares.
package.dependencies += [
    .package(url: "https://github.com/apple/swift-crypto.git", exact: "5.1.1")
]
for target in package.targets where target.name == "ClaudeVisualizerCore" {
    target.dependencies += [
        .product(name: "Crypto", package: "swift-crypto"),
        "SQLite3",
        "CZlib"
    ]
}
// The benchmark hashes its own output with SHA256 (CryptoKit on the Mac).
for target in package.targets where target.name == "PollingBenchmarks" {
    target.dependencies += [.product(name: "Crypto", package: "swift-crypto")]
}
package.targets += [
    // The system libsqlite3 (`libsqlite3-dev`), under the macOS SDK's module
    // name so `import SQLite3` reads the same on both systems.
    .systemLibrary(
        name: "SQLite3",
        path: "Sources/LinuxSystem/SQLite3",
        pkgConfig: "sqlite3",
        providers: [.apt(["libsqlite3-dev"])]
    ),
    // The system zlib, for the raw-deflate shim that stands in for Apple's
    // Compression framework (`PeerUsageExchange`'s wire format).
    .systemLibrary(
        name: "CZlib",
        path: "Sources/LinuxSystem/CZlib",
        pkgConfig: "zlib",
        providers: [.apt(["zlib1g-dev"])]
    ),
    // The collector's own code: the `CollectorState` contract and the
    // `SessionCollector`/`ProcessTable` seams. P2–P5 fill it.
    .target(
        name: "VisualizerCollectorKit",
        dependencies: ["ClaudeVisualizerCore"],
        path: "Sources/VisualizerCollectorKit"
    ),
    // The headless daemon (P2). A stub in P1.
    .executableTarget(
        name: "VisualizerCollector",
        dependencies: ["VisualizerCollectorKit", "ClaudeVisualizerCore"],
        path: "Sources/VisualizerCollector"
    ),
    // Test helper: the CLI's hidden prompt as a program, so the tests can
    // drive it through a pseudo-terminal (no Linux user ever runs it).
    .executableTarget(
        name: "LinuxPromptProbe",
        dependencies: ["ClaudeVisualizerCore"],
        path: "Sources/LinuxPromptProbe"
    ),
    // Linux's own test target (RegressionTests and PeerSessionViewTests link
    // the macOS-only theme and app). Its fixtures live in the shared
    // Tests/Fixtures/linux-collector so the Mac-side pieces read the same files.
    .testTarget(
        name: "CollectorLinuxTests",
        dependencies: [
            "VisualizerCollectorKit",
            "ClaudeVisualizerCore",
            "LinuxPromptProbe",
            "VisualizerTestSupport",
            .product(name: "Crypto", package: "swift-crypto")
        ],
        path: "Tests/CollectorLinuxTests"
    )
]
package.products += [
    .executable(name: "visualizer-collector", targets: ["VisualizerCollector"])
]
#endif
