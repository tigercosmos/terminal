//
//  WorkspaceSnapshot.swift
//  TerminalLinux
//
//  Ported from terminal/TerminalManager.swift (`makeWindowSnapshot`,
//  `layoutSnapshot`, `contentSnapshot`, `restore(from:)`) and
//  terminal/Project.swift (`restoreTab`, `restoreLayout`, `makeContent`) at
//  c8401e4.
//

import Foundation
import TerminalCore

// The snapshot types are TerminalCore's `SessionSnapshot`, shared with macOS,
// so a Linux snapshot and a macOS one are the same JSON. What differs is only
// where it is kept: macOS stores it under the `sessionSnapshot` defaults key,
// Linux in `AppPaths.sessionSnapshotFile`.

public typealias ProjectSnapshot = SessionSnapshot.ProjectSnapshot

extension Workspace {
    /// This window's layout as a snapshot, plus the scrollback to save beside
    /// it. `history` returns the scrollback to keep for a session, or nil for
    /// none; each one returned gets a fresh key, written on both sides so a
    /// restore can pair them. The default keeps the scrollback a session was
    /// restored with, which is what macOS saves between full captures.
    ///
    /// Projects with no tabs are left out, as on macOS.
    public func makeSnapshot(
        history: (TerminalSession) -> String? = { $0.lastHistorySnapshot }
    ) -> (snapshot: SessionSnapshot, histories: [String: String]) {
        makeSnapshot(historyEntry: { session in
            history(session).flatMap { $0.isEmpty ? nil : (UUID().uuidString, $0) }
        })
    }

    /// `makeSnapshot(history:)` with the caller choosing each key, so a
    /// save can name scrollback already on disk by the key it has there.
    func makeSnapshot(
        historyEntry: (TerminalSession) -> (key: String, text: String)?
    ) -> (snapshot: SessionSnapshot, histories: [String: String]) {
        var histories: [String: String] = [:]
        let saved = projects.filter { !$0.tabs.isEmpty }.map { project in
            ProjectSnapshot(
                customName: project.customName,
                customDirectory: project.customDirectory,
                tabs: project.tabs.map { tab in
                    ProjectSnapshot.TabSnapshot(
                        layout: Self.layoutSnapshot(tab.layout, historyEntry: historyEntry, histories: &histories),
                        focusedPaneIndex: tab.allPanes.firstIndex { $0.id == tab.focusedPaneID } ?? 0,
                        customName: tab.customName
                    )
                },
                selectedTabIndex: project.tabs.firstIndex { $0.id == project.selectedTabID }
            )
        }
        let snapshot = SessionSnapshot(
            projects: saved,
            selectedProjectIndex: projects.filter { !$0.tabs.isEmpty }
                .firstIndex { $0.id == selectedProjectID },
            isLeftSidebarVisible: isLeftSidebarVisible,
            isRightPanelVisible: isRightPanelVisible,
            rightPanelTab: rightPanel
        )
        return (snapshot, histories)
    }

    /// Rebuilds projects and tabs from a saved window. Returns false when
    /// nothing in it could be restored; the sidebar state is applied either
    /// way. Call once, on an empty workspace, before the window shows.
    ///
    /// Terminals come back as fresh shells in their saved directories, with
    /// `histories[historyKey]` as scrollback to replay, and browsers load
    /// their saved address. A pane this build cannot make is dropped; a tab
    /// left with no pane is dropped, and a project left with no tab. Which
    /// project, tab and pane are then selected is TerminalCore's
    /// `SessionSnapshot.restoredSelection`, the rule macOS shares: the saved
    /// selections are positions in what was saved, mapped onto what
    /// survived.
    @discardableResult
    public func restore(from snapshot: SessionSnapshot, histories: [String: String] = [:]) -> Bool {
        if let visible = snapshot.isLeftSidebarVisible { isLeftSidebarVisible = visible }
        if let visible = snapshot.isRightPanelVisible { isRightPanelVisible = visible }
        if let panel = snapshot.rightPanelTab { rightPanel = panel }

        var restored: [Project] = []
        var survivors: [SessionSnapshot.Survivors.Project] = []
        for (index, saved) in snapshot.projects.enumerated() where !saved.tabs.isEmpty {
            let project = makeProject()
            project.rename(to: saved.customName)
            project.setCustomDirectory(saved.customDirectory)
            var tabs: [SessionSnapshot.Survivors.Tab] = []
            let roots = Project.restoreRoots(of: saved)
            for (tabIndex, tab) in saved.tabs.enumerated() {
                guard let panes = project.restoreTab(from: tab, histories: histories, roots: roots) else { continue }
                tabs.append(SessionSnapshot.Survivors.Tab(savedIndex: tabIndex, panes: panes))
            }
            guard !tabs.isEmpty else {
                dropRestored(project)
                continue
            }
            // Appended before the next project is made, so its files find
            // the documents this one already opened (`openDocument`).
            appendRestored(project)
            restored.append(project)
            survivors.append(SessionSnapshot.Survivors.Project(savedIndex: index, tabs: tabs))
        }
        guard let selection = snapshot.restoredSelection(SessionSnapshot.Survivors(projects: survivors)) else {
            return false
        }
        for (position, project) in restored.enumerated() {
            for (tab, pane) in zip(project.tabs, selection.panes[position]) {
                tab.focus(paneID: tab.allPanes[pane].id)
            }
            project.select(index: selection.tabs[position])
            project.resetRecency()
        }
        select(projectID: restored[selection.project].id)
        return true
    }

    private static func layoutSnapshot(
        _ layout: PaneNode, historyEntry: (TerminalSession) -> (key: String, text: String)?,
        histories: inout [String: String]
    ) -> ProjectSnapshot.LayoutSnapshot {
        switch layout {
        case .pane(let pane):
            var historyKey: String?
            if case .session(let session) = pane.content, let entry = historyEntry(session) {
                histories[entry.key] = entry.text
                historyKey = entry.key
            }
            return .pane(ProjectSnapshot.PaneSnapshot(
                content: contentSnapshot(pane.content), weight: 1, historyKey: historyKey
            ))
        case .split(let split):
            return .split(
                axis: split.axis,
                fraction: Double(split.fraction),
                first: layoutSnapshot(split.first, historyEntry: historyEntry, histories: &histories),
                second: layoutSnapshot(split.second, historyEntry: historyEntry, histories: &histories)
            )
        }
    }

    private static func contentSnapshot(_ content: PaneContent) -> ProjectSnapshot.PaneContentSnapshot {
        switch content {
        case .session(let session):
            return .session(workingDirectory: session.currentDirectoryPath, agent: session.restoredAgent)
        case .file(let file):
            return .file(path: file.path, editorState: file.editorState, remoteHost: file.remoteHost)
        case .browser(let browser):
            return .browser(url: browser.snapshotURL)
        case .diff(let diff):
            if case .commit(let oid, let parent, let shortHash) = diff.sides {
                return .commitDiff(
                    repoRoot: diff.repositoryPath, path: diff.path, origPath: diff.origPath,
                    commitHash: oid, parentHash: parent, shortHash: shortHash,
                    remoteHost: diff.remoteHost
                )
            }
            return .diff(
                repoRoot: diff.repositoryPath, path: diff.path,
                staged: diff.sides.isStaged, untracked: diff.sides.isUntracked,
                origPath: diff.origPath, remoteHost: diff.remoteHost
            )
        case .compare(let compare):
            // A comparison is always against a revision; `.revision` is the
            // only case `openCompare` creates.
            let (oid, name): (String, String) = if case .revision(let oid, let name) = compare.sides {
                (oid, name)
            } else {
                ("", "")
            }
            return .compare(
                repoRoot: compare.repositoryPath, path: compare.path, origPath: compare.origPath,
                targetOID: oid, targetName: name, remoteHost: compare.remoteHost
            )
        }
    }
}

extension Project {
    /// Rebuilds one saved tab, creating and adopting its content, and appends
    /// and selects it, its first pane focused. Returns the tree-order
    /// positions, among the saved panes, of the panes it restored — for
    /// `Workspace.restore` to place the saved focus — or nil, appending
    /// nothing, when no pane of it could be restored.
    ///
    /// `roots` are the folders the project's restored local files are held
    /// to (`restoreRoots(of:)`).
    func restoreTab(
        from saved: ProjectSnapshot.TabSnapshot, histories: [String: String], roots: [String] = []
    ) -> [Int]? {
        var leaf = 0
        var survivingLeaves: [Int] = []
        var documents: [FileDocument] = []
        guard let layout = restoreLayout(
            from: saved.layout, histories: histories, roots: roots, leaf: &leaf, survivingLeaves: &survivingLeaves,
            documents: &documents
        ) else { return nil }
        append(PaneTab(layout: layout, focusedPaneID: layout.allPanes[0].id, customName: saved.customName))
        return survivingLeaves
    }

    /// Where a restored project's local files belong, for holding them
    /// (`FileConfinement.forOpening(_:underAnyOf:)`): its pinned directory,
    /// then the repository — or else the directory — each of its saved
    /// terminals was in, as its panels would root there. A file in none of
    /// them is held to its own directory. Worked out from the snapshot, not
    /// from the restored sessions, since a file's tab may come before the
    /// terminals' tabs; the snapshot keeps no root of its own (it is
    /// TerminalCore's, shared with macOS).
    static func restoreRoots(of saved: ProjectSnapshot) -> [String] {
        var directories: [String] = []
        func visit(_ layout: ProjectSnapshot.LayoutSnapshot) {
            switch layout {
            case .pane(let pane):
                if case .session(let directory, _) = pane.content, directory.hasPrefix("/") {
                    directories.append(directory)
                }
            case .split(_, _, let first, let second):
                visit(first)
                visit(second)
            }
        }
        saved.tabs.forEach { visit($0.layout) }
        var roots = saved.customDirectory.map { [$0] } ?? []
        for directory in directories {
            let root = closestGitRepository(containing: directory) ?? directory
            if !roots.contains(root) { roots.append(root) }
        }
        return roots
    }

    /// Nil when nothing under `saved` can be restored. A split that loses
    /// one side collapses to the other, so a dropped pane leaves its sibling
    /// filling the space. `leaf` counts the saved panes visited, in
    /// tree order; `survivingLeaves` collects the counts of those restored.
    private func restoreLayout(
        from saved: ProjectSnapshot.LayoutSnapshot, histories: [String: String], roots: [String],
        leaf: inout Int, survivingLeaves: inout [Int], documents: inout [FileDocument]
    ) -> PaneNode? {
        switch saved {
        case .pane(let pane):
            defer { leaf += 1 }
            let history = pane.historyKey.flatMap { histories[$0] }
            guard let content = makeContent(
                from: pane.content, restoredHistory: history, roots: roots, documents: &documents
            ) else { return nil }
            survivingLeaves.append(leaf)
            return .pane(Pane(content: content))
        case .split(let axis, let fraction, let first, let second):
            let first = restoreLayout(
                from: first, histories: histories, roots: roots, leaf: &leaf, survivingLeaves: &survivingLeaves,
                documents: &documents
            )
            let second = restoreLayout(
                from: second, histories: histories, roots: roots, leaf: &leaf, survivingLeaves: &survivingLeaves,
                documents: &documents
            )
            guard let first, let second else { return first ?? second }
            return .split(PaneSplit(
                axis: axis, fraction: Self.restoredFraction(fraction), first: first, second: second
            ))
        }
    }

    /// A saved divider position as the layout may use it. One that is not
    /// finite or leaves a side under `PaneTab.minimumShare` — which no drag
    /// or key can produce — comes from a damaged or foreign file, and
    /// becomes an even split rather than a pane too small to see, saved
    /// again at every save after.
    static func restoredFraction(_ fraction: Double) -> CGFloat {
        // Saved as a Double from a CGFloat clamp, so the limit itself may
        // come back a hair outside it.
        let tolerance = 1e-9
        let minimum = Double(PaneTab.minimumShare)
        guard fraction.isFinite, fraction >= minimum - tolerance, fraction <= 1 - minimum + tolerance
        else { return 0.5 }
        return PaneTab.clampedFraction(CGFloat(fraction))
    }

    /// One saved pane's content. A file, and a comparison's working-tree
    /// column, take the document another restored or open view of the same
    /// file already has (`openDocument`) — `documents` holds the ones made
    /// for this tab, not appended yet — as opening them anew would.
    ///
    /// A local file is held to the first of `roots` that holds it, else to
    /// its own directory, checked now — the moment the restore chooses it —
    /// and so is a file another view already has open, when it is that file
    /// (`FileDocument.confine`).
    private func makeContent(
        from saved: ProjectSnapshot.PaneContentSnapshot, restoredHistory: String?, roots: [String],
        documents: inout [FileDocument]
    ) -> PaneContent? {
        func comparison(
            _ repoRoot: String, _ path: String, _ origPath: String?, _ sides: CompareSides, _ remoteHost: String?
        ) -> CompareTab {
            let location = CompareTab.workingLocation(repository: GitDirectory(repoRoot), disconnectedFrom: remoteHost)
            let shared = sides.rightSpec(path: path) == nil
                ? openDocument(atPath: GitDirectory(repoRoot).appending(path), location: location, restoring: documents)
                : nil
            let compare = CompareTab(
                repositoryPath: repoRoot, path: path, origPath: origPath, sides: sides, remoteHost: remoteHost,
                sharing: shared
            )
            documents.append(compare.document)
            return compare
        }
        let content: PaneContent
        switch saved {
        case .session(let workingDirectory, let agent):
            let session = TerminalSession(launch: TerminalSessionLaunch(
                workingDirectory: workingDirectory, restoredHistory: restoredHistory
            ))
            session.restoredAgent = agent
            content = .session(session)
        case .file(let path, let editorState, let remoteHost):
            let location: FileDocument.Location = remoteHost.map { .disconnected(host: $0) } ?? .local
            let confinement = location == .local ? FileConfinement.forOpening(path, underAnyOf: roots) : nil
            let document: FileDocument
            if let shared = openDocument(atPath: path, location: location, restoring: documents) {
                if let confinement { shared.confine(confinement) }
                document = shared
            } else {
                document = FileDocument(path: path, location: location, confinement: confinement)
            }
            documents.append(document)
            content = .file(FileTab(document: document, editorState: editorState))
        case .browser(let url):
            // Restored in the background, as macOS's: the page loads, the
            // keyboard stays where the restored focus puts it. The file is
            // untrusted, and no user is looking: a web page loads, a local
            // file waits in the address field for Return, and anything else
            // — a `data:` page, an address past the model's bound — leaves
            // an empty browser (`BrowserLoadPolicy`, `.restored`).
            content = .browser(BrowserTab(initialURL: url, source: .restored, initialFocus: .none))
        case .diff(let repoRoot, let path, let staged, let untracked, let origPath, let remoteHost):
            content = .diff(comparison(
                repoRoot, path, origPath, CompareSides(staged: staged, untracked: untracked), remoteHost
            ))
        case .commitDiff(let repoRoot, let path, let origPath, let oid, let parent, let shortHash, let remoteHost):
            content = .diff(comparison(
                repoRoot, path, origPath, .commit(oid: oid, parent: parent, shortHash: shortHash), remoteHost
            ))
        case .compare(let repoRoot, let path, let origPath, let oid, let name, let remoteHost):
            content = .compare(comparison(repoRoot, path, origPath, .revision(oid: oid, name: name), remoteHost))
        }
        adopt(content)
        return content
    }
}

// MARK: - What a window would show

extension SessionSnapshot {
    /// Whether restoring this window would bring back anything: a pane, in
    /// some tab of some project. Every pane a snapshot can name — terminal,
    /// file, browser, diff, comparison — is one this build makes
    /// (`makeContent`), and a saved tab always holds one, so this answers
    /// without making anything.
    var hasRestorableContent: Bool {
        projects.contains { !$0.tabs.isEmpty }
    }
}

// MARK: - History keys

extension SessionSnapshot {
    /// Every `historyKey` the snapshot's panes name.
    var historyKeys: Set<String> {
        var keys = Set<String>()
        _ = mappingHistoryKeys { key in
            keys.insert(key)
            return key
        }
        return keys
    }

    /// The snapshot with each pane's `historyKey` replaced by `transform`'s
    /// answer for it; nil removes the key.
    func mappingHistoryKeys(_ transform: (String) -> String?) -> SessionSnapshot {
        var mapped = self
        for project in mapped.projects.indices {
            for tab in mapped.projects[project].tabs.indices {
                let layout = mapped.projects[project].tabs[tab].layout
                mapped.projects[project].tabs[tab].layout = Self.mappingHistoryKeys(in: layout, transform)
            }
        }
        return mapped
    }

    private static func mappingHistoryKeys(
        in layout: ProjectSnapshot.LayoutSnapshot, _ transform: (String) -> String?
    ) -> ProjectSnapshot.LayoutSnapshot {
        switch layout {
        case .pane(var pane):
            pane.historyKey = pane.historyKey.flatMap(transform)
            return .pane(pane)
        case .split(let axis, let fraction, let first, let second):
            return .split(
                axis: axis, fraction: fraction,
                first: mappingHistoryKeys(in: first, transform),
                second: mappingHistoryKeys(in: second, transform)
            )
        }
    }
}

// MARK: - The file

/// The saved windows on disk: `AppPaths.sessionSnapshotFile`, holding
/// `{"windows": [SessionSnapshot]}` — byte for byte what macOS keeps under
/// its `sessionSnapshot` defaults key, so a snapshot exported from a Mac
/// (`defaults export`, then the key's data) restores here.
///
/// A file rather than `UserDefaults`, which on Linux writes a plist named
/// after the process and loses writes unless `synchronize()` is called.
///
/// Main-actor bound, like everything here: TerminalCore's `SessionSnapshot`
/// conforms to `Codable` on the main actor, so it cannot be decoded off it.
public enum SessionSnapshotFile {
    private struct Windows: Codable {
        var windows: [SessionSnapshot]
    }

    /// The windows in `data`: the multi-window format, or the older
    /// single-window one. Throws when it is neither.
    public static func decode(_ data: Data) throws -> [SessionSnapshot] {
        do {
            return try JSONDecoder().decode(Windows.self, from: data).windows
        } catch {
            // Before multiple windows the value was one window's snapshot.
            guard let single = try? JSONDecoder().decode(SessionSnapshot.self, from: data) else {
                throw error
            }
            return [single]
        }
    }

    public static func encode(_ windows: [SessionSnapshot]) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(Windows(windows: windows))
    }

    /// The saved windows, or none when there is no file. A file that does
    /// not decode is also none — a lost layout is not worth refusing to
    /// start over — and is left in place for inspection.
    public static func load(from url: URL) -> [SessionSnapshot] {
        guard let data = try? PrivateFile.readRegularFile(at: url, maximumSize: maximumFileSize) else { return [] }
        return (try? decode(data)) ?? []
    }

    /// Larger files are not read: a real snapshot is a few kilobytes per
    /// project. The history file's bound, so neither can stall a launch.
    public static let maximumFileSize = TerminalHistoryStore.maximumFileSize

    /// What is at `url`: nothing, the saved windows, or a file that exists
    /// but could not be read or decoded — which `WorkspaceStore` moves aside
    /// before anything is saved over it.
    public enum ReadResult {
        case missing
        case windows([SessionSnapshot])
        case unreadable(any Error)
    }

    /// A FIFO, a directory, a device or a file over `maximumFileSize` at
    /// `url` is unreadable, never read: see `PrivateFile.readRegularFile`.
    public static func read(from url: URL) -> ReadResult {
        let data: Data
        do {
            data = try PrivateFile.readRegularFile(at: url, maximumSize: maximumFileSize)
        } catch let error as POSIXError where error.code == .ENOENT {
            // The only read failure that means there is nothing to lose. A
            // dangling link is one too: the next save writes through it.
            return .missing
        } catch {
            return .unreadable(error)
        }
        do {
            return .windows(try decode(data))
        } catch {
            return .unreadable(error)
        }
    }

    /// Writes atomically with mode 0600 from the start, creating the
    /// directory (0700). Throws `EFBIG`, writing nothing, when the windows
    /// encode to more than `maximumSize`: the next launch would refuse that
    /// file whole, so the one on disk — which it can read — is kept rather
    /// than lose every window to one runaway field.
    public static func save(_ windows: [SessionSnapshot], to url: URL, maximumSize: Int = maximumFileSize) throws {
        try write(encode(windows), to: url, maximumSize: maximumSize)
    }

    /// `save`, for windows already encoded (`encode`): how `WorkspaceStore`
    /// compares the bytes with the last ones it wrote before writing.
    static func write(_ data: Data, to url: URL, maximumSize: Int = maximumFileSize) throws {
        guard data.count <= maximumSize else { throw POSIXError(.EFBIG) }
        try PrivateFile.write(data, to: url)
    }
}
