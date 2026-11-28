// swift-tools-version: 6.2
//
//  Package.swift
//  TerminalCore
//

import PackageDescription

// Linux has neither Combine nor CryptoKit, so it takes the drop-in stand-ins.
// Declared under `#if os(Linux)` rather than as platform-conditional target
// dependencies: a condition still resolves and fetches the package everywhere,
// and the macOS app, which consumes this package from Xcode, must resolve
// nothing new. Pinned exactly so a Linux build is reproducible.
#if os(Linux)
let platformDependencies: [Package.Dependency] = [
    .package(url: "https://github.com/OpenCombine/OpenCombine.git", exact: "0.14.0"),
    .package(url: "https://github.com/apple/swift-crypto.git", exact: "5.2.0"),
]
let platformTargetDependencies: [Target.Dependency] = [
    .product(name: "OpenCombine", package: "OpenCombine"),
    .product(name: "Crypto", package: "swift-crypto"),
]
// SwiftPM has no String Catalog compiler on Linux. The catalog ships as the
// JSON Xcode edits and StringLocalizationLinux.swift reads it at run time.
let stringCatalog = Resource.copy("Resources/Localizable.xcstrings")
#else
let platformDependencies: [Package.Dependency] = []
let platformTargetDependencies: [Target.Dependency] = []
let stringCatalog = Resource.process("Resources/Localizable.xcstrings")
#endif

// The app's logic that needs no window, so it can be exercised by `swift test`
// instead of by launching Terminal and looking at it. The build settings mirror
// the app target's — Swift 5 language mode with main-actor-by-default isolation
// — so a file moving in or out of here compiles the same way on both sides.
let package = Package(
    name: "TerminalCore",
    // The package owns a second String Catalog: Xcode extracts
    // `String(localized:)` per target and never reaches into package sources
    // from the app's catalog. See LOCALIZATION.md.
    defaultLocalization: "en",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "TerminalCore", targets: ["TerminalCore"]),
        // Test support, linked by no app: the shared product rules as data
        // (Tests/Fixtures), for each frontend's tests to replay.
        .library(name: "TerminalCoreFixtures", targets: ["TerminalCoreFixtures"]),
    ],
    dependencies: platformDependencies,
    targets: [
        .target(
            name: "TerminalCore",
            dependencies: platformTargetDependencies,
            resources: [stringCatalog, .copy("Resources/RemoteAgents")],
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
        .target(
            name: "TerminalCoreFixtures",
            dependencies: ["TerminalCore"] + platformTargetDependencies,
            path: "Tests/Fixtures",
            // Read from the source tree by path (`ContractFixtures`), not
            // bundled: a resource bundle's location differs between build
            // systems, and every test run has the sources.
            exclude: ["Agent", "Automation", "SessionRestore"],
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
        .testTarget(
            name: "TerminalCoreTests",
            dependencies: ["TerminalCore", "TerminalCoreFixtures"] + platformTargetDependencies,
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
    ],
    swiftLanguageModes: [.v5]
)
