//
//  UserDirectoriesLinuxTests.swift
//  TerminalCore
//

#if os(Linux)
import Foundation
import Glibc
import Testing

@testable import TerminalCore

/// The one home and XDG resolution on Linux. The environment's home and the
/// password database's are made to differ in every case: a resolver that
/// reads the database first — Foundation's, on Linux — fails here.
struct UserDirectoriesLinuxTests {
    static let databaseHome = "/database/home"
    static func database() -> String? { databaseHome }

    @Test func theHomeIsTheEnvironmentsWhenAbsolute() {
        #expect(UserDirectories.home(environment: ["HOME": "/env/home"], passwordDatabase: Self.database) == "/env/home")
        // Relative, empty or missing is not a home: the database answers.
        for environment in [["HOME": "relative"], ["HOME": ""], [:]] {
            #expect(UserDirectories.home(environment: environment, passwordDatabase: Self.database) == Self.databaseHome)
        }
        // And with no database entry either, the root, as a shell would.
        #expect(UserDirectories.home(environment: [:], passwordDatabase: { nil }) == "/")
    }

    /// A launch that sets its own `HOME` over the process's: the first
    /// absolute one wins.
    @Test func aLaunchsHomeComesBeforeTheProcesss() {
        let launch = ["HOME": "/launch"], process = ["HOME": "/app"]
        #expect(UserDirectories.home(in: [launch, process], passwordDatabase: Self.database) == "/launch")
        #expect(UserDirectories.home(in: [[:], process], passwordDatabase: Self.database) == "/app")
        #expect(UserDirectories.home(in: [["HOME": "relative"], ["HOME": ""]], passwordDatabase: Self.database)
            == Self.databaseHome)
    }

    @Test func eachBaseDefaultsUnderTheEnvironmentsHome() {
        let expected: [UserDirectories.Base: String] = [
            .config: "/env/home/.config", .state: "/env/home/.local/state",
            .cache: "/env/home/.cache", .data: "/env/home/.local/share",
        ]
        for base in UserDirectories.Base.allCases {
            #expect(UserDirectories.directory(base, environment: ["HOME": "/env/home"]) == expected[base])
            // A home given outright is used as it is.
            #expect(UserDirectories.directory(base, environment: [:], home: "/given/")
                == "/given/" + base.defaultPath)
        }
    }

    @Test func aBaseVariableWinsOnlyWhenAbsolute() {
        for base in UserDirectories.Base.allCases {
            #expect(UserDirectories.directory(base, environment: [base.variable: "/xdg", "HOME": "/env/home"]) == "/xdg")
            for ignored in ["relative", ""] {
                #expect(UserDirectories.directory(base, environment: [base.variable: ignored, "HOME": "/env/home"])
                    == "/env/home/" + base.defaultPath)
            }
        }
        #expect(UserDirectories.runtimeDirectory(environment: ["XDG_RUNTIME_DIR": "/run/user/1"]) == "/run/user/1")
        #expect(UserDirectories.runtimeDirectory(environment: ["XDG_RUNTIME_DIR": "run"]) == nil)
        #expect(UserDirectories.runtimeDirectory(environment: [:]) == nil)
    }

    /// The real database, against a throwaway `HOME` that is not its entry.
    @Test func theRealDatabaseIsReadOnlyWithoutAnAbsoluteHome() throws {
        let entry = try #require(getpwuid(getuid()))
        let database = String(cString: entry.pointee.pw_dir)
        #expect(UserDirectories.passwordDatabaseHome() == (database.hasPrefix("/") ? database : nil))

        let fresh = FileManager.default.temporaryDirectory
            .appendingPathComponent("home-\(UUID().uuidString)", isDirectory: true).path
        #expect(fresh != database)
        #expect(UserDirectories.home(environment: ["HOME": fresh]) == fresh)
        #expect(UserDirectories.directory(.data, environment: ["HOME": fresh]) == fresh + "/.local/share")
        #expect(UserDirectories.home(environment: ["HOME": "relative"]) == (database.hasPrefix("/") ? database : "/"))
    }

    /// `~`, `~/…` and the running account's own `~name` are the home given —
    /// the app's, a throwaway one here — never the database's; another
    /// account's `~name` is its database home; anything else is left alone.
    /// The stand-in makes the database's home for the running account
    /// differ from the one given, as a throwaway `HOME` does.
    @Test func aTildeIsTheHomeGivenForTheRunningAccountAndTheDatabasesForAnother() {
        let accounts: [String: (uid: uid_t, home: String)] = [
            "me": (getuid(), "/database/me"), "other": (getuid() &+ 1, "/database/other"),
            "homeless": (getuid() &+ 2, ""), "relative": (getuid() &+ 3, "relative/home"),
        ]
        func expand(_ path: String) -> String {
            UserDirectories.expandingTilde(path, home: "/app/home") { accounts[$0] }
        }
        #expect(expand("~") == "/app/home")
        #expect(expand("~/x") == "/app/home/x")
        #expect(expand("~me") == "/app/home")
        #expect(expand("~me/x") == "/app/home/x")
        #expect(expand("~other/x") == "/database/other/x")
        #expect(expand("~other") == "/database/other")
        // No such account, or none with a home to stand for: as it was.
        #expect(expand("~nosuchuser/x") == "~nosuchuser/x")
        #expect(expand("~homeless/x") == "~homeless/x")
        #expect(expand("~relative/x") == "~relative/x")
        // A `~` anywhere but first is a name like any other.
        for path in ["a/~/b", "/a/~me/b", "x~", "", "/abs"] {
            #expect(expand(path) == path)
        }
    }

    /// The real database: the running account by name goes by the home
    /// given, `root` (when the tests are not root) by its own entry, and a
    /// name it does not know is left alone.
    @Test func theRealDatabaseNamesAccounts() throws {
        let me = String(cString: try #require(getpwuid(getuid())?.pointee.pw_name))
        let fresh = FileManager.default.temporaryDirectory
            .appendingPathComponent("home-\(UUID().uuidString)", isDirectory: true).path
        #expect(UserDirectories.expandingTilde("~\(me)/x", home: fresh) == fresh + "/x")
        #expect(UserDirectories.passwordDatabaseAccount(named: me)?.uid == getuid())
        if getuid() != 0, let root = getpwnam("root").map({ String(cString: $0.pointee.pw_dir) }) {
            #expect(UserDirectories.expandingTilde("~root/x", home: fresh) == root + "/x")
        }
        let unknown = "no-such-account-\(UUID().uuidString.prefix(8))"
        #expect(UserDirectories.passwordDatabaseAccount(named: unknown) == nil)
        #expect(UserDirectories.expandingTilde("~\(unknown)/x", home: fresh) == "~\(unknown)/x")
        #expect(UserDirectories.passwordDatabaseAccount(named: "root\u{0}x") == nil)
    }

    /// The database's shell first, then a non-empty `$SHELL`, then the one
    /// shell every Linux system has.
    @Test func theLoginShellIsTheDatabasesThenTheEnvironmentsThenSh() {
        #expect(UserDirectories.loginShell(environment: ["SHELL": "/env/fish"]) { "/bin/zsh" } == "/bin/zsh")
        for missing in [nil, ""] as [String?] {
            #expect(UserDirectories.loginShell(environment: ["SHELL": "/env/fish"]) { missing } == "/env/fish")
            #expect(UserDirectories.loginShell(environment: ["SHELL": ""]) { missing } == "/bin/sh")
            #expect(UserDirectories.loginShell(environment: [:]) { missing } == "/bin/sh")
        }
    }

    @Test func theRealDatabaseNamesTheLoginShell() throws {
        let entry = try #require(getpwuid(getuid()))
        let expected = String(cString: entry.pointee.pw_shell)
        #expect(UserDirectories.passwordDatabaseShell() == expected)
        #expect(UserDirectories.loginShell(environment: [:]) == (expected.isEmpty ? "/bin/sh" : expected))
    }

    @Test func aTerminalStartsInAnExistingDirectoryElseTheHome() throws {
        let directory = NSTemporaryDirectory()
        #expect(UserDirectories.existingDirectory(directory, orHome: "/home/x") == directory)
        #expect(UserDirectories.existingDirectory("/no/such/dir", orHome: "/home/x") == "/home/x")
        #expect(UserDirectories.existingDirectory(nil, orHome: "/home/x") == "/home/x")
        // A file is not a directory to start in.
        let file = directory + "not-a-directory-\(UUID().uuidString)"
        #expect(FileManager.default.createFile(atPath: file, contents: Data()))
        #expect(UserDirectories.existingDirectory(file, orHome: "/home/x") == "/home/x")
        // A link to a directory is followed.
        let link = directory + "link-\(UUID().uuidString)"
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: directory)
        #expect(UserDirectories.existingDirectory(link, orHome: "/home/x") == link)
    }
}
#endif
