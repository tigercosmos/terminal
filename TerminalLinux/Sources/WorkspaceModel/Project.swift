//
//  Project.swift
//  TerminalLinux
//
//  Ported in part from terminal/Project.swift at c8401e4.
//

#if canImport(Combine)
import Combine
#else
import OpenCombine
#endif
import Foundation
import TerminalCore

/// A project groups tabs and is one row in the left sidebar.
///
/// A new project starts with one terminal. Closing its last tab leaves it open
/// and empty; only `Workspace.close(_:)` removes it — a product decision kept
/// from macOS, so a project row never vanishes under the user.
///
/// Invariants: `selectedTabID` is nil or names a tab in `tabs`, and is nil
/// only when `tabs` is empty.
///
/// Mutated only through its methods, on the main actor. Every change to the
/// project, its tabs, or their content objects is re-published through
/// `objectWillChange`, so one subscription on the workspace sees everything —
/// what the sidebar, the tab strip and autosave observe.
///
/// `panelRoot` is in Project+PanelRoot.swift, `updateFilePaths` in
/// Workspace+FocusedContent.swift, `openFile`/`openFileToSide` in
/// Project+Files.swift and `openDiff`/`openCommitDiff`/`openCompare` in
/// Project+Compare.swift.
public final class Project: nonisolated ObservableObject, nonisolated Identifiable {
    public nonisolated let id = UUID()

    /// User-assigned name; nil when the name follows the selected session's
    /// title.
    @Published public private(set) var customName: String?
    /// User-pinned project directory ("Set Project Directory…"). Also where
    /// new terminals start. Nil means automatic.
    @Published public private(set) var customDirectory: String?
    @Published public private(set) var tabs: [PaneTab] = []
    @Published public private(set) var selectedTabID: UUID? {
        didSet {
            guard selectedTabID != oldValue, let selectedTabID else { return }
            recentTabIDs.removeAll { $0 == selectedTabID }
            recentTabIDs.insert(selectedTabID, at: 0)
        }
    }

    /// The name shown when there is neither a custom name nor a title.
    public let fallbackName: String
    /// The workspace holding this project, for the surface factory, alerts
    /// and the unsaved-changes prompt. Set when the workspace adopts it.
    weak var workspace: Workspace?

    /// Tab IDs, most recently selected first, for the Ctrl+Tab switcher.
    private var recentTabIDs: [UUID] = []
    /// Forwarding subscriptions, keyed by tab or content object ID.
    private var observations: [UUID: AnyCancellable] = [:]

    /// A project with no tabs. `Workspace.newProject` adds the first session;
    /// a restore adds its saved tabs instead.
    public init(fallbackName: String) {
        self.fallbackName = fallbackName
    }

    public var name: String {
        if let customName { return customName }
        guard let title = selectedSession?.title,
              !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return fallbackName }
        return title
    }

    /// User-authored labels are trimmed and nothing else; empty means none.
    public static func normalizedCustomName(_ name: String?) -> String? {
        guard let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else { return nil }
        return trimmed
    }

    public func rename(to name: String?) {
        customName = Self.normalizedCustomName(name)
    }

    /// Pins the project to `directory`, or returns it to automatic with nil.
    public func setCustomDirectory(_ directory: String?) {
        customDirectory = directory
    }

    // MARK: - Derived

    /// Every terminal in every tab.
    public var sessions: [TerminalSession] { tabs.flatMap(\.sessions) }
    public var selectedTab: PaneTab? { tabs.first { $0.id == selectedTabID } }
    public var focusedContent: PaneContent? { selectedTab?.focusedContent }
    public var canSplit: Bool { selectedTab?.canSplit ?? false }
    public var hasSplitPanes: Bool { selectedTab?.hasMultiplePanes ?? false }
    public var hasFiles: Bool { tabs.contains { $0.allContents.contains(where: \.isFile) } }
    public var hasDiffs: Bool { tabs.contains { $0.allContents.contains(where: \.isDiff) } }

    /// The terminal the panels follow: the focused one, else one sharing the
    /// tab, else the session the tab's file was opened from, else the
    /// project's first.
    public var selectedSession: TerminalSession? {
        if case .session(let session)? = focusedContent { return session }
        return selectedTab?.sessions.first ?? selectedTab?.contextSession ?? sessions.first
    }

    /// Tabs by recency of use, selected first; tabs never selected follow in
    /// strip order, so the list always covers every tab.
    public var tabsByRecency: [PaneTab] {
        var seen = Set<UUID>()
        var ordered: [PaneTab] = []
        func add(_ tab: PaneTab) {
            if seen.insert(tab.id).inserted { ordered.append(tab) }
        }
        if let selectedTab { add(selectedTab) }
        for id in recentTabIDs {
            if let tab = tabs.first(where: { $0.id == id }) { add(tab) }
        }
        tabs.forEach(add)
        return ordered
    }

    /// Forgets recency, leaving strip order behind the selected tab. A
    /// restore selects each tab as it rebuilds it, which is not use.
    public func resetRecency() {
        recentTabIDs = selectedTabID.map { [$0] } ?? []
    }

    // MARK: - Sessions

    /// Opens a terminal in a new tab after the selected one and selects it.
    /// It starts in `directory`, else the pinned project directory, else the
    /// selected terminal's directory, else home.
    @discardableResult
    public func newSession(
        directory: String? = nil, commandArguments: [String]? = nil,
        environmentPath: String? = nil
    ) -> TerminalSession {
        let session = makeSession(TerminalSessionLaunch(
            workingDirectory: directory ?? customDirectory ?? selectedSession?.currentDirectoryPath,
            commandArguments: commandArguments, environmentPath: environmentPath
        ))
        let tab = makeTab(content: .session(session))
        insertNextToSelected(tab)
        selectedTabID = tab.id
        return session
    }

    /// Splits the focused pane with a new terminal on `edge`. Does nothing
    /// while a diff or comparison is focused.
    public func split(toward edge: PaneDropEdge) {
        guard let tab = selectedTab, tab.canSplit else { return }
        split(tab, beside: tab.focusedPaneID, toward: edge)
    }

    private func split(_ tab: PaneTab, beside paneID: UUID, toward edge: PaneDropEdge) {
        let session = makeSession(TerminalSessionLaunch(
            workingDirectory: customDirectory ?? selectedSession?.currentDirectoryPath
        ))
        let pane = Pane(content: .session(session))
        tab.split(pane, toward: edge, beside: paneID)
    }

    /// A terminal beside exactly pane `targetPaneID`, for the automation API
    /// (`pane.split`). It starts in `directory`, else the target terminal's
    /// own directory — or, beside a file, the tab's first terminal's, else
    /// the terminal the tab was opened from. Focus follows only with
    /// `focus`: the safe default at the API boundary is false, so a
    /// background agent cannot take the keyboard from the user. Nil when the
    /// pane is in none of this project's tabs or cannot be split beside.
    public func automationSplitTerminal(
        beside targetPaneID: UUID, toward edge: PaneDropEdge, directory: String?, focus: Bool
    ) -> (tab: PaneTab, pane: Pane, session: TerminalSession)? {
        guard let tab = tabs.first(where: { $0.layout.contains(targetPaneID) }),
              let target = tab.allPanes.first(where: { $0.id == targetPaneID }),
              target.content.canSplit
        else { return nil }

        let contextDirectory: String? = switch target.content {
        case .session(let session): session.currentDirectoryPath
        default: tab.sessions.first?.currentDirectoryPath ?? tab.contextSession?.currentDirectoryPath
        }
        // macOS's `makeSession` falls back as `newSession` does, past a
        // target with no directory to the pin and the selected terminal.
        let session = makeSession(TerminalSessionLaunch(
            workingDirectory: directory ?? contextDirectory ?? customDirectory ?? selectedSession?.currentDirectoryPath
        ))
        let pane = Pane(content: .session(session))
        tab.split(pane, toward: edge, beside: targetPaneID, focusInserted: focus)
        if focus { selectedTabID = tab.id }
        return (tab, pane, session)
    }

    /// Ends every terminal and closes every other pane's surface, as
    /// closing each pane would, for closing the project or quitting.
    /// Nothing is confirmed: closing a project is never asked about.
    public func terminateAll() {
        tabs.flatMap(\.allContents).forEach { end($0, terminate: true) }
    }

    // MARK: - Selection and order

    public func select(tabID: UUID) {
        guard tabs.contains(where: { $0.id == tabID }) else { return }
        selectedTabID = tabID
    }

    /// Selects the tab at `index` in strip order; out of range does nothing.
    public func select(index: Int) {
        guard tabs.indices.contains(index) else { return }
        selectedTabID = tabs[index].id
    }

    public func selectNext() { shiftSelection(by: 1) }
    public func selectPrevious() { shiftSelection(by: -1) }

    private func shiftSelection(by offset: Int) {
        guard let current = tabs.firstIndex(where: { $0.id == selectedTabID }) else { return }
        selectedTabID = tabs[(current + offset + tabs.count) % tabs.count].id
    }

    /// Moves tab `draggedID` to `targetID`'s position: after it when moving
    /// right, before it when moving left. Selection stays with its tab.
    public func moveTab(_ draggedID: UUID, to targetID: UUID) {
        guard draggedID != targetID,
              let from = tabs.firstIndex(where: { $0.id == draggedID }),
              let to = tabs.firstIndex(where: { $0.id == targetID }) else { return }
        var reordered = tabs
        reordered.insert(reordered.remove(at: from), at: to)
        tabs = reordered
    }

    /// Grafts tab `draggedID` into tab `targetTabID` beside one of its panes,
    /// keeping the dragged tab's splits; the dragged tab disappears. Returns
    /// false, changing nothing, when any ID does not match.
    @discardableResult
    public func moveTab(
        _ draggedID: UUID, into targetTabID: UUID, toward edge: PaneDropEdge,
        beside targetPaneID: UUID
    ) -> Bool {
        guard draggedID != targetTabID,
              let draggedIndex = tabs.firstIndex(where: { $0.id == draggedID }),
              let target = tabs.first(where: { $0.id == targetTabID }),
              target.layout.contains(targetPaneID) else { return false }
        let dragged = tabs[draggedIndex]
        target.insert(
            dragged.layout, focusedPaneID: dragged.focusedPaneID, toward: edge, beside: targetPaneID
        )
        if target.contextSession == nil { target.contextSession = dragged.contextSession }
        // The contents stay alive and keep their own forwarding; only the
        // emptied tab's goes.
        observations[draggedID] = nil
        recentTabIDs.removeAll { $0 == draggedID }
        tabs.remove(at: draggedIndex)
        selectedTabID = targetTabID
        return true
    }

    /// Selects the tab and pane holding content `contentID`. False when this
    /// project has no such content.
    @discardableResult
    public func reveal(contentID: UUID) -> Bool {
        for tab in tabs {
            guard let paneID = tab.paneID(forContent: contentID) else { continue }
            // Every pane that gains focus reveals itself, usually in the tab
            // already selected; assigning regardless would publish a change —
            // a render and a scheduled autosave — for nothing.
            if selectedTabID != tab.id { selectedTabID = tab.id }
            tab.focus(paneID: paneID)
            return true
        }
        return false
    }

    // MARK: - Closing

    /// Closes one piece of content and its pane, dropping the tab when that
    /// was its last pane. A terminal is terminated unless `terminate` is
    /// false (it has already exited). Content with unsaved edits goes through
    /// `Workspace.confirmUnsavedClose` first, which may keep it open.
    public func closeContent(_ content: PaneContent, terminate: Bool = true) {
        closeBatch([content], terminate: terminate)
    }

    /// Closes the focused pane of the selected tab.
    public func closeFocusedPane() {
        guard let content = focusedContent else { return }
        closeContent(content)
    }

    /// Closes a whole tab: every pane it holds.
    public func close(_ tab: PaneTab) { closeBatch(tab.allContents) }

    public func closeOthers(_ keep: PaneTab) {
        selectedTabID = keep.id
        closeBatch(tabs.filter { $0.id != keep.id }.flatMap(\.allContents))
    }

    public func closeToRight(of tab: PaneTab) {
        guard let index = tabs.firstIndex(where: { $0.id == tab.id }) else { return }
        closeBatch(tabs[(index + 1)...].flatMap(\.allContents))
    }

    /// Closes every file pane, leaving the rest of split tabs open.
    public func closeFiles() { closeBatch(tabs.flatMap(\.allContents).filter(\.isFile)) }
    public func closeDiffs() { closeBatch(tabs.flatMap(\.allContents).filter(\.isDiff)) }
    /// Closes every tab, leaving the project open and empty.
    public func closeAll() { closeBatch(tabs.flatMap(\.allContents)) }

    /// Closes several pieces of content, all or none. Unsaved ones are
    /// confirmed first, one prompt at a time, and nothing closes until every
    /// prompt is answered: cancelling any of them leaves the whole batch
    /// open, unsaved content answered earlier included. That is what macOS
    /// documents; its own loop closes each unsaved file as soon as its
    /// prompt is answered, so a later Cancel there has already lost the
    /// earlier ones.
    ///
    /// With no prompt installed, the clean content closes and the unsaved
    /// stays open: nothing can ask about it, and nothing unsaved is lost.
    private func closeBatch(_ targets: [PaneContent], terminate: Bool = true) {
        // One prompt per document, none for one another view keeps open
        // (`unsavedToConfirm`, Workspace+Unsaved.swift).
        let dirty = unsavedToConfirm(closing: targets)
        guard !dirty.isEmpty, let confirm = workspace?.confirmUnsavedClose else {
            targets.filter { content in !dirty.contains { $0.id == content.id } }.forEach { remove($0, terminate: terminate) }
            return
        }
        Task { @MainActor in
            for content in dirty where content.isDirty {
                guard await confirm(content) else { return }
            }
            // The prompts took time: what closed meanwhile — a shell that
            // exited — is not closed twice.
            let open = targets.filter { content in tabs.contains { $0.paneID(forContent: content.id) != nil } }
            open.forEach { remove($0, terminate: terminate) }
        }
    }

    /// Ends `content` and removes its pane — and its tab, when that was the
    /// last pane — moving selection to the neighbouring tab, then tells the
    /// app (`Workspace.contentClosed`), which hands the keyboard on.
    private func remove(_ content: PaneContent, terminate: Bool) {
        observations[content.id] = nil
        end(content, terminate: terminate)
        for tab in tabs {
            guard let paneID = tab.paneID(forContent: content.id) else { continue }
            if !tab.removePane(paneID) { removeTab(tab.id) }
            break
        }
        workspace?.contentClosed?(content, workspace?.selectedProject?.focusedContent)
    }

    /// Ends what `content` runs: its terminal, unless `terminate` is false
    /// (it has already exited), or its surface.
    private func end(_ content: PaneContent, terminate: Bool) {
        switch content {
        case .session(let session):
            if terminate { session.terminate() }
        case .file, .browser, .diff, .compare:
            content.surface?.close()
        }
    }

    private func removeTab(_ tabID: UUID) {
        guard let index = tabs.firstIndex(where: { $0.id == tabID }) else { return }
        observations[tabID] = nil
        recentTabIDs.removeAll { $0 == tabID }
        tabs.remove(at: index)
        if selectedTabID == tabID {
            selectedTabID = tabs.isEmpty ? nil : tabs[min(index, tabs.count - 1)].id
        }
    }

    // MARK: - Building tabs and content

    /// Creates a session, makes its surface, and wires its exit and alerts.
    func makeSession(_ launch: TerminalSessionLaunch) -> TerminalSession {
        let session = TerminalSession(launch: launch)
        adopt(.session(session))
        return session
    }

    /// Registers a content object: forwards its changes, asks the factory
    /// for its surface, and routes the surface's layout events here.
    func adopt(_ content: PaneContent) {
        let contentID = content.id
        observations[contentID] = content.changes
            .sink { [weak self] _ in self?.objectWillChange.send() }
        let factory = workspace?.surfaceFactory
        switch content {
        case .session(let session):
            session.onExited = { [weak self] session in
                // Already gone: drop the pane without a second terminate.
                self?.closeContent(.session(session), terminate: false)
            }
            session.onAlert = { [weak self] alert in self?.workspace?.alerts.send(alert) }
            guard let surface = factory?.makeTerminalSurface(for: session) else { return }
            session.attach(surface)
            // The session handles its own events; focus and split requests
            // are layout, so they come here first.
            surface.eventHandler = { [weak self, weak session] event in
                guard let session else { return }
                if self?.handleLayoutEvent(event, contentID: contentID) != true {
                    session.handle(event)
                }
            }
        case .file(let file):
            file.surface = factory?.makeSurface(for: content)
            file.surface?.eventHandler = { [weak self] event in
                self?.handleLayoutEvent(event, contentID: contentID)
            }
        case .browser(let browser):
            browser.surface = factory?.makeSurface(for: content) as? (any BrowserPaneSurface)
            // The page's title and address are the browser's own; focus and
            // the links it opens elsewhere are layout.
            browser.surface?.eventHandler = { [weak self, weak browser] event in
                if self?.handleLayoutEvent(event, contentID: contentID) != true {
                    browser?.handle(event)
                }
            }
        case .diff(let compare), .compare(let compare):
            compare.surface = factory?.makeSurface(for: content)
            compare.surface?.eventHandler = { [weak self] event in
                self?.handleLayoutEvent(event, contentID: contentID)
            }
        }
    }

    /// Focus entering a pane selects it, its tab and its project; a context
    /// menu split splits beside it, and a link opened in a new browser opens
    /// one (Project+Browser.swift). Returns whether `event` was one of those.
    @discardableResult
    private func handleLayoutEvent(_ event: PaneSurfaceEvent, contentID: UUID) -> Bool {
        switch event {
        case .focusChanged(true):
            if reveal(contentID: contentID) { workspace?.select(projectID: id) }
            return true
        case .focusChanged(false):
            return true
        case .requestedSplit(let edge):
            guard let tab = tabs.first(where: { $0.paneID(forContent: contentID) != nil }),
                  let paneID = tab.paneID(forContent: contentID),
                  tab.allPanes.first(where: { $0.id == paneID })?.content.canSplit == true
            else { return true }
            split(tab, beside: paneID, toward: edge)
            return true
        case .requestedBrowser(let url, let placement):
            openRequestedBrowser(url, placement: placement, from: contentID)
            return true
        default:
            return false
        }
    }

    func makeTab(content: PaneContent) -> PaneTab {
        let tab = PaneTab(content: content)
        register(tab)
        return tab
    }

    /// Forwards a tab's own changes — layout, focus, zoom, name.
    func register(_ tab: PaneTab) {
        observations[tab.id] = tab.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
    }

    /// Opens new tabs beside the selection rather than at the end.
    func insertNextToSelected(_ tab: PaneTab) {
        if let index = tabs.firstIndex(where: { $0.id == selectedTabID }) {
            tabs.insert(tab, at: index + 1)
        } else {
            tabs.append(tab)
        }
    }

    /// Appends `tab` and selects it — used by restore, which builds tabs in
    /// saved order. Its contents must already be adopted.
    func append(_ tab: PaneTab) {
        register(tab)
        tabs.append(tab)
        selectedTabID = tab.id
    }
}
