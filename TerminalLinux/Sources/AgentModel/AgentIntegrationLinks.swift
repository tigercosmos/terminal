//
//  AgentIntegrationLinks.swift
//  TerminalLinux
//
//  The rules of TerminalCore's `KeroAgentIntegrations` at c8401e4 — where
//  each agent loads a lifecycle integration from, which file is Terminal's,
//  and the link-only folders — redone for Linux. TerminalCore keeps them
//  internal, and its removal deletes with `FileManager.removeItem`, which
//  would take a whole folder; this never does.
//

import Foundation
import TerminalCore

/// The lifecycle integrations that are a single link into the app's
/// resources: Claude Code's plugin, OpenCode's plugin, Pi's extension and
/// Grok Build's hooks. Codex's is a plugin its own CLI installs
/// (`CodexIntegration`).
///
/// Each is installed only where its agent's configuration folder already
/// exists, so turning the setting on never creates configuration for an
/// agent the user does not have.
///
/// Terminal's own entry is recognized by the marker every bundled file
/// carries (`TERMINAL_INTEGRATION_ID=<kind>`) — through the link, or in a
/// copy — or, for a link whose target has gone (an app moved since), by the
/// link naming the resource file by its exact name. Anything else at the
/// destination is the user's, and is never replaced or removed.
nonisolated enum AgentIntegrationLink: String, CaseIterable, Sendable {
    case pi
    case opencode
    case grok
    case claude

    var marker: String { "TERMINAL_INTEGRATION_ID=\(rawValue)" }

    /// The resource, relative to the integrations folder.
    var resourcePath: String {
        switch self {
        case .pi: "pi/terminal-agent-state.pi.txt"
        case .opencode: "opencode/terminal-agent-state.js"
        case .grok: "grok/terminal-agent-state.grok.json"
        case .claude: "claude/terminal-agent-state.claude.json"
        }
    }

    var resourceFileName: String { (resourcePath as NSString).lastPathComponent }

    /// The agent's configuration folder; the integration is installed only
    /// when it exists.
    func root(home: URL, variables: [String: String]) -> URL {
        switch self {
        case .pi:
            if let configured = nonEmpty(variables["PI_CODING_AGENT_DIR"]) { return expand(configured, home: home) }
            return home.appendingPathComponent(".pi/agent", isDirectory: true)
        case .opencode:
            // OpenCode follows the XDG base directories on Linux; macOS
            // uses `~/.config` regardless. Resolved by the specification's
            // rule (`UserDirectories`) under the home the app was given.
            let config = UserDirectories.directory(.config, environment: variables, home: home.path)
            return URL(fileURLWithPath: config, isDirectory: true).appendingPathComponent("opencode", isDirectory: true)
        case .grok:
            if let configured = nonEmpty(variables["GROK_HOME"]) { return expand(configured, home: home) }
            return home.appendingPathComponent(".grok", isDirectory: true)
        case .claude:
            if let configured = nonEmpty(variables["CLAUDE_CONFIG_DIR"]) { return expand(configured, home: home) }
            return home.appendingPathComponent(".claude", isDirectory: true)
        }
    }

    /// Where Terminal's link goes inside the agent's folder.
    func destination(home: URL, variables: [String: String]) -> URL {
        let root = root(home: home, variables: variables)
        switch self {
        case .pi: return root.appendingPathComponent("extensions/terminal-agent-state.ts")
        case .opencode: return root.appendingPathComponent("plugins/terminal-agent-state.js")
        case .grok: return root.appendingPathComponent("hooks/terminal-agent-state.json")
        // A Claude Code plugin whose manifest carries its hooks inline, so
        // the one linked file is the whole plugin, loaded from the skills
        // folder without a marketplace or an edit to `settings.json`.
        case .claude: return root.appendingPathComponent("skills/terminal-agent-state/.claude-plugin/plugin.json")
        }
    }

    /// Folders made only to hold the link, innermost first, removed with it
    /// when empty: an empty folder in Claude Code's skills directory still
    /// reads as a broken plugin.
    func linkOnlyDirectories(home: URL, variables: [String: String]) -> [URL] {
        switch self {
        case .claude:
            let plugin = destination(home: home, variables: variables).deletingLastPathComponent()
            return [plugin, plugin.deletingLastPathComponent()]
        case .pi, .opencode, .grok:
            return []
        }
    }

    /// The bundled file, checked to be Terminal's.
    func source(in directory: URL) -> URL? {
        let url = directory.appendingPathComponent(resourcePath).standardizedFileURL
        guard let data = AgentFileSystem.smallFile(url), String(decoding: data, as: UTF8.self).contains(marker)
        else { return nil }
        return url
    }

    /// Whether what is at `url` is Terminal's entry.
    func isManaged(_ url: URL) -> Bool {
        switch AgentFileSystem.kind(url) {
        case .link:
            if let data = AgentFileSystem.smallFile(url) {
                return String(decoding: data, as: UTF8.self).contains(marker)
            }
            // Dangling, or pointing at something that is not a small file:
            // Terminal's only when it names the resource exactly, in the
            // folder of its kind.
            guard let target = AgentFileSystem.linkTarget(url) else { return false }
            return AgentFileSystem.kind(target) == nil
                && target.lastPathComponent == resourceFileName
                && target.deletingLastPathComponent().lastPathComponent == rawValue
        case .file:
            guard let data = AgentFileSystem.smallFile(url) else { return false }
            return String(decoding: data, as: UTF8.self).contains(marker)
        case .directory, .other, nil:
            return false
        }
    }

    /// Whether `url` is already the link to `source`.
    func isCurrentLink(_ url: URL, source: URL) -> Bool {
        AgentFileSystem.kind(url) == .link
            && AgentFileSystem.linkTarget(url)?.standardizedFileURL.path == source.standardizedFileURL.path
    }

    private func nonEmpty(_ value: String?) -> String? {
        guard let value, !value.isEmpty else { return nil }
        return value
    }

    private func expand(_ path: String, home: URL) -> URL {
        if path == "~" { return home }
        if path.hasPrefix("~/") { return home.appendingPathComponent(String(path.dropFirst(2)), isDirectory: true) }
        return URL(fileURLWithPath: path, isDirectory: true)
    }
}

/// One link integration's install and removal.
nonisolated enum AgentIntegrationLinks {
    /// What would stop an install, checked for every agent before anything
    /// is written, so a refusal leaves every agent as it was.
    static func preflightInstall(sources: URL?, home: URL, variables: [String: String]) throws {
        for kind in AgentIntegrationLink.allCases {
            let root = kind.root(home: home, variables: variables)
            guard AgentFileSystem.isDirectory(root) else { continue }
            guard let sources, kind.source(in: sources) != nil else {
                throw AgentIntegrationError(AgentText.integrationsMissing)
            }
            let destination = kind.destination(home: home, variables: variables)
            guard AgentFileSystem.staysInside(home: home, root: root, writing: destination) else {
                throw AgentIntegrationError(AgentText.outsideHome(root.path))
            }
            if AgentFileSystem.kind(destination) != nil, !kind.isManaged(destination) {
                throw AgentIntegrationError(AgentText.notManaged(destination.path))
            }
            // A folder of the plugin's name holding anything else is the
            // user's own skill or plugin; the link must not be planted in it.
            let path = [destination] + kind.linkOnlyDirectories(home: home, variables: variables)
            for (folder, expected) in zip(path.dropFirst(), path) where AgentFileSystem.kind(folder) != nil {
                let entries = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [""]
                guard AgentFileSystem.kind(folder) == .directory,
                      entries.allSatisfy({ $0 == expected.lastPathComponent })
                else { throw AgentIntegrationError(AgentText.notManaged(folder.path)) }
            }
        }
    }

    /// What it writes where nothing was goes in `journal`.
    static func install(
        sources: URL?, home: URL, variables: [String: String], journal: AgentInstallJournal? = nil
    ) throws {
        try preflightInstall(sources: sources, home: home, variables: variables)
        for kind in AgentIntegrationLink.allCases {
            let root = kind.root(home: home, variables: variables)
            guard AgentFileSystem.isDirectory(root), let sources, let source = kind.source(in: sources) else { continue }
            let destination = kind.destination(home: home, variables: variables)
            if kind.isCurrentLink(destination, source: source) { continue }
            try replace(destination, with: source, kind: kind, home: home, root: root, journal: journal)
        }
    }

    static func preflightUninstall(home: URL, variables: [String: String]) throws {
        for kind in AgentIntegrationLink.allCases {
            let destination = kind.destination(home: home, variables: variables)
            guard AgentFileSystem.kind(destination) != nil else { continue }
            guard kind.isManaged(destination) else {
                throw AgentIntegrationError(AgentText.notManaged(destination.path))
            }
            let root = kind.root(home: home, variables: variables)
            guard AgentFileSystem.staysInside(home: home, root: root, writing: destination) else {
                throw AgentIntegrationError(AgentText.outsideHome(root.path))
            }
        }
    }

    static func uninstall(home: URL, variables: [String: String]) throws {
        try preflightUninstall(home: home, variables: variables)
        for kind in AgentIntegrationLink.allCases {
            let destination = kind.destination(home: home, variables: variables)
            guard AgentFileSystem.kind(destination) != nil else { continue }
            // Again, at the removal, through descriptors as in `replace`.
            let root = kind.root(home: home, variables: variables)
            guard let parent = try AgentFileSystem.openInside(
                home: home, root: root, directory: destination.deletingLastPathComponent(), creating: false,
                refusal: root.path
            ) else { continue }
            try remove(destination.lastPathComponent, in: parent, kind: kind)
            // Only once Terminal's own link is gone: an empty folder found
            // without one may be the start of something the user is making.
            for directory in kind.linkOnlyDirectories(home: home, variables: variables) {
                try AgentFileSystem.openInside(
                    home: home, root: root, directory: directory.deletingLastPathComponent(), creating: false,
                    refusal: root.path
                )?.removeIfEmpty(directory.lastPathComponent)
            }
        }
    }

    /// The link made beside the destination, then renamed into its name.
    /// Anything already there is first moved aside and judged *after* the
    /// move, so what is judged and what is replaced are the same file; a
    /// mismatch is put back. Every rename refuses a name that is taken
    /// (`AgentDirectory.rename`), so a file another program creates at the
    /// vacated name meanwhile stays, and the install is refused and rolled
    /// back instead — Terminal's earlier entry then waits under its hidden
    /// name rather than going back over the newcomer.
    ///
    /// Every write is relative to the destination's folder, opened from the
    /// home one folder at a time (`AgentFileSystem.openInside`), not
    /// through its path: a folder on the way that became a link out of the
    /// home after `preflightInstall` is never written through.
    ///
    /// With a `journal`, Terminal's earlier entry is kept under a hidden
    /// name until the enable has gone through; without one, it goes now.
    static func replace(
        _ destination: URL, with source: URL, kind: AgentIntegrationLink, home: URL, root: URL,
        journal: AgentInstallJournal? = nil
    ) throws {
        guard let parent = try AgentFileSystem.openInside(
            home: home, root: root, directory: destination.deletingLastPathComponent(), creating: true,
            journal: journal, refusal: root.path
        ) else { throw AgentIntegrationError(AgentText.outsideHome(root.path)) }
        let name = destination.lastPathComponent
        let staging = ".\(name).terminal-staging-\(UUID().uuidString)"
        let kept = ".\(name).terminal-backup-\(UUID().uuidString)"
        try parent.symlink(staging, to: source)
        let existed = parent.kind(name) != nil
        if existed {
            do {
                try parent.rename(name, kept)
            } catch {
                try? parent.unlink(staging)
                throw error
            }
            guard kind.isManaged(parent.url(kept)) else {
                try? parent.rename(kept, name)
                try? parent.unlink(staging)
                throw AgentIntegrationError(AgentText.notManaged(destination.path))
            }
            journal?.vacated?(destination)
        }
        do {
            try parent.rename(staging, name)
        } catch {
            if existed { try? parent.rename(kept, name) }
            try? parent.unlink(staging)
            throw error
        }
        if !existed {
            journal?.record(.link(in: parent, name: name, kind))
        } else if let journal {
            journal.record(.replacedLink(in: parent, name: name, kept: kept, kind))
        } else {
            // Terminal's old link or copy, judged a moment ago: one file.
            try? parent.unlink(kept)
        }
    }

    /// Moves the entry aside and judges what was moved, for the reason
    /// `replace` gives; anything that is not Terminal's goes back.
    static func remove(_ name: String, in parent: AgentDirectory, kind: AgentIntegrationLink) throws {
        let parked = ".\(name).terminal-removing-\(UUID().uuidString)"
        try parent.rename(name, parked)
        guard kind.isManaged(parent.url(parked)), parent.kind(parked) != .directory else {
            try? parent.rename(parked, name)
            throw AgentIntegrationError(AgentText.notManaged(parent.path.appendingPathComponent(name).path))
        }
        try parent.unlink(parked)
    }

    /// Puts Terminal's earlier entry, kept as `kept`, back under `name`, in
    /// place of the link an enable that then failed made there — only while
    /// that is still a link of Terminal's. Anything else stays, kept entry
    /// included; a file created at `name` once the link was moved away is
    /// left there, and the kept entry and the link under their hidden names.
    static func restore(
        _ name: String, from kept: String, in parent: AgentDirectory, kind: AgentIntegrationLink,
        vacated: ((URL) -> Void)? = nil
    ) throws {
        let parked = ".\(name).terminal-removing-\(UUID().uuidString)"
        try parent.rename(name, parked)
        guard parent.kind(parked) == .link, kind.isManaged(parent.url(parked)) else {
            try? parent.rename(parked, name)
            throw AgentIntegrationError(AgentText.notManaged(parent.path.appendingPathComponent(name).path))
        }
        vacated?(parent.path.appendingPathComponent(name))
        do {
            try parent.rename(kept, name)
        } catch {
            try? parent.rename(parked, name)
            throw error
        }
        try parent.unlink(parked)
    }

    /// Removes the kept entry once the enable went through, if it is still
    /// Terminal's: one file or link.
    static func discardKept(_ kept: String, in parent: AgentDirectory, kind: AgentIntegrationLink) {
        guard parent.kind(kept) != .directory, kind.isManaged(parent.url(kept)) else { return }
        try? parent.unlink(kept)
    }
}
