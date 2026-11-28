//
//  AgentIntegrations.swift
//  TerminalLinux
//
//  Ported from `setAIEnabled` and `reconcileAIEnabled` in
//  terminal/AppSettings.swift and from terminal/CodexIntegrationInstaller.swift
//  at c8401e4.
//

#if canImport(Combine)
import Combine
#else
import OpenCombine
#endif
import Foundation
import TerminalCore
import WorkspaceModel

/// "Let coding agents coordinate panes": the automation skill linked into
/// the agents, and their lifecycle integrations — Claude Code's plugin,
/// OpenCode's plugin, Pi's extension and Grok Build's hooks as links, Codex's
/// plugin through its own CLI.
///
/// What it writes, all inside the home it was given (never followed out of
/// it through a link):
/// - `~/.agents/skills/terminal-automation/` and
///   `~/.claude/skills/terminal-automation/` — links to the bundled
///   `SKILL.md` and `agents/openai.yaml`, and `.terminal-managed.json`;
/// - `<claude>/skills/terminal-agent-state/.claude-plugin/plugin.json`,
///   `<opencode>/plugins/terminal-agent-state.js`,
///   `<pi>/extensions/terminal-agent-state.ts`,
///   `<grok>/hooks/terminal-agent-state.json` — one link each, only where
///   that agent's folder already exists;
/// - Codex: a marketplace in Terminal's own data folder, which `codex plugin
///   add` installs from.
///
/// It recognizes its own entries by their marker or manifest, so a second
/// install changes nothing, an install never replaces what the user put
/// there (it refuses, saying where), and an uninstall removes only what is
/// Terminal's — file by file, a folder only when empty.
///
/// It acts only when called: the app calls `setEnabled` when the user flips
/// the setting, and `reconcile` at launch to repair links for a user who
/// has it on. Tests give it a temporary home.
///
/// Ownership: the app owns it. Threading: main actor; Codex's work runs on a
/// background task, one at a time.
public final class AgentIntegrations: nonisolated ObservableObject {
    public struct Locations: Sendable {
        /// The home the agents' folders are under.
        public var homeURL: URL
        /// The variables that move them (`CLAUDE_CONFIG_DIR`, `CODEX_HOME`,
        /// `GROK_HOME`, `PI_CODING_AGENT_DIR`, `XDG_CONFIG_HOME`).
        public var variables: [String: String]
        /// The app's integration files: `claude/`, `codex/`, `grok/`,
        /// `opencode/` and `pi/` in it. Nil when the build has none.
        public var integrationsDirectory: URL?
        /// The folder holding the bundled `SKILL.md`. Nil when absent.
        public var skillDirectory: URL?
        /// Terminal's own folder for the marketplace Codex installs from.
        public var codexMarketplace: URL

        public init(
            homeURL: URL, variables: [String: String], integrationsDirectory: URL?, skillDirectory: URL?,
            codexMarketplace: URL
        ) {
            self.homeURL = homeURL
            self.variables = variables
            self.integrationsDirectory = integrationsDirectory
            self.skillDirectory = skillDirectory
            self.codexMarketplace = codexMarketplace
        }
    }

    public let locations: Locations
    /// How Codex is reached; a test replaces its runner.
    public var codex: CodexIntegration
    /// Why the last Codex install or removal did not finish, for Settings.
    /// Shown with the setting off too: a removal that failed leaves
    /// Terminal's plugin in Codex.
    @Published public private(set) var codexProblem: String?

    private var running: Task<Void, Never>?

    public init(locations: Locations, codex: CodexIntegration? = nil) {
        self.locations = locations
        self.codex = codex ?? CodexIntegration(
            homeURL: locations.homeURL, variables: locations.variables,
            bundledHooks: locations.integrationsDirectory.flatMap {
                try? KeroCodexPlugin.bundledHooks(bundle: Bundle(path: $0.path) ?? .main)
            },
            marketplace: locations.codexMarketplace
        )
    }

    /// Installs or removes everything, all or nothing for the links: every
    /// destination is checked before any is written, and a refusal throws
    /// with the reason for Settings. Codex follows in the background,
    /// reporting through `codexProblem`. Record the setting only after this
    /// returns.
    ///
    /// Enabling is all or nothing as a whole, too: a write that fails after
    /// the checks — a folder that turns out read-only, one replaced
    /// meanwhile — takes back what this attempt wrote, skill included, so
    /// the setting left off never leaves agents a skill to coordinate panes
    /// with, and puts back what it replaced (an older build's links), so it
    /// never leaves them changed either. New on Linux: macOS keeps what it
    /// wrote.
    public func setEnabled(_ enabled: Bool) throws {
        let home = locations.homeURL
        let variables = locations.variables
        if enabled {
            try AgentIntegrationLinks.preflightInstall(
                sources: locations.integrationsDirectory, home: home, variables: variables
            )
            let journal = AgentInstallJournal()
            do {
                try AgentSkillLinks.install(sources: locations.skillDirectory, home: home, journal: journal)
                try AgentIntegrationLinks.install(
                    sources: locations.integrationsDirectory, home: home, variables: variables, journal: journal
                )
            } catch {
                journal.rollBack()
                throw error
            }
            journal.commit()
        } else {
            try AgentIntegrationLinks.preflightUninstall(home: home, variables: variables)
            try AgentSkillLinks.uninstall(sources: locations.skillDirectory, home: home)
            try AgentIntegrationLinks.uninstall(home: home, variables: variables)
        }
        reconcileCodex(enabled: enabled)
    }

    /// At launch: repairs the links of a user who has the setting on — the
    /// app may have moved — and finishes a Codex removal that failed when it
    /// was turned off. Failures are logged, not thrown: the user did not
    /// just ask for anything.
    public func reconcile(enabled: Bool) {
        guard enabled else {
            if codex.isInstalled { reconcileCodex(enabled: false) }
            return
        }
        do {
            try AgentSkillLinks.install(sources: locations.skillDirectory, home: locations.homeURL)
            try AgentIntegrationLinks.install(
                sources: locations.integrationsDirectory, home: locations.homeURL, variables: locations.variables
            )
        } catch {
            FileHandle.standardError.write(Data("terminal-linux: agent integrations: \(error.localizedDescription)\n".utf8))
        }
        reconcileCodex(enabled: true)
    }

    /// Runs Codex's install or removal after any still running, so
    /// toggling quickly never runs `codex` twice at once.
    public func reconcileCodex(enabled: Bool) {
        let previous = running
        let codex = codex
        running = Task { @MainActor [weak self] in
            await previous?.value
            let outcome = await Task.detached(priority: .utility) {
                enabled ? codex.install() : codex.uninstall()
            }.value
            self?.codexProblem = outcome
        }
    }

    /// Waits for Codex's work to finish; for tests and quitting.
    public func waitForCodex() async {
        await running?.value
    }
}
