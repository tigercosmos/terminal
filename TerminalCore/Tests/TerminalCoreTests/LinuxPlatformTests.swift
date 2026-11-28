//
//  LinuxPlatformTests.swift
//  TerminalCore
//

#if os(Linux)
import Foundation
import Glibc
import OpenCombine
import Testing

@testable import TerminalCore

/// The Linux stand-ins for what Darwin provides: the String Catalog lookup,
/// the /proc readers, the exit watcher, the SIGPIPE-free write, and the
/// freedesktop.org Trash. Their Darwin twins are covered by the suites that
/// use them; these pin what only Linux runs.
/// The Linux frontend redraws from `objectWillChange` the way SwiftUI does on
/// macOS, so OpenCombine's synthesized publisher has to fire for the
/// `@Published` properties of a main-actor model.
struct ObservationLinuxTests {
    private final class Surface: TerminalFindSurface {
        var hasSelection: Bool { false }
        func beginFind(_ needle: String) {}
        func endFind() {}
        func stepFind(forward: Bool) {}
        func findSelection() {}
    }

    @Test func publishedChangesAnnounceThemselves() {
        let surface = Surface()
        let find = TerminalFind(surface: surface)
        var announcements = 0
        let subscription = find.objectWillChange.sink { announcements += 1 }
        var queries: [String] = []
        let queryWatch = find.$query.sink { queries.append($0) }
        defer {
            subscription.cancel()
            queryWatch.cancel()
        }

        find.query = "needle"
        #expect(announcements >= 1)
        #expect(queries == ["", "needle"])
    }
}

struct StringLocalizationLinuxTests {
    private func format(_ key: String, count: Int64? = nil, _ languages: [String]) -> String {
        StringCatalog.format(
            for: key, arguments: count.map { [$0] } ?? [], table: "Localizable", bundle: .module,
            languages: languages
        )
    }

    @Test func englishComesFromTheCatalogWithItsPluralVariants() {
        #expect(format("…and %lld more lines", count: 1, ["en_US.UTF-8"]) == "…and %lld more line")
        #expect(format("…and %lld more lines", count: 3, ["en_US.UTF-8"]) == "…and %lld more lines")
        // No language set at all reads the development language.
        #expect(format("…and %lld more lines", count: 1, []) == "…and %lld more line")
    }

    @Test func translationsFollowThePOSIXLocale() {
        #expect(format("Move %@ to Trash", ["ja_JP.UTF-8"]) == "%@をゴミ箱に移動")
        #expect(format("Move %@ to Trash", ["zh_CN.UTF-8"]) == "将 %@ 移到废纸篓")
        #expect(format("Move %@ to Trash", ["zh-Hans"]) == "将 %@ 移到废纸篓")
        // Languages without plural categories take `other`, whatever the count.
        #expect(format("…and %lld more lines", count: 1, ["ja"]) == "…他 %lld 行")
    }

    /// An app's own language setting wins over the environment's, whatever
    /// the locale says — a C locale included, which would otherwise read
    /// English — and no setting leaves the environment's order alone. The
    /// global itself is not set here: lookups in suites running alongside
    /// would answer in its language.
    @Test func theAppsLanguageSettingReplacesTheEnvironments() {
        let environment = ["de_DE.UTF-8"]
        #expect(StringCatalog.preferredLanguages(override: ["ja"], environment: environment) == ["ja"])
        #expect(StringCatalog.preferredLanguages(override: ["zh-Hans"], environment: []) == ["zh-Hans"])
        #expect(StringCatalog.preferredLanguages(override: nil, environment: environment) == environment)
        #expect(StringLocalization.preferredLanguagesOverride == nil, "no override unless the app sets one")
        let chosen = StringCatalog.preferredLanguages(override: ["ja"], environment: environment)
        #expect(format("Move %@ to Trash", chosen) == "%@をゴミ箱に移動")
    }

    @Test func anUntranslatedLanguageFallsThroughToTheNextAndThenToEnglish() {
        #expect(format("Move %@ to Trash", ["zh_TW.UTF-8", "ja"]) == "%@をゴミ箱に移動")
        #expect(format("Move %@ to Trash", ["de_DE.UTF-8"]) == "Move %@ to Trash")
        #expect(format("Not in the catalog", ["ja"]) == "Not in the catalog")
    }

    /// A string with two counts, as Xcode writes it: one substitution per
    /// count, each with its own plural. The package's catalog has none, so
    /// the test writes a catalog of its own.
    @Test func eachSubstitutionTakesThePluralOfItsOwnCount() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("terminal-core-substitutions-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        func unit(_ value: String) -> [String: Any] { ["stringUnit": ["state": "translated", "value": value]] }
        func counted(_ number: Int, one: String, other: String) -> [String: Any] {
            ["argNum": number, "formatSpecifier": "lld", "variations": ["plural": ["one": unit(one), "other": unit(other)]]]
        }
        let catalog: [String: Any] = [
            "sourceLanguage": "en",
            "version": "1.0",
            "strings": [
                "%@: %lld added, %lld removed": ["localizations": [
                    "en": unit("%@: %#@added@, %#@removed@").merging([
                        "substitutions": [
                            "added": counted(2, one: "%arg line added", other: "%arg lines added"),
                            "removed": counted(3, one: "%arg line removed", other: "%arg lines removed"),
                        ],
                    ]) { $1 },
                    // Read back to front, as a translation may order them.
                    "ja": unit("%@: 削除 %#@removed@、追加 %#@added@").merging([
                        "substitutions": [
                            "added": counted(2, one: "%arg 行", other: "%arg 行"),
                            "removed": counted(3, one: "%arg 行", other: "%arg 行"),
                        ],
                    ]) { $1 },
                ]],
            ],
        ]
        try JSONSerialization.data(withJSONObject: catalog)
            .write(to: directory.appendingPathComponent("Plurals.xcstrings"))
        let bundle = try #require(Bundle(url: directory))
        func text(_ added: Int, _ removed: Int, _ languages: [String]) -> String {
            let arguments: [any CVarArg] = ["a.txt", Int64(added), Int64(removed)]
            let format = StringCatalog.format(
                for: "%@: %lld added, %lld removed", arguments: arguments, table: "Plurals", bundle: bundle,
                languages: languages
            )
            return String(format: format, arguments: arguments)
        }

        #expect(text(2, 1, ["en_US.UTF-8"]) == "a.txt: 2 lines added, 1 line removed")
        #expect(text(1, 2, ["en_US.UTF-8"]) == "a.txt: 1 line added, 2 lines removed")
        #expect(text(1, 1, []) == "a.txt: 1 line added, 1 line removed")
        #expect(text(5, 1, ["ja_JP.UTF-8"]) == "a.txt: 削除 1 行、追加 5 行")
    }

    /// A catalog is a file someone may have edited: a translation whose
    /// placeholders are not its key's — more of them, another type, a
    /// specifier `String(format:)` would read memory with, a gap in the
    /// positions — is not used, and its key's English text is; a hostile
    /// substitution specifier spoils its whole text the same way. Each would
    /// crash or print garbage if it were formatted.
    @Test func aTranslationWhosePlaceholdersAreNotItsKeysFallsBackToEnglish() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("terminal-core-hostile-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        func unit(_ value: String) -> [String: Any] { ["stringUnit": ["state": "translated", "value": value]] }
        func entry(_ english: String, _ japanese: String) -> [String: Any] {
            ["localizations": ["en": unit(english), "ja": unit(japanese)]]
        }
        func substituted(_ specifier: String, english: String = "%#@n@ files") -> [String: Any] {
            let substitution: [String: Any] = [
                "argNum": 1, "formatSpecifier": specifier,
                "variations": ["plural": ["one": unit("%arg file"), "other": unit("%arg files")]],
            ]
            return ["localizations": [
                "en": unit("%lld files"),
                "ja": unit(english).merging(["substitutions": ["n": substitution]]) { $1 },
            ]]
        }
        let hostile = [
            "%s%s%s%s", "%@ %@", "%n", "%lld", "%x", "%5@", "%2$@", "%1$@ %3$@", "%1$@ %@", "%0$@", "100%",
        ]
        var strings: [String: Any] = [:]
        for (index, value) in hostile.enumerated() {
            strings["Open %@ \(index)"] = entry("Open %@ \(index)", value)
        }
        strings["%lld panes"] = entry("%lld panes", "%@ 枚")
        strings["%lld spec n"] = substituted("lld%n")
        strings["%lld spec s"] = substituted("s")
        strings["%lld spec @"] = substituted("@")
        // The English text itself edited: the key is all that is left.
        strings["Close %@"] = ["localizations": ["en": unit("Close %s%s"), "ja": unit("%n")]]
        // What a translation may do: reorder by position, leave out a
        // trailing argument. What it may not: read an integer at another
        // length than its key's — `%d` reads 32 of the 64 bits passed.
        strings["%@ of %@"] = entry("%@ of %@", "%2$@ の %1$@")
        strings["%lld of %@"] = entry("%lld of %@", "%d 件")
        strings["%lld long of %@"] = entry("%lld long of %@", "%ld 件")
        strings["%lld kept of %@"] = entry("%lld kept of %@", "%1$lld 件")
        try JSONSerialization.data(withJSONObject: ["sourceLanguage": "en", "version": "1.0", "strings": strings])
            .write(to: directory.appendingPathComponent("Hostile.xcstrings"))
        let bundle = try #require(Bundle(url: directory))
        func format(_ key: String, _ arguments: [any CVarArg]) -> String {
            StringCatalog.format(for: key, arguments: arguments, table: "Hostile", bundle: bundle, languages: ["ja"])
        }

        for index in hostile.indices {
            #expect(format("Open %@ \(index)", ["a"]) == "Open %@ \(index)", "\(hostile[index])")
        }
        // Formatted only once it is known safe: "%@" with a count would crash.
        let panes = format("%lld panes", [Int64(2)])
        #expect(panes == "%lld panes")
        if panes == "%lld panes" { #expect(String(format: panes, Int64(2)) == "2 panes") }
        #expect(format("%lld spec n", [Int64(2)]) == "%lld files")
        #expect(format("%lld spec s", [Int64(2)]) == "%lld files")
        #expect(format("%lld spec @", [Int64(2)]) == "%lld files")
        #expect(format("Close %@", ["a"]) == "Close %@")
        #expect(format("%@ of %@", ["a", "b"]) == "%2$@ の %1$@")
        // A count above 32 bits, as a key's `%lld` passes it, comes out
        // whole: through the key's English, never through `%d` or `%ld`.
        let large = Int64(5_000_000_007)
        #expect(format("%lld of %@", [large, "b"]) == "%lld of %@")
        #expect(String(format: format("%lld of %@", [large, "b"]), large, "b") == "5000000007 of b")
        #expect(format("%lld long of %@", [large, "b"]) == "%lld long of %@")
        #expect(format("%lld kept of %@", [large, "b"]) == "%1$lld 件")
        #expect(String(format: format("%lld kept of %@", [large, "b"]), large, "b") == "5000000007 件")
        #expect(String(format: format("%@ of %@", ["a", "b"]), "a", "b") == "b の a")
    }

    /// The rule itself, specifier by specifier.
    @Test func placeholdersAreCheckedAgainstTheKeys() {
        let objectThenInteger: [StringCatalog.ArgumentKind] = [.object, .longLongInteger]
        #expect(StringCatalog.isSafe("%@ has %lld", declared: objectThenInteger))
        #expect(StringCatalog.isSafe("%2$lld in %1$@ (100%%)", declared: objectThenInteger))
        // Each integer at the key's length, and no other.
        #expect(!StringCatalog.isSafe("%2$ld in %1$@", declared: objectThenInteger))
        #expect(!StringCatalog.isSafe("%@ has %d", declared: objectThenInteger))
        #expect(StringCatalog.isSafe("%@ has %d", declared: [.object, .integer]))
        #expect(!StringCatalog.isSafe("%@ has %lld", declared: [.object, .integer]))
        #expect(StringCatalog.isSafe("just %@", declared: objectThenInteger))
        #expect(StringCatalog.isSafe("none", declared: objectThenInteger))
        #expect(!StringCatalog.isSafe("%lld has %@", declared: objectThenInteger))
        #expect(!StringCatalog.isSafe("%2$lld", declared: objectThenInteger))
        #expect(!StringCatalog.isSafe("%3$@", declared: objectThenInteger))
        #expect(!StringCatalog.isSafe("%@ %lld %@", declared: objectThenInteger))
        #expect(!StringCatalog.isSafe("%1$@ %lld", declared: objectThenInteger))
        #expect(!StringCatalog.isSafe("%@ %f", declared: objectThenInteger))
        #expect(!StringCatalog.isSafe("%-5@", declared: objectThenInteger))
        #expect(!StringCatalog.isSafe("%", declared: objectThenInteger))
        #expect(!StringCatalog.isSafe("%#@n@", declared: objectThenInteger))
    }

    @Test func interpolationBuildsXcodesKeyAndFormatsTheArguments() {
        let value: String.LocalizationValue = "Moved \(3) of \("these") at 100%"
        #expect(value.key == "Moved %lld of %@ at 100%%")
        // Not in the catalog, so the result is the same in every language.
        #expect(String(localized: "Moved \(3) of \("these") at 100%", bundle: .module)
            == "Moved 3 of these at 100%")
    }
}

struct ProcessInspectionLinuxTests {
    @Test func thisProcessIsDescribedByProc() {
        #expect(processWorkingDirectory(pid: getpid()) == FileManager.default.currentDirectoryPath)
        #expect(processParentPID(pid: getpid()) == getppid())
        // The start time the process table reads with the rest of `stat`.
        let startTicks = processStartTicks(pid: getpid())
        #expect(startTicks != nil && startTicks == LinuxProcessTable().status(of: getpid())?.startTicks)
        #expect(processExecutablePath(pid: getpid()) == Bundle.main.executableURL?.resolvingSymlinksInPath().path)
        #expect(processArguments(pid: getpid()) == CommandLine.arguments)
    }

    @Test func noProcessHasNothingToDescribe() {
        for pid: pid_t in [0, -1] {
            #expect(processWorkingDirectory(pid: pid) == nil)
            #expect(processExecutablePath(pid: pid) == nil)
            #expect(processArguments(pid: pid) == nil)
            #expect(processParentPID(pid: pid) == nil)
            #expect(processStartTicks(pid: pid) == nil)
            #expect(processChildPIDs(pid: pid).isEmpty)
        }
    }

    /// Children started here are listed, each once, and leave the list when
    /// they are reaped. Spawned and reaped by hand: Foundation's `Process`
    /// on Linux reaps on a thread of its own, which would race the reads.
    @Test func childrenStartedHereAreListed() throws {
        func spawn() -> pid_t {
            var pid: pid_t = 0
            let words: [String] = ["/bin/sleep", "30"]
            let arguments: [UnsafeMutablePointer<CChar>?] = words.map { strdup($0) } + [nil]
            defer { arguments.forEach { free($0) } }
            #expect(ChildProcessSignals.posixSpawn(&pid, "/bin/sleep", arguments: arguments, environment: environ) == 0)
            return pid
        }
        func reap(_ pid: pid_t) {
            kill(pid, SIGKILL)
            var status: Int32 = 0
            _ = waitpid(pid, &status, 0)
        }
        let first = spawn(), second = spawn()
        defer { reap(second) }
        let children = processChildPIDs(pid: getpid())
        #expect(children.contains(first))
        #expect(children.contains(second))
        #expect(Set(children).count == children.count)
        // A process with no children of its own has none to list.
        #expect(processChildPIDs(pid: first).isEmpty)
        reap(first)
        #expect(!processChildPIDs(pid: getpid()).contains(first))
    }

    /// The ports an ssh process's connection is recognized by on the far
    /// side, read for this process over loopback.
    @Test func anEstablishedConnectionReportsBothPorts() throws {
        let listener = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        try #require(listener >= 0)
        defer { close(listener) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        try withUnsafeMutablePointer(to: &address) { pointer in
            try pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { generic in
                try #require(bind(listener, generic, length) == 0)
                try #require(listen(listener, 1) == 0)
                try #require(getsockname(listener, generic, &length) == 0)
            }
        }
        let server = Int(UInt16(bigEndian: address.sin_port))

        let client = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        try #require(client >= 0)
        defer { close(client) }
        let connected = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(client, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        try #require(connected == 0)
        let accepted = accept(listener, nil, nil)
        try #require(accepted >= 0)
        defer { close(accepted) }

        var local = sockaddr_in()
        var localLength = socklen_t(MemoryLayout<sockaddr_in>.size)
        withUnsafeMutablePointer(to: &local) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                _ = getsockname(client, $0, &localLength)
            }
        }
        let expected = SSHConnectionPorts(client: Int(UInt16(bigEndian: local.sin_port)), server: server)
        #expect(establishedTCPPorts(pid: getpid()).contains(expected))
        let connection = try #require(sshConnection(pid: getpid()))
        #expect(connection.ports.contains(expected))
        #expect(connection.age >= 0)
    }

    @Test func aFileOpenedHereIsListedAsOpen() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("open-files-\(UUID().uuidString)")
        try Data().write(to: url)
        // One file, by its name: `unlink` refuses anything else.
        defer { unlink(url.path) }
        let descriptor = open(url.path, O_RDONLY)
        try #require(descriptor >= 0)
        defer { close(descriptor) }
        #expect(processOpenFilePaths(pid: getpid()).contains(url.resolvingSymlinksInPath().path))
    }
}

struct ChildProcessExitTests {
    /// Foundation's own `Process` reports this child running until the
    /// grandchild exits, three seconds later.
    @Test func aChildIsSeenToExitWhileItsDescendantLivesOn() throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "sleep 3 </dev/null >/dev/null 2>&1 & exit 7"]
        try process.runWithDefaultSignals()
        let start = ContinuousClock.now
        let child = ChildProcessExit(process)
        child.waitUntilExit()
        #expect(ContinuousClock.now - start < .seconds(2))
        #expect(!child.isRunning)
        #expect(child.terminationStatus == 7)
    }

    @Test func theSignallingWatcherReportsASignalledChild() throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "exec sleep 30"]
        try process.runWithDefaultSignals()
        let exited = DispatchSemaphore(value: 0)
        let child = ChildProcessExit(process, signalling: exited)
        #expect(child.isRunning)
        kill(process.processIdentifier, SIGKILL)
        #expect(exited.wait(timeout: .now() + 5) == .success)
        #expect(child.terminationStatus == SIGKILL)
    }
}

struct DarwinCompatibilityLinuxTests {
    /// The default action would end the test process, so getting here at all
    /// is half the assertion.
    @Test func writingToAClosedPipeFailsWithoutSIGPIPE() {
        var descriptors: [Int32] = [0, 0]
        #expect(pipe(&descriptors) == 0)
        close(descriptors[0])
        defer { close(descriptors[1]) }
        let bytes: [UInt8] = [1, 2, 3]
        #expect(Darwin.write(descriptors[1], bytes, bytes.count) == -1)
        #expect(errno == EPIPE)
    }

    @Test func writingToAClosedSocketFailsWithoutSIGPIPE() {
        var descriptors: [Int32] = [0, 0]
        #expect(socketpair(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0, &descriptors) == 0)
        close(descriptors[0])
        defer { close(descriptors[1]) }
        let bytes: [UInt8] = [1, 2, 3]
        #expect(Darwin.write(descriptors[1], bytes, bytes.count) == -1)
        #expect(errno == EPIPE)
    }
}

/// Each test's directory is left behind in the temporary directory, never
/// removed as a tree: a few small files, which the system clears.
struct FileManagerTrashLinuxTests {
    /// The home trash follows `HOME`, as GLib's does: Foundation's
    /// `NSHomeDirectory()` reads the password database on Linux, so a run
    /// under a throwaway `HOME` once trashed into the real home's Trash.
    @Test func theHomeTrashFollowsTheEnvironment() {
        let trashDataHome = FileManager.trashDataHome
        #expect(trashDataHome(["XDG_DATA_HOME": "/data", "HOME": "/home/x"]) == "/data")
        #expect(trashDataHome(["HOME": "/home/x"]) == "/home/x/.local/share")
        #expect(trashDataHome(["XDG_DATA_HOME": "relative", "HOME": "/home/x"]) == "/home/x/.local/share")
        let database = UserDirectories.passwordDatabaseHome() ?? "/"
        #expect(trashDataHome(["HOME": "relative"]) == (database as NSString).appendingPathComponent(".local/share"))
        #expect(trashDataHome([:]) == (database as NSString).appendingPathComponent(".local/share"))
    }

    @Test func anItemMovesToTheTrashWithARecordOfWhereItWas() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("trash-\(UUID().uuidString)", isDirectory: true)
        let dataHome = root.appendingPathComponent("data").path
        let folder = root.appendingPathComponent("work dir", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        let first = folder.appendingPathComponent("notes.txt")
        try Data("one".utf8).write(to: first)
        let trashed = try FileManager.default.trashItem(at: first, dataHome: dataHome)
        #expect(trashed == dataHome + "/Trash/files/notes.txt")
        #expect(!FileManager.default.fileExists(atPath: first.path))
        #expect(FileManager.default.contents(atPath: trashed) == Data("one".utf8))

        let info = try String(
            contentsOfFile: dataHome + "/Trash/info/notes.txt.trashinfo", encoding: .utf8
        )
        let recorded = first.resolvingSymlinksInPath().path
            .replacingOccurrences(of: " ", with: "%20")
        #expect(info.hasPrefix("[Trash Info]\nPath=\(recorded)\nDeletionDate="))

        // A second item of the same name takes the next free slot.
        try Data("two".utf8).write(to: first)
        let second = try FileManager.default.trashItem(at: first, dataHome: dataHome)
        #expect(second == dataHome + "/Trash/files/notes 1.txt")
        #expect(FileManager.default.fileExists(atPath: dataHome + "/Trash/info/notes 1.txt.trashinfo"))
    }

    /// An item in `files/` whose record was lost still holds its name: the
    /// rename would otherwise replace it, destroying what was trashed before.
    @Test func anItemLeftWithoutItsRecordIsNeverReplaced() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("trash-\(UUID().uuidString)", isDirectory: true)
        let dataHome = root.appendingPathComponent("data").path
        let folder = root.appendingPathComponent("work", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            atPath: dataHome + "/Trash/files", withIntermediateDirectories: true
        )
        let orphan = dataHome + "/Trash/files/notes.txt"
        try Data("older".utf8).write(to: URL(fileURLWithPath: orphan))

        let item = folder.appendingPathComponent("notes.txt")
        try Data("newer".utf8).write(to: item)
        let trashed = try FileManager.default.trashItem(at: item, dataHome: dataHome)

        #expect(trashed == dataHome + "/Trash/files/notes 1.txt")
        #expect(FileManager.default.contents(atPath: trashed) == Data("newer".utf8))
        #expect(FileManager.default.contents(atPath: orphan) == Data("older".utf8))
        #expect(FileManager.default.fileExists(atPath: dataHome + "/Trash/info/notes 1.txt.trashinfo"))
        // The record briefly claimed for the taken name is not left behind.
        #expect(!FileManager.default.fileExists(atPath: dataHome + "/Trash/info/notes.txt.trashinfo"))
    }

    /// A bind mount shares its file system's `st_dev` with the home trash,
    /// yet `rename` between the two fails with `EXDEV`, which left an item
    /// there untrashable. It belongs in the trash at the top of its own mount.
    /// Mounting needs privileges a test does not have, so the mount numbers
    /// are made up: everything under `bind` is one mount, the rest another.
    @Test func anItemOnABindMountGoesToThatMountsTrash() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("trash-\(UUID().uuidString)", isDirectory: true)
        let dataHome = root.appendingPathComponent("data").path
        let folder = root.appendingPathComponent("bind/work", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let bind = root.resolvingSymlinksInPath().appendingPathComponent("bind").path
        let mountID: (String) -> UInt64? = { path in
            path == bind || path.hasPrefix(bind + "/") ? 2 : 1
        }

        let item = folder.appendingPathComponent("notes.txt")
        try Data("bound".utf8).write(to: item)
        let trashed = try FileManager.default.trashItem(
            at: item, dataHome: dataHome, mountID: mountID
        )

        let trash = "\(bind)/.Trash-\(getuid())"
        #expect(trashed == trash + "/files/notes.txt")
        #expect(FileManager.default.contents(atPath: trashed) == Data("bound".utf8))
        let info = try String(
            contentsOfFile: trash + "/info/notes.txt.trashinfo", encoding: .utf8
        )
        // A per-mount trash records the path from the top of its mount.
        #expect(info.hasPrefix("[Trash Info]\nPath=work/notes.txt\nDeletionDate="))
        #expect(!FileManager.default.fileExists(atPath: dataHome + "/Trash/files/notes.txt"))
    }

    /// The mount number is read from `struct statx` at a fixed offset, so
    /// check it against the kernel's own account in `/proc/self/mountinfo`,
    /// whose first field is the same number.
    @Test func mountNumbersComeFromTheKernel() throws {
        let mountInfo = try String(contentsOfFile: "/proc/self/mountinfo", encoding: .utf8)
        let entries: [[Substring]] = mountInfo.split(separator: "\n").map {
            $0.split(separator: " ")
        }
        // The last mount on a path is the one in force.
        let procEntry = entries.last { $0.count > 4 && $0[4] == "/proc" }
        let procMount = procEntry.flatMap { UInt64($0[0]) }
        #expect(procMount != nil)
        #expect(kernelMountID(of: "/proc") == procMount)
        #expect(kernelMountID(of: "/proc/self") == procMount)
        #expect(kernelMountID(of: "/") != procMount)
        #expect(kernelMountID(of: "/definitely/not/here") == nil)
    }

    @Test func aMissingItemIsReportedNotRecorded() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("trash-\(UUID().uuidString)", isDirectory: true)
        #expect(throws: CocoaError.self) {
            _ = try FileManager.default.trashItem(
                at: root.appendingPathComponent("absent"), dataHome: root.path
            )
        }
    }
}
#endif
