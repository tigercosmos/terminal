// swift-tools-version: 6.2
//
//  Package.swift
//  TerminalLinux
//

import Foundation
import PackageDescription

// Terminal's Linux frontend: a native GTK4 host for the same Alacritty bridge the
// macOS app links. The build settings mirror `TerminalCore` — Swift 5 language
// mode with main-actor-by-default isolation — so code moving between the
// packages compiles the same way on both sides.
//
// The bridge is not built here. Run
// `cargo build --release --locked --manifest-path Vendor/alacritty-bridge/Cargo.toml`
// first; SwiftPM does not see the archive as an input, so rebuild with cargo
// whenever the bridge changes and SwiftPM relinks on its next build.

/// Where cargo leaves `libterminal_alacritty.a`. Absolute because a relative
/// `-L` resolves against whatever directory the linker happens to run in.
let bridgeLibraryDirectory = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()
    .appendingPathComponent("../Vendor/alacritty-bridge/target/release")
    .standardizedFileURL
    .path

// Code that observes TerminalCore's models needs Combine, which Linux lacks.
// Same stand-in and pin as TerminalCore's own manifest, declared the same way
// so a macOS resolution of this package fetches nothing new.
#if os(Linux)
let platformDependencies: [Package.Dependency] = [
    .package(url: "https://github.com/OpenCombine/OpenCombine.git", exact: "0.14.0"),
]
let combineDependencies: [Target.Dependency] = [
    .product(name: "OpenCombine", package: "OpenCombine"),
]
#else
let platformDependencies: [Package.Dependency] = []
let combineDependencies: [Target.Dependency] = []
#endif

// The colour themes are the macOS app's own data: Ghostty's catalog in the
// `Vendor/libghostty-spm` submodule, compiled here through the relative
// symlink `Sources/GhosttyTheme` rather than copied into the repository a
// second time. A checkout without the submodule leaves that link dangling,
// which SwiftPM reports only as a missing target directory; say what to run.
let themeCatalogSource = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()
    .appendingPathComponent("Sources/GhosttyTheme/GhosttyThemeCatalog.swift")
    .path
if !FileManager.default.fileExists(atPath: themeCatalogSource) {
    FileHandle.standardError.write(Data("""
        TerminalLinux: Vendor/libghostty-spm, which holds the colour themes, is not checked out.
        Run `make build`, or `git submodule update --init --depth 1 Vendor/libghostty-spm`.

        """.utf8))
    exit(1)
}

// How the modules depend on one another. Each target declares exactly the
// modules its sources import, and `Tests/ManifestTests` holds the two equal,
// with four kinds of dependency allowed no `import`: the flags-only
// `CGtkSourceFlags` and `CWebKitFlags` wherever `CGtk`'s header is read,
// OpenCombine wherever TerminalCore is seen, `AlacrittyHost` beside
// `CTerminalAlacritty` for the archive's linker settings, and an executable a
// test target runs.
//
// A piece imports the layers below the pieces — TerminalCore, the C modules,
// `TerminalSurface`, `AlacrittyHost`, `GLibMainQueue`, `GtkInterop`,
// `TerminalResources`, `HeldProcesses`, the file icons, `GhosttyTheme`,
// `WorkspaceModel` and `ShellInterfaces` — and no other piece, except at
// these composition points (the same list is in `Tests/ManifestTests`):
// - `TerminalPane` assembles `SurfaceCells`, `SurfaceKeys`, `SurfacePointer`,
//   `PaneGlyphs` and `PaneGLRenderer`;
// - `PanePointerGtk` and `PaneClipboardGtk` attach to a `TerminalPane`;
// - `ShellInterfaces` carries a pane's appearance (`TerminalPane`,
//   `PaneGlyphs`), so whatever uses a seam sees those too;
// - `ShellSessions` makes a session of a pane and its two attachments;
// - `ShellSettings` previews a pane's font and palette;
// - the Files, Git, Compare and Info panels implement `ShellPanels`' contract;
// - `AutomationService` reports and drives `AgentModel`'s agents.
// The app's host library (`TerminalApp`, which its executable and its checks
// both run), the `terminal` command, the checks and the tests join whatever
// they need.
let package = Package(
    name: "TerminalLinux",
    platforms: [.macOS(.v15)],
    products: [
        .executable(name: "terminal-linux", targets: ["terminal-linux"]),
    ],
    // TerminalCore is the app's window-free logic, shared with macOS.
    // `AlacrittyHost` stays below it, so the session layer builds without
    // TerminalCore's dependencies; the checks that start programs take it
    // for `ChildProcessSignals`.
    dependencies: [.package(path: "../TerminalCore")] + platformDependencies,
    targets: [
        // The bridge's hand-maintained header, referenced in place by a module
        // map so the two can never drift. The map also autolinks the archive.
        .systemLibrary(name: "CTerminalAlacritty"),
        // GLib's main loop plus the libdispatch hooks that let it drain the
        // main queue, which is what Swift's main actor runs on.
        .systemLibrary(name: "CGLibMainLoop", pkgConfig: "glib-2.0"),
        .target(
            name: "AlacrittyHost",
            dependencies: ["CTerminalAlacritty"],
            swiftSettings: [.defaultIsolation(MainActor.self)],
            linkerSettings: [
                .unsafeFlags(["-L\(bridgeLibraryDirectory)"]),
                // What `rustc --print native-static-libs` lists for the archive;
                // the Swift driver already brings libc, libm, and libpthread.
                .linkedLibrary("util"),
                .linkedLibrary("rt"),
                .linkedLibrary("dl"),
                .linkedLibrary("gcc_s"),
            ]
        ),
        .target(
            name: "GLibMainQueue",
            dependencies: ["CGLibMainLoop"],
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
        // GTK 4.6 and libadwaita 1.1 — what Ubuntu 22.04 ships — over raw C
        // interop. `libadwaita-1`'s pkg-config pulls in GTK, Pango, and Cairo.
        .systemLibrary(name: "CGtk", pkgConfig: "libadwaita-1"),
        // GtkSourceView's compiler and linker flags, for `CGtk`'s headers.
        .systemLibrary(name: "CGtkSourceFlags", pkgConfig: "gtksourceview-5"),
        // WebKitGTK 6.0's, for the browser pane's web view in `CGtk`'s headers.
        .systemLibrary(name: "CWebKitFlags", pkgConfig: "webkitgtk-6.0"),
        // What the interop needs written in C: GObject subclasses and
        // wrappers for GLib's variadic calls.
        .target(
            name: "CGtkSupport",
            dependencies: ["CGtk"]
        ),
        // The Swift side of that interop: signal closures and their
        // ownership, list models over Swift arrays, model observation,
        // actions, and the small widget builders the app's panels share.
        .target(
            name: "GtkInterop",
            dependencies: ["CGtk", "CGtkSourceFlags", "CWebKitFlags", "CGtkSupport"] + combineDependencies,
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
        // Constructs widgets but never shows one; skips where no display
        // can be opened.
        .testTarget(
            name: "GtkInteropTests",
            dependencies: ["GtkInterop", "CGtk", "CGtkSupport", "GtkTestSupport", "TestScratch"] + combineDependencies,
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
        .testTarget(
            name: "AlacrittyHostTests",
            // TerminalCore for `ChildProcessSignals`, which every test launch
            // goes through; the library itself stays below it.
            dependencies: [
                "AlacrittyHost", "CTerminalAlacritty", "TestScratch", .product(name: "TerminalCore", package: "TerminalCore"),
            ],
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
        // What the check programs share, so each states only its own steps:
        // the one rule for which X server a check may run on, real input
        // sent there, the environment taken out before anything starts,
        // the condition waiter, the pass/fail report, GLib's log counted,
        // and processes known by pid. Not a piece of the app: only the
        // checks depend on it.
        .target(
            name: "CheckSupport",
            dependencies: [
                "GtkInterop", "CGtk", .product(name: "TerminalCore", package: "TerminalCore"),
            ] + combineDependencies,
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
        .testTarget(
            name: "CheckSupportTests",
            dependencies: ["CheckSupport", .product(name: "TerminalCore", package: "TerminalCore")],
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),

        // MARK: The terminal pane
        //
        // One module per piece, assembled by `TerminalPane` (the rule is at
        // the top of this file). The split is finer than the code strictly
        // needs: it keeps the pure pieces testable with no display, and lets
        // a piece that does not compile yet break nobody's build but its own.

        // The seams: metrics, geometry, the atlas protocols, the instance
        // layout. No dependencies, so everything below can import it — and
        // so the one rule for quoting text typed into a shell (`ShellText`),
        // which the pane, the session model, the panels, the clipboard and
        // automation share, lives here too.
        .target(
            name: "TerminalSurface",
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
        .testTarget(
            name: "TerminalSurfaceTests",
            dependencies: ["TerminalSurface", .product(name: "TerminalCore", package: "TerminalCore")],
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
        // Grid snapshot → draw instances. Depends on `AlacrittyHost` for the
        // bridge's cell types and for the archive's linker settings.
        .target(
            name: "SurfaceCells",
            dependencies: ["TerminalSurface", "AlacrittyHost", "CTerminalAlacritty"],
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
        .testTarget(
            name: "SurfaceCellsTests",
            dependencies: ["SurfaceCells", "TerminalSurface", "AlacrittyHost", "CTerminalAlacritty"],
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
        // Key, modifiers and terminal mode → the bytes a program reads.
        .target(
            name: "SurfaceKeys",
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
        .testTarget(
            name: "SurfaceKeysTests",
            dependencies: ["SurfaceKeys"],
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
        // Mouse reports, selection gestures and scroll arithmetic, with no
        // toolkit in them.
        .target(
            name: "SurfacePointer",
            dependencies: [
                "TerminalSurface",
                // `UserDirectories.expandingTilde`: a link's `~` is the app's rule.
                .product(name: "TerminalCore", package: "TerminalCore"),
            ] + combineDependencies,
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
        .testTarget(
            name: "SurfacePointerTests",
            dependencies: ["SurfacePointer", "TerminalSurface"],
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
        // Pango/Cairo glyph atlas and font metrics. CPU-side only — no GL —
        // so it runs under `swift test`.
        .target(
            name: "PaneGlyphs",
            dependencies: ["TerminalSurface", "CGtk", "CGtkSourceFlags", "CWebKitFlags"],
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
        .testTarget(
            name: "PaneGlyphsTests",
            dependencies: ["PaneGlyphs", "TerminalSurface", "CGtk", "TestScratch"],
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
        // The OpenGL renderer: draws a `SurfaceFrame` from a
        // `GlyphAtlasPixels` inside whatever GL context is current.
        .target(
            name: "PaneGLRenderer",
            dependencies: ["TerminalSurface", "CGtk", "CGtkSourceFlags", "CWebKitFlags"],
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
        // The renderer's GL-free part: decoding Kitty images from untrusted
        // PNG, which gdk-pixbuf does with no display.
        .testTarget(
            name: "PaneGLRendererTests",
            dependencies: ["PaneGLRenderer", "CGtk", "TestScratch"],
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
        // GL needs a realized window, so the renderer's check is an
        // executable that opens one, draws a known frame and reads it back.
        .executableTarget(
            name: "pane-gl-renderer-check",
            dependencies: ["PaneGLRenderer", "TerminalSurface", "GtkInterop", "GLibMainQueue", "CGtk", "CheckSupport"],
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
        // The pane itself: a GtkGLArea joined to a session, the builder, the
        // atlas and the renderer, with keyboard and input-method handling.
        .target(
            name: "TerminalPane",
            dependencies: [
                "TerminalSurface", "SurfaceCells", "SurfaceKeys", "SurfacePointer",
                "PaneGlyphs", "PaneGLRenderer", "AlacrittyHost", "GtkInterop", "CGtk",
                "CTerminalAlacritty",
                // `UserDirectories`: the shell's home is the app's rule.
                .product(name: "TerminalCore", package: "TerminalCore"),
            ] + combineDependencies,
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
        // The pane's pure parts: the launch shim, OSC 7 host checks, the
        // shortcut table and the layout fallback. The GTK parts are checked by
        // `pane-pointer-check`, which needs a window; a pane with a shell
        // but no window is tested here where a display is open.
        .testTarget(
            name: "TerminalPaneTests",
            dependencies: [
                "TerminalPane", "SurfaceKeys", "AlacrittyHost", "CTerminalAlacritty", "CGtk", "TestScratch", "GtkTestSupport",
                .product(name: "TerminalCore", package: "TerminalCore"),
            ],
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
        // Mouse, selection, scrolling and links: GTK's controllers feeding
        // `SurfacePointer`'s state machine, and its actions carried out on a
        // pane. Separate from `TerminalPane` so the pane has no opinion about
        // pointer conventions.
        .target(
            name: "PanePointerGtk",
            dependencies: [
                "TerminalPane", "SurfacePointer", "SurfaceKeys", "TerminalSurface",
                "AlacrittyHost", "GtkInterop", "CGtk",
            ],
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
        // An input method for the checks, so a composition can be typed with
        // real keys where no fcitx5 or IBus runs. Not a piece of the app.
        .target(
            name: "CCheckInputMethod",
            dependencies: ["CGtk"]
        ),
        .executableTarget(
            name: "pane-pointer-check",
            dependencies: [
                "PanePointerGtk", "TerminalPane", "SurfacePointer", "SurfaceKeys", "TerminalSurface",
                "AlacrittyHost", "CTerminalAlacritty", "PaneGlyphs", "GLibMainQueue", "GtkInterop", "CGtk", "CheckSupport",
                "CCheckInputMethod",
                .product(name: "TerminalCore", package: "TerminalCore"),
            ] + combineDependencies,
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
        // Copy and paste, the paste-protection and OSC 52 prompts, PRIMARY,
        // the context menu and file drops.
        .target(
            name: "PaneClipboardGtk",
            dependencies: [
                "TerminalPane", "SurfacePointer", "SurfaceKeys", "TerminalSurface",
                "AlacrittyHost", "TerminalResources", "GtkInterop", "CGtk",
            ],
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
        .executableTarget(
            name: "pane-clipboard-check",
            dependencies: [
                "PaneClipboardGtk", "TerminalPane", "SurfacePointer", "SurfaceKeys",
                "AlacrittyHost", "PaneGlyphs", "GLibMainQueue", "GtkInterop", "CGtk", "CheckSupport",
                .product(name: "TerminalCore", package: "TerminalCore"),
            ] + combineDependencies,
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
        // MARK: The app shell
        //
        // What the window shows beyond one pane — projects, tabs, splits,
        // sessions, settings — as plain models with no toolkit in them, so
        // they run under `swift test`. The macOS app keeps the same logic in
        // types that import AppKit and SwiftUI; these are their ports.
        // Where the app's files are — the String Catalogs, fonts, icons,
        // agent integrations and the automation skill — in a checkout and
        // installed, and the one lookup every piece's text goes through. No
        // toolkit in it, so the `terminal` command can use it too. It ships
        // no SwiftPM resources: see `AppResources` for why.
        .target(
            name: "TerminalResources",
            dependencies: [.product(name: "TerminalCore", package: "TerminalCore")] + combineDependencies,
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
        .testTarget(
            name: "TerminalResourcesTests",
            dependencies: [
                "TerminalResources", "TestScratch",
            ] + combineDependencies,
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
        // Which Material file icon a file shows: the macOS app's table,
        // derived from its source by `scripts/derive-linux-file-icons.ts`,
        // and its lookup. Data only, no toolkit, nothing isolated.
        .target(name: "FileIconTable"),
        .testTarget(name: "FileIconTableTests", dependencies: ["FileIconTable"]),
        // Those icons drawn: SVGs decoded off the main thread into cached
        // textures, and the image every piece shows one in.
        .target(
            name: "FileIconsGtk",
            dependencies: ["FileIconTable", "TerminalResources", "GtkInterop", "CGtk"] + combineDependencies,
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
        .testTarget(
            name: "FileIconsGtkTests",
            dependencies: ["FileIconsGtk", "FileIconTable", "GtkInterop", "CGtk", "GtkTestSupport", "TestScratch"]
                + combineDependencies,
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
        // `pidfd_open(2)` and `pidfd_send_signal(2)`, which glibc 2.35 does
        // not wrap and Swift cannot reach through the variadic `syscall`.
        .systemLibrary(name: "CProcessHandle"),
        // A process held by a pidfd, the one way the app signals a process it
        // found rather than just started: the Info panel's Terminate and the
        // connections' ends at quit. Below every piece, so each can use it.
        .target(
            name: "HeldProcesses",
            dependencies: ["CProcessHandle"],
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
        .testTarget(
            name: "HeldProcessesTests",
            dependencies: ["HeldProcesses", "TestScratch", .product(name: "TerminalCore", package: "TerminalCore")],
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
        // Settings' Relaunch Terminal: this process replaced by the program
        // opened before the quit. Its tests drive it in the probe, a process
        // of its own, since it replaces whatever calls it.
        .target(
            name: "ProcessReplacement",
            dependencies: [.product(name: "TerminalCore", package: "TerminalCore")]
        ),
        .executableTarget(name: "process-replacement-probe", dependencies: ["ProcessReplacement"]),
        .testTarget(
            name: "ProcessReplacementTests",
            dependencies: [
                "ProcessReplacement", "process-replacement-probe", "TestScratch",
                .product(name: "TerminalCore", package: "TerminalCore"),
            ]
        ),
        .target(
            name: "WorkspaceModel",
            dependencies: [
                "TerminalResources", "HeldProcesses", "TerminalSurface", .product(name: "TerminalCore", package: "TerminalCore"),
            ] + combineDependencies,
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
        // The tests' scratch directories, made fresh under `/tmp` and left
        // behind; at most an emptied one is removed (`ScratchDirectory`).
        // With them, what keeps a test off the user's configuration
        // (`TestIsolation`), its Git and scratch repositories (`TestGit`,
        // `ScratchRepository`), and a GTK-free `poll`. Not a piece of the
        // app: only test targets depend on it.
        .target(
            name: "TestScratch",
            dependencies: [.product(name: "TerminalCore", package: "TerminalCore")] + combineDependencies,
            path: "Tests/TestScratch"
        ),
        // What the GTK test targets share: GTK opened on the test's display,
        // the main loop drained and waited on, GLib's warnings watched,
        // GObject fixtures, widget pictures and XTest input. Each target's
        // `TestDisplay` builds on it with the isolation of its own. Not a
        // piece of the app either.
        .target(
            name: "GtkTestSupport",
            dependencies: ["CGtk", "CGtkSourceFlags", "CWebKitFlags", "TestScratch"],
            path: "Tests/GtkTestSupport",
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
        // The model's fakes the shell's test targets share: terminal and
        // browser surfaces with nothing behind them, the factory that makes
        // them, and a workspace wired to it. Not a piece of the app.
        .target(
            name: "WorkspaceFakes",
            dependencies: ["WorkspaceModel", "TestScratch"],
            path: "Tests/WorkspaceFakes",
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
        .testTarget(
            name: "WorkspaceModelTests",
            dependencies: [
                "WorkspaceModel", "WorkspaceFakes", "TestScratch", "HeldProcesses",
                .product(name: "TerminalCore", package: "TerminalCore"),
                .product(name: "TerminalCoreFixtures", package: "TerminalCore"),
            ] + combineDependencies,
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
        // The seams between the shell's pieces, as `TerminalSurface` is for
        // the pane's: the few types they hand one another. A composition
        // point too: a pane's appearance is `TerminalPane`'s and
        // `PaneGlyphs`' types.
        .target(
            name: "ShellInterfaces",
            dependencies: [
                "CGtk", "WorkspaceModel", "TerminalPane", "PaneGlyphs", "AlacrittyHost", "CTerminalAlacritty",
                "GtkInterop", "CGtkSupport", "TerminalResources", .product(name: "TerminalCore", package: "TerminalCore"),
            ] + combineDependencies,
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
        // One tab's panes laid out from its split tree: dividers, focus,
        // zoom, and surfaces re-parented as the tree changes.
        .target(
            name: "ShellLayout",
            dependencies: [
                "ShellInterfaces", "WorkspaceModel", "GtkInterop", "CGtk", "CGtkSupport",
                "TerminalResources", "FileIconsGtk",
                .product(name: "TerminalCore", package: "TerminalCore"),
            ] + combineDependencies,
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
        .testTarget(
            name: "ShellLayoutTests",
            dependencies: [
                "ShellLayout", "ShellInterfaces", "WorkspaceModel", "GtkInterop", "CGtk", "CGtkSupport", "FileIconsGtk",
                "GtkTestSupport",
                .product(name: "TerminalCore", package: "TerminalCore"),
            ] + combineDependencies,
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
        // Terminals as the model's pane surfaces: a `TerminalPane` with its
        // pointer and clipboard handling behind `PaneSurface`, the launch
        // the model asks for, and what a session shows around its pane —
        // the find bar, notifications, the link and clipboard prompts.
        .target(
            name: "ShellSessions",
            dependencies: [
                "ShellInterfaces", "WorkspaceModel", "TerminalPane", "PanePointerGtk", "PaneClipboardGtk",
                "SurfacePointer", "AlacrittyHost", "PaneGlyphs",
                "GtkInterop", "CGtk", "CTerminalAlacritty",
                "TerminalResources",
                .product(name: "TerminalCore", package: "TerminalCore"),
            ] + combineDependencies,
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
        // The overlay scrollbar's and the progress bar's geometry and rules,
        // which need no window; and, where a display is open, a terminal's
        // exports from a real shell.
        .testTarget(
            name: "ShellSessionsTests",
            dependencies: [
                "ShellSessions", "TerminalPane", "WorkspaceModel", "AlacrittyHost", "CGtk", "TestScratch", "GtkTestSupport",
            ],
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
        // A terminal needs a realized GL window, so this piece's check is an
        // executable run on a nested display, like the pane's own.
        .executableTarget(
            name: "shell-sessions-check",
            dependencies: [
                "ShellSessions", "WorkspaceModel", "TerminalPane", "SurfacePointer", "PaneGlyphs",
                "GLibMainQueue", "GtkInterop", "CGtk", "CheckSupport",
                .product(name: "TerminalCore", package: "TerminalCore"),
            ] + combineDependencies,
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
        // The projects sidebar and each project's tabs.
        .target(
            name: "ShellSidebar",
            dependencies: [
                "ShellInterfaces", "WorkspaceModel", "GtkInterop", "CGtk", "CGtkSupport",
                "TerminalResources", "FileIconsGtk",
                .product(name: "TerminalCore", package: "TerminalCore"),
            ] + combineDependencies,
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
        .testTarget(
            name: "ShellSidebarTests",
            dependencies: [
                "ShellSidebar", "ShellInterfaces", "WorkspaceModel", "GtkInterop", "CGtk", "CGtkSupport", "FileIconsGtk",
                "GtkTestSupport", "WorkspaceFakes", "TestScratch",
                .product(name: "TerminalCore", package: "TerminalCore"),
            ] + combineDependencies,
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
        // The colour themes' data: names, backgrounds, foregrounds, cursors and
        // ANSI palettes, pure Swift. The one file that imports the macOS-only
        // `GhosttyTerminal` is left out; `ThemeCatalog` does its `isDark` and
        // palette conversion itself.
        .target(
            name: "GhosttyTheme",
            exclude: ["LICENSE", "GhosttyThemeDefinition+TerminalConfiguration.swift"]
        ),
        // The preferences window over the model's `AppSettings`, and the
        // appearance — palette, font, cursor, the shell's own colours — that
        // follows from the settings and the system's light or dark.
        .target(
            name: "ShellSettings",
            dependencies: [
                "ShellInterfaces", "WorkspaceModel", "TerminalPane", "PaneGlyphs",
                "AlacrittyHost", "CTerminalAlacritty", "GtkInterop", "CGtk", "CGtkSupport",
                "TerminalResources", "GhosttyTheme",
                .product(name: "TerminalCore", package: "TerminalCore"),
            ] + combineDependencies,
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
        .testTarget(
            name: "ShellSettingsTests",
            dependencies: [
                "ShellSettings", "ShellInterfaces", "WorkspaceModel", "TerminalPane", "PaneGlyphs", "TestScratch", "GtkTestSupport",
                "AlacrittyHost", "CTerminalAlacritty", "GtkInterop", "CGtk", "CGtkSupport", "GhosttyTheme",
            ] + combineDependencies,
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
        // MARK: The review features, the palette and the command line
        //
        // Each is a piece of its own, joined by the app; the four panels build
        // on `ShellPanels`, and automation on `AgentModel`.

        // The right-hand panel's frame: which panel shows, its width, and the
        // directory it follows; the panels themselves plug into it.
        .target(
            name: "ShellPanels",
            dependencies: [
                "ShellInterfaces", "WorkspaceModel", "GtkInterop", "CGtk", "CGtkSourceFlags", "CGtkSupport",
                "TerminalResources", "TerminalSurface",
                .product(name: "TerminalCore", package: "TerminalCore"),
            ] + combineDependencies,
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
        .testTarget(
            name: "ShellPanelsTests",
            dependencies: [
                "ShellPanels", "ShellInterfaces", "WorkspaceModel", "GtkInterop", "CGtk", "CGtkSourceFlags", "CGtkSupport",
                "GtkTestSupport", "WorkspaceFakes", "TestScratch",
                .product(name: "TerminalCore", package: "TerminalCore"),
            ] + combineDependencies,
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
        // Files as pane content: the document, the GtkSourceView editor, its
        // find and replace bar, and saving.
        .target(
            name: "ShellEditor",
            dependencies: [
                "ShellInterfaces", "WorkspaceModel", "GtkInterop", "CGtk", "CGtkSourceFlags", "CGtkSupport",
                "TerminalResources", "FileIconsGtk",
                .product(name: "TerminalCore", package: "TerminalCore"),
            ] + combineDependencies,
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
        .testTarget(
            name: "ShellEditorTests",
            dependencies: [
                "ShellEditor", "ShellInterfaces", "WorkspaceModel", "CGtk", "CGtkSourceFlags", "GtkTestSupport",
                "TestScratch",
                .product(name: "TerminalCore", package: "TerminalCore"),
            ] + combineDependencies,
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
        // The side-by-side diff: two aligned source views over one comparison.
        .target(
            name: "ShellDiff",
            dependencies: [
                "ShellInterfaces", "WorkspaceModel", "GtkInterop", "CGtk", "CGtkSourceFlags",
                "TerminalResources",
                .product(name: "TerminalCore", package: "TerminalCore"),
            ] + combineDependencies,
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
        .testTarget(
            name: "ShellDiffTests",
            dependencies: [
                "ShellDiff", "WorkspaceModel", "GtkInterop", "CGtk", "CGtkSourceFlags", "GtkTestSupport", "TestScratch",
                .product(name: "TerminalCore", package: "TerminalCore"),
            ] + combineDependencies,
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
        // The browser pane: a WebKitGTK web view with its address bar,
        // behind the model's `PaneSurface`.
        .target(
            name: "ShellBrowser",
            dependencies: [
                "ShellInterfaces", "WorkspaceModel", "GtkInterop", "CGtk", "CGtkSourceFlags", "CWebKitFlags",
                "TerminalResources",
                .product(name: "TerminalCore", package: "TerminalCore"),
            ] + combineDependencies,
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
        .testTarget(
            name: "ShellBrowserTests",
            dependencies: [
                "ShellBrowser", "WorkspaceModel", "CGtk", "CGtkSourceFlags",
                "CWebKitFlags", "TestScratch",
                .product(name: "TerminalCore", package: "TerminalCore"),
            ] + combineDependencies,
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
        // The command palette: commands, files and sessions, fuzzy-ranked.
        .target(
            name: "ShellPalette",
            dependencies: [
                "WorkspaceModel", "GtkInterop", "CGtk", "CGtkSourceFlags", "CGtkSupport",
                "TerminalResources", "FileIconsGtk",
                .product(name: "TerminalCore", package: "TerminalCore"),
            ] + combineDependencies,
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
        .testTarget(
            name: "ShellPaletteTests",
            dependencies: [
                "ShellPalette", "WorkspaceModel", "GtkInterop", "CGtk", "CGtkSourceFlags", "CGtkSupport",
                "FileIconsGtk", "GtkTestSupport", "WorkspaceFakes", "TestScratch",
                .product(name: "TerminalCore", package: "TerminalCore"),
            ] + combineDependencies,
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
        // The Files panel: the directory tree with git badges, and its file actions.
        .target(
            name: "PanelFiles",
            dependencies: [
                "ShellPanels", "ShellInterfaces", "WorkspaceModel", "GtkInterop", "CGtk", "CGtkSourceFlags", "CGtkSupport",
                "TerminalResources", "FileIconsGtk", "TerminalSurface",
                .product(name: "TerminalCore", package: "TerminalCore"),
            ] + combineDependencies,
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
        .testTarget(
            name: "PanelFilesTests",
            dependencies: [
                "PanelFiles", "ShellPanels", "ShellInterfaces", "WorkspaceModel", "GtkInterop", "CGtk", "CGtkSourceFlags", "CGtkSupport",
                "FileIconsGtk", "GtkTestSupport", "WorkspaceFakes", "TestScratch",
                .product(name: "TerminalCore", package: "TerminalCore"),
            ] + combineDependencies,
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
        // The Git panel: branch, tracking, the commit box, staged and changed
        // files, recent commits.
        .target(
            name: "PanelGit",
            dependencies: [
                "ShellPanels", "WorkspaceModel", "GtkInterop", "CGtk", "CGtkSourceFlags", "CGtkSupport",
                "TerminalResources", "FileIconsGtk", "TerminalSurface",
                .product(name: "TerminalCore", package: "TerminalCore"),
            ] + combineDependencies,
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
        .testTarget(
            name: "PanelGitTests",
            dependencies: [
                "PanelGit", "ShellPanels", "ShellInterfaces", "WorkspaceModel", "GtkInterop", "CGtk", "CGtkSourceFlags", "CGtkSupport",
                "FileIconsGtk", "GtkTestSupport", "WorkspaceFakes", "TestScratch",
                .product(name: "TerminalCore", package: "TerminalCore"),
            ] + combineDependencies,
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
        // The Compare panel: a target to compare against, filters, and the
        // changed files.
        .target(
            name: "PanelCompare",
            dependencies: [
                "ShellPanels", "ShellInterfaces", "WorkspaceModel", "GtkInterop", "CGtk", "CGtkSourceFlags", "CGtkSupport",
                "TerminalResources",
                .product(name: "TerminalCore", package: "TerminalCore"),
            ] + combineDependencies,
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
        .testTarget(
            name: "PanelCompareTests",
            dependencies: [
                "PanelCompare", "ShellPanels", "WorkspaceModel", "GtkInterop", "CGtk", "CGtkSourceFlags", "CGtkSupport",
                "GtkTestSupport", "TestScratch",
                .product(name: "TerminalCore", package: "TerminalCore"),
            ] + combineDependencies,
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
        // The Info panel: where the focused pane is, the processes under its
        // shell and the ports they listen on.
        .target(
            name: "PanelInfo",
            dependencies: [
                "ShellPanels", "ShellInterfaces", "WorkspaceModel", "GtkInterop", "CGtk", "CGtkSourceFlags", "CGtkSupport",
                "TerminalResources", "HeldProcesses",
                .product(name: "TerminalCore", package: "TerminalCore"),
            ] + combineDependencies,
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
        .testTarget(
            name: "PanelInfoTests",
            dependencies: [
                "PanelInfo", "ShellPanels", "WorkspaceModel", "GtkInterop", "CGtk", "CGtkSourceFlags", "GtkTestSupport",
                "TestScratch",
                .product(name: "TerminalCore", package: "TerminalCore"),
            ] + combineDependencies,
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
        // The repository toolbar under the active tab: branch, line counts and
        // the branch switcher.
        .target(
            name: "ShellToolbar",
            dependencies: [
                "ShellInterfaces", "WorkspaceModel", "GtkInterop", "CGtk", "CGtkSourceFlags", "CGtkSupport",
                "TerminalResources",
                .product(name: "TerminalCore", package: "TerminalCore"),
            ] + combineDependencies,
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
        .testTarget(
            name: "ShellToolbarTests",
            dependencies: [
                "ShellToolbar", "WorkspaceModel", "GtkInterop", "CGtk", "CGtkSourceFlags", "CGtkSupport", "GtkTestSupport",
                "TestScratch",
                .product(name: "TerminalCore", package: "TerminalCore"),
            ] + combineDependencies,
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
        // Coding agents running in panes: what each is doing, which needs
        // attention, resuming them after a relaunch, and installing their
        // integrations. No toolkit in it; the views show what it publishes.
        .target(
            name: "AgentModel",
            dependencies: [
                "WorkspaceModel",
                "TerminalResources",
                .product(name: "TerminalCore", package: "TerminalCore"),
            ] + combineDependencies,
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
        .testTarget(
            name: "AgentModelTests",
            dependencies: [
                "AgentModel", "WorkspaceModel", "WorkspaceFakes", "TestScratch",
                .product(name: "TerminalCore", package: "TerminalCore"),
                .product(name: "TerminalCoreFixtures", package: "TerminalCore"),
            ] + combineDependencies,
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
        // The automation socket and its router: what the `terminal` command
        // and agents ask of a running app. No toolkit in it.
        .target(
            name: "AutomationService",
            dependencies: [
                "WorkspaceModel", "AgentModel",
                "TerminalResources", "TerminalSurface",
                .product(name: "TerminalCore", package: "TerminalCore"),
            ] + combineDependencies,
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
        .testTarget(
            name: "AutomationServiceTests",
            dependencies: [
                "AutomationService", "WorkspaceModel", "AgentModel",
                // `GtkTestDisplay`'s private-display rule, for the opt-in app run.
                "GtkTestSupport",
                // The command's requests, built as it sends them.
                "terminal-cli",
                .product(name: "TerminalCore", package: "TerminalCore"),
                // The protocol cases both frontends replay (ContractReplayTests).
                .product(name: "TerminalCoreFixtures", package: "TerminalCore"),
            ] + combineDependencies,
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
        // The `terminal` command: opens projects in the running app and
        // drives panes and agents over the automation socket.
        .executableTarget(
            name: "terminal-cli",
            dependencies: [
                // AgentModel: `+agent skill` goes through its installer,
                // which never deletes a tree.
                "AutomationService", "WorkspaceModel", "AgentModel",
                "TerminalResources",
                .product(name: "TerminalCore", package: "TerminalCore"),
            ] + combineDependencies,
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
        // The app itself, as a library: the composition root — the
        // application, the shell, its windows and commands — that both the
        // app's executable and its checks run (`AppHost`). A library rather
        // than the executable's own sources so the checks can link it without
        // being linked into the app.
        .target(
            name: "TerminalApp",
            dependencies: [
                "TerminalPane", "PaneGlyphs", "GLibMainQueue", "GtkInterop", "CGtk",
                "CGtkSupport",
                // The shell's pieces, which the app joins.
                "WorkspaceModel", "ShellInterfaces", "ShellLayout", "ShellSessions", "ShellSidebar",
                "ShellSettings",
                // The review features, the palette and automation.
                "ShellPanels", "PanelFiles", "PanelGit", "PanelCompare", "PanelInfo", "ShellToolbar", "ShellEditor", "ShellDiff",
                "ShellPalette", "AutomationService", "AgentModel", "CGtkSourceFlags",
                "TerminalResources", "ShellBrowser", "CWebKitFlags",
                "ProcessReplacement",
                .product(name: "TerminalCore", package: "TerminalCore"),
            ] + combineDependencies,
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
        // The app: its options, then the host. No check is in it.
        .executableTarget(
            name: "terminal-linux",
            dependencies: ["TerminalApp", "TerminalResources", "WorkspaceModel"],
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
        // The app's end-to-end check — `--shell-check`, the whole app driven
        // with real input on a nested X server — over the same host as the
        // app, in a program that is never installed.
        .executableTarget(
            name: "terminal-linux-check",
            dependencies: [
                "TerminalApp", "CheckSupport",
                "TerminalPane", "PaneGlyphs", "GtkInterop", "CGtk", "SurfacePointer",
                "WorkspaceModel", "ShellInterfaces", "ShellLayout", "ShellSessions", "ShellSettings",
                "ShellPanels", "PanelFiles", "PanelGit", "PanelCompare", "PanelInfo", "ShellToolbar", "ShellEditor", "ShellDiff",
                "AutomationService", "AgentModel", "CGtkSourceFlags",
                "TerminalResources", "FileIconsGtk", "ShellBrowser", "CWebKitFlags",
                .product(name: "TerminalCore", package: "TerminalCore"),
            ] + combineDependencies,
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
        // The host's parts that need no window: the app's command line, and
        // the desktop entry it writes into a data directory of the test's.
        // One test asks GTK's icon theme for the app's icon, on a display.
        .testTarget(
            name: "TerminalAppTests",
            dependencies: ["TerminalApp", "WorkspaceModel", "GtkInterop", "CGtk", "GtkTestSupport", "TestScratch"],
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
        // Every piece's text against the two catalogs: each key has an
        // entry, and each plural reads right. Needs every piece, so it is a
        // target of its own.
        .testTarget(
            name: "LocalizationTests",
            dependencies: [
                "TerminalApp", "TerminalResources", "PaneClipboardGtk", "ShellSessions", "ShellSidebar",
                "ShellSettings", "ShellPanels", "PanelFiles", "PanelGit", "PanelCompare", "PanelInfo", "ShellToolbar", "ShellEditor",
                "ShellDiff", "ShellPalette", "WorkspaceModel", "AgentModel", "ShellInterfaces", "ShellLayout",
                "ShellBrowser", "TestScratch",
                .product(name: "TerminalCore", package: "TerminalCore"),
            ] + combineDependencies,
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
        // This file against the sources' `import` lines: each target
        // declares what it imports and nothing else, and pieces meet only at
        // the composition points above. Reads text; depends on nothing.
        .testTarget(name: "ManifestTests"),
    ],
    swiftLanguageModes: [.v5]
)
