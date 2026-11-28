//
//  AgentSkillLinks.swift
//  TerminalLinux
//
//  TerminalCore's `KeroAutomationSkill` install and removal at c8401e4,
//  redone so that nothing is deleted as a tree: TerminalCore replaces and
//  removes the skill folder with `FileManager.removeItem`. Its states, its
//  manifest and its destinations are kept exactly, so a skill installed by
//  `terminal +agent skill install` (TerminalCore's) and one installed by the
//  setting (this) are the same folder, each recognized by the other.
//

import Foundation
import TerminalCore

/// Terminal's automation skill, linked into `~/.agents/skills` (Codex,
/// Gemini, Grok, Cursor, OpenCode, Amp, Pi) and `~/.claude/skills`: a folder
/// of links to the bundled `SKILL.md` and `agents/openai.yaml`, with a
/// manifest naming them, `.terminal-managed.json`.
nonisolated enum AgentSkillLinks {
    static let manifestName = ".terminal-managed.json"

    /// The bundled files, by their path inside the skill folder.
    static func sourceFiles(in directory: URL?) -> [String: URL]? {
        guard let directory else { return nil }
        let skill = directory.appendingPathComponent("SKILL.md").standardizedFileURL
        let metadata = directory.appendingPathComponent("agents/openai.yaml").standardizedFileURL
        guard let text = AgentFileSystem.smallFile(skill).map({ String(decoding: $0, as: UTF8.self) }),
              text.contains("name: \(KeroAutomationSkill.name)"),
              AgentFileSystem.kind(metadata) != nil, AgentFileSystem.smallFile(metadata) != nil
        else { return nil }
        return ["SKILL.md": skill, "agents/openai.yaml": metadata]
    }

    static func destination(_ destination: KeroAutomationSkill.Destination, home: URL) -> URL {
        home.appendingPathComponent(destination.relativeDirectory, isDirectory: true)
    }

    private struct Manifest: Codable, Equatable {
        let formatVersion: Int
        let skill: String
        let links: [String: String]

        enum CodingKeys: String, CodingKey {
            case formatVersion = "format_version"
            case skill, links
        }
    }

    /// TerminalCore's `InstallationState` for the folder at `url`.
    static func state(of url: URL, sources: [String: URL]) -> KeroAutomationSkill.InstallationState {
        guard let rootKind = AgentFileSystem.kind(url) else { return .missing }
        guard rootKind == .directory else { return .modified }
        let sourceLinks = sources.mapValues(\.path)
        let manifestURL = url.appendingPathComponent(manifestName)
        if AgentFileSystem.kind(manifestURL) == .file,
           let data = AgentFileSystem.smallFile(manifestURL, limit: 64 * 1024),
           let manifest = try? JSONDecoder().decode(Manifest.self, from: data),
           manifest.formatVersion == 2, manifest.skill == KeroAutomationSkill.name {
            if entries(at: url) == expectedEntries(Array(manifest.links.keys), manifest: true),
               links(at: url, paths: Array(manifest.links.keys)) == manifest.links {
                return manifest.links == sourceLinks ? .current : .updateAvailable
            }
            return .modified
        }
        let matches = entries(at: url) == expectedEntries(Array(sourceLinks.keys), manifest: false)
            && links(at: url, paths: Array(sourceLinks.keys)) == sourceLinks
        return matches ? .unmanaged : .modified
    }

    /// Installs into every destination, or refuses before writing any when
    /// one holds the user's own changes or leads outside the home. What it
    /// writes where nothing was goes in `journal`.
    static func install(sources directory: URL?, home: URL, journal: AgentInstallJournal? = nil) throws {
        guard let sources = sourceFiles(in: directory) else {
            throw AgentIntegrationError(AgentText.integrationsMissing)
        }
        let all = KeroAutomationSkill.Destination.allCases.map { destination(_: $0, home: home) }
        for url in all {
            guard AgentFileSystem.staysInside(home: home, root: home, writing: url.appendingPathComponent("SKILL.md"))
            else { throw AgentIntegrationError(AgentText.outsideHome(url.path)) }
            if state(of: url, sources: sources) == .modified {
                throw AgentIntegrationError(AgentText.notManaged(url.path))
            }
        }
        for url in all {
            let current = state(of: url, sources: sources)
            guard current != .current else { continue }
            try replace(url, sources: sources, expecting: current, home: home, journal: journal)
        }
    }

    /// Takes back a skill folder an install just wrote, while it is still
    /// exactly that: moved aside, judged again, then taken apart entry by
    /// entry. Anything else stays where it is.
    static func removeInstalled(_ name: String, in parent: AgentDirectory, sources: [String: URL]) throws {
        let url = parent.path.appendingPathComponent(name)
        guard state(of: parent.url(name), sources: sources) == .current else {
            throw AgentIntegrationError(AgentText.notManaged(url.path))
        }
        let parked = ".\(name).terminal-removing-\(UUID().uuidString)"
        try parent.rename(name, parked)
        guard state(of: parent.url(parked), sources: sources) == .current else {
            try? parent.rename(parked, name)
            throw AgentIntegrationError(AgentText.notManaged(url.path))
        }
        try removeEntries(parked, in: parent)
    }

    /// Puts Terminal's earlier skill folder, kept as `kept`, back under
    /// `name`, in place of the one an enable that then failed wrote there —
    /// only while that is still exactly what it wrote. Anything else stays,
    /// kept folder included; something created at `name` once the folder
    /// was moved away is left there, and both folders under hidden names.
    static func restore(
        _ name: String, from kept: String, in parent: AgentDirectory, sources: [String: URL],
        vacated: ((URL) -> Void)? = nil
    ) throws {
        let url = parent.path.appendingPathComponent(name)
        let parked = ".\(name).terminal-removing-\(UUID().uuidString)"
        try parent.rename(name, parked)
        guard state(of: parent.url(parked), sources: sources) == .current else {
            try? parent.rename(parked, name)
            throw AgentIntegrationError(AgentText.notManaged(url.path))
        }
        vacated?(url)
        do {
            try parent.rename(kept, name)
        } catch {
            try? parent.rename(parked, name)
            throw error
        }
        try removeEntries(parked, in: parent)
    }

    /// Takes apart the kept folder once the enable went through, if it is
    /// still what was judged when it was set aside.
    static func discardKept(
        _ kept: String, in parent: AgentDirectory, sources: [String: URL],
        previous: KeroAutomationSkill.InstallationState
    ) {
        guard state(of: parent.url(kept), sources: sources) == previous else { return }
        try? removeEntries(kept, in: parent)
    }

    /// Removes the skill from every destination it is Terminal's in; a
    /// folder with the user's changes stops the whole removal first.
    static func uninstall(sources directory: URL?, home: URL) throws {
        let all = KeroAutomationSkill.Destination.allCases.map { destination(_: $0, home: home) }
        // Judged against the bundle when it is there; without one, only a
        // folder whose manifest still describes it is Terminal's.
        let sources = sourceFiles(in: directory) ?? [:]
        for url in all where AgentFileSystem.kind(url) != nil {
            guard AgentFileSystem.staysInside(home: home, root: home, writing: url.appendingPathComponent("SKILL.md"))
            else { throw AgentIntegrationError(AgentText.outsideHome(url.path)) }
            let current = state(of: url, sources: sources)
            guard current == .current || current == .updateAvailable || (current == .unmanaged && !sources.isEmpty)
            else { throw AgentIntegrationError(AgentText.notManaged(url.path)) }
        }
        for url in all where AgentFileSystem.kind(url) != nil {
            // Again, at the removal, through descriptors as in `replace`.
            guard let parent = try openParent(of: url, home: home, creating: false) else { continue }
            let name = url.lastPathComponent
            let current = state(of: parent.url(name), sources: sources)
            let parked = ".\(name).terminal-removing-\(UUID().uuidString)"
            try parent.rename(name, parked)
            guard state(of: parent.url(parked), sources: sources) == current else {
                try? parent.rename(parked, name)
                throw AgentIntegrationError(AgentText.notManaged(url.path))
            }
            try removeEntries(parked, in: parent)
        }
    }

    /// The folder a skill destination is in, opened from the home one
    /// folder at a time (`AgentFileSystem.openInside`).
    static func openParent(
        of url: URL, home: URL, creating: Bool, journal: AgentInstallJournal? = nil
    ) throws -> AgentDirectory? {
        try AgentFileSystem.openInside(
            home: home, root: home, directory: url.deletingLastPathComponent(), creating: creating,
            journal: journal, refusal: url.path
        )
    }

    /// Writes a fresh folder beside the destination and renames it into
    /// place; an existing one is moved aside first, judged again, and then
    /// taken apart entry by entry. The renames never go over anything
    /// (`AgentDirectory.rename`): a file or folder another program makes at
    /// the vacated name meanwhile — even an empty folder, which a plain
    /// rename of a folder replaces — stays, and the install is refused.
    ///
    /// Every write is relative to the destination's folder, opened from the
    /// home one folder at a time, and not through its path, as checked in
    /// `install`'s pass over every destination: a folder on the way may have
    /// been replaced by a link since (a dotfile synchronizer, say).
    ///
    /// With a `journal`, the earlier folder is kept under a hidden name
    /// until the enable has gone through; without one, it goes now.
    static func replace(
        _ url: URL, sources: [String: URL], expecting expected: KeroAutomationSkill.InstallationState,
        home: URL, journal: AgentInstallJournal? = nil
    ) throws {
        guard let parent = try openParent(of: url, home: home, creating: true, journal: journal) else {
            throw AgentIntegrationError(AgentText.outsideHome(url.path))
        }
        let name = url.lastPathComponent
        let staging = ".\(name).terminal-staging-\(UUID().uuidString)"
        let kept = ".\(name).terminal-backup-\(UUID().uuidString)"
        do {
            try write(staging, in: parent, sources: sources)
        } catch {
            try? removeEntries(staging, in: parent)
            throw error
        }
        let existed = parent.kind(name) != nil
        if existed {
            do {
                try parent.rename(name, kept)
            } catch {
                try? removeEntries(staging, in: parent)
                throw error
            }
            guard state(of: parent.url(kept), sources: sources) == expected else {
                try? parent.rename(kept, name)
                try? removeEntries(staging, in: parent)
                throw AgentIntegrationError(AgentText.notManaged(url.path))
            }
            journal?.vacated?(url)
        } else if expected != .missing {
            try? removeEntries(staging, in: parent)
            throw AgentIntegrationError(AgentText.notManaged(url.path))
        }
        do {
            try parent.rename(staging, name)
        } catch {
            if existed { try? parent.rename(kept, name) }
            try? removeEntries(staging, in: parent)
            throw error
        }
        if !existed {
            journal?.record(.skill(in: parent, name: name, sources: sources))
        } else if let journal {
            journal.record(.replacedSkill(in: parent, name: name, kept: kept, sources: sources, previous: expected))
        } else {
            try? removeEntries(kept, in: parent)
        }
    }

    /// The skill folder `name`, new, in `parent`: every folder in it made
    /// and every entry written relative to its folder's descriptor.
    private static func write(_ name: String, in parent: AgentDirectory, sources: [String: URL]) throws {
        guard case .made(let folder) = try parent.makeDirectory(name) else {
            throw AgentIntegrationError(AgentText.notManaged(parent.path.appendingPathComponent(name).path))
        }
        for (path, target) in sources {
            var components = path.split(separator: "/").map(String.init)
            let file = components.removeLast()
            var directory = folder
            for component in components { directory = try directory.directoryMaking(component) }
            try directory.symlink(file, to: target)
        }
        try folder.createFile(manifestName, contents: manifestData(sources: sources), permissions: 0o644)
    }

    /// `.terminal-managed.json` naming the links to `sources`, as
    /// TerminalCore writes it.
    static func manifestData(sources: [String: URL]) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let manifest = Manifest(formatVersion: 2, skill: KeroAutomationSkill.name, links: sources.mapValues(\.path))
        return try encoder.encode(manifest)
    }

    /// Takes apart the skill folder `name` in `parent`, already judged to be
    /// Terminal's: its links and manifest one by one, then its folders,
    /// innermost first, each only if empty, every step relative to the
    /// descriptor of the folder it is in, never through a link. Anything
    /// unexpected stays, with its folder.
    static func removeEntries(_ name: String, in parent: AgentDirectory) throws {
        guard let folder = try parent.directory(name) else { return }
        for file in ["SKILL.md", manifestName] where [.link, .file].contains(folder.kind(file)) {
            try folder.unlink(file)
        }
        // `agents` that is a link is not the installer's: nothing goes through it.
        if let agents = try? folder.directory("agents") {
            if [.link, .file].contains(agents.kind("openai.yaml")) { try agents.unlink("openai.yaml") }
            folder.removeIfEmpty("agents")
        }
        parent.removeIfEmpty(name)
    }

    static func expectedEntries(_ paths: [String], manifest: Bool) -> Set<String> {
        var allowed = Set(paths)
        for path in paths {
            var components = path.split(separator: "/").map(String.init)
            components.removeLast()
            while !components.isEmpty {
                allowed.insert(components.joined(separator: "/"))
                components.removeLast()
            }
        }
        if manifest { allowed.insert(manifestName) }
        return allowed
    }

    /// Every entry below `root`, as relative paths, without following
    /// links. Bounded: a skill folder holds three files.
    static func entries(at root: URL) -> Set<String> {
        var result: Set<String> = []
        func collect(_ directory: URL, prefix: String, depth: Int) {
            guard depth < 4, result.count < 64,
                  let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return }
            for name in names {
                let relative = prefix.isEmpty ? name : "\(prefix)/\(name)"
                result.insert(relative)
                let child = directory.appendingPathComponent(name)
                if AgentFileSystem.kind(child) == .directory { collect(child, prefix: relative, depth: depth + 1) }
            }
        }
        collect(root, prefix: "", depth: 0)
        return result
    }

    private static func links(at root: URL, paths: [String]) -> [String: String]? {
        var result: [String: String] = [:]
        for path in paths {
            let url = root.appendingPathComponent(path)
            guard AgentFileSystem.kind(url) == .link,
                  let target = try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)
            else { return nil }
            result[path] = target
        }
        return result
    }
}
