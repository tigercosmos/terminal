//
//  FilesPanel.swift
//  TerminalLinux
//
//  Ported from terminal/RightSidebarView.swift (`FileTreePanel`, the Files
//  half of `syncModels`, `rootBadge`) at c8401e4.
//

#if canImport(Combine)
import Combine
#else
import OpenCombine
#endif
import CGtk
import CGtkSupport
import Foundation
import GtkInterop
import ShellInterfaces
import ShellPanels
import TerminalCore
import WorkspaceModel

/// The Files panel: the directory the panels follow, as a lazily expanded
/// tree with Git badges, and the file actions on its rows.
///
/// Port of the macOS `FileTreePanel` over the same `FileTreeModel` (which
/// lists, expands, renames, creates and trashes) and `GitStatusModel`
/// (which says what changed). What it does, and where:
/// - **Rows** come from the model's flattened `items`: directories first,
///   `.git` left out, names drawn literally (`FileNameDisplay`), dotfiles
///   dimmed, a badge and status colour for what Git reports — a folder
///   shows its children's most pressing status. A `GtkListView` over a
///   `ListStore`, indented by depth: the model is already flat, so GTK's
///   `GtkTreeListModel` would only re-derive what it computed.
/// - **Following**: one model per local root seen, the last
///   `cachedRootCount` kept, so a terminal going back to a directory finds
///   its folders open as they were left (macOS has one model, and collapses
///   everything on every move). A remote root has a model of its own.
/// - **Refreshing**: on `.commandFinished`, `.windowActivated`,
///   `.requested`, and the host's two-second timer, as macOS polls; a
///   refresh re-reads in place and the list re-splices only what changed, so
///   nothing collapses and the scroll position stays. Large trees are
///   budgeted (`RefreshBudget`).
/// - **The open file** — the focused pane's — is highlighted, and revealed
///   (its folders opened, scrolled to) when focus moves to it.
/// - **Actions**, from the context menu (right-click, Menu, Shift+F10) or
///   the keyboard (`localShortcuts`): Open, Open to the Side, Open in
///   Default App, Reveal in File Manager, Copy Path (with Host when remote),
///   cd Here, New File…, New Folder…, Rename, Move to Trash. Return or a
///   double-click opens a file; a click opens or closes a folder.
///   Rows drag out as files.
///
/// Remote roots, while the terminal is inside ssh: the tree lists the other
/// machine over ssh as macOS's does, read-only — no badges, nothing that
/// would hand the path to this machine's file system or desktop, and, unlike
/// macOS, no "cd Here" (see `menuItems(for:)`). Copy Path with Host copies
/// `host:/path`; opening a file opens it in an editor over the same
/// connection.
///
/// Ownership: `widget` owns this panel (attached at init, as `ShellView`
/// asks; the host attaches it again on register). The panel holds
/// `services` and the Git model strongly, the tree models it keeps, and its
/// widgets weakly. Every closure captures it weakly.
///
/// Threading: main actor.
public final class FilesPanel: Panel {
    public let widget: UnsafeMutablePointer<GtkWidget>
    public let kind = RightPanel.files
    public var title: String { PanelKind.title(of: .files) }
    public var iconName: String { PanelKind.iconName(of: .files) }
    /// The tree has no events of its own — no file watcher — so it is
    /// re-read on the host's timer, as macOS polls the Files panel.
    public var wantsPeriodicRefresh: Bool { true }

    public let services: PanelServices
    /// Where the badges come from. The panel's own unless one was handed in.
    public let gitStatus: GitStatusModel
    /// Whether this panel points `gitStatus` at its root and refreshes it.
    /// False for a model the app shares — the Git panel's, which follows on
    /// its own: two panels driving one model would read the repository
    /// twice on every event. Either way a file operation here refreshes it,
    /// as macOS's tree does.
    public let drivesGitStatus: Bool

    /// Puts text on the clipboard. The default is the widget's display's
    /// clipboard; tests replace it, since a check never touches a clipboard.
    public var copyText: @MainActor (String) -> Void
    /// Tells the user a file operation failed: `message` is the sentence,
    /// `detail` the system's reason. macOS shows a modal alert; here it is
    /// a toast (`PanelServices.showToast`), which needs no answer.
    public var reportFailure: @MainActor (_ message: String, _ detail: String) -> Void

    /// How many local roots keep their tree (and so their open folders).
    public static let cachedRootCount = 8

    /// How long a re-read waits for local listings, which the tree reads on
    /// a worker (`FileTreeModel(localListingWait:)`). A source folder is read
    /// well inside it and drawn in the same turn, as on macOS; a folder of
    /// fifty thousand entries, or one on a mount that stopped answering,
    /// shows as loading and fills in when its listing lands, instead of
    /// freezing the window for as long as the read takes. Not on macOS,
    /// whose tree reads on the main thread. Read when a root's tree is made;
    /// a test sets it to zero to see the loading state on a small folder.
    var localListingWait: TimeInterval = 0.05

    // Widgets
    let header: UnsafeMutablePointer<GtkWidget>
    let titleLabel: UnsafeMutablePointer<GtkWidget>
    let subtitleLabel: UnsafeMutablePointer<GtkWidget>
    let rootBadge: UnsafeMutablePointer<GtkWidget>
    let revealButton: UnsafeMutablePointer<GtkWidget>
    let pages: UnsafeMutablePointer<GtkWidget>
    let list: UnsafeMutablePointer<GtkWidget>
    let scrolled: UnsafeMutablePointer<GtkWidget>
    let store = ListStore<TreeEntry>()
    let messageLabel: UnsafeMutablePointer<GtkWidget>
    let reasonLabel: UnsafeMutablePointer<GtkWidget>
    let retryButton: UnsafeMutablePointer<GtkWidget>
    private(set) var actions: ActionTable!
    let rows = RowRegistry()

    // State
    /// The last location the host gave, whether or not it was acted on yet.
    public private(set) var location: PanelLocation?
    public private(set) var isActive = false
    private var trees: [String: RootTree] = [:]
    /// Local roots, least recently used first.
    private var treeOrder: [String] = []
    private var remoteTree: RootTree?
    private(set) var current: RootTree?
    private var subscription: ModelSubscription?
    private var deferredSync: GLibTimeout?
    /// A re-read was held back while an inline field was open.
    var syncAfterEdit = false
    var lastItems: [FileTreeModel.Item] = []
    /// The file the rows highlight: the focused pane's, when it is one of
    /// this tree's files.
    private(set) var highlightedPath: String?
    /// The context menu's target while it is open; else the actions apply to
    /// the focused row.
    var menuTarget: FileTarget?
    var menuSerial = 0
    /// The folder a click toggled, and when, so the double-click that click
    /// was part of does not toggle it straight back through activation.
    private var lastClickToggle: (path: String, time: Date)?
    /// Where keyboard focus goes once the list has re-bound: a renamed row,
    /// a new file's row, the row a field closed on.
    private var pendingFocusPath: String?
    /// The file `reveal` is scrolling to, while the folders on its way are
    /// still being read.
    private var pendingRevealPath: String?
    private(set) var isClosed = false

    /// The tree model on screen, if any.
    var model: FileTreeModel? { current?.model }

    public init(services: PanelServices, gitStatus: GitStatusModel? = nil) {
        self.services = services
        self.gitStatus = gitStatus ?? GitStatusModel()
        drivesGitStatus = gitStatus == nil
        FilesStyle.sheet.installOnce()

        titleLabel = Widgets.label("", classes: [FilesStyle.title])
        subtitleLabel = Widgets.label("", classes: [FilesStyle.subtitle])
        // The tail of a path says where you are; macOS truncates the head.
        gtk_label_set_ellipsize(terminal_gtk_label(subtitleLabel), PANGO_ELLIPSIZE_START)
        let titles = Widgets.box(GTK_ORIENTATION_VERTICAL, spacing: 1, [titleLabel, subtitleLabel])
        gtk_widget_set_hexpand(titles, 1)
        rootBadge = Widgets.label("", classes: [FilesStyle.rootBadge])
        gtk_label_set_ellipsize(terminal_gtk_label(rootBadge), PANGO_ELLIPSIZE_NONE)
        gtk_widget_set_valign(rootBadge, GTK_ALIGN_CENTER)
        revealButton = Widgets.button(
            icon: "folder-open-symbolic", tooltip: FilesText.revealInFileManager,
            accessibleLabel: FilesText.revealInFileManager, classes: [CSSClass.flat, FilesStyle.headerButton]
        ) {}
        gtk_widget_set_valign(revealButton, GTK_ALIGN_CENTER)
        header = Widgets.box(GTK_ORIENTATION_HORIZONTAL, spacing: 6, [titles, rootBadge, revealButton], classes: [FilesStyle.header])

        let rows = rows
        list = ListView.make(
            store, selection: .none,
            // The factory exists before `self`; the registry hands each row
            // the panel once there is one.
            setup: { rows.adopt(FileTreeRow()) },
            root: { $0.root },
            bind: { row, entry in row.bind(entry) },
            unbind: { row, _ in row.unbind() }
        )
        Widgets.addClasses(list, [FilesStyle.list])
        Widgets.setAccessibleLabel(list, PanelKind.title(of: .files))
        scrolled = Widgets.scrolled(list)
        gtk_widget_set_vexpand(scrolled, 1)

        messageLabel = Widgets.label("", xalign: 0.5, wraps: true)
        gtk_label_set_justify(terminal_gtk_label(messageLabel), GTK_JUSTIFY_CENTER)
        // ssh's own words, verbatim and selectable: "host key verification
        // failed" and "permission denied" each need a different fix.
        reasonLabel = Widgets.label("", classes: [FilesStyle.reason], xalign: 0.5, wraps: true)
        gtk_label_set_justify(terminal_gtk_label(reasonLabel), GTK_JUSTIFY_CENTER)
        gtk_label_set_selectable(terminal_gtk_label(reasonLabel), 1)
        retryButton = Widgets.button(label: FilesText.tryAgain) {}
        gtk_widget_set_halign(retryButton, GTK_ALIGN_CENTER)
        let message = Widgets.box(GTK_ORIENTATION_VERTICAL, spacing: 8, [messageLabel, reasonLabel, retryButton], classes: [FilesStyle.message])
        gtk_widget_set_valign(message, GTK_ALIGN_START)

        pages = gtk_stack_new()!
        gtk_stack_set_transition_type(terminal_gtk_stack(pages), GTK_STACK_TRANSITION_TYPE_NONE)
        gtk_stack_add_named(terminal_gtk_stack(pages), scrolled, Page.tree)
        gtk_stack_add_named(terminal_gtk_stack(pages), message, Page.message)
        gtk_widget_set_vexpand(pages, 1)

        widget = Widgets.box(GTK_ORIENTATION_VERTICAL, [header, pages], classes: [FilesStyle.panel])

        copyText = { _ in }
        reportFailure = { _, _ in }
        copyText = { [weak self] text in
            guard let self else { return }
            gdk_clipboard_set_text(gtk_widget_get_clipboard(self.widget), text)
        }
        reportFailure = { [weak self] message, detail in
            self?.services.showToast(detail.isEmpty ? message : message + " " + detail)
        }

        rows.panel = self
        Ownership.attach(self, to: widget)
        connectSignals()
        actions = ActionTable.installLocal(makeActions(), on: widget, prefix: Self.actionPrefix)
        services.workspace.observe(owner: widget) { [weak self] in self?.workspaceChanged() }
        self.gitStatus.observe(owner: widget) { [weak self] in self?.refreshRows() }
        render()
    }

    enum Page {
        static let tree = "tree"
        static let message = "message"
    }

    private func connectSignals() {
        GObjectSignal.connect(revealButton, "clicked") { [weak self] in
            guard let self, let model = self.model, let root = model.file(atPath: model.rootPath).localFile else { return }
            self.services.reveal(root)
        }
        GObjectSignal.connect(retryButton, "clicked") { [weak self] in
            self?.model?.retry()
        }
        GObjectSignal.onIndex(list, "activate") { [weak self] position in
            guard let self, let entry = ListView.element(of: self.list, at: position, as: TreeEntry.self) else { return }
            self.activate(entry)
        }
        GObjectSignal.connect(widget, "destroy") { [weak self] in self?.workspaceWillClose() }
        connectListBackgroundMenu()
        connectTreeKeys()
    }

    // MARK: - Panel

    public func follow(_ location: PanelLocation?) {
        guard !isClosed else { return }
        self.location = location
        // Hidden: nothing is read. Activation reads where it then is.
        guard isActive else { return }
        attach(to: location)
        syncTree(.user)
        syncGitStatus()
        // The open file may be on the machine the tree just moved to.
        workspaceChanged()
    }

    public func setActive(_ isActive: Bool) {
        guard !isClosed, isActive != self.isActive else { return }
        self.isActive = isActive
        if isActive {
            attach(to: location)
            syncTree(.user)
            syncGitStatus()
            workspaceChanged()
        } else {
            cancelDeferredSync()
        }
    }

    public func refresh(_ reason: PanelRefreshReason) {
        guard !isClosed, isActive else { return }
        switch reason {
        case .periodic:
            // The tree only: Git refreshes on events for a local root, as on
            // macOS, where the timer re-reads the tree and nothing else.
            syncTree(.periodic)
        case .commandFinished, .windowActivated, .requested:
            syncTree(.event)
            syncGitStatus()
        }
    }

    public func workspaceWillClose() {
        guard !isClosed else { return }
        isClosed = true
        cancelDeferredSync()
        subscription?.end()
        subscription = nil
        leaveRemote()
    }

    // MARK: - Following

    /// Puts the model for `location` on screen: the cached one for a local
    /// root seen before, a new one otherwise.
    private func attach(to location: PanelLocation?) {
        let next: RootTree?
        switch location?.root {
        case nil:
            leaveRemote()
            next = nil
        case .local(let path):
            leaveRemote()
            next = localTree(for: path)
        case .remote:
            if remoteTree == nil { remoteTree = RootTree(model: makeModel()) }
            next = remoteTree
        }
        guard next !== current else { return }
        // A field left open belongs to the tree it was opened in.
        if let model = current?.model {
            if model.draft != nil { model.cancelDraft() }
            if model.renamingPath != nil { model.cancelRename() }
        }
        subscription?.end()
        current = next
        lastItems = []
        pendingRevealPath = nil
        subscription = next.map { tree in
            ModelSubscription(tree.model) { [weak self] in self?.render() }
        }
        render()
    }

    private func localTree(for path: String) -> RootTree {
        treeOrder.removeAll { $0 == path }
        treeOrder.append(path)
        if let tree = trees[path] { return tree }
        let tree = RootTree(model: makeModel())
        trees[path] = tree
        while treeOrder.count > Self.cachedRootCount {
            trees[treeOrder.removeFirst()] = nil
        }
        return tree
    }

    private func makeModel() -> FileTreeModel {
        FileTreeModel(
            reportFailure: { [weak self] message, detail in self?.reportFailure(message, detail) },
            localListingWait: localListingWait
        )
    }

    /// Hangs up on the host a remote tree was reading. Pointing the model at
    /// nothing on this machine is how `FileTreeModel` closes its ssh master
    /// (`leaveHost`), rather than leave the connection to lapse on its own.
    private func leaveRemote() {
        guard let tree = remoteTree else { return }
        remoteTree = nil
        tree.model.sync(root: "")
    }

    /// How a re-read was asked for, which decides whether it may wait.
    enum SyncKind {
        /// A move, an activation, something the user did: read now.
        case user
        /// A command finished, the window came forward: read when the
        /// budget allows, deferring rather than dropping.
        case event
        /// The timer: read when the budget allows, else skip — the next
        /// tick asks again.
        case periodic
    }

    /// Re-reads the tree where the location points.
    func syncTree(_ kind: SyncKind) {
        guard !isClosed, isActive, let tree = current, let location else { return }
        if kind != .user {
            // An open field is kept steady: a re-read that moved its row
            // would rebind it, and the row's field would commit half a name.
            if isEditing {
                syncAfterEdit = true
                return
            }
            let delay = tree.budget.delay()
            if delay > 0 {
                if kind == .event { scheduleDeferredSync(after: delay) }
                return
            }
        }
        cancelDeferredSync()
        let start = Date()
        switch location.root {
        case .local(let path):
            tree.model.sync(root: path)
        case .remote(let remoteRoot, let destination):
            // With no directory established yet, the tree learns the login
            // directory from its first listing rather than waiting.
            tree.model.sync(remote: destination, directory: remoteRoot.locatedPath)
        }
        tree.budget.record(duration: Date().timeIntervalSince(start))
    }

    private func scheduleDeferredSync(after delay: TimeInterval) {
        guard deferredSync == nil else { return }
        let milliseconds = UInt32(min(max(delay, 0.05), 600) * 1000)
        deferredSync = GLibTimeout.once(after: milliseconds) { [weak self] in
            self?.deferredSync = nil
            self?.syncTree(.event)
        }
    }

    private func cancelDeferredSync() {
        deferredSync?.cancel()
        deferredSync = nil
    }

    /// Points the Git model at the root, which re-reads it — only a model
    /// this panel owns, and only on this machine: a remote row's badge
    /// would come from a repository the panel does not show, so remote rows
    /// have none, as on macOS.
    private func syncGitStatus() {
        guard drivesGitStatus, !isClosed, isActive, let location, location.remote == nil else { return }
        gitStatus.sync(root: location.root)
    }

    /// After the tree changed a file: the badges should follow at once.
    func gitStatusAfterChange() {
        guard let model, model.isEditable else { return }
        if drivesGitStatus, let location {
            gitStatus.sync(root: location.root)
        } else {
            gitStatus.refresh()
        }
    }

    /// Whether a re-read was held back for an inline field, clearing it.
    func syncAfterEditPending() -> Bool {
        defer { syncAfterEdit = false }
        return syncAfterEdit
    }

    var isEditing: Bool {
        guard let model else { return false }
        return model.draft != nil || model.renamingPath != nil
    }

    // MARK: - Rendering

    /// Pushes the model into the widgets: the header, the status, the rows.
    /// Runs once per main-loop turn after a burst of model changes.
    func render() {
        guard let model, location != nil else {
            setLabel(titleLabel, PanelKind.title(of: .files))
            setLabel(subtitleLabel, "")
            gtk_widget_set_visible(subtitleLabel, 0)
            gtk_widget_set_visible(rootBadge, 0)
            gtk_widget_set_visible(revealButton, 0)
            showMessage(FilesText.nothingToFollow, reason: nil, retry: false)
            if !lastItems.isEmpty || store.count > 0 {
                lastItems = []
                store.removeAll()
            }
            actions?.refresh()
            return
        }
        renderHeader(model)
        switch model.status {
        case .ready:
            gtk_stack_set_visible_child_name(terminal_gtk_stack(pages), Page.tree)
        case .loading:
            // A local root still being read is loading; only a remote one
            // is waiting on a connection.
            showMessage(model.isEditable ? FilesText.loading : FilesText.connecting, reason: nil, retry: false)
        case .unreachable(let reason):
            showMessage(FilesText.unreachable, reason: reason, retry: true)
        case .restricted:
            showMessage(ProtectedDirectories.refusalMessage, reason: nil, retry: false)
        }
        let items = model.items
        if items != lastItems {
            lastItems = items
            store.update(items.map(TreeEntry.init), id: \.path, isUnchanged: { $0.item == $1.item })
        }
        refreshRows()
        actions?.refresh()
        focusPendingRow()
        if pendingRevealPath != nil { GLibIdle.once { [weak self] in self?.scrollToPendingReveal() } }
    }

    private func renderHeader(_ model: FileTreeModel) {
        // A remote tree that has not learned its directory yet — connecting,
        // or refused — is named by its host alone rather than by nothing.
        let title = model.rootName.isEmpty ? (model.remoteHost ?? "") : model.rootName
        setLabel(titleLabel, FileNameDisplay.visible(title))
        // `host:/path`, the shape scp uses, so a remote path never reads as
        // a local one.
        let subtitle = model.remoteHost.map { model.rootPath.isEmpty ? "" : "\($0):\(model.rootPath)" } ?? model.rootPath
        setLabel(subtitleLabel, FileNameDisplay.visible(subtitle))
        gtk_widget_set_visible(subtitleLabel, subtitle.isEmpty ? 0 : 1)
        if let badge = rootBadgeText(model) {
            setLabel(rootBadge, badge.text)
            Widgets.setAccessibleLabel(rootBadge, badge.description)
            gtk_widget_set_tooltip_text(rootBadge, badge.description)
            gtk_widget_set_visible(rootBadge, 1)
        } else {
            gtk_widget_set_visible(rootBadge, 0)
        }
        gtk_widget_set_visible(revealButton, model.isEditable && services.canReveal ? 1 : 0)
    }

    /// The header's badge while the tree is not simply the shell's own
    /// directory: the host it has ssh'd into, the agent's worktree, or a
    /// plain "job" when the foreground process moved somewhere else.
    func rootBadgeText(_ model: FileTreeModel) -> (text: String, description: String)? {
        if model.remoteHost != nil { return (FilesText.sshBadge, FilesText.sshBadgeDescription) }
        guard case .foreground(let isWorktree)? = location?.source else { return nil }
        return isWorktree
            ? (FilesText.worktreeBadge, FilesText.worktreeBadgeDescription)
            : (FilesText.jobBadge, FilesText.jobBadgeDescription)
    }

    private func showMessage(_ text: String, reason: String?, retry: Bool) {
        setLabel(messageLabel, text)
        setLabel(reasonLabel, reason ?? "")
        gtk_widget_set_visible(reasonLabel, reason == nil ? 0 : 1)
        gtk_widget_set_visible(retryButton, retry ? 1 : 0)
        gtk_stack_set_visible_child_name(terminal_gtk_stack(pages), Page.message)
    }

    func refreshRows() {
        for row in rows.live { row.refresh() }
    }

    /// The Git status of a row, on this machine only: a remote row's path
    /// could collide with one in the local checkout, and a badge from the
    /// wrong repository is worse than none.
    func decoration(for item: FileTreeModel.Item) -> GitStatusModel.FileDecoration? {
        guard !item.isDraft, let model, model.isEditable else { return nil }
        return gitStatus.fileDecoration(for: item.path, isDirectory: item.isDirectory)
    }

    // MARK: - The open file

    /// The workspace changed — anything from a streamed title to a new tab.
    /// Only the focused file matters here, and only when it moves.
    private func workspaceChanged() {
        guard !isClosed else { return }
        let path = focusedFilePath()
        guard path != highlightedPath else { return }
        highlightedPath = path
        refreshRows()
        if let path, isActive { reveal(path) }
    }

    /// The file in the focused pane, when it is a file of this tree's
    /// machine: a path names a file only together with its host.
    func focusedFilePath() -> String? {
        guard let model, case .file(let file)? = services.workspace.selectedProject?.focusedContent,
              file.location == FileDocument.Location(reachedBy: model.remoteDestination)
        else { return nil }
        return file.path
    }

    /// Opens the folders down to `path` and scrolls to it. Not on macOS,
    /// which only highlights a row already in view.
    ///
    /// The folders on the way are read on a worker, so each becomes a row
    /// only once the one above it has been read: the model opens them all by
    /// path, and the scroll waits for the row (`scrollToPendingReveal`).
    func reveal(_ path: String) {
        guard let model, !model.rootPath.isEmpty, path.hasPrefix(model.rootPath + "/") else { return }
        pendingRevealPath = path
        model.expandAncestors(of: path)
        // At default idle priority: after the render and GTK's layout, so the
        // list has bound its rows by then.
        GLibIdle.once { [weak self] in self?.scrollToPendingReveal() }
    }

    /// Scrolls to the file being revealed once its row is in the list; gives
    /// up once nothing on its way is still being read, so a file that is not
    /// in the tree never scrolls the list later.
    private func scrollToPendingReveal() {
        guard let path = pendingRevealPath, let model else { return }
        if let index = store.elements.firstIndex(where: { $0.path == path }) {
            pendingRevealPath = nil
            ListView.scrollTo(list, position: UInt32(index))
        } else if model.status != .loading, !model.items.contains(where: model.isLoading) {
            pendingRevealPath = nil
        }
    }

    // MARK: - Focus

    /// The row keyboard focus is on, if focus is in the list.
    func focusedRow() -> FileTreeRow? {
        guard let item = gtk_widget_get_focus_child(list), let child = gtk_widget_get_first_child(item),
              let row = Ownership.controller(of: child, as: FileTreeRow.self), row.entry != nil
        else { return nil }
        return row
    }

    func row(forPath path: String) -> FileTreeRow? {
        rows.live.first { $0.entry?.path == path }
    }

    /// Moves focus to `path`'s row once the list has bound it.
    func focusRow(atPath path: String) {
        pendingFocusPath = path
        GLibIdle.once { [weak self] in self?.focusPendingRow() }
    }

    private func focusPendingRow() {
        guard let path = pendingFocusPath else { return }
        guard let index = store.elements.firstIndex(where: { $0.path == path }) else {
            // Not in the tree (yet, or any more): give up rather than steal
            // focus later.
            if store.elements.isEmpty || !lastItems.isEmpty { pendingFocusPath = nil }
            return
        }
        ListView.scrollTo(list, position: UInt32(index))
        guard let row = row(forPath: path), let item = row.listItemWidget else { return }
        pendingFocusPath = nil
        if row.isShowingField {
            row.focusField()
        } else {
            gtk_widget_grab_focus(item)
        }
    }

    // MARK: - Clicks and activation

    /// A single click: a folder opens or closes; a file only takes focus,
    /// and opens on the double-click's activation.
    func rowClicked(_ entry: TreeEntry, row: FileTreeRow) {
        if let item = row.listItemWidget { gtk_widget_grab_focus(item) }
        guard entry.item.isDirectory, !entry.item.isDraft else { return }
        lastClickToggle = (entry.path, Date())
        toggle(entry.item)
    }

    /// Return, or a double-click: opens a file, opens or closes a folder.
    func activate(_ entry: TreeEntry) {
        let item = entry.item
        guard !item.isDraft else { return }
        if item.isDirectory {
            // The second click of a double-click on a folder the first one
            // already toggled.
            if let last = lastClickToggle, last.path == item.path, Date().timeIntervalSince(last.time) < 0.6 {
                lastClickToggle = nil
                return
            }
            toggle(item)
        } else {
            open(item.path, placement: .tab)
        }
    }

    func toggle(_ item: FileTreeModel.Item) {
        guard let model else { return }
        let start = Date()
        model.toggle(item)
        current?.budget.record(duration: Date().timeIntervalSince(start))
        // The folder's own row: its arrow, and its icon while it loads —
        // opening an empty or still-loading folder changes no other row.
        refreshRows()
    }

    // MARK: - Dragging out

    /// What a row offers when dragged: the file, as a `GdkFileList` — which
    /// GDK also serializes as `text/uri-list` for other applications. Nil,
    /// refusing the drag, for a remote row: its path names nothing here, and
    /// a `file://` URI built from it would offer whatever sits at that path
    /// on this machine as though it were the file on screen.
    func dragContent(for item: FileTreeModel.Item) -> UnsafeMutablePointer<GdkContentProvider>? {
        guard let model, !item.isDraft, model.renamingPath != item.path,
              let file = model.file(atPath: item.path).localFile else { return nil }
        return Self.dragContent(for: file)
    }

    /// The drag's content for `file`: only ever a file on this machine.
    static func dragContent(for file: LocalFile) -> UnsafeMutablePointer<GdkContentProvider>? {
        withCStringArray([file.path]) { terminal_file_list_provider_new($0) }
    }

    // MARK: - Helpers

    private func setLabel(_ label: UnsafeMutablePointer<GtkWidget>, _ text: String) {
        let current = gtk_label_get_text(terminal_gtk_label(label)).map { String(cString: $0) }
        if current != text { gtk_label_set_text(terminal_gtk_label(label), text) }
    }
}

/// What a menu or key acts on: a row of the tree, or the root itself (the
/// menu of the empty space below the rows).
enum FileTarget {
    case row(FileTreeModel.Item)
    case root(String)

    var path: String {
        switch self {
        case .row(let item): item.path
        case .root(let path): path
        }
    }

    var name: String {
        switch self {
        case .row(let item): item.name
        case .root(let path): (path as NSString).lastPathComponent
        }
    }

    var isDirectory: Bool {
        switch self {
        case .row(let item): item.isDirectory
        case .root: true
        }
    }

    var item: FileTreeModel.Item? {
        if case .row(let item) = self { return item }
        return nil
    }
}

/// The rows the list factory has set up. Holds the rows weakly — each row
/// widget owns its row — and the panel weakly, so it keeps nothing alive.
final class RowRegistry {
    weak var panel: FilesPanel? {
        didSet { for row in live { row.panel = panel } }
    }
    private var rows: [WeakRow] = []

    func adopt(_ row: FileTreeRow) -> FileTreeRow {
        row.panel = panel
        rows.removeAll { $0.row == nil }
        rows.append(WeakRow(row))
        return row
    }

    var live: [FileTreeRow] { rows.compactMap(\.row) }
}

private struct WeakRow {
    weak var row: FileTreeRow?

    init(_ row: FileTreeRow) {
        self.row = row
    }
}
