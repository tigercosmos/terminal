//
//  AppResourcesTests.swift
//  TerminalLinux
//

import Foundation
import TestScratch
import Testing
@testable import TerminalResources

/// `AppResources`' search order, one test per layout, against directory
/// trees built in a scratch directory.
struct AppResourcesTests {
    @Test func installedLayout() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let share = "prefix/share/terminal"
        try scratch.file("prefix/lib/terminal/terminal-linux")
        try scratch.file("\(share)/Localizable.xcstrings", catalog: [:])
        try scratch.file("\(share)/LocalizableLinux.xcstrings", catalog: [:])
        try scratch.file("\(share)/Fonts/JetBrainsMono-Regular.ttf")
        try scratch.file("\(share)/AppIcon/icon_16x16.png")
        try scratch.file("\(share)/MaterialFileIcons/material-file-icon-file.svg")
        try scratch.file("\(share)/AgentIntegrations/claude/terminal-agent-state.claude.json")
        try scratch.file("\(share)/Skills/terminal-automation/SKILL.md")

        let found = try #require(AppResources(executable: scratch.url("prefix/lib/terminal/terminal-linux")))
        let directory = scratch.url(share).path
        #expect(found.layout == .installed)
        #expect(found.stringCatalogs.map(\.path) == ["\(directory)/Localizable.xcstrings", "\(directory)/LocalizableLinux.xcstrings"])
        #expect(found.fontsDirectory?.path == "\(directory)/Fonts")
        #expect(found.iconSetDirectory?.path == "\(directory)/AppIcon")
        #expect(found.fileIconsDirectory?.path == "\(directory)/MaterialFileIcons")
        #expect(found.agentIntegrationsDirectory?.path == "\(directory)/AgentIntegrations")
        #expect(found.skillFile?.path == "\(directory)/Skills/terminal-automation/SKILL.md")
        #expect(found.bundle?.url(forResource: "SKILL", withExtension: "md", subdirectory: "Skills/terminal-automation") != nil)
        // The `terminal` command sits beside the app and finds the same.
        #expect(AppResources(executable: scratch.url("prefix/lib/terminal/terminal-cli")) == found)
    }

    @Test func checkoutLayoutFromEitherBuildSystem() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        try scratch.file("repo/terminal/Localizable.xcstrings", catalog: [:])
        try scratch.file("repo/terminal/Fonts/JetBrainsMono-Regular.ttf")
        try scratch.file("repo/terminal/Assets.xcassets/AppIcon.appiconset/icon_16x16.png")
        try scratch.file("repo/terminal/MaterialFileIcons/material-file-icon-file.svg")
        try scratch.file("repo/terminal/AgentIntegrations/pi/terminal-agent-state.pi.txt")
        try scratch.file("repo/terminal/Skills/terminal-automation/SKILL.md")
        try scratch.file("repo/TerminalLinux/Package.swift")
        try scratch.file("repo/TerminalLinux/Resources/LocalizableLinux.xcstrings", catalog: [:])

        // swift-build's products, then the native build system's; the app,
        // and its checks, a program of their own beside it that finds the
        // checkout by the same rule.
        for binary in [
            "repo/TerminalLinux/.build/out/Products/Debug-linux-x86_64/terminal-linux",
            "repo/TerminalLinux/.build/x86_64-unknown-linux-gnu/release/terminal-linux",
            "repo/TerminalLinux/.build/out/Products/Debug-linux-x86_64/terminal-linux-check",
            "repo/TerminalLinux/.build/x86_64-unknown-linux-gnu/debug/terminal-linux-check",
        ] {
            try scratch.file(binary)
            let found = try #require(AppResources(executable: scratch.url(binary)), "\(binary)")
            let repository = scratch.url("repo").path
            #expect(found.layout == .checkout)
            #expect(found.stringCatalogs.map(\.path) == [
                "\(repository)/terminal/Localizable.xcstrings",
                "\(repository)/TerminalLinux/Resources/LocalizableLinux.xcstrings",
            ])
            #expect(found.fontsDirectory?.path == "\(repository)/terminal/Fonts")
            #expect(found.iconSetDirectory?.path == "\(repository)/terminal/Assets.xcassets/AppIcon.appiconset")
            #expect(found.fileIconsDirectory?.path == "\(repository)/terminal/MaterialFileIcons")
            #expect(found.agentIntegrationsDirectory?.path == "\(repository)/terminal/AgentIntegrations")
            #expect(found.skillFile?.path == "\(repository)/terminal/Skills/terminal-automation/SKILL.md")
        }
    }

    /// A layout that is there but lacks a part answers nil for that part,
    /// never a path to nothing.
    @Test func missingPartsAreNil() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        try scratch.file("prefix/lib/terminal/terminal-linux")
        try scratch.file("prefix/share/terminal/Localizable.xcstrings", catalog: [:])
        let found = try #require(AppResources(executable: scratch.url("prefix/lib/terminal/terminal-linux")))
        #expect(found.stringCatalogs.map(\.lastPathComponent) == ["Localizable.xcstrings"])
        #expect(found.fontsDirectory == nil)
        #expect(found.iconSetDirectory == nil)
        #expect(found.fileIconsDirectory == nil)
        #expect(found.agentIntegrationsDirectory == nil)
        #expect(found.skillFile == nil)
    }

    /// A binary copied somewhere by hand finds nothing — not an installed
    /// layout without its data, not a directory that only looks like a
    /// checkout.
    @Test func neitherLayout() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        try scratch.file("loose/bin/terminal-linux")
        try scratch.file("prefix/lib/terminal/terminal-linux")
        try scratch.file("half/terminal/Localizable.xcstrings", catalog: [:])
        try scratch.file("half/bin/terminal-linux")
        #expect(AppResources(executable: scratch.url("loose/bin/terminal-linux")) == nil)
        #expect(AppResources(executable: scratch.url("prefix/lib/terminal/terminal-linux")) == nil)
        #expect(AppResources(executable: scratch.url("half/bin/terminal-linux")) == nil)
    }

    /// The checkout is the one the binary is a build product of: a pair of
    /// marker files planted inside the build tree is not it, and a binary
    /// beside a checkout rather than below its `TerminalLinux/.build` finds
    /// none.
    @Test func aCheckoutPlantedInTheBuildTreeIsNotTheCheckout() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        try scratch.file("repo/terminal/Localizable.xcstrings", catalog: [:])
        try scratch.file("repo/TerminalLinux/Package.swift")
        for build in ["repo/TerminalLinux/.build", "repo/TerminalLinux/.build/debug"] {
            try scratch.file("\(build)/terminal/Localizable.xcstrings", catalog: [:])
            try scratch.file("\(build)/terminal/Skills/terminal-automation/SKILL.md")
            try scratch.file("\(build)/TerminalLinux/Package.swift")
        }
        try scratch.file("repo/TerminalLinux/.build/debug/terminal-linux")
        try scratch.file("repo/bin/terminal-linux")

        let found = try #require(AppResources(executable: scratch.url("repo/TerminalLinux/.build/debug/terminal-linux")))
        #expect(found.sharedDirectory.path == scratch.url("repo/terminal").path)
        #expect(found.skillFile == nil)
        #expect(AppResources(executable: scratch.url("repo/bin/terminal-linux")) == nil)
        #expect(AppResources.checkoutRoot(of: scratch.url("repo/TerminalLinux/.build")) == nil)
    }

    /// A loose binary finds no checkout above it: the scan no longer climbs,
    /// so marker files someone left in a shared directory are not read.
    @Test func aBinaryOutsideABuildDirectoryFindsNoCheckoutAboveIt() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        try scratch.file("terminal/Localizable.xcstrings", catalog: [:])
        try scratch.file("TerminalLinux/Package.swift")
        try scratch.file("victim-build/bin/terminal-linux")
        #expect(AppResources(executable: scratch.url("victim-build/bin/terminal-linux")) == nil)
    }

    /// A checkout or an installed `share/terminal` someone else could write
    /// to is neither layout: not the root, nor what is read below it, nor a
    /// directory between it and the binary, nor — but for the sticky bit — a
    /// directory above it.
    @Test func aLayoutOthersCanWriteToIsRefused() throws {
        let binary = "repo/TerminalLinux/.build/debug/terminal-linux"
        func checkout() throws -> Scratch {
            let scratch = try Scratch()
            try scratch.file("shared/repo/terminal/Localizable.xcstrings", catalog: [:])
            try scratch.file("shared/repo/TerminalLinux/Package.swift")
            try scratch.file("shared/repo/TerminalLinux/Resources/LocalizableLinux.xcstrings", catalog: [:])
            try scratch.file("shared/\(binary)")
            return scratch
        }
        let trusted = try checkout()
        #expect(AppResources(executable: trusted.url("shared/\(binary)"))?.layout == .checkout)
        // `/tmp`'s mode, above the root: others may not rename what is ours.
        #expect(chmod(trusted.url("shared").path, 0o1777) == 0)
        #expect(AppResources(executable: trusted.url("shared/\(binary)"))?.layout == .checkout)
        chmod(trusted.url("shared").path, 0o755)

        for (directory, mode) in [
            ("shared", 0o777), ("shared/repo", 0o1777), ("shared/repo/terminal", 0o757),
            ("shared/repo/TerminalLinux/Resources", 0o777), ("shared/repo/TerminalLinux/.build", 0o757),
            ("shared/repo/TerminalLinux/.build/debug", 0o1777),
        ] as [(String, mode_t)] {
            let scratch = try checkout()
            #expect(chmod(scratch.url(directory).path, mode) == 0)
            #expect(AppResources(executable: scratch.url("shared/\(binary)")) == nil, "\(directory) \(String(mode, radix: 8))")
            // Not left writable by anyone, in a directory left behind.
            chmod(scratch.url(directory).path, 0o755)
        }

        for directory in ["prefix", "prefix/share", "prefix/share/terminal", "prefix/lib/terminal"] {
            let scratch = try Scratch()
            try scratch.file("prefix/lib/terminal/terminal-linux")
            try scratch.file("prefix/share/terminal/Localizable.xcstrings", catalog: [:])
            #expect(AppResources(executable: scratch.url("prefix/lib/terminal/terminal-linux"))?.layout == .installed)
            #expect(chmod(scratch.url(directory).path, 0o777) == 0)
            #expect(AppResources(executable: scratch.url("prefix/lib/terminal/terminal-linux")) == nil, "\(directory)")
            chmod(scratch.url(directory).path, 0o755)
        }

        // A symlinked directory is not a real one, even to the same place.
        let linked = try checkout()
        #expect(rename(linked.url("shared/repo/terminal").path, linked.url("shared/repo/real-terminal").path) == 0)
        #expect(symlink(linked.url("shared/repo/real-terminal").path, linked.url("shared/repo/terminal").path) == 0)
        #expect(AppResources(executable: linked.url("shared/\(binary)")) == nil)
    }

    /// Inside a layout that is trusted, each resource is checked as it is
    /// asked for, with everything in it: a symlinked skill directory, an
    /// agent file anyone may write, a catalog others may write, a symlink
    /// among the fonts, an icon set anyone may write in — none is handed
    /// out, and what is left still is.
    @Test func aResourceSomeoneElseCouldChangeIsNotHandedOut() throws {
        let scratch = try Scratch()
        let share = "prefix/share/terminal"
        try scratch.file("prefix/lib/terminal/terminal-linux")
        try scratch.file("\(share)/Localizable.xcstrings", catalog: [:])
        try scratch.file("\(share)/LocalizableLinux.xcstrings", catalog: [:])
        try scratch.file("\(share)/Fonts/JetBrainsMono-Regular.ttf")
        try scratch.file("\(share)/AppIcon/icon_16x16.png")
        try scratch.file("\(share)/MaterialFileIcons/material-file-icon-file.svg")
        try scratch.file("\(share)/AgentIntegrations/claude/terminal-agent-state.claude.json")
        try scratch.file("\(share)/Skills/terminal-automation/SKILL.md")
        try scratch.file("elsewhere/terminal-automation/SKILL.md")
        let binary = scratch.url("prefix/lib/terminal/terminal-linux")
        let trusted = try #require(AppResources(executable: binary))
        #expect(trusted.skillFile != nil && trusted.bundle != nil && trusted.agentIntegrationsDirectory != nil)

        let agentFile = scratch.url("\(share)/AgentIntegrations/claude/terminal-agent-state.claude.json").path
        let linuxCatalog = scratch.url("\(share)/LocalizableLinux.xcstrings").path
        let iconSet = scratch.url("\(share)/AppIcon").path
        #expect(rename(scratch.url("\(share)/Skills/terminal-automation").path, scratch.url("\(share)/Skills/aside").path) == 0)
        #expect(symlink(scratch.url("elsewhere/terminal-automation").path, scratch.url("\(share)/Skills/terminal-automation").path) == 0)
        #expect(chmod(agentFile, 0o666) == 0)
        #expect(chmod(linuxCatalog, 0o646) == 0)
        #expect(symlink(scratch.url("\(share)/Fonts/JetBrainsMono-Regular.ttf").path, scratch.url("\(share)/Fonts/linked.ttf").path) == 0)
        #expect(chmod(iconSet, 0o777) == 0)
        // Not left writable by anyone, in a directory left behind.
        defer {
            chmod(agentFile, 0o644)
            chmod(linuxCatalog, 0o644)
            chmod(iconSet, 0o755)
        }

        let found = try #require(AppResources(executable: binary))
        #expect(found.skillFile == nil)
        #expect(found.bundle == nil)
        #expect(found.agentIntegrationsDirectory == nil)
        #expect(found.stringCatalogs.map(\.lastPathComponent) == ["Localizable.xcstrings"])
        #expect(found.fontsDirectory == nil)
        #expect(found.iconSetDirectory == nil)
        #expect(found.fileIconsDirectory?.path == scratch.url("\(share)/MaterialFileIcons").path)
    }

    /// The rule for a file handed out, for owners a test cannot make: a
    /// regular file of this user's or root's, writable by no one else but
    /// the user's private group.
    @Test func whoseFilesAreTrusted() {
        let trust = ResourceDirectoryTrust(user: 1000, privateGroup: 1000)
        func file(_ owner: uid_t, _ group: gid_t, _ mode: mode_t) -> ResourceDirectoryTrust.Status {
            .init(isDirectory: false, isRegularFile: true, owner: owner, group: group, mode: mode)
        }
        #expect(trust.isTrustedFile(file(1000, 1000, 0o644)))
        #expect(trust.isTrustedFile(file(0, 0, 0o644)))
        #expect(trust.isTrustedFile(file(1000, 1000, 0o664)))
        #expect(!trust.isTrustedFile(file(1001, 1001, 0o644)))
        #expect(!trust.isTrustedFile(file(1000, 100, 0o664)))
        #expect(!trust.isTrustedFile(file(1000, 1000, 0o646)))
        // A symlink, or anything else that is not a regular file.
        #expect(!trust.isTrustedFile(.init(isDirectory: false, owner: 1000, group: 1000, mode: 0o644)))
        // A directory of trusted files with one foreign file in it.
        let statuses = ["/r": ResourceDirectoryTrust.Status(isDirectory: true, owner: 1000, group: 1000, mode: 0o755),
                        "/r/a": file(1000, 1000, 0o644), "/r/b": file(1001, 1001, 0o644)]
        #expect(trust.trustsResource(at: "/r", statusOf: { statuses[$0] }, entriesOf: { $0 == "/r" ? ["a"] : nil }))
        #expect(!trust.trustsResource(at: "/r", statusOf: { statuses[$0] }, entriesOf: { $0 == "/r" ? ["a", "b"] : nil }))
    }

    /// The rule itself, for owners a test cannot make: this user's or
    /// root's, writable by no one else but the user's private group.
    @Test func whoseDirectoriesAreTrusted() {
        let trust = ResourceDirectoryTrust(user: 1000, privateGroup: 1000)
        let noPrivateGroup = ResourceDirectoryTrust(user: 1000, privateGroup: nil)
        func directory(_ owner: uid_t, _ group: gid_t, _ mode: mode_t) -> ResourceDirectoryTrust.Status {
            .init(isDirectory: true, owner: owner, group: group, mode: mode)
        }
        #expect(trust.isTrustedHolder(directory(1000, 1000, 0o755)))
        #expect(trust.isTrustedHolder(directory(0, 0, 0o755)))
        #expect(trust.isTrustedHolder(directory(1000, 1000, 0o775)))
        #expect(!noPrivateGroup.isTrustedHolder(directory(1000, 1000, 0o775)))
        #expect(!trust.isTrustedHolder(directory(1000, 100, 0o775)))
        #expect(!trust.isTrustedHolder(directory(1001, 1001, 0o755)))
        #expect(!trust.isTrustedHolder(directory(1000, 1000, 0o757)))
        #expect(!trust.isTrustedHolder(directory(1000, 1000, 0o1777)))
        #expect(!trust.isTrustedHolder(.init(isDirectory: false, owner: 1000, group: 1000, mode: 0o755)))
        // Above the checkout: sticky, or writable by no one else; whoever
        // owns it — a CI runner's work directory is the runner's.
        #expect(trust.isTrustedAncestor(directory(0, 0, 0o1777)))
        #expect(trust.isTrustedAncestor(directory(1001, 1001, 0o755)))
        #expect(!trust.isTrustedAncestor(directory(0, 0, 0o777)))
        #expect(!trust.isTrustedAncestor(directory(1001, 100, 0o775)))
        // The whole path: one directory above that anyone may rename in
        // spoils it.
        let statuses = ["/": directory(0, 0, 0o755), "/home": directory(0, 0, 0o777),
                        "/home/repo": directory(1000, 1000, 0o755)]
        #expect(!trust.trusts(holders: ["/home/repo"], statusOf: { statuses[$0] }))
        #expect(trust.trusts(holders: ["/home/repo"], statusOf: { $0 == "/home" ? directory(1001, 1001, 0o755) : statuses[$0] }))
        #expect(!trust.trusts(holders: ["/home/repo"], statusOf: { $0 == "/home/repo" ? directory(1001, 1001, 0o755) : statuses[$0] }))
    }

    /// The test runner is a binary in this checkout's build directory, so it
    /// finds the repository's own files — the same ones `make run` reads.
    @Test func thisCheckout() throws {
        let found = try #require(AppResources.current)
        let repository = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().standardizedFileURL.path
        #expect(found.layout == .checkout)
        #expect(found.sharedDirectory.standardizedFileURL.path == "\(repository)/terminal")
        #expect(found.stringCatalogs.count == 2)
        #expect(try FileManager.default.contentsOfDirectory(atPath: #require(found.fontsDirectory).path)
            .contains("JetBrainsMono-Regular.ttf"))
        #expect(try FileManager.default.contentsOfDirectory(atPath: #require(found.iconSetDirectory).path)
            .contains("icon_256x256.png"))
        #expect(try FileManager.default.contentsOfDirectory(atPath: #require(found.fileIconsDirectory).path)
            .contains("material-file-icon-file.svg"))
        #expect(found.agentIntegrationsDirectory != nil)
        #expect(found.skillFile.map { FileManager.default.fileExists(atPath: $0.path) } == true)
    }
}

/// A directory tree of the test's own, left behind in the temporary
/// directory, which the system clears: nothing in the tests removes a tree,
/// or even the files of one in turn.
struct Scratch {
    let root: URL

    /// `root` beside a `ScratchDirectory`'s marker, so the tree is only
    /// what the test makes.
    init() throws {
        root = ScratchDirectory.make(prefix: "terminal-resources-tests").appendingPathComponent("root", isDirectory: true)
        try makeDirectory(root)
    }

    func url(_ relative: String) -> URL {
        root.appendingPathComponent(relative)
    }

    func file(_ relative: String, contents: Data = Data()) throws {
        let file = url(relative)
        var missing: [URL] = []
        var directory = file.deletingLastPathComponent()
        while !FileManager.default.fileExists(atPath: directory.path) {
            missing.append(directory)
            directory = directory.deletingLastPathComponent()
        }
        for directory in missing.reversed() { try makeDirectory(directory) }
        try contents.write(to: file)
    }

    /// A String Catalog holding `strings`, in the file format Xcode writes.
    func file(_ relative: String, catalog strings: [String: Any], sourceLanguage: String = "en") throws {
        let object: [String: Any] = ["sourceLanguage": sourceLanguage, "strings": strings, "version": "1.0"]
        try file(relative, contents: JSONSerialization.data(withJSONObject: object))
    }

    /// The root, if the test left it empty — `rmdir` takes nothing else.
    /// Anything in it stays where the test put it.
    func remove() {
        rmdir(root.path)
    }

    private func makeDirectory(_ directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    }
}
