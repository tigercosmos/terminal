//
//  AppResources.swift
//  TerminalLinux
//

import Foundation

/// Where the app's files are: the String Catalogs, the bundled fonts, the
/// icon set the desktop entry installs, the agent integrations and the
/// automation skill.
///
/// None of them is a SwiftPM resource. The macOS target's files are the
/// single source — `terminal/Localizable.xcstrings`, `terminal/Fonts`,
/// `terminal/AgentIntegrations`, … — and a resource must sit inside its
/// target's directory, so it could only be reached through a symlink, which
/// the two build systems SwiftPM 6.2 and later run on Linux treat
/// differently: the native one (Swift 6.2's default, what CI builds with)
/// copies the symlink itself into `<target>.resources`, pointing back into
/// the checkout, while swift-build (6.4's default) copies the file into
/// `<target>.bundle`. Neither survives being installed the same way, and the
/// native build's `Bundle.module` stops the process when its bundle is not
/// where it was built. So the files are read where they are in a checkout,
/// and `make install` copies them into a layout of its own.
///
/// Search order, first match wins, from the running binary's real path
/// (`/proc/self/exe`, through any symlink — `~/.local/bin/terminal` is one):
///
/// 1. **Installed** (`make install`): the binary is `<prefix>/lib/terminal/<name>`
///    and `<prefix>/share/terminal` holds `Localizable.xcstrings`. Everything
///    is under that directory: both catalogs, `Fonts/`, `AppIcon/`,
///    `MaterialFileIcons/`, `AgentIntegrations/` and `Skills/`.
/// 2. **Checkout** (`make run`, `swift run`, `swift test`): the binary is a
///    build product of the checkout, below `<root>/TerminalLinux/.build/` —
///    SwiftPM's default build directory, the only one this looks in (a
///    `--scratch-path` elsewhere finds neither layout) — and `<root>` holds
///    both `terminal/Localizable.xcstrings` and `TerminalLinux/Package.swift`.
///    `<root>` is what precedes the path's first `.build`, never a directory
///    inside one, so nothing planted in the build tree poses as the checkout;
///    and nothing is searched for above it. The macOS files are read in place
///    under `terminal/`, the Linux catalog from `TerminalLinux/Resources/`.
///    Found from the binary rather than from a compile-time `#filePath`, so a
///    checkout that has moved still finds itself.
/// 3. **Neither** — a binary copied somewhere by hand: `current` is nil and
///    each caller falls back as it documents (English text, the system's
///    fonts, the stock terminal icon, no agent files).
///
/// Either layout is taken only when no one else could have put its files
/// there (`ResourceDirectoryTrust`): its agent integrations and skill end up
/// in the user's agent configuration. One that fails that is neither. And
/// each file or directory an accessor hands out is held to the same rule
/// when it is asked for, with everything in it and each directory between
/// it and the layout's: a resource that is a symlink, has one in it, or has
/// a file someone else owns or could write is not handed out at all.
///
/// A layout that is found may still lack one file or directory — or have
/// one that fails that — and the accessor is then nil rather than a path to
/// nothing, or to someone else's files.
public nonisolated struct AppResources: Equatable, Sendable {
    public enum Layout: String, Sendable {
        case installed, checkout
    }

    public let layout: Layout
    /// Where the macOS target's resources are: `<checkout>/terminal`, or
    /// `<prefix>/share/terminal` installed.
    public let sharedDirectory: URL
    /// Where the Linux-only ones are: `<checkout>/TerminalLinux/Resources`,
    /// or the same `<prefix>/share/terminal` installed.
    public let linuxDirectory: URL

    /// The table names of the two catalogs, which are also their file names.
    /// The Linux one holds only the keys the macOS one lacks.
    public static let sharedTable = "Localizable"
    public static let linuxTable = "LocalizableLinux"

    /// The resources the running binary finds, resolved once: the files do
    /// not move while it runs.
    public static let current: AppResources? = AppResources(executable: runningExecutable())

    /// Whose files the accessors hand out.
    let trust: ResourceDirectoryTrust

    public init(layout: Layout, sharedDirectory: URL, linuxDirectory: URL) {
        self.init(layout: layout, sharedDirectory: sharedDirectory, linuxDirectory: linuxDirectory, trust: .current)
    }

    init(layout: Layout, sharedDirectory: URL, linuxDirectory: URL, trust: ResourceDirectoryTrust) {
        self.layout = layout
        self.sharedDirectory = sharedDirectory
        self.linuxDirectory = linuxDirectory
        self.trust = trust
    }

    /// The resources an executable at `executable` (its real path) would
    /// find, by the search order above; nil when neither layout is there, or
    /// the one there is not trusted.
    public init?(executable: URL, fileManager: FileManager = .default) {
        self.init(executable: executable, fileManager: fileManager, trust: .current)
    }

    init?(executable: URL, fileManager: FileManager = .default, trust: ResourceDirectoryTrust) {
        let binary = executable.standardizedFileURL
        let directory = binary.deletingLastPathComponent()
        if directory.lastPathComponent == "terminal",
           directory.deletingLastPathComponent().lastPathComponent == "lib" {
            let prefix = directory.deletingLastPathComponent().deletingLastPathComponent()
            let installed = prefix.appendingPathComponent("share/terminal", isDirectory: true)
            if fileManager.fileExists(atPath: installed.appendingPathComponent("\(Self.sharedTable).xcstrings").path) {
                let holders = [prefix, prefix.appendingPathComponent("share"), installed,
                               prefix.appendingPathComponent("lib"), directory]
                guard trust.trusts(holders: holders.map(\.path)) else { return nil }
                self.init(layout: .installed, sharedDirectory: installed, linuxDirectory: installed, trust: trust)
                return
            }
        }
        guard let root = Self.checkoutRoot(of: binary) else { return nil }
        let shared = root.appendingPathComponent("terminal", isDirectory: true)
        let package = root.appendingPathComponent("TerminalLinux", isDirectory: true)
        let linux = package.appendingPathComponent("Resources", isDirectory: true)
        guard fileManager.fileExists(atPath: shared.appendingPathComponent("\(Self.sharedTable).xcstrings").path),
              fileManager.fileExists(atPath: package.appendingPathComponent("Package.swift").path)
        else { return nil }
        // The root, what is read from below it, and every directory from the
        // package down to the binary's.
        var holders = [root, shared, package]
        if Self.directory(linux) != nil { holders.append(linux) }
        var between = package
        for component in directory.pathComponents.dropFirst(package.pathComponents.count) {
            between.appendPathComponent(component, isDirectory: true)
            holders.append(between)
        }
        guard trust.trusts(holders: holders.map(\.path)) else { return nil }
        self.init(layout: .checkout, sharedDirectory: shared, linuxDirectory: linux, trust: trust)
    }

    /// The checkout a binary at `binary` (standardized) would be a build
    /// product of: what precedes the path's first `.build` component, when
    /// that component is `TerminalLinux/.build` and the binary is below it.
    static func checkoutRoot(of binary: URL) -> URL? {
        let components = binary.pathComponents
        guard let build = components.firstIndex(of: ".build"), build >= 2, build < components.count - 1,
              components[build - 1] == "TerminalLinux"
        else { return nil }
        return URL(fileURLWithPath: NSString.path(withComponents: Array(components[..<(build - 1)])), isDirectory: true)
    }

    // MARK: - What is where

    /// The catalogs the app's text is looked up in, the macOS one first.
    /// Only those that exist.
    public var stringCatalogs: [URL] {
        [
            (sharedDirectory, "\(Self.sharedTable).xcstrings"),
            (linuxDirectory, "\(Self.linuxTable).xcstrings"),
        ].compactMap { trusted($1, in: $0, isDirectory: false) }
    }

    /// The bundled `.ttf` faces and their licences.
    public var fontsDirectory: URL? {
        trusted("Fonts", in: sharedDirectory, isDirectory: true)
    }

    /// The app icon as square PNGs named `icon_<n>x<n>.png`, one per size:
    /// the macOS asset catalog's icon set, or the copy `make install` made of
    /// its single-scale images.
    public var iconSetDirectory: URL? {
        trusted(layout == .installed ? "AppIcon" : "Assets.xcassets/AppIcon.appiconset", in: sharedDirectory, isDirectory: true)
    }

    /// The Material file icons, `material-file-icon-<name>.svg` and the
    /// theme's licence: the macOS target's own directory in a checkout, the
    /// copy `make install` made of it installed. Same name in both.
    public var fileIconsDirectory: URL? {
        trusted("MaterialFileIcons", in: sharedDirectory, isDirectory: true)
    }

    /// The agent integration files, one directory per agent (`claude/`,
    /// `codex/`, `pi/`, …), as the macOS app bundles them.
    public var agentIntegrationsDirectory: URL? {
        trusted("AgentIntegrations", in: sharedDirectory, isDirectory: true)
    }

    /// The automation skill `terminal +agent skill` installs; its
    /// `agents/openai.yaml` is beside it, and the whole directory is what is
    /// installed, so the whole directory is what is checked.
    public var skillFile: URL? {
        guard let skill = trusted("Skills/terminal-automation", in: sharedDirectory, isDirectory: true) else { return nil }
        let file = skill.appendingPathComponent("SKILL.md")
        return Self.isFile(file) ? file : nil
    }

    /// A bundle over `sharedDirectory`, for TerminalCore's functions that
    /// take one (`KeroAutomationSkill`, `KeroAgentIntegrations`,
    /// `KeroCodexPlugin`): each looks for `Skills/…` and
    /// `AgentIntegrations/…` below it, as below the macOS app's
    /// `Contents/Resources`. Their default, `Bundle.main`, is the binary's
    /// own directory on Linux, which holds none of them. Nil when either of
    /// those, where there, is not to be handed out.
    public var bundle: Bundle? {
        for name in ["Skills", "AgentIntegrations"] {
            let directory = sharedDirectory.appendingPathComponent(name, isDirectory: true)
            var status = stat()
            guard lstat(directory.path, &status) == 0 || errno != ENOENT else { continue }
            guard trusted(name, in: sharedDirectory, isDirectory: true) != nil else { return nil }
        }
        return Bundle(url: sharedDirectory)
    }

    /// `relative` below `holder` — one of the layout's directories — when it
    /// is there as a file or a directory (`isDirectory`) and may be handed
    /// out: each directory between `holder` and it a trusted holder, and
    /// itself a trusted resource, everything in it included.
    private func trusted(_ relative: String, in holder: URL, isDirectory: Bool) -> URL? {
        let url = holder.appendingPathComponent(relative, isDirectory: isDirectory)
        guard isDirectory ? Self.directory(url) != nil : Self.isFile(url) else { return nil }
        var between = holder
        for component in relative.split(separator: "/").dropLast() {
            between.appendPathComponent(String(component), isDirectory: true)
            guard let status = ResourceDirectoryTrust.lstatus(between.path), trust.isTrustedHolder(status) else { return nil }
        }
        return trust.trustsResource(at: url.path) ? url : nil
    }

    // MARK: - The running binary's

    public static var agentIntegrationsDirectory: URL? { current?.agentIntegrationsDirectory }
    public static var skillFile: URL? { current?.skillFile }
    public static var fontsDirectory: URL? { current?.fontsDirectory }
    public static var iconSetDirectory: URL? { current?.iconSetDirectory }
    public static var fileIconsDirectory: URL? { current?.fileIconsDirectory }
    public static var bundle: Bundle? { current?.bundle }

    /// This process's binary through any symlink: `/proc/self/exe`, which
    /// is also what Foundation's `Bundle.main` resolves.
    public static func runningExecutable() -> URL {
        if let path = try? FileManager.default.destinationOfSymbolicLink(atPath: "/proc/self/exe") {
            return URL(fileURLWithPath: path)
        }
        return URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
    }

    private static func isFile(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && !isDirectory.boolValue
    }

    private static func directory(_ url: URL) -> URL? {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue
            ? url : nil
    }
}
