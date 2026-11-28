//
//  NoReplaceRenameTests.swift
//  TerminalLinux
//
//  The installer's renames never go over anything. Each test stands in for
//  another program that creates an entry at a name in the instant the
//  installer has moved Terminal's own entry away from it — through the
//  journal's `vacated` hook — and checks that the newcomer is what stays.
//  A plain `rename` replaced it.
//

#if canImport(Glibc)
import Glibc
#endif
import Foundation
import Testing

@testable import AgentModel

extension InstallerTests {
    static let piExtension = ".pi/agent/extensions/terminal-agent-state.ts"
    static let usersExtension = "// the user's own extension\n"

    /// Terminal's link from a build since moved — dangling, naming the
    /// resource exactly, so Terminal's to replace — at Pi's destination.
    func staleTerminalLinkForPi() throws {
        try folder(".pi/agent/extensions")
        let stale = root.appendingPathComponent("old-build/AgentIntegrations/pi/terminal-agent-state.pi.txt").path
        #expect(symlink(stale, home.appendingPathComponent(Self.piExtension).path) == 0)
    }

    /// Writes the user's file at `url`, as another program would: new, at
    /// the name the installer just vacated.
    func createUsersFile(at url: URL) {
        let file = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o644)
        #expect(file >= 0, "the name was not vacated: \(url.path)")
        guard file >= 0 else { return }
        let bytes = Array(Self.usersExtension.utf8)
        #expect(Glibc.write(file, bytes, bytes.count) == bytes.count)
        close(file)
    }

    @Test func aFileMadeWhereTheOldLinkWasMovedAwayIsNeverReplaced() throws {
        try staleTerminalLinkForPi()
        let source = try #require(AgentIntegrationLink.pi.source(in: RepositoryResources.integrations))
        let destination = AgentIntegrationLink.pi.destination(home: home, variables: [:])
        let journal = AgentInstallJournal()
        var vacated: [String] = []
        journal.vacated = { url in
            vacated.append(url.path)
            self.createUsersFile(at: url)
        }

        #expect(throws: AgentIntegrationError(AgentText.notManaged(destination.path))) {
            try AgentIntegrationLinks.replace(
                destination, with: source, kind: .pi, home: home,
                root: AgentIntegrationLink.pi.root(home: home, variables: [:]), journal: journal
            )
        }
        journal.rollBack()

        #expect(vacated == [destination.path])
        #expect(kind(Self.piExtension) == .file)
        #expect(read(Self.piExtension) == Self.usersExtension)
        // Terminal's old link is not lost either: it waits under its hidden
        // name, and the staged link is gone.
        #expect(leftovers().count == 1)
        #expect(leftovers().allSatisfy { $0.contains("terminal-backup") })
    }

    /// Taking an enable back puts Terminal's earlier link back under its
    /// name once the new one is moved away — never over a file made there
    /// in between.
    @Test func takingBackAnEnableNeverPutsTheOldLinkOverANewFile() throws {
        try staleTerminalLinkForPi()
        let source = try #require(AgentIntegrationLink.pi.source(in: RepositoryResources.integrations))
        let destination = AgentIntegrationLink.pi.destination(home: home, variables: [:])
        let journal = AgentInstallJournal()
        try AgentIntegrationLinks.replace(
            destination, with: source, kind: .pi, home: home,
            root: AgentIntegrationLink.pi.root(home: home, variables: [:]), journal: journal
        )
        #expect(target(Self.piExtension) == source.path)

        journal.vacated = { url in self.createUsersFile(at: url) }
        journal.rollBack()

        #expect(kind(Self.piExtension) == .file)
        #expect(read(Self.piExtension) == Self.usersExtension)
        // The kept link and the one taken away, both under hidden names.
        #expect(leftovers().count == 2)
    }

    /// A folder renamed over an empty folder replaces it; a skill folder
    /// staged for an update must not, when another program has just made
    /// one at the name.
    @Test func anEmptyFolderMadeWhereTheOldSkillWasMovedAwayStays() throws {
        let older = try olderBuild()
        try folder(".claude")
        let url = AgentSkillLinks.destination(.claude, home: home)
        try AgentSkillLinks.replace(
            url, sources: try #require(AgentSkillLinks.sourceFiles(in: older.skill)), expecting: .missing, home: home
        )
        let sources = try #require(AgentSkillLinks.sourceFiles(in: RepositoryResources.skill))
        let previous = AgentSkillLinks.state(of: url, sources: sources)
        #expect(previous == .updateAvailable)
        let journal = AgentInstallJournal()
        journal.vacated = { url in #expect(mkdir(url.path, 0o755) == 0) }

        #expect(throws: AgentIntegrationError.self) {
            try AgentSkillLinks.replace(url, sources: sources, expecting: previous, home: home, journal: journal)
        }
        journal.rollBack()

        #expect(AgentFileSystem.kind(url) == .directory)
        #expect(try FileManager.default.contentsOfDirectory(atPath: url.path).isEmpty)
    }

    // MARK: - The rename itself

    /// A fresh folder of its own, opened as the installer opens one.
    func renameFolder() throws -> (AgentDirectory, URL) {
        let url = root.appendingPathComponent("renames-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return (try #require(AgentDirectory.open(url)), url)
    }

    func contents(_ url: URL) -> String? {
        (try? Data(contentsOf: url)).map { String(decoding: $0, as: UTF8.self) }
    }

    @Test func aRenameOntoATakenNameIsRefusedAndMovesNothing() throws {
        let (folder, url) = try renameFolder()
        try "ours".write(to: url.appendingPathComponent("from"), atomically: false, encoding: .utf8)
        try "theirs".write(to: url.appendingPathComponent("to"), atomically: false, encoding: .utf8)
        try FileManager.default.createDirectory(at: url.appendingPathComponent("empty"), withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: url.appendingPathComponent("folder"), withIntermediateDirectories: false)

        #expect(throws: AgentIntegrationError.self) { try folder.rename("from", "to") }
        #expect(contents(url.appendingPathComponent("from")) == "ours")
        #expect(contents(url.appendingPathComponent("to")) == "theirs")
        // A folder over an empty folder, which a plain rename allows.
        #expect(throws: AgentIntegrationError.self) { try folder.rename("folder", "empty") }
        #expect(folder.kind("folder") == .directory)

        try folder.rename("from", "free")
        #expect(folder.kind("from") == nil)
        #expect(contents(url.appendingPathComponent("free")) == "ours")
    }

    /// Where the filesystem has no `RENAME_NOREPLACE`: a file or link is
    /// linked under the new name, which refuses a taken one as well, and a
    /// folder is refused.
    @Test func withoutTheFlagAFileOrLinkIsLinkedAndAFolderRefused() throws {
        let (folder, url) = try renameFolder()
        try "ours".write(to: url.appendingPathComponent("from"), atomically: false, encoding: .utf8)
        try "theirs".write(to: url.appendingPathComponent("to"), atomically: false, encoding: .utf8)
        #expect(symlink("/nonexistent/target", url.appendingPathComponent("link").path) == 0)
        try FileManager.default.createDirectory(at: url.appendingPathComponent("folder"), withIntermediateDirectories: false)

        #expect(throws: AgentIntegrationError.self) { try folder.renameByLinking("from", "to") }
        #expect(contents(url.appendingPathComponent("from")) == "ours")
        #expect(contents(url.appendingPathComponent("to")) == "theirs")

        try folder.renameByLinking("from", "free")
        #expect(folder.kind("from") == nil)
        #expect(contents(url.appendingPathComponent("free")) == "ours")

        try folder.renameByLinking("link", "moved-link")
        #expect(folder.kind("link") == nil)
        #expect(folder.kind("moved-link") == .link)
        #expect(AgentFileSystem.linkTarget(url.appendingPathComponent("moved-link"))?.path == "/nonexistent/target")

        #expect(throws: AgentIntegrationError.self) { try folder.renameByLinking("folder", "moved-folder") }
        #expect(folder.kind("folder") == .directory)
        #expect(folder.kind("moved-folder") == nil)
    }
}
