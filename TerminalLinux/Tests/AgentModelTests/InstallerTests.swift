//
//  InstallerTests.swift
//  TerminalLinux
//
//  Every test works in a temporary home of its own, with the repository's
//  integration files as the app's resources. Nothing here reads or writes
//  the real home, and nothing runs the real `codex`.
//

#if canImport(Glibc)
import Glibc
#endif
import Foundation
import TerminalCore
import Testing

@testable import AgentModel

/// Records the `codex` invocations instead of running them.
final class CodexRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var calls: [[String]] = []
    var status: Int32 = 0

    func record(_ arguments: [String]) -> CodexIntegration.Outcome {
        lock.lock()
        defer { lock.unlock() }
        calls.append(arguments)
        return CodexIntegration.Outcome(status: status, output: status == 0 ? "" : "line 1\nline 2\nboom")
    }

    var invocations: [[String]] {
        lock.lock()
        defer { lock.unlock() }
        return calls
    }
}

@MainActor
struct InstallerTests {
    let root = temporaryDirectory("install")
    var home: URL { root.appendingPathComponent("home", isDirectory: true) }
    let recorder = CodexRecorder()

    func integrations(
        variables: [String: String] = [:], codexOnPath: Bool = true,
        integrationsDirectory: URL = RepositoryResources.integrations, skillDirectory: URL = RepositoryResources.skill
    ) -> AgentIntegrations {
        try? FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let locations = AgentIntegrations.Locations(
            homeURL: home, variables: variables,
            integrationsDirectory: integrationsDirectory, skillDirectory: skillDirectory,
            codexMarketplace: root.appendingPathComponent("data/terminal/codex-marketplace", isDirectory: true)
        )
        let bin = root.appendingPathComponent("bin", isDirectory: true)
        if codexOnPath {
            try? FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
            FileManager.default.createFile(
                atPath: bin.appendingPathComponent("codex").path, contents: Data("#!/bin/false\n".utf8),
                attributes: [.posixPermissions: 0o755]
            )
        }
        let recorder = recorder
        let codex = CodexIntegration(
            homeURL: home, variables: variables,
            bundledHooks: try? KeroCodexPlugin.bundledHooks(bundle: Bundle(path: RepositoryResources.integrations.path)!),
            marketplace: locations.codexMarketplace,
            loginShellPath: { bin.path },
            run: { _, arguments, _, _ in recorder.record(arguments) }
        )
        return AgentIntegrations(locations: locations, codex: codex)
    }

    func folder(_ path: String) throws {
        try FileManager.default.createDirectory(at: home.appendingPathComponent(path), withIntermediateDirectories: true)
    }

    func write(_ path: String, _ text: String) throws {
        let url = home.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    func read(_ path: String) -> String? {
        (try? Data(contentsOf: home.appendingPathComponent(path))).map { String(decoding: $0, as: UTF8.self) }
    }

    func kind(_ path: String) -> AgentFileSystem.Kind? { AgentFileSystem.kind(home.appendingPathComponent(path)) }

    func target(_ path: String) -> String? {
        try? FileManager.default.destinationOfSymbolicLink(atPath: home.appendingPathComponent(path).path)
    }

    /// Every path under the home, for before-and-after comparisons.
    func tree() -> [String] {
        let enumerator = FileManager.default.enumerator(atPath: home.path)
        var paths: [String] = []
        while let next = enumerator?.nextObject() as? String { paths.append(next) }
        return paths.sorted()
    }

    static let claudePlugin = ".claude/skills/terminal-agent-state/.claude-plugin/plugin.json"
    static let openCodePlugin = ".config/opencode/plugins/terminal-agent-state.js"

    @Test func installLinksWhereAgentsAreSetUpAndLeavesTheUsersFilesAlone() async throws {
        try write(".claude/settings.json", #"{"theme":"dark"}"#)
        try write(".claude/skills/my-skill/SKILL.md", "mine")
        try folder(".config/opencode")
        let installer = integrations()
        try installer.setEnabled(true)

        #expect(kind(Self.claudePlugin) == .link)
        #expect(target(Self.claudePlugin)?.hasSuffix("AgentIntegrations/claude/terminal-agent-state.claude.json") == true)
        #expect(read(Self.claudePlugin)?.contains("TERMINAL_INTEGRATION_ID=claude") == true)
        #expect(kind(Self.openCodePlugin) == .link)
        // No folder, no install: Grok, Pi and Codex are not set up here.
        #expect(kind(".grok") == nil)
        #expect(kind(".pi") == nil)
        // The skill, into both destinations, with its manifest.
        for folder in [".agents/skills/terminal-automation", ".claude/skills/terminal-automation"] {
            #expect(kind("\(folder)/SKILL.md") == .link)
            #expect(kind("\(folder)/agents/openai.yaml") == .link)
            #expect(kind("\(folder)/.terminal-managed.json") == .file)
            #expect(read("\(folder)/SKILL.md")?.contains("name: terminal-automation") == true)
        }
        // The user's own files are as they were.
        #expect(read(".claude/settings.json") == #"{"theme":"dark"}"#)
        #expect(read(".claude/skills/my-skill/SKILL.md") == "mine")
        await installer.waitForCodex()
        #expect(recorder.invocations.isEmpty)
        #expect(installer.codexProblem == nil)

        // TerminalCore's reading of the same folder — what `terminal +agent
        // skill status` reports — agrees it is Terminal's and current.
        let states = try KeroAutomationSkill.status(
            destinations: KeroAutomationSkill.Destination.allCases,
            bundle: Bundle(path: RepositoryResources.skill.path)!, homeURL: home
        )
        #expect(states.map(\.state) == [.current, .current])
    }

    @Test func aSecondInstallChangesNothing() throws {
        try folder(".claude")
        try folder(".grok")
        let installer = integrations()
        try installer.setEnabled(true)
        let before = tree()
        let manifest = read(".claude/skills/terminal-automation/.terminal-managed.json")
        var first = stat()
        lstat(home.appendingPathComponent(Self.claudePlugin).path, &first)
        try installer.setEnabled(true)
        installer.reconcile(enabled: true)
        var second = stat()
        lstat(home.appendingPathComponent(Self.claudePlugin).path, &second)
        #expect(tree() == before)
        #expect(first.st_ino == second.st_ino)
        #expect(read(".claude/skills/terminal-automation/.terminal-managed.json") == manifest)
        #expect(!tree().contains { $0.contains("terminal-staging") || $0.contains("terminal-backup") })
    }

    @Test func aFileOfTheUsersAtTheDestinationStopsEverything() throws {
        try folder(".claude")
        try write(Self.openCodePlugin, "// my own plugin")
        let before = tree()
        let installer = integrations()
        #expect(throws: AgentIntegrationError.self) { try installer.setEnabled(true) }
        // All or nothing: not even the skill or Claude's plugin was written.
        #expect(tree() == before)
        #expect(read(Self.openCodePlugin) == "// my own plugin")
    }

    @Test func aFolderOfThePluginsNameHoldingAnythingElseIsTheUsers() throws {
        try write(".claude/skills/terminal-agent-state/notes.md", "mine")
        let before = tree()
        #expect(throws: AgentIntegrationError.self) { try integrations().setEnabled(true) }
        #expect(tree() == before)
    }

    @Test func aSkillFolderTheUserChangedIsNeitherReplacedNorRemoved() throws {
        try folder(".claude")
        let installer = integrations()
        try installer.setEnabled(true)
        try write(".agents/skills/terminal-automation/extra.md", "mine")
        #expect(throws: AgentIntegrationError.self) { try installer.setEnabled(true) }
        #expect(throws: AgentIntegrationError.self) { try installer.setEnabled(false) }
        #expect(read(".agents/skills/terminal-automation/extra.md") == "mine")
        #expect(kind(".agents/skills/terminal-automation/SKILL.md") == .link)
        // The removal refused before touching anything else either.
        #expect(kind(Self.claudePlugin) == .link)
    }

    @Test func uninstallRemovesOnlyTerminalsEntriesFileByFile() throws {
        try write(".claude/settings.json", "{}")
        try write(".claude/skills/my-skill/SKILL.md", "mine")
        try folder(".config/opencode/plugins")
        try write(".config/opencode/plugins/other.js", "// theirs")
        try folder(".pi/agent")
        let installer = integrations()
        try installer.setEnabled(true)
        #expect(kind(".pi/agent/extensions/terminal-agent-state.ts") == .link)
        try installer.setEnabled(false)

        #expect(kind(Self.claudePlugin) == nil)
        // The link-only folders went with the link: an empty plugin folder
        // would read as a broken plugin.
        #expect(kind(".claude/skills/terminal-agent-state") == nil)
        #expect(kind(".claude/skills/terminal-automation") == nil)
        #expect(kind(".agents/skills/terminal-automation") == nil)
        #expect(kind(Self.openCodePlugin) == nil)
        #expect(kind(".pi/agent/extensions/terminal-agent-state.ts") == nil)
        // Everything of the user's stays, folders included.
        #expect(read(".claude/settings.json") == "{}")
        #expect(read(".claude/skills/my-skill/SKILL.md") == "mine")
        #expect(read(".config/opencode/plugins/other.js") == "// theirs")
        #expect(kind(".pi/agent/extensions") == .directory)
        // And a second removal has nothing to do.
        try installer.setEnabled(false)
    }

    @Test func aConfigLinkedOutsideTheHomeIsRefused() throws {
        let outside = root.appendingPathComponent("outside/claude", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        #expect(symlink(outside.path, home.appendingPathComponent(".claude").path) == 0)
        let installer = integrations()
        #expect {
            try installer.setEnabled(true)
        } throws: { error in
            (error as? AgentIntegrationError)?.message.contains("outside your home") == true
        }
        // Nothing was written behind the link, or anywhere else.
        #expect(try FileManager.default.contentsOfDirectory(atPath: outside.path).isEmpty)
        #expect(kind(".agents") == nil)
    }

    @Test func aSkillsFolderLinkedOutsideTheHomeIsRefused() throws {
        let outside = root.appendingPathComponent("outside/agents", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        #expect(symlink(outside.path, home.appendingPathComponent(".agents").path) == 0)
        #expect(throws: AgentIntegrationError.self) { try integrations().setEnabled(true) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: outside.path).isEmpty)
    }

    @Test func aConfigLinkedWithinTheHomeIsFollowed() throws {
        try folder("dotfiles/claude")
        #expect(symlink(home.appendingPathComponent("dotfiles/claude").path, home.appendingPathComponent(".claude").path) == 0)
        try integrations().setEnabled(true)
        #expect(kind("dotfiles/claude/skills/terminal-agent-state/.claude-plugin/plugin.json") == .link)
    }

    @Test func aLinkLeftDanglingByAMovedAppIsRepaired() throws {
        try folder(".grok/hooks")
        let stale = root.appendingPathComponent("old-build/AgentIntegrations/grok/terminal-agent-state.grok.json")
        #expect(symlink(stale.path, home.appendingPathComponent(".grok/hooks/terminal-agent-state.json").path) == 0)
        try integrations().setEnabled(true)
        #expect(target(".grok/hooks/terminal-agent-state.json") == RepositoryResources.integrations
            .appendingPathComponent("grok/terminal-agent-state.grok.json").path)
    }

    @Test func variablesMoveTheAgentsFolders() throws {
        let claude = root.appendingPathComponent("home/elsewhere/claude", isDirectory: true)
        try FileManager.default.createDirectory(at: claude, withIntermediateDirectories: true)
        let xdg = root.appendingPathComponent("home/xdg", isDirectory: true)
        try FileManager.default.createDirectory(at: xdg.appendingPathComponent("opencode"), withIntermediateDirectories: true)
        try integrations(variables: ["CLAUDE_CONFIG_DIR": claude.path, "XDG_CONFIG_HOME": xdg.path]).setEnabled(true)
        #expect(kind("elsewhere/claude/skills/terminal-agent-state/.claude-plugin/plugin.json") == .link)
        #expect(kind("xdg/opencode/plugins/terminal-agent-state.js") == .link)
        #expect(kind(".claude") == .directory) // the skill's own destination
    }

    /// The checks pass, the skill and Pi's link are written, and then
    /// OpenCode's folder turns out read-only. Settings stays off, so nothing
    /// of the attempt may stay either: agents would still find the skill.
    @Test func anEnableThatFailsPartWayTakesBackWhatItWrote() throws {
        try write(".pi/agent/settings.json", "{}")
        try folder(".config/opencode")
        try write(".agents/notes.md", "mine")
        let before = tree()
        let openCode = home.appendingPathComponent(".config/opencode")
        #expect(chmod(openCode.path, 0o555) == 0)
        defer { chmod(openCode.path, 0o755) }
        let installer = integrations()
        #expect(throws: (any Error).self) { try installer.setEnabled(true) }
        #expect(tree() == before)
        #expect(read(".pi/agent/settings.json") == "{}")
        #expect(read(".agents/notes.md") == "mine")

        // Once the folder can be written, the same attempt goes through.
        chmod(openCode.path, 0o755)
        try installer.setEnabled(true)
        #expect(kind(Self.openCodePlugin) == .link)
        #expect(kind(".pi/agent/extensions/terminal-agent-state.ts") == .link)
        #expect(kind(".agents/skills/terminal-automation/SKILL.md") == .link)
    }

    /// What was already Terminal's before the attempt stays: taking back
    /// is only of what this attempt added.
    @Test func aFailedEnableKeepsWhatWasInstalledBefore() throws {
        try folder(".pi/agent")
        let installer = integrations()
        try installer.setEnabled(true)
        try folder(".config/opencode")
        let before = tree()
        let openCode = home.appendingPathComponent(".config/opencode")
        #expect(chmod(openCode.path, 0o555) == 0)
        defer { chmod(openCode.path, 0o755) }
        #expect(throws: (any Error).self) { try installer.setEnabled(true) }
        #expect(tree() == before)
        #expect(kind(".claude/skills/terminal-automation/SKILL.md") == .link)
        #expect(kind(".pi/agent/extensions/terminal-agent-state.ts") == .link)
    }

    /// A folder on the way became a link out of the home after the checks
    /// passed: each write checks again, and nothing lands outside.
    @Test func aFolderLinkedOutsideAfterTheChecksIsRefusedAtTheWrite() throws {
        try folder(".config/opencode")
        let outside = root.appendingPathComponent("outside/plugins", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let source = try #require(AgentIntegrationLink.opencode.source(in: RepositoryResources.integrations))
        let destination = AgentIntegrationLink.opencode.destination(home: home, variables: [:])
        let openCode = AgentIntegrationLink.opencode.root(home: home, variables: [:])
        try AgentIntegrationLinks.preflightInstall(sources: RepositoryResources.integrations, home: home, variables: [:])
        // Swapped in after the preflight, before the write.
        #expect(symlink(outside.path, home.appendingPathComponent(".config/opencode/plugins").path) == 0)
        #expect(throws: AgentIntegrationError.self) {
            try AgentIntegrationLinks.replace(destination, with: source, kind: .opencode, home: home, root: openCode)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: outside.path).isEmpty)

        // The skill's writes are checked the same way.
        let skills = root.appendingPathComponent("outside/skills", isDirectory: true)
        try FileManager.default.createDirectory(at: skills, withIntermediateDirectories: true)
        try folder(".agents")
        #expect(symlink(skills.path, home.appendingPathComponent(".agents/skills").path) == 0)
        let sources = try #require(AgentSkillLinks.sourceFiles(in: RepositoryResources.skill))
        #expect(throws: AgentIntegrationError.self) {
            try AgentSkillLinks.replace(
                AgentSkillLinks.destination(.universal, home: home), sources: sources, expecting: .missing, home: home
            )
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: skills.path).isEmpty)
    }

    /// The app's resources copied elsewhere: what an older build, since
    /// moved, installed from.
    func olderBuild() throws -> (integrations: URL, skill: URL) {
        let build = root.appendingPathComponent("older-build", isDirectory: true)
        let integrations = build.appendingPathComponent("AgentIntegrations", isDirectory: true)
        let skill = build.appendingPathComponent("Skills/terminal-automation", isDirectory: true)
        try FileManager.default.createDirectory(at: skill.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: RepositoryResources.integrations, to: integrations)
        try FileManager.default.copyItem(at: RepositoryResources.skill, to: skill)
        return (integrations, skill)
    }

    /// Hidden names the installer stages, keeps or parks entries under.
    func leftovers() -> [String] {
        tree().filter { path in
            ["terminal-staging", "terminal-backup", "terminal-removing"].contains { path.contains($0) }
        }
    }

    /// An enable that updates what an older build installed fails at the
    /// third destination, Pi's folder turning out read-only: the two skill
    /// folders it had already updated are put back as they were, byte for
    /// byte, so the setting left off leaves nothing changed.
    @Test func aFailedUpdatePutsBackTheSkillFoldersItReplaced() throws {
        try folder(".pi/agent")
        let older = try olderBuild()
        try integrations(integrationsDirectory: older.integrations, skillDirectory: older.skill).setEnabled(true)
        let skills = [".agents/skills/terminal-automation", ".claude/skills/terminal-automation"]
        let snapshot = { (folder: String) -> [String?] in
            [self.read("\(folder)/.terminal-managed.json"), self.target("\(folder)/SKILL.md"),
             self.target("\(folder)/agents/openai.yaml")]
        }
        let previous = skills.map(snapshot)
        #expect(previous.allSatisfy { $0[1] == older.skill.appendingPathComponent("SKILL.md").path })
        let pi = ".pi/agent/extensions/terminal-agent-state.ts"
        let piTarget = target(pi)
        let before = tree()
        let extensions = home.appendingPathComponent(".pi/agent/extensions")
        #expect(chmod(extensions.path, 0o555) == 0)
        defer { chmod(extensions.path, 0o755) }

        let installer = integrations()
        #expect(throws: (any Error).self) { try installer.setEnabled(true) }
        #expect(skills.map(snapshot) == previous)
        #expect(target(pi) == piTarget)
        #expect(tree() == before)

        // Once the folder can be written, the update goes through, and no
        // kept copy stays behind.
        chmod(extensions.path, 0o755)
        try installer.setEnabled(true)
        for folder in skills {
            #expect(target("\(folder)/SKILL.md") == RepositoryResources.skill.appendingPathComponent("SKILL.md").path)
        }
        #expect(target(pi)?.hasPrefix(RepositoryResources.integrations.path) == true)
        #expect(leftovers().isEmpty)
    }

    /// The same for the integrations: Pi's a copy of Terminal's file,
    /// OpenCode's a link left by a moved app; Grok's folder then refuses the
    /// write. Both come back as they were.
    @Test func aFailedUpdatePutsBackTheLinksAndCopiesItReplaced() throws {
        let pi = ".pi/agent/extensions/terminal-agent-state.ts"
        let copy = "// TERMINAL_INTEGRATION_ID=pi\n// copied by hand\n"
        try write(pi, copy)
        try folder(".config/opencode/plugins")
        let stale = root.appendingPathComponent("old-build/AgentIntegrations/opencode/terminal-agent-state.js").path
        #expect(symlink(stale, home.appendingPathComponent(Self.openCodePlugin).path) == 0)
        try folder(".grok/hooks")
        let before = tree()
        let hooks = home.appendingPathComponent(".grok/hooks")
        #expect(chmod(hooks.path, 0o555) == 0)
        defer { chmod(hooks.path, 0o755) }

        let installer = integrations()
        #expect(throws: (any Error).self) { try installer.setEnabled(true) }
        #expect(kind(pi) == .file)
        #expect(read(pi) == copy)
        #expect(target(Self.openCodePlugin) == stale)
        #expect(tree() == before)

        chmod(hooks.path, 0o755)
        try installer.setEnabled(true)
        #expect(kind(pi) == .link)
        #expect(target(Self.openCodePlugin)?.hasPrefix(RepositoryResources.integrations.path) == true)
        #expect(leftovers().isEmpty)
    }

    /// A link out of the home planted at each folder on the way to a
    /// destination in turn — already there when the write starts, or put
    /// there by another program the moment the installer is about to make
    /// that folder. Each folder is opened from the home by descriptor, so
    /// the write is refused there and nothing is made behind the link.
    /// Through the path, as before, a link swapped in for a missing folder
    /// had the rest made outside the home.
    @Test func aLinkPlantedAtAnyFolderOnTheWayIsNeverWrittenThrough() throws {
        let source = try #require(AgentIntegrationLink.claude.source(in: RepositoryResources.integrations))
        let sources = try #require(AgentSkillLinks.sourceFiles(in: RepositoryResources.skill))
        let plugin = [".claude/skills", ".claude/skills/terminal-agent-state", ".claude/skills/terminal-agent-state/.claude-plugin"]
        let skill = [".agents", ".agents/skills"]
        for (levels, isPlugin) in [(plugin, true), (skill, false)] {
            for (index, level) in levels.enumerated() {
                for planting in ["before", "racing"] {
                    let base = root.appendingPathComponent("planted-\(isPlugin)-\(index)-\(planting)")
                    let home = base.appendingPathComponent("home", isDirectory: true)
                    let claude = home.appendingPathComponent(".claude", isDirectory: true)
                    try FileManager.default.createDirectory(at: claude, withIntermediateDirectories: true)
                    for above in levels.prefix(index) {
                        try FileManager.default.createDirectory(
                            at: home.appendingPathComponent(above), withIntermediateDirectories: true
                        )
                    }
                    let outside = base.appendingPathComponent("outside", isDirectory: true)
                    try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
                    let planted = home.appendingPathComponent(level)
                    let journal = AgentInstallJournal()
                    if planting == "before" {
                        #expect(symlink(outside.path, planted.path) == 0)
                    } else {
                        journal.beforeMaking = { url in
                            if url.standardizedFileURL.path == planted.standardizedFileURL.path {
                                #expect(symlink(outside.path, url.path) == 0)
                            }
                        }
                    }

                    #expect(throws: AgentIntegrationError.self, "\(level), \(planting)") {
                        if isPlugin {
                            try AgentIntegrationLinks.replace(
                                AgentIntegrationLink.claude.destination(home: home, variables: [:]), with: source,
                                kind: .claude, home: home, root: claude, journal: journal
                            )
                        } else {
                            try AgentSkillLinks.replace(
                                AgentSkillLinks.destination(.universal, home: home), sources: sources,
                                expecting: .missing, home: home, journal: journal
                            )
                        }
                    }
                    #expect(
                        try FileManager.default.contentsOfDirectory(atPath: outside.path).isEmpty,
                        "made behind the link at \(level), \(planting)"
                    )
                    #expect(AgentFileSystem.kind(planted) == .link)
                }
            }
        }
    }

    @Test func missingResourcesInstallNothing() throws {
        try folder(".claude")
        let locations = AgentIntegrations.Locations(
            homeURL: home, variables: [:], integrationsDirectory: nil, skillDirectory: nil,
            codexMarketplace: root.appendingPathComponent("market")
        )
        let before = tree()
        #expect(throws: AgentIntegrationError.self) { try AgentIntegrations(locations: locations).setEnabled(true) }
        #expect(tree() == before)
    }

    // MARK: - Codex

    @Test func codexIsInstalledThroughItsOwnCommand() async throws {
        try folder(".codex")
        let installer = integrations()
        try installer.setEnabled(true)
        await installer.waitForCodex()
        let marketplace = installer.locations.codexMarketplace
        #expect(recorder.invocations == KeroCodexPlugin.installArguments(marketplace: marketplace))
        #expect(installer.codexProblem == nil)
        let hooks = marketplace.appendingPathComponent("plugins/terminal-agent-state/hooks/hooks.json")
        #expect(FileManager.default.fileExists(atPath: hooks.path))
        // Terminal never writes Codex's own configuration.
        #expect(kind(".codex/config.toml") == nil)

        // Once Codex lists it with this build's hooks, a launch runs nothing.
        try write(".codex/config.toml", "[plugins.\"\(KeroCodexPlugin.pluginID)\"]\nenabled = true\n")
        let cached = home.appendingPathComponent(
            ".codex/plugins/cache/\(KeroCodexPlugin.marketplaceName)/\(KeroCodexPlugin.pluginName)/\(KeroCodexPlugin.version)/hooks/hooks.json"
        )
        try FileManager.default.createDirectory(at: cached.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(contentsOf: hooks).write(to: cached)
        installer.reconcile(enabled: true)
        await installer.waitForCodex()
        #expect(recorder.invocations.count == 2)

        // Turning it off removes the plugin, then Terminal's marketplace.
        try installer.setEnabled(false)
        await installer.waitForCodex()
        #expect(Array(recorder.invocations.suffix(2)) == KeroCodexPlugin.uninstallArguments)
        #expect(!FileManager.default.fileExists(atPath: marketplace.path))
    }

    @Test func aFailingCodexIsReportedNotThrown() async throws {
        try folder(".codex")
        recorder.status = 1
        let installer = integrations()
        try installer.setEnabled(true)
        await installer.waitForCodex()
        #expect(installer.codexProblem?.contains("plugin marketplace add") == true)
        #expect(installer.codexProblem?.contains("boom") == true)
        #expect(recorder.invocations.count == 1)
    }

    @Test func codexMissingFromThePathIsSaid() async throws {
        try folder(".codex")
        let installer = integrations(codexOnPath: false)
        try installer.setEnabled(true)
        await installer.waitForCodex()
        #expect(installer.codexProblem?.contains("could not find the `codex` command") == true)
        #expect(recorder.invocations.isEmpty)
    }
}
