//
//  AgentSkillCommand.swift
//  TerminalLinux
//
//  `terminal +agent skill status|install|uninstall` on Linux. macOS runs
//  TerminalCore's `KeroAutomationSkill.status`/`install`/`uninstall`, whose
//  replacement and removal end in `FileManager.removeItem` on the whole skill
//  folder; here the same commands go through `AgentSkillLinks`, the
//  installer the setting uses, so nothing on Linux deletes a tree.
//

import Foundation
import TerminalCore

/// The skill commands over one or both destinations, with macOS's states,
/// refusals and results, and these differences:
///
/// - `--force` replaces, or removes, only the entries the installer itself
///   writes — `SKILL.md`, `agents/openai.yaml`, `.terminal-managed.json` —
///   one at a time, whatever they hold. Anything else in the folder stays
///   where it is and is reported in `leftInPlace`; a folder goes only when
///   `rmdir` takes it, so one still holding the user's files stays, and the
///   state reported afterwards is what is really there (`modified`), not
///   the `current` or `missing` macOS reports.
/// - A destination that is not a folder (a link or a file of the skill's
///   name) is refused even with `--force`; macOS replaces or removes it.
/// - A destination whose folders lead outside the home through a link is
///   refused; macOS follows the link.
/// - An entry of the installer's name that is a folder stops `--force`
///   install (a folder is never removed to make room) and stays, reported,
///   on `--force` uninstall.
public nonisolated enum AgentSkillCommand {
    /// One destination before and after a command; `status` reports the
    /// same state twice.
    public struct Result: Sendable {
        public let destination: KeroAutomationSkill.Destination
        public let url: URL
        public let previousState: KeroAutomationSkill.InstallationState
        public let state: KeroAutomationSkill.InstallationState
        /// What `--force` found in the folder that is not the installer's and
        /// left where it was: paths relative to the folder, sorted, a folder
        /// standing for everything in it.
        public let leftInPlace: [String]

        init(
            destination: KeroAutomationSkill.Destination, url: URL,
            previousState: KeroAutomationSkill.InstallationState, state: KeroAutomationSkill.InstallationState,
            leftInPlace: [String]
        ) {
            self.destination = destination
            self.url = url
            self.previousState = previousState
            self.state = state
            self.leftInPlace = leftInPlace
        }

        /// `before` after a command, now in `state`.
        init(_ before: Result, state: KeroAutomationSkill.InstallationState, leftInPlace: [String] = []) {
            self.init(
                destination: before.destination, url: before.url, previousState: before.previousState, state: state,
                leftInPlace: leftInPlace
            )
        }
    }

    public static func status(
        _ destinations: [KeroAutomationSkill.Destination], skillDirectory: URL?, home: URL
    ) throws -> [Result] {
        let sources = try sourceFiles(skillDirectory)
        return unique(destinations).map { destination in
            let url = AgentSkillLinks.destination(destination, home: home)
            let state = AgentSkillLinks.state(of: url, sources: sources)
            return Result(destination: destination, url: url, previousState: state, state: state, leftInPlace: [])
        }
    }

    /// Refuses before writing anything when a destination holds local
    /// changes (without `force`), leads outside the home, or cannot be
    /// repaired entry by entry (with it).
    public static func install(
        _ destinations: [KeroAutomationSkill.Destination], force: Bool, skillDirectory: URL?, home: URL
    ) throws -> [Result] {
        let sources = try sourceFiles(skillDirectory)
        let existing = try judged(destinations, sources: sources, home: home)
        if let conflict = existing.first(where: { $0.state == .modified }), !force {
            throw AgentIntegrationError(AgentText.skillHasLocalChanges(conflict.url.path))
        }
        for item in existing where item.state == .modified {
            try checkRepairable(item.url, sources: sources)
        }

        return try existing.map { item in
            switch item.state {
            case .current:
                return Result(item, state: .current)
            case .missing, .unmanaged, .updateAvailable:
                try AgentSkillLinks.replace(item.url, sources: sources, expecting: item.state, home: home)
                return Result(item, state: AgentSkillLinks.state(of: item.url, sources: sources))
            case .modified:
                try repair(item.url, sources: sources, home: home)
                return Result(item, state: AgentSkillLinks.state(of: item.url, sources: sources),
                              leftInPlace: leftovers(in: item.url, sources: sources))
            }
        }
    }

    /// Refuses before removing anything when a destination is not
    /// Terminal's as it stands (without `force`), leads outside the home, or
    /// is not a folder (with it).
    public static func uninstall(
        _ destinations: [KeroAutomationSkill.Destination], force: Bool, skillDirectory: URL?, home: URL
    ) throws -> [Result] {
        let sources = try sourceFiles(skillDirectory)
        let existing = try judged(destinations, sources: sources, home: home)
        if let conflict = existing.first(where: { $0.state == .modified || $0.state == .unmanaged }), !force {
            throw AgentIntegrationError(AgentText.skillNotSafelyManaged(conflict.url.path))
        }
        for item in existing where item.state == .modified && AgentFileSystem.kind(item.url) != .directory {
            throw AgentIntegrationError(AgentText.skillNotAFolder(item.url.path))
        }

        return try existing.map { item in
            switch item.state {
            case .missing:
                return Result(item, state: .missing)
            case .current, .updateAvailable, .unmanaged:
                try removeJudged(item.url, sources: sources, expecting: item.state, home: home)
            case .modified:
                try removeInPlace(item.url, home: home)
            }
            let state = AgentFileSystem.kind(item.url) == nil
                ? KeroAutomationSkill.InstallationState.missing : AgentSkillLinks.state(of: item.url, sources: sources)
            return Result(item, state: state, leftInPlace: leftovers(in: item.url, sources: sources))
        }
    }

    // MARK: - Steps

    private static func sourceFiles(_ directory: URL?) throws -> [String: URL] {
        guard let sources = AgentSkillLinks.sourceFiles(in: directory) else {
            throw AgentIntegrationError(AgentText.integrationsMissing)
        }
        return sources
    }

    /// Each destination once, judged, after checking it stays inside the
    /// home: a skills folder linked elsewhere is never written through.
    private static func judged(
        _ destinations: [KeroAutomationSkill.Destination], sources: [String: URL], home: URL
    ) throws -> [Result] {
        try unique(destinations).map { destination in
            let url = AgentSkillLinks.destination(destination, home: home)
            guard insideHome(url, home: home) else { throw AgentIntegrationError(AgentText.outsideHome(url.path)) }
            let state = AgentSkillLinks.state(of: url, sources: sources)
            return Result(destination: destination, url: url, previousState: state, state: state, leftInPlace: [])
        }
    }

    /// What `repair` needs to find: a folder, an `agents` folder or nothing
    /// there, and each of the installer's files a file, a link or missing —
    /// anything else would have to be removed as a tree to make room.
    private static func checkRepairable(_ url: URL, sources: [String: URL]) throws {
        guard AgentFileSystem.kind(url) == .directory else {
            throw AgentIntegrationError(AgentText.skillNotAFolder(url.path))
        }
        for folder in Set(sources.keys.map { ($0 as NSString).deletingLastPathComponent }) where !folder.isEmpty {
            let entry = url.appendingPathComponent(folder)
            if let kind = AgentFileSystem.kind(entry), kind != .directory {
                throw AgentIntegrationError(AgentText.notManaged(entry.path))
            }
        }
        for path in Array(sources.keys) + [AgentSkillLinks.manifestName] {
            let entry = url.appendingPathComponent(path)
            if let kind = AgentFileSystem.kind(entry), kind != .file, kind != .link {
                throw AgentIntegrationError(AgentText.notManaged(entry.path))
            }
        }
    }

    /// `--force` install into a folder that holds more, or other, than
    /// Terminal wrote: each of the installer's entries is made beside its
    /// place and renamed over it — a rename replaces a file or a link in one
    /// step and fails on a folder — and nothing else is touched. Every write
    /// is relative to its folder's descriptor, opened from the home one
    /// folder at a time, so no link swapped in on the way is written
    /// through.
    private static func repair(_ url: URL, sources: [String: URL], home: URL) throws {
        guard let folder = try skillFolder(url, home: home) else {
            throw AgentIntegrationError(AgentText.skillNotAFolder(url.path))
        }
        for (path, target) in sources.sorted(by: { $0.key < $1.key }) {
            var components = path.split(separator: "/").map(String.init)
            let file = components.removeLast()
            // `agents` may have become a link since the check; nothing is
            // written through one.
            var directory = folder
            for component in components { directory = try directory.directoryMaking(component) }
            let staging = staging(for: file)
            try directory.symlink(staging, to: target)
            try renameOrTakeBack(staging, over: file, in: directory)
        }

        // Last, so a manifest never names links that are not there yet.
        let staging = staging(for: AgentSkillLinks.manifestName)
        try folder.createFile(staging, contents: AgentSkillLinks.manifestData(sources: sources), permissions: 0o644)
        try renameOrTakeBack(staging, over: AgentSkillLinks.manifestName, in: folder)
    }

    /// Removal of a folder that is still exactly what it was judged to be:
    /// moved aside, judged again, then taken apart entry by entry, as the
    /// setting's uninstall does. Should anything have arrived meanwhile,
    /// the folder goes back under its name with it.
    private static func removeJudged(
        _ url: URL, sources: [String: URL], expecting expected: KeroAutomationSkill.InstallationState, home: URL
    ) throws {
        guard let parent = try AgentSkillLinks.openParent(of: url, home: home, creating: false) else { return }
        let name = url.lastPathComponent
        let parked = ".\(name).terminal-removing-\(UUID().uuidString)"
        try parent.rename(name, parked)
        guard AgentSkillLinks.state(of: parent.url(parked), sources: sources) == expected else {
            try? parent.rename(parked, name)
            throw AgentIntegrationError(AgentText.notManaged(url.path))
        }
        try AgentSkillLinks.removeEntries(parked, in: parent)
        if parent.kind(parked) != nil, parent.kind(name) == nil {
            try? parent.rename(parked, name)
        }
    }

    /// `--force` uninstall of a folder that holds more, or other, than
    /// Terminal wrote: the installer's entries go one by one — `unlink`,
    /// which refuses a folder — then its folders, innermost first, each only
    /// if `rmdir` takes it. An `agents` that is a link is the user's, and
    /// nothing is removed through it.
    private static func removeInPlace(_ url: URL, home: URL) throws {
        guard let parent = try AgentSkillLinks.openParent(of: url, home: home, creating: false),
              let folder = try parent.directory(url.lastPathComponent)
        else { return }
        for file in ["SKILL.md", AgentSkillLinks.manifestName] where [.file, .link].contains(folder.kind(file)) {
            try folder.unlink(file)
        }
        if folder.kind("agents") == .directory, let agents = try folder.directory("agents") {
            if [.file, .link].contains(agents.kind("openai.yaml")) { try agents.unlink("openai.yaml") }
            folder.removeIfEmpty("agents")
        }
        parent.removeIfEmpty(url.lastPathComponent)
    }

    // MARK: - Support

    /// The skill folder at `url`, opened from the home one folder at a time
    /// and never through a link at its own name; nil when missing.
    private static func skillFolder(_ url: URL, home: URL) throws -> AgentDirectory? {
        try AgentSkillLinks.openParent(of: url, home: home, creating: false)?.directory(url.lastPathComponent)
    }

    /// The rename that puts a staged entry in place; a staged entry that
    /// could not be put in place is taken back, so no hidden name is left.
    private static func renameOrTakeBack(_ staging: String, over entry: String, in folder: AgentDirectory) throws {
        do {
            try folder.renameReplacing(staging, over: entry)
        } catch {
            try? folder.unlink(staging)
            throw error
        }
    }

    private static func staging(for name: String) -> String {
        ".\(name).terminal-staging-\(UUID().uuidString)"
    }

    /// Whether writing in the skill folder stays inside the home, every
    /// folder on the way resolved through any link: made before each write,
    /// as `AgentSkillLinks.replace` makes it.
    private static func insideHome(_ url: URL, home: URL) -> Bool {
        AgentFileSystem.staysInside(home: home, root: home, writing: url.appendingPathComponent("SKILL.md"))
    }

    /// What is in the folder besides the installer's entries — an entry of
    /// the installer's name but the wrong kind, a folder where it writes a
    /// file, counts as besides — outermost only: `notes` stands for
    /// `notes/a.txt`.
    private static func leftovers(in url: URL, sources: [String: URL]) -> [String] {
        guard AgentFileSystem.kind(url) == .directory else { return [] }
        let files = Set(sources.keys).union([AgentSkillLinks.manifestName])
        let expected = AgentSkillLinks.expectedEntries(Array(sources.keys), manifest: true)
        let extra = AgentSkillLinks.entries(at: url).filter { path in
            guard expected.contains(path) else { return true }
            let kind = AgentFileSystem.kind(url.appendingPathComponent(path))
            return files.contains(path) ? kind != .file && kind != .link : kind != .directory
        }
        return extra.filter { path in
            !extra.contains((path as NSString).deletingLastPathComponent)
        }.sorted()
    }

    private static func unique(
        _ destinations: [KeroAutomationSkill.Destination]
    ) -> [KeroAutomationSkill.Destination] {
        var seen: Set<KeroAutomationSkill.Destination> = []
        return destinations.filter { seen.insert($0).inserted }
    }
}
