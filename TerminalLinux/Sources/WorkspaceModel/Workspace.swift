//
//  Workspace.swift
//  TerminalLinux
//
//  Ported in part from terminal/TerminalManager.swift at c8401e4.
//

#if canImport(Combine)
import Combine
#else
import OpenCombine
#endif
import Foundation
import TerminalCore

/// Everything one window shows: its projects, which is selected, and the
/// sidebar state the snapshot saves. The Linux counterpart of the macOS
/// `TerminalManager`; as on macOS, the app makes one per window.
///
/// Ownership: the workspace owns its projects, each project its tabs and
/// content objects, each content object its surface. The app owns the
/// workspace and injects what the model cannot do itself — making surfaces
/// (`surfaceFactory`), prompting about unsaved edits (`confirmUnsavedClose`),
/// and the commands whose features live outside the model (`setHook`).
///
/// Who mutates what: only the model's own methods, on the main actor. Views
/// observe `objectWillChange`, which re-publishes every change below it —
/// projects, tabs, layouts, session titles — so one coalesced subscription
/// can drive the sidebar, the tab strip and autosave.
///
/// Saving and restoring is `WorkspaceStore` (Workspace+Persistence.swift);
/// opening projects from the command line is there too. Find and Save routing
/// is in Workspace+FocusedContent.swift. Agent attention and the roster are
/// the agent model's (`AgentModel.AgentMonitor`), which reads the workspace.
public final class Workspace: nonisolated ObservableObject {
    @Published public private(set) var projects: [Project] = []
    @Published public private(set) var selectedProjectID: UUID?
    @Published public var isLeftSidebarVisible = true
    @Published public var isRightPanelVisible = false
    @Published public var rightPanel: RightPanel = .files
    /// The debug FPS badge in the header, toggled from the palette. Not
    /// saved, as on macOS: every launch starts with it hidden.
    @Published public var isFPSCounterVisible = false
    /// The right-panel views the app has. The panel commands are disabled
    /// for a panel not listed; the panel host adds each panel as it is
    /// registered. Empty in tests that run the model without the app, so
    /// there those commands are reserved but inert.
    @Published public var availablePanels: Set<RightPanel> = []

    /// Makes each pane's surface. Weak: the app owns the factory, and the
    /// factory usually owns the workspace.
    public weak var surfaceFactory: (any PaneSurfaceFactory)?
    /// Asked before content with unsaved edits closes. Returns true to close
    /// it, or false to keep it open — which keeps the rest of a batch close
    /// open too, content answered earlier included. Saves when the user
    /// chooses Save; for Don't Save it leaves the edits alone, since the
    /// close is what discards them and a later prompt in the same batch may
    /// still cancel it. Set by the editor package; while nil — in tests that
    /// run the model without it — unsaved content does not close, and a
    /// batch closes only its clean content.
    public var confirmUnsavedClose: (@MainActor (PaneContent) async -> Bool)?
    /// Bells and desktop notifications from every session; see
    /// `SessionAlert`. Delivered synchronously on the main actor.
    public let alerts = PassthroughSubject<SessionAlert, Never>()
    /// Runs a Find action in a file pane or a comparison's editable column.
    /// Set by the editor package; while nil, Find in those panes does
    /// nothing and `canFind` says so. See `performFindAction(_:)`.
    public var performEditorFind: (@MainActor (PaneContent, FindAction) -> Void)?
    /// Saves a file pane or a comparison's editable column. Set by the editor
    /// package; see `saveSelectedFile()`.
    public var saveEditorContent: (@MainActor (PaneContent) -> Void)?
    /// Opens a URL in a browser in a new window — a page link's Open Link in
    /// New Window — from `source`, which the new window's browser loads it
    /// as. The app sets it; the model knows no window but its own. While
    /// nil, the link opens in a new tab here instead.
    public var openBrowserWindow: (@MainActor (_ url: String, _ source: BrowserURLSource) -> Void)?
    /// Called as each piece of content closes — its surface closed, its pane
    /// or project gone — in the same turn, with what is focused now: the
    /// selected project's focused pane, nil for none. The app moves the
    /// keyboard there when the closed content had it. The views follow the
    /// model only on a later turn, after the events already queued behind
    /// the close — Ctrl+Shift+W, then typing — which would otherwise reach
    /// the closed pane's widget, still the window's focus: a closed editor
    /// took the text. While nil, the views' own focus move is all there is.
    public var contentClosed: (@MainActor (_ closed: PaneContent, _ focused: PaneContent?) -> Void)?

    /// Handlers for the commands whose features live outside the model, each
    /// with the condition installed with it, for when a command can act on
    /// what only its package knows.
    private var hooks: [CommandID: Hook] = [:]
    private typealias Hook = (run: @MainActor (Workspace) -> Void, isEnabled: (@MainActor (Workspace) -> Bool)?)
    private var observations: [UUID: AnyCancellable] = [:]
    private var projectCounter = 0

    public init() {}

    public var selectedProject: Project? { projects.first { $0.id == selectedProjectID } }
    public var selectedSession: TerminalSession? { selectedProject?.selectedSession }

    // MARK: - Projects

    /// Opens a project after the selected one, with one terminal, and
    /// selects it. With `directory` the project is named after it, pinned to
    /// it, and its terminal starts there — how a directory passed on the
    /// command line opens.
    @discardableResult
    public func newProject(directory: String? = nil) -> Project {
        let project = makeProject()
        if let directory {
            project.rename(to: URL(fileURLWithPath: directory, isDirectory: true).lastPathComponent)
            project.setCustomDirectory(directory)
        }
        project.newSession(directory: directory)
        insertNextToSelected(project)
        return project
    }

    /// Opens the new project next to the current one rather than at the end,
    /// and selects it.
    func insertNextToSelected(_ project: Project) {
        if let index = projects.firstIndex(where: { $0.id == selectedProjectID }) {
            projects.insert(project, at: index + 1)
        } else {
            projects.append(project)
        }
        selectedProjectID = project.id
    }

    /// Closes a project, ending its terminals and closing every other
    /// pane's surface (`Project.terminateAll`). Selection moves to its
    /// neighbour.
    ///
    /// Running terminals are not asked about (a product decision kept from
    /// macOS), but unsaved files and diffs are: when the project has any,
    /// each goes through `confirmUnsavedClose` first, all or nothing as a
    /// batch close does (`confirmClosingUnsaved`), and the project closes
    /// only once every prompt let its document go — after the prompts, on a
    /// later turn. With nothing installed to ask, a project holding unsaved
    /// edits stays open. macOS closes it and loses them.
    public func close(_ project: Project) {
        guard projects.contains(where: { $0.id == project.id }) else { return }
        guard project.hasUnsavedContent else { return closeNow(project) }
        Task { @MainActor [weak self] in
            guard let self, await confirmClosingUnsaved(in: [project]) else { return }
            closeNow(project)
        }
    }

    /// `close(_:)` once nothing unsaved stands in the way.
    private func closeNow(_ project: Project) {
        guard let index = projects.firstIndex(where: { $0.id == project.id }) else { return }
        project.terminateAll()
        projects.remove(at: index)
        observations[project.id] = nil
        if selectedProjectID == project.id {
            selectedProjectID = projects.isEmpty ? nil : projects[min(index, projects.count - 1)].id
        }
        if let contentClosed {
            for content in project.tabs.flatMap(\.allContents) {
                contentClosed(content, selectedProject?.focusedContent)
            }
        }
        // Every panel follows the selected session, so with no project left
        // there is nothing for the right panel to show.
        if projects.isEmpty { isRightPanelVisible = false }
    }

    /// Moves project `draggedID` to `targetID`'s position: after it when
    /// moving down, before it when moving up.
    public func moveProject(_ draggedID: UUID, to targetID: UUID) {
        guard draggedID != targetID,
              let from = projects.firstIndex(where: { $0.id == draggedID }),
              let to = projects.firstIndex(where: { $0.id == targetID }) else { return }
        var reordered = projects
        reordered.insert(reordered.remove(at: from), at: to)
        projects = reordered
    }

    public func select(projectID: UUID) {
        guard projectID != selectedProjectID,
              projects.contains(where: { $0.id == projectID }) else { return }
        selectedProjectID = projectID
    }

    /// Selects the project at `index` in sidebar order; out of range does
    /// nothing.
    public func selectProject(index: Int) {
        guard projects.indices.contains(index) else { return }
        selectedProjectID = projects[index].id
    }

    public func selectNextProject() { shiftProjectSelection(by: 1) }
    public func selectPreviousProject() { shiftProjectSelection(by: -1) }

    private func shiftProjectSelection(by offset: Int) {
        guard let current = projects.firstIndex(where: { $0.id == selectedProjectID }) else { return }
        selectedProjectID = projects[(current + offset + projects.count) % projects.count].id
    }

    /// Creates a project, numbers its fallback name, and forwards its changes.
    func makeProject() -> Project {
        projectCounter += 1
        let project = Project(fallbackName: "Project \(projectCounter)")
        adopt(project)
        return project
    }

    func adopt(_ project: Project) {
        project.workspace = self
        observations[project.id] = project.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
    }

    /// Appends a restored project; see `restore(from:histories:)`.
    func appendRestored(_ project: Project) {
        projects.append(project)
    }

    func dropRestored(_ project: Project) {
        observations[project.id] = nil
    }

    // MARK: - Sessions

    /// A terminal in a new tab of the selected project, or a new project
    /// when there is none.
    public func newSession() {
        guard let project = selectedProject else {
            newProject()
            return
        }
        project.newSession()
    }

    /// Closes the focused pane; with no tabs left, closes the project itself
    /// (macOS ⌘W).
    public func closeSelectedTab() {
        guard let project = selectedProject else { return }
        if project.tabs.isEmpty {
            close(project)
        } else {
            project.closeFocusedPane()
        }
    }

    /// Selects the project, tab and pane of session `id` — what clicking a
    /// notification does. False when the session has closed since.
    @discardableResult
    public func revealSession(id: UUID) -> Bool {
        for project in projects where project.reveal(contentID: id) {
            selectedProjectID = project.id
            return true
        }
        return false
    }

    /// The focused content when it is a terminal: what Clear Terminal and
    /// the terminal find bar act on.
    public var focusedSession: TerminalSession? {
        if case .session(let session)? = selectedProject?.focusedContent { return session }
        return nil
    }

    /// Ends every terminal and closes every other surface, at quit.
    public func terminateAll() {
        projects.forEach { $0.terminateAll() }
    }

    // MARK: - Panels

    /// Shows `panel`, or hides the right panel when it is already showing it.
    public func togglePanel(_ panel: RightPanel) {
        if isRightPanelVisible && rightPanel == panel {
            isRightPanelVisible = false
        } else {
            rightPanel = panel
            isRightPanelVisible = true
        }
    }

    // MARK: - Command hooks

    /// Installs (or with nil removes) the handler for a command the model
    /// cannot run itself; see `Command.Action.hook`. Each package sets its
    /// own commands' hooks at startup. A command whose hook is missing is
    /// disabled, so its key does nothing rather than something wrong.
    ///
    /// `isEnabled` is the hook owner's say on whether the command can act
    /// now — Zoom Out at the smallest size cannot — on top of the table's
    /// own condition; nil, the default, adds none. A disabled command lets
    /// its key through to the terminal. It is asked whenever the command's
    /// state is, so keep it cheap. Replaced, or removed, with the hook.
    public func setHook(
        _ hook: (@MainActor (Workspace) -> Void)?, isEnabled: (@MainActor (Workspace) -> Bool)? = nil,
        for command: CommandID
    ) {
        hooks[command] = hook.map { (run: $0, isEnabled: isEnabled) }
    }

    public func hasHook(for command: CommandID) -> Bool { hooks[command] != nil }

    /// The condition installed with `command`'s hook; true when there is
    /// none.
    func hookIsEnabled(_ command: CommandID) -> Bool { hooks[command]?.isEnabled?(self) ?? true }

    func runHook(_ command: CommandID) {
        hooks[command]?.run(self)
    }
}
