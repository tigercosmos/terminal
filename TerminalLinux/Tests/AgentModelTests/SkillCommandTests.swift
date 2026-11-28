//
//  SkillCommandTests.swift
//  TerminalLinux
//
//  `terminal +agent skill status|install|uninstall` as `AgentSkillCommand`
//  carries them out, in a temporary home of each test's own, with the
//  repository's skill as the app's.
//

#if canImport(Glibc)
import Glibc
#endif
import Foundation
import TerminalCore
import Testing

@testable import AgentModel

struct SkillCommandTests {
    let root = temporaryDirectory("skill-command")
    var home: URL { root.appendingPathComponent("home", isDirectory: true) }
    let universal = ".agents/skills/terminal-automation"
    let claude = ".claude/skills/terminal-automation"
    let all = KeroAutomationSkill.Destination.allCases

    init() throws {
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }

    func install(force: Bool = false, _ destinations: [KeroAutomationSkill.Destination]? = nil) throws -> [AgentSkillCommand.Result] {
        try AgentSkillCommand.install(destinations ?? all, force: force, skillDirectory: RepositoryResources.skill, home: home)
    }

    func uninstall(force: Bool = false, _ destinations: [KeroAutomationSkill.Destination]? = nil) throws -> [AgentSkillCommand.Result] {
        try AgentSkillCommand.uninstall(destinations ?? all, force: force, skillDirectory: RepositoryResources.skill, home: home)
    }

    func kind(_ path: String) -> AgentFileSystem.Kind? { AgentFileSystem.kind(home.appendingPathComponent(path)) }

    func read(_ path: String) -> String? {
        (try? Data(contentsOf: home.appendingPathComponent(path))).map { String(decoding: $0, as: UTF8.self) }
    }

    func target(_ path: String) -> String? {
        try? FileManager.default.destinationOfSymbolicLink(atPath: home.appendingPathComponent(path).path)
    }

    func write(_ path: String, _ text: String) throws {
        let url = home.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    func message(_ body: () throws -> Void) -> String? {
        do {
            try body()
            return nil
        } catch {
            return "\(error)"
        }
    }

    // MARK: - As on macOS

    @Test func installStatusAndUninstallReadAsOnMacOS() throws {
        let fresh = try install()
        #expect(fresh.map(\.previousState) == [.missing, .missing])
        #expect(fresh.map(\.state) == [.current, .current])
        #expect(target("\(universal)/SKILL.md") == RepositoryResources.skill.appendingPathComponent("SKILL.md").path)
        #expect(kind("\(claude)/.terminal-managed.json") == .file)

        let again = try install()
        #expect(again.map(\.previousState) == [.current, .current])
        let status = try AgentSkillCommand.status([.claude, .claude], skillDirectory: RepositoryResources.skill, home: home)
        #expect(status.map(\.destination) == [.claude])
        #expect(status.map(\.state) == [.current])

        let removed = try uninstall([.universal])
        #expect(removed.map(\.previousState) == [.current])
        #expect(removed.map(\.state) == [.missing])
        #expect(removed.map(\.leftInPlace) == [[]])
        #expect(kind(universal) == nil)
        #expect(kind(".agents/skills") == .directory, "the folders above the skill stay, as on macOS")
        #expect(kind(claude) == .directory, "only the destination asked for")
    }

    @Test func aFolderMatchingTheBundleWithoutAManifestNeedsForceToRemove() throws {
        _ = try install([.claude])
        #expect(unlink(home.appendingPathComponent("\(claude)/.terminal-managed.json").path) == 0)
        #expect(try AgentSkillCommand.status([.claude], skillDirectory: RepositoryResources.skill, home: home)
            .map(\.state) == [.unmanaged])
        #expect(message { _ = try uninstall([.claude]) }
            == "The skill at \(home.path)/\(claude) is not safely managed by Terminal. Re-run with --force to remove it.")
        #expect(kind("\(claude)/SKILL.md") == .link)
        #expect(try uninstall(force: true, [.claude]).map(\.state) == [.missing])
        #expect(kind(claude) == nil)
    }

    @Test func aMissingBundleIsSaid() {
        let empty = root.appendingPathComponent("no-skill", isDirectory: true)
        #expect(throws: AgentIntegrationError(AgentText.integrationsMissing)) {
            try AgentSkillCommand.install(all, force: true, skillDirectory: empty, home: home)
        }
        #expect(kind(".agents") == nil)
    }

    // MARK: - The user's files

    /// macOS's `--force` replaces and removes the folder as a whole, the
    /// user's file with it.
    @Test func aFileOfTheUsersInTheSkillFolderSurvivesInstallForceAndUninstall() throws {
        _ = try install()
        try write("\(universal)/notes.txt", "mine")
        try write("\(universal)/agents/extra.yaml", "mine too")

        #expect(message { _ = try install() }
            == "The skill at \(home.path)/\(universal) has local changes. Re-run with --force to replace it.")
        #expect(read("\(universal)/notes.txt") == "mine")

        // The user's copy of SKILL.md is one of the installer's entries:
        // `--force` replaces it, as it says.
        #expect(unlink(home.appendingPathComponent("\(universal)/SKILL.md").path) == 0)
        try write("\(universal)/SKILL.md", "edited")
        let forced = try install(force: true)
        #expect(forced.map(\.previousState) == [.modified, .current])
        #expect(forced.map(\.state) == [.modified, .current], "the folder still holds more than Terminal's")
        #expect(forced[0].leftInPlace == ["agents/extra.yaml", "notes.txt"])
        #expect(target("\(universal)/SKILL.md") == RepositoryResources.skill.appendingPathComponent("SKILL.md").path)
        #expect(kind("\(universal)/.terminal-managed.json") == .file)
        #expect(read("\(universal)/notes.txt") == "mine")
        #expect(read("\(universal)/agents/extra.yaml") == "mine too")
        let names = try FileManager.default.contentsOfDirectory(atPath: home.appendingPathComponent(universal).path)
        #expect(!names.contains { $0.contains("terminal-staging") }, "no staged entry left: \(names)")

        #expect(message { _ = try uninstall() }
            == "The skill at \(home.path)/\(universal) is not safely managed by Terminal. Re-run with --force to remove it.")
        #expect(kind("\(universal)/SKILL.md") == .link)

        let removed = try uninstall(force: true)
        #expect(removed.map(\.previousState) == [.modified, .current])
        #expect(removed.map(\.state) == [.modified, .missing])
        #expect(removed[0].leftInPlace == ["agents/extra.yaml", "notes.txt"])
        #expect(read("\(universal)/notes.txt") == "mine")
        #expect(read("\(universal)/agents/extra.yaml") == "mine too")
        #expect(kind("\(universal)/SKILL.md") == nil)
        #expect(kind("\(universal)/agents/openai.yaml") == nil)
        #expect(kind("\(universal)/.terminal-managed.json") == nil)
        #expect(kind(claude) == nil)

        // Once the user's files are gone, the folder is Terminal's to take.
        #expect(unlink(home.appendingPathComponent("\(universal)/agents/extra.yaml").path) == 0)
        #expect(unlink(home.appendingPathComponent("\(universal)/notes.txt").path) == 0)
        #expect(try uninstall(force: true).map(\.state) == [.missing, .missing])
        #expect(kind(universal) == nil)
    }

    @Test func aFolderWhereTheInstallerWritesAFileStopsForceAndStays() throws {
        try write("\(universal)/SKILL.md/inside.txt", "mine")
        #expect(message { _ = try install(force: true) }
            == "\(home.path)/\(universal)/SKILL.md is not managed by Terminal, so it was left as it is.")
        #expect(kind(claude) == nil, "refused before anything was written")
        #expect(read("\(universal)/SKILL.md/inside.txt") == "mine")

        let removed = try uninstall(force: true)
        #expect(removed[0].leftInPlace == ["SKILL.md"])
        #expect(read("\(universal)/SKILL.md/inside.txt") == "mine")
    }

    @Test func anAgentsFolderThatIsALinkIsNeverWrittenOrRemovedThrough() throws {
        try write("elsewhere/openai.yaml", "mine")
        try FileManager.default.createDirectory(at: home.appendingPathComponent(universal), withIntermediateDirectories: true)
        #expect(symlink(home.appendingPathComponent("elsewhere").path, home.appendingPathComponent("\(universal)/agents").path) == 0)

        #expect(throws: AgentIntegrationError.self) { _ = try install(force: true) }
        _ = try uninstall(force: true)
        #expect(read("elsewhere/openai.yaml") == "mine")
        #expect(kind("\(universal)/agents") == .link)
    }

    @Test func aSkillFolderThatIsALinkIsRefusedEvenWithForce() throws {
        _ = try install([.universal])
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".claude/skills"), withIntermediateDirectories: true)
        #expect(symlink(home.appendingPathComponent(universal).path, home.appendingPathComponent(claude).path) == 0)

        let refusal = "\(home.path)/\(claude) is not a folder, so Terminal did not replace or remove it."
        #expect(message { _ = try install(force: true) } == refusal)
        #expect(message { _ = try uninstall(force: true) } == refusal)
        #expect(kind(claude) == .link)
        #expect(kind("\(universal)/SKILL.md") == .link)
    }

    @Test func aSkillsFolderLinkedOutOfTheHomeIsRefused() throws {
        let outside = root.appendingPathComponent("outside/skills", isDirectory: true)
        try FileManager.default.createDirectory(
            at: outside.appendingPathComponent("terminal-automation"), withIntermediateDirectories: true
        )
        try Data("theirs".utf8).write(to: outside.appendingPathComponent("terminal-automation/SKILL.md"))
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".agents"), withIntermediateDirectories: true)
        #expect(symlink(outside.path, home.appendingPathComponent(".agents/skills").path) == 0)

        let refusal = "\(home.path)/\(universal) leads outside your home folder, so Terminal did not change it."
        for force in [false, true] {
            #expect(message { _ = try install(force: force) } == refusal)
            #expect(message { _ = try uninstall(force: force) } == refusal)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: outside.appendingPathComponent("terminal-automation").path)
            == ["SKILL.md"])
        #expect(kind(".claude") == nil, "refused before anything was written")
    }

    // MARK: - What the command reaches

    /// The `terminal` command, and everything else on Linux, reaches
    /// TerminalCore's skill code only for what neither writes nor deletes:
    /// its names, its types, and the bundled skill's path and text.
    /// `install`, `uninstall`, `replaceSkill` and `removeSkill` end in
    /// `FileManager.removeItem` on the whole skill folder.
    @Test func nothingOnLinuxReachesTerminalCoresSkillRemoval() throws {
        let sources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources", isDirectory: true)
        let allowed: Set<String> = [
            "name", "Destination", "InstallationState", "SkillError", "bundledSkillURL", "bundledSkillText",
            "destinations",
        ]
        let reference = try NSRegularExpression(pattern: #"KeroAutomationSkill\s*\.\s*(\w+)"#)
        var reached: [String] = []
        var cliReferences = 0
        let files = FileManager.default.enumerator(atPath: sources.path)
        while let path = files?.nextObject() as? String {
            guard path.hasSuffix(".swift") else { continue }
            // Code only: comments name what this replaces.
            let text = try String(contentsOf: sources.appendingPathComponent(path), encoding: .utf8)
                .components(separatedBy: "\n")
                .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
                .joined(separator: "\n")
            let range = NSRange(text.startIndex..., in: text)
            for match in reference.matches(in: text, range: range) {
                guard let member = Range(match.range(at: 1), in: text).map({ String(text[$0]) }) else { continue }
                if path.hasPrefix("terminal-cli/") { cliReferences += 1 }
                if !allowed.contains(member) { reached.append("\(path): KeroAutomationSkill.\(member)") }
            }
            // Also through a name it might be given.
            for entry in ["replaceSkill(", "removeSkill("] where text.contains(entry) {
                reached.append("\(path): \(entry)")
            }
        }
        #expect(cliReferences > 3, "the scan read the `terminal` command (\(cliReferences) references)")
        #expect(reached.isEmpty, "TerminalCore's skill install or removal reached:\n\(reached.joined(separator: "\n"))")
    }
}
