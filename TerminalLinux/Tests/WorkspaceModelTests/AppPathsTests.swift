//
//  AppPathsTests.swift
//  TerminalLinux
//

import Foundation
import TerminalCore
import TestScratch
import Testing

@testable import WorkspaceModel

/// Where the app keeps its files, by the XDG rules.
struct AppPathsTests {
    @Test func defaultsAreUnderHome() {
        let paths = AppPaths(environment: [:], home: "/home/me")
        #expect(paths.settingsFile.path == "/home/me/.config/terminal/config.toml")
        #expect(paths.sessionSnapshotFile.path == "/home/me/.local/state/terminal/session-snapshot.json")
        #expect(paths.terminalHistoryFile.path == "/home/me/.local/state/terminal/terminal-history.json")
        #expect(paths.cacheDirectory.path == "/home/me/.cache/terminal")
        #expect(paths.desktopFile.path
            == "/home/me/.local/share/applications/com.github.tigercosmos.terminal.desktop")
        #expect(paths.runtimeDirectory == nil)
        #expect(paths.automationSocket(pid: 42) == nil)
    }

    @Test func xdgVariablesWinWhenAbsolute() {
        let paths = AppPaths(environment: [
            "XDG_CONFIG_HOME": "/cfg", "XDG_STATE_HOME": "/state", "XDG_CACHE_HOME": "/cache",
            // Not a real runtime directory's path: Foundation looks a path up
            // as it appends to it, and this one would be the user's own.
            "XDG_DATA_HOME": "/data", "XDG_RUNTIME_DIR": "/xdg-runtime",
        ], home: "/home/me")
        #expect(paths.settingsFile.path == "/cfg/terminal/config.toml")
        #expect(paths.sessionSnapshotFile.path == "/state/terminal/session-snapshot.json")
        #expect(paths.cacheDirectory.path == "/cache/terminal")
        #expect(paths.desktopFile.path == "/data/applications/com.github.tigercosmos.terminal.desktop")
        #expect(paths.automationSocket(pid: 42)?.path == "/xdg-runtime/terminal/automation-42.sock")
    }

    /// The spec: a relative or empty value is invalid and ignored.
    @Test func relativeOrEmptyVariablesAreIgnored() {
        let paths = AppPaths(
            environment: ["XDG_CONFIG_HOME": "relative", "XDG_STATE_HOME": "", "XDG_RUNTIME_DIR": "run"],
            home: "/home/me"
        )
        #expect(paths.configDirectory.path == "/home/me/.config/terminal")
        #expect(paths.stateDirectory.path == "/home/me/.local/state/terminal")
        #expect(paths.runtimeDirectory == nil)
    }

    /// `HOME` when absolute, the password database's home otherwise —
    /// TerminalCore's `UserDirectories`, whose own tests cover the rule.
    /// Foundation's `NSHomeDirectory()` on Linux is always the database's,
    /// so a run under a throwaway `HOME` reached into the real one.
    @Test func theHomeIsTheEnvironmentsWhenAbsolute() throws {
        let fresh = FileManager.default.temporaryDirectory
            .appendingPathComponent("home-\(UUID().uuidString)", isDirectory: true).path
        let database = UserDirectories.passwordDatabaseHome() ?? "/"
        #expect(fresh != database, "the environment's home and the database's differ")
        #expect(AppPaths.home(environment: ["HOME": fresh]) == fresh)
        #expect(AppPaths.homeURL(environment: ["HOME": fresh]).path == fresh)
        #expect(AppPaths.home(environment: ["HOME": "relative"]) == database)
        #expect(AppPaths.home(environment: ["HOME": ""]) == database)
        #expect(AppPaths.home(environment: [:]) == database)

        // Without XDG variables everything the app writes is under it.
        let paths = AppPaths(environment: ["HOME": fresh])
        for directory in [paths.configDirectory, paths.stateDirectory, paths.cacheDirectory, paths.dataHome] {
            #expect(directory.path.hasPrefix(fresh + "/"), "\(directory.path) is outside \(fresh)")
        }
    }

    /// Where a terminal with no directory, or a missing one, starts.
    @Test func aTerminalWithNoDirectoryStartsInTheHomeGiven() throws {
        let fresh = FileManager.default.temporaryDirectory
            .appendingPathComponent("home-\(UUID().uuidString)", isDirectory: true).path
        let home = AppPaths.home(environment: ["HOME": fresh])
        #expect(TerminalSessionLaunch().startingDirectory(home: home) == fresh)
        #expect(TerminalSessionLaunch(workingDirectory: "/no/such/directory").startingDirectory(home: home) == fresh)
        // And by default, the home the process was given, not Foundation's.
        #expect(TerminalSessionLaunch().startingDirectory() == AppPaths.home())
    }

    /// `~` on the command line is the app's home too.
    @Test func aTildeArgumentIsTheHomeGiven() throws {
        let fresh = ScratchDirectory.make(prefix: "home")
        try FileManager.default.createDirectory(at: fresh.appendingPathComponent("src"), withIntermediateDirectories: true)
        #expect(Workspace.directories(fromArguments: ["~", "~/src", "~/missing"], home: fresh.path)
            == [fresh.path, fresh.appendingPathComponent("src").path])
    }

    /// `~me`, naming the account the app runs as, is the app's home too,
    /// not the password database's: under a throwaway `HOME` it must not
    /// open the real one. Another account's `~name` is still that account's.
    @Test func theCurrentAccountsNamedTildeIsTheHomeGiven() throws {
        let fresh = ScratchDirectory.make(prefix: "home")
        try FileManager.default.createDirectory(at: fresh.appendingPathComponent("src"), withIntermediateDirectories: true)
        let me = try #require(getpwuid(getuid())?.pointee.pw_name.map { String(cString: $0) })
        #expect(Workspace.directories(fromArguments: ["~\(me)", "~\(me)/src"], home: fresh.path)
            == [fresh.path, fresh.appendingPathComponent("src").path])
        // `root` is another account unless the test runs as it.
        if getuid() != 0, let root = getpwnam("root").map({ String(cString: $0.pointee.pw_dir) }) {
            #expect(Workspace.expandingTilde("~root/x", home: fresh.path) == root + "/x")
        }
        // Decided by the account, not by spelling: one the stand-in calls
        // ours goes by the home given.
        let alias: (String) -> (uid: uid_t, home: String)? = { $0 == "alias" ? (getuid(), "/database") : nil }
        #expect(Workspace.expandingTilde("~alias/y", home: "/h", account: alias) == "/h/y")
        #expect(Workspace.expandingTilde("~alias", home: "/h", account: alias) == "/h")
    }

    /// The cases a link in a terminal is pinned to as well
    /// (`PaneLinkTargetTests.theLinkTildeRuleIsTheCommandLines`): both go
    /// through `UserDirectories.expandingTilde`, and these hold the call
    /// site here to it, with the database's home for this account made to
    /// differ from the home given.
    @Test func theCommandLineTildeRuleIsTheLinks() throws {
        let me = try #require(getpwuid(getuid())?.pointee.pw_name.map { String(cString: $0) })
        let unknown = "no-such-account-\(UUID().uuidString.prefix(8))"
        let home = "/sandbox/home"
        #expect(Workspace.expandingTilde("~", home: home) == home)
        #expect(Workspace.expandingTilde("~/x", home: home) == home + "/x")
        #expect(Workspace.expandingTilde("~\(me)/x", home: home) == home + "/x")
        #expect(Workspace.expandingTilde("~\(unknown)/x", home: home) == "~\(unknown)/x")
        #expect(Workspace.expandingTilde("a/~/b", home: home) == "a/~/b")
        if getuid() != 0, let root = getpwnam("root").map({ String(cString: $0.pointee.pw_dir) }) {
            #expect(Workspace.expandingTilde("~root/x", home: home) == root + "/x")
        }
    }

    /// The home and the XDG directories are resolved in one place,
    /// TerminalCore's `UserDirectories`, which `AppPaths` and the pane's
    /// launch both call. A backstop for what the types cannot stop: a new
    /// bare `homeDirectoryForCurrentUser` or `NSHomeDirectory()` — which
    /// ignore `HOME` — or a hand-written resolver reading `HOME`, an XDG
    /// variable or the password database's home anywhere in the sources
    /// fails here, unless it is one of the reads below.
    static let homeReadsAllowed: [String: String] = [
        "AgentModel/CodexIntegration.swift": "sets the home of the program it starts; reads none",
    ]

    @Test func nothingElseInTheSourcesResolvesTheHome() throws {
        // …/TerminalLinux/Tests/WorkspaceModelTests/this file.
        let sources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources")
        let files = try #require(FileManager.default.enumerator(atPath: sources.path))
        var found: [String] = []
        var scanned = 0
        for case let file as String in files where file.hasSuffix(".swift") && Self.homeReadsAllowed[file] == nil {
            let text = try String(contentsOf: sources.appendingPathComponent(file), encoding: .utf8)
            scanned += 1
            found += Self.homeQueries(in: text).map { "Sources/\(file):\($0)" }
        }
        #expect(scanned > 100, "scanned only \(scanned) files under \(sources.path)")
        #expect(found.isEmpty, "use AppPaths.home() or UserDirectories instead:\n\(found.joined(separator: "\n"))")
        for file in Self.homeReadsAllowed.keys {
            let text = try String(contentsOf: sources.appendingPathComponent(file), encoding: .utf8)
            #expect(!Self.homeQueries(in: text).isEmpty, "\(file) no longer reads a home: drop its allowance")
        }
    }

    /// The scan has to see a bare query and a hand-written resolver, or the
    /// test above proves nothing.
    @Test func theScanFindsABareQueryOrAResolverAndSkipsComments() {
        let text = """
            let a = FileManager.default.homeDirectoryForCurrentUser
            // NSHomeDirectory() in a comment
            let b = AppPaths.home()
            let c = NSHomeDirectory() + "/x"
            if let home = environment["HOME"], home.hasPrefix("/") { return home }
            let config = variables["XDG_CONFIG_HOME"] ?? home + "/.config"
            let directory = entry.pointee.pw_dir
            let child = ["XDG_DATA_HOME": "/tmp/data"]
            let d = UserDirectories.directory(.config, environment: environment)
            """
        #expect(Self.homeQueries(in: text) == [1, 4, 5, 6, 7])
    }

    /// The 1-based lines of `text` that ask Foundation for the home, read
    /// `HOME` or an XDG variable by subscript, or read the password
    /// database's home field, outside `//` and `///` comments. A dictionary
    /// literal naming a variable — an environment built for a child — is
    /// not a read.
    private static func homeQueries(in text: String) -> [Int] {
        lines(of: text, containing: [
            "homeDirectoryForCurrentUser", "NSHomeDirectory()", "[\"HOME\"]", "pw_dir",
            "[\"XDG_CONFIG_HOME\"]", "[\"XDG_STATE_HOME\"]", "[\"XDG_CACHE_HOME\"]",
            "[\"XDG_DATA_HOME\"]", "[\"XDG_RUNTIME_DIR\"]",
        ])
    }

    /// Foundation's tilde expansion asks for the home too: on Linux
    /// `expandingTildeInPath` — and `standardizingPath`, which begins with it
    /// — read `~` from the password database, ignoring `HOME`. A `~/notes`
    /// clicked in a pane opened the real home's file under a throwaway one.
    /// `~` goes by the app's home (`AppPaths.home()`, or a home the caller
    /// passes down, as `PaneLinkTarget` takes it). The files below may call
    /// them, each for the reason given; a new call anywhere else fails here.
    static let tildeExpansionAllowed: [String: String] = [
        "WorkspaceModel/Workspace+Persistence.swift":
            "standardizes an argument after `UserDirectories.expandingTilde` has made it absolute",
        "terminal-cli/AppConnection.swift": "standardizes a path it has just made absolute",
        "ShellPalette/ProjectFileIndex.swift": "standardizes a project root, which is absolute",
        "WorkspaceModel/Project+PanelRoot.swift": "standardizes a working directory, refusing one not absolute",
        "terminal-linux-check/ShellCheck+Steps.swift": "standardizes `AppPaths.home()` itself",
    ]

    @Test func nothingElseInTheSourcesExpandsATildeThroughFoundation() throws {
        // …/TerminalLinux/Tests/WorkspaceModelTests/this file.
        let sources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources")
        let files = try #require(FileManager.default.enumerator(atPath: sources.path))
        var found: [String] = []
        var scanned = 0
        for case let file as String in files where file.hasSuffix(".swift") && Self.tildeExpansionAllowed[file] == nil {
            let text = try String(contentsOf: sources.appendingPathComponent(file), encoding: .utf8)
            scanned += 1
            found += Self.tildeExpansions(in: text).map { "Sources/\(file):\($0)" }
        }
        #expect(scanned > 100, "scanned only \(scanned) files under \(sources.path)")
        #expect(found.isEmpty, "expand `~` by the app's home instead:\n\(found.joined(separator: "\n"))")
        // An allowance for a file that no longer needs it is stale.
        for file in Self.tildeExpansionAllowed.keys {
            let text = try String(contentsOf: sources.appendingPathComponent(file), encoding: .utf8)
            #expect(!Self.tildeExpansions(in: text).isEmpty, "\(file) no longer expands a tilde: drop its allowance")
        }
    }

    @Test func theTildeScanFindsAnExpansionAndSkipsComments() {
        let text = """
            let expanded = (decoded as NSString).expandingTildeInPath
            // `expandingTildeInPath` in a comment
            let path = PaneLinkTarget.expandingTilde(value, home: AppPaths.home())
            let root = (root as NSString).standardizingPath
            """
        #expect(Self.tildeExpansions(in: text) == [1, 4])
    }

    private static func tildeExpansions(in text: String) -> [Int] {
        lines(of: text, containing: [".expandingTildeInPath", ".standardizingPath"])
    }

    /// The 1-based lines of `text` with one of `needles` outside `//` and
    /// `///` comments.
    private static func lines(of text: String, containing needles: [String]) -> [Int] {
        text.components(separatedBy: "\n").enumerated().compactMap { index, line in
            let code = line.components(separatedBy: "//").first ?? ""
            return needles.contains { code.contains($0) } ? index + 1 : nil
        }
    }
}
