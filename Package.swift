// swift-tools-version: 6.2
import PackageDescription

// Dependency rules: docs/architecture.md, section Modules.
// Core kits import Foundation only (CodexKit also Darwin, Dispatch and Synchronization for its socket; ClaudeKit, HookBridgeKit and AntigravityKit also Synchronization; KeymapKit and NotifyKit also TOMLDecoder, a pure-Swift TOML parser; PerfKit also os); HerdrViewUI and ActivityUI own the UI; HerdrView is the composition root.
let package = Package(
    name: "HerdrView",
    platforms: [.macOS(.v26)],
    products: [
        .executable(name: "Flock", targets: ["Flock"]),
        .executable(name: "flockd", targets: ["flockd"]),
        .executable(name: "HerdrView", targets: ["HerdrView"]),
    ],
    dependencies: [
        .package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.11.0"),
        .package(url: "https://github.com/mgriebling/SwiftMath", from: "1.7.3"),
        .package(url: "https://github.com/dduan/TOMLDecoder", from: "0.4.5"),
        .package(url: "https://github.com/migueldeicaza/SwiftTerm", from: "1.99.3"),
    ],
    targets: [
        .target(name: "FlockKit", dependencies: ["HerdrKit", "ShellKit", "CodexKit", "ClaudeKit", "AntigravityKit", "AgentKit", .product(name: "TOMLDecoder", package: "TOMLDecoder")]),
        .target(name: "ActivityUI", dependencies: ["ShellKit"]),
        .executableTarget(name: "flockd", dependencies: ["FlockKit", "ActivityUI"]),
        .executableTarget(name: "Flock", dependencies: [.product(name: "Sparkle", package: "Sparkle"), "FlockKit", "ClaudeKit", "CodexKit", "AntigravityKit", "NotifyKit", "HerdrViewUI", "ThemeKit", "ShellKit", "HerdrKit", "AgentKit", "KeymapKit", "StatuslineKit", "TerminalKit", .product(name: "SwiftTerm", package: "SwiftTerm")], linkerSettings: [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])]),
        .testTarget(name: "FlockKitTests", dependencies: ["FlockKit", "CodexKit", "TestSupport"]),
        .target(name: "PerfKit"),
        .target(name: "HerdrKit", dependencies: ["PerfKit"]),
        .target(name: "AgentKit", dependencies: ["HerdrKit", "KeymapKit"]),
        .target(name: "HookBridgeKit", dependencies: ["FileStoreKit", "HerdrKit", "PerfKit"]),
        .target(name: "ClaudeKit", dependencies: ["AgentKit", "HerdrKit", "HookBridgeKit", "KeymapKit", "PerfKit", "FileStoreKit"]),
        .target(name: "AntigravityKit", dependencies: ["AgentKit", "HerdrKit", "HookBridgeKit", "FileStoreKit", "KeymapKit"]),
        .target(name: "CodexKit", dependencies: ["AgentKit", "HerdrKit", "KeymapKit"]),
        .target(name: "KeymapKit", dependencies: ["FileStoreKit", .product(name: "TOMLDecoder", package: "TOMLDecoder")]),
        .target(name: "TerminalKit", dependencies: ["HerdrKit", "PerfKit"]),
        .target(name: "FileStoreKit"),
        .target(name: "ThemeKit", dependencies: ["FileStoreKit"]),
        .target(name: "StatuslineKit", dependencies: ["AgentKit", "HerdrKit", "FileStoreKit"]),
        .target(name: "ShellKit", dependencies: ["HerdrKit", "KeymapKit"]),
        .target(
            name: "NotifyKit",
            dependencies: ["HerdrKit", "ShellKit", .product(name: "TOMLDecoder", package: "TOMLDecoder")]
        ),
        .target(
            name: "TestSupport",
            dependencies: ["AgentKit", "HerdrKit", "ClaudeKit", "CodexKit", "KeymapKit", "TerminalKit", "ThemeKit", "ShellKit", "StatuslineKit"]
        ),
        .target(
            name: "HerdrViewUI",
            dependencies: [
                "ActivityUI", "AgentKit", "HerdrKit", "KeymapKit", "TerminalKit", "ThemeKit", "StatuslineKit", "ShellKit", "NotifyKit", "PerfKit",
                .product(name: "SwiftMath", package: "SwiftMath"),
                .product(name: "SwiftTerm", package: "SwiftTerm"),
            ],
            resources: [.copy("Resources/mermaid.min.js"), .copy("Resources/mermaid.html")]
        ),
        .executableTarget(
            name: "HerdrView",
            dependencies: [
                "AgentKit", "HerdrKit", "ClaudeKit", "CodexKit", "AntigravityKit", "KeymapKit", "TerminalKit", "ThemeKit", "ShellKit", "StatuslineKit", "NotifyKit", "PerfKit", "HerdrViewUI",
            ]
        ),
        // Renders chat views with fakes into PNGs and benchmarks transcript rendering; never part of the app.
        .executableTarget(
            name: "ChatHarness",
            dependencies: ["AgentKit", "ClaudeKit", "CodexKit", "AntigravityKit", "HerdrKit", "TestSupport", "ThemeKit", "StatuslineKit", "TerminalKit", "HerdrViewUI"]
        ),
        .testTarget(name: "HerdrKitTests", dependencies: ["HerdrKit", "TestSupport"], resources: [.copy("Fixtures")]),
        .testTarget(name: "AgentKitTests", dependencies: ["AgentKit", "KeymapKit", "TestSupport"]),
        .testTarget(name: "ClaudeKitTests", dependencies: ["AgentKit", "ClaudeKit", "KeymapKit", "TestSupport"]),
        .testTarget(
            name: "CodexKitTests", dependencies: ["CodexKit", "AgentKit", "HerdrKit", "KeymapKit", "TestSupport"], resources: [.copy("Fixtures")]
        ),
        .testTarget(name: "KeymapKitTests", dependencies: ["KeymapKit", "TestSupport"]),
        .testTarget(name: "TerminalKitTests", dependencies: ["TerminalKit", "TestSupport"]),
        .testTarget(name: "FileStoreKitTests", dependencies: ["FileStoreKit"]),
        .testTarget(name: "HookBridgeKitTests", dependencies: ["HookBridgeKit", "HerdrKit"]),
        .testTarget(
            name: "AntigravityKitTests", dependencies: ["AntigravityKit", "AgentKit", "HerdrKit", "HookBridgeKit", "KeymapKit", "TestSupport"],
            resources: [.copy("Fixtures")]
        ),
        .testTarget(name: "PerfKitTests", dependencies: ["PerfKit"]),
        .testTarget(name: "ThemeKitTests", dependencies: ["ThemeKit", "TestSupport"]),
        .testTarget(name: "StatuslineKitTests", dependencies: ["AgentKit", "StatuslineKit", "TestSupport"]),
        .testTarget(name: "ShellKitTests", dependencies: ["ShellKit", "TestSupport"]),
        .testTarget(name: "NotifyKitTests", dependencies: ["NotifyKit", "HerdrKit", "ShellKit", "TestSupport"]),
        .testTarget(
            name: "HerdrViewUITests",
            dependencies: ["HerdrViewUI", "AgentKit", "ClaudeKit", "HerdrKit", "KeymapKit", "ShellKit", "ThemeKit", "StatuslineKit", "TestSupport"]
        ),
    ]
)
